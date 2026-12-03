import Foundation

public protocol MosemoAPIClient: TimelineFetching, Sendable {
    func makeKakaoLoginURL(codeChallenge: String) throws -> URL

    func authenticate(
        authorizationCode: String,
        codeVerifier: String
    ) async throws -> Account

    func currentAccount() async throws -> Account
    func registerDevice(idempotencyKey: UUID) async throws -> Device
    func createActivityBatch(_ batch: ActivityBatch) async throws -> ActivityBatchResult
    /// Requests deletion of the signed-in account. Returns only on HTTP 204.
    func deleteAccount() async throws
    func signOut() async throws
}
