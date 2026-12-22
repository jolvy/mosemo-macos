import AppKit
import Combine
import Foundation

/// scripts/install-mac.sh로 설치한 앱에서 origin/main의 새 버전을 확인·빌드·교체한다.
@MainActor
final class AppUpdater: ObservableObject {
    enum State: Equatable {
        case idle, checking, upToDate, building, ready
        case failed(String)
    }

    @Published private(set) var state = State.idle
    let isAvailable: Bool
    private let run: (String) async -> Int32
    private var autoCheck: Task<Void, Never>?

    init(isAvailable: Bool, run: @escaping (String) async -> Int32) {
        self.isAvailable = isAvailable
        self.run = run
    }

    convenience init() {
        let script = Bundle.main.url(forResource: "install-mac", withExtension: "sh")
        let installed = Bundle.main.object(forInfoDictionaryKey: "MosemoInstalledCommit") != nil
        self.init(isAvailable: installed && script != nil) { command in
            guard let script else { return 1 }
            return await Self.execute(script, [command])
        }
        let failedMarker = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/io.mosemo.app/updater/failed")
        if isAvailable, FileManager.default.fileExists(atPath: failedMarker.path) {
            state = .failed("지난 업데이트를 설치하지 못했습니다.")
        }
    }

    func checkForUpdate() async {
        guard isAvailable, state != .checking, state != .building, state != .ready else { return }
        state = .checking
        switch await run("check") {
        case 0:
            state = .upToDate
        case 10:
            state = .building
            state = await run("prepare") == 0 ? .ready : .failed("새 버전을 빌드하지 못했습니다.")
        case 11:
            state = .failed("main에 아직 업데이트 기능이 없습니다.")
        default:
            state = .failed("업데이트를 확인하지 못했습니다.")
        }
    }

    /// 켜 두면 바로 한 번, 그 뒤로 하루에 한 번 확인한다.
    func setAutoUpdate(_ enabled: Bool) {
        autoCheck?.cancel()
        guard enabled, isAvailable else { return }
        autoCheck = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkForUpdate()
                try? await Task.sleep(for: .seconds(24 * 60 * 60))
            }
        }
    }

    func restartToUpdate() {
        guard state == .ready,
              let script = Bundle.main.url(forResource: "install-mac", withExtension: "sh") else { return }
        do {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [script.path, "apply", String(ProcessInfo.processInfo.processIdentifier)]
            try process.run()
            NSApplication.shared.terminate(nil)
        } catch {
            state = .failed("업데이트를 시작하지 못했습니다.")
        }
    }

    private static func execute(_ script: URL, _ arguments: [String]) async -> Int32 {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [script.path] + arguments
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                continuation.resume(returning: 1)
            }
        }
    }
}
