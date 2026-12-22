import CollectorCore
import Darwin
import Foundation

/// Janus가 `~/.janus/current-tab.sock`으로 알려주는 지금 탭.
struct JanusTab: Decodable, Equatable {
    var version: Int
    var windowId: Int? = nil
    var tabId: Int? = nil
    var url: String? = nil
    var title: String? = nil
    var `private`: Bool? = nil

    /// 기록할 탭이 없으면(창·탭 없음, URL이 없는 내부 화면) nil. 시크릿 창은 내용 없는 보호 상태다.
    var observation: ChromeObservation? {
        if `private` == true {
            return ChromeObservation(
                identity: ChromeObservationIdentity(
                    windowID: 0, tabID: -1, urlFingerprint: 0,
                    classification: SurfaceClassifier.classify(urlString: nil, protectedContext: true)
                ),
                diagnosticContext: nil
            )
        }
        guard let windowId, let tabId, let url, let title else { return nil }
        return ChromeObservation(
            identity: ChromeObservationIdentity(
                windowID: windowId, tabID: tabId, urlFingerprint: url.hashValue,
                classification: SurfaceClassifier.classify(urlString: url, protectedContext: false)
            ),
            diagnosticContext: TransientBrowserContext(title: title, url: url)
        )
    }
}

enum JanusTabClient {
    static let bundleID = "dev.jolvy.janus"

    static var socketPath: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".janus/current-tab.sock").path
    }

    /// 접속 실패, 1초 시간 초과, 모르는 version이면 nil.
    static func read(path: String = socketPath) -> JanusTab? {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 1_000_000 {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            if count == 0 { break }
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer[..<count])
        }
        guard let tab = try? JSONDecoder().decode(JanusTab.self, from: data), tab.version == 1 else { return nil }
        return tab
    }
}
