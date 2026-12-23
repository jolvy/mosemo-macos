import AppKit
import Combine
import Foundation
import MosemoAPI

@MainActor
final class FocusSessionViewModel: ObservableObject {
    enum Phase { case ready, running, paused, review }

    struct CompletedSession {
        let seconds: TimeInterval
        let label: LabelCatalogEntry
        let description: String
    }

    @Published private(set) var phase: Phase = .ready {
        didSet {
            if isAttached { activitySessionChanged(phase == .running ? sessionID : nil) }
            // The model ticks itself so that a countdown keeps running without a window.
            ticker = phase != .running ? nil : Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        }
    }
    @Published private(set) var isSaving = false
    @Published private(set) var persistenceError: String?
    @Published private(set) var recoveryError: String?
    @Published private(set) var history: [FocusSessionRecord] = []
    @Published private(set) var historyError: String?
    @Published var historyDate: Date = .now
    @Published private(set) var isLoadingHistory = false
    var displayTimeZone: TimeZone { timeZone }
    private var isAttached = true
    private var ticker: AnyCancellable?
    private var lifecycleGeneration = 0
    private var loadedHistoryDate: TimelineDate?
    /// The day last chosen by the app; a history date on another day was picked by the user.
    private var automaticHistoryDate = Date.now
    private var historyRequestID: UUID?
    private var labelNames: [UUID: String] = [:]
    private let service: (any FocusSessionServing)?
    var deviceID: UUID?
    var timeZone: TimeZone
    private let isAutomaticPauseActive: @MainActor () -> Bool
    private let notifier: (any FocusSessionNotifying)?
    /// A pause the user did not ask for, or a restored session, that they have not been told about yet.
    private var noticeDue = false
    private let wallClock: () -> Date
    private let activitySessionChanged: @MainActor (UUID?) -> Void
    private var sessionID: UUID?
    private var endedDate: Date?
    private var pauses: [FocusSessionPause] = []
    private var pausedAt: Date?
    private var pendingStart: (id: UUID, startedAt: Date, target: Int)?
    private var pendingCompletion: StoredFocusSession.Completion?
    private var sessionDeviceID: UUID?
    private var sessionStartedAt: Date?
    private var lastObservedAt: Date?
    private var lastSavedClock: TimeInterval = 0
    private var restoredDevices: Set<UUID> = []
    private var stateStore: (any FocusSessionStateStoring)?
    private let accountID: UUID?
    /// The server's limit, counted as it counts: in Unicode scalars.
    private static let descriptionLimit = 10_000
    var persistsSessions: Bool { service != nil }
    var canEditInputs: Bool { !isSaving && pendingCompletion == nil && pendingStart == nil }

    @Published var timeInput = "00:00:00"
    @Published var selectedLabelID: UUID?
    @Published var description = "" {
        didSet {
            guard description.unicodeScalars.count > Self.descriptionLimit else { return }
            description = String(String.UnicodeScalarView(description.unicodeScalars.prefix(Self.descriptionLimit)))
        }
    }
    @Published private(set) var labels: [LabelCatalogEntry] = []
    @Published private(set) var isLoadingLabels = false
    @Published private(set) var labelError: String?
    @Published private(set) var workSeconds: TimeInterval = 0
    @Published private(set) var targetSeconds: TimeInterval = 0
    @Published private(set) var lastCompleted: CompletedSession?

    private var accumulatedSeconds: TimeInterval = 0
    private var startedAt: TimeInterval?
    private let clock: () -> TimeInterval
    private let fetchLabels: @Sendable () async throws -> [LabelCatalogEntry]
    private let authenticationFailed: @MainActor () -> Void

    init(
        fetchLabels: @escaping @Sendable () async throws -> [LabelCatalogEntry],
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        service: (any FocusSessionServing)? = nil,
        accountID: UUID? = nil,
        stateStore: (any FocusSessionStateStoring)? = nil,
        deviceID: UUID? = nil,
        timeZone: TimeZone = .current,
        wallClock: @escaping () -> Date = { .now },
        activitySessionChanged: @escaping @MainActor (UUID?) -> Void = { _ in },
        isAutomaticPauseActive: @escaping @MainActor () -> Bool = { false },
        authenticationFailed: @escaping @MainActor () -> Void = {},
        notifier: (any FocusSessionNotifying)? = nil
    ) {
        self.notifier = notifier
        self.service = service
        self.accountID = accountID
        self.stateStore = stateStore
        self.deviceID = deviceID
        self.timeZone = timeZone
        self.wallClock = wallClock
        self.activitySessionChanged = activitySessionChanged
        self.isAutomaticPauseActive = isAutomaticPauseActive
        self.fetchLabels = fetchLabels
        self.clock = clock
        self.authenticationFailed = authenticationFailed
        historyDate = wallClock()
        automaticHistoryDate = historyDate
    }

    var canStart: Bool { phase == .ready && !isSaving && Self.parseTime(timeInput) != nil }
    var canComplete: Bool {
        phase == .review && !isSaving && (pendingCompletion != nil || labels.contains { $0.id == selectedLabelID })
    }
    var displaySeconds: TimeInterval {
        if phase == .ready || phase == .review { return 0 }
        return targetSeconds > 0 ? max(0, targetSeconds - workSeconds) : workSeconds
    }

    func loadLabels() async {
        guard !isLoadingLabels else { return }
        isLoadingLabels = true
        defer { isLoadingLabels = false }
        do {
            let entries = try await fetchLabels()
            labelNames = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.displayName) })
            labels = entries.filter { $0.archivedAt == nil }
            if let selectedLabelID, !labels.contains(where: { $0.id == selectedLabelID }) {
                self.selectedLabelID = nil
            }
            labelError = nil
        } catch {
            if error is CancellationError { return }
            labelError = "라벨을 불러오지 못했습니다. 다시 시도해주세요."
            if isAttached, case MosemoAPIError.authenticationRequired = error { authenticationFailed() }
        }
    }

    func labelName(for id: UUID?) -> String { id.flatMap { labelNames[$0] } ?? "알 수 없는 라벨" }

    /// Moves the history to today, keeping a date the user picked.
    func showTodayUnlessDatePicked() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let now = wallClock()
        if calendar.isDate(historyDate, inSameDayAs: automaticHistoryDate), !calendar.isDate(historyDate, inSameDayAs: now) {
            historyDate = now
        }
        automaticHistoryDate = now
    }

    func loadHistory() async {
        guard let service else { return }
        let requestID = UUID()
        historyRequestID = requestID
        let requested = TimelineDate(historyDate, timeZone: timeZone)
        if loadedHistoryDate != requested { history = [] }
        isLoadingHistory = true
        defer { if historyRequestID == requestID { isLoadingHistory = false } }
        do {
            let records = try await service.listFocusSessions(date: requested)
            if historyRequestID == requestID && TimelineDate(historyDate, timeZone: timeZone) == requested { history = records; loadedHistoryDate = requested; historyError = nil }
        } catch {
            if error is CancellationError { return }
            guard historyRequestID == requestID else { return }
            historyError = "기록을 불러오지 못했습니다. 다시 시도해주세요."
            handleAuthentication(error)
        }
    }

    func startPersisted() async {
        guard canStart else { return }
        guard let service else { start(); return }
        guard let deviceID else { persistenceError = "기기 등록 후 시작할 수 있습니다."; return }
        if pendingStart == nil { pendingStart = (UUID(), wallClock(), Int(Self.parseTime(timeInput)!)) }
        guard let request = pendingStart else { return }
        let expectedGeneration = lifecycleGeneration
        isSaving = true
        defer { isSaving = false }
        do {
            let record = try await service.startFocusSession(id: request.id, deviceID: deviceID, startedAt: request.startedAt, targetSeconds: request.target)
            guard record.id == request.id else { throw MosemoAPIError.unexpectedResponse(statusCode: 201) }
            sessionID = record.id
            sessionDeviceID = deviceID
            sessionStartedAt = request.startedAt
            timeInput = Self.format(TimeInterval(request.target))
            pendingStart = nil
            persistenceError = nil
            // A detached model belongs to a signed-out account, which is itself a pause cause.
            start(paused: !isAttached || isAutomaticPauseActive())
            noticeDue = phase == .paused
            persist()
            notifier?.requestPermission()
        } catch {
            persistenceError = "세션을 시작하지 못했습니다. 시작을 눌러 다시 시도해주세요."
            if lifecycleGeneration == expectedGeneration { handleAuthentication(error) }
        }
    }

    func completePersisted() async {
        guard canComplete else { return }
        guard let service else { complete(); return }
        if pendingCompletion == nil, let endedDate, let selectedLabelID {
            pendingCompletion = .init(endedAt: endedDate, workSeconds: Int(workSeconds.rounded(.down)), pauses: pauses.filter { $0.endedAt > $0.startedAt }, labelID: selectedLabelID, description: description)
            persist()
        }
        guard let sessionID, let request = pendingCompletion else { return }
        let expectedGeneration = lifecycleGeneration
        isSaving = true
        defer { isSaving = false }
        do {
            let record = try await service.completeFocusSession(id: sessionID, endedAt: request.endedAt, workSeconds: request.workSeconds, pauses: request.pauses, labelID: request.labelID, description: request.description)
            guard lifecycleGeneration == expectedGeneration, isAttached else { return }
            guard record.id == sessionID, record.endedAt != nil, record.labelID == request.labelID else { throw MosemoAPIError.unexpectedResponse(statusCode: 200) }
            historyDate = record.startedAt
            automaticHistoryDate = record.startedAt
            history.removeAll { $0.id == record.id }
            history.insert(record, at: 0)
            persistenceError = nil
            let label = labels.first { $0.id == request.labelID } ?? LabelCatalogEntry(id: request.labelID, displayName: labelName(for: request.labelID), archivedAt: .now)
            prepareNextSession(label: label, seconds: TimeInterval(record.workSeconds ?? request.workSeconds), description: request.description)
            await loadHistory()
        } catch {
            guard lifecycleGeneration == expectedGeneration, isAttached else { return }
            switch error as? MosemoAPIError {
            case .validationFailed, .focusSessionNotFound, .focusSessionConflict:
                // The same request can never succeed.
                discardSession()
            case .labelNotAvailable:
                pendingCompletion = nil
                selectedLabelID = nil
                persistenceError = "선택한 라벨을 사용할 수 없습니다. 라벨을 다시 선택해주세요."
                persist()
                await loadLabels()
            default:
                // Retain the exact body for a safe retry after an ambiguous network failure.
                persistenceError = "기록을 저장하지 못했습니다. 완료를 눌러 같은 기록으로 다시 시도해주세요."
                handleAuthentication(error)
            }
        }
    }

    /// Brings back the session this device saved for the account: paused, or waiting for its label.
    func restoreSavedSession() {
        guard let stateStore, let accountID, let deviceID, phase == .ready, !isSaving, pendingStart == nil,
              !restoredDevices.contains(deviceID) else { return }
        do {
            let saved = try stateStore.load(accountID: accountID, deviceID: deviceID)
            restoredDevices.insert(deviceID)
            recoveryError = nil
            if let saved { restore(saved) }
        } catch {
            recoveryError = "저장된 집중 세션을 복구하지 못했습니다."
        }
    }

    private func restore(_ saved: StoredFocusSession) {
        sessionID = saved.sessionID
        sessionDeviceID = saved.deviceID
        sessionStartedAt = saved.startedAt
        targetSeconds = TimeInterval(saved.targetSeconds)
        timeInput = Self.format(targetSeconds)
        accumulatedSeconds = saved.workSeconds
        workSeconds = saved.workSeconds
        pauses = saved.pauses
        lastObservedAt = saved.lastObservedAt
        if let completion = saved.completion {
            pendingCompletion = completion
            selectedLabelID = completion.labelID
            description = completion.description
        }
        // The server refuses a session that stops before an observation linked to it.
        let lastAlive = saved.pausedAt ?? saved.lastRunningAt
        let stoppedAt = max(lastAlive, saved.lastObservedAt ?? lastAlive)
        if saved.phase == .review || (saved.targetSeconds > 0 && saved.workSeconds >= targetSeconds) {
            endedDate = saved.endedAt ?? stoppedAt
            phase = .review
        } else {
            pausedAt = stoppedAt
            phase = .paused
        }
        noticeDue = true
        persist()
    }

    /// Sends the due notification once the user is back: signed in, with no automatic cause left.
    func deliverNotice() {
        guard noticeDue, isAttached, !isAutomaticPauseActive(), let sessionID, let status = menuStatus else { return }
        noticeDue = false
        notifier?.send(
            sessionID: sessionID,
            body: phase == .review ? "완료를 기다리는 세션이 있습니다." : "세션이 일시정지되어 있습니다.",
            actions: phase == .review ? [.end] : status.actions)
    }

    private func clearNotice() {
        noticeDue = false
        notifier?.clear()
    }

    /// Runs a notification or menu action; false for a session that is no longer this one.
    @discardableResult
    func perform(_ action: FocusSessionAction, sessionID: UUID) -> Bool {
        guard sessionID == self.sessionID else { return false }
        switch action {
        case .resume: resume()
        case .end:
            end()
            clearNotice()
        }
        return true
    }

    struct MenuStatus: Equatable {
        let title: String
        let time: String
        let actions: [FocusSessionAction]
    }

    var menuStatus: MenuStatus? {
        switch phase {
        case .ready: nil
        case .running: MenuStatus(title: "진행 중", time: Self.format(displaySeconds), actions: [])
        case .paused: MenuStatus(title: "일시정지", time: Self.format(displaySeconds), actions: [.resume, .end])
        case .review: MenuStatus(title: "완료 대기", time: Self.format(workSeconds), actions: [])
        }
    }

    var currentSessionID: UUID? { sessionID }

    /// Saved before the linked record is queued, so that a restored pause cannot start before it.
    func recordLinked(sessionID: UUID, observedAt: Date) {
        guard sessionID == self.sessionID else { return }
        lastObservedAt = max(observedAt, lastObservedAt ?? observedAt)
        persist()
    }

    /// Account deletion: this model must not save its session again.
    func stopSaving() { stateStore = nil }

    private func persist() {
        guard let stateStore, let accountID, let sessionID, let sessionDeviceID, let sessionStartedAt else { return }
        let storedPhase: StoredFocusSession.Phase
        var work = workSeconds
        switch phase {
        case .ready: return
        case .running:
            storedPhase = .running
            if let startedAt { work = accumulatedSeconds + max(0, clock() - startedAt) }
            if targetSeconds > 0 { work = min(work, targetSeconds) }
        case .paused: storedPhase = .paused
        case .review: storedPhase = .review
        }
        lastSavedClock = clock()
        try? stateStore.save(StoredFocusSession(
            accountID: accountID, deviceID: sessionDeviceID, sessionID: sessionID, startedAt: sessionStartedAt,
            targetSeconds: Int(targetSeconds), phase: storedPhase, workSeconds: work, pauses: pauses,
            pausedAt: phase == .paused ? pausedAt : nil, endedAt: endedDate, lastRunningAt: wallClock(),
            lastObservedAt: lastObservedAt, completion: pendingCompletion))
    }

    private func deleteSaved() {
        guard let accountID, let sessionDeviceID else { return }
        try? stateStore?.delete(accountID: accountID, deviceID: sessionDeviceID)
    }

    private func discardSession() {
        deleteSaved()
        clearNotice()
        clearTimer()
        persistenceError = nil
        selectedLabelID = nil
        description = ""
        lastCompleted = nil
        phase = .ready
    }

    /// A cause the user did not choose; they are told about it when they return.
    func pauseAutomatically() {
        guard phase == .running else { return }
        pause()
        if phase == .paused { noticeDue = true }
    }

    func detachActivitySession() {
        pauseAutomatically()
        isAttached = false
        lifecycleGeneration += 1
        activitySessionChanged(nil)
    }

    func attachActivitySession() {
        isAttached = true
        showTodayUnlessDatePicked()
        activitySessionChanged(phase == .running ? sessionID : nil)
    }

    private func handleAuthentication(_ error: Error) {
        if isAttached, case MosemoAPIError.authenticationRequired = error { authenticationFailed() }
    }

    func start(paused: Bool = false) {
        guard phase == .ready, let seconds = Self.parseTime(timeInput) else { return }
        targetSeconds = seconds
        timeInput = Self.format(seconds)
        accumulatedSeconds = 0
        workSeconds = 0
        startedAt = paused ? nil : clock()
        pausedAt = paused ? wallClock() : nil
        phase = paused ? .paused : .running
        lastCompleted = nil
    }

    func tick() {
        guard phase == .running, let startedAt else { return }
        let seconds = accumulatedSeconds + max(0, clock() - startedAt)
        workSeconds = targetSeconds > 0 ? min(seconds, targetSeconds) : seconds
        if targetSeconds > 0 && seconds >= targetSeconds {
            accumulatedSeconds = workSeconds
            self.startedAt = nil
            endedDate = wallClock()
            phase = .review
            persist()
        } else if clock() - lastSavedClock >= 4.5 {
            // Under five seconds even when a 0.25 second tick comes late.
            persist()
        }
    }

    func pause() {
        guard phase == .running else { return }
        tick()
        guard phase == .running else { return }
        accumulatedSeconds = workSeconds
        startedAt = nil
        phase = .paused
        // Read after the phase unlinks the session, so no linked observation falls inside the pause.
        pausedAt = wallClock()
        persist()
    }

    func resume() {
        guard phase == .paused else { return }
        if let pausedAt { pauses.append(FocusSessionPause(startedAt: pausedAt, endedAt: wallClock())) }
        pausedAt = nil
        startedAt = clock()
        phase = .running
        persist()
        clearNotice()
    }

    func end() {
        guard phase == .running || phase == .paused else { return }
        tick()
        accumulatedSeconds = workSeconds
        startedAt = nil
        // A session ended while paused ends where that last pause began.
        endedDate = endedDate ?? pausedAt ?? wallClock()
        phase = .review
        persist()
        clearNotice()
    }

    func reset() {
        guard phase == .ready, !isSaving else { return }
        clearTimer()
        persistenceError = nil
        selectedLabelID = nil
        description = ""
        lastCompleted = nil
    }

    func complete() {
        guard phase == .review,
              let label = labels.first(where: { $0.id == selectedLabelID }) else { return }
        prepareNextSession(label: label, seconds: workSeconds, description: description)
    }

    private func prepareNextSession(label: LabelCatalogEntry, seconds: TimeInterval, description: String) {
        lastCompleted = CompletedSession(seconds: seconds, label: label, description: description)
        deleteSaved()
        clearNotice()
        clearTimer()
        self.description = ""
        selectedLabelID = labels.contains { $0.id == label.id } ? label.id : nil
        phase = .ready
    }

    private func clearTimer() {
        timeInput = "00:00:00"
        targetSeconds = 0
        accumulatedSeconds = 0
        workSeconds = 0
        startedAt = nil
        sessionID = nil
        sessionDeviceID = nil
        sessionStartedAt = nil
        lastObservedAt = nil
        endedDate = nil
        pauses = []
        pausedAt = nil
        pendingStart = nil
        pendingCompletion = nil
    }

    static func parseTime(_ text: String) -> TimeInterval? {
        let components = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 3,
              (1...2).contains(components[0].count),
              components[1].count == 2, components[2].count == 2,
              components.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "0123456789".contains($0) } }),
              let hours = Int(components[0]), let minutes = Int(components[1]), let seconds = Int(components[2]),
              minutes < 60, seconds < 60 else { return nil }
        return TimeInterval(hours * 3600 + minutes * 60 + seconds)
    }

    static func format(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        return String(format: "%02d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
    }
}

struct UnavailableFocusSessionStateStore: FocusSessionStateStoring {
    func load(accountID: UUID, deviceID: UUID) throws -> StoredFocusSession? { throw CocoaError(.fileReadUnknown) }
    func save(_ session: StoredFocusSession) throws { throw CocoaError(.fileWriteUnknown) }
    func delete(accountID: UUID, deviceID: UUID) throws { throw CocoaError(.fileWriteUnknown) }
    func deleteAll(accountID: UUID) throws { throw CocoaError(.fileWriteUnknown) }
}

/// Keeps focus sessions for the app's lifetime, one per account, so that closing the window does not stop one.
@MainActor
final class FocusSessionStore: ObservableObject {
    @Published private(set) var current: FocusSessionViewModel?
    /// Set when the window should show the focus session page; the page view resets it.
    @Published var focusPageRequested = false
    private let notifier: (any FocusSessionNotifying)?
    /// An action can launch the app, before there is a restored session to run it on.
    private var launchAction: (action: FocusSessionAction, sessionID: UUID)?
    private var hasRestored = false
    private var models: [UUID: FocusSessionViewModel] = [:]
    private let stateStore: (any FocusSessionStateStoring)?
    private var pauseReasons: Set<String> = []
    private var subscriptions: Set<AnyCancellable> = []
    private var authenticationFailed: @MainActor (UUID) -> Void = { _ in }
    private let fetchLabels: @Sendable () async throws -> [LabelCatalogEntry]
    private let service: (any FocusSessionServing)?
    private let clock: () -> TimeInterval
    private let wallClock: () -> Date
    private let activitySessionChanged: @MainActor (UUID?) -> Void
    private let workspaceObserver = WorkspaceObserver()

    init(
        fetchLabels: @escaping @Sendable () async throws -> [LabelCatalogEntry],
        service: (any FocusSessionServing)?,
        stateStore: (any FocusSessionStateStoring)? = nil,
        notifier: (any FocusSessionNotifying)? = nil,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        wallClock: @escaping () -> Date = { .now },
        activitySessionChanged: @escaping @MainActor (UUID?) -> Void
    ) {
        self.notifier = notifier
        self.fetchLabels = fetchLabels
        self.service = service
        self.stateStore = stateStore
        self.clock = clock
        self.wallClock = wallClock
        self.activitySessionChanged = activitySessionChanged
        workspaceObserver.onAutomaticPause = { [weak self] reason in
            self?.pauseReasons.insert(reason)
            self?.current?.pauseAutomatically()
        }
        // Resolving a cause never resumes: only the user does.
        workspaceObserver.onAutomaticResume = { [weak self] reason in
            self?.pauseReasons.remove(reason)
            self?.current?.deliverNotice()
        }
        notifier?.onAction = { [weak self] in self?.notificationAction($0, sessionID: $1) }
        workspaceObserver.start()
        // Posted synchronously on the main thread, so the pause is saved before the app exits.
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.applicationWillTerminate() } }
            .store(in: &subscriptions)
    }

    func applicationWillTerminate() {
        current?.pause()
    }

    private func notificationAction(_ action: FocusSessionAction, sessionID: UUID) {
        guard hasRestored else {
            launchAction = (action, sessionID)
            return
        }
        // An ended session is completed in the window.
        if current?.perform(action, sessionID: sessionID) == true, action == .end { focusPageRequested = true }
    }

    func endSessionFromMenu() {
        if let sessionID = current?.currentSessionID { notificationAction(.end, sessionID: sessionID) }
    }

    func recordLinked(_ sessionID: UUID, observedAt: Date) {
        models.values.forEach { $0.recordLinked(sessionID: sessionID, observedAt: observedAt) }
    }

    func eraseAccountData(_ accountID: UUID) {
        models.removeValue(forKey: accountID)?.stopSaving()
        try? stateStore?.deleteAll(accountID: accountID)
        notifier?.clear()
    }

    /// Follows sign-in state without a window: login restore, account or device changes and authentication failures.
    func observe(auth: AuthCoordinator, collector: CollectorViewModel) {
        authenticationFailed = { [weak auth] in auth?.timelineAuthenticationFailed(for: $0) }
        collector.focusRecordLinked = { [weak self] in self?.recordLinked($0, observedAt: $1) }
        auth.accountDeletions
            .sink { [weak self] in self?.eraseAccountData($0) }
            .store(in: &subscriptions)
        collector.activityAuthenticationFailures
            .sink { [weak self] in self?.authenticationFailed($0) }
            .store(in: &subscriptions)
        auth.$account.combineLatest(auth.$registeredDeviceID)
            .removeDuplicates { $0.0?.id == $1.0?.id && $0.0?.timeZoneID == $1.0?.timeZoneID && $0.1 == $1.1 }
            .sink { [weak self, weak collector] account, deviceID in
                self?.accountChanged(account, deviceID: deviceID)
                Task { await collector?.synchronizationAccountChanged(account) }
            }
            .store(in: &subscriptions)
        // Restoring that ends at the login screen leaves nothing for a launch action to run on.
        auth.$hasFinishedRestoringSession.combineLatest(auth.$account)
            .sink { [weak self] finished, account in
                guard finished, account == nil else { return }
                self?.hasRestored = true
                self?.launchAction = nil
            }
            .store(in: &subscriptions)
        Task { await auth.restoreSession() }
    }

    func accountChanged(_ account: Account?, deviceID: UUID?) {
        let next = account.map(model(for:))
        next?.deviceID = deviceID
        if let account, let zone = TimeZone(identifier: account.timeZoneID) { next?.timeZone = zone }
        next?.restoreSavedSession()
        if next !== current {
            current?.detachActivitySession()
            next?.attachActivitySession()
            current = next
        }
        if !hasRestored, deviceID != nil, next != nil {
            hasRestored = true
            if let launchAction { notificationAction(launchAction.action, sessionID: launchAction.sessionID) }
            launchAction = nil
        }
        next?.deliverNotice()
    }

    private func model(for account: Account) -> FocusSessionViewModel {
        if let model = models[account.id] { return model }
        let model = FocusSessionViewModel(
            fetchLabels: fetchLabels,
            clock: clock,
            service: service,
            accountID: account.id,
            stateStore: stateStore,
            timeZone: TimeZone(identifier: account.timeZoneID) ?? .current,
            wallClock: wallClock,
            activitySessionChanged: activitySessionChanged,
            isAutomaticPauseActive: { [weak self] in self?.pauseReasons.isEmpty == false },
            authenticationFailed: { [weak self] in self?.authenticationFailed(account.id) },
            notifier: notifier
        )
        models[account.id] = model
        return model
    }
}
