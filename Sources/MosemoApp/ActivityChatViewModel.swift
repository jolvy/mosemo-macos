import Foundation
import Combine
import MosemoAPI

struct ChatAnsweredQuestion: Identifiable, Equatable {
    let id: UUID
    let text: String
    let answer: String
    /// Kept in memory only, like the answer.
    var evidence: [AgentEvidence] = []
}

extension ChatAnsweredQuestion {
    init(_ question: AgentQuestion) {
        self.init(id: question.id, text: question.text, answer: question.answerText, evidence: question.evidence)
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
        if pending.needsNewID { pending.id = UUID() }
        pending.needsNewID = false
        pending.state = .sending
        conversations[index].pending = pending
        notice = nil
        deliver(in: conversations[index].id)
    }

    private func deliver(in localID: UUID) {
        guard let pending = conversations.first(where: { $0.id == localID })?.pending else { return }
        let service = service
        let sleep = sleep
        tasks[localID] = Task { [weak self] in
            var connectionRetries = 0
            var busyRetries = 0
            while !Task.isCancelled {
                do {
                    let answered = try await service.askAgentQuestion(
                        id: pending.id, conversationID: pending.conversationID, text: pending.text)
                    await self?.answered(answered, localID: localID)
                    return
                } catch MosemoAPIError.timedOut, MosemoAPIError.networkUnavailable {
                    guard connectionRetries < 3 else { break }
                    connectionRetries += 1
                } catch MosemoAPIError.agentConversationBusy {
                    guard busyRetries < 50 else { break }
                    busyRetries += 1
                } catch {
                    await self?.failed(error, localID: localID)
                    return
                }
                await sleep(.seconds(2))
            }
            guard !Task.isCancelled else { return }
            await self?.failed(MosemoAPIError.timedOut, localID: localID)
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

    private func failed(_ error: Error, localID: UUID) async {
        tasks[localID] = nil
        if case MosemoAPIError.agentConversationNotFound = error {
            removeConversation(localID, notice: Self.deletedConversation)
            return
        }
        _ = handleAuthentication(error)
        guard let index = index(of: localID) else { return }
        let message: String
        var needsNewID = false
        switch error as? MosemoAPIError {
        case .timedOut?, .networkUnavailable?, .agentConversationBusy?: message = Self.connectionFailure
        case .agentAnswerUnavailable?: message = "지금은 답변을 만들 수 없습니다. 잠시 뒤 다시 시도해 주세요."
        case .agentUsageDenied?: message = "지금은 질문을 더 보낼 수 없습니다."
        case .agentQuestionConflict?:
            message = "질문을 보내지 못했습니다. 다시 시도해 주세요."
            needsNewID = true
        default: message = "질문을 보내지 못했습니다. 다시 시도해 주세요."
        }
        conversations[index].pending?.state = .failed(message)
        conversations[index].pending?.needsNewID = needsNewID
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
