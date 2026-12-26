import AppKit
import Foundation
import CollectorCore
import MosemoAPI

@MainActor
final class OfflineActivityCoordinator {
    var focusSessionID: UUID? {
        didSet {
            guard oldValue != focusSessionID else { return }
            let now = focusClock()
            if !focusWindows.isEmpty, focusWindows[focusWindows.count - 1].endedAt == nil {
                focusWindows[focusWindows.count - 1].endedAt = now
            }
            if let focusSessionID { focusWindows.append(FocusWindow(id: focusSessionID, startedAt: now, endedAt: nil)) }
        }
    }
    private struct FocusWindow {
        let id: UUID
        let startedAt: Date
        var endedAt: Date?
    }
    private var focusWindows: [FocusWindow] = []
    private let onFocusRecordLinked: @MainActor (UUID, Date) -> Void
    private let focusClock: @MainActor () -> Date

    // Resolve at observation time: browser enrichment may arrive after pause/end.
    private func focusSession(at observedAt: Date) -> UUID? {
        focusWindows.last { observedAt >= $0.startedAt && ($0.endedAt == nil || observedAt < $0.endedAt!) }?.id
    }

    private enum PendingPayload: Sendable {
        case observation(ActivityContext)
        case collectionStateChanged(state: CollectionStateChange.State, reason: String)

        func makeRecord(metadata: ActivityRecordMetadata, focusSessionID: UUID?) -> ActivityRecord {
            switch self {
            case .observation(let context):
                return .observation(ActivityObservation(metadata: metadata, context: context, focusSessionID: focusSessionID))
            case .collectionStateChanged(let state, let reason):
                return .collectionStateChanged(CollectionStateChange(
                    metadata: metadata,
                    state: state,
                    reason: reason,
                    focusSessionID: focusSessionID
                ))
            }
        }
    }

    private struct PendingWrite: Sendable {
        let accountID: UUID
        let deviceID: UUID
        let generation: Int
        let observedAt: Date
        let timezoneID: String
        let utcOffsetMinutes: Int
        let focusSessionID: UUID?
        let payload: PendingPayload
    }

    private let queue: EncryptedActivityQueue
    private let client: any MosemoAPIClient
    private let deviceStateStore: any DeviceRegistrationStateStoring
    private var account: Account?
    private var deviceID: UUID?
    private var generation = 0
    private var isSending = false
    private var sendRequested = false
    private var immediateSendRequested = false
    private var blockedGeneration: Int?
    private var blockedStatus: String?
    private var sendTask: Task<Void, Never>?
    private var batchWaitTask: Task<Void, Never>?
    private var batchAuthorizationID = UUID()
    private let batchClock: @Sendable () -> Date
    private let makeBatchID: @Sendable () -> UUID
    private let sleepBeforeBatch: @Sendable (TimeInterval) async -> Void
    private let onAuthenticationFailure: @MainActor (UUID) -> Void
    private var pendingWrites: [PendingWrite] = []
    private var writeTask: Task<Void, Never>?
    private var storageFailureLatched = false
    private var retryAttempt = 0
    private let onStorageFailure: @MainActor () -> Void
    private let onActivityAccepted: @MainActor (UUID) -> Void
    private let onStatus: @MainActor (Int, String) -> Void
    private let sleepBeforeRetry: @Sendable (TimeInterval) async -> Void
    private let retryJitter: @Sendable () -> Double

    init(queue: EncryptedActivityQueue, client: any MosemoAPIClient,
         deviceStateStore: any DeviceRegistrationStateStoring,
         batchClock: @escaping @Sendable () -> Date = { .now },
         makeBatchID: @escaping @Sendable () -> UUID = { UUID() },
         sleepBeforeBatch: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
         focusClock: @escaping @MainActor () -> Date = { .now },
         onFocusRecordLinked: @escaping @MainActor (UUID, Date) -> Void = { _, _ in },
         sleepBeforeRetry: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
             try? await Task.sleep(for: .seconds(seconds))
         },
         retryJitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
         onAuthenticationFailure: @escaping @MainActor (UUID) -> Void = { _ in },
         onStorageFailure: @escaping @MainActor () -> Void = {},
         onActivityAccepted: @escaping @MainActor (UUID) -> Void = { _ in },
         onStatus: @escaping @MainActor (Int, String) -> Void) {
        self.batchClock = batchClock
        self.makeBatchID = makeBatchID
        self.sleepBeforeBatch = sleepBeforeBatch
        self.onAuthenticationFailure = onAuthenticationFailure
        self.focusClock = focusClock
        self.onFocusRecordLinked = onFocusRecordLinked
        self.queue = queue
        self.client = client
        self.deviceStateStore = deviceStateStore
        self.sleepBeforeRetry = sleepBeforeRetry
        self.retryJitter = retryJitter
        self.onStorageFailure = onStorageFailure
        self.onActivityAccepted = onActivityAccepted
        self.onStatus = onStatus
    }

    func activate(_ account: Account?) async {
        // Reactivating the same account keeps the running focus session linked.
        if account?.id != self.account?.id {
            focusSessionID = nil
            focusWindows.removeAll()
        }
        // A request made before the first account, or before a reactivation, is still pending.
        if account == nil || (self.account != nil && self.account?.id != account?.id) {
            immediateSendRequested = false
        }
        sendTask?.cancel()
        batchWaitTask?.cancel()
        generation += 1
        blockedGeneration = nil
        blockedStatus = nil
        retryAttempt = 0
        let currentGeneration = generation
        self.account = account
        deviceID = nil
        batchAuthorizationID = UUID()
        await queue.authorizeBatchAcknowledgements(account == nil ? nil : batchAuthorizationID)
        guard generation == currentGeneration else { return }
        guard let account else {
            let count = (try? await queue.count()) ?? 0
            guard generation == currentGeneration else { return }
            publish(count: count, status: count == 0 ? "로그인 후 전송" : "로그인 후 전송 대기")
            return
        }
        do {
            let state = try await deviceStateStore.load(for: account.id)
            guard generation == currentGeneration else { return }
            guard let deviceID = state.deviceID else {
                let count = (try? await queue.count(accountID: account.id)) ?? 0
                guard generation == currentGeneration else { return }
                publish(count: count, status: "Device 등록 필요")
                return
            }
            self.deviceID = deviceID
            await updateCount(status: "동기화 대기", expectedGeneration: currentGeneration)
            sendNext(generation: currentGeneration)
        } catch {
            guard generation == currentGeneration else { return }
            let count = (try? await queue.count(accountID: account.id)) ?? 0
            guard generation == currentGeneration else { return }
            publish(count: count, status: "저장소 확인 필요")
        }
    }

    /// Sends everything queued without waiting for `maximumWait`. A retry delay or a blocked
    /// state is left as it is.
    func sendPendingNow() {
        immediateSendRequested = true
        batchWaitTask?.cancel()
        sendNext(generation: generation)
    }

    /// Account deletion only: stops collection and sending, lets queued writes finish,
    /// then deletes every queued record of the account, including ones not yet sent.
    func eraseAccountData(_ accountID: UUID) async throws {
        await activate(nil)
        while let writeTask { await writeTask.value }
        try await queue.deleteAccountData(accountID: accountID)
    }

    func record(
        _ event: SafeActivityEvent,
        browserContext: TransientBrowserContext?,
        windowTitle: String? = nil,
        windowCaptureFailure: String? = nil
    ) {
        guard !storageFailureLatched, let account, let deviceID,
              shouldPersistObservation(event, browserContext: browserContext) else { return }
        let activityContext: ActivityContext
        if event.protectedContext {
            activityContext = .opaque
        } else {
            let contextUnavailable = event.observationState == .unavailable
            let appID: ActivityObservedString = contextUnavailable
                ? .absent
                : (event.appBundleID.map(ActivityObservedString.captured) ?? .absent)
            let appName: ActivityObservedString = contextUnavailable
                ? .absent
                : event.appBundleID.flatMap(Self.applicationName).map(ActivityObservedString.captured) ?? .absent
            let browser: ActivityWebContext
            if event.appBundleID == ChromeAppleEventClient.bundleID || event.appBundleID == SystemEventsClient.firefoxBundleID
                || (event.appBundleID == JanusTabClient.bundleID && browserContext != nil) {
                let title = contextUnavailable ? nil : browserContext?.title.map(ActivityPrivacyFilter.title)
                let web = browserContext?.url.map(ActivityPrivacyFilter.url) ?? .unavailable(reason: "browser_context_unavailable")
                browser = .browser(ActivityBrowserContext(
                    tabTitle: title.map { .captured($0) } ?? .unavailable(
                        reason: contextUnavailable ? "observation_unavailable" : "browser_context_unavailable"
                    ),
                    url: web
                ))
            } else {
                browser = .notApplicable
            }
            activityContext = .detailed(DetailedActivityContext(
                app: ActivityApplicationContext(bundleID: appID, name: appName),
                window: windowTitle.map { .captured(title: ActivityPrivacyFilter.title($0)) }
                    ?? windowCaptureFailure.map { .unavailable(reason: $0) }
                    ?? .absent,
                web: browser
            ))
        }
        enqueueWrite(
            accountID: account.id,
            deviceID: deviceID,
            observedAt: event.occurredAt,
            payload: .observation(activityContext)
        )
    }

    private static func applicationName(for bundleID: String) -> String? {
        if let runningApplication = NSRunningApplication.runningApplications(
            withBundleIdentifier: bundleID
        ).first, let name = runningApplication.localizedName, !name.isEmpty {
            return name
        }

        guard
            let applicationURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
            let bundle = Bundle(url: applicationURL),
            let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String,
            !name.isEmpty
        else {
            return nil
        }
        return name
    }

    func recordCollectionState(_ state: CollectionStateChange.State, reason: String) {
        guard !storageFailureLatched, let account, let deviceID else { return }
        enqueueWrite(
            accountID: account.id,
            deviceID: deviceID,
            observedAt: Date(),
            payload: .collectionStateChanged(state: state, reason: reason)
        )
    }

    private func shouldPersistObservation(
        _ event: SafeActivityEvent,
        browserContext: TransientBrowserContext?
    ) -> Bool {
        guard event.eventType == .activity else { return false }
        guard event.observationState == .unavailable else { return true }
        return browserContext?.url.map(ActivityPrivacyFilter.isEmbeddedContentURL) ?? false
    }

    private func enqueueWrite(
        accountID: UUID,
        deviceID: UUID,
        observedAt: Date,
        payload: PendingPayload
    ) {
        let timezone = TimeZone.current
        // The server rejects a `suspended` record that carries a focus session.
        let focusSessionID: UUID? = if case .collectionStateChanged(.suspended, _) = payload { nil }
            else { focusSession(at: observedAt) }
        if let focusSessionID { onFocusRecordLinked(focusSessionID, observedAt) }
        pendingWrites.append(PendingWrite(
            accountID: accountID,
            deviceID: deviceID,
            generation: generation,
            observedAt: observedAt,
            timezoneID: timezone.identifier,
            utcOffsetMinutes: timezone.secondsFromGMT(for: observedAt) / 60,
            focusSessionID: focusSessionID,
            payload: payload
        ))
        startWriterIfNeeded()
    }

    private func startWriterIfNeeded() {
        guard writeTask == nil, !pendingWrites.isEmpty, !storageFailureLatched else { return }
        writeTask = Task { [weak self] in
            await self?.drainPendingWrites()
        }
    }

    private func drainPendingWrites() async {
        while !pendingWrites.isEmpty, !storageFailureLatched {
            let pending = pendingWrites[0]
            do {
                _ = try await queue.enqueue(
                    accountID: pending.accountID,
                    deviceID: pending.deviceID,
                    observedAt: pending.observedAt,
                    timezoneID: pending.timezoneID,
                    utcOffsetMinutes: pending.utcOffsetMinutes
                ) { metadata in
                    pending.payload.makeRecord(metadata: metadata, focusSessionID: pending.focusSessionID)
                }
                pendingWrites.removeFirst()
                guard generation == pending.generation else { continue }
                await updateCount(status: "동기화 대기", expectedGeneration: pending.generation)
                guard generation == pending.generation else { continue }
                batchWaitTask?.cancel()
                sendNext(generation: pending.generation)
            } catch {
                storageFailureLatched = true
                writeTask = nil
                await publishQueueStatus(
                    accountID: pending.accountID,
                    status: "저장소 복구 필요 · 기록되지 않음",
                    expectedGeneration: pending.generation
                )
                onStorageFailure()
                return
            }
        }
        writeTask = nil
    }

    private func sendNext(generation expectedGeneration: Int) {
        guard blockedGeneration != expectedGeneration,
              generation == expectedGeneration, let account, let deviceID else { return }
        if isSending { sendRequested = true; return }
        isSending = true
        sendTask = Task { [weak self] in
            guard let self else { return }
            let authorizationID = batchAuthorizationID
            var drainBacklog = false
            defer {
                isSending = false
                sendTask = nil
                if generation != expectedGeneration || sendRequested { sendNext(generation: generation) }
            }
            while !Task.isCancelled, generation == expectedGeneration {
                sendRequested = false
                if immediateSendRequested {
                    immediateSendRequested = false
                    drainBacklog = true
                }
                let preparation: ActivityBatchPreparation
                do {
                    preparation = try await queue.prepareBatch(accountID: account.id, deviceID: deviceID,
                        batchID: makeBatchID(), now: batchClock(), drainBacklog: drainBacklog)
                } catch {
                    guard generation == expectedGeneration else { return }
                    blockedGeneration = expectedGeneration
                    blockedStatus = "복구 필요 · 기록 보존 중"
                    await publishQueueStatus(accountID: account.id, status: "복구 필요 · 기록 보존 중",
                                             expectedGeneration: expectedGeneration)
                    return
                }
                guard generation == expectedGeneration, !Task.isCancelled else { return }
                if case .waiting(let delay) = preparation {
                    // A request made while preparing had no wait to cancel.
                    if immediateSendRequested { continue }
                    let sleep = sleepBeforeBatch
                    let wait = Task { await sleep(delay) }
                    batchWaitTask = wait
                    await wait.value
                    batchWaitTask = nil
                    continue
                }
                guard case .ready(let batch) = preparation else {
                    let count = (try? await queue.count(accountID: account.id)) ?? 0
                    guard generation == expectedGeneration else { return }
                    publish(count: count, status: count == 0 ? "동기화 완료" : "동기화 대기")
                    return
                }
                let pendingCount = (try? await queue.count(accountID: account.id)) ?? 0
                guard generation == expectedGeneration, !Task.isCancelled else { return }
                publish(count: pendingCount, status: "활동 전송 중")
                do {
                    let result = try await client.createActivityBatch(batch)
                    guard generation == expectedGeneration else { return }
                    guard result.batchID == batch.id else {
                        blockedGeneration = expectedGeneration
                        blockedStatus = "수락 확인 필요"
                        await publishQueueStatus(accountID: account.id, status: "수락 확인 필요",
                                                 expectedGeneration: expectedGeneration)
                        return
                    }
                    try await queue.acknowledgeBatch(batchID: batch.id, accountID: account.id, deviceID: deviceID,
                        eventIDs: batch.items.map(\.eventID), authorizationID: authorizationID)
                    guard generation == expectedGeneration else { return }
                    onActivityAccepted(account.id)
                    drainBacklog = true
                    guard generation == expectedGeneration else { return }
                    retryAttempt = 0
                    await updateCount(status: "동기화 대기", expectedGeneration: expectedGeneration)
                } catch let error as MosemoAPIError {
                    guard generation == expectedGeneration else { return }
                    if error == .activityBatchRejectedTooLarge {
                        do {
                            _ = try await queue.splitRejectedBatch(batch, newBatchID: makeBatchID(), authorizationID: authorizationID)
                            drainBacklog = true
                            continue
                        } catch {
                            guard generation == expectedGeneration else { return }
                            blockedGeneration = expectedGeneration
                            blockedStatus = "조치 필요 · 기록 보존 중"
                            await publishQueueStatus(accountID: account.id, status: blockedStatus!, expectedGeneration: expectedGeneration)
                            return
                        }
                    }
                    let rejectedIndices: [Int]? = switch error {
                    case .activityRecordsOutsideAcceptanceWindow(let indices): indices
                    case .activityBatchRejectedAsInvalid(let indices): indices ?? Array(batch.items.indices)
                    default: nil
                    }
                    if let rejectedIndices {
                        do {
                            try await queue.dropRejectedRecords(batch, indices: rejectedIndices,
                                                                authorizationID: authorizationID)
                            drainBacklog = true
                            continue
                        } catch {
                            guard generation == expectedGeneration else { return }
                            blockedGeneration = expectedGeneration
                            blockedStatus = "조치 필요 · 기록 보존 중"
                            await publishQueueStatus(accountID: account.id, status: blockedStatus!, expectedGeneration: expectedGeneration)
                            return
                        }
                    }
                    if isRetryable(error) {
                        retryAttempt += 1
                        let retryAfter: TimeInterval
                        if case .retryableServerError(_, let suppliedDelay) = error {
                            retryAfter = suppliedDelay ?? 0
                        } else {
                            retryAfter = 0
                        }
                        let delay = ActivityBatchRetryPolicy.delay(attempt: retryAttempt - 1, jitter: retryJitter(), retryAfter: retryAfter)
                        await publishQueueStatus(accountID: account.id, status: "자동 재시도 대기",
                                                 expectedGeneration: expectedGeneration)
                        await sleepBeforeRetry(delay)
                        continue
                    }
                    if error == .authenticationRequired { onAuthenticationFailure(account.id) }
                    blockedGeneration = expectedGeneration
                    blockedStatus = "조치 필요 · 기록 보존 중"
                    await publishQueueStatus(accountID: account.id, status: "조치 필요 · 기록 보존 중",
                                             expectedGeneration: expectedGeneration)
                    return
                } catch {
                    guard generation == expectedGeneration else { return }
                    blockedGeneration = expectedGeneration
                    blockedStatus = "조치 필요 · 기록 보존 중"
                    await publishQueueStatus(accountID: account.id, status: "조치 필요 · 기록 보존 중",
                                             expectedGeneration: expectedGeneration)
                    return
                }
            }
            guard generation == expectedGeneration else { return }
            await updateCount(status: "동기화 대기", expectedGeneration: expectedGeneration)
        }
    }

    private func isRetryable(_ error: MosemoAPIError) -> Bool {
        switch error {
        case .networkUnavailable, .timedOut, .serverError, .retryableServerError, .activityQueueStorageFailed: true
        case .unexpectedResponse(let status): status == 408 || status == 429 || (500...599).contains(status)
        default: false
        }
    }

    private func updateCount(status: String, expectedGeneration: Int? = nil) async {
        let accountID = account?.id
        let count = (try? await queue.count(accountID: accountID)) ?? 0
        if let expectedGeneration, generation != expectedGeneration { return }
        let resolvedStatus = expectedGeneration == blockedGeneration ? (blockedStatus ?? status) : status
        publish(count: count, status: count == 0 ? "동기화 완료" : resolvedStatus)
    }

    private func publishQueueStatus(accountID: UUID, status: String, expectedGeneration: Int) async {
        let count = (try? await queue.count(accountID: accountID)) ?? 0
        guard generation == expectedGeneration else { return }
        publish(count: count, status: status)
    }

    private func publish(count: Int, status: String) { onStatus(count, status) }
}
