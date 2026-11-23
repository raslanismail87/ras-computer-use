import ApplicationServices
import Foundation
import RCUCore

/// Delivers accessibility notifications of apps through async streams. All AXObserver state lives on one
/// dedicated thread running its own CFRunLoop.
final class AXEventCenter: @unchecked Sendable {
    static let shared = AXEventCenter()

    /// What an app has reported since it was first watched.
    struct Activity: Equatable, Sendable {
        /// Notifications of any kind: the app was used.
        var events = 0
        /// Times a menu of its menu bar opened. An app works out a menu's enabled states and check marks when the menu
        /// opens, so that is when reading them again tells more. Pop-up buttons and context menus do not count.
        var menuEvents = 0
        /// False when the app's notifications cannot be watched, so the counts say nothing.
        var observed = false
    }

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
    /// How many opened menus are kept to be asked where they belong; beyond that one is taken for the menu bar's.
    private static let menuBacklog = 8

    private let lock = NSLock()
    private var runLoop: CFRunLoop?
    private var observers: [pid_t: AXObserver] = [:]
    private var subscribers: [pid_t: [UUID: AsyncStream<UIEvent>.Continuation]] = [:]
    private var counts: [pid_t: Activity] = [:]
    /// Menus that opened and were not yet asked whether they are the menu bar's (the callback reads nothing).
    private var openedMenus: [pid_t: [AXUIElement]] = [:]
    private let sorting = NSLock()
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
        lock.withLock { subscribers[pid, default: [:]][id] = continuation }
        continuation.onTermination = { [weak self] _ in self?.remove(pid: pid, id: id) }
        ensureObserver(pid)
        return stream
    }

    /// What the app has reported so far. The app is watched from the first call on, so two readings tell whether it was
    /// used in between; `watch: false` only reads the counts.
    func activity(pid: pid_t, watch: Bool = true) -> Activity {
        if watch { ensureObserver(pid) }
        sortMenus(pid)
        return lock.withLock {
            var a = counts[pid] ?? Activity()
            a.observed = observers[pid] != nil
            return a
        }
    }

    /// Asks the menus that opened since the last call where they belong, on the caller's thread, and counts the menu
    /// bar's. A menu whose app does not answer is taken for one of them, and no other is asked.
    private func sortMenus(_ pid: pid_t) {
        sorting.lock()
        defer { sorting.unlock() }
        let opened = lock.withLock { openedMenus.removeValue(forKey: pid) ?? [] }
        guard opened.contains(where: { MenuIndexer.leadsToMenuBar($0, read: MenuIndexer.step) != false }) else { return }
        lock.withLock { counts[pid, default: Activity()].menuEvents += 1 }
    }

    private func remove(pid: pid_t, id: UUID) {
        lock.lock()
        subscribers[pid]?[id] = nil
        lock.unlock()
    }

    private func ensureObserver(_ pid: pid_t) {
        let (missing, loop) = lock.withLock { (observers[pid] == nil, runLoop) }
        guard missing, let loop else { return }
        let done = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in
            self.installObserver(pid: pid)
            done.signal()
        }
        CFRunLoopWakeUp(loop)
        done.wait()
    }

    private func installObserver(pid: pid_t) {
        // Two callers can ask for the same new app at once; the second finds the observer the first installed.
        guard lock.withLock({ observers[pid] == nil }) else { return }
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

    /// Runs on the observer thread for every notification. It reads nothing from the app: a read would hold this
    /// thread, and with it every later notification of every app, until that app answers.
    private func dispatch(element: AXUIElement, notification: String) {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        note(notification, pid: pid, element: element)
    }

    /// Counts a notification of the app and hands its event to the app's streams. An opened menu is kept by its
    /// `element` to be asked later whether it is the menu bar's; without one it is counted as the menu bar's.
    func note(_ notification: String, pid: pid_t, element: AXUIElement? = nil) {
        guard let kind = Self.notifications.first(where: { $0.0 == notification })?.1 else { return }
        lock.lock()
        counts[pid, default: Activity()].events += 1
        if kind == .menuOpened {
            if let element, (openedMenus[pid]?.count ?? 0) < Self.menuBacklog {
                if openedMenus[pid]?.contains(where: { CFEqual($0, element) }) != true { openedMenus[pid, default: []].append(element) }
            } else {
                counts[pid, default: Activity()].menuEvents += 1
            }
        }
        let targets = Array((subscribers[pid] ?? [:]).values)
        lock.unlock()
        let event = UIEvent(kind: kind)
        for c in targets { c.yield(event) }
    }
}
