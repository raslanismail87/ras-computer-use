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

/// Manages the dedicated global stop hotkey (`Ctrl+Opt+Esc`, Carbon `RegisterEventHotKey` on the main thread) and an
/// optional passive `.listenOnly` `CGEventTap` for foreground-only double-Escape (armed strictly when
/// `CGPreflightListenEventAccess()` is already `true` — never triggers a new permission prompt).
/// Completely independent of `StageController` so cursor-off sessions still have an immediate Stop hotkey.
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
             .leftMouseDown, .rightMouseDown, .scrollWheel:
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

    // Dedicated passive event-tap thread state
    private var tapGeneration: UInt64 = 0
    nonisolated(unsafe) private var tapPort: CFMachPort?
    nonisolated(unsafe) private var tapRunLoop: CFRunLoop?

    private static let hotKeySignature: OSType = 0x5243_5553 // 'RCUS'
    private static let hotKeyID: UInt32 = 1

    public init(ownNonce: Int64? = nil, allowInLive: Bool = false) {
        self.ownNonce = ownNonce ?? EventPoster.sessionNonce
        self.allowInLive = allowInLive
    }

    deinit {
        stopTap()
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

    public func setState(_ next: InterruptPolicy.ExecutionState) {
        let (prev, changed) = lock.withLock { () -> (InterruptPolicy.ExecutionState, Bool) in
            let old = _state
            _state = next
            if next == .idle { detector.reset() }
            return (old, old != next)
        }
        guard changed else { return }
        let wantHotkey = InterruptPolicy.shouldRegisterGlobalHotkey(state: next)
        let hadHotkey = InterruptPolicy.shouldRegisterGlobalHotkey(state: prev)
        if wantHotkey != hadHotkey {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if wantHotkey { self.registerHotkeyOnMain() } else { self.unregisterHotkeyOnMain() }
            }
        }
        let wantTap = InterruptPolicy.shouldTriggerDoubleEscape(state: next, allowInLive: allowInLive)
        if wantTap {
            startTapIfPermitted()
        } else if !wantTap && InterruptPolicy.shouldTriggerDoubleEscape(state: prev, allowInLive: allowInLive) {
            stopTap()
        }
    }

    public func stopAll() {
        setState(.idle)
        stopTap()
    }

    // MARK: - Carbon global hotkey (main thread)

    private func registerHotkeyOnMain() {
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
                          hk.signature == InterruptMonitor.hotKeySignature,
                          hk.id == InterruptMonitor.hotKeyID else {
                        return OSStatus(eventNotHandledErr)
                    }
                    let holder = Unmanaged<WeakBox>.fromOpaque(userData).takeUnretainedValue()
                    guard let monitor = holder.owner else { return OSStatus(eventNotHandledErr) }
                    monitor.triggerStop(reason: "stopped by global hotkey (Ctrl+Opt+Esc)")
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
        let hkID = EventHotKeyID(signature: Self.hotKeySignature, id: Self.hotKeyID)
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

    private func startTapIfPermitted() {
        // Strictly preflight-only: never call CGRequestListenEventAccess() so enabling the cursor never prompts.
        guard CGPreflightListenEventAccess() else { return }
        let myGen: UInt64? = lock.withLock {
            guard tapPort == nil else { return nil }
            tapGeneration &+= 1
            return tapGeneration
        }
        guard let myGen else { return }

        let thread = Thread { [weak self] in
            // Complete creation, source installation, and tap enabling BEFORE publishing `tapPort`/`tapRunLoop`,
            // and release the strong reference to `self` before entering `CFRunLoopRun()` (R2-26).
            struct InstalledTap {
                let port: CFMachPort
                let source: CFRunLoopSource?
                let box: Unmanaged<WeakBox>
            }
            let installed: InstalledTap? = { [weak self] in
                guard let self else { return nil }
                let stillWanted: Bool = self.lock.withLock {
                    self.tapGeneration == myGen
                        && self.tapPort == nil
                        && InterruptPolicy.shouldTriggerDoubleEscape(state: self._state, allowInLive: self.allowInLive)
                }
                guard stillWanted else { return nil }
                let watchedTypes: [CGEventType] = [
                    .keyDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged,
                    .otherMouseDragged, .leftMouseDown, .rightMouseDown, .scrollWheel,
                ]
                let mask = watchedTypes.reduce(CGEventMask(0)) { $0 | CGEventMask(1 << $1.rawValue) }
                let box = Unmanaged.passRetained(WeakBox(self))
                guard let port = CGEvent.tapCreate(
                    tap: .cgSessionEventTap,
                    place: .headInsertEventTap,
                    options: .listenOnly,
                    eventsOfInterest: mask,
                    callback: { _, type, event, userInfo in
                        guard let userInfo else { return Unmanaged.passUnretained(event) }
                        let holder = Unmanaged<WeakBox>.fromOpaque(userInfo).takeUnretainedValue()
                        holder.owner?.handleTapEvent(type: type, event: event)
                        return Unmanaged.passUnretained(event)
                    },
                    userInfo: box.toOpaque()
                ) else {
                    box.release()
                    return nil
                }
                let rl = CFRunLoopGetCurrent()
                let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
                if let source { CFRunLoopAddSource(rl, source, .commonModes) }
                CGEvent.tapEnable(tap: port, enable: true)
                let keep: Bool = self.lock.withLock {
                    guard self.tapGeneration == myGen,
                          self.tapPort == nil,
                          InterruptPolicy.shouldTriggerDoubleEscape(state: self._state, allowInLive: self.allowInLive) else {
                        return false
                    }
                    self.tapPort = port
                    self.tapRunLoop = rl
                    return true
                }
                if !keep {
                    CGEvent.tapEnable(tap: port, enable: false)
                    if let source { CFRunLoopRemoveSource(rl, source, .commonModes) }
                    CFMachPortInvalidate(port)
                    box.release()
                    return nil
                }
                return InstalledTap(port: port, source: source, box: box)
            }()
            guard let installed else { return }
            let rl = CFRunLoopGetCurrent()
            CFRunLoopRun()
            CGEvent.tapEnable(tap: installed.port, enable: false)
            if let source = installed.source { CFRunLoopRemoveSource(rl, source, .commonModes) }
            CFMachPortInvalidate(installed.port)
            if let owner = self {
                owner.lock.withLock {
                    if owner.tapPort === installed.port {
                        owner.tapPort = nil
                        owner.tapRunLoop = nil
                    }
                }
            }
            installed.box.release()
        }
        thread.name = "rcu.interrupt-tap"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func stopTap() {
        let (port, rl) = lock.withLock { () -> (CFMachPort?, CFRunLoop?) in
            tapGeneration &+= 1
            defer { tapPort = nil; tapRunLoop = nil }
            return (tapPort, tapRunLoop)
        }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let rl {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(rl)
            }
            CFRunLoopStop(rl)
            CFRunLoopWakeUp(rl)
        }
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = lock.withLock({ tapPort }) { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        let kind = Self.classifyTapEvent(
            type: type,
            sourceUserData: event.getIntegerValueField(.eventSourceUserData),
            ownNonce: ownNonce
        )
        if kind == .hardwarePointer {
            UserPresence.noteTapHardwarePointer()
            lock.withLock { _onHardwarePointer }?()
            return
        }
        guard kind == .keyDown else { return }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard keyCode == Int64(kVK_Escape) else {
            lock.withLock { detector.reset() }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let shouldFire: Bool = lock.withLock {
            guard InterruptPolicy.shouldTriggerDoubleEscape(state: _state, allowInLive: allowInLive) else {
                detector.reset()
                return false
            }
            return detector.recordEscape(at: now)
        }
        if shouldFire {
            triggerStop(reason: "stopped by double-Escape")
        }
    }

    private func triggerStop(reason: String) {
        let cb = lock.withLock { _onStop }
        cb?(reason)
    }
}
