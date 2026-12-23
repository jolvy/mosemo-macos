import AppKit
import XCTest
import MosemoAPI
@testable import MosemoApp

@MainActor
final class FocusSessionRecoveryTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_800_000_000)
    private let label = LabelCatalogEntry(id: UUID(), displayName: "개발", archivedAt: nil)
    private let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
    private let deviceID = UUID()
    private let states = MemoryFocusSessionStateStore()
    private let service = RecoveryFocusService()
    private var now: TimeInterval = 0
    private var linkedID: UUID?

    private func at(_ seconds: TimeInterval) -> Date { origin.addingTimeInterval(seconds) }

    /// A new store stands for a relaunched app: it shares only the saved state.
    private func launch(account: Account? = nil, deviceID: UUID? = nil,
                        states override: (any FocusSessionStateStoring)? = nil) throws -> (FocusSessionStore, FocusSessionViewModel) {
        let label = self.label
        let store = FocusSessionStore(
            fetchLabels: { [label] },
            service: service,
            stateStore: override ?? states,
            clock: { self.now },
            wallClock: { self.at(self.now) },
            activitySessionChanged: { self.linkedID = $0 }
        )
        store.accountChanged(account ?? self.account, deviceID: deviceID ?? self.deviceID)
        return (store, try XCTUnwrap(store.current))
    }

    private func started(target: String = "00:00:00") async throws -> (FocusSessionStore, FocusSessionViewModel) {
        let (store, model) = try launch()
        await model.loadLabels()
        model.selectedLabelID = label.id
        model.timeInput = target
        await model.startPersisted()
        XCTAssertEqual(model.phase, .running)
        return (store, model)
    }

    private var saved: StoredFocusSession? { try? states.load(accountID: account.id, deviceID: deviceID) }

    func testTerminationSavesThePauseStartAndRelaunchKeepsIt() async throws {
        let (store, _) = try await started()
        let id = linkedID
        now = 3
        store.applicationWillTerminate()
        XCTAssertEqual(saved?.pausedAt, at(3))
        XCTAssertEqual(saved?.phase, .paused)
        now = 1000
        let (_, model) = try launch()
        XCTAssertEqual(model.phase, .paused)
        XCTAssertEqual(model.workSeconds, 3)
        XCTAssertEqual(saved?.pausedAt, at(3))
        XCTAssertNil(linkedID)
        model.resume()
        XCTAssertEqual(linkedID, id)
    }

    func testTerminationNotificationPausesTheSession() async throws {
        let (store, model) = try await started()
        now = 2
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(model.phase, .paused)
        XCTAssertEqual(saved?.pausedAt, at(2))
        withExtendedLifetime(store) {}
    }

    func testRunningSessionSavesTheLastRunningTimeWithinFiveSeconds() async throws {
        let (_, model) = try await started()
        XCTAssertEqual(saved?.lastRunningAt, at(0))
        now = 2
        model.tick()
        XCTAssertEqual(saved?.lastRunningAt, at(0))
        now = 5
        model.tick()
        XCTAssertEqual(saved?.lastRunningAt, at(5))
        XCTAssertEqual(saved?.workSeconds, 5)
    }

    func testDescriptionIsLimitedByUnicodeScalars() throws {
        let (_, model) = try launch()
        model.description = String(repeating: "가", count: 10_000)
        XCTAssertEqual(model.description.unicodeScalars.count, 10_000)
        // One character, two scalars.
        model.description = String(repeating: "a", count: 9_999) + "e\u{301}"
        XCTAssertEqual(model.description.unicodeScalars.count, 10_000)
    }

    func testEveryPhaseIsRestoredOnlyForItsAccountAndDevice() async throws {
        for phase in [StoredFocusSession.Phase.running, .paused, .review] {
            try states.deleteAll(accountID: account.id)
            now = 0
            let (_, first) = try await started(target: "00:20:00")
            let id = linkedID
            now = 10
            first.tick()
            if phase == .running { now = 15; first.tick() }
            if phase == .paused { first.pause() }
            if phase == .review { first.end() }
            let work = first.workSeconds
            now = 500

            let other = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
            XCTAssertEqual(try launch(account: other).1.phase, .ready)
            XCTAssertEqual(try launch(deviceID: UUID()).1.phase, .ready)

            let (_, model) = try launch()
            XCTAssertEqual(model.phase, phase == .review ? .review : .paused, phase.rawValue)
            XCTAssertEqual(model.workSeconds, work)
            XCTAssertEqual(model.targetSeconds, 1200)
            XCTAssertEqual(saved?.sessionID, id)
        }
    }

    func testDeviceKnownAfterTheAccountStillRestores() async throws {
        _ = try await started()
        let (store, _) = try launch(deviceID: UUID())
        store.accountChanged(account, deviceID: deviceID)
        XCTAssertEqual(store.current?.phase, .paused)
    }

    func testWithoutTerminationThePauseStartsAtTheLastSave() async throws {
        let (_, first) = try await started()
        now = 5
        first.tick()
        now = 100
        let (_, model) = try launch()
        XCTAssertEqual(saved?.pausedAt, at(5))
        await model.loadLabels()
        model.selectedLabelID = label.id
        model.resume()
        now = 110
        model.end()
        await model.completePersisted()
        let sent = await service.completions
        XCTAssertEqual(sent.map(\.endedAt), [at(110)])
        XCTAssertEqual(sent.map(\.workSeconds), [15])
        XCTAssertEqual(sent.map(\.pauses), [[.init(startedAt: at(5), endedAt: at(100))]])
        XCTAssertNil(saved)
    }

    func testPauseNeverStartsBeforeTheLastLinkedObservation() async throws {
        let (store, _) = try await started()
        let id = try XCTUnwrap(linkedID)
        now = 8
        store.recordLinked(id, observedAt: at(8))
        XCTAssertEqual(saved?.lastObservedAt, at(8))
        // A clock correction can leave the observation newer than the last save.
        var state = try XCTUnwrap(saved)
        state.lastRunningAt = at(5)
        state.workSeconds = 5
        try states.save(state)
        now = 100
        let (_, model) = try launch()
        XCTAssertEqual(saved?.pausedAt, at(8))
        await model.loadLabels()
        model.selectedLabelID = label.id
        model.end()
        await model.completePersisted()
        let sent = await service.completions
        XCTAssertEqual(sent.map(\.endedAt), [at(8)])
        XCTAssertEqual(sent.map(\.workSeconds), [5])
        XCTAssertEqual(sent.map(\.pauses), [[]])
    }

    func testPendingCompletionIsSavedBeforeSendingAndResentUnchanged() async throws {
        await service.fail(with: .networkUnavailable)
        await service.observe(states, accountID: account.id, deviceID: deviceID)
        let (_, first) = try await started()
        now = 30
        first.end()
        first.description = "작업"
        await first.completePersisted()
        let savedDuringSend = await service.savedDuringSend
        XCTAssertEqual(savedDuringSend?.completion?.description, "작업")
        now = 500
        await service.fail(with: nil)
        let (_, model) = try launch()
        XCTAssertEqual(model.phase, .review)
        XCTAssertEqual(model.description, "작업")
        XCTAssertFalse(model.canEditInputs)
        await model.completePersisted()
        let sent = await service.completions
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.first, sent.last)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(saved)
    }

    func testPermanentRejectionsDiscardTheSessionSilently() async throws {
        for error in [MosemoAPIError.validationFailed, .focusSessionNotFound, .focusSessionConflict] {
            await service.fail(with: error)
            let (_, model) = try await started()
            now += 10
            model.end()
            await model.completePersisted()
            XCTAssertEqual(model.phase, .ready, "\(error)")
            XCTAssertNil(model.persistenceError)
            XCTAssertNil(model.lastCompleted)
            XCTAssertTrue(model.canEditInputs)
            XCTAssertNil(saved)
        }
    }

    func testOtherFailuresKeepTheSession() async throws {
        for error in [MosemoAPIError.networkUnavailable, .authenticationRequired,
                      .retryableServerError(statusCode: 503, retryAfter: 1), .labelNotAvailable] {
            try states.deleteAll(accountID: account.id)
            await service.fail(with: error)
            let (_, model) = try await started()
            now += 10
            model.end()
            await model.completePersisted()
            XCTAssertEqual(model.phase, .review, "\(error)")
            XCTAssertNotNil(model.persistenceError)
            XCTAssertNotNil(saved)
            XCTAssertEqual(saved?.completion == nil, error == .labelNotAvailable)
            XCTAssertEqual(model.selectedLabelID == nil, error == .labelNotAvailable)
            XCTAssertEqual(model.canEditInputs, error == .labelNotAvailable)
        }
    }

    func testSignedInStoreSavesLinkedObservationsAndErasesOnAccountDeletion() async throws {
        let device = UUID()
        let auth = AuthCoordinator(
            client: AuthClient(currentAccountResult: .success(account), registrationResult: .success(Device(id: device)),
                               deletionResults: [.success(())]),
            deviceRegistrationStateStore: MemoryDeviceRegistrationStateStore()
        )
        let collector = CollectorViewModel(
            environment: CollectorObservationEnvironment(isAccessibilityTrusted: { false }, initialTrackingEnabled: false),
            startAutomatically: false
        )
        let store = FocusSessionStore(fetchLabels: { [] }, service: service, stateStore: states,
                                      activitySessionChanged: { self.linkedID = $0 })
        store.observe(auth: auth, collector: collector)
        for _ in 0..<200 where auth.registeredDeviceID == nil { try await Task.sleep(for: .milliseconds(5)) }
        let model = try XCTUnwrap(store.current)
        await model.startPersisted()
        let observedAt = Date.now
        collector.focusRecordLinked?(try XCTUnwrap(linkedID), observedAt)
        XCTAssertEqual(try states.load(accountID: account.id, deviceID: device)?.lastObservedAt, observedAt)
        auth.requestAccountDeletion()
        await auth.confirmAccountDeletion()
        XCTAssertNil(auth.account)
        XCTAssertNil(try states.load(accountID: account.id, deviceID: device))
    }

    func testAccountDeletionRemovesTheSavedSessionForGood() async throws {
        let (store, model) = try await started()
        store.eraseAccountData(account.id)
        XCTAssertNil(saved)
        store.accountChanged(nil, deviceID: nil)
        model.pause()
        XCTAssertNil(saved)
    }

    func testUnreadableStateIsReportedAndTheAppStillWorks() async throws {
        let (_, model) = try launch(states: UnavailableFocusSessionStateStore())
        XCTAssertNotNil(model.recoveryError)
        await model.startPersisted()
        XCTAssertEqual(model.phase, .running)
    }
}

private final class MemoryFocusSessionStateStore: FocusSessionStateStoring, @unchecked Sendable {
    private var sessions: [[UUID]: StoredFocusSession] = [:]
    func load(accountID: UUID, deviceID: UUID) throws -> StoredFocusSession? { sessions[[accountID, deviceID]] }
    func save(_ session: StoredFocusSession) throws { sessions[[session.accountID, session.deviceID]] = session }
    func delete(accountID: UUID, deviceID: UUID) throws { sessions[[accountID, deviceID]] = nil }
    func deleteAll(accountID: UUID) throws { sessions = sessions.filter { $0.key[0] != accountID } }
}

private struct SentCompletion: Equatable, Sendable {
    let id: UUID
    let endedAt: Date
    let workSeconds: Int
    let pauses: [FocusSessionPause]
    let labelID: UUID
    let description: String
}

private actor RecoveryFocusService: FocusSessionServing {
    private(set) var completions: [SentCompletion] = []
    private(set) var savedDuringSend: StoredFocusSession?
    private var failure: MosemoAPIError?
    private var observed: (MemoryFocusSessionStateStore, UUID, UUID)?

    func fail(with error: MosemoAPIError?) { failure = error }
    func observe(_ states: MemoryFocusSessionStateStore, accountID: UUID, deviceID: UUID) { observed = (states, accountID, deviceID) }

    func startFocusSession(id: UUID, deviceID: UUID, startedAt: Date, targetSeconds: Int) async throws -> FocusSessionRecord {
        FocusSessionRecord(id: id, deviceID: deviceID, startedAt: startedAt, endedAt: nil, targetSeconds: targetSeconds, workSeconds: nil, labelID: nil, description: "")
    }

    func completeFocusSession(id: UUID, endedAt: Date, workSeconds: Int, pauses: [FocusSessionPause], labelID: UUID, description: String) async throws -> FocusSessionRecord {
        completions.append(.init(id: id, endedAt: endedAt, workSeconds: workSeconds, pauses: pauses, labelID: labelID, description: description))
        if let (states, accountID, deviceID) = observed { savedDuringSend = try states.load(accountID: accountID, deviceID: deviceID) }
        if let failure { throw failure }
        return FocusSessionRecord(id: id, deviceID: UUID(), startedAt: endedAt, endedAt: endedAt, targetSeconds: 0, workSeconds: workSeconds, labelID: labelID, description: description)
    }

    func listFocusSessions(date: TimelineDate) async throws -> [FocusSessionRecord] { [] }
}
