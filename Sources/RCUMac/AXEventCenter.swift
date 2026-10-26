import ApplicationServices
import Foundation
import RCUCore

/// Delivers accessibility notifications of apps through async streams. All AXObserver state lives on one
/// dedicated thread running its own CFRunLoop.
final class AXEventCenter: @unchecked Sendable {
    static let shared = AXEventCenter()

    private static let notifications: [(String, UIEventKind)] = [
        (kAXWindowCreatedNotification, .windowCreated),
        (kAXUIElementDestroyedNotification, .elementDestroyed),
        (kAXFocusedWindowChangedNotification, .focusedWindowChanged),
        (kAXMainWindowChangedNotification, .focusedWindowChanged),
        (kAXFocusedUIElementChangedNotification, .focusedElementChanged),
        (kAXValueChangedNotification, .valueChanged),
        (kAXTitleChangedNotification, .titleChanged),
        ("AXSheetCreated", .sheetCreated),
        (kAXMenuOpenedNotification, .menuOpened),
        (kAXMenuClosedNotification, .menuClosed),
        (kAXWindowMovedNotification, .windowMoved),
        (kAXWindowResizedNotification, .windowResized),
        (kAXApplicationActivatedNotification, .appActivated),
        (kAXLayoutChangedNotification, .layoutChanged),
        (kAXSelectedTextChangedNotification, .selectionChanged),
        (kAXSelectedChildrenChangedNotification, .selectionChanged),
        (kAXSelectedRowsChangedNotification, .selectionChanged),
    ]

    private let lock = NSLock()
    private var runLoop: CFRunLoop?
    private var observers: [pid_t: AXObserver] = [:]
    private var subscribers: [pid_t: [UUID: AsyncStream<UIEvent>.Continuation]] = [:]
    private let ready = DispatchSemaphore(value: 0)

    private init() {
        let thread = Thread { [unowned self] in
            self.lock.lock()
            self.runLoop = CFRunLoopGetCurrent()
            self.lock.unlock()
            var context = CFRunLoopSourceContext()
            let keepAlive = CFRunLoopSourceCreate(nil, 0, &context)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), keepAlive, .defaultMode)
            self.ready.signal()
            CFRunLoopRun()
        }
        thread.name = "rcu.ax-events"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    func stream(pid: pid_t) -> AsyncStream<UIEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<UIEvent>.makeStream(bufferingPolicy: .bufferingNewest(256))
        lock.lock()
        subscribers[pid, default: [:]][id] = continuation
        let needsObserver = observers[pid] == nil
        let loop = runLoop
        lock.unlock()
        continuation.onTermination = { [weak self] _ in self?.remove(pid: pid, id: id) }
        if needsObserver, let loop {
            let done = DispatchSemaphore(value: 0)
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in
                self.installObserver(pid: pid)
                done.signal()
            }
            CFRunLoopWakeUp(loop)
            done.wait()
        }
        return stream
    }

    private func remove(pid: pid_t, id: UUID) {
        lock.lock()
        subscribers[pid]?[id] = nil
        lock.unlock()
    }

    private func installObserver(pid: pid_t) {
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let center = Unmanaged<AXEventCenter>.fromOpaque(refcon).takeUnretainedValue()
            center.dispatch(element: element, notification: notification as String)
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let appEl = AX.app(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for (name, _) in Self.notifications {
            AXObserverAddNotification(observer, appEl, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        lock.lock()
        observers[pid] = observer
        lock.unlock()
    }

    private func dispatch(element: AXUIElement, notification: String) {
        guard let kind = Self.notifications.first(where: { $0.0 == notification })?.1 else { return }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let needsDetail = kind == .windowCreated || kind == .sheetCreated || kind == .titleChanged || kind == .focusedWindowChanged
        let event = UIEvent(kind: kind,
                            title: needsDetail ? AX.string(element, kAXTitleAttribute) : nil,
                            role: needsDetail ? AX.string(element, kAXRoleAttribute) : nil)
        lock.lock()
        let targets = Array((subscribers[pid] ?? [:]).values)
        lock.unlock()
        for c in targets { c.yield(event) }
    }
}
