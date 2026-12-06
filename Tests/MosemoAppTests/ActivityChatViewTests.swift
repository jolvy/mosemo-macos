import AppKit
import MosemoAPI
import SwiftUI
import XCTest
@testable import MosemoApp

@MainActor
final class ActivityChatViewTests: XCTestCase {
    private let connectionFailure = "답변을 받지 못했습니다. 연결을 확인하고 다시 시도해 주세요."

    private func makeModel(_ server: FakeAgentServer, authenticationFailed: @escaping @MainActor () -> Void = {}) -> ActivityChatViewModel {
        ActivityChatViewModel(service: server, authenticationFailed: authenticationFailed, sleep: { _ in })
    }

    // AC-1
    func testFirstQuestionSendsNullAndFollowUpUsesServerConversation() async {
        let server = FakeAgentServer()
        let model = makeModel(server)
        model.draft = "요즘 뭐가 집중을 깨?"
        model.send()
        XCTAssertEqual(model.conversation.pending?.text, "요즘 뭐가 집중을 깨?")
        XCTAssertTrue(model.conversation.isAwaitingAnswer)
        XCTAssertEqual(model.draft, "")
        await waitUntil { model.conversation.pending == nil }

        let asks = await server.asks
        XCTAssertNil(asks[0].conversationID)
        let serverID = model.conversation.serverID
        XCTAssertNotNil(serverID)
        XCTAssertEqual(model.conversation.questions.map(\.answer), ["답변: 요즘 뭐가 집중을 깨?"])

        model.send("이번 주는?")
        await waitUntil { model.conversation.questions.count == 2 }
        let followUp = await server.asks[1]
        XCTAssertEqual(followUp.conversationID, serverID)
    }

    // AC-2
    func testTimeoutResendsSameRequestAndStopsAfterThreeRetries() async {
        let server = FakeAgentServer()
        await server.script([.failure(MosemoAPIError.timedOut)])
        let model = makeModel(server)
        model.send("질문")
        await waitUntil { model.conversation.pending == nil }
        let asks = await server.asks
        XCTAssertEqual(asks.count, 2)
        XCTAssertEqual(asks[0], asks[1])

        let failing = FakeAgentServer()
        await failing.always(MosemoAPIError.timedOut)
        let failingModel = makeModel(failing)
        failingModel.send("질문")
        await waitUntil { failingModel.conversation.pending?.state == .failed(connectionFailure) }
        let failingAsks = await failing.asks
        XCTAssertEqual(failingAsks.count, 4)
        XCTAssertEqual(Set(failingAsks.map(\.id)).count, 1)
    }

    // AC-3
    func testBusyRetriesAreCountedSeparatelyFromTimeouts() async {
        let busy = FakeAgentServer()
        await busy.script([.failure(MosemoAPIError.agentConversationBusy), .failure(MosemoAPIError.agentConversationBusy)])
        let busyModel = makeModel(busy)
        busyModel.send("질문")
        await waitUntil { busyModel.conversation.questions.count == 1 }
        let busyAsks = await busy.asks
        XCTAssertEqual(busyAsks.count, 3)

        let alwaysBusy = FakeAgentServer()
        await alwaysBusy.always(MosemoAPIError.agentConversationBusy)
        let alwaysBusyModel = makeModel(alwaysBusy)
        alwaysBusyModel.send("질문")
        await waitUntil { alwaysBusyModel.conversation.pending?.state == .failed(connectionFailure) }
        let alwaysBusyAsks = await alwaysBusy.asks
        XCTAssertEqual(alwaysBusyAsks.count, 51)

        let mixed = FakeAgentServer()
        await mixed.script([.failure(MosemoAPIError.timedOut), .failure(MosemoAPIError.agentConversationBusy),
                            .failure(MosemoAPIError.agentConversationBusy)])
        let mixedModel = makeModel(mixed)
        mixedModel.send("질문")
        await waitUntil { mixedModel.conversation.questions.count == 1 }
        let mixedAsks = await mixed.asks
        XCTAssertEqual(mixedAsks.count, 4)
    }

    func testRetryCountsDoNotResetEachOtherAndResendStartsOver() async {
        let server = FakeAgentServer()
        await server.script([.failure(MosemoAPIError.timedOut), .failure(MosemoAPIError.timedOut),
                             .failure(MosemoAPIError.timedOut), .failure(MosemoAPIError.agentConversationBusy)])
        let model = makeModel(server)
        model.send("질문")
        await waitUntil { model.conversation.questions.count == 1 }
        let asks = await server.asks
        XCTAssertEqual(asks.count, 5)

        let alternating = FakeAgentServer()
        let timeout = Result<Void, Error>.failure(MosemoAPIError.timedOut)
        let busy = Result<Void, Error>.failure(MosemoAPIError.agentConversationBusy)
        await alternating.script([timeout, busy, timeout, busy, timeout, busy, timeout, busy])
        let alternatingModel = makeModel(alternating)
        alternatingModel.send("질문")
        await waitUntil { alternatingModel.conversation.pending?.state == .failed(connectionFailure) }
        let alternatingAsks = await alternating.asks
        XCTAssertEqual(alternatingAsks.count, 7)

        await alternating.always(MosemoAPIError.timedOut)
        alternatingModel.resend()
        await waitUntil { (await alternating.asks).count == 11 && alternatingModel.conversation.pending?.state != .sending }
        let resentAsks = await alternating.asks
        XCTAssertEqual(resentAsks.count, 11)
        XCTAssertEqual(Set(resentAsks.map(\.id)).count, 1)
    }

    // AC-4
    func testAnswerUnavailableIsNotRetriedAndResendKeepsQuestionID() async {
        let server = FakeAgentServer()
        await server.script([.failure(MosemoAPIError.agentAnswerUnavailable)])
        let model = makeModel(server)
        model.send("질문")
        await waitUntil { model.conversation.pending?.state != .sending }
        let first = await server.asks
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(model.conversation.pending?.text, "질문")
        XCTAssertEqual(model.conversation.pending?.state, .failed("지금은 답변을 만들 수 없습니다. 잠시 뒤 다시 시도해 주세요."))
        XCTAssertFalse(model.conversation.isAwaitingAnswer)

        model.resend()
        await waitUntil { model.conversation.pending == nil }
        let asks = await server.asks
        XCTAssertEqual(asks.count, 2)
        XCTAssertEqual(asks[1], asks[0])
    }

    func testConflictResendUsesNewQuestionIDAndOtherErrorsShowMessages() async {
        let server = FakeAgentServer()
        await server.script([.failure(MosemoAPIError.agentQuestionConflict)])
        let model = makeModel(server)
        model.send("질문")
        await waitUntil { model.conversation.pending?.state == .failed("질문을 보내지 못했습니다. 다시 시도해 주세요.") }
        model.resend()
        await waitUntil { model.conversation.pending == nil }
        let asks = await server.asks
        XCTAssertNotEqual(asks[0].id, asks[1].id)
        XCTAssertEqual(asks[0].text, asks[1].text)

        await server.script([.failure(MosemoAPIError.agentUsageDenied)])
        model.send("또 질문")
        await waitUntil { model.conversation.pending?.state == .failed("지금은 질문을 더 보낼 수 없습니다.") }
        model.send("새 질문")
        XCTAssertEqual(model.conversation.pending?.text, "새 질문")
        await waitUntil { model.conversation.pending == nil }
        XCTAssertEqual(model.conversation.questions.map(\.text), ["질문", "새 질문"])
    }

    // AC-5
    func testAnswersStayInTheirConversationsAndPendingStateSurvivesReselection() async {
        let server = FakeAgentServer()
        let model = makeModel(server)
        let a = model.selectedConversationID
        model.send("A1")
        await waitUntil { model.conversation.pending == nil }
        await server.hold("A2")
        model.send("A2")
        model.send("A3")
        XCTAssertTrue(model.conversation.isAwaitingAnswer)
        await waitUntil { (await server.asks).count == 2 }
        var asks = await server.asks
        XCTAssertEqual(asks.map(\.text), ["A1", "A2"])

        model.newConversation()
        let b = model.selectedConversationID
        XCTAssertNotEqual(a, b)
        XCTAssertFalse(model.conversation.isAwaitingAnswer)
        model.send("B1")
        await waitUntil { model.conversations.first { $0.id == b }?.questions.count == 1 }

        let serverA = model.conversations.first { $0.id == a }!.serverID!
        await server.addServerQuestion("A0", to: serverA)
        model.selectConversation(a)
        await waitUntil { model.conversation.questions.count == 2 }
        XCTAssertEqual(model.conversation.questions.map(\.text), ["A0", "A1"])
        XCTAssertEqual(model.conversation.pending?.text, "A2")
        XCTAssertTrue(model.conversation.isAwaitingAnswer)

        await server.release("A2")
        await waitUntil { model.conversations.first { $0.id == a }?.questions.count == 3 }
        XCTAssertEqual(model.conversations.first { $0.id == a }?.questions.map(\.text), ["A0", "A1", "A2"])
        XCTAssertEqual(model.conversations.first { $0.id == b }?.questions.map(\.text), ["B1"])
        asks = await server.asks
        XCTAssertEqual(asks.map(\.text), ["A1", "A2", "B1"])

        await server.script([.failure(MosemoAPIError.agentAnswerUnavailable)])
        model.selectConversation(a)
        model.send("A3")
        await waitUntil { model.conversation.pending?.state != .sending && model.conversation.pending != nil }
        await server.addServerQuestion("A-1", to: serverA)
        model.selectConversation(b)
        model.selectConversation(a)
        await waitUntil { model.conversation.questions.count == 4 }
        XCTAssertEqual(model.conversation.questions.map(\.text), ["A-1", "A0", "A1", "A2"])
        XCTAssertEqual(model.conversation.pending?.text, "A3")
        XCTAssertEqual(model.conversation.pending?.state, .failed("지금은 답변을 만들 수 없습니다. 잠시 뒤 다시 시도해 주세요."))
    }

    // AC-6
    func testConversationListKeepsServerOrderAndOpensConversations() async {
        let server = FakeAgentServer()
        let first = UUID(), second = UUID()
        await server.seed(id: first, questions: ["첫째 질문"])
        await server.seed(id: second, questions: ["둘째 질문 1", "둘째 질문 2"])
        let model = makeModel(server)

        await model.loadConversations()
        XCTAssertEqual(model.conversations.map(\.serverID), [nil, first, second])
        XCTAssertEqual(model.conversations.map(\.title), ["새 대화", "첫째 질문", "둘째 질문 1"])

        model.selectConversation(model.conversations[0].id)
        model.selectConversation(second)
        await waitUntil { model.conversation.questions.count == 2 }
        // Only the server conversation was fetched; the unstarted one asked nothing.
        let gets = await server.getCount
        XCTAssertEqual(gets, 1)
        XCTAssertEqual(model.conversation.questions.map(\.text), ["둘째 질문 1", "둘째 질문 2"])

        await server.remove(first)
        model.selectConversation(first)
        await waitUntil { !model.conversations.contains { $0.serverID == first } }
        XCTAssertEqual(model.notice, "삭제된 대화입니다.")
        XCTAssertTrue(model.conversation.isUnstarted)

        await server.failList(true)
        await model.loadConversations()
        XCTAssertTrue(model.listFailed)
    }

    func testStaleListDoesNotDropConversationThatJustGotItsFirstAnswer() async {
        let server = FakeAgentServer()
        let model = makeModel(server)
        let local = model.selectedConversationID
        await server.holdNextList()
        let staleList = Task { await model.loadConversations() }
        await waitUntil { await server.isHoldingList }
        model.send("첫 질문")
        await waitUntil { model.conversation.pending == nil }
        await server.releaseList()
        await staleList.value
        XCTAssertEqual(model.selectedConversationID, local)
        XCTAssertEqual(model.conversation.questions.map(\.text), ["첫 질문"])
        XCTAssertEqual(model.conversations.filter { $0.serverID != nil }.count, 1)
    }

    func testLostFirstAnswerDoesNotDuplicateServerConversation() async {
        let server = FakeAgentServer()
        let gate = SleepGate()
        let model = ActivityChatViewModel(service: server, sleep: { _ in await gate.wait() })
        let local = model.selectedConversationID
        await server.dropNextAnswer()
        model.send("첫 질문")
        await waitUntil { await gate.isWaiting }
        await model.loadConversations()
        XCTAssertEqual(model.conversations.filter { $0.serverID != nil }.count, 1)
        await gate.open()
        await waitUntil { model.conversations.first { $0.id == local }?.pending == nil }
        let asks = await server.asks
        XCTAssertEqual(asks.count, 2)
        XCTAssertNil(asks[1].conversationID)
        XCTAssertEqual(model.conversations.filter { $0.serverID != nil }.count, 1)
        XCTAssertEqual(model.conversation.questions.map(\.text), ["첫 질문"])
        XCTAssertEqual(model.conversation.serverID, model.conversations.first { $0.serverID != nil }?.serverID)
    }

    func testFollowUpInListedCopyOfLostConversationSurvivesMerge() async {
        let server = FakeAgentServer()
        let gate = SleepGate()
        let model = ActivityChatViewModel(service: server, sleep: { _ in await gate.wait() })
        let local = model.selectedConversationID
        await server.dropNextAnswer()
        model.send("첫 질문")
        await waitUntil { await gate.isWaiting }
        await model.loadConversations()
        let listed = model.conversations.first { $0.serverID != nil }!.id
        model.selectConversation(listed)
        await waitUntil { model.conversation.questions.count == 1 }
        await server.hold("이어서")
        model.send("이어서")
        await waitUntil { (await server.asks).count == 2 }

        await gate.open()
        await waitUntil { !model.conversations.contains { $0.id == local } }
        XCTAssertEqual(model.selectedConversationID, listed)
        XCTAssertEqual(model.conversation.pending?.text, "이어서")
        XCTAssertTrue(model.conversation.isAwaitingAnswer)

        await server.release("이어서")
        await waitUntil { model.conversation.pending == nil }
        XCTAssertEqual(model.conversation.questions.map(\.text), ["첫 질문", "이어서"])
        XCTAssertEqual(model.conversations.filter { $0.serverID != nil }.count, 1)
    }

    func testLengthNoticeClearsWhenDraftChanges() {
        let model = makeModel(FakeAgentServer())
        model.draft = String(repeating: "가", count: 2_001)
        model.send()
        XCTAssertEqual(model.notice, "질문은 2,000자까지 보낼 수 있습니다.")
        model.draft = String(repeating: "가", count: 2_000)
        XCTAssertNil(model.notice)
    }

    // AC-7
    func testDeletionRunsOnlyAfterConfirmation() async {
        let server = FakeAgentServer()
        let kept = UUID(), deleted = UUID(), gone = UUID()
        await server.seed(id: kept, questions: ["유지"])
        await server.seed(id: deleted, questions: ["삭제"])
        await server.seed(id: gone, questions: ["이미 삭제"])
        let model = makeModel(server)
        await model.loadConversations()

        model.requestDeletion(of: deleted)
        var deletes = await server.deletes
        XCTAssertEqual(deletes, [])
        await model.confirmDeletion()
        XCTAssertFalse(model.conversations.contains { $0.serverID == deleted })

        await server.remove(gone)
        model.requestDeletion(of: gone)
        await model.confirmDeletion()
        XCTAssertFalse(model.conversations.contains { $0.serverID == gone })

        await server.deleteError(MosemoAPIError.agentConversationBusy)
        model.requestDeletion(of: kept)
        await model.confirmDeletion()
        XCTAssertTrue(model.conversations.contains { $0.serverID == kept })
        XCTAssertEqual(model.deletionError, "답변을 만드는 중에는 삭제할 수 없습니다.")

        await server.deleteError(MosemoAPIError.serverError(statusCode: 500))
        model.requestDeletion(of: kept)
        model.cancelDeletion()
        await model.confirmDeletion()
        deletes = await server.deletes
        XCTAssertEqual(deletes, [deleted, gone, kept])
        model.requestDeletion(of: kept)
        await model.confirmDeletion()
        XCTAssertEqual(model.deletionError, "대화를 삭제하지 못했습니다. 다시 시도해 주세요.")
        XCTAssertTrue(model.conversations.contains { $0.serverID == kept })
    }

    // AC-8
    func testQuestionToDeletedConversationReturnsToNewConversation() async {
        let server = FakeAgentServer()
        let id = UUID()
        await server.seed(id: id, questions: ["예전 질문"])
        let model = makeModel(server)
        await model.loadConversations()
        model.selectConversation(id)
        await waitUntil { model.conversation.questions.count == 1 }
        await server.remove(id)
        model.send("이어서")
        await waitUntil { !model.conversations.contains { $0.serverID == id } }
        XCTAssertTrue(model.conversation.isUnstarted)
        XCTAssertEqual(model.notice, "삭제된 대화입니다.")
    }

    // AC-9
    func testUnauthorizedAgentRequestsSignOutOnce() async {
        for operation in ["list", "ask", "get", "delete"] {
            let server = FakeAgentServer()
            let id = UUID()
            await server.seed(id: id, questions: ["질문"])
            var failures = 0
            let model = makeModel(server) { failures += 1 }
            await model.loadConversations()
            await server.unauthorized(operation)
            switch operation {
            case "list": await model.loadConversations()
            case "ask":
                model.send("질문")
                await waitUntil { model.conversation.pending?.state != .sending }
            case "get":
                model.selectConversation(id)
                await waitUntil { failures > 0 }
            default:
                model.requestDeletion(of: id)
                await model.confirmDeletion()
            }
            await Task.yield()
            XCTAssertEqual(failures, 1, operation)
        }
    }

    // AC-13
    func testEmptyAndTooLongQuestionsAreNotSent() async {
        let server = FakeAgentServer()
        let model = makeModel(server)
        model.draft = "   \n  "
        model.send()
        model.draft = String(repeating: "가", count: 2_001)
        model.send()
        XCTAssertEqual(model.notice, "질문은 2,000자까지 보낼 수 있습니다.")
        XCTAssertNil(model.conversation.pending)
        let asks = await server.asks
        XCTAssertEqual(asks.count, 0)
        model.draft = String(repeating: "가", count: 2_000)
        model.send()
        await waitUntil { model.conversation.pending == nil }
        XCTAssertNil(model.notice)
    }

    func testRepeatedNewConversationReusesUnstartedConversation() {
        let model = makeModel(FakeAgentServer())
        let first = model.selectedConversationID
        model.draft = "아직 보내지 않은 질문"
        model.newConversation()
        model.newConversation()
        XCTAssertEqual(model.conversations.count, 1)
        XCTAssertEqual(model.selectedConversationID, first)
        XCTAssertEqual(model.draft, "아직 보내지 않은 질문")
    }

    func testDraftsBelongToTheirConversations() async {
        let model = makeModel(FakeAgentServer())
        let started = model.selectedConversationID
        model.send("오늘 어떤 일을 했어?")
        await waitUntil { model.conversation.pending == nil }
        model.draft = "작성 중인 질문\n두 번째 줄"
        model.newConversation()
        let unstarted = model.selectedConversationID
        XCTAssertNotEqual(unstarted, started)
        XCTAssertEqual(model.draft, "")
        model.draft = "이어 작성할 질문"
        model.selectConversation(started)
        XCTAssertEqual(model.draft, "작성 중인 질문\n두 번째 줄")
        model.newConversation()
        XCTAssertEqual(model.conversations.count, 2)
        XCTAssertEqual(model.selectedConversationID, unstarted)
        XCTAssertEqual(model.draft, "이어 작성할 질문")
    }

    func testReturnCommitsMarkedTextAndShiftReturnInsertsNewlineBeforeSending() {
        _ = NSApplication.shared
        let editor = ActivityChatInput.ChatTextView()
        editor.isRichText = false
        var sends = 0
        editor.onSend = { sends += 1 }
        editor.setMarkedText("한", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        editor.keyDown(with: returnEvent())
        XCTAssertEqual(sends, 0)
        editor.unmarkText()
        editor.string = "오전 활동"
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.keyDown(with: returnEvent(modifiers: .shift))
        XCTAssertEqual(sends, 0)
        XCTAssertTrue(editor.string.contains("\n"))
        editor.keyDown(with: returnEvent())
        XCTAssertEqual(sends, 1)
    }

    func testSwitchingConversationCommitsMarkedTextToOriginalDraft() async {
        _ = NSApplication.shared
        let model = ActivityChatViewModel(service: FakeAgentServer(), sleep: { _ in })
        let first = model.selectedConversationID
        model.send("첫 질문")
        await waitUntil { model.conversation.pending == nil }
        model.draft = "원래 초안 "
        model.newConversation()
        let second = model.selectedConversationID
        model.draft = "다른 대화 초안"
        model.selectConversation(first)

        let host = NSHostingView(rootView: ActivityChatView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        _ = host.fittingSize
        func findEditor(_ view: NSView) -> ActivityChatInput.ChatTextView? {
            if let editor = view as? ActivityChatInput.ChatTextView { return editor }
            return view.subviews.lazy.compactMap { findEditor($0) }.first
        }
        guard let editor = findEditor(host) else { return XCTFail("Native input was not mounted") }
        window.makeFirstResponder(editor)
        await waitUntil { editor.string == "원래 초안 " }
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.setMarkedText("한", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.didChangeText()
        XCTAssertTrue(editor.hasMarkedText())
        let composedDraft = editor.string

        model.selectConversation(second)
        await waitUntil { editor.string == "다른 대화 초안" }
        XCTAssertFalse(editor.hasMarkedText())
        XCTAssertEqual(model.draft, "다른 대화 초안")
        XCTAssertEqual(model.draft(for: first), composedDraft)
        editor.insertText(" 유지", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        XCTAssertEqual(model.draft(for: first), composedDraft)
        XCTAssertEqual(model.draft, "다른 대화 초안 유지")

        model.selectConversation(first)
        await waitUntil { editor.string == composedDraft }
        XCTAssertEqual(model.draft(for: second), "다른 대화 초안 유지")
    }

    func testInputGrowsThroughTenVisibleLinesAndCapsAtEleven() {
        let one = inputHeight("질문")
        let ten = inputHeight(Array(repeating: "질문", count: 10).joined(separator: "\n"))
        let eleven = inputHeight(Array(repeating: "질문", count: 11).joined(separator: "\n"))
        XCTAssertGreaterThan(ten, one)
        XCTAssertEqual(eleven, ten, accuracy: 1)
        // AppKit's empty insertion line can have slightly different metrics from a glyph line.
        XCTAssertEqual(inputHeight(Array(repeating: "질문", count: 9).joined(separator: "\n") + "\n"), ten, accuracy: 3)
        XCTAssertEqual(inputHeight(""), one, accuracy: 3)
    }

    func testInputHeightIncludesWrappedLinesAtCurrentWidth() {
        let text = String(repeating: "길게 작성한 질문 ", count: 10)
        XCTAssertGreaterThan(inputHeight(text, width: 180), inputHeight(text, width: 600))
    }

    func testShiftReturnKeepsScrollerDisabledUntilEleventhLine() {
        _ = NSApplication.shared
        var draft = "질문"
        let host = NSHostingView(rootView: ActivityChatInput(text: Binding(get: { draft }, set: { draft = $0 }), conversationID: UUID(), onSend: {}).frame(width: 300))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        _ = host.fittingSize
        func findScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { findScroll($0) }.first
        }
        guard let scroll = findScroll(host),
              let editor = scroll.documentView as? ActivityChatInput.ChatTextView else {
            return XCTFail("Native input was not mounted")
        }
        window.makeFirstResponder(editor)
        XCTAssertEqual(editor.string, "질문")
        XCTAssertFalse(scroll.hasVerticalScroller)
        for line in 2...11 {
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            editor.keyDown(with: returnEvent(modifiers: .shift))
            XCTAssertEqual(editor.string.components(separatedBy: "\n").count, line)
            // Check before SwiftUI has a chance to resize the viewport.
            XCTAssertEqual(scroll.hasVerticalScroller, line > 10, "Line \(line)")
        }
    }

    // MARK: - Streaming and stop (Issue #71)

    private func startManualStream(_ server: FakeAgentServer, _ model: ActivityChatViewModel, _ text: String = "질문",
                                   streams: Int = 1) async {
        model.send(text)
        await waitUntil { await server.openStreams == streams }
    }

    private func accept(_ server: FakeAgentServer) async {
        let ask = await server.asks.last!
        await server.emit(.accepted(id: ask.id, conversationID: UUID(), askedAt: Date()))
    }

    /// Gives late events and responses a chance to arrive before checking they changed nothing.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(30))
    }

    private var usage: AgentEvidence {
        .usage(UsageEvidence(period: .init(from: "2026-11-30", to: "2026-11-30"), apps: [], targets: [], unknownAppUs: 0,
                             opaqueUs: 0, observedUs: 0, browserWithoutURLUs: 0))
    }

    // #67 AC-1
    func testStreamedTextAppendsAndDoneDecidesAnswerAndConversation() async {
        let server = FakeAgentServer()
        await server.respond([.manual])
        let model = makeModel(server)
        await startManualStream(server, model)
        XCTAssertEqual(model.conversation.pending?.answerText, "")
        await accept(server)
        await server.emit(.text("메신저 "))
        await waitUntil { model.conversation.pending?.answerText == "메신저 " }
        await server.emit(.text("알림이에요."))
        await waitUntil { model.conversation.pending?.answerText == "메신저 알림이에요." }
        XCTAssertNil(model.conversation.serverID)

        let stored = UUID()
        _ = await server.finish(answer: "저장된 답변", conversationID: stored)
        await waitUntil { model.conversation.pending == nil }
        XCTAssertEqual(model.conversation.questions.map(\.answer), ["저장된 답변"])
        XCTAssertEqual(model.conversation.serverID, stored)
    }

    // #67 AC-2
    func testTextRollbackClearsTextAndLaterTextStartsOver() async {
        let server = FakeAgentServer()
        await server.respond([.manual])
        let model = makeModel(server)
        await startManualStream(server, model)
        await accept(server)
        await server.emit(.text("가나"))
        await waitUntil { model.conversation.pending?.answerText == "가나" }
        await server.emit(.textRollback)
        await waitUntil { model.conversation.pending?.answerText == "" }
        XCTAssertTrue(model.conversation.isAwaitingAnswer)
        await server.emit(.text("다"))
        await waitUntil { model.conversation.pending?.answerText == "다" }
    }

    // #67 AC-3, AC-22
    func testLookupStepsStackKeepThroughRollbackAndClearAtTheEnd() async {
        let server = FakeAgentServer()
        await server.respond([.manual])
        let model = makeModel(server)
        await startManualStream(server, model)
        await accept(server)
        await server.emit(.evidence(usage))
        await server.emit(.text("가"))
        await server.emit(.textRollback)
        await server.emit(.evidence(.lapsePattern(lapsePattern())))
        await server.emit(.text("나"))
        await waitUntil { model.conversation.pending?.answerText == "나" }
        XCTAssertEqual(model.conversation.pending?.steps, ["앱·사이트 사용 시간을 확인했습니다", "이탈 패턴을 확인했습니다"])

        _ = await server.finish(answer: "답변")
        await waitUntil { model.conversation.pending == nil }
        XCTAssertEqual(model.conversation.questions.map(\.answer), ["답변"])
        XCTAssertEqual(ActivityChatViewModel.step(for: .lapseContext(.init(
            period: .init(from: "2026-11-30", to: "2026-11-30"), labelID: nil, entryTarget: nil, items: []))),
            "이탈 전후 상황을 확인했습니다")
        XCTAssertEqual(ActivityChatViewModel.step(for: .targetTransitions(.init(
            period: .init(from: "2026-11-30", to: "2026-11-30"), count: 1, shortDwellCount: 0))),
            "앱·사이트 사이 이동을 확인했습니다")
    }

    // #67 AC-18, AC-22
    func testAcceptedResendClearsTextAndSteps() async {
        let server = FakeAgentServer()
        await server.respond([.manual, .manual])
        let model = makeModel(server)
        await startManualStream(server, model)
        await accept(server)
        await server.emit(.evidence(usage))
        await server.emit(.text("가"))
        await waitUntil { model.conversation.pending?.answerText == "가" }
        await server.interrupt()
        await waitUntil { await server.openStreams == 2 }
        XCTAssertEqual(model.conversation.pending?.answerText, "가")
        XCTAssertEqual(model.conversation.pending?.steps.count, 1)

        await accept(server)
        await waitUntil { model.conversation.pending?.answerText == "" && model.conversation.pending?.steps == [] }
        await server.emit(.text("나"))
        await waitUntil { model.conversation.pending?.answerText == "나" }
        _ = await server.finish(answer: "답변")
        await waitUntil { model.conversation.pending == nil }
        let asks = await server.asks
        XCTAssertEqual(asks.count, 2)
        XCTAssertEqual(asks[0], asks[1])
    }

    // #67 AC-4
    func testErrorKeepsReceivedTextWithoutRetryAndResendClearsIt() async {
        let server = FakeAgentServer()
        await server.respond([.manual])
        let model = makeModel(server)
        await startManualStream(server, model)
        await accept(server)
        await server.emit(.evidence(usage))
        await server.emit(.text("가"))
        await waitUntil { model.conversation.pending?.answerText == "가" }
        await server.emit(.error(.agentAnswerUnavailable))
        await waitUntil { model.conversation.pending?.state == .failed("답변이 끊겼습니다") }
        XCTAssertEqual(model.conversation.pending?.answerText, "가")
        XCTAssertEqual(model.conversation.pending?.steps, [])
        await settle()
        var asks = await server.asks
        XCTAssertEqual(asks.count, 1)

        await server.respond([.manual])
        model.resend()
        XCTAssertEqual(model.conversation.pending?.answerText, "")
        await waitUntil { await server.openStreams == 2 }
        asks = await server.asks
        XCTAssertEqual(asks[1], asks[0])

        await server.emit(.error(.agentAnswerUnavailable))
        await waitUntil { model.conversation.pending?.state == .failed(ActivityChatViewModel.answerUnavailable) }
    }

    // #67 AC-5
    func testBrokenStreamKeepsTextAndResendsUntilTheStoredAnswer() async {
        let server = FakeAgentServer()
        let gate = SleepGate()
        await server.respond([.events([.text("가")], interrupted: true), .failure(MosemoAPIError.agentConversationBusy),
                              .failure(MosemoAPIError.agentConversationBusy), .storedAnswer])
        let model = ActivityChatViewModel(service: server, sleep: { _ in await gate.wait() })
        model.send("질문")
        await waitUntil { await gate.isWaiting }
        XCTAssertEqual(model.conversation.pending?.answerText, "가")
        XCTAssertTrue(model.conversation.isAwaitingAnswer)

        await gate.openAll()
        await waitUntil { model.conversation.pending == nil }
        let asks = await server.asks
        XCTAssertEqual(asks.count, 4)
        XCTAssertEqual(Set(asks.map(\.id)).count, 1)
        XCTAssertEqual(Set(asks.map(\.text)), ["질문"])
        XCTAssertNil(asks[3].conversationID)
        XCTAssertEqual(model.conversation.questions.map(\.answer), ["답변: 질문"])
    }

    // #67 AC-6 (timeouts and busy before the stream opens are covered above)
    func testBrokenStreamsUseTheConnectionRetryCount() async {
        let server = FakeAgentServer()
        let broken = FakeAgentServer.Response.events([], interrupted: true)
        await server.respond([.events([.text("가")], interrupted: true), broken, broken, broken])
        let model = makeModel(server)
        model.send("질문")
        await waitUntil { model.conversation.pending?.state == .failed(connectionFailure) }
        let asks = await server.asks
        XCTAssertEqual(asks.count, 4)
        XCTAssertEqual(model.conversation.pending?.answerText, "가")
    }

    // #67 AC-7
    func testStopIsAvailableAfterAcceptanceAndSendsOneRequest() async {
        let server = FakeAgentServer()
        await server.respond([.manual])
        let model = makeModel(server)
        await startManualStream(server, model)
        XCTAssertEqual(model.conversation.pending?.isStoppable, false)
        model.stop()
        await settle()
        var stops = await server.stops
        XCTAssertEqual(stops, [])

        await accept(server)
        await waitUntil { model.conversation.pending?.isStoppable == true }
        await server.holdStops()
        model.stop()
        model.stop()
        await waitUntil { await server.heldStops == 1 }
        XCTAssertEqual(model.conversation.pending?.isStoppable, false)
        XCTAssertTrue(model.conversation.isAwaitingAnswer)
        stops = await server.stops
        let asks = await server.asks
        XCTAssertEqual(stops, [asks[0].id])
        await server.releaseStop()
        await waitUntil { model.conversation.pending == nil }
    }

    // #67 AC-8
    func testStopAnswerEndsTheQuestionOnceAndMarksStopped() async {
        for stopped in [true, false] {
            let server = FakeAgentServer()
            await server.respond([.manual])
            await server.stopResponses([.answer(stopped: stopped)])
            let model = makeModel(server)
            await startManualStream(server, model)
            await accept(server)
            await server.emit(.text("가"))
            await waitUntil { model.conversation.pending?.isStoppable == true }
            model.stop()
            await waitUntil { model.conversation.pending == nil }
            XCTAssertEqual(model.conversation.questions.map(\.answer), ["중단 전 답변"])
            XCTAssertEqual(model.conversation.questions.map(\.stopped), [stopped])
            XCTAssertNotNil(model.conversation.serverID)

            _ = await server.finish(answer: "늦게 온 답변")
            await settle()
            XCTAssertEqual(model.conversation.questions.count, 1)
        }
    }

    // #67 AC-9
    func testNothingStoredReturnsTheQuestionToTheInput() async {
        let server = FakeAgentServer()
        await server.respond([.manual])
        let model = makeModel(server)
        await startManualStream(server, model, "첫 질문")
        await accept(server)
        await waitUntil { model.conversation.pending?.isStoppable == true }
        model.stop()
        await waitUntil { model.conversation.pending == nil }
        XCTAssertTrue(model.conversation.isUnstarted)
        XCTAssertEqual(model.conversation.title, "새 대화")
        XCTAssertEqual(model.draft, "첫 질문")
        XCTAssertEqual(model.conversations.count, 1)

        let id = UUID()
        await server.seed(id: id, questions: ["예전 질문"])
        await model.loadConversations()
        model.selectConversation(id)
        await waitUntil { model.conversation.questions.count == 1 }
        await server.respond([.manual])
        await startManualStream(server, model, "이어서", streams: 2)
        await accept(server)
        await waitUntil { model.conversation.pending?.isStoppable == true }
        model.draft = "작성 중"
        model.stop()
        await waitUntil { model.conversation.pending == nil }
        XCTAssertEqual(model.draft, "작성 중")
        XCTAssertEqual(model.conversation.questions.map(\.text), ["예전 질문"])

        // The stream's own `cancelled` ends the question the same way.
        model.draft = ""
        await server.respond([.manual])
        await startManualStream(server, model, "다시", streams: 3)
        let ask = await server.asks.last!
        await server.emit(.cancelled(id: ask.id))
        await waitUntil { model.conversation.pending == nil }
        XCTAssertEqual(model.draft, "다시")
        XCTAssertFalse(model.conversation.isAwaitingAnswer)

        // A new conversation's first question ended by `cancelled`, with a stop 204 coming afterwards.
        let fresh = FakeAgentServer()
        await fresh.respond([.manual])
        await fresh.holdStops()
        let freshModel = makeModel(fresh)
        await startManualStream(fresh, freshModel, "새 질문")
        await accept(fresh)
        await waitUntil { freshModel.conversation.pending?.isStoppable == true }
        freshModel.stop()
        await waitUntil { await fresh.heldStops == 1 }
        let freshAsk = await fresh.asks.last!
        await fresh.emit(.cancelled(id: freshAsk.id))
        await waitUntil { freshModel.conversation.pending == nil }
        XCTAssertTrue(freshModel.conversation.isUnstarted)
        XCTAssertEqual(freshModel.conversation.title, "새 대화")
        XCTAssertEqual(freshModel.draft, "새 질문")
        await fresh.releaseStop()
        await settle()
        XCTAssertTrue(freshModel.conversation.isUnstarted)
        XCTAssertEqual(freshModel.conversations.count, 1)
        XCTAssertEqual(freshModel.draft, "새 질문")
    }

    func testRunningOutOfRetriesWhileStoppingLeavesTheEndToTheStopResponse() async {
        for stopResult in [FakeAgentServer.StopResult.answer(stopped: true), .failure(MosemoAPIError.networkUnavailable)] {
            let server = FakeAgentServer()
            let broken = FakeAgentServer.Response.events([], interrupted: true)
            await server.respond([broken, broken, broken, .manual])
            await server.stopResponses([stopResult])
            await server.holdStops()
            let model = makeModel(server)
            await startManualStream(server, model)
            await accept(server)
            await waitUntil { model.conversation.pending?.isStoppable == true }
            model.stop()
            await waitUntil { await server.heldStops == 1 }
            await server.interrupt()
            await waitUntil { model.conversation.pending?.heldResend == .exhausted }
            XCTAssertTrue(model.conversation.isAwaitingAnswer)

            await server.releaseStop()
            if case .answer = stopResult {
                await waitUntil { model.conversation.pending == nil }
                XCTAssertEqual(model.conversation.questions.map(\.stopped), [true])
            } else {
                await waitUntil { model.conversation.pending?.state == .failed(connectionFailure) }
            }
            let asks = await server.asks
            XCTAssertEqual(asks.count, 4)
        }
    }

    // #67 AC-10
    func testStopWhileWaitingToResendHoldsTheResendAndResumesItWhenStopFails() async {
        let server = FakeAgentServer()
        let gate = SleepGate()
        await server.respond([.manual, .manual])
        await server.stopResponses([.failure(MosemoAPIError.networkUnavailable)])
        let model = ActivityChatViewModel(service: server, sleep: { _ in await gate.wait() })
        await startManualStream(server, model)
        await accept(server)
        await waitUntil { model.conversation.pending?.isStoppable == true }
        await server.interrupt()
        await waitUntil { await gate.isWaiting }
        XCTAssertEqual(model.conversation.pending?.isStoppable, true)

        await server.holdStops()
        model.stop()
        await waitUntil { await server.heldStops == 1 }
        await gate.open()
        await waitUntil { model.conversation.pending?.heldResend != nil }
        var asks = await server.asks
        XCTAssertEqual(asks.count, 1)

        await server.releaseStop()
        await waitUntil { model.conversation.pending?.stopFailed == true }
        XCTAssertEqual(model.conversation.pending?.isStoppable, true)
        await waitUntil { await server.openStreams == 2 }
        asks = await server.asks
        XCTAssertEqual(asks.count, 2)
        XCTAssertEqual(asks[0], asks[1])
    }

    // #67 AC-11
    func testReopenedStoppedAnswerIsMarked() async {
        let server = FakeAgentServer()
        let id = UUID()
        await server.seed(id: id, questions: ["멈춘 질문", "끝난 질문"], stopped: ["멈춘 질문"])
        let model = makeModel(server)
        await model.loadConversations()
        model.selectConversation(id)
        await waitUntil { model.conversation.questions.count == 2 }
        XCTAssertEqual(model.conversation.questions.map(\.stopped), [true, false])

        model.send("이어서")
        await waitUntil { model.conversation.questions.count == 3 }
        let asks = await server.asks
        XCTAssertEqual(asks.last?.conversationID, id)
    }

    // #67 AC-19
    func testOnlyTheFirstEndResultCounts() async {
        // `error` first, then the stop response 204.
        let errored = FakeAgentServer()
        await errored.respond([.manual])
        await errored.holdStops()
        let erroredModel = makeModel(errored)
        await startManualStream(errored, erroredModel)
        await accept(errored)
        await errored.emit(.text("가"))
        await waitUntil { erroredModel.conversation.pending?.answerText == "가" }
        erroredModel.stop()
        await waitUntil { await errored.heldStops == 1 }
        await errored.emit(.error(.agentAnswerUnavailable))
        await waitUntil { erroredModel.conversation.pending?.state == .failed("답변이 끊겼습니다") }
        await errored.releaseStop()
        await settle()
        XCTAssertEqual(erroredModel.conversation.pending?.state, .failed("답변이 끊겼습니다"))
        XCTAssertEqual(erroredModel.conversation.pending?.answerText, "가")

        // `done` first, then a failed stop request.
        let done = FakeAgentServer()
        await done.respond([.manual])
        await done.stopResponses([.failure(MosemoAPIError.networkUnavailable)])
        await done.holdStops()
        let doneModel = makeModel(done)
        await startManualStream(done, doneModel)
        await accept(done)
        await waitUntil { doneModel.conversation.pending?.isStoppable == true }
        doneModel.stop()
        await waitUntil { await done.heldStops == 1 }
        _ = await done.finish(answer: "답변")
        await waitUntil { doneModel.conversation.pending == nil }
        await done.releaseStop()
        await settle()
        XCTAssertEqual(doneModel.conversation.questions.map(\.answer), ["답변"])
        XCTAssertNil(doneModel.conversation.pending)
        let doneAsks = await done.asks
        XCTAssertEqual(doneAsks.count, 1)

        // The stop response 200 first, then the stream breaks.
        let stopped = FakeAgentServer()
        await stopped.respond([.manual])
        await stopped.stopResponses([.answer(stopped: true)])
        let stoppedModel = makeModel(stopped)
        await startManualStream(stopped, stoppedModel)
        await accept(stopped)
        await waitUntil { stoppedModel.conversation.pending?.isStoppable == true }
        stoppedModel.stop()
        await waitUntil { stoppedModel.conversation.pending == nil }
        await stopped.interrupt()
        await settle()
        let stoppedAsks = await stopped.asks
        XCTAssertEqual(stoppedAsks.count, 1)

        // A resend after `error` ignores the earlier attempt's stop response.
        let resent = FakeAgentServer()
        await resent.respond([.manual, .manual])
        await resent.holdStops()
        let resentModel = makeModel(resent)
        await startManualStream(resent, resentModel)
        await accept(resent)
        await waitUntil { resentModel.conversation.pending?.isStoppable == true }
        resentModel.stop()
        await waitUntil { await resent.heldStops == 1 }
        await resent.emit(.error(.agentAnswerUnavailable))
        await waitUntil { resentModel.conversation.pending?.state != .sending }
        resentModel.resend()
        await waitUntil { await resent.openStreams == 2 }
        await resent.releaseStop()
        await settle()
        XCTAssertEqual(resentModel.conversation.pending?.state, .sending)
        XCTAssertTrue(resentModel.conversation.isAwaitingAnswer)
    }

    // #67 AC-20
    func testBusyOnAResendMakesStopAvailable() async {
        let server = FakeAgentServer()
        let gate = SleepGate()
        await server.respond([.events([.text("가")], interrupted: true), .failure(MosemoAPIError.agentConversationBusy), .manual])
        let model = ActivityChatViewModel(service: server, sleep: { _ in await gate.wait() })
        model.send("질문")
        await waitUntil { await gate.isWaiting }
        XCTAssertEqual(model.conversation.pending?.isStoppable, false)
        await gate.open()
        await waitUntil { model.conversation.pending?.isStoppable == true }
    }

    func testBusyOnTheFirstRequestOfAResendMakesStopAvailable() async {
        let server = FakeAgentServer()
        let gate = SleepGate()
        await server.respond([.manual, .failure(MosemoAPIError.agentConversationBusy), .manual])
        let model = ActivityChatViewModel(service: server, sleep: { _ in await gate.wait() })
        await startManualStream(server, model)
        await server.emit(.error(.agentAnswerUnavailable))
        await waitUntil { model.conversation.pending?.state != .sending }
        model.resend()
        await waitUntil { await gate.isWaiting }
        XCTAssertEqual(model.conversation.pending?.isStoppable, true)
    }

    func testResendResumedAfterAFailedStopKeepsItsWait() async {
        let server = FakeAgentServer()
        let gate = SleepGate()
        await server.respond([.manual, .manual])
        await server.stopResponses([.failure(MosemoAPIError.networkUnavailable)])
        await server.holdStops()
        let model = ActivityChatViewModel(service: server, sleep: { _ in await gate.wait() })
        await startManualStream(server, model)
        await accept(server)
        await waitUntil { model.conversation.pending?.isStoppable == true }
        model.stop()
        await waitUntil { await server.heldStops == 1 }
        await server.interrupt()
        await waitUntil { await gate.isWaiting }
        XCTAssertNil(model.conversation.pending?.heldResend)

        await gate.open()
        await waitUntil { model.conversation.pending?.heldResend == .resend(.init(connection: 1, busy: 0)) }
        await server.releaseStop()
        await waitUntil { await server.openStreams == 2 }
        let waiting = await gate.isWaiting
        XCTAssertFalse(waiting)
    }

    // #67 AC-21
    func testCancelledFirstQuestionFoldsIntoTheExistingNewConversation() async {
        let server = FakeAgentServer()
        await server.respond([.manual])
        let model = makeModel(server)
        let first = model.selectedConversationID
        await startManualStream(server, model, "첫 질문")
        model.newConversation()
        let other = model.selectedConversationID
        XCTAssertNotEqual(first, other)
        model.selectConversation(first)

        let ask = await server.asks.last!
        await server.emit(.cancelled(id: ask.id))
        await waitUntil { !model.conversations.contains { $0.id == first } }
        XCTAssertEqual(model.selectedConversationID, other)
        XCTAssertEqual(model.conversations.map(\.id), [other])
        XCTAssertEqual(model.draft, "첫 질문")
    }

    func testUnauthorizedStopSignsOut() async {
        let server = FakeAgentServer()
        await server.respond([.manual])
        await server.unauthorized("stop")
        var failures = 0
        let model = makeModel(server) { failures += 1 }
        await startManualStream(server, model)
        await accept(server)
        await waitUntil { model.conversation.pending?.isStoppable == true }
        model.stop()
        await waitUntil { failures == 1 }
    }

    func testStreamingAnswerAndStoppedMarkRender() async {
        _ = NSApplication.shared
        let server = FakeAgentServer()
        let id = UUID()
        await server.seed(id: id, questions: ["멈춘 질문"], stopped: ["멈춘 질문"])
        await server.respond([.manual])
        let model = makeModel(server)
        await model.loadConversations()
        model.selectConversation(id)
        await waitUntil { model.conversation.questions.count == 1 }
        await startManualStream(server, model, "이어서")
        await accept(server)
        await server.emit(.evidence(usage))
        await server.emit(.text("흘러나오는 답변"))
        await waitUntil { model.conversation.pending?.answerText == "흘러나오는 답변" }
        let host = NSHostingView(rootView: ActivityChatView(model: model).frame(width: 1000, height: 600))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
    }

    // MARK: - Answer evidence (Issue #64)

    private func target(_ name: String) -> EvidenceTarget {
        EvidenceTarget(kind: .app, key: "app.\(name)", displayName: name)
    }

    private func lapsePattern(lapseCount: Int = 3, insufficient: Bool = false,
                              previousFocus: [EvidenceTargetCount] = []) -> LapsePatternEvidence {
        LapsePatternEvidence(
            period: .init(from: "2026-11-24", to: "2026-11-30"), labelID: nil, sessionCount: 2,
            composition: .init(analysisUs: 0, focusUs: 0, lapseUs: 5_400_000_000, unclassifiedUs: 0,
                               pendingUs: 59_999_999, opaqueUs: 0, unobservedUs: 0, lapseCount: lapseCount),
            entryTargets: [], distractions: [], previousFocusTargets: previousFocus, elapsedBinMinutes: 30,
            elapsedBins: [.init(fromMinutes: 0, toMinutes: 30, count: 0), .init(fromMinutes: 60, toMinutes: nil, count: 2)],
            returns: .init(returnedCount: 2, returnedLapseUs: 600_000_000, unreturnedCount: 1, unreturnedLapseUs: 0),
            insufficientEvidence: insufficient)
    }

    // AC-4
    func testEvidenceDurationFloorsToMinutes() {
        let cases: [(Int, String)] = [
            (0, "0분"), (59_999_999, "1분 미만"), (119_999_999, "1분"), (60_000_000, "1분"),
            (3_540_000_000, "59분"), (3_600_000_000, "1시간 0분"), (5_400_000_000, "1시간 30분"),
        ]
        for (microseconds, expected) in cases {
            XCTAssertEqual(EvidenceFormat.duration(microseconds), expected, "\(microseconds)")
        }
    }

    // AC-5
    func testEvidenceRankingKeepsFiveRowsAndSumsTheRest() {
        let seven = (1...7).map { EvidenceTargetCount(target: target("앱\($0)"), count: $0) }
        let rows = EvidenceRanking.targetCounts(seven)
        XCTAssertEqual(rows.map(\.name), ["앱1", "앱2", "앱3", "앱4", "앱5", "그 밖 2개"])
        XCTAssertEqual(rows.map(\.value), [1, 2, 3, 4, 5, 13])
        XCTAssertEqual(rows.map(\.isRemainder), [false, false, false, false, false, true])
        XCTAssertEqual(Set(rows.map(\.id)).count, 6)

        XCTAssertEqual(EvidenceRanking.targetCounts(Array(seven.prefix(5))).map(\.name), ["앱1", "앱2", "앱3", "앱4", "앱5"])
        XCTAssertEqual(EvidenceRanking.targetCounts(Array(seven.prefix(2))).map(\.value), [1, 2])

        let distractions = (1...7).map {
            LapsePatternEvidence.Distraction(target: $0 == 7 ? nil : target("앱\($0)"), entries: $0, lapseUs: $0 * 60_000_000)
        }
        let distractionRows = EvidenceRanking.distractions(distractions)
        XCTAssertEqual(distractionRows.count, 6)
        XCTAssertEqual(distractionRows[5].name, "그 밖 2개")
        XCTAssertEqual(distractionRows[5].value, 13)
        XCTAssertEqual(distractionRows[5].secondValue, 13 * 60_000_000)
        XCTAssertEqual(distractionRows[0].secondValue, 60_000_000)

        let card = LapsePatternCard(lapsePattern(previousFocus: [
            .init(target: target("Xcode"), count: 2), .init(target: nil, count: 1),
        ]))
        XCTAssertEqual(card.previousFocusTargets.map(\.name), ["Xcode", "직전 집중 없음·앱 미확인"])
        XCTAssertEqual(EvidenceRanking.targetCounts([.init(target: nil, count: 1)]).map(\.name), ["앱 미확인"])
    }

    // AC-6
    func testElapsedBinNames() {
        XCTAssertEqual(EvidenceFormat.elapsedBin(fromMinutes: 0, toMinutes: 10), "0–10분")
        XCTAssertEqual(EvidenceFormat.elapsedBin(fromMinutes: 60, toMinutes: nil), "60분 이후")
        let card = LapsePatternCard(lapsePattern())
        XCTAssertEqual(card.elapsedBins, [.init(label: "0–30분", count: 0), .init(label: "60분 이후", count: 2)])
    }

    // AC-7
    func testEvidenceCardDisplayModels() {
        let insufficient = LapsePatternCard(lapsePattern(insufficient: true))
        XCTAssertTrue(insufficient.insufficientEvidence)
        XCTAssertNil(insufficient.emptyMessage)
        XCTAssertEqual(insufficient.summary.map(\.value), ["2개", "3건", "1시간 30분", "1분 미만"])
        XCTAssertEqual(insufficient.returns, "복귀 2건 · 10분, 복귀하지 않음 1건 · 0분")
        XCTAssertFalse(LapsePatternCard(lapsePattern()).insufficientEvidence)
        XCTAssertEqual(LapsePatternCard(lapsePattern(lapseCount: 0)).emptyMessage, "이 기간에 집중 이탈이 없습니다.")

        let period = EvidencePeriod(from: "2026-11-30", to: "2026-12-01")
        let usage = UsageCard(UsageEvidence(period: period, apps: [], targets: [], unknownAppUs: 0, opaqueUs: 120_000_000,
                                            observedUs: 3_600_000_000, browserWithoutURLUs: 0))
        XCTAssertEqual(usage.observed, "1시간 0분")
        XCTAssertEqual(usage.extraLines, [.init(label: "내용을 가린 활동", value: "2분")])
        let allExtras = UsageCard(UsageEvidence(period: period, apps: [], targets: [], unknownAppUs: 1, opaqueUs: 0,
                                                observedUs: 0, browserWithoutURLUs: 60_000_000))
        XCTAssertEqual(allExtras.extraLines.map(\.label), ["앱 미확인", "사이트를 알 수 없는 브라우저 시간"])

        let segment = LapseContextEvidence.Segment(target: target("Safari"), host: "example.com", windowTitle: "창",
                                                   tabTitle: "탭", labelID: nil)
        let items = (0..<12).map {
            LapseContextEvidence.Item(focusSessionID: UUID(), startedAt: Date(timeIntervalSince1970: 1_796_000_523 + Double($0) * 60),
                                      previousFocus: $0 == 0 ? nil : segment,
                                      entry: .init(target: nil, host: nil, windowTitle: "창만", tabTitle: nil, labelID: nil))
        }
        let context = LapseContextCard(.init(period: period, labelID: nil, entryTarget: nil, items: items),
                                       timeZone: TimeZone(identifier: "Asia/Seoul")!)
        XCTAssertTrue(context.hasMore)
        XCTAssertEqual(context.visibleRows(expanded: false).count, 10)
        XCTAssertEqual(context.visibleRows(expanded: true).count, 12)
        XCTAssertEqual(context.rows[0].startedAt, "11월 30일 10:02")
        XCTAssertEqual(context.rows[0].previousFocus, .init(title: "직전 집중 없음", detail: nil))
        XCTAssertEqual(context.rows[1].previousFocus, .init(title: "Safari", detail: "example.com · 탭"))
        XCTAssertEqual(context.rows[0].entry, .init(title: "앱 미확인", detail: "창만"))
        XCTAssertNil(context.emptyMessage)
        let empty = LapseContextCard(.init(period: period, labelID: nil, entryTarget: nil, items: []))
        XCTAssertEqual(empty.emptyMessage, "해당하는 이탈이 없습니다.")
        XCTAssertFalse(empty.hasMore)

        let cards = EvidenceCard.cards(from: [
            .targetTransitions(.init(period: period, count: 9, shortDwellCount: 4)), .lapsePattern(lapsePattern()),
        ])
        XCTAssertEqual(cards.map(\.title), ["전환", "이탈 패턴"])
        XCTAssertEqual(cards[0].period, "2026-11-30 ~ 2026-12-01")
        XCTAssertEqual(cards[0].content, .transitions([.init(label: "전환", value: "9회"),
                                                       .init(label: "5초 미만 머문 뒤 전환", value: "4회")]))
        XCTAssertTrue(EvidenceCard.cards(from: []).isEmpty)
    }

    // AC-8
    func testEvidenceIsAttachedToAnsweredAndReloadedQuestions() async {
        let server = FakeAgentServer()
        let evidence: [AgentEvidence] = [
            .targetTransitions(.init(period: .init(from: "2026-11-30", to: "2026-11-30"), count: 3, shortDwellCount: 1)),
            .lapsePattern(lapsePattern(insufficient: true)),
        ]
        await server.answerEvidence(evidence)
        let id = UUID()
        await server.seed(id: id, questions: ["예전 질문", "둘째 질문"])
        let model = makeModel(server)
        await model.loadConversations()
        model.selectConversation(id)
        await waitUntil { model.conversation.questions.count == 2 }
        XCTAssertEqual(model.conversation.questions.map(\.evidence), [evidence, evidence])

        model.send("새 질문")
        await waitUntil { model.conversation.questions.count == 3 }
        XCTAssertEqual(model.conversation.questions.last?.evidence, evidence)
    }

    func testEvidenceCardsRenderUnderAnswer() {
        _ = NSApplication.shared
        let period = EvidencePeriod(from: "2026-11-30", to: "2026-11-30")
        let segment = LapseContextEvidence.Segment(target: nil, host: nil, windowTitle: nil, tabTitle: nil, labelID: nil)
        let evidence: [AgentEvidence] = [
            .lapsePattern(lapsePattern(insufficient: true)),
            .lapsePattern(lapsePattern(lapseCount: 0)),
            .lapseContext(.init(period: period, labelID: nil, entryTarget: nil, items: (0..<12).map { _ in
                .init(focusSessionID: UUID(), startedAt: Date(), previousFocus: nil, entry: segment)
            })),
            .usage(.init(period: period, apps: [.init(bundleID: "a", displayName: "A", durationUs: 1)],
                         targets: [.init(target: target("A"), durationUs: 1)], unknownAppUs: 1, opaqueUs: 0,
                         observedUs: 2, browserWithoutURLUs: 0)),
            .targetTransitions(.init(period: period, count: 1, shortDwellCount: 0)),
        ]
        let host = NSHostingView(rootView: AnswerEvidenceList(evidence: evidence).frame(width: 700))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 300)
        let none = NSHostingView(rootView: AnswerEvidenceList(evidence: []).frame(width: 700))
        none.layoutSubtreeIfNeeded()
        XCTAssertEqual(none.fittingSize.height, 0, accuracy: 1)
    }

    private func inputHeight(_ text: String, width: CGFloat = 300) -> CGFloat {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ActivityChatInput(text: .constant(text), conversationID: UUID(), onSend: {}).frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    private func returnEvent(modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                         windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                         isARepeat: false, keyCode: 36)!
    }

    private func waitUntil(_ predicate: () async -> Bool) async {
        for _ in 0..<400 {
            if await predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for the condition")
    }
}

/// An in-memory agent server. Unscripted questions are answered and stored like the real server does.
private actor FakeAgentServer: ActivityAgentServing {
    struct Ask: Equatable, Sendable {
        let id: UUID
        let conversationID: UUID?
        let text: String
    }

    private(set) var asks: [Ask] = []
    private(set) var getCount = 0
    private(set) var deletes: [UUID] = []
    private var conversations: [(id: UUID, questions: [AgentQuestion])] = []
    private var alwaysFailing: Error?
    private var held: [String: CheckedContinuation<Void, Never>] = [:]
    private var holding: Set<String> = []
    private var listFails = false
    private var nextDeleteError: Error?
    private var unauthorizedOperation: String?
    private var listHold: CheckedContinuation<Void, Never>?
    private var holdsNextList = false
    private var dropsNextAnswer = false
    private var evidence: [AgentEvidence] = []
    private var responses: [Response] = []
    private var manualStreams: [AsyncThrowingStream<AgentQuestionEvent, any Error>.Continuation] = []
    private(set) var stops: [UUID] = []
    private var stopResults: [StopResult] = []
    private var holdsStops = false
    private var stopHolds: [CheckedContinuation<Void, Never>] = []

    enum Response {
        case failure(Error)
        /// These events, then the end of the stream; `interrupted` breaks it instead of finishing it.
        case events([AgentQuestionEvent], interrupted: Bool)
        /// A stream the test drives with `emit`, `finish` and `interrupt`.
        case manual
        /// The answer was stored meanwhile: `done` only.
        case storedAnswer
    }

    enum StopResult {
        case answer(stopped: Bool)
        case nothing
        case failure(Error)
    }

    func script(_ results: [Result<Void, Error>]) {
        responses = results.compactMap { if case .failure(let error) = $0 { .failure(error) } else { nil } }
    }
    func respond(_ responses: [Response]) { self.responses = responses }
    func stopResponses(_ results: [StopResult]) { stopResults = results }
    func holdStops() { holdsStops = true }
    var heldStops: Int { stopHolds.count }
    func releaseStop() {
        holdsStops = false
        stopHolds.forEach { $0.resume() }
        stopHolds = []
    }
    func always(_ error: Error) { alwaysFailing = error }
    func hold(_ text: String) { holding.insert(text) }
    func release(_ text: String) {
        holding.remove(text)
        held.removeValue(forKey: text)?.resume()
    }
    func failList(_ fails: Bool) { listFails = fails }
    func deleteError(_ error: Error) { nextDeleteError = error }
    func unauthorized(_ operation: String) { unauthorizedOperation = operation }
    func remove(_ id: UUID) { conversations.removeAll { $0.id == id } }
    func holdNextList() { holdsNextList = true }
    func releaseList() { listHold?.resume(); listHold = nil }
    var isHoldingList: Bool { listHold != nil }
    /// Stores the next answer but reports a timeout, like a response lost on the way back.
    func dropNextAnswer() { dropsNextAnswer = true }
    /// Evidence for questions seeded or answered after this call.
    func answerEvidence(_ evidence: [AgentEvidence]) { self.evidence = evidence }
    func addServerQuestion(_ text: String, to id: UUID) {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[index].questions.insert(
            AgentQuestion(id: UUID(), conversationID: id, text: text, askedAt: Date(), answerText: "답변: \(text)"), at: 0)
    }

    func seed(id: UUID, questions: [String], stopped: Set<String> = []) {
        conversations.append((id, questions.map {
            AgentQuestion(id: UUID(), conversationID: id, text: $0, askedAt: Date(), answerText: "답변: \($0)", evidence: evidence,
                          stopped: stopped.contains($0))
        }))
    }

    func streamAgentQuestion(id: UUID, conversationID: UUID?, text: String) async throws
        -> AsyncThrowingStream<AgentQuestionEvent, any Error> {
        asks.append(Ask(id: id, conversationID: conversationID, text: text))
        if unauthorizedOperation == "ask" { throw MosemoAPIError.authenticationRequired }
        if let alwaysFailing { throw alwaysFailing }
        if !responses.isEmpty {
            switch responses.removeFirst() {
            case .failure(let error): throw error
            case .events(let events, let interrupted): return Self.stream(events, interrupted: interrupted)
            case .manual:
                let (stream, continuation) = AsyncThrowingStream<AgentQuestionEvent, any Error>.makeStream()
                manualStreams.append(continuation)
                return stream
            case .storedAnswer:
                return Self.stream([.done(store(id: id, conversationID: conversationID, text: text))], interrupted: false)
            }
        }
        if holding.contains(text) { await withCheckedContinuation { held[text] = $0 } }
        // The server returns only the stored answer when the same question id is sent again.
        if let stored = storedQuestion(id) { return Self.stream([.done(stored)], interrupted: false) }
        guard conversationID == nil || conversations.contains(where: { $0.id == conversationID }) else {
            throw MosemoAPIError.agentConversationNotFound
        }
        let question = store(id: id, conversationID: conversationID, text: text)
        if dropsNextAnswer {
            dropsNextAnswer = false
            throw MosemoAPIError.timedOut
        }
        return Self.stream([.accepted(id: id, conversationID: question.conversationID, askedAt: question.askedAt),
                            .text(question.answerText), .done(question)], interrupted: false)
    }

    func stopAgentQuestion(id: UUID) async throws -> AgentQuestion? {
        stops.append(id)
        if unauthorizedOperation == "stop" { throw MosemoAPIError.authenticationRequired }
        if holdsStops { await withCheckedContinuation { stopHolds.append($0) } }
        switch stopResults.isEmpty ? .nothing : stopResults.removeFirst() {
        case .nothing: return nil
        case .failure(let error): throw error
        case .answer(let stopped):
            let ask = asks.last { $0.id == id }!
            return store(id: id, conversationID: ask.conversationID, text: ask.text, answer: "중단 전 답변", stopped: stopped)
        }
    }

    private static func stream(_ events: [AgentQuestionEvent], interrupted: Bool) -> AsyncThrowingStream<AgentQuestionEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<AgentQuestionEvent, any Error>.makeStream()
        events.forEach { continuation.yield($0) }
        continuation.finish(throwing: interrupted ? MosemoAPIError.agentStreamInterrupted : nil)
        return stream
    }

    private func storedQuestion(_ id: UUID) -> AgentQuestion? {
        conversations.lazy.flatMap(\.questions).first { $0.id == id }
    }

    /// Stores an answer like the server does, moving its conversation to the top.
    @discardableResult
    private func store(id: UUID, conversationID: UUID?, text: String, answer: String? = nil, stopped: Bool = false) -> AgentQuestion {
        if let stored = storedQuestion(id) { return stored }
        let target = conversationID ?? UUID()
        let question = AgentQuestion(id: id, conversationID: target, text: text, askedAt: Date(),
                                     answerText: answer ?? "답변: \(text)", evidence: evidence, stopped: stopped)
        if let index = conversations.firstIndex(where: { $0.id == target }) {
            conversations[index].questions.append(question)
            conversations.insert(conversations.remove(at: index), at: 0)
        } else {
            conversations.insert((target, [question]), at: 0)
        }
        return question
    }

    // MARK: Manual streams

    var openStreams: Int { manualStreams.count }

    /// Sends an event on the latest manual stream.
    func emit(_ event: AgentQuestionEvent) {
        manualStreams.last?.yield(event)
    }

    /// Ends the latest manual stream with a stored answer, kept in `conversationID`.
    func finish(answer: String, conversationID: UUID? = nil) -> AgentQuestion {
        let ask = asks.last!
        let question = store(id: ask.id, conversationID: conversationID ?? ask.conversationID, text: ask.text, answer: answer)
        manualStreams.last?.yield(.done(question))
        manualStreams.last?.finish()
        return question
    }

    /// Breaks the latest manual stream without an end event.
    func interrupt() {
        manualStreams.last?.finish(throwing: MosemoAPIError.agentStreamInterrupted)
    }

    func listAgentConversations() async throws -> [AgentConversationSummary] {
        if unauthorizedOperation == "list" { throw MosemoAPIError.authenticationRequired }
        if listFails { throw MosemoAPIError.serverError(statusCode: 500) }
        let snapshot = conversations
        if holdsNextList {
            holdsNextList = false
            await withCheckedContinuation { listHold = $0 }
        }
        return snapshot.map {
            AgentConversationSummary(id: $0.id, title: $0.questions.first?.text ?? "", createdAt: Date(), lastAskedAt: Date())
        }
    }

    func agentConversation(id: UUID) async throws -> AgentConversation {
        getCount += 1
        if unauthorizedOperation == "get" { throw MosemoAPIError.authenticationRequired }
        guard let conversation = conversations.first(where: { $0.id == id }) else {
            throw MosemoAPIError.agentConversationNotFound
        }
        return AgentConversation(id: id, title: conversation.questions.first?.text ?? "", createdAt: Date(),
                                 questions: conversation.questions)
    }

    func deleteAgentConversation(id: UUID) async throws {
        deletes.append(id)
        if unauthorizedOperation == "delete" { throw MosemoAPIError.authenticationRequired }
        if let error = nextDeleteError { throw error }
        guard conversations.contains(where: { $0.id == id }) else { throw MosemoAPIError.agentConversationNotFound }
        remove(id)
    }
}

private actor SleepGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var passes = false
    var isWaiting: Bool { waiter != nil }
    func wait() async {
        guard !passes else { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func open() { waiter?.resume(); waiter = nil }
    /// Lets this and every later wait pass at once.
    func openAll() {
        passes = true
        open()
    }
}
