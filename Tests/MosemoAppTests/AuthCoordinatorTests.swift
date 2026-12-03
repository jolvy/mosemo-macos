import Foundation
import XCTest
@testable import MosemoApp
@testable import MosemoAPI

@MainActor
final class AuthCoordinatorTests: XCTestCase {
    func testRestoreSessionRegistersDeviceForAuthenticatedAccount() async {
        let account = makeAccount()
        let device = Device(id: UUID())
        let client = AuthClient(
            currentAccountResult: .success(account),
            registrationResult: .success(device)
        )
        let coordinator = AuthCoordinator(
            client: client,
            deviceRegistrationStateStore: MemoryDeviceRegistrationStateStore()
        )

        await coordinator.restoreSession()

        XCTAssertEqual(coordinator.account, account)
        XCTAssertEqual(coordinator.statusMessage, "로그인되어 있습니다.")
        let registrationCallCount = await client.registrationCallCount()
        XCTAssertEqual(registrationCallCount, 1)
    }

    func testRestoreSessionDoesNotRegisterWithoutValidSession() async {
        let client = AuthClient(
            currentAccountResult: .failure(.authenticationRequired),
            registrationResult: .success(Device(id: UUID()))
        )
        let coordinator = AuthCoordinator(
            client: client,
            deviceRegistrationStateStore: MemoryDeviceRegistrationStateStore()
        )

        await coordinator.restoreSession()

        XCTAssertNil(coordinator.account)
        XCTAssertEqual(coordinator.statusMessage, "로그인이 필요합니다.")
        let registrationCallCount = await client.registrationCallCount()
        XCTAssertEqual(registrationCallCount, 0)
    }

    func testRestoreSessionClearsAccountWhenDeviceRegistrationIsUnauthorized() async {
        let account = makeAccount()
        let client = AuthClient(
            currentAccountResult: .success(account),
            registrationResult: .failure(.authenticationRequired)
        )
        let coordinator = AuthCoordinator(
            client: client,
            deviceRegistrationStateStore: MemoryDeviceRegistrationStateStore()
        )

        await coordinator.restoreSession()

        XCTAssertNil(coordinator.account)
        XCTAssertEqual(coordinator.statusMessage, "로그인이 필요합니다.")
    }

    func testRestoreSessionPreservesAccountAfterTransientDeviceFailure() async {
        let account = makeAccount()
        let store = MemoryDeviceRegistrationStateStore()
        let client = AuthClient(
            currentAccountResult: .success(account),
            registrationResult: .failure(.serverError(statusCode: 503))
        )
        let coordinator = AuthCoordinator(
            client: client,
            deviceRegistrationStateStore: store
        )

        await coordinator.restoreSession()

        XCTAssertEqual(coordinator.account, account)
        XCTAssertEqual(
            coordinator.statusMessage,
            "Device 등록에 실패했습니다. 다시 시도해 주세요."
        )
        let state = await store.load(for: account.id)
        XCTAssertNotNil(state.pendingIdempotencyKey)
    }

    func testTimelineUnauthorizedOnlyClearsMatchingAccount() async {
        let account = makeAccount()
        let client = AuthClient(
            currentAccountResult: .success(account),
            registrationResult: .success(Device(id: UUID()))
        )
        let coordinator = AuthCoordinator(
            client: client,
            deviceRegistrationStateStore: MemoryDeviceRegistrationStateStore()
        )
        await coordinator.restoreSession()

        coordinator.timelineAuthenticationFailed(for: UUID())
        XCTAssertEqual(coordinator.account, account)

        coordinator.timelineAuthenticationFailed(for: account.id)
        XCTAssertNil(coordinator.account)
        XCTAssertEqual(coordinator.statusMessage, "로그인이 필요합니다.")
    }

    func testDeletionEntryOnlyAsksForConfirmation() async {
        let fixture = await DeletionFixture(deletionResults: [])

        fixture.coordinator.requestAccountDeletion()
        XCTAssertTrue(fixture.coordinator.isConfirmingAccountDeletion)
        fixture.coordinator.cancelAccountDeletion()

        XCTAssertFalse(fixture.coordinator.isConfirmingAccountDeletion)
        XCTAssertEqual(fixture.coordinator.account, fixture.account)
        let deletionCallCount = await fixture.client.deletionCallCount()
        XCTAssertEqual(deletionCallCount, 0)
    }

    func testAcceptedDeletionErasesLocalDataInOrderAndSignsOut() async {
        let fixture = await DeletionFixture(deletionResults: [.success(())])

        fixture.coordinator.requestAccountDeletion()
        await fixture.coordinator.confirmAccountDeletion()

        await assertDeleted(fixture)
        let deletionCallCount = await fixture.client.deletionCallCount()
        XCTAssertEqual(deletionCallCount, 1)
    }

    func testUnauthorizedDeletionSignsOutButKeepsLocalData() async {
        let fixture = await DeletionFixture(deletionResults: [.failure(.authenticationRequired)])

        await fixture.coordinator.confirmAccountDeletion()

        XCTAssertNil(fixture.coordinator.account)
        XCTAssertNil(fixture.coordinator.registeredDeviceID)
        XCTAssertEqual(fixture.coordinator.statusMessage, "로그인이 필요합니다.")
        XCTAssertNil(fixture.coordinator.accountDeletionError)
        await assertLocalDataKept(fixture)
    }

    func testBusyDeletionRetriesAfterRetryAfterThenCompletes() async {
        let busy = Result<Void, MosemoAPIError>.failure(.retryableServerError(statusCode: 503, retryAfter: 1))
        let fixture = await DeletionFixture(deletionResults: [busy, busy, .success(())])

        await fixture.coordinator.confirmAccountDeletion()

        let deletionCallCount = await fixture.client.deletionCallCount()
        let sleeps = await fixture.sleeps.values
        XCTAssertEqual(deletionCallCount, 3)
        XCTAssertEqual(sleeps, [1, 1])
        await assertDeleted(fixture)
    }

    func testBusyDeletionStopsAfterThreeRetriesAndKeepsEverything() async {
        let busy = Result<Void, MosemoAPIError>.failure(.retryableServerError(statusCode: 503, retryAfter: 1))
        let fixture = await DeletionFixture(deletionResults: [busy, busy, busy, busy])

        await fixture.coordinator.confirmAccountDeletion()

        let deletionCallCount = await fixture.client.deletionCallCount()
        let sleeps = await fixture.sleeps.values
        XCTAssertEqual(deletionCallCount, 4)
        XCTAssertEqual(sleeps, [1, 1, 1])
        XCTAssertEqual(fixture.coordinator.account, fixture.account)
        XCTAssertEqual(fixture.coordinator.accountDeletionError, "잠시 뒤 다시 시도해 주세요.")
        XCTAssertFalse(fixture.coordinator.isDeletingAccount)
        await assertLocalDataKept(fixture)
    }

    func testFailedDeletionRequestIsNotRetriedAndKeepsEverything() async {
        for error: MosemoAPIError in [.networkUnavailable, .timedOut, .serverError(statusCode: 500)] {
            let fixture = await DeletionFixture(deletionResults: [.failure(error)])

            await fixture.coordinator.confirmAccountDeletion()

            let deletionCallCount = await fixture.client.deletionCallCount()
            let sleeps = await fixture.sleeps.values
            XCTAssertEqual(deletionCallCount, 1)
            XCTAssertTrue(sleeps.isEmpty)
            XCTAssertEqual(fixture.coordinator.account, fixture.account)
            XCTAssertEqual(
                fixture.coordinator.accountDeletionError,
                "계정 삭제를 요청하지 못했습니다. 다시 시도해 주세요."
            )
            await assertLocalDataKept(fixture)
        }
    }

    func testDeletionPendingLoginStaysSignedOutWithGuidance() async {
        let client = AuthClient(
            currentAccountResult: .failure(.authenticationRequired),
            registrationResult: .success(Device(id: UUID())),
            authenticationResult: .failure(.accountDeletionPending)
        )
        let coordinator = AuthCoordinator(
            client: client,
            deviceRegistrationStateStore: MemoryDeviceRegistrationStateStore()
        )

        await coordinator.exchangeAuthorizationCode(
            "one-time-code",
            codeVerifier: String(repeating: "a", count: 43),
            using: client
        )

        XCTAssertNil(coordinator.account)
        XCTAssertEqual(
            coordinator.statusMessage,
            "계정 삭제를 처리하고 있습니다. 삭제가 끝난 뒤 다시 가입할 수 있습니다."
        )
        let registrationCallCount = await client.registrationCallCount()
        XCTAssertEqual(registrationCallCount, 0)
    }

    private func assertDeleted(
        _ fixture: DeletionFixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        XCTAssertNil(fixture.coordinator.account, file: file, line: line)
        XCTAssertNil(fixture.coordinator.registeredDeviceID, file: file, line: line)
        XCTAssertEqual(fixture.coordinator.statusMessage, "계정이 삭제되었습니다.", file: file, line: line)
        XCTAssertNil(fixture.coordinator.accountDeletionError, file: file, line: line)
        let entries = await fixture.log.entries
        XCTAssertEqual(entries, ["queue:\(fixture.account.id)", "device", "token"], file: file, line: line)
        let state = await fixture.store.load(for: fixture.account.id)
        XCTAssertEqual(state, DeviceRegistrationState(), file: file, line: line)
    }

    private func assertLocalDataKept(
        _ fixture: DeletionFixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let entries = await fixture.log.entries
        XCTAssertTrue(entries.isEmpty, file: file, line: line)
        let state = await fixture.store.load(for: fixture.account.id)
        XCTAssertNotNil(state.deviceID, file: file, line: line)
    }

    private func makeAccount() -> Account {
        makeTestAccount()
    }
}

private func makeTestAccount() -> Account {
    Account(
        id: UUID(),
        provider: .kakao,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        lastAuthenticatedAt: Date(timeIntervalSince1970: 1_800_000_000),
        timeZoneID: "Asia/Seoul"
    )
}

/// A signed-in coordinator whose local erasure steps append to one log, to check their order.
@MainActor
private struct DeletionFixture {
    let account: Account
    let log: CallLog
    let sleeps: SleepRecorder
    let client: AuthClient
    let store: MemoryDeviceRegistrationStateStore
    let coordinator: AuthCoordinator

    init(deletionResults: [Result<Void, MosemoAPIError>]) async {
        let account = makeTestAccount()
        let log = CallLog()
        let sleeps = SleepRecorder()
        let client = AuthClient(
            currentAccountResult: .success(account),
            registrationResult: .success(Device(id: UUID())),
            deletionResults: deletionResults,
            log: log
        )
        let store = MemoryDeviceRegistrationStateStore(log: log)
        let coordinator = AuthCoordinator(
            client: client,
            deviceRegistrationStateStore: store,
            eraseAccountActivity: { accountID in await log.append("queue:\(accountID)") },
            sleep: { seconds in await sleeps.append(seconds) }
        )
        await coordinator.restoreSession()
        self.account = account
        self.log = log
        self.sleeps = sleeps
        self.client = client
        self.store = store
        self.coordinator = coordinator
    }
}

private actor CallLog {
    private(set) var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
}

private actor SleepRecorder {
    private(set) var values: [TimeInterval] = []
    func append(_ value: TimeInterval) { values.append(value) }
}

private actor AuthClient: MosemoAPIClient {
    func fetch(day: TimelineDate, timeZoneID: String) async throws -> TimelineDay {
        fatalError("Not used by AuthCoordinator lifecycle tests")
    }

    private let currentAccountResult: Result<Account, MosemoAPIError>
    private let registrationResult: Result<Device, MosemoAPIError>
    private let authenticationResult: Result<Account, MosemoAPIError>
    private var deletionResults: [Result<Void, MosemoAPIError>]
    private let log: CallLog?
    private var registrationCalls = 0
    private var deletionCalls = 0

    init(
        currentAccountResult: Result<Account, MosemoAPIError>,
        registrationResult: Result<Device, MosemoAPIError>,
        authenticationResult: Result<Account, MosemoAPIError> = .failure(.unexpectedResponse(statusCode: 0)),
        deletionResults: [Result<Void, MosemoAPIError>] = [],
        log: CallLog? = nil
    ) {
        self.currentAccountResult = currentAccountResult
        self.registrationResult = registrationResult
        self.authenticationResult = authenticationResult
        self.deletionResults = deletionResults
        self.log = log
    }

    nonisolated func makeKakaoLoginURL(codeChallenge: String) throws -> URL {
        fatalError("Not used by AuthCoordinator lifecycle tests")
    }

    func authenticate(
        authorizationCode: String,
        codeVerifier: String
    ) async throws -> Account {
        try authenticationResult.get()
    }

    func currentAccount() async throws -> Account {
        try currentAccountResult.get()
    }

    func registerDevice(idempotencyKey: UUID) async throws -> Device {
        registrationCalls += 1
        return try registrationResult.get()
    }

    func createActivityBatch(_ batch: ActivityBatch) async throws -> ActivityBatchResult {
        fatalError("Not used by AuthCoordinator lifecycle tests")
    }

    func deleteAccount() async throws {
        deletionCalls += 1
        guard !deletionResults.isEmpty else {
            throw MosemoAPIError.unexpectedResponse(statusCode: 0)
        }
        try deletionResults.removeFirst().get()
    }

    /// Stands in for the live client's token deletion.
    func signOut() async throws {
        await log?.append("token")
    }

    func registrationCallCount() -> Int {
        registrationCalls
    }

    func deletionCallCount() -> Int {
        deletionCalls
    }
}

private actor MemoryDeviceRegistrationStateStore: DeviceRegistrationStateStoring {
    private var states: [UUID: DeviceRegistrationState] = [:]
    private let log: CallLog?

    init(log: CallLog? = nil) {
        self.log = log
    }

    func load(for accountID: UUID) -> DeviceRegistrationState {
        states[accountID] ?? DeviceRegistrationState()
    }

    func save(
        _ state: DeviceRegistrationState,
        for accountID: UUID
    ) {
        states[accountID] = state
    }

    func delete(for accountID: UUID) async {
        states[accountID] = nil
        await log?.append("device")
    }
}
