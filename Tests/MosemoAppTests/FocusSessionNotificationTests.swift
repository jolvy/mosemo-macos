import AppKit
import XCTest
import MosemoAPI
@testable import MosemoApp

@MainActor
final class FocusSessionNotificationTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_800_000_000)
    private let label = LabelCatalogEntry(id: UUID(), displayName: "비밀 라벨", archivedAt: nil)
    private let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
    private let deviceID = UUID()
    private let states = NotificationStateStore()
    private let service = NotificationFocusService()
    private var now: TimeInterval = 0
    private var linkedID: UUID?

    private func makeStore(_ notifier: FakeFocusNotifier) -> FocusSessionStore {
        let label = self.label
        return FocusSessionStore(
            fetchLabels: { [label] },
            service: service,
            stateStore: states,
            notifier: notifier,
            clock: { self.now },
            wallClock: { self.origin.addingTimeInterval(self.now) },
            activitySessionChanged: { self.linkedID = $0 }
        )
    }

    private func signIn(_ store: FocusSessionStore) throws -> FocusSessionViewModel {
        store.accountChanged(account, deviceID: deviceID)
        return try XCTUnwrap(store.current)
    }

    private func started(target: String = "00:00:00") async throws
        -> (FocusSessionStore, FocusSessionViewModel, FakeFocusNotifier) {
        let notifier = FakeFocusNotifier()
        let store = makeStore(notifier)
        let model = try signIn(store)
        await model.loadLabels()
        model.selectedLabelID = label.id
        model.description = "비밀 설명"
        model.timeInput = target
        await model.startPersisted()
        XCTAssertEqual(model.phase, .running)
        return (store, model, notifier)
    }

    private func post(_ name: Notification.Name) {
        NSWorkspace.shared.notificationCenter.post(name: name, object: NSWorkspace.shared)
    }

    private func sleepAndWake() {
        post(NSWorkspace.screensDidSleepNotification)
        post(NSWorkspace.screensDidWakeNotification)
    }

    func testPermissionIsRequestedWhenASessionStarts() async throws {
        let notifier = FakeFocusNotifier()
        let store = makeStore(notifier)
        let model = try signIn(store)
        XCTAssertEqual(notifier.permissionRequests, 0)
        await model.startPersisted()
        XCTAssertEqual(notifier.permissionRequests, 1)
    }

    func testOneNotificationWhenTheLastAutomaticCauseResolves() async throws {
        let (store, model, notifier) = try await started()
        post(NSWorkspace.willSleepNotification)
        post(NSWorkspace.screensDidSleepNotification)
        post(NSWorkspace.didWakeNotification)
        XCTAssertTrue(notifier.sent.isEmpty)
        post(NSWorkspace.screensDidWakeNotification)
        XCTAssertEqual(notifier.sent.map(\.actions), [[.resume, .end]])
        model.resume()
        XCTAssertEqual(notifier.sent.map(\.sessionID), [linkedID])
        withExtendedLifetime(store) {}
    }

    func testManualPauseSendsNothing() async throws {
        let (store, model, notifier) = try await started()
        model.pause()
        sleepAndWake()
        store.accountChanged(nil, deviceID: nil)
        store.accountChanged(account, deviceID: deviceID)
        XCTAssertTrue(notifier.sent.isEmpty)
    }

    func testSigningBackInNotifiesAboutThePausedSession() async throws {
        let (store, _, notifier) = try await started()
        store.accountChanged(nil, deviceID: nil)
        XCTAssertTrue(notifier.sent.isEmpty)
        store.accountChanged(account, deviceID: deviceID)
        XCTAssertEqual(notifier.sent.count, 1)
    }

    func testRestoringNotifiesOnceWithActionsForThePhase() async throws {
        for review in [false, true] {
            try states.deleteAll(accountID: account.id)
            let (first, model, _) = try await started()
            if review { model.end() } else { first.applicationWillTerminate() }
            let notifier = FakeFocusNotifier()
            let store = makeStore(notifier)
            _ = try signIn(store)
            store.accountChanged(account, deviceID: deviceID)
            sleepAndWake()
            XCTAssertEqual(notifier.sent.map(\.actions), [review ? [.end] : [.resume, .end]])
            for text in notifier.sent.map(\.body) {
                XCTAssertFalse(text.contains("비밀"))
            }
        }
    }

    func testResumeActionResumesAndClearsTheNotification() async throws {
        let (store, model, notifier) = try await started()
        let id = try XCTUnwrap(linkedID)
        sleepAndWake()
        notifier.onAction?(.resume, id)
        XCTAssertEqual(model.phase, .running)
        XCTAssertEqual(linkedID, id)
        XCTAssertFalse(notifier.isShowing)
        XCTAssertFalse(store.focusPageRequested)
    }

    func testEndActionShowsTheCompletionScreen() async throws {
        let (store, model, notifier) = try await started()
        let id = try XCTUnwrap(linkedID)
        sleepAndWake()
        notifier.onAction?(.end, id)
        XCTAssertEqual(model.phase, .review)
        XCTAssertTrue(store.focusPageRequested)
        XCTAssertFalse(notifier.isShowing)
    }

    func testResumingOrEndingInTheAppClearsTheNotification() async throws {
        for end in [false, true] {
            try states.deleteAll(accountID: account.id)
            let (store, model, notifier) = try await started()
            sleepAndWake()
            XCTAssertTrue(notifier.isShowing)
            if end { model.end() } else { model.resume() }
            XCTAssertFalse(notifier.isShowing)
            withExtendedLifetime(store) {}
        }
    }

    func testActionsOfAPastSessionChangeNothing() async throws {
        let (store, model, notifier) = try await started()
        model.pause()
        notifier.onAction?(.resume, UUID())
        notifier.onAction?(.end, UUID())
        XCTAssertEqual(model.phase, .paused)
        XCTAssertFalse(store.focusPageRequested)
    }

    func testActionThatLaunchedTheAppWaitsForTheRestoredSession() async throws {
        let (first, _, _) = try await started()
        let id = try XCTUnwrap(linkedID)
        first.applicationWillTerminate()
        let notifier = FakeFocusNotifier()
        let store = makeStore(notifier)
        store.accountChanged(nil, deviceID: nil)
        notifier.onAction?(.resume, id)
        let model = try signIn(store)
        XCTAssertEqual(model.phase, .running)
        XCTAssertTrue(notifier.sent.isEmpty)
    }

    func testLaunchActionIsDroppedWhenRestoringEndsAtTheLoginScreen() async throws {
        let (first, _, _) = try await started()
        let id = try XCTUnwrap(linkedID)
        first.applicationWillTerminate()
        let notifier = FakeFocusNotifier()
        let store = makeStore(notifier)
        let client = AuthClient(currentAccountResult: .failure(.authenticationRequired),
                                registrationResult: .success(Device(id: deviceID)),
                                authenticationResult: .success(account))
        let auth = AuthCoordinator(client: client, deviceRegistrationStateStore: MemoryDeviceRegistrationStateStore())
        let collector = CollectorViewModel(
            environment: CollectorObservationEnvironment(isAccessibilityTrusted: { false }, initialTrackingEnabled: false),
            startAutomatically: false
        )
        store.observe(auth: auth, collector: collector)
        notifier.onAction?(.resume, id)
        for _ in 0..<200 where !auth.hasFinishedRestoringSession { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(auth.account)

        await auth.exchangeAuthorizationCode("code", codeVerifier: "verifier", using: client)

        XCTAssertEqual(store.current?.phase, .paused)
    }

    func testMenuShowsStateTimeAndActions() async throws {
        let (store, model, _) = try await started(target: "00:20:00")
        now = 10
        model.tick()
        XCTAssertEqual(model.menuStatus, .init(title: "진행 중", time: "00:19:50", actions: []))
        model.pause()
        XCTAssertEqual(model.menuStatus, .init(title: "일시정지", time: "00:19:50", actions: [.resume, .end]))
        store.endSessionFromMenu()
        XCTAssertEqual(model.menuStatus, .init(title: "완료 대기", time: "00:00:10", actions: []))
        XCTAssertTrue(store.focusPageRequested)
        await model.loadLabels()
        model.selectedLabelID = label.id
        await model.completePersisted()
        XCTAssertNil(model.menuStatus)
    }

    func testMenuBarIconPriority() {
        let icon = MenuBarIcon.name
        XCTAssertEqual(icon(true, .paused, false), "arrow.down.circle")
        XCTAssertEqual(icon(false, .paused, true), "playpause.circle")
        XCTAssertEqual(icon(false, .paused, false), "playpause.circle")
        XCTAssertEqual(icon(false, .running, true), "scope")
        XCTAssertEqual(icon(false, .review, false), "pause.circle")
        XCTAssertEqual(icon(false, nil, true), "scope")
        XCTAssertEqual(icon(false, nil, false), "pause.circle")
    }
}

@MainActor
private final class FakeFocusNotifier: FocusSessionNotifying {
    var onAction: ((FocusSessionAction, UUID) -> Void)?
    private(set) var permissionRequests = 0
    private(set) var sent: [(sessionID: UUID, body: String, actions: [FocusSessionAction])] = []
    private(set) var isShowing = false

    func requestPermission() { permissionRequests += 1 }
    func send(sessionID: UUID, body: String, actions: [FocusSessionAction]) {
        sent.append((sessionID, body, actions))
        isShowing = true
    }
    func clear() { isShowing = false }
}

private final class NotificationStateStore: FocusSessionStateStoring, @unchecked Sendable {
    private var sessions: [[UUID]: StoredFocusSession] = [:]
    func load(accountID: UUID, deviceID: UUID) throws -> StoredFocusSession? { sessions[[accountID, deviceID]] }
    func save(_ session: StoredFocusSession) throws { sessions[[session.accountID, session.deviceID]] = session }
    func delete(accountID: UUID, deviceID: UUID) throws { sessions[[accountID, deviceID]] = nil }
    func deleteAll(accountID: UUID) throws { sessions = sessions.filter { $0.key[0] != accountID } }
}

private actor NotificationFocusService: FocusSessionServing {
    func startFocusSession(id: UUID, deviceID: UUID, startedAt: Date, targetSeconds: Int) async throws -> FocusSessionRecord {
        FocusSessionRecord(id: id, deviceID: deviceID, startedAt: startedAt, endedAt: nil, targetSeconds: targetSeconds, workSeconds: nil, labelID: nil, description: "")
    }

    func completeFocusSession(id: UUID, endedAt: Date, workSeconds: Int, pauses: [FocusSessionPause], labelID: UUID, description: String) async throws -> FocusSessionRecord {
        FocusSessionRecord(id: id, deviceID: UUID(), startedAt: endedAt, endedAt: endedAt, targetSeconds: 0, workSeconds: workSeconds, labelID: labelID, description: description)
    }

    func listFocusSessions(date: TimelineDate) async throws -> [FocusSessionRecord] { [] }
}
