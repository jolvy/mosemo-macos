import Foundation
import SQLite3
import XCTest
@testable import MosemoAPI
@testable import MosemoApp

@MainActor
final class ActivityBatchCoordinatorTests: XCTestCase {
    func testFreshBatchWaitsSixtySecondsThenSendsOriginalRecords() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: false)
        let original = try await fixture.enqueue(at: clock.now())
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper)
        await coordinator.activate(fixture.account)
        await eventually { await sleeper.count() == 1 }
        let waits = await sleeper.delays()
        XCTAssertEqual(waits, [60])
        clock.advance(59.999)
        await sleeper.release()
        await eventually { await sleeper.count() == 2 }
        let sentBefore = await client.batches()
        XCTAssertTrue(sentBefore.isEmpty)
        clock.advance(0.001)
        await sleeper.release()
        await eventually { (try? await fixture.queue.count()) == 0 }
        let sent = await client.batches()
        XCTAssertEqual(sent.map(\.items), [[original]])
        await coordinator.activate(nil)
    }

    func testEnqueueReaching200WakesBatchWaitBeforeSixtySeconds() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: true)
        for _ in 0..<199 { _ = try await fixture.enqueue(at: clock.now()) }
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper)
        await coordinator.activate(fixture.account)
        await eventually { await sleeper.count() == 1 }
        coordinator.recordCollectionState(.active, reason: "count-threshold")
        await eventually { await client.batches().count == 1 }
        let sent = await client.batches()
        XCTAssertEqual(sent.first?.items.count, 200)
        await client.release()
        await eventually { (try? await fixture.queue.count()) == 0 }
        await coordinator.activate(nil)
    }

    func testLateOldAccountResponseCannotACKOrOverlapNewAccountRequest() async throws {
        for oldError in [nil, MosemoAPIError.authenticationRequired] {
            let fixture = try BatchFixture()
            defer { fixture.remove() }
            let clock = BatchTestClock()
            let sleeper = BatchSleepGate()
            let client = ControlledBatchClient(holds: true)
            _ = try await fixture.enqueue(at: clock.now().addingTimeInterval(-2 * ActivityBatchPolicy.maximumWait))
            let other = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
            _ = try await fixture.enqueue(accountID: other.id, at: clock.now().addingTimeInterval(-2 * ActivityBatchPolicy.maximumWait))
            var authFailures: [UUID] = []
            let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper, auth: { authFailures.append($0) })
            await coordinator.activate(fixture.account)
            await eventually { await client.batches().count == 1 }
            await coordinator.activate(other)
            for _ in 0..<100 { await Task.yield() }
            let before = await client.batches()
            XCTAssertEqual(before.count, 1)
            await client.release(error: oldError)
            await eventually { await client.batches().count == 2 }
            let oldCount = try await fixture.queue.count(accountID: fixture.account.id)
            XCTAssertEqual(oldCount, 1)
            XCTAssertTrue(authFailures.isEmpty)
            await client.release()
            await eventually { (try? await fixture.queue.count(accountID: other.id)) == 0 }
            let maximum = await client.maximum()
            XCTAssertEqual(maximum, 1)
            await coordinator.activate(nil)
        }
    }

    func testLateInvalidArgumentRejectionAfterLogoutOrAccountSwitchDropsNothing() async throws {
        for switchesAccount in [false, true] {
            let fixture = try BatchFixture()
            defer { fixture.remove() }
            let clock = BatchTestClock()
            let sleeper = BatchSleepGate()
            let client = ControlledBatchClient(holds: true)
            _ = try await fixture.enqueue(at: clock.now().addingTimeInterval(-2 * ActivityBatchPolicy.maximumWait))
            let other = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
            _ = try await fixture.enqueue(accountID: other.id, at: clock.now().addingTimeInterval(-2 * ActivityBatchPolicy.maximumWait))
            let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper)
            await coordinator.activate(fixture.account)
            await eventually { await client.batches().count == 1 }
            await coordinator.activate(switchesAccount ? other : nil)
            await client.release(error: .activityBatchRejectedAsInvalid(indices: nil))
            // The next request can only start once the rejected send has finished.
            if !switchesAccount { await coordinator.activate(fixture.account) }
            await eventually { await client.batches().count == 2 }
            let oldCount = try await fixture.queue.count(accountID: fixture.account.id)
            let otherCount = try await fixture.queue.count(accountID: other.id)
            XCTAssertEqual(oldCount, 1)
            XCTAssertEqual(otherCount, 1)
            await coordinator.activate(nil)
            await client.release()
        }
    }

    func testResponseLossAndNewEnqueueRetryIdenticalIDAndBodyThenDrainBacklog() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: true)
        let first = try await fixture.enqueue(at: clock.now().addingTimeInterval(-2 * ActivityBatchPolicy.maximumWait))
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper)
        await coordinator.activate(fixture.account)
        await eventually { await client.batches().count == 1 }
        _ = try await fixture.enqueue(at: clock.now())
        await client.release(error: .networkUnavailable)
        await eventually { await sleeper.count() == 1 }
        await sleeper.release()
        await eventually { await client.batches().count == 2 }
        let attempts = await client.batches()
        XCTAssertEqual(attempts[0], attempts[1])
        XCTAssertEqual(attempts[1].items, [first])
        await client.release()
        await eventually { await client.batches().count == 3 }
        let backlog = await client.batches()
        XCTAssertEqual(backlog[2].items.map(\.sequence), [2])
        await client.release()
        await eventually { (try? await fixture.queue.count()) == 0 }
        await coordinator.activate(nil)
    }

    func testACKDatabaseFailurePreservesSameBatchForRetry() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: false)
        _ = try await fixture.enqueue(at: clock.now().addingTimeInterval(-2 * ActivityBatchPolicy.maximumWait))
        try fixture.sql("CREATE TRIGGER fail_ack BEFORE DELETE ON activity_queue_records BEGIN SELECT RAISE(ABORT,'test failure'); END")
        var accepted = 0
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper, accepted: { _ in accepted += 1 })
        await coordinator.activate(fixture.account)
        await eventually { await sleeper.count() == 1 }
        XCTAssertEqual(accepted, 0)
        let count = try await fixture.queue.count()
        XCTAssertEqual(count, 1)
        try fixture.sql("DROP TRIGGER fail_ack")
        await sleeper.release()
        await eventually { (try? await fixture.queue.count()) == 0 }
        let attempts = await client.batches()
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts[0], attempts[1])
        XCTAssertEqual(accepted, 1)
        await coordinator.activate(nil)
    }

    func testExplicit413RepackagesWithNewIDAndNoRawMutation() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: true)
        var originals: [QueuedActivity] = []
        for _ in 0..<4 { originals.append(try await fixture.enqueue(at: clock.now().addingTimeInterval(-2 * ActivityBatchPolicy.maximumWait))) }
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper)
        await coordinator.activate(fixture.account)
        await eventually { await client.batches().count == 1 }
        await client.release(error: .activityBatchRejectedTooLarge)
        await eventually { await client.batches().count == 2 }
        var batches = await client.batches()
        XCTAssertNotEqual(batches[0].id, batches[1].id)
        XCTAssertEqual(batches[1].items, Array(originals.prefix(2)))
        await client.release()
        await eventually { await client.batches().count == 3 }
        batches = await client.batches()
        XCTAssertEqual(batches[2].items, Array(originals.suffix(2)))
        await client.release()
        await eventually { (try? await fixture.queue.count()) == 0 }
        await coordinator.activate(nil)
    }

    func testImmediateSendRequestDrainsEverythingThenNewRecordsWaitAgain() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: false)
        var originals = [try await fixture.enqueue(at: clock.now())]
        var statuses: [String] = []
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper, status: { statuses.append($0) })
        await coordinator.activate(fixture.account)
        await eventually { await sleeper.count() == 1 }
        for _ in 0..<200 { originals.append(try await fixture.enqueue(at: clock.now())) }
        coordinator.sendPendingNow()
        // Once after the last ACK, once when the send loop finds the queue empty and ends.
        await eventually { statuses.filter { $0 == "동기화 완료" }.count == 2 }
        let drained = await client.batches()
        XCTAssertEqual(drained.map(\.items), [Array(originals.prefix(200)), [originals[200]]])

        _ = try await fixture.enqueue(at: clock.now())
        coordinator.recordCollectionState(.active, reason: "after-immediate-send")
        await eventually { await sleeper.count() == 2 }
        let delays = await sleeper.delays()
        XCTAssertEqual(delays, [60, 60])
        let sent = await client.batches()
        XCTAssertEqual(sent.count, 2)
        await coordinator.activate(nil)
    }

    func testImmediateSendRequestDuringPreparationIsNotLost() async throws {
        let key = HeldBatchKey()
        let fixture = try BatchFixture(keyStore: key)
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: false)
        _ = try await fixture.enqueue(at: clock.now())
        await key.gate.holdNext()
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper)
        await coordinator.activate(fixture.account)
        await eventually { await key.gate.isHolding() }
        coordinator.sendPendingNow()
        await key.gate.release()
        await eventually { (try? await fixture.queue.count()) == 0 }
        let sent = await client.batches()
        XCTAssertEqual(sent.count, 1)
        let waits = await sleeper.count()
        XCTAssertEqual(waits, 0)
        await coordinator.activate(nil)
    }

    func testImmediateSendRequestWhileSendingNeverOverlaps() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: true)
        _ = try await fixture.enqueue(at: clock.now().addingTimeInterval(-2 * ActivityBatchPolicy.maximumWait))
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper)
        await coordinator.activate(fixture.account)
        await eventually { await client.batches().count == 1 }
        let next = try await fixture.enqueue(at: clock.now())
        coordinator.sendPendingNow()
        try await Task.sleep(for: .milliseconds(50))
        let whileSending = await client.batches()
        XCTAssertEqual(whileSending.count, 1)
        await client.release()
        await eventually { await client.batches().count == 2 }
        let sent = await client.batches()
        XCTAssertEqual(sent.last?.items, [next])
        await client.release()
        await eventually { (try? await fixture.queue.count()) == 0 }
        let maximum = await client.maximum()
        XCTAssertEqual(maximum, 1)
        await coordinator.activate(nil)
    }

    func testImmediateSendRequestDoesNotShortenTheRetryWait() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: true)
        _ = try await fixture.enqueue(at: clock.now().addingTimeInterval(-2 * ActivityBatchPolicy.maximumWait))
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper)
        await coordinator.activate(fixture.account)
        await eventually { await client.batches().count == 1 }
        await client.release(error: .retryableServerError(statusCode: 503, retryAfter: 120))
        await eventually { await sleeper.count() == 1 }
        coordinator.sendPendingNow()
        try await Task.sleep(for: .milliseconds(50))
        let delays = await sleeper.delays()
        XCTAssertEqual(delays, [120])
        let beforeRetry = await client.batches()
        XCTAssertEqual(beforeRetry.count, 1)
        await sleeper.release()
        await eventually { await client.batches().count == 2 }
        let attempts = await client.batches()
        XCTAssertEqual(attempts.first, attempts.last)
        await client.release()
        await eventually { (try? await fixture.queue.count()) == 0 }
        await coordinator.activate(nil)
    }

    func testImmediateSendRequestWithEmptyQueueSendsNothingAndIsNotKept() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: false)
        var statuses: [String] = []
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper, status: { statuses.append($0) })
        await coordinator.activate(fixture.account)
        await eventually { statuses.count == 2 }
        coordinator.sendPendingNow()
        await eventually { statuses.count == 3 }
        _ = try await fixture.enqueue(at: clock.now())
        // Reactivating the same account keeps a pending request, so a leftover one would send here.
        await coordinator.activate(fixture.account)
        await eventually { await sleeper.count() == 1 }
        let sent = await client.batches()
        XCTAssertTrue(sent.isEmpty)
        await coordinator.activate(nil)
    }

    func testImmediateSendRequestDoesNotUnblockSending() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: true)
        _ = try await fixture.enqueue(at: clock.now().addingTimeInterval(-2 * ActivityBatchPolicy.maximumWait))
        var statuses: [String] = []
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper, status: { statuses.append($0) })
        await coordinator.activate(fixture.account)
        await eventually { await client.batches().count == 1 }
        await client.release(error: .validationFailed)
        await eventually { statuses.last == "조치 필요 · 기록 보존 중" }
        coordinator.sendPendingNow()
        try await Task.sleep(for: .milliseconds(50))
        let sent = await client.batches()
        XCTAssertEqual(sent.count, 1)
        await coordinator.activate(nil)
        await client.release()
    }

    func testImmediateSendRequestBeforeFirstActivationSendsOnce() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: false)
        _ = try await fixture.enqueue(at: clock.now())
        var statuses: [String] = []
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper, status: { statuses.append($0) })
        coordinator.sendPendingNow()
        await coordinator.activate(fixture.account)
        await eventually { statuses.filter { $0 == "동기화 완료" }.count == 2 }
        let first = await client.batches()
        XCTAssertEqual(first.count, 1)
        _ = try await fixture.enqueue(at: clock.now())
        coordinator.recordCollectionState(.active, reason: "after-immediate-send")
        await eventually { await sleeper.count() == 1 }
        let sent = await client.batches()
        XCTAssertEqual(sent.count, 1)
        await coordinator.activate(nil)
    }

    func testImmediateSendRequestWhileDeviceStateLoadsSendsOnceReady() async throws {
        let fixture = try BatchFixture()
        defer { fixture.remove() }
        let clock = BatchTestClock()
        let sleeper = BatchSleepGate()
        let client = ControlledBatchClient(holds: false)
        _ = try await fixture.enqueue(at: clock.now())
        let device = HeldBatchDevice(device: fixture.device)
        await device.gate.holdNext()
        let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper, deviceStore: device)
        let activation = Task { await coordinator.activate(fixture.account) }
        await eventually { await device.gate.isHolding() }
        coordinator.sendPendingNow()
        await device.gate.release()
        await activation.value
        await eventually { (try? await fixture.queue.count()) == 0 }
        let sent = await client.batches()
        XCTAssertEqual(sent.count, 1)
        let waits = await sleeper.count()
        XCTAssertEqual(waits, 0)
        await coordinator.activate(nil)
    }

    func testLogoutOrAccountSwitchForgetsTheImmediateSendRequest() async throws {
        for switchesAccount in [false, true] {
            let fixture = try BatchFixture()
            defer { fixture.remove() }
            let clock = BatchTestClock()
            let sleeper = BatchSleepGate()
            let client = ControlledBatchClient(holds: false)
            let other = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
            let next = switchesAccount ? other : fixture.account
            _ = try await fixture.enqueue(accountID: next.id, at: clock.now())
            let device = HeldBatchDevice(device: fixture.device)
            await device.gate.holdNext()
            let coordinator = fixture.coordinator(client: client, clock: clock, sleeper: sleeper, deviceStore: device)
            let activation = Task { await coordinator.activate(fixture.account) }
            await eventually { await device.gate.isHolding() }
            coordinator.sendPendingNow()
            if !switchesAccount { await coordinator.activate(nil) }
            await coordinator.activate(next)
            await device.gate.release()
            await activation.value
            await eventually { await sleeper.count() == 1 }
            let sent = await client.batches()
            XCTAssertTrue(sent.isEmpty, "switchesAccount: \(switchesAccount)")
            await coordinator.activate(nil)
        }
    }

    private func eventually(_ condition: () async -> Bool) async {
        // Sleeps rather than yields: draining a few hundred records takes real time.
        for _ in 0..<3_000 { if await condition() { return }; try? await Task.sleep(for: .milliseconds(1)) }
        XCTFail("Controlled operation did not finish")
    }
}

private struct BatchFixture {
    let directory: URL
    let queue: EncryptedActivityQueue
    let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
    let device = UUID()
    init(keyStore: any ActivityQueueKeyStoring = CoordinatorBatchKey()) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"), keyStore: keyStore)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
    func enqueue(accountID: UUID? = nil, at now: Date) async throws -> QueuedActivity {
        try await queue.enqueue(accountID: accountID ?? account.id, deviceID: device, observedAt: now,
            timezoneID: "Asia/Seoul", utcOffsetMinutes: 540, enqueuedAt: now) { .observation(.init(metadata: $0, context: .opaque)) }
    }
    func sql(_ sql: String) throws {
        var database: OpaquePointer?
        guard sqlite3_open(directory.appendingPathComponent("queue.sqlite").path, &database) == SQLITE_OK else { throw MosemoAPIError.activityQueueStorageFailed }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw MosemoAPIError.activityQueueStorageFailed }
    }
    @MainActor func coordinator(client: ControlledBatchClient, clock: BatchTestClock, sleeper: BatchSleepGate,
                               auth: @escaping @MainActor (UUID) -> Void = { _ in },
                               accepted: @escaping @MainActor (UUID) -> Void = { _ in },
                               deviceStore: (any DeviceRegistrationStateStoring)? = nil,
                               status: @escaping @MainActor (String) -> Void = { _ in }) -> OfflineActivityCoordinator {
        OfflineActivityCoordinator(queue: queue, client: client,
            deviceStateStore: deviceStore ?? CoordinatorBatchDevice(device: device),
            batchClock: { clock.now() }, sleepBeforeBatch: { await sleeper.wait($0) },
            sleepBeforeRetry: { await sleeper.wait($0) }, retryJitter: { 1 },
            onAuthenticationFailure: auth, onActivityAccepted: accepted, onStatus: { status($1) })
    }
}
private final class BatchTestClock: @unchecked Sendable {
    private let lock = NSLock()
    // Whole seconds (enqueuedAt is stored in ms) and ahead of Date()-stamped collection-state records.
    private var value = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 2 * ActivityBatchPolicy.maximumWait)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: Double) { lock.lock(); defer { lock.unlock() }; value.addTimeInterval(seconds) }
}
private actor BatchSleepGate {
    private var values: [Double] = []
    private var continuations: [UUID: CheckedContinuation<Void, Never>] = [:]
    func count() -> Int { values.count }
    func delays() -> [Double] { values }
    func wait(_ seconds: Double) async {
        let id = UUID()
        values.append(seconds)
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() } else { continuations[id] = continuation }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) { continuations.removeValue(forKey: id)?.resume() }
    func release() {
        guard let id = continuations.keys.first else { return }
        continuations.removeValue(forKey: id)?.resume()
    }
}
private struct CoordinatorBatchKey: ActivityQueueKeyStoring { func loadOrCreateKey() async throws -> Data { Data(repeating: 6, count: 32) } }
private struct CoordinatorBatchDevice: DeviceRegistrationStateStoring {
    let device: UUID
    func load(for accountID: UUID) async throws -> DeviceRegistrationState { .init(deviceID: device) }
    func save(_ state: DeviceRegistrationState, for accountID: UUID) async throws {}
    func delete(for accountID: UUID) async throws {}
}
/// Suspends the next call so a test can act while the coordinator is waiting on it.
private actor HoldGate {
    private var armed = false
    private var continuation: CheckedContinuation<Void, Never>?
    func holdNext() { armed = true }
    func isHolding() -> Bool { continuation != nil }
    func pass() async {
        guard armed else { return }
        armed = false
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}
private struct HeldBatchKey: ActivityQueueKeyStoring {
    let gate = HoldGate()
    func loadOrCreateKey() async throws -> Data { await gate.pass(); return Data(repeating: 6, count: 32) }
}
private struct HeldBatchDevice: DeviceRegistrationStateStoring {
    let device: UUID
    let gate = HoldGate()
    func load(for accountID: UUID) async throws -> DeviceRegistrationState { await gate.pass(); return .init(deviceID: device) }
    func save(_ state: DeviceRegistrationState, for accountID: UUID) async throws {}
    func delete(for accountID: UUID) async throws {}
}
private actor ControlledBatchClient: MosemoAPIClient {
    let holds: Bool
    private var sent: [ActivityBatch] = []
    private var continuation: CheckedContinuation<Void, Error>?
    private var active = 0
    private var peak = 0
    init(holds: Bool) { self.holds = holds }
    func batches() -> [ActivityBatch] { sent }
    func maximum() -> Int { peak }
    func release(error: MosemoAPIError? = nil) {
        if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
        continuation = nil
    }
    func createActivityBatch(_ batch: ActivityBatch) async throws -> ActivityBatchResult {
        active += 1; peak = max(peak, active)
        defer { active -= 1 }
        sent.append(batch)
        if holds { try await withCheckedThrowingContinuation { continuation = $0 } }
        return .init(batchID: batch.id)
    }
    nonisolated func makeKakaoLoginURL(codeChallenge: String) throws -> URL { fatalError("unused") }
    func authenticate(authorizationCode: String, codeVerifier: String) async throws -> Account { fatalError("unused") }
    func currentAccount() async throws -> Account { fatalError("unused") }
    func registerDevice(idempotencyKey: UUID) async throws -> Device { fatalError("unused") }
    func deleteAccount() async throws { fatalError("unused") }
    func signOut() async throws {}
    func fetch(day: TimelineDate, timeZoneID: String) async throws -> TimelineDay { fatalError("unused") }
}
