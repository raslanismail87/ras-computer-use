import Carbon.HIToolbox
import CoreGraphics
import Foundation
import RCUCore

/// Vim-safe interruption policy governing when `⎋⎋` and the dedicated global stop hotkey (`Ctrl+Opt+Esc`) are armed.
public enum InterruptPolicy {
    public enum ExecutionState: String, Equatable, Sendable {
        case idle
        case background
        case foregroundHID
        case interactiveLive
        case waitingForHuman
    }

    /// Global stop hotkey (`Ctrl+Opt+Esc`) is registered strictly while an operation owns control or awaits input.
    public static func shouldRegisterGlobalHotkey(state: ExecutionState) -> Bool {
        state != .idle
    }

    /// Double-Escape is strictly disabled during background execution so it never intercepts Vim/IDE Escape keys.
    public static func shouldTriggerDoubleEscape(state: ExecutionState, allowInLive: Bool = false) -> Bool {
        switch state {
        case .foregroundHID: return true
        case .interactiveLive: return allowInLive
        case .idle, .background, .waitingForHuman: return false
        }
    }
}

/// Stateful detector for two consecutive Escape presses within `windowSeconds` (default 350 ms).
public struct DoubleEscapeDetector: Sendable {
    public let windowSeconds: TimeInterval
    private var lastEscape: TimeInterval?

    public init(windowSeconds: TimeInterval = 0.35) {
        self.windowSeconds = windowSeconds
    }

    public mutating func reset() { lastEscape = nil }

    public mutating func recordEscape(at timestamp: TimeInterval) -> Bool {
        if let prev = lastEscape, timestamp >= prev, (timestamp - prev) <= windowSeconds {
            lastEscape = nil
            return true
        }
        lastEscape = timestamp
        return false
    }
}

public enum TapHealth: String, Equatable, Sendable {
    case idle, denied, starting, active, degraded
}

struct TapBackend: Sendable {
    var preflight: @Sendable () -> Bool = { CGPreflightListenEventAccess() }
    var create: @Sendable (TapCallback) -> CFMachPort? = { callback in
        let types: [CGEventType] = [
            .keyDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged,
            .otherMouseDragged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | CGEventMask(1 << $1.rawValue) }
        return CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: { _, type, event, info in
                if let info {
                    let callback = Unmanaged<TapCallback>.fromOpaque(info).takeUnretainedValue()
                    callback.receive(type, sourceUserData: event.getIntegerValueField(.eventSourceUserData),
                                     keyCode: type == .keyDown ? event.getIntegerValueField(.keyboardEventKeycode) : 0)
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(callback).toOpaque()
        )
    }
    var source: @Sendable (CFMachPort) -> CFRunLoopSource? = { CFMachPortCreateRunLoopSource(kCFAllocatorDefault, $0, 0) }
    var enable: @Sendable (CFMachPort) -> Bool = { port in
        CGEvent.tapEnable(tap: port, enable: true)
        return CGEvent.tapIsEnabled(tap: port)
    }
    var invalidate: @Sendable (CFMachPort) -> Void = { port in
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
    }
}

final class TapCallback: @unchecked Sendable {
    weak var owner: InterruptMonitor?
    init(_ owner: InterruptMonitor) { self.owner = owner }

    func receive(_ type: CGEventType, sourceUserData: Int64 = 0, keyCode: Int64 = 0) {
        owner?.handleTapEvent(self, type: type, sourceUserData: sourceUserData, keyCode: keyCode)
    }
}

public final class InterruptMonitor: @unchecked Sendable {
    public var onStop: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onStop } }
        set { lock.withLock { _onStop = newValue } }
    }
    /// Optional callback invoked when the passive `CGEventTap` sees genuine non-nonce hardware pointer input.
    public var onHardwarePointer: (@Sendable () -> Void)? {
        get { lock.withLock { _onHardwarePointer } }
        set { lock.withLock { _onHardwarePointer = newValue } }
    }

    public enum TapEventKind: Equatable, Sendable {
        case ignored
        case hardwarePointer
        case keyDown
    }

    /// Classifies a passive `CGEventTap` event after filtering out our own synthetic `ownNonce`.
    public static func classifyTapEvent(type: CGEventType, sourceUserData: Int64, ownNonce: Int64) -> TapEventKind {
        guard sourceUserData != ownNonce else { return .ignored }
        switch type {
        case .keyDown:
            return .keyDown
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
             .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            return .hardwarePointer
        default:
            return .ignored
        }
    }

    private let lock = NSLock()
    private let ownNonce: Int64
    private let allowInLive: Bool
    private var _state: InterruptPolicy.ExecutionState = .idle
    private var _onStop: (@Sendable (String) -> Void)?
    private var _onHardwarePointer: (@Sendable () -> Void)?
    private var detector = DoubleEscapeDetector()
    private var _hotkeyRegistered = false
    private var _hotkeyConflict = false

    private final class WeakBox: @unchecked Sendable {
        weak var owner: InterruptMonitor?
        init(_ owner: InterruptMonitor) { self.owner = owner }
    }

    // Main-thread Carbon hotkey handles
    nonisolated(unsafe) private var eventHandlerRef: EventHandlerRef?
    nonisolated(unsafe) private var hotKeyRef: EventHotKeyRef?
    nonisolated(unsafe) private var hotKeyBox: Unmanaged<WeakBox>?

    @TaskLocal static var current: InterruptMonitor?
    private let enableGlobalHotkey: Bool
    private let backend: TapBackend
    private var leaseSignal: OperationSignal?
    private var health: TapHealth = .idle
    private var waiters: [UUID: CheckedContinuation<TapHealth, Never>] = [:]
    // A fresh callback object identifies each arm, including while its thread is still starting.
    private var arm: TapCallback?
    private var tapPort: CFMachPort?
    private var tapRunLoop: CFRunLoop?
    private static let hotKeySignature: OSType = 0x5243_5553 // 'RCUS'
    private var hotKeyID: UInt32 = 0

    public convenience init(ownNonce: Int64? = nil, allowInLive: Bool = false, enableGlobalHotkey: Bool = true) {
        self.init(ownNonce: ownNonce, allowInLive: allowInLive, enableGlobalHotkey: enableGlobalHotkey, backend: TapBackend())
    }

    init(ownNonce: Int64? = nil, allowInLive: Bool = false, enableGlobalHotkey: Bool, backend: TapBackend) {
        self.ownNonce = ownNonce ?? EventPoster.sessionNonce
        self.allowInLive = allowInLive
        self.enableGlobalHotkey = enableGlobalHotkey
        self.backend = backend
    }

    deinit {
        Self.stopLoop(tapRunLoop)
        let hk = hotKeyRef
        let eh = eventHandlerRef
        let box = hotKeyBox
        if hk != nil || eh != nil || box != nil {
            DispatchQueue.main.async {
                if let hk { UnregisterEventHotKey(hk) }
                if let eh { RemoveEventHandler(eh) }
                box?.release()
            }
        }
    }

    public var state: InterruptPolicy.ExecutionState { lock.withLock { _state } }
    public var isHotkeyRegistered: Bool { lock.withLock { _hotkeyRegistered } }
    public var hasHotkeyConflict: Bool { lock.withLock { _hotkeyConflict } }

    public var tapHealth: TapHealth { lock.withLock { health } }
    public var tapStatusSummary: String { tapHealth.rawValue }

    public func withOperation<T: Sendable>(_ operation: OperationContext, state: InterruptPolicy.ExecutionState,
                                           work: @Sendable () async throws -> T) async throws -> T {
        try operation.signal.check()
        guard lock.withLock({
            guard leaseSignal == nil, _state == .idle, state != .idle else { return false }
            leaseSignal = operation.signal
            return true
        }) else { throw DesktopError.failed("invalid interruption monitor lease") }
        defer { setState(.idle) }
        setState(state)
        _ = await awaitTapReady()
        try operation.signal.check()
        return try await Self.$current.withValue(self) { try await work() }
    }

    static func prepareForeground() async {
        guard let monitor = current, let signal = OperationContext.current?.signal, !signal.isRevoked else { return }
        monitor.transition(to: .foregroundHID, for: signal)
        _ = await monitor.awaitTapReady()
    }

    public func setState(_ next: InterruptPolicy.ExecutionState) {
        transition(to: next, for: nil)
    }

    private func transition(to next: InterruptPolicy.ExecutionState, for signal: OperationSignal?) {
        let callback: TapCallback? = lock.withLock {
            if let signal {
                guard leaseSignal === signal, _state == .background else { return nil }
            }
            guard _state != next else { return nil }
            let wasArmed = InterruptPolicy.shouldRegisterGlobalHotkey(state: _state)
            let shouldArm = InterruptPolicy.shouldRegisterGlobalHotkey(state: next)
            _state = next
            if next == .idle { leaseSignal = nil }
            if enableGlobalHotkey, wasArmed != shouldArm {
                if shouldArm { hotKeyID &+= 1 }
                let id = hotKeyID
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if shouldArm { self.registerHotkeyOnMain(id: id) } else { self.unregisterHotkeyOnMain() }
                }
            }
            detector.reset()
            arm = nil
            Self.stopLoop(tapRunLoop)
            tapPort = nil
            tapRunLoop = nil
            publish(.idle)
            guard next == .foregroundHID || next == .interactiveLive else { return nil }
            let callback = TapCallback(self)
            arm = callback
            publish(.starting)
            return callback
        }
        guard let callback else { return }
        guard backend.preflight() else {
            update(callback, to: .denied)
            return
        }
        startTap(callback)
    }

    public func stopAll() { setState(.idle) }

    public func awaitTapReady(timeoutMs: Int = 50) async -> TapHealth {
        let status = tapHealth
        guard status == .starting else { return status }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    guard health == .starting, timeoutMs > 0, !Task.isCancelled else {
                        continuation.resume(returning: health)
                        return
                    }
                    waiters[id] = continuation
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(min(timeoutMs, 60_000))) { [weak self] in
                        self?.finishWait(id)
                    }
                }
            }
        } onCancel: { self.finishWait(id) }
    }

    private func finishWait(_ id: UUID) {
        lock.withLock { waiters.removeValue(forKey: id)?.resume(returning: health) }
    }

    private func publish(_ value: TapHealth) {
        health = value
        if value != .starting {
            for waiter in waiters.values { waiter.resume(returning: value) }
            waiters.removeAll()
        }
    }

    private func update(_ callback: TapCallback, to value: TapHealth) {
        lock.withLock {
            guard arm === callback else { return }
            publish(value)
        }
    }

    private var stopHandler: (@Sendable (String) -> Void)? {
        if let signal = leaseSignal { return { reason in signal.revoke(reason) } }
        return _onStop
    }

    private func hotkeyPressed(id: UInt32) {
        let stop = lock.withLock { id == hotKeyID && _state != .idle ? stopHandler : nil }
        stop?("stopped by global hotkey (Ctrl+Opt+Esc)")
    }

    // MARK: - Carbon global hotkey (main thread)

    private func registerHotkeyOnMain(id: UInt32) {
        guard hotKeyRef == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        if eventHandlerRef == nil {
            let box = Unmanaged.passRetained(WeakBox(self))
            let status = InstallEventHandler(
                GetApplicationEventTarget(),
                { _, event, userData in
                    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                    var hk = EventHotKeyID()
                    let err = GetEventParameter(
                        event,
                        EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID),
                        nil,
                        MemoryLayout<EventHotKeyID>.size,
                        nil,
                        &hk
                    )
                    guard err == noErr,
                          hk.signature == InterruptMonitor.hotKeySignature else {
                        return OSStatus(eventNotHandledErr)
                    }
                    let holder = Unmanaged<WeakBox>.fromOpaque(userData).takeUnretainedValue()
                    guard let monitor = holder.owner else { return OSStatus(eventNotHandledErr) }
                    monitor.hotkeyPressed(id: hk.id)
                    return noErr
                },
                1,
                &eventType,
                box.toOpaque(),
                &eventHandlerRef
            )
            if status != noErr {
                box.release()
                lock.withLock { _hotkeyRegistered = false; _hotkeyConflict = true }
                return
            }
            hotKeyBox = box
        }
        let hkID = EventHotKeyID(signature: Self.hotKeySignature, id: id)
        let modifiers = UInt32(controlKey | optionKey)
        let status = RegisterEventHotKey(UInt32(kVK_Escape), modifiers, hkID, GetApplicationEventTarget(), 0, &hotKeyRef)
        lock.withLock {
            _hotkeyRegistered = (status == noErr && hotKeyRef != nil)
            _hotkeyConflict = (status != noErr)
        }
        if status != noErr {
            Diagnostics.write("rcu: could not register Ctrl+Opt+Esc stop hotkey (OSStatus \(status)); another app may hold it\n")
        }
    }

    private func unregisterHotkeyOnMain() {
        if let hk = hotKeyRef {
            UnregisterEventHotKey(hk)
            hotKeyRef = nil
        }
        if let eh = eventHandlerRef {
            RemoveEventHandler(eh)
            eventHandlerRef = nil
        }
        if let box = hotKeyBox {
            box.release()
            hotKeyBox = nil
        }
        lock.withLock {
            _hotkeyRegistered = false
            _hotkeyConflict = false
        }
    }

    // MARK: - Passive preflight-only CGEventTap (dedicated run loop)

    private func startTap(_ callback: TapCallback) {
        let thread = Thread { [backend] in
            defer { withExtendedLifetime(callback) {} }
            guard callback.owner?.isCurrent(callback) == true else { return }
            guard let port = backend.create(callback) else {
                callback.owner?.update(callback, to: .degraded)
                return
            }
            defer { backend.invalidate(port) }
            guard let source = backend.source(port), let loop = CFRunLoopGetCurrent() else {
                callback.owner?.update(callback, to: .degraded)
                return
            }
            CFRunLoopAddSource(loop, source, .commonModes)
            defer { CFRunLoopRemoveSource(loop, source, .commonModes) }
            guard callback.owner?.isCurrent(callback) == true else { return }
            guard CFRunLoopContainsSource(loop, source, .commonModes), backend.enable(port) else {
                callback.owner?.update(callback, to: .degraded)
                return
            }
            guard callback.owner?.installed(callback, port: port, loop: loop) == true else { return }
            CFRunLoopRun()
            callback.owner?.ended(callback)
        }
        thread.name = "rcu.interrupt-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func isCurrent(_ callback: TapCallback) -> Bool { lock.withLock { arm === callback } }

    private func installed(_ callback: TapCallback, port: CFMachPort, loop: CFRunLoop) -> Bool {
        lock.withLock {
            guard arm === callback else { return false }
            tapPort = port
            tapRunLoop = loop
            publish(.active)
            return true
        }
    }

    private func ended(_ callback: TapCallback) {
        lock.withLock {
            guard arm === callback else { return }
            tapPort = nil
            tapRunLoop = nil
            publish(.degraded)
        }
    }

    private static func stopLoop(_ loop: CFRunLoop?) {
        guard let loop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(loop) }
        CFRunLoopWakeUp(loop)
    }

    fileprivate func handleTapEvent(_ callback: TapCallback, type: CGEventType, sourceUserData: Int64, keyCode: Int64) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let port = lock.withLock { () -> CFMachPort? in
                guard arm === callback, let tapPort else { return nil }
                detector.reset()
                publish(.degraded)
                return tapPort
            }
            if let port, backend.enable(port) { update(callback, to: .active) }
            return
        }
        let kind = Self.classifyTapEvent(type: type, sourceUserData: sourceUserData, ownNonce: ownNonce)
        let action: (@Sendable () -> Void)? = lock.withLock {
            guard arm === callback, tapPort != nil else { return nil }
            switch kind {
            case .ignored:
                return nil
            case .hardwarePointer:
                UserPresence.noteTapHardwarePointer()
                return _onHardwarePointer
            case .keyDown:
                UserPresence.noteTapKey()
                guard keyCode == Int64(kVK_Escape),
                      InterruptPolicy.shouldTriggerDoubleEscape(state: _state, allowInLive: allowInLive) else {
                    detector.reset()
                    return nil
                }
                guard detector.recordEscape(at: UserPresence.now()), let stop = stopHandler else { return nil }
                return { stop("stopped by double-Escape") }
            }
        }
        action?()
    }
}
