import XCTest
import AppKit
import QuartzCore
@testable import Blackbird

/// Blind end-to-end tests for the installed `MainThreadWatchdog`, written from
/// the contract only: main running the block the watchdog posts to its run loop
/// is the heartbeat, and a hang gives one capture while it lasts.
///
/// Cost: no windows, no PTY and no sample(1) child, because
/// `captureOverrideForTesting` stands in for the report writer. Memory ~0.
/// Time ~50 s, all of it deliberate waiting; hangs are 3x to 5x the threshold
/// so a slow runner still wakes the watchdog in time.
final class MainThreadWatchdogHeartbeatBlindTests: XCTestCase {

    /// If the override were ignored, reports land here and not in the real log directory.
    static let scratchLogDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("blackbird-watchdog-heartbeat-tests-\(getpid())", isDirectory: true)

    override class func setUp() {
        super.setUp()
        TestHostTermination.shared.register()
        HangReportStore.logDirectoryOverride.withLock { $0 = scratchLogDirectory.path }
    }

    override class func tearDown() {
        // Same order as MainThreadWatchdogTests: disarm, un-redirect, delete.
        MainThreadWatchdog._disarmForTesting()
        HangReportStore.logDirectoryOverride.withLock { $0 = nil }
        try? FileManager.default.removeItem(at: scratchLogDirectory)
        super.tearDown()
    }

    override func setUp() {
        super.setUp()
        MainThreadWatchdog._disarmForTesting()
        MainThreadWatchdog.captureOverrideForTesting.withLock { $0 = nil }
    }

    override func tearDown() {
        // Disarm first, or a late capture could reach the real writer.
        MainThreadWatchdog._disarmForTesting()
        MainThreadWatchdog.captureOverrideForTesting.withLock { $0 = nil }
        super.tearDown()
    }

    // MARK: - Helpers

    /// Runs main's loop in `mode`, each run lasting up to `slice`. The port never
    /// fires; it only keeps a mode without sources from returning at once.
    private func runMain(for seconds: TimeInterval, in mode: RunLoop.Mode, slice: TimeInterval) {
        let keepAlive = NSMachPort()
        RunLoop.main.add(keepAlive, forMode: mode)
        defer {
            RunLoop.main.remove(keepAlive, forMode: mode)
            keepAlive.invalidate()
        }
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end {
            RunLoop.main.run(mode: mode, before: min(end, Date(timeIntervalSinceNow: slice)))
        }
    }

    /// Main busy with short turns of its run loop.
    private func pump(_ seconds: TimeInterval, in mode: RunLoop.Mode = .default) {
        runMain(for: seconds, in: mode, slice: 0.02)
    }

    /// Main asleep in its run loop, as in an idle app: it answers only if woken.
    private func park(_ seconds: TimeInterval, in mode: RunLoop.Mode = .default) {
        runMain(for: seconds, in: mode, slice: seconds)
    }

    /// Blocks main without turning its run loop; returns how long that really took.
    private func hang(_ seconds: TimeInterval) -> Double {
        let start = CACurrentMediaTime()
        Thread.sleep(forTimeInterval: seconds)
        return CACurrentMediaTime() - start
    }

    /// Runs `body` from a block in main's common modes, so whatever run loop it
    /// starts is nested in the outer one. The stalls put the watchdog's own block
    /// ahead of this one or behind it in the batch the outer loop takes.
    private func runNested(stallBefore: TimeInterval, stallAfter: TimeInterval, _ body: @escaping () -> Void) {
        let finished = expectation(description: "nested run loop ended")
        _ = hang(stallBefore)
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            body()
            finished.fulfill()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        _ = hang(stallAfter)
        wait(for: [finished], timeout: 15)
    }

    private func arm(
        threshold: Double,
        capture: @escaping @Sendable (Double) -> Void
    ) {
        MainThreadWatchdog.captureOverrideForTesting.withLock { $0 = capture }
        MainThreadWatchdog.install(hangThreshold: threshold, pingInterval: 0.1)
        XCTAssertEqual(MainThreadWatchdog.installedHangThreshold, threshold,
                       "precondition: this install won, not an earlier one")
    }

    private func reportFiles() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.scratchLogDirectory.path)) ?? []
        return names.filter { $0.hasPrefix("hang-") }
    }

    // MARK: - Responsive main

    /// Idle, in a menu or live resize, and in a modal panel. ~8 s.
    func test_responsiveMain_isNeverCaptured_parkedOrPumped_inAnyCommonMode() {
        let log = CaptureLog()
        arm(threshold: 0.8) { log.record($0) }
        for mode in [RunLoop.Mode.default, .eventTracking, .modalPanel] {
            park(1.3, in: mode)
            XCTAssertEqual(log.ages, [], "parked in \(mode.rawValue): the watchdog must wake main to hear from it")
            pump(1.3, in: mode)
            XCTAssertEqual(log.ages, [], "pumped in \(mode.rawValue)")
        }
    }

    /// The pauses vary so that a watchdog hearing from main only once per
    /// threshold, and adding that silence to a stall, is caught out of phase. ~8 s.
    func test_shortStalls_areNeverCaptured() {
        let log = CaptureLog()
        arm(threshold: 1.0) { log.record($0) }
        for pause in [0.6, 0.75, 0.9, 1.05, 1.2] {
            park(pause)
            _ = hang(0.5)
            XCTAssertEqual(log.ages, [], "a 0.5 s stall after \(pause) s of idling")
        }
        park(1.3)
        XCTAssertEqual(log.ages, [], "nor later, once main answers again")
    }

    /// A modal opened from a run-loop block holds back every block taken with it,
    /// possibly the watchdog's, but main still answers in the nested loop. ~11 s.
    func test_nestedRunLoop_isNotAHang_butBlockingInsideOneIs() {
        let log = CaptureLog()
        arm(threshold: 0.4) { log.record($0) }
        park(0.3)

        // Each stall outlasts one ping: our block first, last, and in between.
        let stalls: [(before: TimeInterval, after: TimeInterval)] = [(0, 0.12), (0.12, 0), (0.06, 0.06)]
        for mode in [RunLoop.Mode.default, .modalPanel] {
            for (before, after) in stalls {
                runNested(stallBefore: before, stallAfter: after) {
                    self.park(1.3, in: mode)
                }
                XCTAssertEqual(log.ages, [], "nested in \(mode.rawValue), stalls \(before) and \(after) s")
            }
        }

        runNested(stallBefore: 0, stallAfter: 0.12) {
            self.park(0.2)
            XCTAssertEqual(log.ages, [], "precondition: responsive so far")
            _ = self.hang(1.4)
            XCTAssertEqual(log.ages.count, 1, "blocked inside the nested loop; ages \(log.ages)")
            self.park(0.4)
        }
        XCTAssertEqual(log.ages.count, 1, "one hang, one capture; ages \(log.ages)")
    }

    // MARK: - Hangs

    /// ~5 s.
    func test_eachHang_isCapturedOnce_whileItLasts() {
        let log = CaptureLog()
        arm(threshold: 0.4) { log.record($0) }
        park(0.6)
        XCTAssertEqual(log.ages, [], "precondition: responsive so far")

        for hangNumber in 1...2 {
            let blockedFor = hang(2)
            let ages = log.ages  // read before main's run loop turns again
            XCTAssertEqual(ages.count, hangNumber, "one capture per hang, taken during it; ages \(ages)")
            if let age = ages.last {
                XCTAssertGreaterThanOrEqual(age, 0.4, "hang \(hangNumber): at least the threshold")
                XCTAssertLessThanOrEqual(age, blockedFor + 0.5, "hang \(hangNumber): no longer than the hang")
            }
            park(0.8)
            XCTAssertEqual(log.ages, ages, "hang \(hangNumber): recovery adds no capture")
        }
        XCTAssertEqual(reportFiles(), [], "the override replaces the report writer")
    }

    /// The real writer keeps the watchdog thread for 2 s. If that outlasts the
    /// hang, the watchdog must still learn that main recovered. ~7 s.
    func test_captureOutlastingTheHang_addsNoCapture_andTheNextHangIsCaptured() {
        let log = CaptureLog()
        arm(threshold: 0.4) { age in
            log.record(age)
            if log.ages.count == 1 { Thread.sleep(forTimeInterval: 2.5) }
            log.captureReturned()
        }
        park(0.6)
        _ = hang(1.5)
        XCTAssertEqual(log.ages.count, 1, "precondition: the hang was captured; ages \(log.ages)")

        park(0.6)
        XCTAssertEqual(log.returned, 0, "precondition: still capturing a threshold after main recovered")
        park(2.4)
        XCTAssertEqual(log.returned, 1, "precondition: the capture returned to an idle main")
        XCTAssertEqual(log.ages.count, 1, "the time spent capturing is not a hang; ages \(log.ages)")

        _ = hang(1.5)
        XCTAssertEqual(log.ages.count, 2, "a new hang after the recovery; ages \(log.ages)")
    }

    /// The same slow writer inside one long hang. ~4 s.
    func test_captureOutlastingTheThreshold_stillYieldsOneCapturePerHang() {
        let log = CaptureLog()
        arm(threshold: 0.4) { age in
            log.record(age)
            Thread.sleep(forTimeInterval: 0.9)
            log.captureReturned()
        }
        park(0.6)
        XCTAssertEqual(log.ages, [], "precondition: responsive so far")

        _ = hang(2.8)
        XCTAssertEqual(log.returned, 1, "precondition: the capture returned while main was still blocked")
        XCTAssertEqual(log.ages.count, 1, "one hang, one capture; ages \(log.ages)")
        park(0.8)
        XCTAssertEqual(log.ages.count, 1, "nor one after recovery; ages \(log.ages)")
    }

    // MARK: - Disarm and re-install

    /// Blocks posted by the old install are still queued on main when the new one
    /// starts; they must neither report nor confuse it. ~7 s.
    func test_disarmWhileMainIsBlocked_silencesTheOldInstall_andTheNextOneWorks() {
        let log = CaptureLog()
        arm(threshold: 0.8) { log.record($0) }
        park(0.3)
        _ = hang(0.3)
        MainThreadWatchdog._disarmForTesting()
        _ = hang(1.6)
        XCTAssertEqual(log.ages, [], "disarmed 0.3 s into the hang, well before the threshold")

        arm(threshold: 0.6) { log.record($0) }
        park(1.2)
        XCTAssertEqual(log.ages, [], "the new install must not inherit the old silence")

        _ = hang(2)
        XCTAssertEqual(log.ages.count, 1, "exactly one install is watching; ages \(log.ages)")
        park(0.8)
        XCTAssertEqual(log.ages.count, 1, "and it saw main recover; ages \(log.ages)")
    }
}

/// What `captureOverrideForTesting` saw; it runs on the watchdog thread.
private final class CaptureLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storedAges: [Double] = []
    private var returnedCount = 0

    func record(_ age: Double) {
        lock.lock(); defer { lock.unlock() }
        storedAges.append(age)
    }

    /// Called as the last thing a slow capture does.
    func captureReturned() {
        lock.lock(); defer { lock.unlock() }
        returnedCount += 1
    }

    var ages: [Double] {
        lock.lock(); defer { lock.unlock() }
        return storedAges
    }

    var returned: Int {
        lock.lock(); defer { lock.unlock() }
        return returnedCount
    }
}
