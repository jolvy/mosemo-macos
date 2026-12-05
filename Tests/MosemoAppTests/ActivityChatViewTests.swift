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
    private var scripted: [Result<Void, Error>] = []
    private var alwaysFailing: Error?
    private var held: [String: CheckedContinuation<Void, Never>] = [:]
    private var holding: Set<String> = []
    private var listFails = false
    private var nextDeleteError: Error?
    private var unauthorizedOperation: String?
    private var listHold: CheckedContinuation<Void, Never>?
    private var holdsNextList = false
    private var dropsNextAnswer = false

    func script(_ results: [Result<Void, Error>]) { scripted = results }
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
    func addServerQuestion(_ text: String, to id: UUID) {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[index].questions.insert(
            AgentQuestion(id: UUID(), conversationID: id, text: text, askedAt: Date(), answerText: "답변: \(text)"), at: 0)
    }

    func seed(id: UUID, questions: [String]) {
        conversations.append((id, questions.map {
            AgentQuestion(id: UUID(), conversationID: id, text: $0, askedAt: Date(), answerText: "답변: \($0)")
        }))
    }

    func askAgentQuestion(id: UUID, conversationID: UUID?, text: String) async throws -> AgentQuestion {
        asks.append(Ask(id: id, conversationID: conversationID, text: text))
        if unauthorizedOperation == "ask" { throw MosemoAPIError.authenticationRequired }
        if let alwaysFailing { throw alwaysFailing }
        if !scripted.isEmpty, case .failure(let error) = scripted.removeFirst() { throw error }
        if holding.contains(text) { await withCheckedContinuation { held[text] = $0 } }
        // The server returns the stored answer when the same question id is sent again.
        if let stored = conversations.lazy.flatMap(\.questions).first(where: { $0.id == id }) { return stored }
        let target = conversationID ?? UUID()
        guard conversationID == nil || conversations.contains(where: { $0.id == target }) else {
            throw MosemoAPIError.agentConversationNotFound
        }
        let question = AgentQuestion(id: id, conversationID: target, text: text, askedAt: Date(), answerText: "답변: \(text)")
        if let index = conversations.firstIndex(where: { $0.id == target }) {
            conversations[index].questions.append(question)
            conversations.insert(conversations.remove(at: index), at: 0)
        } else {
            conversations.insert((target, [question]), at: 0)
        }
        if dropsNextAnswer {
            dropsNextAnswer = false
            throw MosemoAPIError.timedOut
        }
        return question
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
    var isWaiting: Bool { waiter != nil }
    func wait() async { await withCheckedContinuation { waiter = $0 } }
    func open() { waiter?.resume(); waiter = nil }
}
