import Foundation

public enum MosemoAPIError: Error, Equatable, Sendable {
    case focusSessionNotFound
    case focusSessionConflict
    case authenticationRequired
    case invalidAuthorizationCode
    /// Token exchange refused with HTTP 403 `AUTH_ACCOUNT_DELETION_PENDING`.
    case accountDeletionPending
    case validationFailed
    case deviceRegistrationRequired
    case activityDeviceNotFound
    case activityEventIDConflict
    case activitySequenceConflict
    case serverError(statusCode: Int)
    case retryableServerError(statusCode: Int, retryAfter: TimeInterval?)
    case networkUnavailable
    case timedOut
    case unexpectedResponse(statusCode: Int)
    case credentialStorageFailed
    case activityBatchRejectedTooLarge
    case activityBatchRecordTooLarge
    /// Zero-based positions in the sent batch whose `observedAt` the server refused (HTTP 422).
    case activityRecordsOutsideAcceptanceWindow(indices: [Int])
    case activityQueueStorageFailed
}
