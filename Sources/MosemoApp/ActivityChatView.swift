import AppKit
import SwiftUI

struct ActivityChatView: View {
    @ObservedObject var model: ActivityChatViewModel
    private let questions = ["요즘 뭐가 집중을 깨?", "이번 주 어디에 시간을 제일 많이 썼어?", "지난주보다 이탈이 늘었어?"]
    @State private var copiedQuestionID: UUID?
    private let chatContentWidth: CGFloat = 760
    private let chatHorizontalInset: CGFloat = 24

    var body: some View {
        HStack(spacing: 0) {
            conversationList
            Divider()
            chat
        }
        .task { await model.loadConversations() }
        .alert("대화 삭제", isPresented: Binding(
            get: { model.deletionCandidate != nil },
            set: { if !$0 { model.cancelDeletion() } }
        )) {
            Button("취소", role: .cancel) { model.cancelDeletion() }
                .keyboardShortcut(.defaultAction)
            Button("삭제", role: .destructive) { Task { await model.confirmDeletion() } }
        } message: {
            Text("이 대화를 삭제할까요? 되돌릴 수 없습니다.")
        }
        .alert("대화 삭제", isPresented: Binding(get: { model.deletionError != nil }, set: { if !$0 { model.deletionError = nil } })) {
            Button("확인", role: .cancel) { model.deletionError = nil }
        } message: {
            Text(model.deletionError ?? "")
        }
    }

    private var conversationList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text("대화 목록").font(.headline)
                Spacer()
                Button(action: model.newConversation) {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("새 대화")
                .help("새 대화")
                .accessibilityIdentifier("chat-new-conversation")
            }
            .padding(16)

            if model.listFailed {
                VStack(alignment: .leading, spacing: 6) {
                    Text("대화를 불러오지 못했습니다.").font(.caption).foregroundStyle(.secondary)
                    Button("다시 시도") { Task { await model.loadConversations() } }
                        .buttonStyle(.borderless).font(.caption)
                        .accessibilityIdentifier("chat-list-retry")
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.conversations) { conversation in
                        Button { model.selectConversation(conversation.id) } label: {
                            Text(conversation.title)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(model.selectedConversationID == conversation.id ? Color.mint.opacity(0.14) : .clear,
                                            in: RoundedRectangle(cornerRadius: 9))
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if conversation.serverID != nil {
                                Button("삭제", role: .destructive) { model.requestDeletion(of: conversation.id) }
                            }
                        }
                        .accessibilityIdentifier("chat-conversation-\(conversation.id)")
                    }
                }
                .padding(.horizontal, 14.5)
                .padding(.bottom, 16)
            }
        }
        .frame(width: 190)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var chat: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 25) {
                        if model.conversation.loadFailed {
                            HStack(spacing: 10) {
                                Text("대화를 불러오지 못했습니다.").foregroundStyle(.secondary)
                                Button("다시 시도", action: model.reloadSelectedConversation)
                                    .accessibilityIdentifier("chat-conversation-retry")
                            }
                        }
                        if model.conversation.isUnstarted { welcome }
                        ForEach(model.conversation.questions) { question in
                            VStack(alignment: .leading, spacing: 25) {
                                questionView(question.text)
                                answerView(question)
                            }
                            .id(question.id)
                        }
                        if let pending = model.conversation.pending {
                            questionView(pending.text).id(pending.id)
                            pendingAnswerView(pending)
                        }
                        Color.clear.frame(height: 1).id("chat-bottom")
                    }
                    .frame(maxWidth: chatContentWidth, alignment: .leading)
                    .padding(.horizontal, chatHorizontalInset)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: model.conversation.questions.count) { _, _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
                .onChange(of: model.conversation.pending?.id) { _, _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
                .onChange(of: model.conversation.pending?.answerText) { _, _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
                .onChange(of: model.conversation.pending?.steps.count) { _, _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
                .onChange(of: model.selectedConversationID) { _, _ in proxy.scrollTo("chat-bottom", anchor: .bottom) }
            }
            Divider()
            composer
        }
        .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(.mint)
            Text("오늘의 활동, 함께 돌아볼까요?").font(.title2.bold())
            Text("집중을 깨는 활동이나 시간을 쓴 곳을 물어보세요.")
                .foregroundStyle(.secondary)
            ForEach(questions, id: \.self) { question in
                Button(question) { model.send(question) }
                    .buttonStyle(.bordered)
                    .disabled(model.conversation.isAwaitingAnswer)
            }
        }
        .padding(.vertical, 40)
    }

    private func questionView(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("나").font(.caption.weight(.semibold)).foregroundStyle(.mint)
            Text(text)
                .textSelection(.enabled)
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(Color.mint.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        .padding(.leading, 30)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func answerView(_ question: ChatAnsweredQuestion) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mosemo").font(.caption.weight(.semibold)).foregroundStyle(.mint)
            Text(question.answer)
                .textSelection(.enabled)
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
            if question.stopped {
                Text("중단됨").font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("chat-answer-stopped")
            }
            Button(copiedQuestionID == question.id ? "복사됨" : "답변 복사", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                if NSPasteboard.general.setString(question.answer, forType: .string) { copiedQuestionID = question.id }
            }
            .buttonStyle(.borderless).font(.caption).foregroundStyle(.secondary)
            AnswerEvidenceList(evidence: question.evidence)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pendingAnswerView(_ pending: ChatPendingQuestion) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mosemo").font(.caption.weight(.semibold)).foregroundStyle(.mint)
            ForEach(pending.steps.indices, id: \.self) { index in
                Label(pending.steps[index], systemImage: "checkmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !pending.answerText.isEmpty {
                Text(pending.answerText)
                    .textSelection(.enabled)
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(pending.state == .sending ? .primary : .secondary)
            }
            switch pending.state {
            case .sending:
                if pending.answerText.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("생각 중…").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if pending.stopFailed {
                    Text(ActivityChatViewModel.stopFailure).font(.callout).foregroundStyle(.red)
                        .accessibilityIdentifier("chat-stop-failed")
                }
            case .failed(let message):
                VStack(alignment: .leading, spacing: 8) {
                    Text(message).font(.callout).foregroundStyle(.red)
                    Button("다시 보내기", systemImage: "arrow.clockwise", action: model.resend)
                        .accessibilityIdentifier("chat-resend")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var composer: some View {
        let conversationID = model.selectedConversationID
        return VStack(spacing: 8) {
            VStack(spacing: 8) {
                ZStack(alignment: .topLeading) {
                    if model.draft.isEmpty {
                        Text("활동에 대해 물어보세요…")
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 6)
                            .padding(.top, 8)
                            .allowsHitTesting(false)
                    }
                    ActivityChatInput(
                        text: Binding(
                            get: { model.draft(for: conversationID) },
                            set: { model.updateDraft($0, for: conversationID) }
                        ),
                        conversationID: conversationID,
                        onSend: { model.send() }
                    )
                    .disabled(model.conversation.isAwaitingAnswer)
                }
                HStack {
                    if let notice = model.notice {
                        Text(notice).font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("chat-notice")
                    }
                    Spacer()
                    if model.conversation.isAwaitingAnswer {
                        Button("중단", systemImage: "stop.fill", action: model.stop)
                            .buttonStyle(.bordered)
                            .disabled(model.conversation.pending?.isStoppable != true)
                            .accessibilityIdentifier("chat-stop")
                    } else {
                        Button("보내기", systemImage: "arrow.up") { model.send() }
                            .buttonStyle(.borderedProminent).tint(.mint)
                            .disabled(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("chat-send")
                    }
                }
            }
            .padding(12)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.secondary.opacity(0.4)))
            Text("Enter 전송 · Shift+Enter 줄바꿈")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: chatContentWidth)
        .padding(.horizontal, chatHorizontalInset)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
    }
}
