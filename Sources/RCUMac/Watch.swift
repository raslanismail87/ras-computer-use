import AppKit
@preconcurrency import ApplicationServices
import Foundation
import RCUCore

final class Pulse: @unchecked Sendable {
    private let lock = NSLock()
    private var sequence: UInt64 = 0
    private var lastTransition: UInt64 = 0
    private var listeners = [UUID: CheckedContinuation<Bool, Never>]()
    var mark: UInt64 { lock.withLock { sequence } }

    func transition(since mark: UInt64) -> Bool { lock.withLock { lastTransition > mark } }

    func send(transition: Bool = false) {
        let pending = lock.withLock {
            sequence &+= 1
            if transition { lastTransition = sequence }
            defer { listeners.removeAll() }
            return Array(listeners.values)
        }
        for item in pending { item.resume(returning: true) }
    }

    private func expire(_ id: UUID) {
        lock.withLock { listeners.removeValue(forKey: id) }?.resume(returning: false)
    }

    @discardableResult
    func wait(after mark: UInt64, ms: Int) async -> Bool {
        guard ms > 0 else { return self.mark != mark }
        let id = UUID()
        let signal = OperationContext.current?.signal
        let token = signal?.addRevocationWaiter { [weak self] in self?.expire(id) }
        defer { signal?.removeRevocationWaiter(token) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                lock.withLock {
                    if sequence != mark { waiter.resume(returning: true) }
                    else if Task.isCancelled || signal?.isRevoked == true { waiter.resume(returning: false) }
                    else {
                        listeners[id] = waiter
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(ms)) { [weak self] in self?.expire(id) }
                    }
                }
            }
        } onCancel: { self.expire(id) }
    }

    func until<T>(ms: Int, _ probe: () throws -> T?) async throws -> T? {
        let limit = Clock.now + Double(ms) / 1000
        repeat {
            try OperationContext.checkLive()
            let m = mark
            if let result = try probe() { return result }
            let left = Int(ceil((limit - Clock.now) * 1000))
            guard left > 0 else { break }
            await wait(after: m, ms: min(45, left))
        } while Clock.now < limit
        try OperationContext.checkLive()
        return try probe()
    }

    func settle(since mark: UInt64, keyboard: Bool) async throws {
        if keyboard { try await quiet(since: mark, firstMs: 100) }
        if transition(since: mark) {
            try await quiet(since: self.mark, firstMs: 50, quietMs: 40, maxMs: 320)
        }
        try OperationContext.checkLive()
    }

    func quiet(since: UInt64, firstMs: Int, quietMs: Int = 24, maxMs: Int = 220) async throws {
        let deadline = Clock.now + Double(maxMs) / 1000
        guard await wait(after: since, ms: firstMs) else { try OperationContext.checkLive(); return }
        while Clock.now < deadline {
            try OperationContext.checkLive()
            if !(await wait(after: mark, ms: min(quietMs, Int((deadline - Clock.now) * 1000)))) { break }
        }
    }
}

enum Clock {
    static var now: Double { ProcessInfo.processInfo.systemUptime }
}

final class Watch: @unchecked Sendable {
    static let nonce = Int64.random(in: 1...Int64.max)
    private let lock = NSLock()
    private var loop: CFRunLoop?
    private var tap: CFMachPort?
    private var ended = false
    private let ready = Pulse()
    let events = Pulse()
    let stop: OperationSignal
    private static let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
        .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged, .tabletPointer]

    init(stop: OperationSignal) { self.stop = stop }

    static func requireIdle() throws {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel, .flagsChanged]
        let idle = types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
        guard idle >= 0.4,
              CGEventSource.flagsState(.hidSystemState).intersection([.maskShift,.maskAlternate,.maskCommand,.maskControl]).isEmpty,
              ![CGMouseButton.left, .right, .center].contains(where: { CGEventSource.buttonState(.hidSystemState, button: $0) }) else {
            throw DesktopError.userBusy("mouse or keyboard in use")
        }
    }

    var healthy: Bool {
        lock.withLock { !ended && tap.map { CGEvent.tapIsEnabled(tap: $0) } == true }
    }

    func start() async throws {
        guard CGPreflightListenEventAccess() else { throw DesktopError.permissionMissing("Input Monitoring") }
        let mark = ready.mark
        let thread = Thread { self.listen() }
        thread.qualityOfService = .userInteractive
        thread.name = "rcu.handover"
        thread.start()
        await ready.wait(after: mark, ms: 400)
        guard healthy else { finish(); throw DesktopError.permissionMissing("cannot arm Input Monitoring") }
        try stop.check()
    }

    func observe(_ pid: pid_t) {
        guard let loop = lock.withLock({ loop }) else { return }
        var observer: AXObserver?
        let code = AXObserverCreate(pid, { _, _, name, raw in
            guard let raw else { return }
            let transition: Bool
            switch name as String {
            case kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXSheetCreatedNotification,
                 kAXMenuOpenedNotification, kAXMenuClosedNotification, kAXUIElementDestroyedNotification:
                transition = true
            default:
                transition = false
            }
            Unmanaged<Watch>.fromOpaque(raw).takeUnretainedValue().events.send(transition: transition)
        }, &observer)
        guard code == .success, let observer else { return }
        let element = AX.app(pid)
        for name in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification,
                     kAXSheetCreatedNotification, kAXMenuOpenedNotification, kAXMenuClosedNotification,
                     kAXValueChangedNotification, kAXSelectedTextChangedNotification, kAXTitleChangedNotification,
                     kAXUIElementDestroyedNotification, kAXLayoutChangedNotification] {
            if self.stop.isRevoked || !healthy { return }
            AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
        }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            guard let self, self.healthy else { return }
            self.observer = observer
            CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        CFRunLoopWakeUp(loop)
    }

    private var observer: AXObserver?

    func finish() {
        let target = lock.withLock {
            ended = true
            return loop
        }
        if let target {
            CFRunLoopPerformBlock(target, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(target) }
            CFRunLoopWakeUp(target)
        }
    }

    func received(type: CGEventType, stamp: Int64) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            stop.revoke("input monitoring lost", interruption: .monitorLost)
        } else if stamp != Self.nonce {
            stop.revoke("takeover detected (external input)", interruption: .externalInput)
        } else { return }
        finish()
    }

    private func listen() {
        let mask = Self.types.reduce(0 as CGEventMask) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: { _, type, event, context in
                if let context {
                    let watch = Unmanaged<Watch>.fromOpaque(context).takeUnretainedValue()
                    watch.received(type: type, stamp: event.getIntegerValueField(.eventSourceUserData))
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, port, 0), let here = CFRunLoopGetCurrent() else {
            ready.send()
            return
        }
        CFRunLoopAddSource(here, source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        let run = lock.withLock { loop = here; tap = port; return !ended }
        ready.send()
        if run { CFRunLoopRun() }
        if let observer { CFRunLoopRemoveSource(here, AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
        let unexpected = lock.withLock { loop = nil; tap = nil; return !ended }
        if unexpected { stop.revoke("input monitoring ended", interruption: .monitorLost) }
        CFRunLoopRemoveSource(here, source, .commonModes)
        CFMachPortInvalidate(port)
    }
}
