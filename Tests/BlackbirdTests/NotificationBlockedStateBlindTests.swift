import XCTest
import Combine
import ObjectiveC
import UserNotifications
@testable import Blackbird

/// Blind tests for `NotificationPresenter.isBlockedByMacOS` and
/// `refreshPermission()`, written from the contract only.
///
/// The real notification centre is unreachable from an xctest host, so
/// `UNUserNotificationCenter.current()` is swizzled to a fake whose permission
/// the test flips (same rig as `NotificationAuthRefreshBlindTests`).
///
/// Cost: one presenter per test, a few strings, no windows, no PTY. Every wait
/// for a change is bounded at 6 s and normally takes milliseconds; "nothing
/// changes" checks settle for 0.3 s. About 11 s in all.
final class NotificationBlockedStateBlindTests: XCTestCase {

    override class func setUp() {
        super.setUp()
        TestHostTermination.shared.register()
    }

    private var restoreCenter: (() -> Void)?
    private var system: BlockedStateFakeSystem { BlockedStateFakeSystem.shared }

    override func setUpWithError() throws {
        try super.setUpWithError()
        system.reset(status: .notDetermined, onRequest: .allow)
        restoreCenter = try BlockedStateCenterSeam.install(system.center)
    }

    override func tearDown() {
        restoreCenter?()
        restoreCenter = nil
        system.reset(status: .notDetermined, onRequest: .allow)
        super.tearDown()
    }

    // MARK: - Helpers

    @discardableResult
    private func spin(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        return condition()
    }

    /// Runs the main loop long enough for any reply in flight to land.
    private func settle() {
        spin(timeout: 0.3) { false }
    }

    /// Waits for the flag to reach `expected`, then checks that it stays there.
    private func assertBlocked(
        _ presenter: NotificationPresenter,
        _ expected: Bool,
        _ why: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        spin(timeout: 6) { presenter.isBlockedByMacOS == expected }
        settle()
        XCTAssertEqual(presenter.isBlockedByMacOS, expected,
                       "\(why); centre calls: \(system.callLog)", file: file, line: line)
    }

    /// Refreshes and waits until macOS has actually been asked.
    private func refresh(_ presenter: NotificationPresenter, file: StaticString = #filePath, line: UInt = #line) {
        let reads = system.settingsReads
        presenter.refreshPermission()
        XCTAssertTrue(spin(timeout: 6) { self.system.settingsReads > reads },
                      "refreshPermission must read the live status", file: file, line: line)
    }

    private func post(_ presenter: NotificationPresenter, _ body: String) {
        presenter.post(TerminalNotification(title: "Build", body: body))
    }

    /// A post whose permission request macOS refuses with an error.
    private func makePresenterBlockedByFailedRequest() -> NotificationPresenter {
        system.reset(status: .notDetermined, onRequest: .fail)
        let presenter = NotificationPresenter(systemCenterAvailable: true)
        post(presenter, "refused")
        assertBlocked(presenter, true, "notificationsNotAllowed means macOS is blocking us")
        return presenter
    }

    // MARK: - refreshPermission

    func test_refresh_followsTheLiveStatus_withoutEverPrompting() {
        system.reset(status: .denied, onRequest: .allow)
        let presenter = NotificationPresenter(systemCenterAvailable: true)
        XCTAssertFalse(presenter.isBlockedByMacOS, "unblocked until macOS says otherwise")

        // Each unblocked status is reached from a blocked one, so the flag has to move.
        let unblocked: [UNAuthorizationStatus] = [.authorized, .provisional, .notDetermined]
        for status in unblocked {
            system.setStatus(.denied)
            refresh(presenter)
            assertBlocked(presenter, true, "denied")
            system.setStatus(status)
            refresh(presenter)
            assertBlocked(presenter, false, "status \(status.rawValue)")
        }
        XCTAssertEqual(system.requestCount, 0, "a refresh must never show the permission prompt")
    }

    func test_refresh_doesNotWaitForTheReply() {
        system.reset(status: .denied, onRequest: .allow)
        let presenter = NotificationPresenter(systemCenterAvailable: true)
        presenter.refreshPermission()
        // Main has not run its loop yet, so an asynchronous reply cannot have landed.
        XCTAssertFalse(presenter.isBlockedByMacOS, "the reply must arrive asynchronously")
        assertBlocked(presenter, true, "and then be applied")
    }

    func test_refresh_neverAskedYet_isNotBlocked() {
        let presenter = NotificationPresenter(systemCenterAvailable: true)
        refresh(presenter)
        assertBlocked(presenter, false, "macOS simply has no decision yet")
        XCTAssertEqual(system.requestCount, 0, "a refresh must never show the permission prompt")
    }

    /// Settings opened while the prompt is still on screen.
    func test_refresh_duringThePrompt_neitherBlocksNorLosesTheQueuedPost() {
        system.reset(status: .notDetermined, onRequest: .hold)
        let presenter = NotificationPresenter(systemCenterAvailable: true)
        post(presenter, "queued")
        XCTAssertTrue(spin(timeout: 6) { self.system.requestCount == 1 }, "precondition: the prompt is up")

        refresh(presenter)
        assertBlocked(presenter, false, "an unanswered prompt is not a refusal")

        system.answerHeldPrompt(allow: true)
        spin(timeout: 6) { !self.system.delivered.isEmpty }
        settle()
        XCTAssertEqual(system.delivered, ["queued"], "centre calls: \(system.callLog)")
        XCTAssertFalse(presenter.isBlockedByMacOS)
        XCTAssertEqual(system.requestCount, 1, "one prompt")
    }

    // MARK: - Request outcomes

    func test_failedRequest_staysBlockedWhileUndetermined_untilAuthorized() {
        let presenter = makePresenterBlockedByFailedRequest()
        XCTAssertEqual(system.currentStatus(), .notDetermined, "precondition: a failure records no decision")

        let changes = FlagRecorder(presenter)
        refresh(presenter)
        assertBlocked(presenter, true, "undetermined after a failed request is still blocked")
        XCTAssertEqual(changes.values, [true], "without flickering to unblocked")

        system.setStatus(.authorized)
        refresh(presenter)
        assertBlocked(presenter, false, "the user enabled notifications")
    }

    func test_refusedRequest_isBlocked() {
        system.reset(status: .notDetermined, onRequest: .deny)
        let presenter = NotificationPresenter(systemCenterAvailable: true)
        post(presenter, "refused")
        assertBlocked(presenter, true, "granted=false without an error is a refusal")
        XCTAssertEqual(system.added, [], "nothing is handed over while refused")
    }

    /// A failure must not mute later posts: the next one asks again.
    func test_laterPostAfterAFailure_asksAgain_andAGrantUnblocks() {
        let presenter = makePresenterBlockedByFailedRequest()
        XCTAssertEqual(system.requestCount, 1, "precondition: asked once")

        system.setOnRequest(.allow)
        post(presenter, "second")
        spin(timeout: 6) { !self.system.delivered.isEmpty }
        XCTAssertEqual(system.requestCount, 2, "the second post must ask again")
        XCTAssertEqual(system.delivered, ["second"], "centre calls: \(system.callLog)")
        assertBlocked(presenter, false, "granted")
    }

    /// Only `UNError.notificationsNotAllowed` is a refusal. A broken connection
    /// says nothing about the permission, so Settings must not claim it is off.
    func test_requestFailingForAnotherReason_isNotBlocked_andTheNextPostAsksAgain() {
        let unrelated: [(domain: String, code: Int)] = [
            (NSCocoaErrorDomain, 4097),  // broken XPC connection
            (NSCocoaErrorDomain, UNError.Code.notificationsNotAllowed.rawValue),  // right code, wrong domain
            (UNErrorDomain, UNError.Code.notificationInvalidNoDate.rawValue),  // right domain, wrong code
        ]
        for (domain, code) in unrelated {
            let why = "\(domain) \(code)"
            system.reset(status: .notDetermined, onRequest: .failOtherwise(domain: domain, code: code))
            let presenter = NotificationPresenter(systemCenterAvailable: true)
            let changes = FlagRecorder(presenter)

            post(presenter, "lost")
            XCTAssertTrue(spin(timeout: 6) { self.system.requestCount == 1 && presenter.authState != .pending },
                          "\(why): precondition: the request failed; centre calls: \(system.callLog)")
            assertBlocked(presenter, false, "\(why): not a refusal")
            refresh(presenter)
            assertBlocked(presenter, false, "\(why): undetermined after an unrelated failure")

            system.setOnRequest(.allow)
            post(presenter, "second")
            spin(timeout: 6) { !self.system.delivered.isEmpty }
            XCTAssertEqual(system.requestCount, 2, "\(why): the next post must ask again")
            XCTAssertEqual(system.delivered, ["second"], "\(why): centre calls: \(system.callLog)")
            XCTAssertEqual(changes.values, [false], "\(why): never shown as blocked")
        }
    }

    // MARK: - Recovery through a delivered post

    func test_enabledAfterAFailedRequest_nextDeliveredPostUnblocks() {
        let presenter = makePresenterBlockedByFailedRequest()
        system.setStatus(.authorized)
        post(presenter, "after enabling")
        spin(timeout: 6) { !self.system.delivered.isEmpty }
        XCTAssertEqual(system.delivered, ["after enabling"], "centre calls: \(system.callLog)")
        assertBlocked(presenter, false, "a delivered post proves we are allowed")
    }

    func test_enabledAfterADenial_nextDeliveredPostUnblocks() {
        system.reset(status: .denied, onRequest: .deny)
        let presenter = NotificationPresenter(systemCenterAvailable: true)
        post(presenter, "denied #1")
        assertBlocked(presenter, true, "notifications are off in System Settings")
        post(presenter, "denied #2")
        assertBlocked(presenter, true, "and still off")
        XCTAssertEqual(system.added, [], "nothing is handed over while denied")

        system.setStatus(.authorized)
        post(presenter, "after enabling")
        spin(timeout: 6) { !self.system.delivered.isEmpty }
        XCTAssertEqual(system.delivered, ["after enabling"], "centre calls: \(system.callLog)")
        assertBlocked(presenter, false, "a delivered post proves we are allowed")
    }

    // MARK: - No system centre

    func test_withoutTheSystemCentre_refreshTouchesNothing() {
        system.reset(status: .denied, onRequest: .fail)
        let presenter = NotificationPresenter(systemCenterAvailable: false)
        presenter.refreshPermission()
        post(presenter, "recorded only")
        presenter.refreshPermission()
        settle()
        XCTAssertEqual(system.callLog, [], "the real centre crashes an unbundled process")
        XCTAssertFalse(presenter.isBlockedByMacOS)
    }

    // MARK: - Publishing

    /// The fake replies on a background queue, as macOS does; SwiftUI needs main.
    func test_changesArePublishedOnTheMainThread() {
        // Changes made by a refresh.
        system.reset(status: .denied, onRequest: .fail)
        let refreshed = NotificationPresenter(systemCenterAvailable: true)
        let refreshChanges = FlagRecorder(refreshed)
        refresh(refreshed)
        assertBlocked(refreshed, true, "denied")
        system.setStatus(.authorized)
        refresh(refreshed)
        assertBlocked(refreshed, false, "authorized")
        XCTAssertEqual(refreshChanges.values, [false, true, false])
        XCTAssertGreaterThanOrEqual(refreshChanges.willChangeCount, 2, "objectWillChange fires for each change")
        XCTAssertEqual(refreshChanges.offMainEvents, 0, "a refresh must publish on the main thread")

        // Changes made by the reply to a permission request.
        system.reset(status: .notDetermined, onRequest: .fail)
        let asked = NotificationPresenter(systemCenterAvailable: true)
        let requestChanges = FlagRecorder(asked)
        post(asked, "refused")
        assertBlocked(asked, true, "failed request")
        XCTAssertEqual(requestChanges.values, [false, true])
        XCTAssertGreaterThanOrEqual(requestChanges.willChangeCount, 1, "objectWillChange fires for the change")
        XCTAssertEqual(requestChanges.offMainEvents, 0, "a request reply must publish on the main thread")
    }
}

// MARK: - Observing the flag

/// Records what `$isBlockedByMacOS` and `objectWillChange` deliver, and where.
/// Locked because a regression would call it off the main thread.
private final class FlagRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Bool] = []
    private var willChanges = 0
    private var offMain = 0
    private var subscriptions: Set<AnyCancellable> = []

    init(_ presenter: NotificationPresenter) {
        presenter.objectWillChange.sink { [weak self] _ in
            self?.note(nil)
        }.store(in: &subscriptions)
        presenter.$isBlockedByMacOS.sink { [weak self] value in
            self?.note(value)
        }.store(in: &subscriptions)
    }

    private func note(_ value: Bool?) {
        let onMain = Thread.isMainThread
        lock.lock(); defer { lock.unlock() }
        if !onMain { offMain += 1 }
        guard let value else {
            willChanges += 1
            return
        }
        // Re-publishing the same value is allowed; only changes matter here.
        if seen.last != value { seen.append(value) }
    }

    /// The value on subscription, then each change.
    var values: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return seen
    }

    var willChangeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return willChanges
    }

    var offMainEvents: Int {
        lock.lock(); defer { lock.unlock() }
        return offMain
    }
}

// MARK: - Fake macOS notification system

private enum BlockedStateRequestOutcome {
    /// The user clicks Allow.
    case allow
    /// The user clicks Don't Allow.
    case deny
    /// macOS answers with `UNError.notificationsNotAllowed` and records nothing.
    case fail
    /// The request fails for a reason unrelated to the permission; records nothing.
    case failOtherwise(domain: String, code: Int)
    /// The prompt stays up until `answerHeldPrompt`.
    case hold
}

private struct BlockedStateRigError: Error, CustomStringConvertible {
    let description: String
}

/// Thread-safe model of macOS's permission switch and of what reached the user.
private final class BlockedStateFakeSystem: @unchecked Sendable {
    typealias RequestReply = @Sendable (Bool, (any Error)?) -> Void

    static let shared = BlockedStateFakeSystem()

    private let lock = NSLock()
    private var status: UNAuthorizationStatus = .notDetermined
    private var onRequest: BlockedStateRequestOutcome = .allow
    private var heldReply: RequestReply?
    private var requests = 0
    private var reads = 0
    private var addedBodies: [String] = []
    private var deliveredBodies: [String] = []
    private var calls: [String] = []
    private weak var storedDelegate: (any UNUserNotificationCenterDelegate)?

    /// Made without Swift's initializer chain, so it must never be deallocated.
    private(set) lazy var center: BlockedStateFakeCenter = {
        guard let made = class_createInstance(BlockedStateFakeCenter.self, 0) as? BlockedStateFakeCenter else {
            fatalError("could not instantiate BlockedStateFakeCenter")
        }
        return made
    }()

    func reset(status: UNAuthorizationStatus, onRequest: BlockedStateRequestOutcome) {
        lock.lock(); defer { lock.unlock() }
        self.status = status
        self.onRequest = onRequest
        heldReply = nil
        requests = 0
        reads = 0
        addedBodies = []
        deliveredBodies = []
        calls = []
    }

    func setStatus(_ newStatus: UNAuthorizationStatus) {
        lock.lock(); defer { lock.unlock() }
        status = newStatus
        calls.append("[system settings -> \(newStatus.rawValue)]")
    }

    func setOnRequest(_ outcome: BlockedStateRequestOutcome) {
        lock.lock(); defer { lock.unlock() }
        onRequest = outcome
    }

    func currentStatus() -> UNAuthorizationStatus {
        lock.lock(); defer { lock.unlock() }
        return status
    }

    func record(_ call: String) {
        lock.lock(); defer { lock.unlock() }
        calls.append(call)
    }

    func readStatus() -> UNAuthorizationStatus {
        lock.lock(); defer { lock.unlock() }
        reads += 1
        calls.append("getNotificationSettings -> \(status.rawValue)")
        return status
    }

    /// Replies from a background queue, like the real centre.
    func request(reply: @escaping RequestReply) {
        lock.lock(); defer { lock.unlock() }
        requests += 1
        let outcome: BlockedStateRequestOutcome = Self.allows(status) ? .allow : onRequest
        calls.append("requestAuthorization#\(requests) status=\(status.rawValue) -> \(outcome)")
        switch outcome {
        case .allow:
            if !Self.allows(status) { status = .authorized }
            Self.send(reply, granted: true, error: nil)
        case .deny:
            status = .denied
            Self.send(reply, granted: false, error: nil)
        case .fail:
            Self.send(reply, granted: false, error: NSError(
                domain: UNErrorDomain,
                code: UNError.Code.notificationsNotAllowed.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "Notifications are not allowed for this application"]
            ))
        case let .failOtherwise(domain, code):
            Self.send(reply, granted: false, error: NSError(domain: domain, code: code))
        case .hold:
            heldReply = reply
        }
    }

    func answerHeldPrompt(allow: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard let reply = heldReply else { return }
        heldReply = nil
        status = allow ? .authorized : .denied
        calls.append("[user answers the prompt: allow=\(allow)]")
        Self.send(reply, granted: allow, error: nil)
    }

    private static func allows(_ status: UNAuthorizationStatus) -> Bool {
        status == .authorized || status == .provisional
    }

    private static func send(_ reply: @escaping RequestReply, granted: Bool, error: NSError?) {
        DispatchQueue.global(qos: .userInitiated).async { reply(granted, error) }
    }

    /// macOS silently discards what is added without permission.
    func recordAdd(body: String) {
        lock.lock(); defer { lock.unlock() }
        addedBodies.append(body)
        if Self.allows(status) { deliveredBodies.append(body) }
        calls.append("add(\(body)) status=\(status.rawValue)")
    }

    var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    var settingsReads: Int {
        lock.lock(); defer { lock.unlock() }
        return reads
    }

    /// Bodies handed to `add`, allowed or not.
    var added: [String] {
        lock.lock(); defer { lock.unlock() }
        return addedBodies
    }

    /// Bodies that reached the user.
    var delivered: [String] {
        lock.lock(); defer { lock.unlock() }
        return deliveredBodies
    }

    var callLog: [String] {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    var delegate: (any UNUserNotificationCenterDelegate)? {
        get { lock.lock(); defer { lock.unlock() }; return storedDelegate }
        set { lock.lock(); defer { lock.unlock() }; storedDelegate = newValue }
    }
}

/// Settings snapshot answering from the fake permission status.
private final class BlockedStateFakeSettings: UNNotificationSettings {
    var snapshotRawStatus: Int = 0

    static func make(status: UNAuthorizationStatus) -> BlockedStateFakeSettings {
        guard let made = class_createInstance(BlockedStateFakeSettings.self, 0) as? BlockedStateFakeSettings else {
            fatalError("could not instantiate BlockedStateFakeSettings")
        }
        made.snapshotRawStatus = status.rawValue
        return made
    }

    private var setting: UNNotificationSetting {
        snapshotRawStatus >= UNAuthorizationStatus.authorized.rawValue ? .enabled : .disabled
    }

    override var authorizationStatus: UNAuthorizationStatus {
        UNAuthorizationStatus(rawValue: snapshotRawStatus) ?? .notDetermined
    }
    override var alertSetting: UNNotificationSetting { setting }
    override var soundSetting: UNNotificationSetting { setting }
    override var badgeSetting: UNNotificationSetting { setting }
    override var notificationCenterSetting: UNNotificationSetting { setting }
    override var lockScreenSetting: UNNotificationSetting { setting }
}

/// Fake `UNUserNotificationCenter`, made with `class_createInstance` because the
/// real class marks `init` unavailable.
private final class BlockedStateFakeCenter: UNUserNotificationCenter {
    private var system: BlockedStateFakeSystem { BlockedStateFakeSystem.shared }

    override var delegate: (any UNUserNotificationCenterDelegate)? {
        get { system.delegate }
        set { system.record("setDelegate"); system.delegate = newValue }
    }

    override func requestAuthorization(
        options: UNAuthorizationOptions = [],
        completionHandler: @escaping @Sendable (Bool, (any Error)?) -> Void
    ) {
        system.request(reply: completionHandler)
    }

    override func getNotificationSettings(
        completionHandler: @escaping @Sendable (UNNotificationSettings) -> Void
    ) {
        nonisolated(unsafe) let settings = BlockedStateFakeSettings.make(status: system.readStatus())
        DispatchQueue.global(qos: .userInitiated).async { completionHandler(settings) }
    }

    override func add(
        _ request: UNNotificationRequest,
        withCompletionHandler completionHandler: (@Sendable ((any Error)?) -> Void)? = nil
    ) {
        system.recordAdd(body: request.content.body)
        if let completionHandler {
            DispatchQueue.global(qos: .userInitiated).async { completionHandler(nil) }
        }
    }

    override func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        system.record("setNotificationCategories")
    }

    override func removeAllDeliveredNotifications() {
        system.record("removeAllDeliveredNotifications")
    }

    override func removeAllPendingNotificationRequests() {
        system.record("removeAllPendingNotificationRequests")
    }

    override func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        system.record("removeDeliveredNotifications")
    }

    override func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        system.record("removePendingNotificationRequests")
    }
}

/// Makes `UNUserNotificationCenter.current()` return the fake centre.
private enum BlockedStateCenterSeam {
    static func install(_ fake: BlockedStateFakeCenter) throws -> () -> Void {
        let selector = NSSelectorFromString("currentNotificationCenter")
        guard let method = class_getClassMethod(UNUserNotificationCenter.self, selector) else {
            throw BlockedStateRigError(description: "rig: +currentNotificationCenter not found")
        }
        let original = method_getImplementation(method)
        let block: @convention(block) (AnyObject) -> AnyObject = { _ in fake }
        let replacement = imp_implementationWithBlock(block)
        method_setImplementation(method, replacement)

        let restore: () -> Void = {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }
        // Verified before any presenter exists, so none can reach the real centre.
        guard UNUserNotificationCenter.current() === fake else {
            restore()
            throw BlockedStateRigError(description: "rig: UNUserNotificationCenter.current() is not the fake centre")
        }
        return restore
    }
}
