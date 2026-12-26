import Foundation

public enum MosemoAPIError: Error, Equatable, Sendable {
    case focusSessionNotFound
    case focusSessionConflict
    /// `LABEL_NOT_AVAILABLE` (404) on a focus session completion.
    case labelNotAvailable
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
    /// The server refused the batch as `INVALID_ARGUMENT` (HTTP 422). `indices` are the zero-based
    /// positions to drop, or `nil` for the whole batch when the response does not single them out.
    case activityBatchRejectedAsInvalid(indices: [Int]?)
    case activityQueueStorageFailed
    /// `AGENT_CONVERSATION_NOT_FOUND` (404).
    case agentConversationNotFound
    /// `AGENT_QUESTION_CONFLICT` (409): the question id was already used for a different question.
    case agentQuestionConflict
    /// `AGENT_CONVERSATION_BUSY` (409): an answer is being made in the conversation.
    case agentConversationBusy
    /// `AGENT_USAGE_DENIED` (402).
    case agentUsageDenied
    /// `AGENT_ANSWER_UNAVAILABLE` (503).
    case agentAnswerUnavailable
    /// A question stream that had opened ended or broke before `done`, `cancelled` or `error`.
    case agentStreamInterrupted
}
