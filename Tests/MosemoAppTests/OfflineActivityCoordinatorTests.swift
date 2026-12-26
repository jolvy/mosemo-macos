import CollectorCore
import Foundation
import SQLite3
import XCTest
@testable import MosemoAPI
@testable import MosemoApp

@MainActor
final class OfflineActivityCoordinatorTests: XCTestCase {
    func testOnlyMatchingAcceptedUploadPublishesAccountAfterRetry() async throws {
        for mismatch in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                                  lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
            let device = UUID()
            let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                                   keyStore: QueueTestKeyStore())
            _ = try await queue.enqueue(accountID: account.id, deviceID: device, observedAt: .now,
                                        timezoneID: "Asia/Seoul", utcOffsetMinutes: 540) { metadata in
                .observation(ActivityObservation(metadata: metadata, context: .opaque))
            }
            var acceptedAccounts: [UUID] = []
            var statuses: [String] = []
            let coordinator = OfflineActivityCoordinator(queue: queue,
                client: QueueTestClient(firstError: .networkUnavailable, mismatchedAcknowledgement: mismatch),
                deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) }, sleepBeforeRetry: { _ in },
                onActivityAccepted: { acceptedAccounts.append($0) },
                onStatus: { _, status in statuses.append(status) })
            await coordinator.activate(account)
            XCTAssertTrue(acceptedAccounts.isEmpty)
            for _ in 0..<100 {
                if statuses.contains(mismatch ? "수락 확인 필요" : "동기화 완료") { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(acceptedAccounts, mismatch ? [] : [account.id])
        }
    }

    func testEraseAccountDataStopsSendingAndDeletesOnlyThatAccountsQueue() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("queue.sqlite")
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let otherAccountID = UUID()
        let device = UUID()
        let queue = try EncryptedActivityQueue(databaseURL: databaseURL, keyStore: QueueTestKeyStore())
        for accountID in [account.id, otherAccountID] {
            _ = try await queue.enqueue(accountID: accountID, deviceID: device, observedAt: .now,
                                        timezoneID: "Asia/Seoul", utcOffsetMinutes: 540) { metadata in
                .observation(ActivityObservation(metadata: metadata, context: .opaque))
            }
        }
        var statuses: [String] = []
        let coordinator = OfflineActivityCoordinator(queue: queue, client: QueueTestClient(firstError: .validationFailed),
            deviceStateStore: QueueTestDeviceStore(deviceID: device),
            batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            onStatus: { _, status in statuses.append(status) })
        await coordinator.activate(account)
        for _ in 0..<100 {
            if statuses.contains("조치 필요 · 기록 보존 중") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try activityQueueRowCounts(databaseURL, accountID: account.id), [1, 1, 1])
        coordinator.record(makeActivityEvent(appBundleID: "com.example.unsent"), browserContext: nil)

        try await coordinator.eraseAccountData(account.id)

        XCTAssertEqual(try activityQueueRowCounts(databaseURL, accountID: account.id), [0, 0, 0])
        XCTAssertEqual(try activityQueueRowCounts(databaseURL, accountID: otherAccountID), [1, 0, 1])
        coordinator.record(makeActivityEvent(appBundleID: "com.example.after"), browserContext: nil)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(try activityQueueRowCounts(databaseURL, accountID: account.id), [0, 0, 0])
    }

    func testCoordinatorPersistsRapidInterleavedInputsInCallOrderWhileFirstWriteIsDelayed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let keyStore = ControllableQueueTestKeyStore()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: keyStore)
        var statuses: [String] = []
        let coordinator = OfflineActivityCoordinator(
            queue: queue,
            client: QueueTestClient(firstError: .validationFailed),
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            onStatus: { _, status in statuses.append(status) }
        )
        await coordinator.activate(account)
        for _ in 0..<100 {
            if statuses.contains("동기화 완료") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(30))

        await keyStore.delayNextLoad()
        coordinator.record(makeActivityEvent(appBundleID: "com.example.first"), browserContext: nil)
        for _ in 0..<100 {
            if await keyStore.hasBlockedLoad() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let hasBlockedLoad = await keyStore.hasBlockedLoad()
        XCTAssertTrue(hasBlockedLoad)

        coordinator.recordCollectionState(.suspended, reason: "test_pause")
        coordinator.record(makeActivityEvent(appBundleID: "com.example.second"), browserContext: nil)
        try await Task.sleep(for: .milliseconds(30))
        let loadCountBeforeRelease = await keyStore.loadCount()
        XCTAssertEqual(loadCountBeforeRelease, 2, "Only the first write should have reached the queue")

        await keyStore.releaseBlockedLoad()
        for _ in 0..<100 {
            if try await queue.count(accountID: account.id) == 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let records = try await drainRecords(from: queue, accountID: account.id, deviceID: device)
        XCTAssertEqual(records.map(\.sequence), [1, 2, 3])
        XCTAssertEqual(records.map(\.kind), [
            .observation(bundleID: "com.example.first"),
            .collectionState(state: .suspended, reason: "test_pause"),
            .observation(bundleID: "com.example.second"),
        ])
    }

    func testFirstWriteFailureStopsAcceptingRecordsAndReportsStorageFailureOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let keyStore = FailingQueueTestKeyStore(failingLoad: 2)
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: keyStore)
        var failureCount = 0
        var statuses: [String] = []
        let coordinator = OfflineActivityCoordinator(
            queue: queue,
            client: QueueTestClient(),
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            onStorageFailure: { failureCount += 1 },
            onStatus: { _, status in statuses.append(status) }
        )
        await coordinator.activate(account)
        try await Task.sleep(for: .milliseconds(50))

        coordinator.record(makeActivityEvent(appBundleID: "com.example.failed"), browserContext: nil)
        for _ in 0..<100 {
            if failureCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        coordinator.record(makeActivityEvent(appBundleID: "com.example.ignored"), browserContext: nil)
        coordinator.recordCollectionState(.suspended, reason: "ignored_after_failure")
        try await Task.sleep(for: .milliseconds(30))

        let keyLoads = await keyStore.loadCount()
        let pendingCount = try await queue.count(accountID: account.id)
        XCTAssertEqual(failureCount, 1)
        XCTAssertEqual(keyLoads, 2)
        XCTAssertEqual(pendingCount, 0)
        XCTAssertTrue(statuses.contains("저장소 복구 필요 · 기록되지 않음"))
    }

    func testAcceptedWriteKeepsCapturedAccountAcrossAccountChangeWithoutSendingOldGeneration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstAccount = Account(id: UUID(), provider: .kakao, createdAt: .now,
                                   lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let secondAccount = Account(id: UUID(), provider: .kakao, createdAt: .now,
                                    lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let keyStore = ControllableQueueTestKeyStore()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: keyStore)
        let sentCurrentAccount = expectation(description: "Current account send was attempted")
        let client = QueueTestClient(firstError: .validationFailed,
                                     onRecord: { sentCurrentAccount.fulfill() })
        let coordinator = OfflineActivityCoordinator(
            queue: queue,
            client: client,
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            onStatus: { _, _ in }
        )
        await coordinator.activate(firstAccount)
        try await Task.sleep(for: .milliseconds(50))

        await keyStore.delayNextLoad()
        coordinator.record(makeActivityEvent(appBundleID: "com.example.first-account"), browserContext: nil)
        for _ in 0..<100 {
            if await keyStore.hasBlockedLoad() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await coordinator.activate(secondAccount)
        coordinator.record(makeActivityEvent(appBundleID: "com.example.second-account"), browserContext: nil)
        await keyStore.releaseBlockedLoad()

        for _ in 0..<100 {
            let firstCount = try await queue.count(accountID: firstAccount.id)
            let secondCount = try await queue.count(accountID: secondAccount.id)
            if firstCount == 1 && secondCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Persistence and network dispatch are separate asynchronous steps. Do not
        // destructively inspect the queue before the sender has read its batch.
        await fulfillment(of: [sentCurrentAccount], timeout: 3)
        let firstRecords = try await drainRecords(from: queue, accountID: firstAccount.id, deviceID: device)
        let secondRecords = try await drainRecords(from: queue, accountID: secondAccount.id, deviceID: device)
        let sentRecords = await client.records()
        XCTAssertEqual(firstRecords.map(\.kind), [.observation(bundleID: "com.example.first-account")])
        XCTAssertEqual(secondRecords.map(\.kind), [.observation(bundleID: "com.example.second-account")])
        XCTAssertEqual(sentRecords.count, 1)
        guard sentRecords.count == 1 else { return }
        guard case .observation(let sentObservation) = sentRecords[0],
              case .detailed(let sentDetails) = sentObservation.context else {
            return XCTFail("Expected the current account observation to be sent")
        }
        XCTAssertEqual(sentDetails.app.bundleID, .captured("com.example.second-account"))
    }

    func testOrdinaryUnavailableObservationRemainsDiagnosticOnly() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: QueueTestKeyStore())
        let coordinator = OfflineActivityCoordinator(
            queue: queue,
            client: QueueTestClient(),
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            onStatus: { _, _ in }
        )
        await coordinator.activate(account)

        coordinator.record(SafeActivityEvent(
            eventType: .activity,
            appBundleID: nil,
            registeredDomain: nil,
            surfaceType: .unavailable,
            transitionType: .observationUnavailable,
            observationState: .unavailable,
            inputOccurred: nil,
            occurredAt: .now,
            detectionLatencyMilliseconds: 0,
            protectedContext: false
        ), browserContext: nil)
        try await Task.sleep(for: .milliseconds(30))

        let pendingCount = try await queue.count(accountID: account.id)
        XCTAssertEqual(pendingCount, 0)
    }

    func testSynchronizationUnavailableStopsCollectionAndShowsPersistentRecoveryStatus() {
        let preferenceKey = "io.mosemo.activityTrackingEnabled"
        let defaults = UserDefaults.standard
        let previousValue = defaults.object(forKey: preferenceKey)
        defaults.set(true, forKey: preferenceKey)
        defer {
            if let previousValue {
                defaults.set(previousValue, forKey: preferenceKey)
            } else {
                defaults.removeObject(forKey: preferenceKey)
            }
        }
        let viewModel = CollectorViewModel()
        XCTAssertTrue(viewModel.collectionAllowed)

        viewModel.synchronizationUnavailable()

        XCTAssertFalse(viewModel.collectionAllowed)
        XCTAssertEqual(viewModel.synchronizationStatus, "저장소 복구 필요 · 기록되지 않음")
        XCTAssertTrue(viewModel.activityTrackingStatusText.contains("저장소 복구 필요"))
        XCTAssertTrue(viewModel.statusMessage.contains("기록되지 않습니다"))

        viewModel.setActivityTrackingEnabled(false)
        viewModel.setActivityTrackingEnabled(true)
        XCTAssertFalse(viewModel.collectionAllowed)
        XCTAssertEqual(viewModel.synchronizationStatus, "저장소 복구 필요 · 기록되지 않음")
        XCTAssertTrue(viewModel.statusMessage.contains("기록되지 않습니다"))
    }

    func testCoordinatorSendsOnlyPersistedRecordsInSequenceAndRemovesAcknowledgedItems() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let client = QueueTestClient()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: QueueTestKeyStore())
        let coordinator = OfflineActivityCoordinator(queue: queue, client: client,
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) }, onStatus: { _, _ in })

        _ = try await queue.enqueue(accountID: account.id, deviceID: device, observedAt: .now,
                                    timezoneID: "Asia/Seoul", utcOffsetMinutes: 540) { metadata in
            .collectionStateChanged(CollectionStateChange(metadata: metadata, state: .active, reason: "test"))
        }
        await coordinator.activate(account)
        coordinator.record(SafeActivityEvent(eventType: .activity, appBundleID: "com.example.editor",
            registeredDomain: nil, surfaceType: .application, transitionType: .appSwitch,
            observationState: .observed, inputOccurred: nil, occurredAt: .now,
            detectionLatencyMilliseconds: 0, protectedContext: false), browserContext: nil)

        for _ in 0..<100 {
            let sent = await client.sequences()
            let pending = try await queue.count(accountID: account.id)
            if sent.count == 2 && pending == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let sequences = await client.sequences()
        let pendingCount = try await queue.count(accountID: account.id)
        let maximumInFlight = await client.maximumConcurrentRequests()
        XCTAssertEqual(sequences, [1, 2])
        XCTAssertEqual(pendingCount, 0)
        XCTAssertEqual(maximumInFlight, 1)
    }

    func testCoordinatorRetriesIdenticalHeadAndHonorsLongerRetryAfter() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let retryWaits = RetryWaitRecorder()
        let client = QueueTestClient(firstError: .retryableServerError(statusCode: 503, retryAfter: 3))
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: QueueTestKeyStore())
        _ = try await queue.enqueue(accountID: account.id, deviceID: device, observedAt: .now,
                                    timezoneID: "Asia/Seoul", utcOffsetMinutes: 540) { metadata in
            .collectionStateChanged(CollectionStateChange(metadata: metadata, state: .active, reason: "test"))
        }
        let coordinator = OfflineActivityCoordinator(queue: queue, client: client,
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            sleepBeforeRetry: { seconds in await retryWaits.append(seconds) },
            retryJitter: { 0.5 }, onStatus: { _, _ in })

        await coordinator.activate(account)
        for _ in 0..<100 {
            let pending = try await queue.count(accountID: account.id)
            if pending == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let records = await client.records()
        let delays = await retryWaits.delays()
        let pending = try await queue.count(accountID: account.id)
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[0], records[1])
        XCTAssertEqual(delays, [3])
        XCTAssertEqual(pending, 0)
    }

    func testCoordinatorPreservesRecordWhenAcknowledgementEventIDDoesNotMatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let client = QueueTestClient(mismatchedAcknowledgement: true)
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: QueueTestKeyStore())
        _ = try await queue.enqueue(accountID: account.id, deviceID: device, observedAt: .now,
                                    timezoneID: "Asia/Seoul", utcOffsetMinutes: 540) { metadata in
            .collectionStateChanged(CollectionStateChange(metadata: metadata, state: .active, reason: "test"))
        }
        var statuses: [String] = []
        let coordinator = OfflineActivityCoordinator(queue: queue, client: client,
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) }, onStatus: { _, status in statuses.append(status) })

        await coordinator.activate(account)
        for _ in 0..<100 {
            if statuses.contains("수락 확인 필요") { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let pending = try await queue.count(accountID: account.id)
        let sequences = await client.sequences()
        XCTAssertEqual(pending, 1)
        XCTAssertEqual(sequences, [1])
        XCTAssertTrue(statuses.contains("수락 확인 필요"))

        coordinator.record(SafeActivityEvent(eventType: .activity, appBundleID: "com.example.editor",
            registeredDomain: nil, surfaceType: .application, transitionType: .appSwitch,
            observationState: .observed, inputOccurred: nil, occurredAt: .now,
            detectionLatencyMilliseconds: 0, protectedContext: false), browserContext: nil)
        try await Task.sleep(for: .milliseconds(40))
        let sequencesAfterNewRecord = await client.sequences()
        let pendingAfterNewRecord = try await queue.count(accountID: account.id)
        XCTAssertEqual(sequencesAfterNewRecord, [1])
        XCTAssertEqual(pendingAfterNewRecord, 2)
        XCTAssertEqual(statuses.last, "수락 확인 필요")
    }

    func testProtectedActivityPersistsOnlyOpaqueContext() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: QueueTestKeyStore())
        let coordinator = OfflineActivityCoordinator(queue: queue, client: QueueTestClient(firstError: .validationFailed),
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) }, onStatus: { _, _ in })
        await coordinator.activate(account)

        coordinator.record(SafeActivityEvent(eventType: .activity, appBundleID: "com.google.Chrome",
            registeredDomain: nil, surfaceType: .browserPage, transitionType: .chromeTabSwitch,
            observationState: .observed, inputOccurred: nil, occurredAt: .now,
            detectionLatencyMilliseconds: 0, protectedContext: true),
            browserContext: TransientBrowserContext(title: "private title", url: "https://private.test/path"))
        for _ in 0..<100 {
            if try await queue.count(accountID: account.id) == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let saved = try await queue.first(accountID: account.id, deviceID: device)
        guard case .observation(let observation)? = saved?.record else {
            return XCTFail("Expected a saved observation")
        }
        XCTAssertEqual(observation.context, .opaque)
    }

    func testApplicationWindowTitleIsPersistedForGenericAppObservation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: QueueTestKeyStore())
        let coordinator = OfflineActivityCoordinator(
            queue: queue,
            client: QueueTestClient(firstError: .validationFailed),
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            onStatus: { _, _ in }
        )
        await coordinator.activate(account)

        coordinator.record(
            makeActivityEvent(appBundleID: "com.kakao.KakaoTalkMac"),
            browserContext: nil,
            windowTitle: "KakaoTalk - Example conversation"
        )
        for _ in 0..<100 {
            if try await queue.count(accountID: account.id) == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let saved = try await queue.first(accountID: account.id, deviceID: device)
        guard case .observation(let observation)? = saved?.record,
              case .detailed(let detail) = observation.context else {
            return XCTFail("Expected a detailed application observation")
        }
        XCTAssertEqual(detail.app.bundleID, .captured("com.kakao.KakaoTalkMac"))
        XCTAssertEqual(
            detail.window,
            .captured(title: ActivityPrivacyFilter.title("KakaoTalk - Example conversation"))
        )
        XCTAssertEqual(detail.web, .notApplicable)
    }

    func testFirefoxSchemeLessAddressReachesPersistence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: QueueTestKeyStore())
        let coordinator = OfflineActivityCoordinator(
            queue: queue,
            client: QueueTestClient(firstError: .validationFailed),
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            onStatus: { _, _ in }
        )
        await coordinator.activate(account)

        let firefox = SystemEventsClient().observation(for: ApplicationWindowContext(
            title: "Example", browserURL: "example.com/path?query=value#section"))
        coordinator.record(SafeActivityEvent(eventType: .activity,
            appBundleID: SystemEventsClient.firefoxBundleID,
            registeredDomain: firefox.classification.registeredDomain,
            surfaceType: firefox.classification.surfaceType,
            transitionType: .appSwitch,
            observationState: firefox.classification.observationState,
            inputOccurred: nil, occurredAt: .now,
            detectionLatencyMilliseconds: 0,
            protectedContext: firefox.classification.protectedContext),
            browserContext: firefox.diagnosticContext,
            windowTitle: firefox.diagnosticContext?.windowTitle)
        for _ in 0..<100 {
            if try await queue.count(accountID: account.id) == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let saved = try await queue.first(accountID: account.id, deviceID: device)
        guard case .observation(let observation)? = saved?.record,
              case .detailed(let detail) = observation.context else {
            return XCTFail("Expected a detailed application observation")
        }
        guard case .browser(let browser) = detail.web else {
            return XCTFail("Expected persisted Firefox web context")
        }
        XCTAssertEqual(browser.url, .captured("example.com/path?query=value#section"))
    }

    func testQueueReadFailureStopsSendingAndPreservesPendingRecord() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let databaseURL = directory.appendingPathComponent("queue.sqlite")
        let writeQueue = try EncryptedActivityQueue(databaseURL: databaseURL, keyStore: QueueTestKeyStore())
        _ = try await writeQueue.enqueue(accountID: account.id, deviceID: device, observedAt: .now,
                                         timezoneID: "Asia/Seoul", utcOffsetMinutes: 540) { metadata in
            .collectionStateChanged(CollectionStateChange(metadata: metadata, state: .active, reason: "test"))
        }
        let unreadableQueue = try EncryptedActivityQueue(databaseURL: databaseURL, keyStore: QueueTestKeyStore(fails: true))
        var statuses: [String] = []
        let client = QueueTestClient()
        let coordinator = OfflineActivityCoordinator(queue: unreadableQueue, client: client,
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) }, onStatus: { _, status in statuses.append(status) })

        await coordinator.activate(account)
        for _ in 0..<100 {
            if statuses.contains("복구 필요 · 기록 보존 중") { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let sequences = await client.sequences()
        let pending = try await unreadableQueue.count(accountID: account.id)
        XCTAssertEqual(sequences, [])
        XCTAssertEqual(pending, 1)
        XCTAssertTrue(statuses.contains("복구 필요 · 기록 보존 중"))
    }

    func testEmbeddedContentURLIsPersistedAsRedactedEvenWhenClassifierMarkedItUnavailable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: QueueTestKeyStore())
        let coordinator = OfflineActivityCoordinator(queue: queue, client: QueueTestClient(firstError: .validationFailed),
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) }, onStatus: { _, _ in })
        await coordinator.activate(account)

        coordinator.record(SafeActivityEvent(eventType: .activity, appBundleID: "com.google.Chrome",
            registeredDomain: nil, surfaceType: .unavailable, transitionType: .observationUnavailable,
            observationState: .unavailable, inputOccurred: nil, occurredAt: .now,
            detectionLatencyMilliseconds: 0, protectedContext: false),
            browserContext: TransientBrowserContext(title: "private", url: "javascript:secret()"))
        for _ in 0..<100 {
            if try await queue.count(accountID: account.id) == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let saved = try await queue.first(accountID: account.id, deviceID: device)
        guard case .observation(let observation)? = saved?.record,
              case .detailed(let detail) = observation.context,
              case .browser(let browser) = detail.web else {
            return XCTFail("Expected a detailed browser observation")
        }
        XCTAssertEqual(browser.url, .redacted(reason: "embedded_content_scheme"))
        XCTAssertEqual(detail.app.bundleID, .absent)
        XCTAssertEqual(browser.tabTitle, .unavailable(reason: "observation_unavailable"))
    }

    func testRestartAfterLostResponseReplaysTheExactPersistedRecord() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("queue.sqlite")
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let keyStore = QueueTestKeyStore()
        let originalQueue = try EncryptedActivityQueue(databaseURL: databaseURL, keyStore: keyStore)
        let original = try await originalQueue.enqueue(accountID: account.id, deviceID: device, observedAt: .now,
            timezoneID: "Asia/Seoul", utcOffsetMinutes: 540) { metadata in
                .observation(ActivityObservation(metadata: metadata, context: .opaque))
            }
        let retryWaits = RetryWaitRecorder()
        let firstClient = QueueTestClient(firstError: .networkUnavailable)
        let firstCoordinator = OfflineActivityCoordinator(queue: originalQueue, client: firstClient,
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            sleepBeforeRetry: { seconds in
                await retryWaits.append(seconds)
                try? await Task.sleep(for: .seconds(seconds))
            }, retryJitter: { 0.5 }, onStatus: { _, _ in })

        await firstCoordinator.activate(account)
        for _ in 0..<100 {
            if !(await retryWaits.delays()).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await firstCoordinator.activate(nil)

        let firstAttempt = await firstClient.records()
        let reopenedQueue = try EncryptedActivityQueue(databaseURL: databaseURL, keyStore: keyStore)
        let replayClient = QueueTestClient()
        let restartedCoordinator = OfflineActivityCoordinator(queue: reopenedQueue, client: replayClient,
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) }, onStatus: { _, _ in })
        await restartedCoordinator.activate(account)
        for _ in 0..<100 {
            if try await reopenedQueue.count(accountID: account.id) == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let replay = await replayClient.records()
        let pending = try await reopenedQueue.count(accountID: account.id)
        let originalBatches = await firstClient.batches()
        let replayBatches = await replayClient.batches()
        XCTAssertEqual(originalBatches.map(\.id), replayBatches.map(\.id))
        XCTAssertEqual(originalBatches.map(\.body), replayBatches.map(\.body))
        XCTAssertEqual(firstAttempt, [original.record])
        XCTAssertEqual(replay, [original.record])
        XCTAssertEqual(pending, 0)
    }

    // AC-M4
    func testAcceptanceWindowRejectionDropsIndexedRecordAndResendsRestWithNewBatchID() async throws {
        let fixture = try await AcceptanceWindowFixture(error: .activityRecordsOutsideAcceptanceWindow(indices: [1]))
        defer { fixture.remove() }

        await fixture.coordinator.activate(fixture.account)
        try await fixture.waitUntil { try await fixture.queue.count(accountID: fixture.account.id) == 0 }

        let batches = await fixture.client.batches()
        XCTAssertEqual(batches.count, 2)
        XCTAssertEqual(batches[0].items, fixture.items)
        XCTAssertNotEqual(batches[1].id, batches[0].id)
        XCTAssertEqual(batches[1].items, [fixture.items[0], fixture.items[2]])
        XCTAssertFalse(fixture.statuses.values.contains("조치 필요 · 기록 보존 중"))
        XCTAssertEqual(fixture.statuses.values.last, "동기화 완료")
    }

    // AC-M5
    func testAcceptanceWindowRejectionOfEveryRecordEmptiesQueue() async throws {
        let fixture = try await AcceptanceWindowFixture(error: .activityRecordsOutsideAcceptanceWindow(indices: [0, 1, 2]))
        defer { fixture.remove() }

        await fixture.coordinator.activate(fixture.account)
        try await fixture.waitUntil { fixture.statuses.values.last == "동기화 완료" }

        let batches = await fixture.client.batches()
        let pending = try await fixture.queue.count(accountID: fixture.account.id)
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(pending, 0)
    }

    // AC-M5: an unreadable (mapped to validationFailed) or out-of-range rejection deletes nothing.
    func testUnusableAcceptanceWindowRejectionKeepsQueueAndNeedsAction() async throws {
        for error in [MosemoAPIError.validationFailed, .activityRecordsOutsideAcceptanceWindow(indices: [3])] {
            let fixture = try await AcceptanceWindowFixture(error: error)
            defer { fixture.remove() }

            await fixture.coordinator.activate(fixture.account)
            try await fixture.waitUntil { fixture.statuses.values.last == "조치 필요 · 기록 보존 중" }

            let batches = await fixture.client.batches()
            let pending = try await fixture.queue.count(accountID: fixture.account.id)
            XCTAssertEqual(batches.count, 1, "\(error)")
            XCTAssertEqual(pending, 3, "\(error)")
        }
    }

    func testServerRejectionOfOldRecordsInAMixedBatchDropsOnlyThose() async throws {
        let hour: TimeInterval = 3_600
        let fixture = try await AcceptanceWindowFixture(error: .activityRecordsOutsideAcceptanceWindow(indices: [0, 2]),
                                                        ages: [25 * hour, 0, 48 * hour])
        defer { fixture.remove() }

        await fixture.coordinator.activate(fixture.account)
        try await fixture.waitUntil { fixture.statuses.values.last == "동기화 완료" }

        let batches = await fixture.client.batches()
        XCTAssertEqual(batches.map(\.items), [fixture.items, [fixture.items[1]]])
        XCTAssertEqual(Set(batches.map(\.id)).count, 2)
    }

    func testServerRejectionOfAWholeOldBatchDropsItAndSendsTheNextOne() async throws {
        let dayAndAnHour: TimeInterval = 25 * 3_600
        let fixture = try await AcceptanceWindowFixture(
            error: .activityRecordsOutsideAcceptanceWindow(indices: Array(0..<200)), recordCount: 201,
            ages: Array(repeating: dayAndAnHour, count: 200))
        defer { fixture.remove() }

        await fixture.coordinator.activate(fixture.account)
        try await fixture.waitUntil { fixture.statuses.values.last == "동기화 완료" }

        let batches = await fixture.client.batches()
        let pending = try await fixture.queue.count(accountID: fixture.account.id)
        XCTAssertEqual(batches.map(\.items), [Array(fixture.items.prefix(200)), [fixture.items[200]]])
        XCTAssertEqual(pending, 0)
    }

    func testInvalidArgumentRejectionDropsIndexedRecordAndResendsRestWithNewBatchID() async throws {
        let fixture = try await AcceptanceWindowFixture(error: .activityBatchRejectedAsInvalid(indices: [1]))
        defer { fixture.remove() }

        await fixture.coordinator.activate(fixture.account)
        try await fixture.waitUntil { fixture.statuses.values.last == "동기화 완료" }

        let batches = await fixture.client.batches()
        XCTAssertEqual(batches.count, 2)
        guard batches.count == 2 else { return }
        XCTAssertEqual(batches[0].items, fixture.items)
        XCTAssertNotEqual(batches[1].id, batches[0].id)
        XCTAssertEqual(batches[1].items, [fixture.items[0], fixture.items[2]])
        XCTAssertFalse(fixture.statuses.values.contains("조치 필요 · 기록 보존 중"))
        XCTAssertEqual(fixture.statuses.values.last, "동기화 완료")
    }

    func testInvalidArgumentRejectionOfWholeBatchDropsItAndSendsTheFollowingRecords() async throws {
        let fixture = try await AcceptanceWindowFixture(error: .activityBatchRejectedAsInvalid(indices: nil),
                                                        recordCount: 201)
        defer { fixture.remove() }

        await fixture.coordinator.activate(fixture.account)
        try await fixture.waitUntil { fixture.statuses.values.last == "동기화 완료" }

        let batches = await fixture.client.batches()
        let pending = try await fixture.queue.count(accountID: fixture.account.id)
        XCTAssertEqual(batches.map(\.items.count), [200, 1])
        XCTAssertEqual(batches.last?.items, [fixture.items[200]])
        XCTAssertEqual(pending, 0)
        XCTAssertFalse(fixture.statuses.values.contains("조치 필요 · 기록 보존 중"))
    }

    func testRepeatedInvalidArgumentRejectionsEndWhenTheQueueIsEmpty() async throws {
        let rejection = MosemoAPIError.activityBatchRejectedAsInvalid(indices: [0])
        let fixture = try await AcceptanceWindowFixture(error: rejection, laterErrors: [rejection, rejection])
        defer { fixture.remove() }

        await fixture.coordinator.activate(fixture.account)
        try await fixture.waitUntil { fixture.statuses.values.last == "동기화 완료" }

        let batches = await fixture.client.batches()
        let pending = try await fixture.queue.count(accountID: fixture.account.id)
        XCTAssertEqual(batches.map(\.items), [fixture.items, Array(fixture.items[1...]), [fixture.items[2]]])
        XCTAssertEqual(pending, 0)
    }

    func testStorageFailureWhileDroppingKeepsRecordsAndBatchAndStopsSending() async throws {
        let fixture = try await AcceptanceWindowFixture(error: .activityBatchRejectedAsInvalid(indices: [1]))
        defer { fixture.remove() }
        // Fails after the record delete, so only a single transaction keeps the record.
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(fixture.databaseURL.path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, "CREATE TRIGGER fail_drop BEFORE DELETE ON activity_queue_batches BEGIN SELECT RAISE(ABORT,'test failure'); END", nil, nil, nil), SQLITE_OK)
        sqlite3_close(database)

        await fixture.coordinator.activate(fixture.account)
        try await fixture.waitUntil { fixture.statuses.values.last == "조치 필요 · 기록 보존 중" }
        fixture.coordinator.recordCollectionState(.active, reason: "after-failure")
        try await fixture.waitUntil { try await fixture.queue.count(accountID: fixture.account.id) == 4 }
        try await Task.sleep(for: .milliseconds(100))

        let batches = await fixture.client.batches()
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(try activityQueueRowCounts(fixture.databaseURL, accountID: fixture.account.id), [4, 1, 1])
        XCTAssertEqual(fixture.statuses.values.last, "조치 필요 · 기록 보존 중")
    }

    func testAuthenticationAndDeviceRejectionsKeepQueueAndNeedAction() async throws {
        for error in [MosemoAPIError.authenticationRequired, .activityDeviceNotFound] {
            let fixture = try await AcceptanceWindowFixture(error: error)
            defer { fixture.remove() }

            await fixture.coordinator.activate(fixture.account)
            try await fixture.waitUntil { fixture.statuses.values.last == "조치 필요 · 기록 보존 중" }

            let batches = await fixture.client.batches()
            let pending = try await fixture.queue.count(accountID: fixture.account.id)
            XCTAssertEqual(batches.count, 1, "\(error)")
            XCTAssertEqual(pending, 3, "\(error)")
        }
    }

    func testRestartUnblocksAStoredBatchTheServerRejectsAsInvalid() async throws {
        let fixture = try await AcceptanceWindowFixture(error: .validationFailed)
        defer { fixture.remove() }
        await fixture.coordinator.activate(fixture.account)
        try await fixture.waitUntil { fixture.statuses.values.last == "조치 필요 · 기록 보존 중" }
        await fixture.coordinator.activate(nil)
        let stored = await fixture.client.batches()

        let reopened = try EncryptedActivityQueue(databaseURL: fixture.databaseURL, keyStore: QueueTestKeyStore())
        let client = QueueTestClient(firstError: .activityBatchRejectedAsInvalid(indices: [1]))
        let statuses = StatusRecorder()
        let restarted = OfflineActivityCoordinator(queue: reopened, client: client,
            deviceStateStore: QueueTestDeviceStore(deviceID: fixture.device),
            batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            onStatus: { _, status in statuses.values.append(status) })
        await restarted.activate(fixture.account)
        try await fixture.waitUntil { statuses.values.last == "동기화 완료" }

        let replayed = await client.batches()
        XCTAssertEqual(replayed.count, 2)
        guard replayed.count == 2 else { return }
        XCTAssertEqual(replayed.first?.id, stored.first?.id)
        XCTAssertEqual(replayed.first?.body, stored.first?.body)
        XCTAssertNotEqual(replayed[1].id, replayed[0].id)
        XCTAssertEqual(replayed[1].items, [fixture.items[0], fixture.items[2]])
        let pending = try await reopened.count(accountID: fixture.account.id)
        XCTAssertEqual(pending, 0)
    }

    func testRecordInATimezoneTheServerRejectsDoesNotBlockTheQueue() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: QueueTestKeyStore())
        var items: [QueuedActivity] = []
        for (timezoneID, offset) in [("Asia/Seoul", 540), ("Europe/Paris", 120), ("Asia/Seoul", 540)] {
            items.append(try await queue.enqueue(accountID: account.id, deviceID: device, observedAt: .now,
                                                 timezoneID: timezoneID, utcOffsetMinutes: offset) { metadata in
                .observation(ActivityObservation(metadata: metadata, context: .opaque))
            })
        }
        let client = QueueTestClient()
        var statuses: [String] = []
        let coordinator = OfflineActivityCoordinator(queue: queue, client: client,
            deviceStateStore: QueueTestDeviceStore(deviceID: device),
            batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            onStatus: { _, status in statuses.append(status) })

        await coordinator.activate(account)
        for _ in 0..<200 {
            if statuses.last == "동기화 완료" { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let batches = await client.batches()
        let pending = try await queue.count(accountID: account.id)
        XCTAssertEqual(batches.map(\.items), [items])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(batches.first).body) as? [String: Any])
        let sent = try XCTUnwrap(body["records"] as? [[String: Any]])
        XCTAssertEqual(sent.map { $0["timezoneId"] as? String }, ["Asia/Seoul", "UTC", "Asia/Seoul"])
        XCTAssertEqual(pending, 0)
        XCTAssertFalse(statuses.contains { $0.contains("복구 필요") }, "\(statuses)")
        XCTAssertEqual(statuses.last, "동기화 완료")
    }

    func testEmptyQueueDoesNotStartARequestOrRetryTimer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now,
                              lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let client = QueueTestClient()
        let retryWaits = RetryWaitRecorder()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"),
                                               keyStore: QueueTestKeyStore())
        let coordinator = OfflineActivityCoordinator(queue: queue, client: client,
            deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            sleepBeforeRetry: { seconds in await retryWaits.append(seconds) },
            retryJitter: { 0.5 }, onStatus: { _, _ in })

        await coordinator.activate(account)
        try await Task.sleep(for: .milliseconds(40))

        let sequences = await client.sequences()
        let delays = await retryWaits.delays()
        XCTAssertEqual(sequences, [])
        XCTAssertEqual(delays, [])
    }
}

private func makeActivityEvent(appBundleID: String, occurredAt: Date = .now) -> SafeActivityEvent {
    SafeActivityEvent(
        eventType: .activity,
        appBundleID: appBundleID,
        registeredDomain: nil,
        surfaceType: .application,
        transitionType: .appSwitch,
        observationState: .observed,
        inputOccurred: nil,
        occurredAt: occurredAt,
        detectionLatencyMilliseconds: 0,
        protectedContext: false
    )
}

private struct SavedRecordSummary: Equatable {
    enum Kind: Equatable {
        case observation(bundleID: String?)
        case collectionState(state: CollectionStateChange.State, reason: String)
    }

    let sequence: Int
    let kind: Kind
}

private func drainRecords(
    from queue: EncryptedActivityQueue,
    accountID: UUID,
    deviceID: UUID
) async throws -> [SavedRecordSummary] {
    var records: [SavedRecordSummary] = []
    while let item = try await queue.first(accountID: accountID, deviceID: deviceID) {
        let kind: SavedRecordSummary.Kind
        switch item.record {
        case .observation(let observation):
            let bundleID: String?
            if case .detailed(let details) = observation.context,
               case .captured(let value) = details.app.bundleID {
                bundleID = value
            } else {
                bundleID = nil
            }
            kind = .observation(bundleID: bundleID)
        case .collectionStateChanged(let state):
            kind = .collectionState(state: state.state, reason: state.reason)
        }
        records.append(SavedRecordSummary(sequence: item.sequence, kind: kind))
        try await queue.acknowledge(
            accountID: accountID,
            deviceID: deviceID,
            sequence: item.sequence,
            eventID: item.eventID
        )
    }
    return records
}

private actor QueueTestClient: MosemoAPIClient {
    private var sentSequences: [Int] = []
    private var activeRequests = 0
    private var maximumRequests = 0
    private var errors: [MosemoAPIError]
    private var sentRecords: [ActivityRecord] = []
    private var sentBatches: [ActivityBatch] = []
    private let mismatchedAcknowledgement: Bool
    private let onRecord: @Sendable () -> Void

    init(firstError: MosemoAPIError? = nil, laterErrors: [MosemoAPIError] = [], mismatchedAcknowledgement: Bool = false,
         onRecord: @escaping @Sendable () -> Void = {}) {
        errors = [firstError].compactMap { $0 } + laterErrors
        self.mismatchedAcknowledgement = mismatchedAcknowledgement
        self.onRecord = onRecord
    }

    nonisolated func makeKakaoLoginURL(codeChallenge: String) throws -> URL { fatalError("unused") }
    func authenticate(authorizationCode: String, codeVerifier: String) async throws -> Account { fatalError("unused") }
    func currentAccount() async throws -> Account { fatalError("unused") }
    func registerDevice(idempotencyKey: UUID) async throws -> Device { fatalError("unused") }
    func deleteAccount() async throws { fatalError("unused") }
    func signOut() async throws { fatalError("unused") }
    func fetch(day: TimelineDate, timeZoneID: String) async throws -> TimelineDay { fatalError("unused") }

    func createActivityBatch(_ batch: ActivityBatch) async throws -> ActivityBatchResult {
        sentBatches.append(batch)
        sentSequences.append(contentsOf: batch.items.map(\.sequence))
        sentRecords.append(contentsOf: batch.items.map(\.record))
        onRecord()
        activeRequests += 1
        maximumRequests = max(maximumRequests, activeRequests)
        try await Task.sleep(for: .milliseconds(20))
        activeRequests -= 1
        if !errors.isEmpty { throw errors.removeFirst() }
        return ActivityBatchResult(batchID: mismatchedAcknowledgement ? UUID() : batch.id)
    }

    func sequences() -> [Int] { sentSequences }
    func maximumConcurrentRequests() -> Int { maximumRequests }
    func records() -> [ActivityRecord] { sentRecords }
    func batches() -> [ActivityBatch] { sentBatches }
}

@MainActor
private final class StatusRecorder {
    var values: [String] = []
}

@MainActor
private struct AcceptanceWindowFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
    let device = UUID()
    let queue: EncryptedActivityQueue
    let client: QueueTestClient
    let statuses = StatusRecorder()
    let coordinator: OfflineActivityCoordinator
    let items: [QueuedActivity]

    var databaseURL: URL { directory.appendingPathComponent("queue.sqlite") }

    /// `ages` is how long ago each leading record was observed; the others were observed now.
    init(error: MosemoAPIError, laterErrors: [MosemoAPIError] = [], recordCount: Int = 3,
         ages: [TimeInterval] = []) async throws {
        queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"), keyStore: QueueTestKeyStore())
        client = QueueTestClient(firstError: error, laterErrors: laterErrors)
        var items: [QueuedActivity] = []
        for number in 1...recordCount {
            let age = number <= ages.count ? ages[number - 1] : 0
            items.append(try await queue.enqueue(accountID: account.id, deviceID: device,
                                                 observedAt: .now.addingTimeInterval(-age),
                                                 timezoneID: "Asia/Seoul", utcOffsetMinutes: 540) { metadata in
                .collectionStateChanged(CollectionStateChange(metadata: metadata, state: .active, reason: "record-\(number)"))
            })
        }
        self.items = items
        let statuses = statuses
        coordinator = OfflineActivityCoordinator(queue: queue, client: client,
            deviceStateStore: QueueTestDeviceStore(deviceID: device),
            batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) },
            sleepBeforeRetry: { _ in }, onStatus: { _, status in statuses.values.append(status) })
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func waitUntil(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for the coordinator")
    }
}

private actor RetryWaitRecorder {
    private var values: [TimeInterval] = []
    func append(_ value: TimeInterval) { values.append(value) }
    func delays() -> [TimeInterval] { values }
}

private actor QueueTestDeviceStore: DeviceRegistrationStateStoring {
    private let deviceID: UUID
    init(deviceID: UUID) { self.deviceID = deviceID }
    func load(for accountID: UUID) async throws -> DeviceRegistrationState {
        DeviceRegistrationState(deviceID: deviceID)
    }
    func save(_ state: DeviceRegistrationState, for accountID: UUID) async throws {}
    func delete(for accountID: UUID) async throws {}
}

private actor QueueTestKeyStore: ActivityQueueKeyStoring {
    private let fails: Bool
    init(fails: Bool = false) { self.fails = fails }
    func loadOrCreateKey() async throws -> Data {
        if fails { throw MosemoAPIError.activityQueueStorageFailed }
        return Data(repeating: 9, count: 32)
    }
}

private actor ControllableQueueTestKeyStore: ActivityQueueKeyStoring {
    private var shouldDelayNextLoad = false
    private var blockedContinuation: CheckedContinuation<Void, Never>?
    private var loads = 0

    func delayNextLoad() {
        shouldDelayNextLoad = true
    }

    func loadOrCreateKey() async -> Data {
        loads += 1
        if shouldDelayNextLoad {
            shouldDelayNextLoad = false
            await withCheckedContinuation { continuation in
                blockedContinuation = continuation
            }
        }
        return Data(repeating: 9, count: 32)
    }

    func hasBlockedLoad() -> Bool { blockedContinuation != nil }
    func loadCount() -> Int { loads }

    func releaseBlockedLoad() {
        blockedContinuation?.resume()
        blockedContinuation = nil
    }
}

private actor FailingQueueTestKeyStore: ActivityQueueKeyStoring {
    private let failingLoad: Int
    private var loads = 0

    init(failingLoad: Int) {
        self.failingLoad = failingLoad
    }

    func loadOrCreateKey() throws -> Data {
        loads += 1
        if loads == failingLoad {
            throw MosemoAPIError.activityQueueStorageFailed
        }
        return Data(repeating: 9, count: 32)
    }

    func loadCount() -> Int { loads }
}

@MainActor
extension OfflineActivityCoordinatorTests {
    func testReactivatingTheSameAccountKeepsTheFocusSessionLink() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let focusID = UUID()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"), keyStore: QueueTestKeyStore())
        let client = QueueTestClient()
        let coordinator = OfflineActivityCoordinator(queue: queue, client: client, deviceStateStore: QueueTestDeviceStore(deviceID: UUID()), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) }, onStatus: { _, _ in })
        await coordinator.activate(account)
        coordinator.focusSessionID = focusID
        await coordinator.activate(account)
        coordinator.record(makeActivityEvent(appBundleID: "com.example.focus", occurredAt: .now.addingTimeInterval(1)), browserContext: nil)
        for _ in 0..<100 {
            if await client.records().count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let records = await client.records()
        guard case .observation(let observation) = records.first else { return XCTFail("Expected observation") }
        XCTAssertEqual(observation.focusSessionID, focusID)
    }

    func testSessionIDIsCapturedWhenObservationArrivesBeforeAsynchronousQueueWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let device = UUID()
        let focusID = UUID()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"), keyStore: QueueTestKeyStore())
        let client = QueueTestClient()
        var focusNow = Date.now
        struct Linked: Equatable { let sessionID: UUID; let observedAt: Date }
        var linked: [Linked] = []
        let coordinator = OfflineActivityCoordinator(queue: queue, client: client, deviceStateStore: QueueTestDeviceStore(deviceID: device), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) }, focusClock: { focusNow }, onFocusRecordLinked: { linked.append(.init(sessionID: $0, observedAt: $1)) }, onStatus: { _, _ in })
        await coordinator.activate(account)
        coordinator.focusSessionID = focusID
        let observedBeforePause = focusNow.addingTimeInterval(1)
        focusNow = focusNow.addingTimeInterval(2)
        coordinator.focusSessionID = nil
        coordinator.record(makeActivityEvent(appBundleID: "com.example.focus", occurredAt: observedBeforePause), browserContext: nil)
        coordinator.record(makeActivityEvent(appBundleID: "com.example.paused", occurredAt: focusNow.addingTimeInterval(1)), browserContext: nil)
        // Reported before the queue write runs.
        XCTAssertEqual(linked, [.init(sessionID: focusID, observedAt: observedBeforePause)])
        for _ in 0..<100 {
            if await client.records().count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let records = await client.records()
        XCTAssertEqual(records.count, 2)
        guard records.count == 2 else { return }
        if case .observation(let focused) = records[0] { XCTAssertEqual(focused.focusSessionID, focusID) } else { XCTFail("Expected observation") }
        if case .observation(let paused) = records[1] { XCTAssertNil(paused.focusSessionID) } else { XCTFail("Expected observation") }
    }
}

@MainActor
extension OfflineActivityCoordinatorTests {
    func testSuspendedCollectionRecordCarriesNoFocusSession() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let focusID = UUID()
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"), keyStore: QueueTestKeyStore())
        let client = QueueTestClient()
        var linked: [UUID] = []
        let coordinator = OfflineActivityCoordinator(queue: queue, client: client, deviceStateStore: QueueTestDeviceStore(deviceID: UUID()), batchClock: { .now.addingTimeInterval(ActivityBatchPolicy.maximumWait) }, onFocusRecordLinked: { id, _ in linked.append(id) }, onStatus: { _, _ in })
        await coordinator.activate(account)
        coordinator.focusSessionID = focusID

        coordinator.recordCollectionState(.suspended, reason: "user_disabled")
        XCTAssertEqual(linked, [])
        coordinator.recordCollectionState(.active, reason: "user_enabled")
        coordinator.record(makeActivityEvent(appBundleID: "com.example.focus"), browserContext: nil)
        XCTAssertEqual(linked, [focusID, focusID])
        for _ in 0..<100 {
            if await client.records().count == 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let records = await client.records()
        XCTAssertEqual(records.map { record -> UUID? in
            switch record {
            case .observation(let observation): observation.focusSessionID
            case .collectionStateChanged(let change): change.focusSessionID
            }
        }, [nil, focusID, focusID])
    }
}

/// Reads the three queue tables directly: account deletion must leave no row of any kind behind.
private func activityQueueRowCounts(_ databaseURL: URL, accountID: UUID) throws -> [Int] {
    var handle: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        sqlite3_close(handle)
        throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_close(handle) }
    return try ["activity_queue_records", "activity_queue_batches", "activity_queue_next"].map { table in
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM \(table) WHERE account_id=?", -1, &statement, nil) == SQLITE_OK,
              sqlite3_bind_text(statement, 1, accountID.uuidString, -1,
                                unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else {
            sqlite3_finalize(statement)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(statement) }
        return Int(sqlite3_column_int64(statement, 0))
    }
}
