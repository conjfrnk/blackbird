import XCTest
@testable import Blackbird

/// Blind tests for `HangDetector`, written from its contract only.
///
/// Every time is a multiple of 1/128 s, so the expected ages are exact and
/// need no tolerance. Cost: pure arithmetic, no clock, no threads, < 10 ms.
final class HangDetectorBlindTests: XCTestCase {

    override class func setUp() {
        super.setUp()
        TestHostTermination.shared.register()
    }

    /// The app's own settings: a wake more than 0.5 s after the last is late.
    private func makeDetector() -> HangDetector {
        HangDetector(threshold: 1.0, pingInterval: 0.25, now: 100)
    }

    /// One `stallAge` per wake time, with the main thread silent since `heartbeat`.
    private func ages(_ detector: inout HangDetector, wakes: [Double], heartbeat: Double) -> [Double?] {
        var result: [Double?] = []
        for now in wakes {
            result.append(detector.stallAge(now: now, lastHeartbeat: heartbeat))
        }
        return result
    }

    // MARK: - On-time wakes

    func test_silence_isNilUnderThreshold_thenReportsItsLength() {
        var detector = makeDetector()
        XCTAssertEqual(
            ages(&detector, wakes: [100.25, 100.5, 100.75, 101.0, 101.25], heartbeat: 100),
            [nil, nil, nil, 1.0, 1.25],
            "silence counts from the heartbeat and is reported from exactly the threshold on"
        )
    }

    func test_heartbeatOlderThanInit_countsFromInit() {
        var detector = makeDetector()
        XCTAssertEqual(ages(&detector, wakes: [100.25, 100.5, 100.75, 101.0], heartbeat: 90),
                       [nil, nil, nil, 1.0], "nothing before init is held against main")
    }

    func test_beatingMainThread_isNeverReported() {
        var detector = makeDetector()
        for step in 1...40 {
            let now = 100 + 0.25 * Double(step)
            XCTAssertNil(detector.stallAge(now: now, lastHeartbeat: now - 0.125), "wake at \(now)")
        }
        // Main can beat between the watchdog reading the clock and the heartbeat.
        XCTAssertNil(detector.stallAge(now: 110.25, lastHeartbeat: 110.2578125),
                     "a heartbeat newer than `now` is not a hang")
    }

    func test_recoveryClearsTheHang_andASecondHangIsReported() {
        var detector = makeDetector()
        XCTAssertEqual(ages(&detector, wakes: [100.25, 100.5, 100.75, 101.0], heartbeat: 100),
                       [nil, nil, nil, 1.0], "precondition: the first hang is reported")

        XCTAssertNil(detector.stallAge(now: 101.25, lastHeartbeat: 101.125), "main recovered")
        XCTAssertNil(detector.stallAge(now: 101.5, lastHeartbeat: 101.375), "main still beating")

        XCTAssertEqual(
            ages(&detector, wakes: [101.75, 102.0, 102.25, 102.5, 102.75], heartbeat: 101.5),
            [nil, nil, nil, 1.0, 1.25],
            "a second hang is reported on its own length"
        )
    }

    // MARK: - Jitter

    func test_wakeJitterUnderTolerance_doesNotDelayTheReport() {
        var detector = makeDetector()
        // Gaps of 0.375, 0.4375 and 0.25 s, all under the 0.5 s limit.
        XCTAssertEqual(
            ages(&detector, wakes: [100.375, 100.8125, 101.0625], heartbeat: 100),
            [nil, nil, 1.0625],
            "jitter must not restart the count"
        )
    }

    /// "Greater than" the limit is late; exactly on it is not.
    func test_lateWakeBoundary_isExclusive() {
        var onLimit = makeDetector()
        XCTAssertEqual(ages(&onLimit, wakes: [100.5, 101.0], heartbeat: 100), [nil, 1.0],
                       "a gap of exactly 0.5 s is still on time")

        var overLimit = makeDetector()
        XCTAssertEqual(
            ages(&overLimit, wakes: [100.5078125, 101.015625, 101.5234375, 102.03125], heartbeat: 100),
            [nil, nil, nil, 1.0],
            "a gap just over 0.5 s is late and counts as one 0.25 s ping"
        )
    }

    /// The limit is pingInterval + max(pingInterval, 0.1).
    func test_lateWakeLimit_hasATenthOfASecondFloor_andScalesWithThePing() {
        // Ping 1/64 s: limit 0.115625 s. 7/64 s is seven pings but on time; 1/8 s is late.
        var fastOnTime = HangDetector(threshold: 0.5, pingInterval: 0.015625, now: 100)
        XCTAssertEqual(
            ages(&fastOnTime, wakes: (1...5).map { 100 + 0.109375 * Double($0) }, heartbeat: 100),
            [nil, nil, nil, nil, 0.546875],
            "a fast ping still tolerates 0.1 s of jitter"
        )
        var fastLate = HangDetector(threshold: 0.5, pingInterval: 0.015625, now: 100)
        XCTAssertEqual(
            ages(&fastLate, wakes: (1...32).map { 100 + 0.125 * Double($0) }, heartbeat: 100),
            [Double?](repeating: nil, count: 31) + [0.5],
            "0.125 s gaps are late for a 1/64 s ping and count 1/64 s each"
        )
        // Ping 1 s: limit 2 s, so 1.5 s gaps are on time.
        var slow = HangDetector(threshold: 2.0, pingInterval: 1.0, now: 100)
        XCTAssertEqual(ages(&slow, wakes: [101.5, 103.0], heartbeat: 100), [nil, 3.0],
                       "a slow ping tolerates a whole extra interval")
    }

    // MARK: - Late wakes

    /// The field case: the machine slept, both threads stalled for 18 s.
    func test_wakeEighteenSecondsLate_countsAsOnePing() {
        var detector = makeDetector()
        XCTAssertNil(detector.stallAge(now: 100.25, lastHeartbeat: 100.125))
        XCTAssertNil(detector.stallAge(now: 118.25, lastHeartbeat: 100.25),
                     "an 18 s old heartbeat on an 18 s late wake is a process stall")

        // Main never ran between any of these, so each adds its one ping.
        var sleepy = makeDetector()
        XCTAssertEqual(ages(&sleepy, wakes: [118, 136, 154, 172], heartbeat: 100), [nil, nil, nil, 1.0],
                       "four wakes with no heartbeat at all reach the threshold")
    }

    func test_silenceCountedBeforeALateWake_isKept() {
        var detector = makeDetector()
        XCTAssertEqual(
            ages(&detector, wakes: [100.25, 100.5, 100.75, 110, 110.25], heartbeat: 100),
            [nil, nil, nil, 1.0, 1.25],
            "0.75 s before the late wake plus one ping for it; a late wake may itself report"
        )
    }

    func test_hangContinuingAfterALateWake_isReportedOnSchedule() {
        var detector = makeDetector()
        XCTAssertEqual(
            ages(&detector, wakes: [118, 118.25, 118.5, 118.75, 119.0], heartbeat: 100),
            [nil, nil, nil, 1.0, 1.25],
            "one ping for the late wake, then real time"
        )
    }

    /// Discounting the whole 17.75 s excess from a heartbeat inside the gap
    /// would start the silence in the future and hide the next hang.
    func test_heartbeatInsideALateGap_doesNotDelayTheNextReport() {
        var justBeforeTheWake = makeDetector()
        XCTAssertEqual(
            ages(&justBeforeTheWake, wakes: [118, 118.25, 118.5, 118.75, 119.0], heartbeat: 117.875),
            [nil, nil, nil, nil, 1.125],
            "main beat less than a ping before the wake: silence is counted from that beat"
        )
        var earlyInTheGap = makeDetector()
        XCTAssertEqual(
            ages(&earlyInTheGap, wakes: [118, 118.25, 118.5, 118.75], heartbeat: 110),
            [nil, nil, nil, 1.0],
            "an older beat inside the gap still leaves one ping for the gap"
        )
    }

    func test_hangStartingRightAfterALongStall_isReportedOnSchedule() {
        var detector = makeDetector()
        XCTAssertNil(detector.stallAge(now: 118, lastHeartbeat: 100), "precondition: late wake")
        XCTAssertEqual(
            ages(&detector, wakes: [118.25, 118.5, 118.75, 119.0, 119.25], heartbeat: 118.125),
            [nil, nil, nil, nil, 1.125],
            "a new heartbeat drops everything counted before it"
        )
    }

    func test_repeatedStallsWithAHeartbeatBetweenThem_areNeverReported() {
        // Main gets one beat per 5 s stall: right after the last wake, or right before this one.
        for beatAfterLastWake in [0.125, 4.875] {
            var detector = makeDetector()
            for stall in 0..<40 {
                let lastWake = 100 + 5 * Double(stall)
                XCTAssertNil(
                    detector.stallAge(now: lastWake + 5, lastHeartbeat: lastWake + beatAfterLastWake),
                    "stall \(stall), beat \(beatAfterLastWake) s into it"
                )
            }
        }
    }

    /// The reason late wakes keep the count: on a busy machine a 60 s hang went
    /// unreported because every fourth wake started it over.
    func test_sixtySecondHang_isReportedAtTheFourthWake_howeverManyWakesAreLate() {
        let late = 0.5078125  // just over the limit: 0.26 s late
        let patterns: [(name: String, gaps: [Double])] = [
            ("every 4th wake late", [0.25, 0.25, 0.25, late]),
            ("every wake late", [late]),
        ]
        for (name, gaps) in patterns {
            // The hang may begin at any point of the pattern.
            for phase in gaps.indices {
                var detector = makeDetector()
                var now = 100.0
                var wake = phase
                func advance() {
                    now += gaps[wake % gaps.count]
                    wake += 1
                }
                for _ in 0..<20 {
                    advance()
                    XCTAssertNil(detector.stallAge(now: now, lastHeartbeat: now - 0.125),
                                 "\(name), phase \(phase): healthy at \(now)")
                }

                let heartbeat = now - 0.125
                var reported: [Double?] = []
                while now - heartbeat < 60 {
                    advance()
                    let age = detector.stallAge(now: now, lastHeartbeat: heartbeat)
                    XCTAssertLessThanOrEqual(age ?? 0, now - heartbeat, "\(name), phase \(phase) at \(now)")
                    reported.append(age)
                }
                XCTAssertEqual(Array(reported.prefix(4)), [nil, nil, nil, 1.125],
                               "\(name), phase \(phase): 0.125 s plus four pings")
                XCTAssertFalse(reported.dropFirst(3).contains(nil),
                               "\(name), phase \(phase): reported for the rest of the hang")
            }
        }
    }

    /// 4000 wakes of mixed gaps and heartbeats from a fixed sequence.
    func test_reportedAge_neverExceedsTheTimeSinceTheHeartbeat() {
        let gaps: [Double] = [0.25, 0.25, 0.375, 0.5, 0.5078125, 1, 8]
        var detector = makeDetector()
        var now = 100.0
        var heartbeat = 100.0
        var reports = 0
        var random: UInt32 = 1
        func next(_ bound: Int) -> Int {
            random = random &* 1_664_525 &+ 1_013_904_223
            return Int(random >> 16) % bound
        }
        for _ in 0..<4000 {
            let gap = gaps[next(gaps.count)]
            now += gap
            // One wake in five sees a new heartbeat from somewhere in the gap.
            if next(5) == 0 { heartbeat = now - gap * Double(next(8)) / 8 }
            guard let age = detector.stallAge(now: now, lastHeartbeat: heartbeat) else { continue }
            reports += 1
            XCTAssertGreaterThanOrEqual(age, 1.0, "at \(now)")
            XCTAssertLessThanOrEqual(age, now - heartbeat, "at \(now)")
        }
        XCTAssertGreaterThan(reports, 100, "precondition: the sequence contains real hangs")
    }
}
