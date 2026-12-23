import XCTest
import AppKit
@testable import Blackbird

/// Blind tests for the "AppKit renamed its tab bar" warning, written from the
/// contract only: AppKit hosts the private NSTabBar in the selected tab's
/// window alone, so finding none in a background tab means nothing.
///
/// Cost: the table is pure. The real-window test is opt-in
/// (`BB_RUN_WINDOW_LIFECYCLE_TESTS=1`, in its own process): two headless
/// controllers without shells, a few MB each, about 10 s of run loop.
@MainActor
final class NativeStripCanaryBlindTests: XCTestCase {

    override class func setUp() {
        super.setUp()
        TestHostTermination.shared.register()
    }

    func test_nativeStripIsMissing_onlyInTheSelectedTabOfARealGroup() {
        var reported: [String] = []
        for matches in [0, 1, 2] {
            for tabCount in [0, 1, 2, 3, 9] {
                for isSelectedTab in [false, true] where TabGroupObserver.nativeStripIsMissing(
                    matches: matches, tabCount: tabCount, isSelectedTab: isSelectedTab
                ) {
                    reported.append("matches=\(matches) tabs=\(tabCount) selected=\(isSelectedTab)")
                }
            }
        }
        XCTAssertEqual(reported, [
            "matches=0 tabs=2 selected=true",
            "matches=0 tabs=3 selected=true",
            "matches=0 tabs=9 selected=true",
        ])
    }

    #if DEBUG
    /// Merged, shown windows must never be closed or ordered out: that poisons a
    /// deferred CoreAnimation transaction which later crashes the host.
    private static var parkedControllers: [MainWindowController] = []

    private func makeParkedController() throws -> MainWindowController {
        guard let controller = MainWindowController.makeForTesting(stubSession: .makeHeadlessForTests()) else {
            throw XCTSkip("no Metal device (CI virtual display) — makeForTesting returned nil; skipping")
        }
        Self.parkedControllers.append(controller)
        return controller
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    /// AppKit's tab-bar views in the controller's window, topmost only and
    /// without Blackbird's own strip.
    private func nativeStrips(of controller: MainWindowController) -> [NSView] {
        guard let root = controller.window?.contentView?.superview else { return [] }
        let ownStrip = controller.titlebarTabBar?.view
        var found: [NSView] = []
        var pending: [NSView] = [root]
        while let view = pending.popLast() {
            if view === ownStrip { continue }
            if String(describing: type(of: view)).contains("TabBar") {
                found.append(view)
            } else {
                pending.append(contentsOf: view.subviews)
            }
        }
        return found
    }

    func test_switchingTabs_neverWarnsAboutAMissingStrip() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["BB_RUN_WINDOW_LIFECYCLE_TESTS"] != "1",
            "set BB_RUN_WINDOW_LIFECYCLE_TESTS=1 to run real-window lifecycle tests in isolation"
        )
        let c1 = try makeParkedController()
        let c2 = try makeParkedController()
        let w1 = try XCTUnwrap(c1.window)
        let w2 = try XCTUnwrap(c2.window)
        // Before the merge: joining the group is a transition too.
        let warningsBefore = TabGroupObserver.missingStripWarningsForTesting

        w1.setFrame(NSRect(x: 200, y: 200, width: 800, height: 480), display: true)
        c1.showWindow(nil)
        w1.orderFront(nil)
        w1.addTabbedWindow(w2, ordered: .above)
        w2.makeKeyAndOrderFront(nil)
        pump(0.4)
        c1.refreshTabBar()
        c2.refreshTabBar()
        pump(0.2)
        guard let group = w1.tabGroup, group.windows.count == 2 else {
            throw XCTSkip("headless host refused to form a tab group")
        }

        // Faster than the deferred check, so tabs lose selection while one is pending.
        for (index, pause) in [0.05, 0.1, 0.05, 0.1, 0.4, 0.4].enumerated() {
            let target = index.isMultiple(of: 2) ? w1 : w2
            group.selectedWindow = target
            pump(pause)
            guard group.selectedWindow === target else {
                throw XCTSkip("headless host refused to switch tabs")
            }
        }

        // The check may run up to 1.5 s after the last switch.
        pump(4.5)
        XCTAssertEqual(TabGroupObserver.missingStripWarningsForTesting, warningsBefore,
                       "ordinary tab switches must not claim the native strip is missing")

        // Now make it true, or a canary that never fires would pass the check above.
        let selected = group.selectedWindow === w1 ? c1 : c2
        let warningsQuiet = TabGroupObserver.missingStripWarningsForTesting
        let removed = nativeStrips(of: selected)
        for strip in removed { strip.removeFromSuperview() }
        selected.refreshTabBar()
        let deadline = Date(timeIntervalSinceNow: 3)
        while TabGroupObserver.missingStripWarningsForTesting == warningsQuiet, Date() < deadline {
            pump(0.05)
        }
        guard nativeStrips(of: selected).isEmpty else {
            throw XCTSkip("headless host restored the native tab strip")
        }
        XCTAssertGreaterThan(TabGroupObserver.missingStripWarningsForTesting, warningsQuiet,
                             "the selected tab has no native strip (\(removed.count) removed) and nothing warned")
    }
    #endif
}
