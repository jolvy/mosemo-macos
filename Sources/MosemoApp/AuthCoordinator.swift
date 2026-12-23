import AppKit
import AuthenticationServices
import Combine
import Foundation
import MosemoAPI

@MainActor
final class AuthCoordinator: NSObject, ObservableObject {
    @Published private(set) var account: Account?
    @Published private(set) var registeredDeviceID: UUID?
    @Published private(set) var statusMessage: String
    @Published private(set) var isAuthenticating = false
    @Published private(set) var hasFinishedRestoringSession = false
    @Published private(set) var isConfirmingAccountDeletion = false
    @Published private(set) var isDeletingAccount = false
    @Published private(set) var accountDeletionError: String?

    /// Accounts the server deleted, sent just before signing out.
    let accountDeletions = PassthroughSubject<UUID, Never>()

    private let client: (any MosemoAPIClient)?
    private let deviceRegistrationStateStore: any DeviceRegistrationStateStoring
    private let deviceRegistrationManager: DeviceRegistrationManager
    private let eraseAccountActivity: @MainActor (UUID) async -> Void
    private let sleep: @Sendable (TimeInterval) async -> Void
    private var webAuthenticationSession: ASWebAuthenticationSession?
    private var pendingCodeVerifier: String?
    private var hasRestoredSession = false

    private lazy var fallbackPresentationWindow = NSWindow(
        contentRect: .zero,
        styleMask: .borderless,
        backing: .buffered,
        defer: false
    )

    init(
        client: (any MosemoAPIClient)?,
        configurationMessage: String? = nil,
        deviceRegistrationStateStore: any DeviceRegistrationStateStoring =
            KeychainDeviceRegistrationStateStore(),
        eraseAccountActivity: @escaping @MainActor (UUID) async -> Void = { _ in },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            try? await Task.sleep(for: .seconds(seconds))
        }
    ) {
        self.client = client
        self.deviceRegistrationStateStore = deviceRegistrationStateStore
        self.eraseAccountActivity = eraseAccountActivity
        self.sleep = sleep
        deviceRegistrationManager = DeviceRegistrationManager(
            stateStore: deviceRegistrationStateStore
        )
        statusMessage = configurationMessage ?? "로그인이 필요합니다."
        super.init()
    }

    func restoreSession() async {
        guard !hasRestoredSession else { return }
        hasRestoredSession = true
        defer { hasFinishedRestoringSession = true }

        guard let client else { return }
        do {
            let restoredAccount = try await client.currentAccount()
            await completeAuthentication(
                restoredAccount,
                using: client,
                successMessage: "로그인되어 있습니다."
            )
        } catch MosemoAPIError.authenticationRequired {
            account = nil
            registeredDeviceID = nil
            statusMessage = "로그인이 필요합니다."
        } catch {
            account = nil
            registeredDeviceID = nil
            statusMessage = Self.message(for: error)
        }
    }

    func beginLogin() {
        guard !isAuthenticating else {
            statusMessage = "이미 로그인을 진행하고 있습니다."
            return
        }
        guard let client else {
            statusMessage = "API 서버 주소가 설정되지 않았습니다."
            return
        }

        do {
            let verifier = try PKCE.makeCodeVerifier()
            let challenge = try PKCE.codeChallenge(for: verifier)
            let loginURL = try client.makeKakaoLoginURL(codeChallenge: challenge)

            pendingCodeVerifier = verifier
            isAuthenticating = true
            statusMessage = "카카오 로그인을 기다리고 있습니다."

            let session = ASWebAuthenticationSession(
                url: loginURL,
                callbackURLScheme: AuthenticationCallback.scheme
            ) { [weak self] callbackURL, error in
                Task { @MainActor [weak self] in
                    await self?.finishLogin(callbackURL: callbackURL, error: error)
                }
            }
            session.presentationContextProvider = self
            webAuthenticationSession = session

            guard session.start() else {
                clearPendingLogin()
                statusMessage = "로그인 창을 열 수 없습니다."
                return
            }
        } catch {
            clearPendingLogin()
            statusMessage = Self.message(for: error)
        }
    }

    func signOut() {
        guard let client else {
            account = nil
            registeredDeviceID = nil
            statusMessage = "로그아웃했습니다."
            return
        }

        Task {
            do {
                try await client.signOut()
                account = nil
                registeredDeviceID = nil
                statusMessage = "로그아웃했습니다."
            } catch {
                statusMessage = Self.message(for: error)
            }
        }
    }

    /// Entry point only: shows the confirmation. The request is sent by `confirmAccountDeletion()`.
    func requestAccountDeletion() {
        guard account != nil, !isDeletingAccount else { return }
        accountDeletionError = nil
        isConfirmingAccountDeletion = true
    }

    func cancelAccountDeletion() {
        isConfirmingAccountDeletion = false
    }

    func dismissAccountDeletionError() {
        accountDeletionError = nil
    }

    func confirmAccountDeletion() async {
        isConfirmingAccountDeletion = false
        guard let client, let account, !isDeletingAccount else { return }
        isDeletingAccount = true
        defer { isDeletingAccount = false }

        var busyRetries = 0
        while true {
            do {
                try await client.deleteAccount()
                await completeAccountDeletion(account.id, using: client)
                return
            } catch MosemoAPIError.retryableServerError(statusCode: 503, let retryAfter) where busyRetries < 3 {
                busyRetries += 1
                await sleep(retryAfter ?? 1)
            } catch MosemoAPIError.retryableServerError(statusCode: 503, _) {
                accountDeletionError = "잠시 뒤 다시 시도해 주세요."
                return
            } catch MosemoAPIError.authenticationRequired {
                // 401 cannot tell "already deleted" from an expired token: sign out, keep local data.
                timelineAuthenticationFailed(for: account.id)
                return
            } catch {
                accountDeletionError = "계정 삭제를 요청하지 못했습니다. 다시 시도해 주세요."
                return
            }
        }
    }

    /// Runs only after HTTP 204. The server no longer accepts this account's data, so each step
    /// is best effort and sign-out completes even if a local store fails.
    private func completeAccountDeletion(_ accountID: UUID, using client: any MosemoAPIClient) async {
        accountDeletions.send(accountID)
        await eraseAccountActivity(accountID)
        try? await deviceRegistrationStateStore.delete(for: accountID)
        try? await client.signOut()
        account = nil
        registeredDeviceID = nil
        statusMessage = "계정이 삭제되었습니다."
    }

    func timelineAuthenticationFailed(for accountID: UUID) {
        guard account?.id == accountID else { return }
        account = nil
        registeredDeviceID = nil
        statusMessage = "로그인이 필요합니다."
    }

    private func finishLogin(callbackURL: URL?, error: Error?) async {
        guard isAuthenticating, let verifier = pendingCodeVerifier else {
            clearPendingLogin()
            return
        }
        clearPendingLogin()

        if let error {
            let cocoaError = error as NSError
            if cocoaError.domain == ASWebAuthenticationSessionError.errorDomain,
               cocoaError.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                statusMessage = "로그인을 취소했습니다."
            } else {
                statusMessage = "로그인 창에서 오류가 발생했습니다."
            }
            return
        }

        guard let callbackURL, let client else {
            statusMessage = "로그인 콜백이 올바르지 않습니다."
            return
        }

        let authorizationCode: String
        do {
            authorizationCode = try AuthenticationCallback
                .authorizationCode(from: callbackURL)
        } catch AuthenticationCallbackError.cancelled {
            statusMessage = "로그인을 취소했습니다."
            return
        } catch {
            account = nil
            statusMessage = Self.message(for: error)
            return
        }
        await exchangeAuthorizationCode(authorizationCode, codeVerifier: verifier, using: client)
    }

    func exchangeAuthorizationCode(
        _ authorizationCode: String,
        codeVerifier: String,
        using client: any MosemoAPIClient
    ) async {
        do {
            let authenticatedAccount = try await client.authenticate(
                authorizationCode: authorizationCode,
                codeVerifier: codeVerifier
            )
            await completeAuthentication(
                authenticatedAccount,
                using: client,
                successMessage: "로그인했습니다."
            )
        } catch {
            account = nil
            statusMessage = Self.message(for: error)
        }
    }

    private func completeAuthentication(
        _ authenticatedAccount: Account,
        using client: any MosemoAPIClient,
        successMessage: String
    ) async {
        account = authenticatedAccount
        registeredDeviceID = nil
        do {
            let device = try await deviceRegistrationManager.ensureRegistered(
                for: authenticatedAccount,
                using: client
            )
            registeredDeviceID = device.id
            statusMessage = successMessage
        } catch MosemoAPIError.authenticationRequired {
            account = nil
            registeredDeviceID = nil
            statusMessage = "로그인이 필요합니다."
        } catch {
            statusMessage = "Device 등록에 실패했습니다. 다시 시도해 주세요."
        }
    }

    private func clearPendingLogin() {
        webAuthenticationSession = nil
        pendingCodeVerifier = nil
        isAuthenticating = false
    }

    private static func message(for error: Error) -> String {
        switch error {
        case MosemoAPIError.authenticationRequired:
            return "로그인이 필요합니다."
        case MosemoAPIError.invalidAuthorizationCode:
            return "로그인 코드가 만료되었거나 이미 사용되었습니다."
        case MosemoAPIError.accountDeletionPending:
            return "계정 삭제를 처리하고 있습니다. 삭제가 끝난 뒤 다시 가입할 수 있습니다."
        case MosemoAPIError.validationFailed:
            return "로그인 요청이 올바르지 않습니다."
        case MosemoAPIError.serverError:
            return "서버 오류가 발생했습니다. 잠시 후 다시 시도해 주세요."
        case MosemoAPIError.networkUnavailable:
            return "서버에 연결할 수 없습니다."
        case MosemoAPIError.timedOut:
            return "서버 응답 시간이 초과되었습니다."
        case MosemoAPIError.unexpectedResponse:
            return "예상하지 못한 서버 응답을 받았습니다."
        case MosemoAPIError.credentialStorageFailed:
            return "로그인 정보를 안전하게 저장할 수 없습니다."
        case AuthenticationCallbackError.cancelled:
            return "로그인을 취소했습니다."
        case AuthenticationCallbackError.authenticationFailed:
            return "카카오 인증에 실패했습니다."
        case AuthenticationCallbackError.invalidCallback:
            return "로그인 콜백이 올바르지 않습니다."
        default:
            return "로그인을 처리할 수 없습니다."
        }
    }
}

extension AuthCoordinator: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(
        for session: ASWebAuthenticationSession
    ) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.windows.first ?? fallbackPresentationWindow
    }
}
