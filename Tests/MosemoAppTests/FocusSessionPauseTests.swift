import AppKit
import SwiftUI
import XCTest
import MosemoAPI
@testable import MosemoApp

private let pauseNotifications: [(pause: Notification.Name, resume: Notification.Name)] = [
    (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
    (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
    (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification),
]

@MainActor
final class FocusSessionPauseTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_800_000_000)
    private let label = LabelCatalogEntry(id: UUID(), displayName: "개발", archivedAt: nil)
    private var now: TimeInterval = 0
    private var linkedID: UUID?
    private let service = GatedFocusService()

    private func makeStore() -> FocusSessionStore {
        let label = self.label
        return FocusSessionStore(
            fetchLabels: { [label] },
            service: service,
            clock: { self.now },
            wallClock: { self.origin.addingTimeInterval(self.now) },
            activitySessionChanged: { self.linkedID = $0 }
        )
    }

    private func makeAccount() -> Account {
        Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
    }

    private func post(_ name: Notification.Name) {
        NSWorkspace.shared.notificationCenter.post(name: name, object: NSWorkspace.shared)
    }

    private func startedModel(_ store: FocusSessionStore, account: Account) async throws -> FocusSessionViewModel {
        store.accountChanged(account, deviceID: UUID())
        let model = try XCTUnwrap(store.current)
        await model.loadLabels()
        model.selectedLabelID = label.id
        await model.startPersisted()
        XCTAssertEqual(model.phase, .running)
        return model
    }

    func testEveryAutomaticCausePausesAndResolvingItDoesNotResume() async throws {
        for cause in pauseNotifications {
            now = 0
            let store = makeStore()
            let model = try await startedModel(store, account: makeAccount())
            now = 10
            post(cause.pause)
            XCTAssertEqual(model.phase, .paused, cause.pause.rawValue)
            XCTAssertNil(linkedID)
            now = 100
            post(cause.resume)
            model.tick()
            XCTAssertEqual(model.phase, .paused)
            XCTAssertEqual(model.workSeconds, 10)
        }
    }

    func testOverlappingCausesKeepSessionPausedUntilUserResumes() async throws {
        let store = makeStore()
        let model = try await startedModel(store, account: makeAccount())
        let id = linkedID
        now = 10
        pauseNotifications.forEach { post($0.pause) }
        now = 50
        pauseNotifications.forEach { post($0.resume) }
        model.tick()
        XCTAssertEqual(model.workSeconds, 10)
        model.resume()
        XCTAssertEqual(linkedID, id)
        now = 55
        model.tick()
        XCTAssertEqual(model.workSeconds, 15)
    }

    func testCauseDuringPendingStartStartsPausedOnlyWhileItIsHeld() async throws {
        for resolved in [false, true] {
            let store = makeStore()
            store.accountChanged(makeAccount(), deviceID: UUID())
            let model = try XCTUnwrap(store.current)
            await service.holdNextStart()
            let starting = Task { await model.startPersisted() }
            await service.waitForHeldStart()
            post(NSWorkspace.screensDidSleepNotification)
            if resolved { post(NSWorkspace.screensDidWakeNotification) }
            await service.releaseStart()
            await starting.value
            XCTAssertEqual(model.phase, resolved ? .running : .paused)
            XCTAssertEqual(linkedID == nil, !resolved)
            post(NSWorkspace.screensDidWakeNotification)
        }
    }

    func testAccountSwitchKeepsEachSessionAndHidesItFromOthers() async throws {
        let store = makeStore()
        let first = makeAccount(), second = makeAccount()
        let model = try await startedModel(store, account: first)
        let id = linkedID
        now = 10
        store.accountChanged(nil, deviceID: nil)
        XCTAssertNil(store.current)
        XCTAssertNil(linkedID)
        XCTAssertEqual(model.phase, .paused)
        let other = try await startedModel(store, account: second)
        XCTAssertFalse(other === model)
        XCTAssertNotEqual(linkedID, id)
        now = 20
        store.accountChanged(first, deviceID: UUID())
        XCTAssertTrue(store.current === model)
        XCTAssertEqual(other.phase, .paused)
        XCTAssertEqual(model.phase, .paused)
        XCTAssertEqual(model.workSeconds, 10)
        model.resume()
        XCTAssertEqual(linkedID, id)
    }

    func testReconnectingUsesTheAccountsCurrentTimeZone() throws {
        let store = makeStore()
        let id = UUID()
        func account(_ zone: String) -> Account {
            Account(id: id, provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: zone)
        }
        store.accountChanged(account("Asia/Seoul"), deviceID: UUID())
        store.accountChanged(nil, deviceID: nil)
        store.accountChanged(account("America/New_York"), deviceID: UUID())
        XCTAssertEqual(try XCTUnwrap(store.current).displayTimeZone.identifier, "America/New_York")
    }

    func testReconnectingShowsTodaysHistoryUnlessTheUserPickedAnotherDate() throws {
        let store = makeStore()
        let account = makeAccount()
        func reconnect() {
            store.accountChanged(nil, deviceID: nil)
            store.accountChanged(account, deviceID: UUID())
        }
        store.accountChanged(account, deviceID: UUID())
        let model = try XCTUnwrap(store.current)
        XCTAssertEqual(model.historyDate, origin)
        now = 86_400
        reconnect()
        XCTAssertEqual(model.historyDate, origin.addingTimeInterval(86_400))
        let picked = origin.addingTimeInterval(-86_400 * 5)
        model.historyDate = picked
        now = 86_400 * 2
        reconnect()
        model.showTodayUnlessDatePicked()
        XCTAssertEqual(model.historyDate, picked)
    }

    func testCompletionSendsNoPausesAsEmptyList() async throws {
        let model = try await startedModel(makeStore(), account: makeAccount())
        now = 30
        model.end()
        await model.completePersisted()
        let sent = await service.completions
        XCTAssertEqual(sent, [.init(endedAt: origin.addingTimeInterval(30), workSeconds: 30, pauses: [])])
    }

    func testCompletionSendsEveryResumedPauseAndDropsEmptyOnes() async throws {
        let store = makeStore()
        let model = try await startedModel(store, account: makeAccount())
        now = 10
        model.pause()
        now = 15
        model.resume()
        now = 20
        post(NSWorkspace.willSleepNotification)
        post(NSWorkspace.didWakeNotification)
        now = 50
        model.resume()
        model.pause()
        model.resume()
        now = 60
        model.end()
        await model.completePersisted()
        let sent = await service.completions
        XCTAssertEqual(sent, [.init(endedAt: origin.addingTimeInterval(60), workSeconds: 25, pauses: [
            .init(startedAt: origin.addingTimeInterval(10), endedAt: origin.addingTimeInterval(15)),
            .init(startedAt: origin.addingTimeInterval(20), endedAt: origin.addingTimeInterval(50)),
        ])])
    }

    func testEndingWhilePausedEndsAtTheLastPauseStartWithoutSendingIt() async throws {
        let model = try await startedModel(makeStore(), account: makeAccount())
        now = 10
        model.pause()
        now = 15
        model.resume()
        now = 20
        model.pause()
        now = 500
        model.end()
        await model.completePersisted()
        let sent = await service.completions
        XCTAssertEqual(sent, [.init(endedAt: origin.addingTimeInterval(20), workSeconds: 15, pauses: [
            .init(startedAt: origin.addingTimeInterval(10), endedAt: origin.addingTimeInterval(15)),
        ])])
    }

    func testNextSessionDoesNotCarryPreviousPauses() async throws {
        let model = try await startedModel(makeStore(), account: makeAccount())
        now = 10
        model.pause()
        now = 15
        model.resume()
        model.end()
        await model.completePersisted()
        await model.startPersisted()
        now = 25
        model.end()
        await model.completePersisted()
        let sent = await service.completions
        XCTAssertEqual(sent.last?.pauses, [])
    }

    func testRunningSessionSurvivesMainViewDisappearingAndKeepsTicking() async throws {
        let store = makeStore()
        let account = makeAccount()
        let model = try await startedModel(store, account: account)
        let id = linkedID
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainWorkspaceView(
            account: account,
            timelineFetcher: TimelinePreviewFetcher(delayNanoseconds: 0, now: .now),
            reviewFetcher: MockLabelReviewFetcher.demo,
            reviewWriter: MockLabelConfirmationWriter(),
            focusModel: model,
            timelineOpened: {},
            signOut: nil
        ))
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(100))
        window.contentView = nil
        window.close()
        now = 40
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(model.phase, .running)
        XCTAssertEqual(model.workSeconds, 40)
        XCTAssertEqual(linkedID, id)
    }

    func testSigningOutWithoutAWindowPausesAndSignedInSessionStaysLinked() async throws {
        let account = makeAccount()
        let auth = AuthCoordinator(
            client: AuthClient(currentAccountResult: .success(account), registrationResult: .success(Device(id: UUID()))),
            deviceRegistrationStateStore: MemoryDeviceRegistrationStateStore()
        )
        let collector = CollectorViewModel(
            environment: CollectorObservationEnvironment(isAccessibilityTrusted: { false }, initialTrackingEnabled: false),
            startAutomatically: false
        )
        let store = makeStore()
        store.observe(auth: auth, collector: collector)
        for _ in 0..<200 where auth.registeredDeviceID == nil { try await Task.sleep(for: .milliseconds(5)) }
        let model = try XCTUnwrap(store.current)
        await model.startPersisted()
        XCTAssertEqual(model.phase, .running)
        XCTAssertNotNil(linkedID)
        auth.signOut()
        for _ in 0..<200 where store.current != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(store.current)
        XCTAssertNil(linkedID)
        XCTAssertEqual(model.phase, .paused)
    }
}

private struct SentCompletion: Equatable, Sendable {
    let endedAt: Date
    let workSeconds: Int
    let pauses: [FocusSessionPause]
}

private actor GatedFocusService: FocusSessionServing {
    private(set) var completions: [SentCompletion] = []
    private var starts: [UUID: FocusSessionRecord] = [:]
    private var holdsStart = false
    private var heldStart: CheckedContinuation<Void, Never>?

    func holdNextStart() { holdsStart = true }

    func waitForHeldStart() async {
        while heldStart == nil { await Task.yield() }
    }

    func releaseStart() {
        heldStart?.resume()
        heldStart = nil
    }

    func startFocusSession(id: UUID, deviceID: UUID, startedAt: Date, targetSeconds: Int) async throws -> FocusSessionRecord {
        if holdsStart {
            holdsStart = false
            await withCheckedContinuation { heldStart = $0 }
        }
        let record = FocusSessionRecord(id: id, deviceID: deviceID, startedAt: startedAt, endedAt: nil, targetSeconds: targetSeconds, workSeconds: nil, labelID: nil, description: "")
        starts[id] = record
        return record
    }

    func completeFocusSession(id: UUID, endedAt: Date, workSeconds: Int, pauses: [FocusSessionPause], labelID: UUID, description: String) async throws -> FocusSessionRecord {
        completions.append(.init(endedAt: endedAt, workSeconds: workSeconds, pauses: pauses))
        let start = starts[id]!
        return FocusSessionRecord(id: id, deviceID: start.deviceID, startedAt: start.startedAt, endedAt: endedAt, targetSeconds: start.targetSeconds, workSeconds: workSeconds, labelID: labelID, description: description)
    }

    func listFocusSessions(date: TimelineDate) async throws -> [FocusSessionRecord] { [] }
}
