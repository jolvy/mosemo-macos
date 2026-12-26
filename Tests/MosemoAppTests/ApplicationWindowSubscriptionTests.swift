import ApplicationServices
import XCTest
@testable import MosemoApp

@MainActor
final class ApplicationWindowSubscriptionTests: XCTestCase {
    private let ax = FakeAccessibility()
    private let queue = DispatchQueue(label: "io.mosemo.tests.window-subscription")
    private var signals: [ApplicationWindowSignal] = []

    private let focus = kAXFocusedWindowChangedNotification
    private let title = kAXTitleChangedNotification

    func testRegistersFocusBeforeReadingTheWindowThenSignalsOnce() async {
        let subscription = subscribe()
        await flush()

        XCTAssertEqual(ax.calls, ["create", "add 500 \(focus)", "read 500", "add 1001 \(title)"])
        XCTAssertEqual(signals, [.titleChanged])
        subscription.cancel()
    }

    func testFocusChangeMovesTheTitleNotificationThenSignalsOnce() async {
        let subscription = subscribe()
        await flush()
        ax.calls = []
        signals = []

        ax.focusedWindow = AXUIElementCreateApplication(1002)
        ax.onNotification?(focus)
        await flush()

        XCTAssertEqual(ax.calls, ["remove 1001 \(title)", "read 500", "add 1002 \(title)"])
        XCTAssertEqual(signals, [.focusedWindowChanged, .titleChanged])

        signals = []
        ax.onNotification?(title)
        await flush()
        XCTAssertEqual(signals, [.titleChanged])
        subscription.cancel()
    }

    func testTitleRegistrationFailureKeepsFocusNotificationAndRetriesOnlyTheTitle() async {
        ax.failingNotifications = [title]
        let subscription = subscribe()
        await flush()
        XCTAssertTrue(signals.isEmpty)
        XCTAssertFalse(ax.calls.contains { $0.hasPrefix("remove") })

        ax.calls = []
        ax.failingNotifications = []
        subscription.registerMissingNotifications()
        await flush()

        XCTAssertEqual(ax.calls, ["read 500", "add 1001 \(title)"])
        XCTAssertEqual(signals, [.titleChanged])
        subscription.cancel()
    }

    func testLateFocusRegistrationMovesTheTitleNotificationToTheCurrentWindow() async {
        ax.failingNotifications = [focus]
        let subscription = subscribe()
        await flush()
        ax.calls = []
        signals = []

        ax.failingNotifications = []
        ax.focusedWindow = AXUIElementCreateApplication(1002)
        subscription.registerMissingNotifications()
        await flush()

        XCTAssertEqual(ax.calls, ["add 500 \(focus)", "read 500", "remove 1001 \(title)", "read 500", "add 1002 \(title)"])
        XCTAssertEqual(signals, [.titleChanged])
        subscription.cancel()
    }

    func testRunLoopSourceIsOnTheMainRunLoopOnlyWhileSubscribedAndAXCallsStayOffTheMainThread() async {
        let subscription = subscribe()
        await flush()
        XCTAssertTrue(CFRunLoopContainsSource(CFRunLoopGetMain(), ax.runLoopSource, .defaultMode))

        subscription.cancel()
        await flush()

        XCTAssertFalse(CFRunLoopContainsSource(CFRunLoopGetMain(), ax.runLoopSource, .defaultMode))
        XCTAssertEqual(ax.calls.suffix(2), ["remove 1001 \(title)", "remove 500 \(focus)"])
        XCTAssertEqual(ax.mainThreadCalls, 0)
    }

    func testSubscriptionCancelledBeforeRegistrationFinishesIsReleased() async {
        let gate = DispatchSemaphore(value: 0)
        ax.creationGate = gate
        let subscription = subscribe()
        subscription.cancel()
        gate.signal()
        await flush()

        XCTAssertFalse(CFRunLoopContainsSource(CFRunLoopGetMain(), ax.runLoopSource, .defaultMode))
        XCTAssertEqual(ax.calls.suffix(2), ["remove 1001 \(title)", "remove 500 \(focus)"])
    }

    private func subscribe() -> ApplicationWindowSubscription {
        ApplicationWindowSubscription(
            processID: 500,
            queue: queue,
            windowClient: ax.windowClient,
            makeObserver: ax.makeObserver,
            onSignal: { [weak self] in self?.signals.append($0) }
        )
    }

    /// Drains the subscription queue and then the main queue work it scheduled.
    private func flush() async {
        for _ in 0..<2 {
            queue.sync {}
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
}

/// Stands in for the AX calls. Elements are application elements so that their PID names them in `calls`.
final class FakeAccessibility: @unchecked Sendable {
    var calls: [String] = []
    var mainThreadCalls = 0
    var failsObserverCreation = false
    var failingNotifications: Set<String> = []
    var focusedWindow = AXUIElementCreateApplication(1001)
    var creationGate: DispatchSemaphore?
    var onNotification: ((String) -> Void)?
    let runLoopSource: CFRunLoopSource = {
        var context = CFRunLoopSourceContext()
        context.perform = { _ in }
        // Sources with equal contexts are CFEqual, so one test's late removal would hit another's. Never freed.
        context.info = Unmanaged.passRetained(NSObject()).toOpaque()
        return CFRunLoopSourceCreate(nil, 0, &context)
    }()

    var windowClient: ApplicationWindowContextClient {
        ApplicationWindowContextClient(copyAttributeValue: { element, _ in
            self.record("read \(self.processID(of: element))")
            return (.success, self.focusedWindow)
        })
    }

    func makeObserver(processID: pid_t, onNotification: @escaping (String) -> Void) -> ApplicationWindowObserver? {
        creationGate?.wait()
        record("create")
        guard !failsObserverCreation else { return nil }
        self.onNotification = onNotification
        return ApplicationWindowObserver(
            runLoopSource: runLoopSource,
            addNotification: { element, name in
                self.record("add \(self.processID(of: element)) \(name)")
                return self.failingNotifications.contains(name) ? .cannotComplete : .success
            },
            removeNotification: { element, name in
                self.record("remove \(self.processID(of: element)) \(name)")
                return .success
            }
        )
    }

    private func record(_ call: String) {
        if Thread.isMainThread { mainThreadCalls += 1 }
        calls.append(call)
    }

    private func processID(of element: AXUIElement) -> pid_t {
        var processID: pid_t = 0
        AXUIElementGetPid(element, &processID)
        return processID
    }
}
