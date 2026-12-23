import Foundation

public enum AccountProvider: String, Equatable, Sendable {
    case kakao
}

public struct Account: Equatable, Sendable {
    public let id: UUID
    public let provider: AccountProvider
    public let timeZoneID: String
    public let createdAt: Date
    public let lastAuthenticatedAt: Date

    public init(
        id: UUID,
        provider: AccountProvider,
        createdAt: Date,
        lastAuthenticatedAt: Date,
        timeZoneID: String
    ) {
        self.id = id
        self.provider = provider
        self.timeZoneID = timeZoneID
        self.createdAt = createdAt
        self.lastAuthenticatedAt = lastAuthenticatedAt
    }
}

public struct Device: Equatable, Sendable {
    public let id: UUID

    public init(id: UUID) {
        self.id = id
    }
}

public struct LabelCatalogEntry: Equatable, Sendable {
    public let id: UUID
    public let displayName: String
    public let archivedAt: Date?

    public init(id: UUID, displayName: String, archivedAt: Date?) {
        self.id = id
        self.displayName = displayName
        self.archivedAt = archivedAt
    }
}

public enum LabelReviewActivityContext: Equatable, Sendable {
    case app(title: String?)
    case web(title: String?, url: String?)

    public var title: String? {
        switch self {
        case .app(let title), .web(let title, _): title
        }
    }
}

public struct PendingLabelTimelineSegment: Equatable, Sendable {
    public let id: UUID
    public let version: String
    public let sourceGroupVersion: String
    public let startedAt: Date
    public let endedAt: Date
    public let appName: String
    public let context: LabelReviewActivityContext
    public var title: String { context.title ?? "수집 불가" }

    public init(
        id: UUID, version: String, sourceGroupVersion: String,
        startedAt: Date, endedAt: Date, appName: String, context: LabelReviewActivityContext
    ) {
        self.id = id
        self.version = version
        self.sourceGroupVersion = sourceGroupVersion
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.appName = appName
        self.context = context
    }
}

public enum RemoteLabelProposalStrength: Equatable, Sendable {
    case strong
    case weak
}

public enum RemoteLabelProposal: Equatable, Sendable {
    case readyLabel(UUID, strength: RemoteLabelProposalStrength)
    case readyUnclassified
    case waiting
    case processing
    case failed
}

public enum RemoteSegmentLabelState: Equatable, Sendable {
    case pending(id: UUID, version: String, proposal: RemoteLabelProposal)
    case confirmed(id: UUID, version: String, selection: LabelConfirmationSelection)
}

public protocol LabelReviewReading: Sendable {
    func listLabels() async throws -> [LabelCatalogEntry]
    func pendingLabelSegments(day: TimelineDate) async throws -> [PendingLabelTimelineSegment]
    func labelState(segmentID: UUID) async throws -> RemoteSegmentLabelState
}

public enum LabelConfirmationSelection: Equatable, Sendable {
    case label(UUID)
    case unclassified
}

public struct LabelConfirmationDecision: Equatable, Sendable {
    public let segmentID: UUID
    public let segmentVersion: String
    public let selection: LabelConfirmationSelection

    public init(segmentID: UUID, segmentVersion: String, selection: LabelConfirmationSelection) {
        self.segmentID = segmentID
        self.segmentVersion = segmentVersion
        self.selection = selection
    }
}

public enum LabelConfirmationRejectionReason: Equatable, Sendable {
    case priorConfirmationConflict
    case segmentChanged
    case segmentNotFound
    case segmentNotLabelable
    case labelNotAvailable
    case timelineBusy
    case validationFailed
    case other(String)
}

public struct LabelConfirmationRejection: Error, Equatable, Sendable {
    public let reason: LabelConfirmationRejectionReason
    public let failedIndex: Int?
    public let retryAfter: TimeInterval?

    public init(reason: LabelConfirmationRejectionReason, failedIndex: Int? = nil, retryAfter: TimeInterval? = nil) {
        self.reason = reason
        self.failedIndex = failedIndex
        self.retryAfter = retryAfter
    }
}

public protocol LabelConfirmationWriting: Sendable {
    func confirmSegmentLabels(_ decisions: [LabelConfirmationDecision]) async throws
}

public struct FocusSessionRecord: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let deviceID: UUID
    public let startedAt: Date
    public let endedAt: Date?
    public let targetSeconds: Int
    public let workSeconds: Int?
    public let labelID: UUID?
    public let description: String

    public init(id: UUID, deviceID: UUID, startedAt: Date, endedAt: Date?, targetSeconds: Int, workSeconds: Int?, labelID: UUID?, description: String) {
        self.id = id
        self.deviceID = deviceID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.targetSeconds = targetSeconds
        self.workSeconds = workSeconds
        self.labelID = labelID
        self.description = description
    }
}

/// A paused span `[startedAt, endedAt)` inside a focus session.
public struct FocusSessionPause: Codable, Equatable, Sendable {
    public let startedAt: Date
    public let endedAt: Date

    public init(startedAt: Date, endedAt: Date) {
        self.startedAt = startedAt
        self.endedAt = endedAt
    }
}

/// A focus session as this device keeps it until the server has stored its completion.
public struct StoredFocusSession: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case running, paused, review }

    /// The completion request being sent; a retry sends it unchanged.
    public struct Completion: Codable, Equatable, Sendable {
        public let endedAt: Date
        public let workSeconds: Int
        public let pauses: [FocusSessionPause]
        public let labelID: UUID
        public let description: String

        public init(endedAt: Date, workSeconds: Int, pauses: [FocusSessionPause], labelID: UUID, description: String) {
            self.endedAt = endedAt
            self.workSeconds = workSeconds
            self.pauses = pauses
            self.labelID = labelID
            self.description = description
        }
    }

    public var accountID: UUID
    public var deviceID: UUID
    public var sessionID: UUID
    public var startedAt: Date
    public var targetSeconds: Int
    public var phase: Phase
    public var workSeconds: TimeInterval
    public var pauses: [FocusSessionPause]
    public var pausedAt: Date?
    public var endedAt: Date?
    public var lastRunningAt: Date
    public var lastObservedAt: Date?
    public var completion: Completion?

    public init(accountID: UUID, deviceID: UUID, sessionID: UUID, startedAt: Date, targetSeconds: Int, phase: Phase,
                workSeconds: TimeInterval, pauses: [FocusSessionPause], pausedAt: Date?, endedAt: Date?,
                lastRunningAt: Date, lastObservedAt: Date?, completion: Completion?) {
        self.accountID = accountID
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.targetSeconds = targetSeconds
        self.phase = phase
        self.workSeconds = workSeconds
        self.pauses = pauses
        self.pausedAt = pausedAt
        self.endedAt = endedAt
        self.lastRunningAt = lastRunningAt
        self.lastObservedAt = lastObservedAt
        self.completion = completion
    }
}

/// Synchronous so that a session is saved before the app terminates or a request is sent.
public protocol FocusSessionStateStoring: Sendable {
    func load(accountID: UUID, deviceID: UUID) throws -> StoredFocusSession?
    func save(_ session: StoredFocusSession) throws
    func delete(accountID: UUID, deviceID: UUID) throws
    func deleteAll(accountID: UUID) throws
}

public protocol FocusSessionServing: Sendable {
    func startFocusSession(id: UUID, deviceID: UUID, startedAt: Date, targetSeconds: Int) async throws -> FocusSessionRecord
    func completeFocusSession(id: UUID, endedAt: Date, workSeconds: Int, pauses: [FocusSessionPause], labelID: UUID, description: String) async throws -> FocusSessionRecord
    func listFocusSessions(date: TimelineDate) async throws -> [FocusSessionRecord]
}

/// A question the agent answered, with the answer evidence of the kinds this client knows, in server order.
public struct AgentQuestion: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let conversationID: UUID
    public let text: String
    public let askedAt: Date
    public let answerText: String
    public let evidence: [AgentEvidence]
    /// The answer ended by an answer stop; `answerText` is what the model wrote until then.
    public let stopped: Bool

    public init(id: UUID, conversationID: UUID, text: String, askedAt: Date, answerText: String,
                evidence: [AgentEvidence] = [], stopped: Bool = false) {
        self.id = id
        self.conversationID = conversationID
        self.text = text
        self.askedAt = askedAt
        self.answerText = answerText
        self.evidence = evidence
        self.stopped = stopped
    }
}

/// One event of a streamed question, decoded from the SSE `event` name and its `data`.
public enum AgentQuestionEvent: Equatable, Sendable {
    /// `accepted`: the server took a new question.
    case accepted(id: UUID, conversationID: UUID, askedAt: Date)
    /// `evidence`: one finished lookup, of a kind this client knows.
    case evidence(AgentEvidence)
    /// `text`: a piece to append to the answer text received so far.
    case text(String)
    /// `textRollback`: drop all `text` received so far for this question.
    case textRollback
    /// `done`: the stored question and answer. Ends the stream.
    case done(AgentQuestion)
    /// `cancelled`: stopped before any answer text; nothing was stored. Ends the stream.
    case cancelled(id: UUID)
    /// `error`: no answer could be made; nothing was stored. Ends the stream.
    case error(MosemoAPIError)

    public var isTerminal: Bool {
        switch self {
        case .done, .cancelled, .error: true
        case .accepted, .evidence, .text, .textRollback: false
        }
    }
}

public struct AgentConversationSummary: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let createdAt: Date
    public let lastAskedAt: Date

    public init(id: UUID, title: String, createdAt: Date, lastAskedAt: Date) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.lastAskedAt = lastAskedAt
    }
}

public struct AgentConversation: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let createdAt: Date
    public let questions: [AgentQuestion]

    public init(id: UUID, title: String, createdAt: Date, questions: [AgentQuestion]) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.questions = questions
    }
}

public protocol ActivityAgentServing: Sendable {
    /// Sends a question to the streaming endpoint, with `conversationID` as an explicit JSON null for a new conversation.
    ///
    /// Failures before the stream opens (timeout, network error, an error response) are thrown by this call.
    /// Once open, the events arrive in server order and the sequence finishes after `done`, `cancelled` or `error`.
    /// If the stream ends or breaks before one of those, iterating throws `MosemoAPIError.agentStreamInterrupted`.
    func streamAgentQuestion(id: UUID, conversationID: UUID?, text: String) async throws
        -> AsyncThrowingStream<AgentQuestionEvent, any Error>
    /// Stops making the answer. Returns the stored question and answer, or nil when nothing was stored (204).
    func stopAgentQuestion(id: UUID) async throws -> AgentQuestion?
    func listAgentConversations() async throws -> [AgentConversationSummary]
    func agentConversation(id: UUID) async throws -> AgentConversation
    func deleteAgentConversation(id: UUID) async throws
}
