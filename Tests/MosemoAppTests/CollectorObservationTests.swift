import ApplicationServices
import CollectorCore
import Foundation
import MosemoAPI
import XCTest
@testable import MosemoApp

@MainActor
final class CollectorObservationTests: XCTestCase {
    func testUnchangedApplicationProducesFreshObservationsEveryFiveSeconds() async {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        source.advance(to: 4.9)
        model.pollCurrentActivity()
        XCTAssertEqual(model.events.count, 1)

        for (index, second) in [5.0, 10.0, 15.0].enumerated() {
            source.advance(to: second)
            model.pollCurrentActivity()
            await waitUntil { model.events.count == index + 2 }
        }

        XCTAssertEqual(model.events.map { $0.safeEvent.occurredAt }, [0, 5, 10, 15].map(source.date))
        XCTAssertEqual(model.events.map { $0.safeEvent.appBundleID }, Array(repeating: "com.example.editor", count: 4))
        XCTAssertEqual(model.statistics.detectedTransitions, 0)
    }

    func testUnchangedChromeProducesFreshBrowserObservationsEveryFiveSeconds() async throws {
        let source = ObservationSource()
        source.bundleID = ChromeAppleEventClient.bundleID
        let model = source.makeCollector()
        await waitUntil { model.chromeAutomationPermission == .granted }
        XCTAssertEqual(model.events.count, 1)
        XCTAssertEqual(model.events.first?.safeEvent.surfaceType, .browserPage)

        source.advance(to: 4.9)
        model.pollCurrentActivity()
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(model.events.count, 1)
        for (index, second) in [5.0, 10.0, 15.0].enumerated() {
            source.advance(to: second)
            model.pollCurrentActivity()
            await waitUntil { model.events.count == index + 2 }
        }
        XCTAssertEqual(model.events.map { $0.safeEvent.occurredAt }, [0, 5, 10, 15].map(source.date))
        XCTAssertTrue(model.events.allSatisfy { $0.safeEvent.surfaceType == .browserPage })
        XCTAssertEqual(model.statistics.detectedTransitions, 0)
    }

    func testUnchangedFirefoxProducesFreshObservationsAndPageChangesResetTheInterval() async throws {
        let source = ObservationSource()
        source.bundleID = SystemEventsClient.firefoxBundleID
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        XCTAssertEqual(model.events.first?.safeEvent.surfaceType, .browserPage)
        source.advance(to: 5)
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 2 }

        source.advance(to: 6)
        source.firefoxResult = .success(source.firefoxObservation(content: 2))
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 3 }
        source.advance(to: 10)
        model.pollCurrentActivity()
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(model.events.count, 3)
        source.advance(to: 11)
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 4 }
        XCTAssertEqual(model.events.map { $0.safeEvent.occurredAt }, [0, 5, 6, 11].map(source.date))
        XCTAssertEqual(model.events.map { $0.safeEvent.transitionType }, [.initialContext, .periodicObservation, .firefoxPageChange, .periodicObservation])
        XCTAssertEqual(model.statistics.detectedTransitions, 1)
    }

    func testChromeFailureDoesNotExtendActivityAndRecoveryObservesImmediately() async throws {
        let source = ObservationSource()
        source.bundleID = ChromeAppleEventClient.bundleID
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        let successfulResult = source.chromeResult
        source.advance(to: 1)
        source.chromeResult = .failure(.automationPermissionDenied)
        model.pollCurrentActivity()
        await waitUntil { model.chromeAutomationPermission == .denied }
        source.advance(to: 20)
        model.pollCurrentActivity()
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(model.events.filter { $0.safeEvent.observationState == .observed }.count, 1)

        source.chromeResult = successfulResult
        source.advance(to: 21)
        model.pollCurrentActivity()
        await waitUntil { model.chromeAutomationPermission == .granted }
        source.advance(to: 22)
        source.chromeResult = .failure(.unavailable)
        model.pollCurrentActivity()
        await waitUntil { model.chromeAutomationPermission == .unavailable }
        source.chromeResult = successfulResult
        source.advance(to: 23)
        model.pollCurrentActivity()
        await waitUntil { model.chromeAutomationPermission == .granted }
        XCTAssertEqual(model.events.filter { $0.safeEvent.observationState == .observed }.map { $0.safeEvent.occurredAt }, [0, 21, 23].map(source.date))
    }

    func testJanusTabIsCollectedLikeABrowserAndPrivateWindowHasNoContext() async {
        let source = ObservationSource()
        source.bundleID = JanusTabClient.bundleID
        source.janusTab = JanusTab(version: 1, windowId: 1, tabId: 7, url: "https://example.com/a", title: "A")
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        XCTAssertEqual(model.events.last?.safeEvent.registeredDomain, "example.com")
        XCTAssertEqual(model.events.last?.safeEvent.surfaceType, .browserPage)

        source.advance(to: 1)
        source.janusTab = JanusTab(version: 1, private: true)
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 2 }
        XCTAssertEqual(model.events.last?.safeEvent.protectedContext, true)
        XCTAssertNil(model.events.last?.safeEvent.appBundleID)
    }

    func testJanusWithoutReadableTabIsCollectedAsAnApplication() async {
        let source = ObservationSource()
        source.bundleID = JanusTabClient.bundleID
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        XCTAssertEqual(model.events.last?.safeEvent.surfaceType, .application)
    }

    func testChromeResultFromBeforePauseIsDiscardedAfterResume() async throws {
        let source = ObservationSource()
        source.bundleID = ChromeAppleEventClient.bundleID
        source.holdChromeReads = true
        let model = source.makeCollector()
        await waitUntil { source.pendingChromeReads.count == 1 }
        source.workspace.onAutomaticPause?("system_sleep")
        source.advance(to: 1)
        source.workspace.onAutomaticResume?("system_sleep")
        source.completeChromeRead()
        await waitUntil { source.pendingChromeReads.count == 1 }
        XCTAssertTrue(model.events.isEmpty, "A read started before suspension must not become a fresh observation")
        source.advance(to: 2)
        source.completeChromeRead()
        await waitUntil { model.events.count == 1 }
        XCTAssertEqual(model.events.first?.safeEvent.occurredAt, source.date(2))
    }

    func testMissingFrontmostApplicationDoesNotExtendActivityAndRecoveryObservesImmediately() async {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        source.bundleID = nil
        source.advance(to: 1)
        model.pollCurrentActivity()
        XCTAssertEqual(model.events.filter { $0.safeEvent.observationState == .observed }.count, 1)
        source.bundleID = "com.example.editor"
        source.advance(to: 2)
        model.pollCurrentActivity()
        await waitUntil { model.events.filter { $0.safeEvent.observationState == .observed }.count == 2 }
        XCTAssertEqual(model.events.filter { $0.safeEvent.observationState == .observed }.map { $0.safeEvent.occurredAt }, [0, 2].map(source.date))
    }

    func testReadEmbeddedContentUsesFiveSecondCadenceWithoutClaimingSuccessfulObservation() async throws {
        let source = ObservationSource()
        source.bundleID = ChromeAppleEventClient.bundleID
        source.chromeResult = .success(.observation(ChromeObservation(
            identity: ChromeObservationIdentity(windowID: 1, tabID: 1, urlFingerprint: 1,
                classification: SurfaceClassifier.classify(urlString: "javascript:secret()", protectedContext: false)),
            diagnosticContext: TransientBrowserContext(title: "Hidden", url: "javascript:secret()")
        )))
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        source.advance(to: 1)
        model.pollCurrentActivity()
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(model.events.count, 1)
        source.advance(to: 5)
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 2 }
        XCTAssertTrue(model.events.allSatisfy { $0.safeEvent.observationState == .unavailable })
        XCTAssertEqual(model.events.map { $0.safeEvent.occurredAt }, [0, 5].map(source.date))
    }

    func testWallClockChangesDoNotChangeCadenceAndDelayedPollDoesNotBackfill() async {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        source.time = 4
        source.wallTime = 500
        model.pollCurrentActivity()
        XCTAssertEqual(model.events.count, 1)
        source.time = 5
        source.wallTime = -200
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 2 }
        source.time = 35
        source.wallTime = 100
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 3 }
        source.time = 36
        model.pollCurrentActivity()
        XCTAssertEqual(model.events.map { $0.safeEvent.occurredAt }, [0, -200, 100].map(source.date))
    }

    func testDisabledAndAutomaticallyPausedCollectionOnlyObservesAfterAllPauseReasonsClear() async {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        model.setActivityTrackingEnabled(false)
        source.advance(to: 20)
        model.pollCurrentActivity()
        source.workspace.onAutomaticPause?("system_sleep")
        model.setActivityTrackingEnabled(true)
        model.pollCurrentActivity()
        XCTAssertEqual(model.events.count, 1)
        source.workspace.onAutomaticResume?("system_sleep")
        await waitUntil { model.events.count == 2 }
        XCTAssertEqual(model.events.last?.safeEvent.occurredAt, source.date(20))

        source.workspace.onAutomaticPause?("screen_sleep")
        source.workspace.onAutomaticPause?("system_sleep")
        source.advance(to: 40)
        source.workspace.onAutomaticResume?("screen_sleep")
        model.pollCurrentActivity()
        XCTAssertEqual(model.events.count, 2)
        source.workspace.onAutomaticResume?("system_sleep")
        await waitUntil { model.events.count == 3 }
        XCTAssertEqual(model.events.map { $0.safeEvent.occurredAt }, [0, 20, 40].map(source.date))
        model.synchronizationUnavailable()
        source.advance(to: 60)
        model.pollCurrentActivity()
        model.setActivityTrackingEnabled(false)
        model.setActivityTrackingEnabled(true)
        XCTAssertEqual(model.events.count, 3)
        XCTAssertFalse(model.collectionAllowed)
    }

    func testSwitchingAwayFromChromeDiscardsItsPendingResult() async throws {
        let source = ObservationSource()
        source.bundleID = ChromeAppleEventClient.bundleID
        source.holdChromeReads = true
        let model = source.makeCollector()
        await waitUntil { source.pendingChromeReads.count == 1 }
        source.bundleID = "com.example.editor"
        source.advance(to: 1)
        model.pollCurrentActivity()
        source.advance(to: 2)
        source.completeChromeRead()
        await waitUntil { model.events.count == 1 }
        XCTAssertEqual(model.events.map { $0.safeEvent.appBundleID }, ["com.example.editor"])
        XCTAssertEqual(model.events.first?.safeEvent.occurredAt, source.date(2))
    }

    func testChromeRestartDiscardsPendingReadAndObservesTheRestartedBrowser() async {
        let source = ObservationSource()
        source.bundleID = ChromeAppleEventClient.bundleID
        source.holdChromeReads = true
        let model = source.makeCollector()
        await waitUntil { source.pendingChromeReads.count == 1 }
        source.workspace.onChromeLifecycleChange?()
        source.completeChromeRead()
        await waitUntil { source.pendingChromeReads.count == 1 }
        XCTAssertTrue(model.events.isEmpty)
        source.advance(to: 1)
        source.completeChromeRead()
        await waitUntil { model.events.count == 1 }
        XCTAssertEqual(model.events.first?.safeEvent.transitionType, .chromeRestart)
        XCTAssertEqual(model.events.first?.safeEvent.occurredAt, source.date(1))
    }

    func testPeriodicBrowserRecordsAreFilteredPersistedAndSentOnlyAfterHeadAcceptance() async throws {
        let source = ObservationSource()
        source.bundleID = ChromeAppleEventClient.bundleID
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"), keyStore: ObservationQueueKeyStore())
        let client = ObservationAPIClient()
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let deviceID = UUID()
        model.configureSynchronization(client: client, deviceStateStore: ObservationDeviceStore(deviceID: deviceID), queue: queue, batchClock: { [batchNow = source.date(120)] in batchNow })
        await model.synchronizationAccountChanged(account)
        try await waitUntilAsync { await client.observations().count == 1 }

        source.chromeResult = .success(.observation(ChromeObservation(
            identity: ChromeObservationIdentity(windowID: 1, tabID: 1, urlFingerprint: 1,
                classification: SurfaceClassifier.classify(urlString: "https://example.com/page", protectedContext: false)),
            diagnosticContext: TransientBrowserContext(
                title: String(repeating: "a", count: 5_000),
                url: "https://example.com/page",
                windowTitle: "Example browser window"
            )
        )))
        source.advance(to: 5)
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 3 }
        source.advance(to: 10)
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 4 }
        try await waitUntilAsync { try await queue.count(accountID: account.id) == 4 }
        let sentBeforeAcceptance = await client.observations()
        XCTAssertEqual(sentBeforeAcceptance.count, 1)
        let inflight = try await queue.prepareBatch(accountID: account.id, deviceID: deviceID, batchID: UUID(), now: source.date(60))
        guard case .ready(let head) = inflight else { return XCTFail("Expected persisted in-flight batch") }
        XCTAssertTrue(head.items.contains { $0.record == .observation(sentBeforeAcceptance[0]) })

        await client.finishNextObservation(error: .networkUnavailable)
        try await waitUntilAsync { await client.observations().count == 2 }
        let retried = await client.observations()
        XCTAssertEqual(retried[0], retried[1], "Response loss must replay the exact persisted record")
        let pendingAfterResponseLoss = try await queue.count(accountID: account.id)
        XCTAssertEqual(pendingAfterResponseLoss, 4)

        await client.finishNextObservation()
        try await waitUntilAsync { await client.observations().count == 4 }
        let sentAfterAcceptance = await client.observations()
        let periodic = sentAfterAcceptance[2]
        XCTAssertEqual(periodic.metadata.observedAt, source.date(5))
        guard case .detailed(let detail) = periodic.context, case .browser(let browser) = detail.web else {
            return XCTFail("Expected a complete browser snapshot")
        }
        XCTAssertEqual(detail.app.bundleID, .captured(ChromeAppleEventClient.bundleID))
        XCTAssertEqual(browser.url, .captured("https://example.com/page"))
        XCTAssertEqual(browser.tabTitle, .captured(ActivityCapturedText(value: String(repeating: "a", count: 4_096), truncated: true, originalByteLength: 5_000)))
        XCTAssertEqual(detail.window, .captured(title: ActivityPrivacyFilter.title("Example browser window")))
        XCTAssertFalse(model.diagnosticSnapshot().contains(String(repeating: "a", count: 100)))

        await client.finishNextObservation()
        try await waitUntilAsync { try await queue.count(accountID: account.id) == 0 }
        let sent = await client.observations()
        XCTAssertEqual(sent.map { $0.metadata.sequence }, [2, 2, 3, 4])
        XCTAssertEqual(sent.map { $0.metadata.observedAt }, [0, 0, 5, 10].map(source.date))
        XCTAssertEqual(Set(sent.map { $0.metadata.eventID }).count, 3)
        let maximumConcurrentRequests = await client.maximumConcurrentRequests()
        XCTAssertEqual(maximumConcurrentRequests, 1)
        source.advance(to: 10.5)
        model.pollCurrentActivity()
        try await Task.sleep(for: .milliseconds(20))
        let requestsWithEmptyQueue = await client.observations().count
        XCTAssertEqual(requestsWithEmptyQueue, 4)
        await model.synchronizationAccountChanged(nil)
    }

    func testImmediateSendDeliversQueuedRecordsBeforeTheBatchDelay() async throws {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"), keyStore: ObservationQueueKeyStore())
        let client = ObservationAPIClient()
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        model.configureSynchronization(client: client, deviceStateStore: ObservationDeviceStore(deviceID: UUID()), queue: queue, batchClock: { [batchNow = source.date(30)] in batchNow })
        await model.synchronizationAccountChanged(account)
        try await waitUntilAsync { try await queue.count(accountID: account.id) == 2 }
        try await Task.sleep(for: .milliseconds(50))
        let sentBefore = await client.observations()
        XCTAssertTrue(sentBefore.isEmpty)

        model.sendPendingActivitiesNow()
        try await waitUntilAsync { await client.observations().count == 1 }
        await client.finishNextObservation()
        try await waitUntilAsync { try await queue.count(accountID: account.id) == 0 }
        await model.synchronizationAccountChanged(nil)
    }

    func testPeriodicProtectedBrowserObservationsPersistOnlyOpaqueContext() async throws {
        let source = ObservationSource()
        source.bundleID = ChromeAppleEventClient.bundleID
        source.chromeResult = .success(.observation(ChromeObservation(
            identity: ChromeObservationIdentity(windowID: 1, tabID: -1, urlFingerprint: 0,
                classification: SurfaceClassifier.classify(urlString: nil, protectedContext: true)),
            diagnosticContext: TransientBrowserContext(title: "Private title", url: "https://private.example/secret")
        )))
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"), keyStore: ObservationQueueKeyStore())
        let client = ObservationAPIClient()
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        let deviceID = UUID()
        model.configureSynchronization(client: client, deviceStateStore: ObservationDeviceStore(deviceID: deviceID), queue: queue, batchClock: { [batchNow = source.date(120)] in batchNow })
        await model.synchronizationAccountChanged(account)
        try await waitUntilAsync { await client.observations().count == 1 }
        source.advance(to: 5)
        model.pollCurrentActivity()
        try await waitUntilAsync { try await queue.count(accountID: account.id) == 3 }
        let saved = try await queue.prepareBatch(accountID: account.id, deviceID: deviceID, batchID: UUID(), now: source.date(60))
        guard case .ready(let batch) = saved,
              let observation = batch.items.compactMap({ item -> ActivityObservation? in
                  if case .observation(let value) = item.record { return value }; return nil
              }).first else {
            return XCTFail("Expected a persisted protected observation")
        }
        XCTAssertEqual(observation.context, .opaque)
        await client.finishNextObservation()
        try await waitUntilAsync { await client.observations().count == 2 }
        let sent = await client.observations()
        XCTAssertEqual(sent.map(\.context), [.opaque, .opaque])
        XCTAssertEqual(sent.map { $0.metadata.observedAt }, [0, 5].map(source.date))
        XCTAssertTrue(model.events.allSatisfy { $0.safeEvent.appBundleID == nil && $0.safeEvent.observationState == .protected })
        XCTAssertFalse(model.diagnosticSnapshot().contains("Private title"))
        XCTAssertFalse(model.diagnosticSnapshot().contains("private.example"))
        await client.finishNextObservation()
        try await waitUntilAsync { try await queue.count(accountID: account.id) == 0 }
        await model.synchronizationAccountChanged(nil)
    }

    func testApplicationSwitchIsImmediateAndResetsFiveSecondInterval() async {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        source.advance(to: 4)
        source.bundleID = "com.example.other"
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 2 }
        source.advance(to: 5)
        model.pollCurrentActivity()
        XCTAssertEqual(model.events.count, 2)
        source.advance(to: 9)
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 3 }
        XCTAssertEqual(model.events.map { $0.safeEvent.occurredAt }, [0, 4, 9].map(source.date))
        XCTAssertEqual(model.events.map { $0.safeEvent.transitionType }, [.initialContext, .appSwitch, .periodicObservation])
    }

    func testFirefoxFailureRecoveryAndLateResultAfterAppSwitch() async throws {
        let source = ObservationSource()
        source.bundleID = SystemEventsClient.firefoxBundleID
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        source.firefoxResult = .failure(.pageContextUnavailable)
        source.advance(to: 1)
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 2 }
        source.firefoxResult = .success(source.firefoxObservation())
        source.advance(to: 2)
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 3 }
        XCTAssertEqual(model.events.filter { $0.safeEvent.observationState == .observed }.map { $0.safeEvent.occurredAt }, [0, 2].map(source.date))

        source.holdFirefoxReads = true
        model.pollCurrentActivity()
        await waitUntil { source.pendingFirefoxReads.count == 1 }
        source.bundleID = "com.example.editor"
        source.advance(to: 3)
        model.pollCurrentActivity()
        source.pendingFirefoxReads.removeFirst().resume(returning: source.firefoxResult)
        await waitUntil { model.events.count == 4 }
        XCTAssertEqual(model.events.count, 4)
        XCTAssertEqual(model.events.last?.safeEvent.appBundleID, "com.example.editor")
    }

    func testLateApplicationReadPreservesLatestAppSwitch() async throws {
        let source = ObservationSource()
        source.holdApplicationReads = true
        let model = source.makeCollector()
        await waitUntil { source.pendingApplicationReads.count == 1 }
        source.bundleID = "com.example.second"
        source.advance(to: 1)
        model.pollCurrentActivity()
        source.pendingApplicationReads.removeFirst().resume(returning: .captured(
            ApplicationWindowContext(title: "Old window", browserURL: nil)))
        await waitUntil { source.pendingApplicationReads.count == 1 }
        source.pendingApplicationReads.removeFirst().resume(returning: .captured(
            ApplicationWindowContext(title: "New window", browserURL: nil)))
        await waitUntil { model.events.count == 1 }
        XCTAssertEqual(model.events.last?.safeEvent.appBundleID, "com.example.second")
        XCTAssertEqual(model.events.last?.safeEvent.transitionType, .appSwitch)
    }

    func testTitleNotificationRecordsTheNewTitleBeforeTheNextPeriodicObservation() async throws {
        let source = ObservationSource()
        source.windowTitle = "main.py"
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = try EncryptedActivityQueue(databaseURL: directory.appendingPathComponent("queue.sqlite"), keyStore: ObservationQueueKeyStore())
        let client = ObservationAPIClient()
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")
        model.configureSynchronization(client: client, deviceStateStore: ObservationDeviceStore(deviceID: UUID()), queue: queue, batchClock: { [batchNow = source.date(120)] in batchNow })
        await model.synchronizationAccountChanged(account)
        try await waitUntilAsync { await client.observations().count == 1 }
        let detected = model.statistics.detectedTransitions

        source.advance(to: 1)
        source.windowTitle = "test.py"
        await source.notify(.titleChanged)
        await source.advanceAndSettle(to: 1.5)

        XCTAssertEqual(model.events.last?.safeEvent.transitionType, .applicationWindowChange)
        XCTAssertEqual(model.events.last?.safeEvent.occurredAt, source.date(1.5))
        XCTAssertEqual(model.statistics.detectedTransitions, detected)
        // The collection state and both observations are queued.
        try await waitUntilAsync { try await queue.count(accountID: account.id) == 3 }
        await client.finishNextObservation()
        try await waitUntilAsync { await client.observations().count == 2 }
        let saved = await client.observations()[1]
        XCTAssertEqual(saved.metadata.observedAt, source.date(1.5))
        guard case .detailed(let detail) = saved.context else { return XCTFail("Expected a detailed snapshot") }
        XCTAssertEqual(detail.window, .captured(title: ActivityPrivacyFilter.title("test.py")))
        await client.finishNextObservation()
        try await waitUntilAsync { try await queue.count(accountID: account.id) == 0 }

        let count = model.events.count
        source.advance(to: 6.4)
        model.pollCurrentActivity()
        await source.settle()
        XCTAssertEqual(model.events.count, count)
        source.advance(to: 6.5)
        model.pollCurrentActivity()
        await waitUntil { model.events.count == count + 1 }
        XCTAssertEqual(model.events.last?.safeEvent.transitionType, .periodicObservation)
        await model.synchronizationAccountChanged(nil)
    }

    func testNotificationsWithinTheWaitAreReadOnceWithoutExtendingIt() async {
        let source = ObservationSource()
        source.windowTitle = "main.py"
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        // The signal sent right after registration.
        await source.notify(.titleChanged)
        await source.advanceAndSettle(to: 0.5)
        XCTAssertEqual(source.readTitles, ["main.py", "main.py"])
        XCTAssertEqual(model.events.count, 1)

        for index in 0..<10 {
            source.advance(to: 1 + Double(index) * 0.04)
            source.windowTitle = "\(index).py"
            await source.notify(.titleChanged)
        }
        await source.advanceAndSettle(to: 1.5)
        XCTAssertEqual(source.readTitles, ["main.py", "main.py", "9.py"])
        XCTAssertEqual(model.events.count, 2)

        for (second, title) in [(10.0, "a.py"), (10.4, "b.py")] {
            source.advance(to: second)
            source.windowTitle = title
            await source.notify(.titleChanged)
        }
        await source.advanceAndSettle(to: 10.49)
        XCTAssertEqual(source.readTitles.count, 3)
        await source.advanceAndSettle(to: 10.5)
        XCTAssertEqual(source.readTitles.last, "b.py")
        XCTAssertEqual(source.readTitles.count, 4)

        source.advance(to: 10.8)
        source.windowTitle = "c.py"
        await source.notify(.titleChanged)
        await source.advanceAndSettle(to: 11.29)
        XCTAssertEqual(source.readTitles.count, 4)
        await source.advanceAndSettle(to: 11.3)
        XCTAssertEqual(source.readTitles.count, 5)
        XCTAssertEqual(model.events.map { $0.safeEvent.occurredAt }, [0, 1.5, 10.5, 11.3].map(source.date))
    }

    func testNotificationDuringAReadIsReadAgainAfterTheWaitAndTheRead() async {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        source.holdApplicationReads = true

        // The earlier read ends before the wait does.
        source.advance(to: 1)
        source.bundleID = "com.example.second"
        model.pollCurrentActivity()
        await waitUntil { source.pendingApplicationReads.count == 1 }
        source.advance(to: 1.1)
        await source.notify(.titleChanged)
        source.advance(to: 1.2)
        source.completeApplicationRead(title: "before")
        await waitUntil { model.events.count == 2 }
        XCTAssertEqual(model.events.last?.safeEvent.transitionType, .appSwitch)
        await source.advanceAndSettle(to: 1.59)
        XCTAssertTrue(source.pendingApplicationReads.isEmpty)
        await source.advanceAndSettle(to: 1.6)
        XCTAssertEqual(source.pendingApplicationReads.count, 1)
        source.completeApplicationRead(title: "after")
        await waitUntil { model.events.count == 3 }
        XCTAssertEqual(model.events.last?.safeEvent.transitionType, .applicationWindowChange)

        // The wait ends while the earlier read is still running.
        source.advance(to: 3)
        source.bundleID = "com.example.third"
        model.pollCurrentActivity()
        await waitUntil { source.pendingApplicationReads.count == 1 }
        await source.notify(.titleChanged)
        await source.advanceAndSettle(to: 4)
        XCTAssertEqual(source.pendingApplicationReads.count, 1)
        source.completeApplicationRead(title: "before")
        await waitUntil { model.events.count == 4 && source.pendingApplicationReads.count == 1 }
        XCTAssertEqual(model.events.last?.safeEvent.transitionType, .appSwitch)
        source.completeApplicationRead(title: "after")
        await waitUntil { model.events.count == 5 }
        XCTAssertEqual(model.events.last?.safeEvent.transitionType, .applicationWindowChange)
    }

    func testUnchangedTitleNotificationAddsNothingAndKeepsThePeriodicSchedule() async {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        source.advance(to: 1)
        await source.notify(.titleChanged)
        await source.advanceAndSettle(to: 1.5)
        XCTAssertEqual(source.readTitles.count, 2)
        XCTAssertEqual(model.events.count, 1)

        source.advance(to: 4.9)
        model.pollCurrentActivity()
        await source.settle()
        XCTAssertEqual(model.events.count, 1)
        source.advance(to: 5)
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 2 }
    }

    func testFocusedWindowNotificationRecordsAnUnchangedResultEvenWhenMergedWithATitleChange() async {
        for signals: [ApplicationWindowSignal] in [
            [.focusedWindowChanged],
            [.focusedWindowChanged, .titleChanged],
            [.titleChanged, .focusedWindowChanged],
        ] {
            let source = ObservationSource()
            let model = source.makeCollector()
            await waitUntil { model.events.count == 1 }
            source.advance(to: 1)
            for signal in signals { await source.notify(signal) }
            await source.advanceAndSettle(to: 1.5)
            XCTAssertEqual(model.events.count, 2, "\(signals)")
            XCTAssertEqual(source.readTitles.count, 2, "\(signals)")

            source.advance(to: 6.4)
            model.pollCurrentActivity()
            await source.settle()
            XCTAssertEqual(model.events.count, 2, "\(signals)")
            source.advance(to: 6.5)
            model.pollCurrentActivity()
            await waitUntil { model.events.count == 3 }
        }
    }

    func testStoppingCancelsTheSubscriptionAndIgnoresItsPendingAndLateNotifications() async {
        let actions: [(String, (ObservationSource, CollectorViewModel) -> Void)] = [
            ("app switch", { source, model in source.bundleID = "com.example.other"; model.pollCurrentActivity() }),
            ("switch to a browser", { source, model in source.bundleID = ChromeAppleEventClient.bundleID; model.pollCurrentActivity() }),
            ("no frontmost application", { source, model in source.bundleID = nil; model.pollCurrentActivity() }),
            ("tracking disabled", { _, model in model.setActivityTrackingEnabled(false) }),
            ("automatic pause", { source, _ in source.workspace.onAutomaticPause?("system_sleep") }),
            ("storage failure", { _, model in model.synchronizationUnavailable() }),
            ("permission lost", { source, model in source.accessibilityTrusted = false; model.pollCurrentActivity() }),
        ]
        for (name, stop) in actions {
            let source = ObservationSource()
            let model = source.makeCollector()
            await waitUntil { model.events.count == 1 }
            let subscription = source.subscriptions[0]
            source.advance(to: 1)
            await source.notify(.focusedWindowChanged)

            stop(source, model)
            await source.settle()
            XCTAssertTrue(subscription.isCancelled, name)
            let reads = source.readTitles.count
            let events = model.events.count
            await source.advanceAndSettle(to: 1.5)
            subscription.onSignal(.focusedWindowChanged)
            await source.settle()
            await source.advanceAndSettle(to: 2.5)
            XCTAssertEqual(source.readTitles.count, reads, name)
            XCTAssertEqual(model.events.count, events, name)
        }
    }

    func testSwitchingApplicationsCancelsTheEarlierWait() async {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        await source.notify(.focusedWindowChanged)
        source.bundleID = "com.example.other"
        model.pollCurrentActivity()
        await waitUntil { model.events.count == 2 }

        source.advance(to: 0.3)
        await source.notify(.focusedWindowChanged)
        await source.advanceAndSettle(to: 0.5)
        XCTAssertEqual(source.readTitles.count, 2)
        await source.advanceAndSettle(to: 0.8)
        XCTAssertEqual(source.readTitles.count, 3)
        XCTAssertEqual(model.events.map { $0.safeEvent.occurredAt }, [0, 0, 0.8].map(source.date))
    }

    func testReactivatingTheSameApplicationKeepsOneSubscriptionForTheCurrentProcess() async {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        let account = Account(id: UUID(), provider: .kakao, createdAt: .now, lastAuthenticatedAt: .now, timeZoneID: "Asia/Seoul")

        await model.synchronizationAccountChanged(account)
        XCTAssertEqual(source.subscriptions.map(\.isCancelled), [true, false])

        source.processID = 200
        await model.synchronizationAccountChanged(account)
        XCTAssertEqual(source.subscriptions.map(\.processID), [100, 100, 200])
        XCTAssertEqual(source.subscriptions.map(\.isCancelled), [true, true, false])
    }

    func testChromeLaunchOrQuitKeepsTheApplicationSubscription() async {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        source.workspace.onChromeLifecycleChange?()
        XCTAssertEqual(source.subscriptions.map(\.isCancelled), [false])

        source.advance(to: 1)
        await source.notify(.focusedWindowChanged)
        await source.advanceAndSettle(to: 1.5)
        XCTAssertEqual(model.events.last?.safeEvent.transitionType, .applicationWindowChange)
        XCTAssertEqual(model.events.count, 2)
    }

    func testResumingCollectionOrRegainingPermissionSubscribesAgainImmediately() async {
        let source = ObservationSource()
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }

        model.setActivityTrackingEnabled(false)
        model.setActivityTrackingEnabled(true)
        XCTAssertEqual(source.subscriptions.map(\.isCancelled), [true, false])
        await waitUntil { model.events.count == 2 }
        source.workspace.onAutomaticPause?("system_sleep")
        source.workspace.onAutomaticResume?("system_sleep")
        XCTAssertEqual(source.subscriptions.map(\.isCancelled), [true, true, false])
        await waitUntil { model.events.count == 3 }

        source.advance(to: 1)
        source.accessibilityTrusted = false
        model.pollCurrentActivity()
        model.pollCurrentActivity()
        XCTAssertEqual(source.subscriptions.map(\.isCancelled), [true, true, true])
        source.accessibilityTrusted = true
        model.pollCurrentActivity()
        model.pollCurrentActivity()
        XCTAssertEqual(source.subscriptions.map(\.isCancelled), [true, true, true, false])
        XCTAssertEqual(source.subscriptions.map(\.retries), [0, 0, 0, 0])
    }

    func testBrowsersAndJanusAreNeverSubscribed() async {
        let tab = JanusTab(version: 1, windowId: 1, tabId: 7, url: "https://example.com/a", title: "A")
        for (bundleID, janusTab) in [
            (ChromeAppleEventClient.bundleID, nil),
            (SystemEventsClient.firefoxBundleID, nil),
            (JanusTabClient.bundleID, tab),
            (JanusTabClient.bundleID, nil),
        ] {
            let source = ObservationSource()
            source.bundleID = bundleID
            source.janusTab = janusTab
            let model = source.makeCollector()
            await waitUntil { model.events.count == 1 }
            source.advance(to: 5)
            model.pollCurrentActivity()
            await waitUntil { model.events.count == 2 }
            XCTAssertTrue(source.subscriptions.isEmpty, bundleID)
        }
    }

    func testFailedSubscriptionKeepsPeriodicObservationsAndIsRetriedWithThem() async {
        let source = ObservationSource()
        let ax = FakeAccessibility()
        ax.failsObserverCreation = true
        let queue = DispatchQueue(label: "io.mosemo.tests.window-retry")
        source.makeSubscription = { processID, onSignal in
            ApplicationWindowSubscription(processID: processID, queue: queue, windowClient: ax.windowClient,
                                          makeObserver: ax.makeObserver, onSignal: onSignal)
        }
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }

        for (index, second) in [5.0, 10.0].enumerated() {
            source.advance(to: second - 0.5)
            model.pollCurrentActivity()
            queue.sync {}
            XCTAssertEqual(ax.calls.filter { $0 == "create" }.count, index + 1)
            ax.failsObserverCreation = second < 10
            source.advance(to: second)
            model.pollCurrentActivity()
            await waitUntil { model.events.count == index + 2 }
        }
        queue.sync {}
        XCTAssertEqual(ax.calls.filter { $0 == "create" }.count, 3)
        XCTAssertEqual(model.events.map { $0.safeEvent.occurredAt }, [0, 5, 10].map(source.date))
        XCTAssertEqual(model.statistics.observationFailures, 0)

        await source.settle()
        await source.advanceAndSettle(to: 10.5)
        XCTAssertEqual(model.events.count, 3)
        source.advance(to: 11)
        source.windowTitle = "new.py"
        ax.onNotification?(kAXTitleChangedNotification)
        await source.settle()
        await source.advanceAndSettle(to: 11.5)
        XCTAssertEqual(model.events.count, 4)
        XCTAssertEqual(model.events.last?.safeEvent.occurredAt, source.date(11.5))
        model.setActivityTrackingEnabled(false)
        queue.sync {}
    }

    func testMissingProcessIDIsSubscribedWithThePeriodicObservation() async {
        let source = ObservationSource()
        source.processID = nil
        let model = source.makeCollector()
        await waitUntil { model.events.count == 1 }
        source.processID = 100
        source.advance(to: 4.5)
        model.pollCurrentActivity()
        XCTAssertTrue(source.subscriptions.isEmpty)
        source.advance(to: 5)
        model.pollCurrentActivity()
        XCTAssertEqual(source.subscriptions.map(\.processID), [100])
        await waitUntil { model.events.count == 2 }
    }

    func testFirefoxSchemeLessAddressRemainsObservedWithoutRewriting() {
        let observation = SystemEventsClient().observation(for: ApplicationWindowContext(
            title: "Example", browserURL: "example.com/path?query=value#section"))
        XCTAssertEqual(observation.classification.observationState, .observed)
        XCTAssertEqual(observation.diagnosticContext?.url, "example.com/path?query=value#section")
    }

    func testFirefoxUnknownPrivateStateSuppressesDetailedContext() {
        for title: String? in [nil, ""] {
            let observation = SystemEventsClient().observation(for: ApplicationWindowContext(
                title: title, browserURL: "https://example.com/private"))
            XCTAssertTrue(observation.classification.protectedContext)
            XCTAssertNil(observation.diagnosticContext)
        }
    }

    func testAccessibilityStatusRefreshesWhileTrackingIsDisabled() {
        var trusted = false
        let model = CollectorViewModel(environment: CollectorObservationEnvironment(
            frontmostBundleID: { nil },
            isAccessibilityTrusted: { trusted },
            captureReturnAnchor: { nil },
            initialTrackingEnabled: false,
            persistTrackingPreference: false
        ), startAutomatically: false)
        XCTAssertEqual(model.accessibilityPermission, .denied)
        trusted = true
        model.pollCurrentActivity()
        XCTAssertEqual(model.accessibilityPermission, .granted)
        trusted = false
        model.pollCurrentActivity()
        XCTAssertEqual(model.accessibilityPermission, .denied)
        XCTAssertTrue(model.events.isEmpty)
    }

    func testFocusedWindowAXErrorsAreNotReportedAsAbsent() {
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        for error: AXError in [.cannotComplete, .attributeUnsupported, .apiDisabled, .invalidUIElement] {
            let client = ApplicationWindowContextClient(copyAttributeValue: { _, attribute in
                XCTAssertEqual(attribute, kAXFocusedWindowAttribute)
                return (error, nil)
            })
            guard case .failure(let failure) = client.focusedWindow(of: application) else {
                return XCTFail("Expected an AX failure")
            }
            XCTAssertEqual(failure, .unavailable("focused_window_ax_error_\(error.rawValue)"))
        }
    }

    func testFocusedWindowNoValueIsAbsentButMalformedSuccessIsUnavailable() {
        let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let absent = ApplicationWindowContextClient(copyAttributeValue: { _, _ in (.noValue, nil) })
        guard case .failure(let absentFailure) = absent.focusedWindow(of: application) else {
            return XCTFail("Expected absent window")
        }
        XCTAssertEqual(absentFailure, .noValue)
        for value: CFTypeRef? in [nil, "invalid" as CFString] {
            let malformed = ApplicationWindowContextClient(copyAttributeValue: { _, _ in (.success, value) })
            guard case .failure(let failure) = malformed.focusedWindow(of: application) else {
                return XCTFail("Expected malformed attribute failure")
            }
            XCTAssertEqual(failure, .unavailable("focused_window_invalid_value"))
        }
        let captured = ApplicationWindowContextClient(copyAttributeValue: { _, _ in (.success, application) })
        guard case .success = captured.focusedWindow(of: application) else {
            return XCTFail("Expected captured AX element")
        }
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for collector output", file: file, line: line)
    }

    private func waitUntilAsync(_ condition: () async throws -> Bool,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<100 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for the observation pipeline", file: file, line: line)
    }
}

@MainActor
private final class ObservationSource {
    var time: TimeInterval = 0
    var wallTime: TimeInterval = 0
    var bundleID: String? = "com.example.editor"
    let workspace = WorkspaceObserver()
    var chromeReads = 0
    var janusTab: JanusTab?
    var holdChromeReads = false
    var pendingChromeReads: [CheckedContinuation<Result<ChromeReadResult, ChromeReadFailure>, Never>] = []
    var holdApplicationReads = false
    var pendingApplicationReads: [CheckedContinuation<ApplicationWindowReadResult, Never>] = []
    var holdFirefoxReads = false
    var pendingFirefoxReads: [CheckedContinuation<Result<FirefoxObservation, SystemEventsReadFailure>, Never>] = []
    var chromeResult: Result<ChromeReadResult, ChromeReadFailure> = .success(.observation(ChromeObservation(
        identity: ChromeObservationIdentity(windowID: 1, tabID: 1, urlFingerprint: 1,
            classification: SurfaceClassifier.classify(urlString: "https://example.com/page", protectedContext: false)),
        diagnosticContext: TransientBrowserContext(title: "Page", url: "https://example.com/page")
    )))
    lazy var firefoxResult: Result<FirefoxObservation, SystemEventsReadFailure> = .success(firefoxObservation())

    var windowTitle = "Example window"
    var readTitles: [String] = []
    var accessibilityTrusted = true
    var processID: pid_t? = 100
    var subscriptions: [FakeWindowSubscription] = []
    var makeSubscription: ((pid_t, @escaping @MainActor (ApplicationWindowSignal) -> Void) -> any ApplicationWindowSubscribing)?
    private var pendingWaits: [(deadline: TimeInterval, continuation: CheckedContinuation<Void, Never>)] = []

    func completeApplicationRead(title: String) {
        guard !pendingApplicationReads.isEmpty else { return }
        pendingApplicationReads.removeFirst().resume(returning: .captured(
            ApplicationWindowContext(title: title, browserURL: nil)))
    }

    /// Lets the tasks started by the collector run.
    func settle() async {
        try? await Task.sleep(for: .milliseconds(10))
    }

    func notify(_ signal: ApplicationWindowSignal) async {
        subscriptions.last?.onSignal(signal)
        await settle()
    }

    func advanceAndSettle(to seconds: TimeInterval) async {
        advance(to: seconds)
        let due = pendingWaits.filter { $0.deadline <= seconds + 0.000_001 }
        pendingWaits.removeAll { $0.deadline <= seconds + 0.000_001 }
        due.forEach { $0.continuation.resume() }
        await settle()
    }

    func completeChromeRead() {
        guard !pendingChromeReads.isEmpty else { return }
        pendingChromeReads.removeFirst().resume(returning: chromeResult)
    }

    func firefoxObservation(content: Int = 1) -> FirefoxObservation {
        FirefoxObservation(identity: FirefoxObservationIdentity(windowFingerprint: 1, contentFingerprint: content),
            classification: SurfaceClassifier.classify(urlString: "https://example.com/page", protectedContext: false),
            diagnosticContext: TransientBrowserContext(title: "Page", url: "https://example.com/page"))
    }

    private static let epoch = Date().timeIntervalSince1970.rounded(.down)

    func date(_ seconds: TimeInterval) -> Date {
        // Near the real clock: collection-state records are stamped with Date() and must share the acceptance window.
        Date(timeIntervalSince1970: Self.epoch + seconds)
    }

    func advance(to seconds: TimeInterval) {
        time = seconds
        wallTime = seconds
    }

    func makeCollector() -> CollectorViewModel {
        CollectorViewModel(environment: CollectorObservationEnvironment(
            now: { self.date(self.wallTime) },
            uptime: { self.time },
            frontmostBundleID: { self.bundleID },
            readChrome: {
                self.chromeReads += 1
                if self.holdChromeReads {
                    return await withCheckedContinuation { self.pendingChromeReads.append($0) }
                }
                return self.chromeResult
            },
            readFirefox: {
                if self.holdFirefoxReads {
                    return await withCheckedContinuation { self.pendingFirefoxReads.append($0) }
                }
                return self.firefoxResult
            },
            readJanus: { self.janusTab },
            readApplicationWindow: { _ in
                if self.holdApplicationReads {
                    return await withCheckedContinuation { self.pendingApplicationReads.append($0) }
                }
                self.readTitles.append(self.windowTitle)
                return .captured(ApplicationWindowContext(title: self.windowTitle, browserURL: nil))
            },
            isAccessibilityTrusted: { self.accessibilityTrusted },
            frontmostProcessID: { self.processID },
            subscribeApplicationWindow: { processID, onSignal in
                if let makeSubscription = self.makeSubscription { return makeSubscription(processID, onSignal) }
                let subscription = FakeWindowSubscription(processID: processID, onSignal: onSignal)
                self.subscriptions.append(subscription)
                return subscription
            },
            wait: { duration in
                await withCheckedContinuation { self.pendingWaits.append((self.time + duration, $0)) }
            },
            captureReturnAnchor: { nil },
            initialTrackingEnabled: true,
            persistTrackingPreference: false
        ), workspaceObserver: workspace, startAutomatically: false)
    }
}

private final class FakeWindowSubscription: ApplicationWindowSubscribing {
    let processID: pid_t
    let onSignal: @MainActor (ApplicationWindowSignal) -> Void
    var retries = 0
    var isCancelled = false

    init(processID: pid_t, onSignal: @escaping @MainActor (ApplicationWindowSignal) -> Void) {
        self.processID = processID
        self.onSignal = onSignal
    }

    func registerMissingNotifications() { retries += 1 }
    func cancel() { isCancelled = true }
}

private actor ObservationQueueKeyStore: ActivityQueueKeyStoring {
    func loadOrCreateKey() async throws -> Data { Data(repeating: 7, count: 32) }
}

private actor ObservationDeviceStore: DeviceRegistrationStateStoring {
    let deviceID: UUID
    init(deviceID: UUID) { self.deviceID = deviceID }
    func load(for accountID: UUID) async throws -> DeviceRegistrationState {
        DeviceRegistrationState(deviceID: deviceID)
    }
    func save(_ state: DeviceRegistrationState, for accountID: UUID) async throws {}
    func delete(for accountID: UUID) async throws {}
}

private actor ObservationAPIClient: MosemoAPIClient {
    private var sent: [ActivityObservation] = []
    private var pending: [CheckedContinuation<Void, Error>] = []
    private var activeRequests = 0
    private var maximumRequests = 0

    nonisolated func makeKakaoLoginURL(codeChallenge: String) throws -> URL { fatalError("unused") }
    func authenticate(authorizationCode: String, codeVerifier: String) async throws -> Account { fatalError("unused") }
    func currentAccount() async throws -> Account { fatalError("unused") }
    func registerDevice(idempotencyKey: UUID) async throws -> Device { fatalError("unused") }
    func deleteAccount() async throws { fatalError("unused") }
    func signOut() async throws { fatalError("unused") }
    func fetch(day: TimelineDate, timeZoneID: String) async throws -> TimelineDay { fatalError("unused") }

    func createActivityBatch(_ batch: ActivityBatch) async throws -> ActivityBatchResult {
        let observations = batch.items.compactMap { item -> ActivityObservation? in
            if case .observation(let value) = item.record { return value }
            return nil
        }
        if !observations.isEmpty {
            sent.append(contentsOf: observations)
            activeRequests += 1
            maximumRequests = max(maximumRequests, activeRequests)
            defer { activeRequests -= 1 }
            try await withCheckedThrowingContinuation { pending.append($0) }
        }
        return ActivityBatchResult(batchID: batch.id)
    }

    func finishNextObservation(error: MosemoAPIError? = nil) {
        guard !pending.isEmpty else { return }
        let continuation = pending.removeFirst()
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    func observations() -> [ActivityObservation] { sent }
    func maximumConcurrentRequests() -> Int { maximumRequests }
}
