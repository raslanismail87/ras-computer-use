@preconcurrency import ApplicationServices
import Dispatch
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

    /// Which top-level menu bar menus opened since the last menu index check.
    enum MenuDirty: Equatable, Sendable {
        case none
        case menus(Set<String>)
        case all
    }

    /// Which non-structural elements reported value, title, or selection changes since the last refresh.
    enum DirtyElements: @unchecked Sendable {
        case none
        case elements([AXUIElement])
        case all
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
    private static let structuralKinds: Set<UIEventKind> = [
        .windowCreated, .windowDestroyed, .sheetCreated, .focusedWindowChanged,
        .windowMoved, .windowResized, .elementDestroyed,
    ]
    private static let windowChangeKinds: Set<UIEventKind> = [
        .windowCreated, .windowDestroyed, .windowMoved, .windowResized,
    ]
    private static let valueChangeKinds: Set<UIEventKind> = [
        .valueChanged, .titleChanged, .selectionChanged,
    ]
    /// How many opened menus are kept to be asked where they belong; beyond that one is taken for the menu bar's.
    private static let menuBacklog = 8
    /// Maximum distinct non-structural dirty elements tracked before falling back to a full refresh.
    private static let elementBacklog = 64

    private let lock = NSLock()
    private var runLoop: CFRunLoop?
    private var observers: [pid_t: AXObserver] = [:]
    private var transientPIDs: [pid_t: Int] = [:]
    private var exitSources: [pid_t: any DispatchSourceProcess] = [:]
    private var subscribers: [pid_t: [UUID: AsyncStream<UIEvent>.Continuation]] = [:]
    private var counts: [pid_t: Activity] = [:]
    private var structuralCounts: [pid_t: Int] = [:]
    /// Menus that opened and were not yet asked whether they are the menu bar's (the callback reads nothing).
    private var openedMenus: [pid_t: [AXUIElement]] = [:]
    private var dirtyMenus: [pid_t: MenuDirty] = [:]
    private var dirtyMenuGen: [pid_t: UInt64] = [:]
    private var dirtyElements: [pid_t: DirtyElements] = [:]
    private var dirtyElementGen: [pid_t: UInt64] = [:]
    private var exitHandlers: [@Sendable (pid_t) -> Void] = []
    private var windowChangeHandlers: [@Sendable (pid_t) -> Void] = []
    private var distributedHandlers: [String: [@Sendable () -> Void]] = [:]
    private var distributedRegistered: Set<String> = []
    private let exitQueue = DispatchQueue(label: "rcu.ax-exit", qos: .utility)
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

    /// Lock-only monotonic count of all AX events seen for `pid` (zero IPC, safe from synchronous queues).
    func eventCount(pid: pid_t) -> Int {
        lock.withLock { counts[pid]?.events ?? 0 }
    }

    /// Lock-only monotonic count of structural AX notifications (window/sheet/destroy; excludes layout changes) for `pid`.
    func structuralCount(pid: pid_t) -> Int {
        lock.withLock { structuralCounts[pid] ?? 0 }
    }

    /// Whether an observer is actively installed for `pid`.
    func isObserved(pid: pid_t) -> Bool {
        lock.withLock { observers[pid] != nil }
    }

    /// Ensures an AXObserver is installed for `pid` so subsequent `fastRefresh` calls receive live dirty-element tracking.
    func ensureObserved(pid: pid_t) {
        guard pid > 0 else { return }
        ensureObserver(pid)
    }

    /// Temporarily observes a transient helper process (e.g. XPC `openAndSavePanelService`) and forwards its AX
    /// notifications to active app event streams so `WaitHub` wakes immediately on sheet/dialog transitions.
    func observeTransient(pid: pid_t) {
        guard pid > 0 else { return }
        let shouldInstall = lock.withLock { () -> Bool in
            let prev = transientPIDs[pid, default: 0]
            transientPIDs[pid] = prev + 1
            return prev == 0
        }
        if shouldInstall, kill(pid, 0) == 0 {
            ensureObserver(pid)
        }
    }

    /// Releases one transient observation hold on `pid`, tearing down its observer if no subscribers remain.
    func unobserveTransient(pid: pid_t) {
        guard pid > 0 else { return }
        let teardown: (AXObserver?, CFRunLoop?, (any DispatchSourceProcess)?) = lock.withLock {
            guard let prev = transientPIDs[pid] else { return (nil, nil, nil) }
            if prev > 1 {
                transientPIDs[pid] = prev - 1
                return (nil, nil, nil)
            }
            transientPIDs.removeValue(forKey: pid)
            guard (subscribers[pid]?.isEmpty ?? true) else { return (nil, nil, nil) }
            let obs = observers.removeValue(forKey: pid)
            let src = exitSources.removeValue(forKey: pid)
            counts.removeValue(forKey: pid)
            structuralCounts.removeValue(forKey: pid)
            openedMenus.removeValue(forKey: pid)
            dirtyMenus.removeValue(forKey: pid)
            dirtyMenuGen.removeValue(forKey: pid)
            dirtyElements.removeValue(forKey: pid)
            dirtyElementGen.removeValue(forKey: pid)
            return (obs, runLoop, src)
        }
        teardown.2?.cancel()
        if let obs = teardown.0, let loop = teardown.1 {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
            }
            CFRunLoopWakeUp(loop)
        }
    }

    /// Whether `pid` currently has an active transient observation hold.
    func isTransientObserved(pid: pid_t) -> Bool {
        lock.withLock { (transientPIDs[pid] ?? 0) > 0 }
    }

    /// Non-destructively reads the non-structural dirty elements for `pid` along with their current generation.
    /// Call `acknowledgeDirtyElements(pid:generation:)` only after the caller publishes a complete refreshed baseline.
    func peekDirtyElements(pid: pid_t) -> (generation: UInt64, dirty: DirtyElements) {
        lock.withLock { (dirtyElementGen[pid] ?? 0, dirtyElements[pid] ?? .none) }
    }

    /// Clears pending dirty elements for `pid` only if no newer dirty event incremented `generation` since peeking.
    func acknowledgeDirtyElements(pid: pid_t, generation: UInt64) {
        lock.withLock {
            if (dirtyElementGen[pid] ?? 0) == generation {
                dirtyElements.removeValue(forKey: pid)
            }
        }
    }

    /// Returns and clears the non-structural elements that reported value/title/selection changes for `pid`.
    func takeDirtyElements(pid: pid_t) -> DirtyElements {
        lock.withLock { dirtyElements.removeValue(forKey: pid) ?? .none }
    }

    /// Clears pending dirty elements after a full walk establishes a fresh baseline.
    func clearDirtyElements(pid: pid_t) {
        lock.withLock {
            dirtyElements.removeValue(forKey: pid)
            dirtyElementGen[pid, default: 0] &+= 1
        }
    }

    func onProcessExit(_ handler: @escaping @Sendable (pid_t) -> Void) {
        lock.withLock { exitHandlers.append(handler) }
    }

    func onWindowChange(_ handler: @escaping @Sendable (pid_t) -> Void) {
        lock.withLock { windowChangeHandlers.append(handler) }
    }

    /// Registers a distributed CFNotification observer hosted on this center's live CFRunLoop thread.
    /// Handlers must be non-blocking (no IPC).
    func observeDistributed(name: String, handler: @escaping @Sendable () -> Void) {
        let (shouldRegister, loop) = lock.withLock { () -> (Bool, CFRunLoop?) in
            distributedHandlers[name, default: []].append(handler)
            let inserted = distributedRegistered.insert(name).inserted
            return (inserted, runLoop)
        }
        guard shouldRegister, let loop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [self] in
            let ptr = Unmanaged.passUnretained(self).toOpaque()
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDistributedCenter(),
                ptr,
                { _, observer, cfName, _, _ in
                    guard let observer, let cfName else { return }
                    let center = Unmanaged<AXEventCenter>.fromOpaque(observer).takeUnretainedValue()
                    center.handleDistributed(cfName.rawValue as String)
                },
                name as CFString,
                nil,
                .deliverImmediately
            )
        }
        CFRunLoopWakeUp(loop)
    }

    private func handleDistributed(_ name: String) {
        let handlers = lock.withLock { distributedHandlers[name] ?? [] }
        for h in handlers { h() }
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

    /// Non-destructively reads the top-level menu bar titles that opened since the last acknowledged build along with
    /// their generation. Call `acknowledgeDirtyMenus(pid:generation:)` only after a complete cache entry is published.
    func peekDirtyMenus(pid: pid_t) -> (generation: UInt64, dirty: MenuDirty) {
        sortMenus(pid)
        return lock.withLock {
            (dirtyMenuGen[pid] ?? 0, dirtyMenus[pid] ?? .none)
        }
    }

    /// Clears pending dirty menus for `pid` only if no newer menu event incremented `generation` since peeking.
    func acknowledgeDirtyMenus(pid: pid_t, generation: UInt64) {
        lock.withLock {
            if (dirtyMenuGen[pid] ?? 0) == generation {
                dirtyMenus.removeValue(forKey: pid)
            }
        }
    }

    /// Returns and clears the top-level menu bar titles that opened since the last call (`.all` when unknown).
    func takeDirtyMenus(pid: pid_t) -> MenuDirty {
        sortMenus(pid)
        return lock.withLock {
            dirtyMenus.removeValue(forKey: pid) ?? MenuDirty.none
        }
    }

    /// Asks the menus that opened since the last call where they belong, on the caller's thread, and counts the menu
    /// bar's. A menu whose app does not answer is taken for one of them, and no other is asked.
    private func sortMenus(_ pid: pid_t) {
        sorting.lock()
        defer { sorting.unlock() }
        let opened = lock.withLock { openedMenus.removeValue(forKey: pid) ?? [] }
        guard !opened.isEmpty else { return }
        var matched = false
        var dirtyTitles = Set<String>()
        var dirtyAll = false
        for menu in opened {
            switch MenuIndexer.menuBarOrigin(menu) {
            case .stalled:
                matched = true
                dirtyAll = true
            case .menuBar(let topTitle):
                matched = true
                if let topTitle, !topTitle.isEmpty { dirtyTitles.insert(topTitle) } else { dirtyAll = true }
            case .other:
                break
            }
            if dirtyAll { break }
        }
        guard matched else { return }
        lock.withLock {
            counts[pid, default: Activity()].menuEvents += 1
            if dirtyAll {
                dirtyMenus[pid] = .all
                dirtyMenuGen[pid, default: 0] &+= 1
            } else if !dirtyTitles.isEmpty {
                switch dirtyMenus[pid] ?? .none {
                case .all:
                    dirtyMenuGen[pid, default: 0] &+= 1
                case .none:
                    dirtyMenus[pid] = .menus(dirtyTitles)
                    dirtyMenuGen[pid, default: 0] &+= 1
                case .menus(var existing):
                    existing.formUnion(dirtyTitles)
                    dirtyMenus[pid] = .menus(existing)
                    dirtyMenuGen[pid, default: 0] &+= 1
                }
            }
        }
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
        var processSource: (any DispatchSourceProcess)?
        if pid > 0, kill(pid, 0) == 0 {
            let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: exitQueue)
            src.setEventHandler { [weak self] in self?.handleProcessExit(pid) }
            src.resume()
            processSource = src
        }
        lock.lock()
        observers[pid] = observer
        if let processSource { exitSources[pid] = processSource }
        lock.unlock()
    }

    private func handleProcessExit(_ pid: pid_t) {
        let (obs, loop, src, subs, handlers) = lock.withLock {
            () -> (AXObserver?, CFRunLoop?, (any DispatchSourceProcess)?, [AsyncStream<UIEvent>.Continuation], [@Sendable (pid_t) -> Void]) in
            let obs = observers.removeValue(forKey: pid)
            transientPIDs.removeValue(forKey: pid)
            let src = exitSources.removeValue(forKey: pid)
            let subs = Array((subscribers.removeValue(forKey: pid) ?? [:]).values)
            counts.removeValue(forKey: pid)
            structuralCounts.removeValue(forKey: pid)
            openedMenus.removeValue(forKey: pid)
            dirtyMenus.removeValue(forKey: pid)
            dirtyMenuGen.removeValue(forKey: pid)
            dirtyElements.removeValue(forKey: pid)
            dirtyElementGen.removeValue(forKey: pid)
            return (obs, runLoop, src, subs, exitHandlers)
        }
        src?.cancel()
        if let obs, let loop {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
            }
            CFRunLoopWakeUp(loop)
        }
        for c in subs { c.finish() }
        for h in handlers { h(pid) }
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
        let (targets, windowHandlers) = lock.withLock { () -> ([AsyncStream<UIEvent>.Continuation], [@Sendable (pid_t) -> Void]) in
            counts[pid, default: Activity()].events += 1
            if Self.structuralKinds.contains(kind) { structuralCounts[pid, default: 0] += 1 }
            if Self.valueChangeKinds.contains(kind) {
                dirtyElementGen[pid, default: 0] &+= 1
                if let element {
                    switch dirtyElements[pid] ?? .none {
                    case .all: break
                    case .none:
                        dirtyElements[pid] = .elements([element])
                    case .elements(var list):
                        if !list.contains(where: { CFEqual($0, element) }) {
                            if list.count < Self.elementBacklog {
                                list.append(element)
                                dirtyElements[pid] = .elements(list)
                            } else {
                                dirtyElements[pid] = .all
                            }
                        }
                    }
                } else {
                    dirtyElements[pid] = .all
                }
            }
            if kind == .menuOpened {
                if let element, (openedMenus[pid]?.count ?? 0) < Self.menuBacklog {
                    if openedMenus[pid]?.contains(where: { CFEqual($0, element) }) != true { openedMenus[pid, default: []].append(element) }
                } else {
                    counts[pid, default: Activity()].menuEvents += 1
                    dirtyMenus[pid] = .all
                    dirtyMenuGen[pid, default: 0] &+= 1
                }
            }
            var subs = Array((subscribers[pid] ?? [:]).values)
            if (transientPIDs[pid] ?? 0) > 0 {
                for (otherPid, map) in subscribers where otherPid != pid && !map.isEmpty {
                    counts[otherPid, default: Activity()].events += 1
                    subs.append(contentsOf: map.values)
                }
            }
            let wHandlers = Self.windowChangeKinds.contains(kind) ? windowChangeHandlers : []
            return (subs, wHandlers)
        }
        let event = UIEvent(kind: kind)
        for c in targets { c.yield(event) }
        for h in windowHandlers { h(pid) }
    }
}
