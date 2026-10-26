import CoreGraphics
import Foundation
import RCUCore

/// Low-latency CGEvent synthesis. All posting happens on one serial queue so long paced drags never block
/// Swift's cooperative thread pool. A batch belongs to one operation: once that operation's permission is revoked no
/// further content event is posted (queued batches never start), and keys and buttons it holds are always released.
final class EventPoster: @unchecked Sendable {
    enum Target {
        case hid
        case session
        case process(pid_t)
    }

    typealias Sink = @Sendable (CGEvent, Target) -> Void

    static let shared = EventPoster()
    private let source: CGEventSource
    private let queue: DispatchQueue
    private let sink: Sink
    // State of the batch being run; touched only on `queue`.
    private var signal: OperationSignal?
    private var heldButtons: [UInt32: (type: CGEventType, button: CGMouseButton, point: ScreenPoint, target: Target, window: CGWindowID?)] = [:]
    private var heldKeys: [CGKeyCode: Target] = [:]

    init(sink: Sink? = nil, label: String = "rcu.input") {
        source = CGEventSource(stateID: .privateState)!
        source.localEventsSuppressionInterval = 0
        queue = DispatchQueue(label: label, qos: .userInteractive)
        self.sink = sink ?? Self.post
    }

    private static func post(_ e: CGEvent, _ target: Target) {
        switch target {
        case .hid:
            UserPresence.noteOwnInput()
            if e.type == .keyDown { UserPresence.noteOwnKeyDown() }
            e.post(tap: .cghidEventTap)
        case .session:
            UserPresence.noteOwnInput()
            e.post(tap: .cgSessionEventTap)
        case .process(let pid): Background.post(e, to: pid)
        }
    }

    /// Runs one batch for the current operation. `validate` runs on the input queue immediately before the first
    /// event, the last moment at which the destination can still be checked.
    func run<T: Sendable>(signal: OperationSignal? = OperationContext.current?.signal, validate: (@Sendable () throws -> Void)? = nil,
                          _ work: @escaping @Sendable (EventPoster) throws -> T) async throws -> T {
        try signal?.begin()
        return try await withCheckedThrowingContinuation { c in
            queue.async {
                self.signal = signal
                let r = Result {
                    try self.checkpoint()
                    try validate?()
                    return try work(self)
                }
                // A batch that stops early never leaves a key or button down (deliberate holds across batches stay).
                if case .failure = r { self.releaseHeld() }
                self.signal = nil
                signal?.end()
                c.resume(with: r)
            }
        }
    }

    /// Releases a held key. Always allowed, even after the operation that pressed it lost its permission.
    func releaseKey(_ combo: KeyCombo, fallback: Target) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                let target = KeyMap.shared.stroke(for: combo).flatMap { self.heldKeys[$0.keyCode] } ?? fallback
                c.resume(with: Result { try self.key(combo, target: target, phase: .up) })
            }
        }
    }

    /// Throws once the batch's operation may no longer act.
    func checkpoint() throws {
        if let r = signal?.revocationReason { throw DesktopError.cancelled(r) }
    }

    var isRevoked: Bool { signal?.isRevoked ?? false }

    private func releaseHeld() {
        for (_, b) in heldButtons {
            let up: CGEventType = b.button == .left ? .leftMouseUp : b.button == .right ? .rightMouseUp : .otherMouseUp
            emitMouse(up, b.point, b.button, clicks: 1, flags: [], target: b.target, windowId: b.window)
        }
        heldButtons.removeAll()
        for (code, target) in heldKeys {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
            e?.flags = []
            if let e { sink(e, target) }
        }
        heldKeys.removeAll()
    }

    private static func isRelease(_ t: CGEventType) -> Bool { [.leftMouseUp, .rightMouseUp, .otherMouseUp].contains(t) }

    private static func types(_ button: MouseButton) -> (down: CGEventType, up: CGEventType, drag: CGEventType, cg: CGMouseButton) {
        switch button {
        case .left: return (.leftMouseDown, .leftMouseUp, .leftMouseDragged, .left)
        case .right: return (.rightMouseDown, .rightMouseUp, .rightMouseDragged, .right)
        case .middle: return (.otherMouseDown, .otherMouseUp, .otherMouseDragged, .center)
        }
    }

    private func mouse(_ type: CGEventType, _ p: ScreenPoint, _ button: CGMouseButton, clicks: Int64, flags: CGEventFlags,
                       target: Target, windowId: CGWindowID? = nil) throws {
        if !Self.isRelease(type) { try checkpoint() }
        emitMouse(type, p, button, clicks: clicks, flags: flags, target: target, windowId: windowId)
    }

    private func emitMouse(_ type: CGEventType, _ p: ScreenPoint, _ button: CGMouseButton, clicks: Int64, flags: CGEventFlags,
                           target: Target, windowId: CGWindowID?) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: CGPoint(x: p.x, y: p.y), mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: clicks)
        if !flags.isEmpty { e.flags = flags }
        if let windowId {
            e.setIntegerValueField(CGEventField(rawValue: 91)!, value: Int64(windowId))
            e.setIntegerValueField(CGEventField(rawValue: 92)!, value: Int64(windowId))
        }
        let key = button.rawValue
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: heldButtons[key] = (type, button, p, target, windowId)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: heldButtons[key]?.point = p
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: heldButtons[key] = nil
        default: break
        }
        sink(e, target)
    }

    private func keyEvent(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, target: Target) throws {
        if down { try checkpoint() }
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        e.flags = flags
        if down { heldKeys[code] = target } else { heldKeys[code] = nil }
        sink(e, target)
    }

    private func modifierEvents(_ mods: Set<Modifier>, down: Bool, target: Target) throws -> CGEventFlags {
        var current = CGEventFlags()
        let order: [Modifier] = [.control, .option, .shift, .command, .function]
        for m in (down ? order : order.reversed()) where mods.contains(m) {
            guard let code = KeyMap.modifierKeys[m] else { continue }
            if down { current.insert(KeyMap.flags([m])) }
            try keyEvent(code, down: down, flags: down ? current : KeyMap.flags(mods.subtracting([m])), target: target)
            usleep(1500)
        }
        return KeyMap.flags(mods)
    }

    func move(_ p: ScreenPoint, target: Target = .hid) throws {
        try mouse(.mouseMoved, p, .left, clicks: 0, flags: [], target: target)
    }

    func click(_ p: ScreenPoint, button: MouseButton, count: Int, modifiers: Set<Modifier>, target: Target, windowId: CGWindowID? = nil) throws {
        let t = Self.types(button)
        let flags = try modifierEvents(modifiers, down: true, target: target)
        try mouse(.mouseMoved, p, t.cg, clicks: 0, flags: flags, target: target, windowId: windowId)
        for n in 1...max(1, count) {
            try mouse(t.down, p, t.cg, clicks: Int64(n), flags: flags, target: target, windowId: windowId)
            usleep(1000)
            try mouse(t.up, p, t.cg, clicks: Int64(n), flags: flags, target: target, windowId: windowId)
            if n < count { usleep(30_000) }
        }
        _ = try modifierEvents(modifiers, down: false, target: target)
    }

    /// macOS coalesces synthetic mouse moves to one per display refresh, so lossless drags send one point per frame.
    static var refreshPacingMicros: Int {
        let rate = CGDisplayCopyDisplayMode(CGMainDisplayID())?.refreshRate ?? 60
        return Int(1_000_000 / (rate > 0 ? rate : 60)) + 150
    }

    /// Throws `userBusy` (after releasing the button) when the person moves the mouse or types during a foreground drag,
    /// and `cancelled` (after releasing it) when the operation loses its permission mid-drag.
    func drag(_ points: [ScreenPoint], pacingMicros: Int?, button: MouseButton, modifiers: Set<Modifier>, target: Target,
              windowId: CGWindowID? = nil) throws {
        guard let first = points.first else { return }
        let pacing = UInt64(pacingMicros ?? Self.refreshPacingMicros)
        let t = Self.types(button)
        let flags = try modifierEvents(modifiers, down: true, target: target)
        try mouse(.mouseMoved, first, t.cg, clicks: 0, flags: flags, target: target, windowId: windowId)
        try mouse(t.down, first, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
        var deadline = DispatchTime.now().uptimeNanoseconds
        let watch: Bool = { if case .hid = target { return UserPresence.enabled }; return false }()
        let dragStart = UserPresence.now()
        var last = first, previous = first
        for p in points.dropFirst() {
            if pacing > 0 {
                deadline += pacing * 1000
                let now = DispatchTime.now().uptimeNanoseconds
                if deadline > now { usleep(UInt32((deadline - now) / 1000)) }
            }
            // The cursor may still be one frame behind, so it must lie near the last posted segment.
            if watch, let c = UserPresence.cursor() {
                let off = Self.distance(ScreenPoint(x: c.x, y: c.y), previous, last)
                let typed = UserPresence.foreignKeyPress(since: dragStart)
                if off > 3 || typed {
                    try mouse(t.up, last, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
                    _ = try? modifierEvents(modifiers, down: false, target: target)
                    throw DesktopError.userBusy(String(format: "the %@ was used during a drag (cursor %.1f pt off the path); it stopped after releasing the button",
                                                       typed ? "keyboard" : "mouse", off))
                }
            }
            try mouse(t.drag, p, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
            previous = last
            last = p
        }
        if pacing > 0 { usleep(UInt32(pacing)) }
        try mouse(t.up, points.last!, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
        _ = try modifierEvents(modifiers, down: false, target: target)
    }

    static func distance(_ p: ScreenPoint, _ a: ScreenPoint, _ b: ScreenPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        let t = len2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    func scroll(_ p: ScreenPoint, dx: Double, dy: Double, target: Target) throws {
        try move(p, target: target)
        try checkpoint()
        let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0)
        e?.location = CGPoint(x: p.x, y: p.y)
        if let e { sink(e, target) }
    }

    func key(_ combo: KeyCombo, target: Target, phase: KeyPhase = .press) throws {
        guard let stroke = KeyMap.shared.stroke(for: combo) else {
            if combo.modifiers.isEmpty, combo.key.count == 1 { try type(combo.key, target: target); return }
            throw DesktopError.unsupported("no key for '\(combo)' on the current keyboard layout")
        }
        if phase != .up {
            let flags = try modifierEvents(stroke.modifiers, down: true, target: target)
            try keyEvent(stroke.keyCode, down: true, flags: flags, target: target)
        }
        if phase == .press { usleep(1500) }
        if phase != .down {
            try keyEvent(stroke.keyCode, down: false, flags: KeyMap.flags(stroke.modifiers), target: target)
            usleep(1000)
            _ = try modifierEvents(stroke.modifiers, down: false, target: target)
        }
    }

    enum KeyPhase { case press, down, up }

    /// Types `text` as Unicode key events carrying up to `perEvent` characters each (whole characters, never a split
    /// surrogate pair or combining sequence).
    func type(_ text: String, target: Target, perEvent: Int = 20) throws {
        var pending: [Character] = []
        func flush() throws {
            guard !pending.isEmpty else { return }
            try checkpoint()
            var chunk = Array(String(pending).utf16)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                if let e { sink(e, target) }
            }
            usleep(perEvent == 1 ? 1500 : 2000)
            pending.removeAll()
        }
        for c in text {
            pending.append(c)
            if pending.count >= perEvent { try flush() }
        }
        try flush()
    }
}
