import Foundation
import Combine
import CollectorCore
import MosemoAPI
import SwiftUI

@main
struct MosemoApp: App {
    @StateObject private var model: CollectorViewModel
    @StateObject private var auth: AuthCoordinator
    private let apiClient: LiveMosemoAPIClient?
    @AppStorage("onboardingCompleted") private var onboardingCompleted = false
    @AppStorage("autoUpdateEnabled") private var autoUpdateEnabled = false
    @StateObject private var updater: AppUpdater
    private let reviewReader: (any LabelReviewReading)?
    @StateObject private var focusSessions: FocusSessionStore

    init() {
        let collector = CollectorViewModel()
        _model = StateObject(wrappedValue: collector)
        let updater = AppUpdater()
        _updater = StateObject(wrappedValue: updater)
        updater.setAutoUpdate(_autoUpdateEnabled.wrappedValue)

        var focusStateStore: (any FocusSessionStateStoring)?
        let auth: AuthCoordinator
        if let baseURL = AppConfiguration.apiBaseURL {
            do {
                let storage = try AppConfiguration.apiStorage()
                let client = try LiveMosemoAPIClient(
                    baseURL: baseURL,
                    storage: storage
                )
                let deviceRegistrationStateStore = try storage
                    .makeDeviceRegistrationStateStore()
                apiClient = client
                auth = AuthCoordinator(
                    client: client,
                    deviceRegistrationStateStore: deviceRegistrationStateStore,
                    eraseAccountActivity: { [collector] accountID in
                        await collector.eraseActivityData(for: accountID)
                    }
                )
                reviewReader = client
                focusStateStore = AppConfiguration.focusSessionStateStore()
                do {
                    let queueDirectory = try FileManager.default.url(
                        for: .applicationSupportDirectory, in: .userDomainMask,
                        appropriateFor: nil, create: true
                    ).appendingPathComponent("io.mosemo.app", isDirectory: true)
                    try FileManager.default.createDirectory(at: queueDirectory, withIntermediateDirectories: true)
                    let activityQueue = try EncryptedActivityQueue(
                        databaseURL: queueDirectory.appendingPathComponent("activity-queue.sqlite")
                    )
                    collector.configureSynchronization(client: client,
                        deviceStateStore: deviceRegistrationStateStore, queue: activityQueue)
                } catch {
                    collector.synchronizationUnavailable()
                }
            } catch let error as URLError where error.code == .badURL {
                apiClient = nil
                reviewReader = nil
                auth = AuthCoordinator(
                    client: nil,
                    configurationMessage: "API 서버 주소가 올바르지 않습니다."
                )
            } catch {
                apiClient = nil
                reviewReader = nil
                auth = AuthCoordinator(
                    client: nil,
                    configurationMessage: "앱 저장소를 초기화할 수 없습니다."
                )
            }
        } else {
            apiClient = nil
            reviewReader = nil
            auth = AuthCoordinator(
                client: nil,
                configurationMessage: "API 서버 주소가 설정되지 않았습니다."
            )
        }
        _auth = StateObject(wrappedValue: auth)

        let labelReader = reviewReader
        let focusSessions = FocusSessionStore(
            fetchLabels: { try await labelReader?.listLabels() ?? [] },
            service: apiClient,
            stateStore: focusStateStore,
            notifier: Bundle.main.bundleIdentifier == nil ? nil : UserNotificationFocusNotifier(),
            activitySessionChanged: collector.focusSessionChanged
        )
        _focusSessions = StateObject(wrappedValue: focusSessions)
        #if DEBUG
        if Self.isUIPreview { return }
        #endif
        focusSessions.observe(auth: auth, collector: collector)
    }

    #if DEBUG
    private static var isUIPreview: Bool {
        ["--timeline-ui-preview", "--activity-chat-ui-preview", "--focus-session-ui-preview", "--label-review-ui-preview"]
            .contains { CommandLine.arguments.contains($0) }
    }

    private static let previewFocusModel = FocusSessionViewModel(
        fetchLabels: { try await FocusSessionPreviewReader().listLabels() },
        timeZone: TimeZone(identifier: "Asia/Seoul") ?? .current
    )
    #endif

    var body: some Scene {
        Window("Mosemo", id: "main") {
            Group {
                #if DEBUG
                if CommandLine.arguments.contains("--timeline-ui-preview")
                    || CommandLine.arguments.contains("--activity-chat-ui-preview")
                    || CommandLine.arguments.contains("--focus-session-ui-preview") {
                    MainWorkspaceView(
                        account: Self.previewAccount,
                        timelineFetcher: TimelinePreviewFetcher(
                            delayNanoseconds: 800_000_000,
                            now: Self.timelinePreviewNow ?? .now,
                            additionalSegmentCount: CommandLine.arguments.contains("--timeline-preview-follow-bottom") ? 18 : 0,
                            appendsSegmentOnRefresh: CommandLine.arguments.contains("--timeline-preview-follow-bottom")
                        ),
                        reviewFetcher: MockLabelReviewFetcher.demo,
                        reviewWriter: MockLabelConfirmationWriter(),
                        focusModel: Self.previewFocusModel,
                        timelineOpened: {},
                        signOut: nil,
                        acceptedActivityUploads: Self.previewUploadEvents,
                        previewUpload: CommandLine.arguments.contains("--timeline-preview-follow-bottom")
                            ? { Self.previewUploadSubject.send(Self.previewAccount.id) } : nil,
                        showsPreviewNotice: true,
                        timelineNow: Self.timelinePreviewNow,
                        showsActivityChatInitially: CommandLine.arguments.contains("--activity-chat-ui-preview")
                    )
                } else if CommandLine.arguments.contains("--label-review-ui-preview") {
                    LabelReviewDemoView()
                } else {
                    DesktopRootView(
                        model: model,
                        auth: auth,
                        focusSessions: focusSessions,
                        timelineClient: apiClient,
                        reviewReader: reviewReader,
                        onboardingCompleted: $onboardingCompleted
                    )
                }
                #else
                DesktopRootView(
                    model: model,
                    auth: auth,
                    focusSessions: focusSessions,
                    timelineClient: apiClient,
                    reviewReader: reviewReader,
                    onboardingCompleted: $onboardingCompleted
                )
                #endif
            }
            .frame(minWidth: 720, minHeight: 520)
        }
        .defaultSize(width: 900, height: 640)

        MenuBarExtra {
            FocusSessionMenuView(store: focusSessions)
            CollectorMenuView(model: model, auth: auth)
            if updater.isAvailable {
                UpdateMenuView(updater: updater, autoUpdateEnabled: $autoUpdateEnabled)
            }
        } label: {
            MenuBarLabel(updater: updater, model: model, focusSessions: focusSessions)
        }
        .menuBarExtraStyle(.window)

        Window("Collector 진단", id: "collector-diagnostics") {
            DiagnosticsView(model: model)
                .frame(minWidth: 760, minHeight: 620)
        }
        .defaultSize(width: 900, height: 700)

    }

    private static var timelinePreviewNow: Date? {
        guard let index = CommandLine.arguments.firstIndex(of: "--timeline-preview-now"),
              CommandLine.arguments.indices.contains(index + 1) else { return nil }
        return ISO8601DateFormatter().date(from: CommandLine.arguments[index + 1])
    }

    private static let previewAccount = Account(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000019")!,
        provider: .kakao,
        createdAt: .now,
        lastAuthenticatedAt: .now,
        timeZoneID: "Asia/Seoul"
    )

    private static let previewUploadSubject = PassthroughSubject<UUID, Never>()

    private static var previewUploadEvents: AnyPublisher<UUID, Never> {
        if CommandLine.arguments.contains("--timeline-preview-follow-bottom") {
            return previewUploadSubject.eraseToAnyPublisher()
        }
        guard CommandLine.arguments.contains("--timeline-preview-auto-refresh") else {
            return Empty().eraseToAnyPublisher()
        }
        return Timer.publish(every: 2, on: .main, in: .common)
            .autoconnect()
            .map { _ in previewAccount.id }
            .eraseToAnyPublisher()
    }
}

enum MenuBarIcon {
    static func name(updateReady: Bool, focusPhase: FocusSessionViewModel.Phase?, collectionAllowed: Bool) -> String {
        if updateReady { return "arrow.down.circle" }
        if focusPhase == .paused { return "playpause.circle" }
        return collectionAllowed ? "scope" : "pause.circle"
    }
}

/// Lives as long as the menu bar item, so it can open the window when no other view exists.
private struct MenuBarLabel: View {
    @ObservedObject var updater: AppUpdater
    @ObservedObject var model: CollectorViewModel
    @ObservedObject var focusSessions: FocusSessionStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let focus = focusSessions.current {
                FocusAwareIcon(focus: focus, updateReady: updater.state == .ready,
                               collectionAllowed: model.collectionAllowed)
            } else {
                Image(systemName: MenuBarIcon.name(updateReady: updater.state == .ready, focusPhase: nil,
                                                   collectionAllowed: model.collectionAllowed))
            }
        }
        .accessibilityLabel("Mosemo")
        .onReceive(focusSessions.$focusPageRequested) { requested in
            guard requested else { return }
            openWindow(id: "main")
            NSApplication.shared.activate()
        }
    }

    private struct FocusAwareIcon: View {
        @ObservedObject var focus: FocusSessionViewModel
        let updateReady: Bool
        let collectionAllowed: Bool

        var body: some View {
            Image(systemName: MenuBarIcon.name(updateReady: updateReady, focusPhase: focus.phase,
                                               collectionAllowed: collectionAllowed))
        }
    }
}

private struct FocusSessionMenuView: View {
    @ObservedObject var store: FocusSessionStore

    var body: some View {
        if let focus = store.current {
            Status(focus: focus, end: store.endSessionFromMenu)
        }
    }

    private struct Status: View {
        @ObservedObject var focus: FocusSessionViewModel
        let end: () -> Void

        var body: some View {
            if let status = focus.menuStatus {
                GroupBox("집중 세션") {
                    HStack {
                        Text(status.title)
                        Text(status.time).monospacedDigit()
                        Spacer()
                        ForEach(status.actions, id: \.self) { action in
                            Button(action.title) {
                                switch action {
                                case .resume: focus.resume()
                                case .end: end()
                                }
                            }
                        }
                    }
                }
                .padding([.horizontal, .top])
                .frame(width: 520)
            }
        }
    }
}

private struct CollectorMenuView: View {
    @ObservedObject var model: CollectorViewModel
    @ObservedObject var auth: AuthCoordinator
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mosemo 활동 추적")
                .font(.headline)

            GroupBox("계정") {
                VStack(alignment: .leading, spacing: 8) {
                    if let account = auth.account {
                        Text("카카오 계정 · \(account.id.uuidString)")
                            .font(.caption)
                            .textSelection(.enabled)
                        Button("로그아웃") { auth.signOut() }
                    } else {
                        Button("카카오로 로그인") { auth.beginLogin() }
                            .disabled(auth.isAuthenticating)
                    }
                    Text(auth.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Label(
                    model.activityTrackingStatusText,
                    systemImage: model.collectionAllowed ? "record.circle" : "pause.circle"
                )
                Text("동기화 대기 \(model.pendingActivityCount)건 · \(model.synchronizationStatus)")
                    .font(.caption)
                Spacer()
                Button(model.isActivityTrackingEnabled ? "활동 추적 중지" : "활동 추적 시작") {
                    model.setActivityTrackingEnabled(!model.isActivityTrackingEnabled)
                }
                .accessibilityIdentifier("activity-tracking-toggle")
            }

            HStack {
                Button("현재 화면을 복귀 지점으로") { model.markCurrentAsReturnPoint() }
                Button("복귀 테스트") { model.runReturnTest() }
            }
            .disabled(!model.collectionAllowed)

            Divider()
            Text("상태: \(model.statusMessage)")
                .font(.caption)
                .lineLimit(3)
            Text("복귀 지점: \(model.currentAnchorText)")
                .font(.caption)

            HStack {
                Button("앱 열기", action: openApp)
                Button("진단 열기", action: openDiagnostics)
                Spacer()
                Button("종료") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding()
        .frame(width: 520)
    }

    private func openApp() {
        openWindow(id: "main")
        NSApplication.shared.activate()
    }

    private func openDiagnostics() {
        openWindow(id: "collector-diagnostics")
        DispatchQueue.main.async {
            NSApplication.shared.activate()
            NSApplication.shared.windows
                .first { $0.title == "Collector 진단" }?
                .makeKeyAndOrderFront(nil)
        }
    }
}

private struct UpdateMenuView: View {
    @ObservedObject var updater: AppUpdater
    @Binding var autoUpdateEnabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                if updater.state == .ready {
                    Button("지금 재시작") { updater.restartToUpdate() }
                } else {
                    Button("업데이트 확인") { Task { await updater.checkForUpdate() } }
                        .disabled(updater.state == .checking || updater.state == .building)
                }
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("자동 업데이트", isOn: $autoUpdateEnabled)
            }
        }
        .padding([.horizontal, .bottom])
        .frame(width: 520)
        .onChange(of: autoUpdateEnabled) { _, enabled in updater.setAutoUpdate(enabled) }
    }

    private var message: String {
        switch updater.state {
        case .idle: ""
        case .checking: "확인 중…"
        case .upToDate: "최신 버전입니다."
        case .building: "새 버전 빌드 중…"
        case .ready: "새 버전 준비됨"
        case .failed(let reason): "\(reason) (로그: ~/Library/Logs/mosemo-update.log)"
        }
    }
}

private enum AppConfiguration {
    static var apiBaseURL: URL? {
        if let value = Bundle.main.object(
            forInfoDictionaryKey: "MosemoAPIBaseURL"
        ) as? String,
           !value.isEmpty,
           !value.contains("$("),
           let url = URL(string: value) {
            return url
        }

        #if DEBUG
        return URL(string: "http://localhost:8000")
        #else
        return nil
        #endif
    }

    /// An unopenable file must not stop the app; the session screen reports it instead.
    static func focusSessionStateStore() -> any FocusSessionStateStoring {
        do {
            let directory = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true
            ).appendingPathComponent("io.mosemo.app", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return try MosemoAPIStorage.focusSessionStateStore(
                databaseURL: directory.appendingPathComponent("focus-sessions.sqlite"))
        } catch {
            return UnavailableFocusSessionStateStore()
        }
    }

    static func apiStorage() throws -> MosemoAPIStorage {
        #if DEBUG
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let appDirectory = applicationSupport.appendingPathComponent(
            "io.mosemo.app",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: appDirectory,
            withIntermediateDirectories: true
        )
        return .sqlite(
            databaseURL: appDirectory.appendingPathComponent(
                "local-state.sqlite",
                isDirectory: false
            )
        )
        #else
        return .keychain
        #endif
    }
}

private struct DiagnosticsView: View {
    @ObservedObject var model: CollectorViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("수집 상태와 성능")
                    .font(.title2.bold())
                Spacer()
                Button("안전 진단 복사") { model.copySafeDiagnostics() }
            }

            GroupBox("권한") {
                HStack(spacing: 24) {
                    permission(
                        "앱 접근성",
                        value: model.accessibilityPermission.rawValue,
                        buttonTitle: "접근성 설정 열기"
                    ) {
                        model.requestAccessibilityPermission()
                    }
                    VStack(alignment: .leading) {
                        Text("Chrome 자동화: \(model.chromeAutomationPermission.rawValue)")
                        Button("Chrome 자동화 권한 요청") {
                            model.requestChromeAutomationPermission()
                        }
                        .disabled(model.chromeAutomationPermissionRequestInFlight)
                        Text("Chrome을 먼저 실행한 뒤 권한을 요청하세요.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("측정") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 24) {
                        metric("CPU 현재", String(format: "%.2f%%", model.currentCPUPercent))
                        metric("CPU 실행 평균", String(format: "%.2f%%", model.averageCPUPercent))
                        metric("메모리 현재", megabytes(model.currentMemoryBytes))
                        metric("메모리 최대", megabytes(model.maximumMemoryBytes))
                    }
                    HStack(spacing: 24) {
                        metric("감지", "\(model.statistics.detectedTransitions)")
                        metric("의도 전환", "\(model.statistics.expectedTransitions)")
                        metric("일치", "\(model.statistics.matchedExpectedTransitions)")
                        metric("누락", "\(model.statistics.missedTransitions)")
                        metric("p95 지연", model.statistics.p95LatencyMilliseconds.map { "\($0) ms" } ?? "미측정")
                        metric("관찰 불가", "\(model.statistics.observationFailures)")
                    }
                    HStack {
                        Button("다음 앱 전환") { model.markExpectedAppTransition() }
                            .disabled(!model.collectionAllowed)
                        Button("다음 Chrome 전환") { model.markExpectedChromeTransition() }
                            .disabled(!model.collectionAllowed)
                        Button("다음 Firefox 변화") { model.markExpectedFirefoxTransition() }
                            .disabled(!model.collectionAllowed)
                        Button("전환 통계 초기화") { model.resetMeasurementStatistics() }
                        Text("수동 기준점 지연에는 사용자의 전환 동작 시간이 포함됩니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text("메모리 ring buffer · 최근 \(model.events.count)/600 이벤트")
                .font(.headline)
            Text("진단 기록에는 제목과 URL을 보관하지 않습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(model.events.enumerated().reversed()), id: \.offset) { _, record in
                        SafeEventRow(record: record)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Text(model.statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("동기화 대기 \(model.pendingActivityCount)건 · \(model.synchronizationStatus)")
                .font(.caption)
        }
        .padding()
    }

    private func permission(
        _ name: String,
        value: String,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading) {
            Text("\(name): \(value)")
            Button(buttonTitle, action: action)
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).monospacedDigit()
        }
    }

    private func megabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }
}

private struct SafeEventRow: View {
    let record: DiagnosticActivityEvent

    private var event: SafeActivityEvent { record.safeEvent }

    var body: some View {
        if event.protectedContext {
            Text("\(event.occurredAt.formatted()) · 보호된 활동")
                .font(.system(.caption, design: .monospaced))
                .padding(.horizontal, 8)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text([
                    event.occurredAt.formatted(),
                    event.appBundleID ?? "-",
                    event.registeredDomain ?? "-",
                    event.surfaceType.rawValue,
                    event.transitionType.rawValue,
                    event.observationState.rawValue,
                    event.inputOccurred.map { "input=\($0)" } ?? "",
                    "\(event.detectionLatencyMilliseconds)ms",
                ].filter { !$0.isEmpty }.joined(separator: " · "))

            }
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
            .padding(.horizontal, 8)
        }
    }
}

#if DEBUG
private struct FocusSessionPreviewReader: LabelReviewReading {
    func listLabels() async throws -> [LabelCatalogEntry] {
        [LabelCatalogEntry(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, displayName: "개발", archivedAt: nil),
         LabelCatalogEntry(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, displayName: "기획", archivedAt: nil)]
    }
    func pendingLabelSegments(day: TimelineDate) async throws -> [PendingLabelTimelineSegment] { [] }
    func labelState(segmentID: UUID) async throws -> RemoteSegmentLabelState {
        throw MosemoAPIError.unexpectedResponse(statusCode: 404)
    }
}
#endif
