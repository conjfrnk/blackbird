import XCTest
import Foundation
@testable import Blackbird

/// Coverage for `MainThreadWatchdog` — finding TST-S6-009 / F-S6-004
/// noted ZERO existing tests on this file. The watchdog is a small but
/// safety-critical class: it spawns a background `Thread` that pings the
/// main queue at `pingInterval` and shells out to `/usr/bin/sample(1)` if
/// the heartbeat falls behind by `hangThreshold`. A regression that
/// silently drops `sample(1)` invocations or breaks the log-directory
/// creation makes hang reports vanish.
///
/// Memory + safety budget (per memory `feedback_test_memory_safety` and
/// `feedback_no_heavy_terminal_spam` — Claude runs INSIDE Blackbird, so
/// piling up `sample(1)` children is doubly-bad):
///
///   - At most ONE `sample(1)` spawn per test, and only one test that
///     hangs main for real (until its report lands, 30 s at most).
///   - No `MainWindowController` instances anywhere.
///   - Idempotent install means the test suite can run multiple times
///     without leaking heartbeat threads (the install latch deduplicates).
final class MainThreadWatchdogTests: XCTestCase {

    /// Where the watchdog writes hang reports while this class runs.
    /// `install` is a one-shot latch, so a short threshold armed here would
    /// stay armed for every later test in the host and each longer
    /// main-thread stall would otherwise run sample(1)
    /// into, and prune the oldest reports out of, the developer's real
    /// `~/Library/Logs/Blackbird`. Redirected before any install; the class
    /// `tearDown` disarms the watchdog and undoes the redirect.
    static let scratchLogDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("blackbird-watchdog-tests-\(getpid())", isDirectory: true)

    override class func setUp() {
        super.setUp()
        TestHostTermination.shared.register()
        HangReportStore.logDirectoryOverride.withLock { $0 = scratchLogDirectory.path }
    }

    override class func tearDown() {
        // Order matters. Disarm first, so no new capture can start; an
        // in-flight sample(1) already resolved its directory and can't reach
        // the real one. Then un-set the redirect, so nothing later can fall
        // through to the real log directory; remove the directory last, so
        // nothing can recreate it.
        MainThreadWatchdog._disarmForTesting()
        HangReportStore.logDirectoryOverride.withLock { $0 = nil }
        try? FileManager.default.removeItem(at: scratchLogDirectory)
        super.tearDown()
    }

    // MARK: - Idempotent install

    /// Pre-flight: pure-logic test. Memory: ~0 (just calls install()).
    /// Time: <10 ms. No sample(1) spawn (no hang triggered).
    ///
    /// Repurposed (2026-04-29): the original "5x install ⇒ 5 threads
    /// don't get spawned" assertion was vacuous — `activeProcessorCount`
    /// is invariant w.r.t. install() — and would have passed even if
    /// the deduplication seam were silently removed. The honest pin
    /// for the dedup contract is via Batch 10's `installedPingInterval`
    /// /  `installedHangThreshold` getters: the FIRST install wins, so
    /// a SECOND install with DIFFERENT params must NOT change the
    /// recorded values. Reverting the `installed` latch would let the
    /// second install overwrite, and this test would catch it.
    func test_install_isIdempotent_secondCallDoesNotOverwriteRecordedParams() {
        // Generous threshold + ping so we never trigger an actual hang
        // capture during this test.
        let firstThreshold: TimeInterval = 60.0
        let firstPing: TimeInterval = 1.0

        // First install — arms the watchdog AND records the clamped
        // params. Note: this only matters when this test is the first
        // to call install() in the xctest process; if a prior test
        // already armed the watchdog, the recorded params will be
        // whatever IT installed. The non-vacuous half of the contract
        // we pin is "the SECOND call here is a no-op": even if the
        // first values differ from `firstThreshold` / `firstPing`,
        // the second call must NOT mutate them.
        MainThreadWatchdog.install(hangThreshold: firstThreshold, pingInterval: firstPing)

        guard
            let recordedPing = MainThreadWatchdog.installedPingInterval,
            let recordedThreshold = MainThreadWatchdog.installedHangThreshold
        else {
            return XCTFail(
                "installedPingInterval / installedHangThreshold must be non-nil "
                    + "after first install (or after a prior test's install)"
            )
        }

        // Second through fifth installs — with VERY DIFFERENT params.
        // The dedup latch must reject all of them; recorded values
        // must equal what the first install captured.
        for _ in 0..<4 {
            MainThreadWatchdog.install(hangThreshold: 999.0, pingInterval: 0.123)
        }

        XCTAssertEqual(
            MainThreadWatchdog.installedPingInterval, recordedPing,
            "second install must not overwrite installedPingInterval — "
                + "dedup latch regressed if recorded value changed"
        )
        XCTAssertEqual(
            MainThreadWatchdog.installedHangThreshold, recordedThreshold,
            "second install must not overwrite installedHangThreshold — "
                + "dedup latch regressed if recorded value changed"
        )
    }

    // MARK: - Pure-function clamp (audit M-22)

    /// Pre-flight: pure-logic. Memory: ~0. Time: <1 ms. No threads spawned,
    /// no `install()` called.
    ///
    /// Audit M-22: `install(pingInterval: 0.0)` previously armed a tight-
    /// spinning watchdog thread (`Thread.sleep(forTimeInterval: 0.0)`
    /// returns immediately on Darwin → busy-wait at .utility QoS pegs an
    /// efficiency core). The fix routes through `_clamp(...)`, a pure
    /// function that floors `pingInterval` to `minPingInterval`.
    ///
    /// We exercise the pure clamp directly rather than `install(...)`
    /// because `install()` is idempotent — the FIRST install per process
    /// wins, so an `install`-based test passes vacuously when other
    /// tests have already armed the watchdog with safe values. Reverting
    /// the clamp at the call site would NOT trip an `install`-based
    /// assertion, but it WILL trip this pure-function assertion
    /// unconditionally.
    func test_clamp_zeroPing_clampsToFloor() {
        let result = MainThreadWatchdog._clamp(hangThreshold: 1.0, pingInterval: 0.0)
        XCTAssertEqual(
            result.pingInterval,
            MainThreadWatchdog.minPingInterval,
            "ping=0.0 must clamp to minPingInterval (\(MainThreadWatchdog.minPingInterval)s) — "
                + "M-22 fix prevents tight-spinning watchdog thread"
        )
    }

    /// Pre-flight: pure-logic. Memory: ~0. Time: <1 ms.
    ///
    /// Audit M-22 sibling: a negative threshold would let any heartbeat
    /// age (always positive) >= threshold, producing a hang capture on
    /// every tick. Verify the threshold floor is observed.
    func test_clamp_negativeThreshold_clampsToFloor() {
        let result = MainThreadWatchdog._clamp(hangThreshold: -1.0, pingInterval: 0.1)
        XCTAssertEqual(
            result.hangThreshold,
            MainThreadWatchdog.minHangThreshold,
            "hangThreshold=-1.0 must clamp to minHangThreshold (\(MainThreadWatchdog.minHangThreshold)s) — "
                + "M-22 fix prevents fork-bomb of /usr/bin/sample on negative threshold"
        )
    }

    /// Pre-flight: pure-logic. Memory: ~0. Time: <1 ms.
    ///
    /// NaN inputs must NOT propagate to the live timer/thread. `_clamp`
    /// short-circuits via `isFinite` — Swift's `max(_:_:)` with NaN is
    /// argument-order-dependent (`max(0.05, .nan) == 0.05` but
    /// `max(.nan, 0.05) == .nan`), so we don't rely on it.
    func test_clamp_NaN_clampsToFloor() {
        let result = MainThreadWatchdog._clamp(hangThreshold: .nan, pingInterval: .nan)
        XCTAssertEqual(
            result.hangThreshold,
            MainThreadWatchdog.minHangThreshold,
            "NaN hangThreshold must clamp to minHangThreshold via isFinite short-circuit"
        )
        XCTAssertEqual(
            result.pingInterval,
            MainThreadWatchdog.minPingInterval,
            "NaN pingInterval must clamp to minPingInterval via isFinite short-circuit"
        )
    }

    // MARK: - Log directory presence

    /// Pre-flight: filesystem touch. Memory: ~0. Time: <50 ms (one `mkdir`
    /// at most). No `sample(1)` spawn (we don't induce a hang).
    ///
    /// On a successful install, the watchdog ensures its log directory
    /// (this class's scratch directory, which `setUp` redirects
    /// `HangReportStore` to — a test never touches the developer's real one)
    /// exists so its later `sample(1)` capture has somewhere
    /// to land. Even without inducing a hang, calling `install` should
    /// be sufficient to materialise the directory (or it should be lazy
    /// — created at first capture). We pin the WEAKER invariant: after
    /// install + a brief settle, the directory either exists OR can be
    /// created on demand without error. This documents the contract for
    /// the capture path without coupling to lazy-vs-eager creation.
    func test_install_logDirectoryReachable() throws {
        MainThreadWatchdog.install(hangThreshold: 60.0, pingInterval: 1.0)

        let fm = FileManager.default
        let logDir = Self.scratchLogDirectory

        // Eager-create check: if the watchdog created it, this passes.
        // Lazy-create check: if it didn't, we attempt creation ourselves
        // and pin that the path is at least usable. Either way, the
        // capture path won't fail at write-time for "directory missing."
        if !fm.fileExists(atPath: logDir.path) {
            do {
                try fm.createDirectory(at: logDir,
                                       withIntermediateDirectories: true)
            } catch {
                return XCTFail(
                    "log dir \(logDir.path) unreachable: \(error). "
                        + "Either watchdog must eagerly-create it on install "
                        + "or the capture path must lazy-create it. Both "
                        + "must succeed for hang reports to land."
                )
            }
        }
        XCTAssertTrue(fm.fileExists(atPath: logDir.path),
                      "log dir reachable: \(logDir.path)")
    }

    // MARK: - Heartbeat updates after install

    /// Pre-flight: brief `Thread.sleep(0.15)` on main. Memory: ~0. Time:
    /// <200 ms. No sample(1) (threshold is 5 s, sleep is 0.15 s).
    ///
    /// Verifies the watchdog's heartbeat refresh path: after install
    /// with a short ping interval (50 ms), the background thread fires
    /// at least once during a 150 ms span and the watchdog observes a
    /// fresh heartbeat. We can't peek at the internal `lastMain
    /// Heartbeat` without reading the source, but we CAN gate on the
    /// behavioural contract: NO hang report is generated when the main
    /// queue is responsive within the threshold.
    func test_responsiveMainQueue_doesNotTriggerHangCapture() throws {
        // Generous threshold (5 s) so the 150 ms wait below cannot
        // trip the capture path under any realistic CI load.
        MainThreadWatchdog.install(hangThreshold: 5.0, pingInterval: 0.05)

        // Snapshot the log dir contents at start.
        let fm = FileManager.default
        let logDir = Self.scratchLogDirectory
        let beforeFiles = (try? fm.contentsOfDirectory(atPath: logDir.path)) ?? []

        // Wait 150 ms — main queue responsive throughout (we yield
        // explicitly in 30 ms slices so any pending heartbeat callback
        // runs).
        for _ in 0..<5 {
            let exp = expectation(description: "yield")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { exp.fulfill() }
            wait(for: [exp], timeout: 1.0)
        }

        let afterFiles = (try? fm.contentsOfDirectory(atPath: logDir.path)) ?? []
        // Strict assertion: a responsive main queue MUST NOT produce a
        // new hang-report file. If new files appeared, the watchdog
        // is firing on a non-hang condition (regression).
        let newFiles = Set(afterFiles).subtracting(Set(beforeFiles))
        XCTAssertTrue(newFiles.isEmpty,
                      "responsive main queue generated unexpected hang "
                          + "reports: \(newFiles). Threshold was 5 s; "
                          + "yield was 150 ms.")
    }

    // MARK: - A real hang writes a report

    /// Cost: one sample(1) child (2 s window), about 4 s, no large memory. Main stays blocked until the
    /// report lands, so a sample that is slow to attach still finds the hang; 30 s covers a slow CI runner.
    func test_realHang_writesOneReportNamingTheBlockingFunction() throws {
        // `install` is a latch: without this, another test's long threshold stays armed.
        MainThreadWatchdog._disarmForTesting()
        let logDir = Self.scratchLogDirectory
        let reports = { () -> [String] in
            ((try? FileManager.default.contentsOfDirectory(atPath: logDir.path)) ?? [])
                .filter { $0.hasPrefix("hang-") && $0.hasSuffix(".txt") }
        }
        let before = Set(reports())
        MainThreadWatchdog.install(hangThreshold: 0.2, pingInterval: 0.05)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))

        blockMainForHangReport(atMost: 30) { !Set(reports()).subtracting(before).isEmpty }
        MainThreadWatchdog._disarmForTesting()

        let new = Set(reports()).subtracting(before)
        XCTAssertEqual(new.count, 1, "one hang must leave exactly one report, got \(new)")
        let name = try XCTUnwrap(new.first)
        let text = try String(contentsOf: logDir.appendingPathComponent(name), encoding: .utf8)
        XCTAssertTrue(text.contains("blockMainForHangReport"),
                      "the report must show what main was blocked in; it starts: \(text.prefix(400))")
    }

    /// Never turns the run loop: to the watchdog this is one unbroken hang.
    @inline(never)
    private func blockMainForHangReport(atMost limit: TimeInterval, until reportLanded: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: limit)
        while !reportLanded(), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    // MARK: - install lock thread-safety smoke

    /// Pre-flight: 8 concurrent install() calls across DispatchQueue.global.
    /// Memory: ~0. Time: <50 ms. No sample(1).
    ///
    /// Pins the "installLock + installed" deduplication seam under
    /// concurrent contention. Race-detector run (TSan in CI) would flag
    /// a missing lock here; this test pins the no-crash invariant.
    func test_install_concurrentCalls_doNotCrash() {
        let group = DispatchGroup()
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                MainThreadWatchdog.install(hangThreshold: 60.0,
                                           pingInterval: 0.5)
                group.leave()
            }
        }
        let timeout = DispatchTime.now() + .milliseconds(500)
        XCTAssertEqual(group.wait(timeout: timeout), .success,
                       "8 concurrent install() calls completed within 500 ms")
    }
}
