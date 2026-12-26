import ApplicationServices
import Foundation

enum ApplicationWindowSignal {
    case focusedWindowChanged
    /// Read the title again: it changed, or its notification has just been registered.
    case titleChanged
}

protocol ApplicationWindowSubscribing {
    func registerMissingNotifications()
    func cancel()
}

/// One AXObserver, reduced to the calls the subscription makes.
struct ApplicationWindowObserver {
    let runLoopSource: CFRunLoopSource
    let addNotification: (AXUIElement, String) -> AXError
    let removeNotification: (AXUIElement, String) -> AXError
}

/// Watches the focused window and its title for one application process.
/// AX calls and mutable state stay on `queue`, so an unresponsive application cannot block the main thread.
final class ApplicationWindowSubscription: ApplicationWindowSubscribing, @unchecked Sendable {
    typealias MakeObserver = (pid_t, @escaping (String) -> Void) -> ApplicationWindowObserver?

    private let processID: pid_t
    private let application: AXUIElement
    private let queue: DispatchQueue
    private let windowClient: ApplicationWindowContextClient
    private let makeObserver: MakeObserver
    private let onSignal: @MainActor (ApplicationWindowSignal) -> Void
    private var observer: ApplicationWindowObserver?
    private var observesFocusedWindow = false
    private var titleWindow: AXUIElement?

    init(
        processID: pid_t,
        queue: DispatchQueue,
        windowClient: ApplicationWindowContextClient,
        makeObserver: @escaping MakeObserver = ApplicationWindowSubscription.makeAXObserver,
        onSignal: @escaping @MainActor (ApplicationWindowSignal) -> Void
    ) {
        self.processID = processID
        self.queue = queue
        self.windowClient = windowClient
        self.makeObserver = makeObserver
        self.onSignal = onSignal
        application = AXUIElementCreateApplication(processID)
        registerMissingNotifications()
    }

    func registerMissingNotifications() {
        queue.async { self.register() }
    }

    func cancel() {
        // The queue is serial, so a registration still in progress is released right after it finishes.
        queue.async { self.unregister() }
    }

    private func register() {
        if observer == nil {
            AXUIElementSetMessagingTimeout(application, 0.75)
            guard let created = makeObserver(processID, { [weak self] in self?.handle($0) }) else { return }
            observer = created
            CFRunLoopAddSource(CFRunLoopGetMain(), created.runLoopSource, .defaultMode)
        }
        if !observesFocusedWindow,
           observer?.addNotification(application, kAXFocusedWindowChangedNotification) == .success {
            observesFocusedWindow = true
            // A title registered without this notification may belong to a window that lost focus since.
            if let titleWindow, case let .success(window) = windowClient.focusedWindow(of: application),
               !CFEqual(window, titleWindow) {
                removeTitleNotification()
            }
        }
        if titleWindow == nil { addTitleNotification() }
    }

    private func addTitleNotification() {
        guard let observer,
              case let .success(window) = windowClient.focusedWindow(of: application),
              observer.addNotification(window, kAXTitleChangedNotification) == .success else { return }
        titleWindow = window
        send(.titleChanged)
    }

    private func removeTitleNotification() {
        guard let titleWindow else { return }
        _ = observer?.removeNotification(titleWindow, kAXTitleChangedNotification)
        self.titleWindow = nil
    }

    private func unregister() {
        guard let observer else { return }
        removeTitleNotification()
        if observesFocusedWindow {
            _ = observer.removeNotification(application, kAXFocusedWindowChangedNotification)
            observesFocusedWindow = false
        }
        self.observer = nil
        // Released on the main thread so that a callback running there never outlives its context.
        DispatchQueue.main.async {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), observer.runLoopSource, .defaultMode)
        }
    }

    private func handle(_ notification: String) {
        guard notification == kAXFocusedWindowChangedNotification else {
            send(.titleChanged)
            return
        }
        send(.focusedWindowChanged)
        queue.async {
            self.removeTitleNotification()
            self.addTitleNotification()
        }
    }

    private func send(_ signal: ApplicationWindowSignal) {
        DispatchQueue.main.async { [onSignal] in
            MainActor.assumeIsolated { onSignal(signal) }
        }
    }

    private final class CallbackContext {
        let handle: (String) -> Void
        init(_ handle: @escaping (String) -> Void) { self.handle = handle }
    }

    static func makeAXObserver(
        processID: pid_t,
        onNotification: @escaping (String) -> Void
    ) -> ApplicationWindowObserver? {
        let callback: AXObserverCallback = { _, _, notification, context in
            guard let context else { return }
            Unmanaged<CallbackContext>.fromOpaque(context).takeUnretainedValue().handle(notification as String)
        }
        var created: AXObserver?
        guard AXObserverCreate(processID, callback, &created) == .success, let observer = created else {
            return nil
        }
        // The add closure retains the context for as long as the observer is held.
        let context = CallbackContext(onNotification)
        return ApplicationWindowObserver(
            runLoopSource: AXObserverGetRunLoopSource(observer),
            addNotification: { element, name in
                AXObserverAddNotification(observer, element, name as CFString,
                                          Unmanaged.passUnretained(context).toOpaque())
            },
            removeNotification: { element, name in
                AXObserverRemoveNotification(observer, element, name as CFString)
            }
        )
    }
}
