import Foundation
import Combine
import MosemoAPI

struct ChatAnsweredQuestion: Identifiable, Equatable {
    let id: UUID
    let text: String
    let answer: String
    /// Kept in memory only, like the answer.
    var evidence: [AgentEvidence] = []
    /// The answer was cut short by an answer stop.
    var stopped = false
}

extension ChatAnsweredQuestion {
    init(_ question: AgentQuestion) {
        self.init(id: question.id, text: question.text, answer: question.answerText, evidence: question.evidence,
                  stopped: question.stopped)
    }
}

/// A question the server has not answered yet. It lives only on this device, in memory.
struct ChatPendingQuestion: Equatable {
    enum State: Equatable {
        case sending
        case failed(String)
    }

    var id: UUID
    let text: String
    /// The conversation id the first request carried; every resend repeats it, including null.
    let conversationID: UUID?
    var state: State = .sending
    var needsNewID = false
    /// One send or resend. Events and stop responses that belong to an earlier attempt are ignored.
    var attempt = UUID()
    /// Answer text streamed so far. Kept, dimmed, when the question fails.
    var answerText = ""
    /// One line per finished lookup, in arrival order.
    var steps: [String] = []
    /// The server is known to have taken the question: `accepted`, or `AGENT_CONVERSATION_BUSY` on a resend.
    var canStop = false
    var isStopping = false
    var stopFailed = false
    /// This attempt resends an id already sent, so even its first `AGENT_CONVERSATION_BUSY` is about this question.
    var resendsSentID = false
    /// An automatic resend held back by a stop request; it resumes if the stop fails.
    var heldResend: HeldResend?

    struct Retries: Equatable {
        var connection = 0
        var busy = 0
    }

    enum HeldResend: Equatable {
        /// The next resend, with the retries used so far. The 2-second wait has passed.
        case resend(Retries)
        /// No retries were left; the question fails unless the stop response ends it.
        case exhausted
    }

    var isStoppable: Bool { state == .sending && canStop && !isStopping }
}

struct ChatConversation: Identifiable {
    /// Local identity. Server conversations use their server id; a new one gets its own until answered.
    let id: UUID
    var serverID: UUID?
    var title = "새 대화"
    var questions: [ChatAnsweredQuestion] = []
    var pending: ChatPendingQuestion?
    var draft = ""
    var loadFailed = false

    var isAwaitingAnswer: Bool { pending?.state == .sending }
    var isUnstarted: Bool { serverID == nil && pending == nil && questions.isEmpty }
}

/// Talks to the activity agent API. Conversations, questions, answers and drafts stay in memory only.
@MainActor
final class ActivityChatViewModel: ObservableObject {
    static let maximumQuestionLength = 2_000
    static let connectionFailure = "답변을 받지 못했습니다. 연결을 확인하고 다시 시도해 주세요."
    static let deletedConversation = "삭제된 대화입니다."
    static let questionTooLong = "질문은 2,000자까지 보낼 수 있습니다."
    static let answerUnavailable = "지금은 답변을 만들 수 없습니다. 잠시 뒤 다시 시도해 주세요."
    static let answerInterrupted = "답변이 끊겼습니다"
    static let stopFailure = "중단하지 못했습니다. 다시 시도해 주세요."

    @Published private(set) var conversations: [ChatConversation]
    @Published private(set) var selectedConversationID: UUID
    @Published private(set) var listFailed = false
    /// Shown above the input of the current conversation: length limit or a deleted conversation.
    @Published private(set) var notice: String?
    @Published private(set) var deletionCandidate: UUID?
    @Published var deletionError: String?

    private let service: any ActivityAgentServing
    private let authenticationFailed: @MainActor () -> Void
    private let sleep: @Sendable (Duration) async -> Void
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var loadTasks: [UUID: Task<Void, Never>] = [:]

    init(
        service: any ActivityAgentServing,
        authenticationFailed: @escaping @MainActor () -> Void = {},
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        let conversation = ChatConversation(id: UUID())
        conversations = [conversation]
        selectedConversationID = conversation.id
        self.service = service
        self.authenticationFailed = authenticationFailed
        self.sleep = sleep
    }

    deinit {
        tasks.values.forEach { $0.cancel() }
        loadTasks.values.forEach { $0.cancel() }
    }

    var conversation: ChatConversation {
        conversations.first { $0.id == selectedConversationID }!
    }

    var draft: String {
        get { draft(for: selectedConversationID) }
        set { updateDraft(newValue, for: selectedConversationID) }
    }

    func draft(for conversationID: UUID) -> String {
        conversations.first { $0.id == conversationID }?.draft ?? ""
    }

    func updateDraft(_ text: String, for conversationID: UUID) {
        guard let index = index(of: conversationID) else { return }
        conversations[index].draft = text
        if notice == Self.questionTooLong, conversationID == selectedConversationID { notice = nil }
    }

    // MARK: Conversations

    func loadConversations() async {
        do {
            let summaries = try await service.listAgentConversations()
            listFailed = false
            applyList(summaries)
        } catch {
            if handleAuthentication(error) { return }
            listFailed = true
        }
    }

    func newConversation() {
        notice = nil
        if let conversation = conversations.first(where: \.isUnstarted) {
            selectConversation(conversation.id)
            return
        }
        let conversation = ChatConversation(id: UUID())
        conversations.insert(conversation, at: 0)
        selectConversation(conversation.id)
    }

    func selectConversation(_ id: UUID) {
        guard let conversation = conversations.first(where: { $0.id == id }) else { return }
        if id != selectedConversationID { notice = nil }
        selectedConversationID = id
        guard let serverID = conversation.serverID else { return }
        loadTasks[id]?.cancel()
        loadTasks[id] = Task { [weak self] in await self?.loadConversation(localID: id, serverID: serverID) }
    }

    func reloadSelectedConversation() {
        selectConversation(selectedConversationID)
    }

    private func loadConversation(localID: UUID, serverID: UUID) async {
        do {
            let loaded = try await service.agentConversation(id: serverID)
            guard !Task.isCancelled, let index = index(of: localID) else { return }
            conversations[index].title = loaded.title
            let serverQuestions = loaded.questions.map(ChatAnsweredQuestion.init)
            // A response that left before a local answer arrived must not drop that answer.
            let loadedIDs = Set(serverQuestions.map(\.id))
            conversations[index].questions = serverQuestions
                + conversations[index].questions.filter { !loadedIDs.contains($0.id) }
            conversations[index].loadFailed = false
            if let pending = conversations[index].pending, pending.state != .sending,
               loaded.questions.contains(where: { $0.id == pending.id }) {
                conversations[index].pending = nil
            }
        } catch MosemoAPIError.agentConversationNotFound {
            removeConversation(localID, notice: Self.deletedConversation)
        } catch {
            guard !Task.isCancelled else { return }
            if handleAuthentication(error) { return }
            if let index = index(of: localID) { conversations[index].loadFailed = true }
        }
    }

    /// Server order first; conversations without a server id yet stay on top. A list can be older than a
    /// conversation that just got its first answer, so conversations with content are only removed by a
    /// 404 or a deletion, never by their absence from a list.
    private func applyList(_ summaries: [AgentConversationSummary]) {
        let listedIDs = Set(summaries.map(\.id))
        let localOnly = conversations.filter { conversation in
            guard let serverID = conversation.serverID else { return true }
            return !listedIDs.contains(serverID) && (!conversation.questions.isEmpty || conversation.pending != nil)
        }
        let listed = summaries.map { summary -> ChatConversation in
            var conversation = conversations.first { $0.serverID == summary.id }
                ?? ChatConversation(id: summary.id, serverID: summary.id)
            conversation.title = summary.title
            return conversation
        }
        conversations = localOnly + listed
        if !conversations.contains(where: { $0.id == selectedConversationID }) { newConversation() }
    }

    private func removeConversation(_ localID: UUID, notice: String? = nil) {
        tasks.removeValue(forKey: localID)?.cancel()
        loadTasks.removeValue(forKey: localID)?.cancel()
        conversations.removeAll { $0.id == localID }
        guard selectedConversationID == localID || conversations.isEmpty else { return }
        if let unstarted = conversations.first(where: \.isUnstarted) {
            selectedConversationID = unstarted.id
        } else {
            let conversation = ChatConversation(id: UUID())
            conversations.insert(conversation, at: 0)
            selectedConversationID = conversation.id
        }
        self.notice = notice
    }

    // MARK: Deletion

    func requestDeletion(of id: UUID) {
        guard conversations.first(where: { $0.id == id })?.serverID != nil else { return }
        deletionCandidate = id
    }

    func cancelDeletion() {
        deletionCandidate = nil
    }

    func confirmDeletion() async {
        guard let localID = deletionCandidate,
              let serverID = conversations.first(where: { $0.id == localID })?.serverID else { return }
        deletionCandidate = nil
        do {
            try await service.deleteAgentConversation(id: serverID)
            removeConversation(localID)
        } catch MosemoAPIError.agentConversationNotFound {
            removeConversation(localID)
        } catch MosemoAPIError.agentConversationBusy {
            deletionError = "답변을 만드는 중에는 삭제할 수 없습니다."
        } catch {
            if handleAuthentication(error) { return }
            deletionError = "대화를 삭제하지 못했습니다. 다시 시도해 주세요."
        }
    }

    // MARK: Questions

    func send(_ question: String? = nil) {
        let text = (question ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let index = index(of: selectedConversationID),
              !conversations[index].isAwaitingAnswer else { return }
        guard text.unicodeScalars.count <= Self.maximumQuestionLength else {
            notice = Self.questionTooLong
            return
        }
        notice = nil
        if conversations[index].isUnstarted { conversations[index].title = text }
        if question == nil { conversations[index].draft = "" }
        conversations[index].pending = ChatPendingQuestion(id: UUID(), text: text, conversationID: conversations[index].serverID)
        deliver(in: conversations[index].id)
    }

    func resend() {
        guard let index = index(of: selectedConversationID),
              var pending = conversations[index].pending, pending.state != .sending else { return }
        pending.resendsSentID = !pending.needsNewID
        if pending.needsNewID { pending.id = UUID() }
        pending.needsNewID = false
        pending.state = .sending
        pending.attempt = UUID()
        pending.answerText = ""
        pending.steps = []
        pending.canStop = false
        pending.isStopping = false
        pending.stopFailed = false
        pending.heldResend = nil
        conversations[index].pending = pending
        notice = nil
        deliver(in: conversations[index].id)
    }

    /// Stops the answer of the selected conversation. Automatic resends wait for the stop response; an open stream stays open.
    func stop() {
        let localID = selectedConversationID
        guard let index = index(of: localID), let pending = conversations[index].pending, pending.isStoppable else { return }
        conversations[index].pending?.isStopping = true
        conversations[index].pending?.stopFailed = false
        let service = service
        Task { [weak self] in
            do {
                let stored = try await service.stopAgentQuestion(id: pending.id)
                await self?.stopAnswered(stored, localID: localID, attempt: pending.attempt)
            } catch {
                await self?.stopFailed(error, localID: localID, attempt: pending.attempt)
            }
        }
    }

    private func deliver(in localID: UUID, retries: ChatPendingQuestion.Retries = .init()) {
        guard let attempt = conversations.first(where: { $0.id == localID })?.pending?.attempt else { return }
        tasks[localID] = Task { [weak self] in await self?.run(localID: localID, attempt: attempt, retries: retries) }
    }

    private func run(localID: UUID, attempt: UUID, retries start: ChatPendingQuestion.Retries) async {
        var retries = start
        while !Task.isCancelled {
            guard let pending = current(localID, attempt) else { return }
            // A stop request is waiting for its response: no resend goes out until it fails.
            if pending.isStopping {
                hold(.resend(retries), localID: localID)
                return
            }
            var exhausted = false
            do {
                let events = try await service.streamAgentQuestion(
                    id: pending.id, conversationID: pending.conversationID, text: pending.text)
                for try await event in events {
                    guard current(localID, attempt) != nil else { return }
                    if await receive(event, localID: localID) { return }
                }
                throw MosemoAPIError.agentStreamInterrupted
            } catch MosemoAPIError.timedOut, MosemoAPIError.networkUnavailable, MosemoAPIError.agentStreamInterrupted {
                exhausted = retries.connection >= 3
                if !exhausted { retries.connection += 1 }
            } catch MosemoAPIError.agentConversationBusy {
                exhausted = retries.busy >= 50
                // Only a resend can be busy with this very question.
                if retries != .init() || pending.resendsSentID, let index = index(of: localID),
                   current(localID, attempt) != nil {
                    conversations[index].pending?.canStop = true
                }
                if !exhausted { retries.busy += 1 }
            } catch is CancellationError {
                return
            } catch {
                guard current(localID, attempt) != nil else { return }
                await failed(error, localID: localID)
                return
            }
            if exhausted {
                // Giving up is not an end result; a waiting stop response still decides the question.
                if current(localID, attempt)?.isStopping == true {
                    hold(.exhausted, localID: localID)
                    return
                }
                break
            }
            await sleep(.seconds(2))
        }
        guard !Task.isCancelled, current(localID, attempt) != nil else { return }
        await failed(MosemoAPIError.timedOut, localID: localID)
    }

    /// Applies one event; returns true when it ended the question.
    private func receive(_ event: AgentQuestionEvent, localID: UUID) async -> Bool {
        guard let index = index(of: localID) else { return true }
        switch event {
        case .accepted:
            // A resend taken anew makes the answer from the start.
            conversations[index].pending?.answerText = ""
            conversations[index].pending?.steps = []
            conversations[index].pending?.canStop = true
        case .evidence(let evidence):
            conversations[index].pending?.steps.append(Self.step(for: evidence))
        case .text(let delta):
            conversations[index].pending?.answerText += delta
        case .textRollback:
            conversations[index].pending?.answerText = ""
        case .done(let question):
            await answered(question, localID: localID)
            return true
        case .cancelled:
            cancelled(localID: localID)
            return true
        case .error(let error):
            let interrupted = conversations[index].pending?.answerText.isEmpty == false
            await failed(error, localID: localID, message: interrupted ? Self.answerInterrupted : nil)
            return true
        }
        return false
    }

    static func step(for evidence: AgentEvidence) -> String {
        switch evidence {
        case .lapsePattern: "이탈 패턴을 확인했습니다"
        case .lapseContext: "이탈 전후 상황을 확인했습니다"
        case .usage: "앱·사이트 사용 시간을 확인했습니다"
        case .targetTransitions: "앱·사이트 사이 이동을 확인했습니다"
        }
    }

    /// The pending question of this attempt, while it has not ended.
    private func current(_ localID: UUID, _ attempt: UUID) -> ChatPendingQuestion? {
        guard let pending = conversations.first(where: { $0.id == localID })?.pending,
              pending.attempt == attempt, pending.state == .sending else { return nil }
        return pending
    }

    private func hold(_ resend: ChatPendingQuestion.HeldResend, localID: UUID) {
        guard let index = index(of: localID) else { return }
        conversations[index].pending?.heldResend = resend
        tasks[localID] = nil
    }

    private func stopAnswered(_ stored: AgentQuestion?, localID: UUID, attempt: UUID) async {
        guard current(localID, attempt) != nil else { return }
        // The stop response ends the question; the open stream has nothing more to give.
        tasks.removeValue(forKey: localID)?.cancel()
        if let stored {
            await answered(stored, localID: localID)
        } else {
            cancelled(localID: localID)
        }
    }

    private func stopFailed(_ error: Error, localID: UUID, attempt: UUID) async {
        if handleAuthentication(error) { return }
        guard current(localID, attempt) != nil, let index = index(of: localID) else { return }
        conversations[index].pending?.isStopping = false
        conversations[index].pending?.stopFailed = true
        switch conversations[index].pending?.heldResend {
        case .resend(let retries)?:
            conversations[index].pending?.heldResend = nil
            deliver(in: localID, retries: retries)
        case .exhausted?:
            await failed(MosemoAPIError.timedOut, localID: localID)
        case nil:
            break
        }
    }

    private func answered(_ question: AgentQuestion, localID: UUID) async {
        tasks[localID] = nil
        guard let current = index(of: localID) else { return }
        var targetID = localID
        if conversations[current].serverID == nil {
            if let duplicateID = conversations.first(where: {
                $0.serverID == question.conversationID && $0.id != localID
            })?.id {
                // A list fetched while the first answer was lost already added this server conversation, and
                // the user may have asked a follow-up there. Keep that entry and fold this one into it.
                let local = conversations.remove(at: current)
                targetID = duplicateID
                if let duplicate = index(of: duplicateID), conversations[duplicate].draft.isEmpty {
                    conversations[duplicate].draft = local.draft
                }
                if selectedConversationID == localID { selectedConversationID = duplicateID }
            } else {
                conversations[current].serverID = question.conversationID
            }
        }
        guard let index = index(of: targetID) else { return }
        if !conversations[index].questions.contains(where: { $0.id == question.id }) {
            conversations[index].questions.append(.init(question))
        }
        if targetID == localID { conversations[index].pending = nil }
        await loadConversations()
    }

    /// Nothing was stored: the question leaves the screen and its text goes back to an empty input.
    private func cancelled(localID: UUID) {
        tasks[localID] = nil
        guard let index = index(of: localID), let pending = conversations[index].pending else { return }
        conversations[index].pending = nil
        guard conversations[index].isUnstarted else {
            if conversations[index].draft.isEmpty { conversations[index].draft = pending.text }
            return
        }
        // The first question of a new conversation: it is a new conversation again, and only one is kept.
        if let other = conversations.first(where: { $0.isUnstarted && $0.id != localID })?.id {
            conversations.remove(at: index)
            if let otherIndex = self.index(of: other), conversations[otherIndex].draft.isEmpty {
                conversations[otherIndex].draft = pending.text
            }
            if selectedConversationID == localID { selectedConversationID = other }
            return
        }
        conversations[index].title = "새 대화"
        if conversations[index].draft.isEmpty { conversations[index].draft = pending.text }
    }

    private func failed(_ error: Error, localID: UUID, message override: String? = nil) async {
        tasks[localID] = nil
        if case MosemoAPIError.agentConversationNotFound = error {
            removeConversation(localID, notice: Self.deletedConversation)
            return
        }
        _ = handleAuthentication(error)
        guard let index = index(of: localID) else { return }
        var message: String
        var needsNewID = false
        switch error as? MosemoAPIError {
        case .timedOut?, .networkUnavailable?, .agentConversationBusy?, .agentStreamInterrupted?: message = Self.connectionFailure
        case .agentAnswerUnavailable?: message = Self.answerUnavailable
        case .agentUsageDenied?: message = "지금은 질문을 더 보낼 수 없습니다."
        case .agentQuestionConflict?:
            message = "질문을 보내지 못했습니다. 다시 시도해 주세요."
            needsNewID = true
        default: message = "질문을 보내지 못했습니다. 다시 시도해 주세요."
        }
        if let override { message = override }
        conversations[index].pending?.state = .failed(message)
        conversations[index].pending?.needsNewID = needsNewID
        conversations[index].pending?.steps = []
        conversations[index].pending?.canStop = false
        conversations[index].pending?.isStopping = false
        conversations[index].pending?.stopFailed = false
        conversations[index].pending?.heldResend = nil
    }

    // MARK: Helpers

    private func index(of id: UUID) -> Int? {
        conversations.firstIndex { $0.id == id }
    }

    private func handleAuthentication(_ error: Error) -> Bool {
        guard case MosemoAPIError.authenticationRequired = error else { return false }
        authenticationFailed()
        return true
    }
}
