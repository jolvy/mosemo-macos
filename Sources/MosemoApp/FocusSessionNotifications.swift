import Foundation
import UserNotifications

enum FocusSessionAction: String {
    case resume, end

    var title: String {
        switch self {
        case .resume: "이어가기"
        case .end: "종료"
        }
    }
}

/// The one system notification about the focus session, kept behind a protocol so tests need no permission.
@MainActor
protocol FocusSessionNotifying: AnyObject {
    var onAction: ((FocusSessionAction, UUID) -> Void)? { get set }
    func requestPermission()
    func send(sessionID: UUID, body: String, actions: [FocusSessionAction])
    func clear()
}

/// Needs an app bundle: the notification center traps in a bare process.
@MainActor
final class UserNotificationFocusNotifier: NSObject, FocusSessionNotifying, UNUserNotificationCenterDelegate {
    var onAction: ((FocusSessionAction, UUID) -> Void)?
    private let center = UNUserNotificationCenter.current()
    private static let identifier = "focus-session"
    private static let sessionKey = "sessionID"

    override init() {
        super.init()
        // Set at launch, so that an action which launched the app is delivered.
        center.delegate = self
        center.setNotificationCategories(Set([[.resume, .end], [.end]].map { (actions: [FocusSessionAction]) in
            UNNotificationCategory(
                identifier: Self.category(actions),
                actions: actions.map {
                    UNNotificationAction(identifier: $0.rawValue, title: $0.title,
                                         options: $0 == .end ? .foreground : [])
                },
                intentIdentifiers: [])
        }))
    }

    private static func category(_ actions: [FocusSessionAction]) -> String {
        actions.map(\.rawValue).joined(separator: "-")
    }

    /// The system asks the user only the first time.
    func requestPermission() {
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func send(sessionID: UUID, body: String, actions: [FocusSessionAction]) {
        let content = UNMutableNotificationContent()
        content.title = "집중 세션"
        content.body = body
        content.sound = .default
        content.categoryIdentifier = Self.category(actions)
        content.userInfo = [Self.sessionKey: sessionID.uuidString]
        // A refused permission only drops the request.
        center.add(UNNotificationRequest(identifier: Self.identifier, content: content, trigger: nil))
    }

    func clear() {
        center.removePendingNotificationRequests(withIdentifiers: [Self.identifier])
        center.removeDeliveredNotifications(withIdentifiers: [Self.identifier])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let action = FocusSessionAction(rawValue: response.actionIdentifier)
        let sessionID = (response.notification.request.content.userInfo["sessionID"] as? String).flatMap(UUID.init)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let action, let sessionID { self.onAction?(action, sessionID) }
            }
            completionHandler()
        }
    }
}
