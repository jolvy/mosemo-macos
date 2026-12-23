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
    private let wallClock: () -> Date
    private let activitySessionChanged: @MainActor (UUID?) -> Void
    private var sessionID: UUID?
    private var endedDate: Date?
    private var pauses: [FocusSessionPause] = []
    private var pausedAt: Date?
    private var pendingStart: (id: UUID, startedAt: Date, target: Int)?
    private var pendingCompletion: (id: UUID, endedAt: Date, seconds: Int, pauses: [FocusSessionPause], labelID: UUID, description: String)?
    var persistsSessions: Bool { service != nil }
    var canEditInputs: Bool { !isSaving && pendingCompletion == nil && pendingStart == nil }

    @Published var timeInput = "00:00:00"
    @Published var selectedLabelID: UUID?
    @Published var description = ""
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
        deviceID: UUID? = nil,
        timeZone: TimeZone = .current,
        wallClock: @escaping () -> Date = { .now },
        activitySessionChanged: @escaping @MainActor (UUID?) -> Void = { _ in },
        isAutomaticPauseActive: @escaping @MainActor () -> Bool = { false },
        authenticationFailed: @escaping @MainActor () -> Void = {}
    ) {
        self.service = service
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
            timeInput = Self.format(TimeInterval(request.target))
            pendingStart = nil
            persistenceError = nil
            // A detached model belongs to a signed-out account, which is itself a pause cause.
            start(paused: !isAttached || isAutomaticPauseActive())
        } catch {
            persistenceError = "세션을 시작하지 못했습니다. 시작을 눌러 다시 시도해주세요."
            if lifecycleGeneration == expectedGeneration { handleAuthentication(error) }
        }
    }

    func completePersisted() async {
        guard canComplete else { return }
        guard let service else { complete(); return }
        if pendingCompletion == nil, let sessionID, let endedDate, let selectedLabelID {
            pendingCompletion = (sessionID, endedDate, Int(workSeconds.rounded(.down)), pauses.filter { $0.endedAt > $0.startedAt }, selectedLabelID, description)
        }
        guard let request = pendingCompletion else { return }
        let expectedGeneration = lifecycleGeneration
        isSaving = true
        defer { isSaving = false }
        do {
            let record = try await service.completeFocusSession(id: request.id, endedAt: request.endedAt, workSeconds: request.seconds, pauses: request.pauses, labelID: request.labelID, description: request.description)
            guard lifecycleGeneration == expectedGeneration, isAttached else { return }
            guard record.id == request.id, record.endedAt != nil, record.labelID == request.labelID else { throw MosemoAPIError.unexpectedResponse(statusCode: 200) }
            historyDate = record.startedAt
            automaticHistoryDate = record.startedAt
            history.removeAll { $0.id == record.id }
            history.insert(record, at: 0)
            pendingCompletion = nil
            persistenceError = nil
            let label = labels.first { $0.id == request.labelID } ?? LabelCatalogEntry(id: request.labelID, displayName: labelName(for: request.labelID), archivedAt: .now)
            prepareNextSession(label: label, seconds: TimeInterval(record.workSeconds ?? request.seconds), description: request.description)
            await loadHistory()
        } catch {
            guard lifecycleGeneration == expectedGeneration, isAttached else { return }
            // Retain the exact body for a safe retry after an ambiguous network failure.
            persistenceError = "기록을 저장하지 못했습니다. 완료를 눌러 같은 기록으로 다시 시도해주세요."
            if let apiError = error as? MosemoAPIError, [.validationFailed, .focusSessionNotFound].contains(apiError) { pendingCompletion = nil }
            handleAuthentication(error)
        }
    }

    func detachActivitySession() {
        if phase == .running { pause() }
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
    }

    func resume() {
        guard phase == .paused else { return }
        if let pausedAt { pauses.append(FocusSessionPause(startedAt: pausedAt, endedAt: wallClock())) }
        pausedAt = nil
        startedAt = clock()
        phase = .running
    }

    func end() {
        guard phase == .running || phase == .paused else { return }
        tick()
        accumulatedSeconds = workSeconds
        startedAt = nil
        // A session ended while paused ends where that last pause began.
        endedDate = endedDate ?? pausedAt ?? wallClock()
        phase = .review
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

/// Keeps focus sessions for the app's lifetime, one per account, so that closing the window does not stop one.
@MainActor
final class FocusSessionStore: ObservableObject {
    @Published private(set) var current: FocusSessionViewModel?
    private var models: [UUID: FocusSessionViewModel] = [:]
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
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        wallClock: @escaping () -> Date = { .now },
        activitySessionChanged: @escaping @MainActor (UUID?) -> Void
    ) {
        self.fetchLabels = fetchLabels
        self.service = service
        self.clock = clock
        self.wallClock = wallClock
        self.activitySessionChanged = activitySessionChanged
        workspaceObserver.onAutomaticPause = { [weak self] reason in
            self?.pauseReasons.insert(reason)
            self?.current?.pause()
        }
        // Resolving a cause never resumes: only the user does.
        workspaceObserver.onAutomaticResume = { [weak self] reason in
            self?.pauseReasons.remove(reason)
        }
        workspaceObserver.start()
    }

    /// Follows sign-in state without a window: login restore, account or device changes and authentication failures.
    func observe(auth: AuthCoordinator, collector: CollectorViewModel) {
        authenticationFailed = { [weak auth] in auth?.timelineAuthenticationFailed(for: $0) }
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
        Task { await auth.restoreSession() }
    }

    func accountChanged(_ account: Account?, deviceID: UUID?) {
        let next = account.map(model(for:))
        next?.deviceID = deviceID
        if let account, let zone = TimeZone(identifier: account.timeZoneID) { next?.timeZone = zone }
        guard next !== current else { return }
        current?.detachActivitySession()
        next?.attachActivitySession()
        current = next
    }

    private func model(for account: Account) -> FocusSessionViewModel {
        if let model = models[account.id] { return model }
        let model = FocusSessionViewModel(
            fetchLabels: fetchLabels,
            clock: clock,
            service: service,
            timeZone: TimeZone(identifier: account.timeZoneID) ?? .current,
            wallClock: wallClock,
            activitySessionChanged: activitySessionChanged,
            isAutomaticPauseActive: { [weak self] in self?.pauseReasons.isEmpty == false },
            authenticationFailed: { [weak self] in self?.authenticationFailed(account.id) }
        )
        models[account.id] = model
        return model
    }
}
