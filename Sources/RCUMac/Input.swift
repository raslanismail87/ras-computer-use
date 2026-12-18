import AppKit
import CoreGraphics
import Darwin.Mach
import Foundation
import RCUCore

/// Low-latency CGEvent synthesis. All posting happens on one serial queue so long paced drags never block
/// Swift's cooperative thread pool. A batch belongs to one operation: once that operation's permission is revoked no
/// further content event is posted (queued batches never start), and keys and buttons it holds are always released.
final class EventPoster: @unchecked Sendable {
    enum Target {
        case hid
        case process(pid_t)
        /// One window of a process: pointer events reach it wherever it is on screen, and the cursor stays where it is.
        case window(pid_t, CGWindowID)
    }

    typealias Sink = @Sendable (CGEvent, Target) -> Void

    static let shared = EventPoster()
    private let source: CGEventSource
    private let queue: DispatchQueue
    private let sink: Sink
    private let usesLiveSink: Bool
    // State of the batch being run; touched only on `queue`.
    private var signal: OperationSignal?
    private var heldButtons: [UInt32: (type: CGEventType, button: CGMouseButton, point: ScreenPoint, target: Target, window: CGWindowID?)] = [:]
    private var heldKeys: [CGKeyCode: Target] = [:]
    /// Modifiers a `keydown` holds across batches: every event sent meanwhile carries them, as with a key held by hand.
    private var heldModifiers: Set<Modifier> = []
    /// Where a pen was announced and not yet withdrawn.
    private var penNear: (point: ScreenPoint, target: Target, window: CGWindowID?)?
    /// Previous pointer position in the current batch, for computing `kCGMouseEventDeltaX/Y` (Blender/OpenGL).
    private var lastMousePoint: ScreenPoint?
    /// The device id our pen events carry (an app accepts pen points only from a device that announced itself).
    static let penDevice: Int64 = 0x5243
    /// Random per-process nonce written to `eventSourceUserData` so a passive `.listenOnly` `CGEventTap` can tell
    /// our own synthetic events apart from hardware input.
    public static let sessionNonce: Int64 = {
        var bytes: Int64 = 0
        arc4random_buf(&bytes, MemoryLayout<Int64>.size)
        return bytes == 0 ? 0x5243_5501 : bytes
    }()

    init(sink: Sink? = nil, label: String = "rcu.input") {
        source = CGEventSource(stateID: .privateState)!
        source.localEventsSuppressionInterval = 0
        queue = DispatchQueue(label: label, qos: .userInteractive)
        self.usesLiveSink = sink == nil
        self.sink = sink ?? Self.post
        let env = ProcessInfo.processInfo.environment
        self.humanGlideEnabled = (sink == nil) && env["RCU_BENCH"] != "1" && env["CI"] == nil && env["RCU_HUMAN_GLIDE"] != "0"
    }

    /// When true on foreground (`.hid`) delivery with `strokeFloorMicros > 0`, glides the pointer along a fast
    /// minimum-jerk arc before clicks, drags, moves, and between strokes instead of teleporting. Disabled automatically
    /// for custom test sinks, `RCU_BENCH=1`, `CI`, or `RCU_HUMAN_GLIDE=0`.
    var humanGlideEnabled: Bool = false
    /// Reads the live system cursor as the origin for foreground glides; replaced in tests.
    var currentCursor: @Sendable () -> ScreenPoint? = {
        UserPresence.cursor().map { ScreenPoint(x: $0.x, y: $0.y) }
    }

    private static func post(_ e: CGEvent, _ target: Target) {
        e.setIntegerValueField(.eventSourceUserData, value: sessionNonce)
        switch target {
        case .hid:
            // Final-delivery guard: `strict_background` forbids posting new HID events (allow only key/button releases for cleanup).
            let isRelease = e.type == .keyUp || e.type == .leftMouseUp || e.type == .rightMouseUp || e.type == .otherMouseUp
            if !isRelease, AttentionGate.active?.policy == .strictBackground {
                return
            }
            UserPresence.noteOwnInput()
            if e.type == .keyDown { UserPresence.noteOwnKeyDown() }
            e.post(tap: .cghidEventTap)
        case .process(let pid): Background.post(e, to: pid)
        case .window(let pid, let id):
            if !Background.post(e, to: pid, window: id) {
                Background.noteUnaddressed()
                Background.post(e, to: pid)
            }
        }
    }

    /// Posts a single Escape key press through the guarded HID sink for menu cleanup, enforcing cancellation,
    /// `strict_background`, frontmost ownership, and the synthetic `sessionNonce` (R3-13).
    func postGuardedHIDEscape(pid: pid_t,
                              signal: OperationSignal? = OperationContext.current?.signal,
                              attention: AttentionGate? = AttentionGate.active) -> Bool {
        guard signal?.isRevoked != true,
              attention?.policy != .strictBackground,
              Apps.isFrontmost(pid),
              let code = KeyMap.named["escape"] else { return false }
        return queue.sync {
            guard signal?.isRevoked != true,
                  attention?.policy != .strictBackground,
                  Apps.isFrontmost(pid) else { return false }
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
                if down && (signal?.isRevoked == true || attention?.policy == .strictBackground) { return false }
                e.setIntegerValueField(.eventSourceUserData, value: Self.sessionNonce)
                UserPresence.noteOwnInput()
                if down { UserPresence.noteOwnKeyDown() }
                e.post(tap: .cghidEventTap)
            }
            usleep(20_000)
            return true
        }
    }

    /// Runs one batch for the current operation. `validate` runs on the input queue immediately before the first
    /// event, the last moment at which the destination can still be checked.
    func run<T: Sendable>(signal: OperationSignal? = OperationContext.current?.signal,
                          attention: AttentionGate? = AttentionGate.active,
                          validate: (@Sendable () throws -> Void)? = nil,
                          _ work: @escaping @Sendable (EventPoster) throws -> T) async throws -> T {
        try signal?.begin()
        return try await withCheckedThrowingContinuation { c in
            queue.async {
                self.signal = signal
                self.lastMousePoint = nil
                let r = AttentionGate.$current.withValue(attention) {
                    Result {
                        try self.checkpoint()
                        try validate?()
                        return try work(self)
                    }
                }
                // A batch that stops early releases all currently held buttons and keys so nothing sticks down.
                if case .failure = r { self.releaseHeld() }
                self.lastMousePoint = nil
                self.signal = nil
                signal?.end()
                c.resume(with: r)
            }
        }
    }

    /// Releases a held key where it was pressed (`fallback` when it is not held). Always allowed, even after the
    /// operation that pressed it lost its permission.
    func releaseKey(_ combo: KeyCombo, fallback: Target) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                let code = KeyMap.modifier(named: combo.key).flatMap { KeyMap.modifierKeys[$0] } ?? KeyMap.shared.stroke(for: combo)?.keyCode
                let target = code.flatMap { self.heldKeys[$0] } ?? fallback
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
        heldModifiers.removeAll()
        if let pen = penNear { proximity(entering: false, at: pen.point, target: pen.target, windowId: pen.window) }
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
                       target: Target, windowId: CGWindowID? = nil, pressure: Double? = nil,
                       tiltX: Double? = nil, tiltY: Double? = nil, rotation: Double? = nil) throws {
        if !Self.isRelease(type) { try checkpoint() }
        emitMouse(type, p, button, clicks: clicks, flags: flags, target: target, windowId: windowId,
                  pressure: pressure, tiltX: tiltX, tiltY: tiltY, rotation: rotation)
    }

    /// A pointer event for a process goes to its window when one is known (see `Background.post(_:to:window:)`).
    private static func destination(_ target: Target, _ windowId: CGWindowID?) -> Target {
        if case .process(let pid) = target, let windowId, Background.canAddressWindows { return .window(pid, windowId) }
        return target
    }

    private static func stamp(_ e: CGEvent) { e.timestamp = CGEventTimestamp(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }

    /// `pressure` (or stylus `tiltX`/`tiltY`/`rotation`) makes the event a pen point (apps read stroke width, tilt,
    /// barrel rotation, and opacity from it).
    private func emitMouse(_ type: CGEventType, _ p: ScreenPoint, _ button: CGMouseButton, clicks: Int64, flags: CGEventFlags,
                           target: Target, windowId: CGWindowID?, pressure: Double? = nil,
                           tiltX: Double? = nil, tiltY: Double? = nil, rotation: Double? = nil) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: CGPoint(x: p.x, y: p.y), mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: clicks)
        e.flags = flags.union(KeyMap.flags(heldModifiers))
        if let prev = lastMousePoint,
           [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(type) {
            e.setIntegerValueField(.mouseEventDeltaX, value: Int64((p.x - prev.x).rounded()))
            e.setIntegerValueField(.mouseEventDeltaY, value: Int64((p.y - prev.y).rounded()))
        } else {
            e.setIntegerValueField(.mouseEventDeltaX, value: 0)
            e.setIntegerValueField(.mouseEventDeltaY, value: 0)
        }
        lastMousePoint = p
        if let windowId {
            e.setIntegerValueField(CGEventField(rawValue: 91)!, value: Int64(windowId))
            e.setIntegerValueField(CGEventField(rawValue: 92)!, value: Int64(windowId))
        }
        let isPen = pressure != nil || tiltX != nil || tiltY != nil || rotation != nil
        if isPen {
            let value = min(1, max(0, pressure ?? (Self.isRelease(type) ? 0.0 : 1.0)))
            let tx = min(1.0, max(-1.0, tiltX ?? 0.0))
            let ty = min(1.0, max(-1.0, tiltY ?? 0.0))
            let rot: Double
            if let rawRot = rotation, rawRot.isFinite {
                let r = rawRot.truncatingRemainder(dividingBy: 360.0)
                rot = r < 0 ? r + 360.0 : r
            } else {
                rot = 0.0
            }
            let buttonsMask: Int64
            switch type {
            case .leftMouseDown, .leftMouseDragged: buttonsMask = 1
            case .rightMouseDown, .rightMouseDragged: buttonsMask = 2
            case .otherMouseDown, .otherMouseDragged: buttonsMask = 4
            default: buttonsMask = 0
            }
            e.setIntegerValueField(.mouseEventSubtype, value: 1)
            e.setIntegerValueField(.tabletEventDeviceID, value: Self.penDevice)
            e.setDoubleValueField(.mouseEventPressure, value: value)
            e.setDoubleValueField(.tabletEventPointPressure, value: value)
            // Verified macOS tablet fields: tip-down button mask (field 18, bit 1 required by Qt), tilt (20, 21),
            // and rotation (22). Leave subpixel `event.location` / window-local record coords intact instead of
            // overwriting with raw integer screen-space `tabletEventPointX/Y`.
            e.setIntegerValueField(.tabletEventPointButtons, value: buttonsMask)
            e.setDoubleValueField(.tabletEventTiltX, value: tx)
            e.setDoubleValueField(.tabletEventTiltY, value: ty)
            e.setDoubleValueField(.tabletEventRotation, value: rot)
        }
        Self.stamp(e)
        let target = Self.destination(target, windowId)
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
        e.flags = flags.union(KeyMap.flags(heldModifiers))
        if down { heldKeys[code] = target } else { heldKeys[code] = nil }
        sink(e, target)
    }

    /// An event that changes nothing: the modifier keys as they are. An app handles it as it handles any event, and
    /// does at its end what it does at the end of every event (see `MacDesktop.endEvent`). `physical` adds the keys
    /// the person is holding, for an app that is in front and sees the real keyboard: the event must not read there
    /// as their release.
    func idle(target: Target, physical: Bool = false) throws {
        try checkpoint()
        guard let e = CGEvent(source: source) else { return }
        e.type = .flagsChanged
        e.flags = KeyMap.flags(heldModifiers).union(physical ? Self.physicalModifiers() : [])
        sink(e, target)
    }

    /// Modifier keys the person is holding on the real keyboard. An app asks the system for them while it handles a
    /// click or a drag, whatever the event itself carries: a canvas takes a drag with Shift down as "resize the brush"
    /// and one with Command down as "pick a colour", so a capital letter typed elsewhere would change what a stroke does.
    static func physicalModifiers() -> CGEventFlags {
        CGEventSource.flagsState(.hidSystemState).intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand])
    }

    /// Whether a modifier is physically held; replaced in tests.
    var modifierHeldByPerson: @Sendable () -> Bool = { !EventPoster.physicalModifiers().isEmpty }

    /// Holds a gesture for another app's window back (bounded) while the person holds a modifier key. Input for the
    /// frontmost app already waits for the person to pause.
    private func awaitFreeModifiers(_ target: Target, upToMicros limit: Int) {
        if case .hid = target { return }
        var waited = 0
        while waited < limit, !isRevoked, modifierHeldByPerson() {
            usleep(4000)
            waited += 4000
        }
    }

    private func modifierEvents(_ mods: Set<Modifier>, down: Bool, target: Target) throws -> CGEventFlags {
        var current = CGEventFlags()
        var remaining = mods
        let order: [Modifier] = [.control, .option, .shift, .command, .function]
        for m in (down ? order : order.reversed()) where mods.contains(m) {
            guard let code = KeyMap.modifierKeys[m] else { continue }
            if down { current.insert(KeyMap.flags([m])) } else { remaining.remove(m) }
            // A release carries the modifiers that are still down, never one released before it.
            try keyEvent(code, down: down, flags: down ? current : KeyMap.flags(remaining), target: target)
            usleep(1500)
        }
        return KeyMap.flags(mods)
    }

    func move(_ p: ScreenPoint, target: Target = .hid, onGlidePoint: (@Sendable (ScreenPoint) -> Void)? = nil) throws {
        if shouldGlide(target), let cur = currentCursor() {
            let stepUs = UInt64(max(1, strokeFloorMicros))
            let began = UserPresence.now()
            var deadline = DispatchTime.now().uptimeNanoseconds
            if try glide(from: cur, to: p, flags: [], target: target, seed: 17, began: began,
                         allowOvershoot: usesLiveSink, onGlidePoint: onGlidePoint,
                         pace: { Self.advanceDeadline(&deadline, byMicros: stepUs) }) {
                return
            }
        }
        try mouse(.mouseMoved, p, .left, clicks: 0, flags: [], target: target)
    }

    func click(_ p: ScreenPoint, button: MouseButton, count: Int, modifiers: Set<Modifier>, target: Target,
               windowId: CGWindowID? = nil, targetSize: Double? = nil,
               onGlidePoint: (@Sendable (ScreenPoint) -> Void)? = nil) throws {
        let t = Self.types(button)
        awaitFreeModifiers(target, upToMicros: 600_000)
        let natural = shouldGlide(target)
        var glided = false
        if natural, let cur = currentCursor() {
            let stepUs = UInt64(max(1, strokeFloorMicros))
            let began = UserPresence.now()
            var deadline = DispatchTime.now().uptimeNanoseconds
            // Glide before pressing modifiers so intermediate widgets do not flash hover/modifier previews.
            glided = try glide(from: cur, to: p, flags: [], target: target, seed: 31, began: began,
                               targetSize: targetSize, allowOvershoot: usesLiveSink, onGlidePoint: onGlidePoint,
                               pace: { Self.advanceDeadline(&deadline, byMicros: stepUs) })
        }
        let flags = try modifierEvents(modifiers, down: true, target: target)
        if !glided {
            try mouse(.mouseMoved, p, t.cg, clicks: 0, flags: flags, target: target, windowId: windowId)
        }
        let holdUs: UInt32 = natural ? 10_000 : 1_000
        for n in 1...max(1, count) {
            try mouse(t.down, p, t.cg, clicks: Int64(n), flags: flags, target: target, windowId: windowId)
            usleep(holdUs)
            try mouse(t.up, p, t.cg, clicks: Int64(n), flags: flags, target: target, windowId: windowId)
            if n < count { usleep(30_000) }
        }
        _ = try modifierEvents(modifiers, down: false, target: target)
    }

    private static let machTimebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(max(1, info.numer)), UInt64(max(1, info.denom)))
    }()

    /// Advances `deadline` (in uptime nanoseconds) by `micros` and sleeps with `mach_wait_until` to avoid
    /// `usleep` timer-coalescing drift against 120 Hz displays (resets on overrun).
    static func advanceDeadline(_ deadline: inout UInt64, byMicros micros: UInt64) {
        guard micros > 0 else { return }
        deadline &+= micros &* 1_000
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline > now else { deadline = now; return }
        let deltaNs = deadline - now
        if deltaNs < 50_000 {
            usleep(UInt32(max(1, deltaNs / 1_000)))
            return
        }
        let tb = machTimebase
        let deltaTicks = (deltaNs / tb.numer) &* tb.denom &+ ((deltaNs % tb.numer) &* tb.denom) / tb.numer
        mach_wait_until(mach_absolute_time() &+ deltaTicks)
    }

    /// Detected refresh rate (Hz) for the display containing `point`, falling back to `displayRefreshRateHz`.
    static func displayRefreshRateHz(at point: ScreenPoint) -> Double {
        var displayID: CGDirectDisplayID = 0
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(CGPoint(x: point.x, y: point.y), 1, &displayID, &count) == .success, count > 0,
           let rate = CGDisplayCopyDisplayMode(displayID)?.refreshRate, rate > 0 {
            return rate
        }
        return displayRefreshRateHz
    }

    /// Detected main-display refresh rate in Hz (falls back to 60 Hz when headless/unavailable).
    static var displayRefreshRateHz: Double {
        let rate = CGDisplayCopyDisplayMode(CGMainDisplayID())?.refreshRate ?? 0
        return rate > 0 ? rate : 60.0
    }

    /// macOS coalesces synthetic mouse moves to one per display refresh, so lossless drags send one point per frame.
    static var refreshPacingMicros: Int {
        Int(1_000_000 / displayRefreshRateHz) + 150
    }

    /// Synchronous lock-free feedback hooks for adaptive foreground drag timing and background CoreDrag fail-fast.
    struct DragFeedback: Sendable {
        var isBackground: Bool
        var initialDragChangeCount: Int
        var uiEventCount: @Sendable () -> Int
        var frameSequence: @Sendable () -> UInt64

        static func dragPasteboardCount() -> Int {
            NSPasteboard(name: .drag).changeCount
        }
    }

    /// Throws `userBusy` (after releasing the button) when the person moves the mouse or types during a foreground drag,
    /// and `cancelled` (after releasing it) when the operation loses its permission mid-drag.
    /// When `feedback` is supplied, adapts stationary start-hold/nudge/drop-hover durations using non-blocking
    /// `NSPasteboard(name: .drag).changeCount`, `AXEventCenter.eventCount`, and `WindowPulse.frameSequence` reads,
    /// failing fast in ~50–100 ms if a background drag triggers a macOS CoreDrag session.
    func drag(_ points: [ScreenPoint], pacingMicros: Int?, button: MouseButton, modifiers: Set<Modifier>, target: Target,
              windowId: CGWindowID? = nil, feedback: DragFeedback? = nil,
              onGlidePoint: (@Sendable (ScreenPoint) -> Void)? = nil,
              onTipPoint: (@Sendable (ScreenPoint) -> Void)? = nil) throws {
        guard let first = points.first else { return }
        let pacing = UInt64(pacingMicros ?? Self.refreshPacingMicros)
        let t = Self.types(button)
        awaitFreeModifiers(target, upToMicros: 1_500_000)
        var glided = false
        if shouldGlide(target), let cur = currentCursor() {
            let stepUs = UInt64(max(1, strokeFloorMicros))
            let began = UserPresence.now()
            var glideDeadline = DispatchTime.now().uptimeNanoseconds
            glided = try glide(from: cur, to: first, flags: [], target: target, seed: 47, began: began,
                               allowOvershoot: false, onGlidePoint: onGlidePoint,
                               pace: { Self.advanceDeadline(&glideDeadline, byMicros: stepUs) })
        }
        let flags = try modifierEvents(modifiers, down: true, target: target)
        if !glided {
            try arrive(at: first, from: points.last ?? first, flags: flags, target: target, windowId: windowId) { if pacing > 0 { usleep(UInt32(pacing)) } }
            try mouse(.mouseMoved, first, t.cg, clicks: 0, flags: flags, target: target, windowId: windowId)
        }
        try mouse(t.down, first, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
        var deadline = DispatchTime.now().uptimeNanoseconds
        let watch: Bool = { if case .hid = target { return usesLiveSink && UserPresence.enabled }; return false }()
        let dragStart = UserPresence.now()
        var last = first, previous = first

        func paceTick() {
            Self.advanceDeadline(&deadline, byMicros: pacing)
        }

        func checkUser() throws {
            guard watch else { return }
            if UserPresence.tapHardwarePointer(since: dragStart) {
                try mouse(t.up, last, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
                _ = try? modifierEvents(modifiers, down: false, target: target)
                throw DesktopError.userBusy("the mouse was used during a drag (hardware input detected); it stopped after releasing the button")
            }
            guard let c = UserPresence.cursor() else { return }
            let off = Self.distance(ScreenPoint(x: c.x, y: c.y), previous, last)
            let typed = UserPresence.foreignKeyPress(since: dragStart)
            if off > 3 || typed {
                try mouse(t.up, last, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
                _ = try? modifierEvents(modifiers, down: false, target: target)
                throw DesktopError.userBusy(String(format: "the %@ was used during a drag (cursor %.1f pt off the path); it stopped after releasing the button",
                                                   typed ? "keyboard" : "mouse", off))
            }
        }

        guard let fb = feedback, pacing > 0, points.count >= 16 else {
            for (idx, p) in points.dropFirst().enumerated() {
                paceTick()
                try checkUser()
                try mouse(t.drag, p, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
                if let onTipPoint, (idx & 1) == 1 || idx == points.count - 2 { onTipPoint(p) }
                previous = last
                last = p
            }
            if pacing > 0 { usleep(UInt32(pacing)) }
            try mouse(t.up, points.last!, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
            _ = try modifierEvents(modifiers, down: false, target: target)
            return
        }

        // Partition `points` into stationary start-hold, optional stationary nudge-hold, glide, and stationary drop-hover.
        let endPt = points.last!
        var holdEnd = 1
        while holdEnd < points.count && points[holdEnd] == first { holdEnd += 1 }
        var nudgeEnd = holdEnd
        if holdEnd < points.count {
            let nudgePt = points[holdEnd]
            while nudgeEnd < points.count && points[nudgeEnd] == nudgePt { nudgeEnd += 1 }
        }
        var hoverStart = points.count - 1
        while hoverStart > nudgeEnd && points[hoverStart - 1] == endPt { hoverStart -= 1 }

        let tickMs = max(1.0, Double(pacing) / 1000.0)
        func dragSessionActive() -> Bool { DragFeedback.dragPasteboardCount() != fb.initialDragChangeCount }

        // Phase 1: Start hold at `first` (min ~50 ms, max ~150 ms, breaking early on CoreDrag start).
        let startHoldTicks = holdEnd - 1
        if startHoldTicks > 0 {
            let minTicks = min(startHoldTicks, max(2, Int((50.0 / tickMs).rounded(.up))))
            let maxTicks = min(startHoldTicks, max(minTicks, Int((150.0 / tickMs).rounded(.up))))
            for step in 1...maxTicks {
                paceTick()
                try checkUser()
                try mouse(t.drag, first, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
                if step >= minTicks && dragSessionActive() { break }
            }
        }

        // Phase 2: Nudge hold (min ~40 ms, max ~160 ms; fast CoreDrag fail-fast in background, adaptive break in foreground).
        let nudgeTicks = nudgeEnd - holdEnd
        let startEvents = fb.uiEventCount()
        let startFrames = fb.frameSequence()
        var coreDragStarted = dragSessionActive()
        if nudgeTicks > 0 {
            let nudgePt = points[holdEnd]
            let minTicks = min(nudgeTicks, max(2, Int((40.0 / tickMs).rounded(.up))))
            let maxTicks = min(nudgeTicks, max(minTicks, Int((160.0 / tickMs).rounded(.up))))
            for step in 1...maxTicks {
                paceTick()
                try checkUser()
                try mouse(t.drag, nudgePt, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
                previous = last
                last = nudgePt
                if !coreDragStarted && dragSessionActive() { coreDragStarted = true }
                if fb.isBackground && coreDragStarted {
                    // Balance local responder button state via window-addressed mouseUp only (never touch HID/Escape).
                    try mouse(t.up, last, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
                    _ = try? modifierEvents(modifiers, down: false, target: target)
                    throw DesktopError.failed("drag started a macOS CoreDrag session that cannot complete in the background; retry with foreground: true")
                }
                if !fb.isBackground && step >= minTicks {
                    if coreDragStarted || fb.uiEventCount() > startEvents || fb.frameSequence() > startFrames { break }
                }
            }
        }

        // Phase 3: Interpolated glide from `nudgeEnd` to `hoverStart` (every point delivered).
        for idx in nudgeEnd..<hoverStart {
            let p = points[idx]
            paceTick()
            try checkUser()
            try mouse(t.drag, p, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
            if let onTipPoint, (idx & 1) == 1 || idx == hoverStart - 1 { onTipPoint(p) }
            previous = last
            last = p
        }

        // Phase 4: Destination hover at `endPt`.
        let hoverTicks = points.count - hoverStart
        if hoverTicks > 0 {
            if !coreDragStarted && dragSessionActive() { coreDragStarted = true }
            if fb.isBackground && coreDragStarted {
                try mouse(t.up, last, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
                _ = try? modifierEvents(modifiers, down: false, target: target)
                throw DesktopError.failed("drag started a macOS CoreDrag session that cannot complete in the background; retry with foreground: true")
            }
            let arriveEvents = fb.uiEventCount()
            let arriveFrames = fb.frameSequence()
            var reactedAtTick: Int?
            let settleAfterReactTicks = max(2, Int((100.0 / tickMs).rounded(.up)))
            let tickUs = max(1_000, Int(pacing))
            let minHoverTicks: Int
            let maxHoverTicks: Int
            if fb.isBackground {
                minHoverTicks = min(hoverTicks, max(2, Int((35.0 / tickMs).rounded(.up))))
                maxHoverTicks = min(hoverTicks, max(minHoverTicks, Int((70.0 / tickMs).rounded(.up))))
            } else if coreDragStarted {
                minHoverTicks = min(hoverTicks, max(4, Int((120.0 / tickMs).rounded(.up))))
                maxHoverTicks = min(hoverTicks, max(minHoverTicks, Int((500.0 / tickMs).rounded(.up))))
            } else {
                // In-app foreground drags (Qt/Electron/WebKit/AppKit list/layer/node reorders) need a 1 px arrival
                // micro-move and ~160 ms hover ceiling so drop indicators open cleanly before mouseUp.
                var dx = endPt.x - last.x, dy = endPt.y - last.y
                var len = hypot(dx, dy)
                if len < 1e-6 {
                    dx = endPt.x - first.x
                    dy = endPt.y - first.y
                    len = hypot(dx, dy)
                }
                let ux = len >= 1e-6 ? dx / len : 1.0
                let uy = len >= 1e-6 ? dy / len : 0.0
                let approachPt = ScreenPoint(x: endPt.x - ux, y: endPt.y - uy)
                paceTick()
                try checkUser()
                try mouse(t.drag, approachPt, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
                previous = last
                last = approachPt
                minHoverTicks = min(hoverTicks, max(2, Int((35.0 / tickMs).rounded(.up))))
                maxHoverTicks = max(minHoverTicks, Int((0.16 / Double(tickUs) * 1_000_000).rounded()))
            }
            for step in 1...maxHoverTicks {
                paceTick()
                try checkUser()
                try mouse(t.drag, endPt, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
                previous = last
                last = endPt
                if reactedAtTick == nil && (fb.uiEventCount() > arriveEvents || fb.frameSequence() > arriveFrames) {
                    reactedAtTick = step
                }
                if step >= minHoverTicks, let r = reactedAtTick, step - r >= settleAfterReactTicks { break }
            }
        }

        if pacing > 0 { usleep(UInt32(pacing)) }
        try mouse(t.up, endPt, t.cg, clicks: 1, flags: flags, target: target, windowId: windowId)
        _ = try modifierEvents(modifiers, down: false, target: target)
    }

    static let arrivalSteps = 4
    static let arrivalStride = 8.0
    /// Maximum perpendicular wrist-arc bow (in screen points) for foreground minimum-jerk glides.
    static let maxGlideBowPt = 14.0

    private func shouldGlide(_ target: Target) -> Bool {
        if case .hid = target { return humanGlideEnabled && strokeFloorMicros > 0 }
        return false
    }

    /// Generates points (excluding `from`, ending exactly at `to`) along a fast asymmetric Sigma-Lognormal-inspired
    /// minimum-jerk curve (early peak velocity, longer deceleration tail, Fitts's Law scaling when `targetSize` is
    /// given) with a subtle deterministic perpendicular bow (`<= maxGlideBowPt`). Returns empty when `< 4 pt`.
    /// When `allowOvershoot` is true, roughly 1 in 8 long glides (`>= 180 pt`) softly overshoots by 1.5–3 pt and settles back.
    static func glidePoints(from a: ScreenPoint, to b: ScreenPoint, seed: Int = 0,
                            targetSize: Double? = nil, allowOvershoot: Bool = false) -> [ScreenPoint] {
        let dx = b.x - a.x, dy = b.y - a.y
        let dist = hypot(dx, dy)
        guard dist >= 4.0 else { return [] }
        let baseSteps = Int((sqrt(dist) * 0.75).rounded())
        let steps: Int
        if let targetSize, targetSize.isFinite, targetSize > 0 {
            let fittsBonus = Int((log2(dist / max(4.0, targetSize) + 1.0) * 0.9).rounded())
            steps = max(4, min(26, baseSteps + fittsBonus))
        } else {
            steps = max(3, min(22, baseSteps))
        }
        let hash = (seed &* 2_654_435_761) ^ Int((a.x * 7 + b.y * 13).rounded())
        let sign: Double = (hash & 1) == 0 ? 1.0 : -1.0
        let bowScale = 0.022 + 0.016 * Double(abs(hash >> 1) % 5) / 4.0
        let bow = sign * min(maxGlideBowPt, dist * bowScale)
        let ux = dx / dist, uy = dy / dist
        let nx = -uy, ny = ux
        let doOvershoot = allowOvershoot && dist >= 180.0 && steps >= 10 && (abs(hash >> 4) % 8) == 0
        let overshootPt = doOvershoot ? (1.5 + 1.5 * Double(abs(hash >> 7) % 5) / 4.0) : 0.0
        var pts: [ScreenPoint] = []
        pts.reserveCapacity(steps)
        for i in 1...steps {
            if i == steps {
                pts.append(b)
                continue
            }
            let t = Double(i) / Double(steps)
            // Skew time slightly (`t^0.80`) so peak velocity arrives early (`t ≈ 0.36`) with a longer deceleration tail.
            let u = pow(t, 0.80)
            let s = u * u * u * (10.0 + u * (-15.0 + 6.0 * u))
            var along = dist * s
            if doOvershoot && t > 0.70 {
                // Smooth bump peaking near `t ≈ 0.86` and returning cleanly to 0 at `t = 1`.
                let phase = (t - 0.70) / 0.30
                along += overshootPt * sin(Double.pi * phase)
            }
            let arc = sin(Double.pi * s) * bow
            pts.append(ScreenPoint(x: a.x + ux * along + nx * arc, y: a.y + uy * along + ny * arc))
        }
        return pts
    }

    /// Smoothly moves the foreground pointer from `origin` to `dest` along `glidePoints`, yielding immediately if the
    /// person takes over the mouse/keyboard or the operation is cancelled. Returns true when at least one move was sent.
    private func glide(from origin: ScreenPoint, to dest: ScreenPoint, flags: CGEventFlags, target: Target,
                       seed: Int, began: Double, targetSize: Double? = nil, allowOvershoot: Bool = false,
                       onGlidePoint: (@Sendable (ScreenPoint) -> Void)? = nil,
                       pace: () -> Void) throws -> Bool {
        try checkpoint()
        let pts = Self.glidePoints(from: origin, to: dest, seed: seed, targetSize: targetSize, allowOvershoot: allowOvershoot)
        guard !pts.isEmpty else { return false }
        let watch = usesLiveSink && UserPresence.enabled
        var beforePrev = origin, previous = origin, last = origin
        for (i, p) in pts.enumerated() {
            try checkpoint()
            if watch {
                if UserPresence.tapHardwarePointer(since: began) {
                    releaseHeld()
                    throw DesktopError.userBusy("the mouse was used while moving the pointer (hardware input detected)")
                }
                if let c = UserPresence.cursor() {
                    let cp = ScreenPoint(x: c.x, y: c.y)
                    let off = min(Self.distance(cp, previous, last), Self.distance(cp, beforePrev, previous))
                    let typed = UserPresence.foreignKeyPress(since: began)
                    if off > 16.0 || typed {
                        releaseHeld()
                        throw DesktopError.userBusy(String(format: "the %@ was used while moving the pointer (cursor %.1f pt off the path)",
                                                           typed ? "keyboard" : "mouse", off))
                    }
                }
            }
            try mouse(.mouseMoved, p, .left, clicks: 0, flags: flags, target: target)
            if let onGlidePoint, i % 2 == 1 || i == pts.count - 1 {
                onGlidePoint(p)
            }
            beforePrev = previous
            previous = last
            last = p
            pace()
        }
        return true
    }

    /// Glides the pointer onto `p` from the side of `inside` before a press. A view that takes the keyboard when the
    /// pointer moves over it (a canvas, after a field in a side panel was edited) treats a press that arrives without
    /// any movement as the click that fetches its focus, and swallows the whole gesture.
    private func arrive(at p: ScreenPoint, from inside: ScreenPoint, flags: CGEventFlags, target: Target, windowId: CGWindowID?,
                        pace: () -> Void) throws {
        var dx = inside.x - p.x, dy = inside.y - p.y
        let length = hypot(dx, dy)
        if length < 1 { dx = 1; dy = 0 } else { dx /= length; dy /= length }
        for k in stride(from: Self.arrivalSteps, through: 1, by: -1) {
            let d = Double(k) * Self.arrivalStride
            try mouse(.mouseMoved, ScreenPoint(x: p.x + dx * d, y: p.y + dy * d), .left, clicks: 0, flags: flags, target: target, windowId: windowId)
            pace()
        }
    }

    /// Per-display stroke pacing floor (microseconds) at `point`.
    static func strokePacingMicros(at point: ScreenPoint) -> Int {
        let refreshUs = Int(1_000_000 / displayRefreshRateHz(at: point)) + 150
        return max(8_500, Int(Double(refreshUs) * 1.05))
    }

    /// The pace at which an app still receives every point of a stroke: >= 1 full display refresh (~8.9 ms on 120 Hz
    /// ProMotion, ~17.6 ms on 60 Hz) so macOS never coalesces drag events into coarse polygons or drops corners.
    static var strokePacingMicros: Int { max(8_500, Int(Double(refreshPacingMicros) * 1.05)) }
    /// The shortest time between two points of a stroke; replaced in tests.
    var strokeFloorMicros: Int = EventPoster.strokePacingMicros

    /// Announces (or withdraws) a pen at the point. Apps accept pen points only from a device that announced itself.
    private func proximity(entering: Bool, at p: ScreenPoint, target: Target, windowId: CGWindowID?, hasRotation: Bool = false) {
        guard let e = CGEvent(source: source) else { return }
        e.type = .tabletProximity
        e.location = CGPoint(x: p.x, y: p.y)
        e.setIntegerValueField(.tabletProximityEventDeviceID, value: Self.penDevice)
        e.setIntegerValueField(.tabletProximityEventEnterProximity, value: entering ? 1 : 0)
        e.setIntegerValueField(.tabletProximityEventPointerType, value: 1)
        e.setIntegerValueField(.tabletProximityEventPointerID, value: 1)
        e.setIntegerValueField(.tabletProximityEventSystemTabletID, value: 1)
        e.setIntegerValueField(.tabletProximityEventVendorPointerType, value: 0x802)
        e.setIntegerValueField(.tabletProximityEventVendorUniqueID, value: Self.penDevice)
        e.setIntegerValueField(.tabletProximityEventCapabilityMask, value: hasRotation ? 0x0C03 : 0x0403)
        Self.stamp(e)
        penNear = entering ? (p, target, windowId) : nil
        sink(e, Self.destination(target, windowId))
    }

    /// Synchronous lock-free canary for background `draw` batches: checks fine 16×16 luma tiles over Stroke 1's
    /// bounding box plus AX event count and window title (catching white-on-white strokes that dirty `*`/undo).
    /// When both pixel delta and AX/title delta stay 0, `EventPoster.draw` releases the button, withdraws pen
    /// proximity, and fails fast instead of streaming remaining strokes into a canvas that drops background drags.
    struct DrawFeedback: Sendable {
        var samplePixels: @Sendable () -> [Float]?
        /// Optional fine tile sampler restricted to Stroke 1's dragged tail (>= 24 pt away from `firstPts[0]`),
        /// isolating `leftMouseDragged` rendering from a single `leftMouseDown` start-dot stamp on Qt/OpenGL canvases.
        var sampleDragTailPixels: (@Sendable () -> [Float]?)? = nil
        var uiEventCount: @Sendable () -> Int
        var windowTitle: @Sendable () -> String?
        var postStrokeSettleMs: Int = 120
        var midStrokeCheckMs: Int = 250
        var pixelThreshold: Float = 0.8
    }

    static let backgroundDrawNoEffectError =
        "background draw produced 0 pixel/UI change on stroke 1; canvas likely drops background drags — retry with foreground: true"

    static let backgroundDrawDroppedDragError =
        "background draw stamped only the start point and dropped drag events; retry with foreground: true"

    /// Draws strokes one after another: every point is delivered as given, with no holds. A stroke with pressures is
    /// drawn as a pen. Stops like `drag` (button released first) when the person takes the pointer or the operation
    /// loses its permission. When `feedback` is supplied for a background batch, checks Stroke 1 for pixel or AX/title
    /// change and fails fast (releasing the button and withdrawing pen proximity) if both remain 0.
    func draw(_ strokes: [Stroke], pacingMicros: Int?, modifiers: Set<Modifier>, target: Target, windowId: CGWindowID? = nil,
              warmForeground: Bool = false,
              feedback: DrawFeedback? = nil, onGlidePoint: (@Sendable (ScreenPoint) -> Void)? = nil,
              onTipPoint: (@Sendable (ScreenPoint) -> Void)? = nil,
              onStrokeStart: (@Sendable (Stroke) -> Void)? = nil) throws {
        let strokes = strokes.filter { !$0.points.isEmpty }
        guard let origin = strokes.first?.points.first else { return }
        // A caller's pace is a wish: no faster than the app still receives every point on this display (a 60 Hz display
        // takes about twice as long between points as a 120 Hz one).
        let floorUs = usesLiveSink ? Self.strokePacingMicros(at: origin) : strokeFloorMicros
        let pacing = UInt64(max(floorUs, pacingMicros ?? 0))
        awaitFreeModifiers(target, upToMicros: 1_500_000)
        let watch: Bool = { if case .hid = target { return usesLiveSink && UserPresence.enabled }; return false }()
        let began = UserPresence.now()
        var deadline = DispatchTime.now().uptimeNanoseconds
        func pace() {
            Self.advanceDeadline(&deadline, byMicros: pacing)
        }
        let anyStylus = strokes.contains { $0.pressures != nil || $0.tiltX != nil || $0.tiltY != nil || $0.rotation != nil }
        let anyRotation = strokes.contains { $0.rotation != nil }
        let natural = shouldGlide(target)
        let glideStepUs = UInt64(max(1, floorUs))
        var glidedToOrigin = false
        if natural, let cur = currentCursor() {
            var glideDeadline = DispatchTime.now().uptimeNanoseconds
            glidedToOrigin = try glide(from: cur, to: origin, flags: [], target: target, seed: 0, began: began,
                                       onGlidePoint: onGlidePoint,
                                       pace: { Self.advanceDeadline(&glideDeadline, byMicros: glideStepUs) })
            deadline = DispatchTime.now().uptimeNanoseconds
        }
        let flags = try modifierEvents(modifiers, down: true, target: target)
        if anyStylus {
            try checkpoint()
            proximity(entering: true, at: origin, target: target, windowId: windowId, hasRotation: anyRotation)
            pace()
        }
        if !glidedToOrigin {
            let all = strokes.flatMap(\.points)
            let middle = ScreenPoint(x: (all.map(\.x).min()! + all.map(\.x).max()!) / 2, y: (all.map(\.y).min()! + all.map(\.y).max()!) / 2)
            try arrive(at: origin, from: middle, flags: flags, target: target, windowId: windowId, pace: pace)
        }

        // Capture Stroke 1 canary baseline right after arrival and before Stroke 1 begins.
        let canaryBasePixels: [Float]? = feedback?.samplePixels()
        let canaryBaseTailPixels: [Float]? = feedback?.sampleDragTailPixels?()
        let canaryBaseEvents: Int = feedback?.uiEventCount() ?? 0
        let canaryBaseTitle: String? = feedback?.windowTitle()
        var canaryVerified = (feedback == nil)

        enum CanaryStatus { case effect, noEffect, droppedDrag }

        func canaryStatus(_ fb: DrawFeedback) -> CanaryStatus {
            let startOrFullChanged: Bool? = {
                guard let base = canaryBasePixels, !base.isEmpty,
                      let now = fb.samplePixels(), now.count == base.count else { return nil }
                return WindowPulse.fineTilesDiffer(base, now, threshold: fb.pixelThreshold)
            }()
            if let baseTail = canaryBaseTailPixels, !baseTail.isEmpty,
               let nowTail = fb.sampleDragTailPixels?(), nowTail.count == baseTail.count {
                let tailChanged = WindowPulse.fineTilesDiffer(baseTail, nowTail, threshold: fb.pixelThreshold)
                if tailChanged { return .effect }
                // Mathematical proof: visible ink stamped at the start point, yet 0 pixel change along the dragged tail.
                // Do not let AX/title dirty notifications from the start-dot stamp mask dropped drag events.
                if startOrFullChanged == true { return .droppedDrag }
                // Neither start nor tail changed pixels: preserve white-on-white / hidden-layer safety via AX/title cues.
                if fb.uiEventCount() > canaryBaseEvents { return .effect }
                if let baseTitle = canaryBaseTitle, fb.windowTitle() != baseTitle { return .effect }
                return .noEffect
            }
            if fb.uiEventCount() > canaryBaseEvents { return .effect }
            if let baseTitle = canaryBaseTitle, fb.windowTitle() != baseTitle { return .effect }
            // Without pixel observability we cannot prove 0 pixel change; do not falsely abort.
            guard let changed = startOrFullChanged else { return .effect }
            return changed ? .effect : .noEffect
        }

        func failFastDrawCanary(releaseAt point: ScreenPoint, releaseButton: Bool, hasPressure: Bool,
                                droppedDrag: Bool = false) throws -> Never {
            if releaseButton {
                try mouse(.leftMouseUp, point, .left, clicks: 1, flags: flags, target: target, windowId: windowId,
                          pressure: hasPressure ? 0 : nil)
            }
            if let pen = penNear {
                proximity(entering: false, at: pen.point, target: pen.target, windowId: pen.window)
            }
            _ = try? modifierEvents(modifiers, down: false, target: target)
            throw DesktopError.failed(droppedDrag ? Self.backgroundDrawDroppedDragError : Self.backgroundDrawNoEffectError)
        }

        var lastStrokeEndNs: UInt64 = 0
        var previousStrokeEnd: ScreenPoint? = nil
        for (strokeIdx, stroke) in strokes.enumerated() {
            let first = stroke.points[0]
            let isPenStroke = stroke.pressures != nil || stroke.tiltX != nil || stroke.tiltY != nil || stroke.rotation != nil
            func pressure(_ i: Int) -> Double? {
                if let ps = stroke.pressures { return i < ps.count ? ps[i] : (ps.last ?? 1) }
                return isPenStroke ? 1.0 : nil
            }
            func tiltX(_ i: Int) -> Double? { stroke.tiltX.map { i < $0.count ? $0[i] : ($0.last ?? 0) } }
            func tiltY(_ i: Int) -> Double? { stroke.tiltY.map { i < $0.count ? $0[i] : ($0.last ?? 0) } }
            func rotation(_ i: Int) -> Double? { stroke.rotation.map { i < $0.count ? $0[i] : ($0.last ?? 0) } }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if strokeIdx == 0 || (nowNs >= lastStrokeEndNs && nowNs - lastStrokeEndNs >= 50_000_000) || modifierHeldByPerson() {
                awaitFreeModifiers(target, upToMicros: 400_000)
            }
            var arrivedViaGlide = (strokeIdx == 0 && glidedToOrigin)
            if strokeIdx > 0, natural, let prevEnd = previousStrokeEnd {
                var glideDeadline = DispatchTime.now().uptimeNanoseconds
                arrivedViaGlide = try glide(from: prevEnd, to: first, flags: flags, target: target,
                                            seed: strokeIdx, began: began, onGlidePoint: onGlidePoint,
                                            pace: { Self.advanceDeadline(&glideDeadline, byMicros: glideStepUs) })
                deadline = DispatchTime.now().uptimeNanoseconds
            }
            if !arrivedViaGlide {
                // The pointer arrives and presses in the same breath; only points that could merge with one another are paced.
                try mouse(.mouseMoved, first, .left, clicks: 0, flags: flags, target: target, windowId: windowId)
            }
            onStrokeStart?(stroke)
            try mouse(.leftMouseDown, first, .left, clicks: 1, flags: flags, target: target, windowId: windowId,
                      pressure: pressure(0), tiltX: tiltX(0), tiltY: tiltY(0), rotation: rotation(0))
            let isHID: Bool = { if case .hid = target { return true }; return false }()
            if strokeIdx == 0, strokeFloorMicros > 0, !(isHID && warmForeground), !isRevoked {
                // Give a freshly background-activated or newly foregrounded window time to finish first-responder setup
                // on mouseDown before the first drag point arrives (avoids dropping initial stroke points on cold windows).
                usleep(UInt32(min(36_000, max(24_000, strokeFloorMicros * 3))))
                deadline = DispatchTime.now().uptimeNanoseconds
            }
            let stroke1StartNs = DispatchTime.now().uptimeNanoseconds
            var last = first, previous = first, beforePrev = first
            var lastIdx = 0
            for (i, p) in stroke.points.enumerated().dropFirst() where p != last {
                pace()
                try checkpoint()
                if watch {
                    if UserPresence.tapHardwarePointer(since: began) {
                        try mouse(.leftMouseUp, last, .left, clicks: 1, flags: flags, target: target, windowId: windowId,
                                  pressure: isPenStroke ? 0 : nil, tiltX: tiltX(lastIdx), tiltY: tiltY(lastIdx), rotation: rotation(lastIdx))
                        releaseHeld()
                        throw DesktopError.userBusy("the mouse was used during a stroke (hardware input detected); it stopped after releasing the button")
                    }
                    if let c = UserPresence.cursor() {
                        let cp = ScreenPoint(x: c.x, y: c.y)
                        let off = min(Self.distance(cp, previous, last), Self.distance(cp, beforePrev, previous))
                        let typed = UserPresence.foreignKeyPress(since: began)
                        if off > 6.0 || typed {
                            try mouse(.leftMouseUp, last, .left, clicks: 1, flags: flags, target: target, windowId: windowId,
                                      pressure: isPenStroke ? 0 : nil, tiltX: tiltX(lastIdx), tiltY: tiltY(lastIdx), rotation: rotation(lastIdx))
                            releaseHeld()
                            throw DesktopError.userBusy(String(format: "the %@ was used during a stroke (cursor %.1f pt off the path); it stopped after releasing the button",
                                                               typed ? "keyboard" : "mouse", off))
                        }
                    }
                }
                try mouse(.leftMouseDragged, p, .left, clicks: 1, flags: flags, target: target, windowId: windowId,
                          pressure: pressure(i), tiltX: tiltX(i), tiltY: tiltY(i), rotation: rotation(i))
                if let onTipPoint, (i & 1) == 1 || i == stroke.points.count - 1 { onTipPoint(p) }
                // A pen rests at a sharp turn. An app that falls behind merges neighbouring samples; the repeated sample
                // keeps the corner, where a merged one would cut it off.
                if Self.turnsSharply(last, p, stroke.points[(i + 1)...].first { $0 != p }) {
                    pace()
                    try checkpoint()
                    try mouse(.leftMouseDragged, p, .left, clicks: 1, flags: flags, target: target, windowId: windowId,
                              pressure: pressure(i), tiltX: tiltX(i), tiltY: tiltY(i), rotation: rotation(i))
                }
                beforePrev = previous
                previous = last
                last = p
                lastIdx = i
                // Mid-stroke canary for a long Stroke 1 (~250 ms into active dragging): abort before streaming
                // hundreds of remaining dropped points.
                if strokeIdx == 0, !canaryVerified, let fb = feedback, fb.midStrokeCheckMs > 0, i + 1 < stroke.points.count {
                    let elapsedNs = DispatchTime.now().uptimeNanoseconds - stroke1StartNs
                    if elapsedNs >= UInt64(fb.midStrokeCheckMs) * 1_000_000 {
                        switch canaryStatus(fb) {
                        case .effect:
                            canaryVerified = true
                        case .droppedDrag:
                            try failFastDrawCanary(releaseAt: last, releaseButton: true, hasPressure: isPenStroke, droppedDrag: true)
                        case .noEffect:
                            try failFastDrawCanary(releaseAt: last, releaseButton: true, hasPressure: isPenStroke, droppedDrag: false)
                        }
                    }
                }
            }
            // Endpoint dwell ticks let weighted brush stabilizers settle at the endpoint before pen-up (prevents tail-gap leaks).
            if stroke.dwellEndTicks > 0 {
                for _ in 0..<stroke.dwellEndTicks {
                    pace()
                    try checkpoint()
                    if watch {
                        if UserPresence.tapHardwarePointer(since: began) {
                            try mouse(.leftMouseUp, last, .left, clicks: 1, flags: flags, target: target, windowId: windowId,
                                      pressure: isPenStroke ? 0 : nil, tiltX: tiltX(lastIdx), tiltY: tiltY(lastIdx), rotation: rotation(lastIdx))
                            releaseHeld()
                            throw DesktopError.userBusy("the mouse was used during a stroke (hardware input detected); it stopped after releasing the button")
                        }
                        if let c = UserPresence.cursor() {
                            let cp = ScreenPoint(x: c.x, y: c.y)
                            let off = min(Self.distance(cp, previous, last), Self.distance(cp, beforePrev, previous))
                            let typed = UserPresence.foreignKeyPress(since: began)
                            if off > 6.0 || typed {
                                try mouse(.leftMouseUp, last, .left, clicks: 1, flags: flags, target: target, windowId: windowId,
                                          pressure: isPenStroke ? 0 : nil, tiltX: tiltX(lastIdx), tiltY: tiltY(lastIdx), rotation: rotation(lastIdx))
                                releaseHeld()
                                throw DesktopError.userBusy(String(format: "the %@ was used during a stroke (cursor %.1f pt off the path); it stopped after releasing the button",
                                                                   typed ? "keyboard" : "mouse", off))
                            }
                        }
                    }
                    try mouse(.leftMouseDragged, last, .left, clicks: 1, flags: flags, target: target, windowId: windowId,
                              pressure: pressure(lastIdx), tiltX: tiltX(lastIdx), tiltY: tiltY(lastIdx), rotation: rotation(lastIdx))
                }
            }
            try mouse(.leftMouseUp, last, .left, clicks: 1, flags: flags, target: target, windowId: windowId,
                      pressure: isPenStroke ? 0 : nil, tiltX: tiltX(lastIdx), tiltY: tiltY(lastIdx), rotation: rotation(lastIdx))
            if let onTipPoint { onTipPoint(last) }
            // Airborne tangential follow-through after a tapered pen lift-off so flicks lift cleanly instead of stopping dead.
            var liftedAt = last
            if natural, isPenStroke, stroke.dwellEndTicks == 0, (pressure(lastIdx) ?? 1.0) <= 0.25,
               stroke.points.count >= 2, first.distance(to: last) >= 20.0 {
                let tx = last.x - previous.x, ty = last.y - previous.y
                let tLen = hypot(tx, ty)
                if tLen > 0.5 {
                    let ux = tx / tLen, uy = ty / tLen
                    for stepDist in [2.5, 5.0] {
                        pace()
                        let fp = ScreenPoint(x: last.x + ux * stepDist, y: last.y + uy * stepDist)
                        try mouse(.mouseMoved, fp, .left, clicks: 0, flags: flags, target: target, windowId: windowId)
                        liftedAt = fp
                    }
                }
            }
            previousStrokeEnd = liftedAt
            lastStrokeEndNs = DispatchTime.now().uptimeNanoseconds

            // Post-Stroke-1 canary (~120 ms bounded settle, waking early as soon as any pixel or AX/title delta shows).
            if strokeIdx == 0, !canaryVerified, let fb = feedback {
                let settleDeadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, fb.postStrokeSettleMs)) * 1_000_000
                var status = canaryStatus(fb)
                while status != .effect, DispatchTime.now().uptimeNanoseconds < settleDeadline {
                    try checkpoint()
                    let now = DispatchTime.now().uptimeNanoseconds
                    let remainingUs = settleDeadline > now ? (settleDeadline - now) / 1000 : 0
                    if remainingUs == 0 { break }
                    usleep(UInt32(min(15_000, remainingUs)))
                    status = canaryStatus(fb)
                }
                if status != .effect {
                    try failFastDrawCanary(releaseAt: last, releaseButton: false, hasPressure: isPenStroke,
                                           droppedDrag: status == .droppedDrag)
                }
                canaryVerified = true
                deadline = DispatchTime.now().uptimeNanoseconds
            }

            if strokeIdx + 1 < strokes.count || penNear != nil {
                pace()
            }
        }
        if let pen = penNear {
            pace()
            proximity(entering: false, at: pen.point, target: pen.target, windowId: pen.window, hasRotation: anyRotation)
        }
        _ = try modifierEvents(modifiers, down: false, target: target)
    }

    /// Whether the path a → b → c changes direction by more than 60° at b.
    static func turnsSharply(_ a: ScreenPoint, _ b: ScreenPoint, _ c: ScreenPoint?) -> Bool {
        guard let c else { return false }
        let ux = b.x - a.x, uy = b.y - a.y, vx = c.x - b.x, vy = c.y - b.y
        let lu = hypot(ux, uy), lv = hypot(vx, vy)
        guard lu > 0, lv > 0 else { return false }
        return (ux * vx + uy * vy) / (lu * lv) < 0.5
    }

    static func distance(_ p: ScreenPoint, _ a: ScreenPoint, _ b: ScreenPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        let t = len2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// The largest distance, in pixels, one wheel event carries.
    static let maxWheelPixels = 1_000_000.0

    /// A finite distance as one wheel event's delta, within `maxWheelPixels` (a wider value does not fit the event).
    static func wheelDelta(_ pixels: Double) -> Int32 {
        Int32(max(-maxWheelPixels, min(maxWheelPixels, pixels.rounded())))
    }

    /// Splits clamped pixel scroll deltas `(totalX, totalY)` into eased integer-summing ticks whose sum equals
    /// `(totalX, totalY)` exactly. Small scrolls (`max(|totalX|, |totalY|) <= 60`) stay one event; larger scrolls
    /// split into `4...10` decelerating ticks mimicking a natural trackpad/wheel flick.
    static func scrollTicks(totalX: Int32, totalY: Int32) -> [(dx: Int32, dy: Int32)] {
        let maxAbs = max(abs(Int(totalX)), abs(Int(totalY)))
        guard maxAbs > 60 else { return [(totalX, totalY)] }
        let count = min(10, max(4, (maxAbs + 79) / 80))
        // Skewed quadratic-out weights (fast initial impulse, smooth deceleration tail).
        var weights: [Double] = []
        weights.reserveCapacity(count)
        var weightSum = 0.0
        for i in 0..<count {
            let t = Double(i) / Double(max(1, count - 1))
            let w = 0.25 + 0.75 * pow(1.0 - t, 1.45)
            weights.append(w)
            weightSum += w
        }
        func split(_ total: Int) -> [Int32] {
            guard total != 0 else { return Array(repeating: 0, count: count) }
            let sign = total >= 0 ? 1 : -1
            let mag = abs(total)
            var vals = weights.map { Int(floor(Double(mag) * $0 / weightSum)) }
            var rem = mag - vals.reduce(0, +)
            var idx = 0
            while rem > 0 {
                vals[idx % count] += 1
                rem -= 1
                idx += 1
            }
            return vals.map { Int32(sign * $0) }
        }
        let xs = split(Int(totalX))
        let ys = split(Int(totalY))
        return (0..<count).map { (dx: xs[$0], dy: ys[$0]) }
    }

    /// A wheel turn with modifiers held is another gesture in many apps (zoom with Command, sideways with Shift).
    /// Addressed to `windowId` when targeting a background process so scroll events reach covered/multi-window apps.
    func scroll(_ p: ScreenPoint, dx: Double, dy: Double, modifiers: Set<Modifier> = [], target: Target,
                windowId: CGWindowID? = nil, onGlidePoint: (@Sendable (ScreenPoint) -> Void)? = nil) throws {
        guard dx.isFinite, dy.isFinite else { throw DesktopError.failed("the scroll distance is not a finite number") }
        let totalY = Self.wheelDelta(-dy)
        let totalX = Self.wheelDelta(-dx)
        let isSyntheticTarget: Bool = {
            switch target {
            case .process(let pid), .window(let pid, _): return pid <= 0
            case .hid: return false
            }
        }()
        let isHID: Bool = { if case .hid = target { return true }; return false }()
        awaitFreeModifiers(target, upToMicros: 600_000)
        var glided = false
        if shouldGlide(target), let cur = currentCursor() {
            let stepUs = UInt64(max(1, usesLiveSink ? Self.strokePacingMicros(at: p) : strokeFloorMicros))
            let began = UserPresence.now()
            var glideDeadline = DispatchTime.now().uptimeNanoseconds
            glided = try glide(from: cur, to: p, flags: [], target: target, seed: 71, began: began,
                               onGlidePoint: onGlidePoint,
                               pace: { Self.advanceDeadline(&glideDeadline, byMicros: stepUs) })
        }
        let flags = try modifierEvents(modifiers, down: true, target: target)
        if !glided {
            try mouse(.mouseMoved, p, .left, clicks: 0, flags: flags, target: target, windowId: windowId)
        }
        if !isSyntheticTarget { usleep(2_000) }
        let ticks = isSyntheticTarget ? [(dx: totalX, dy: totalY)] : Self.scrollTicks(totalX: totalX, totalY: totalY)
        let combinedFlags = flags.union(KeyMap.flags(heldModifiers))
        let dest = Self.destination(target, windowId)
        var scrollDeadline = DispatchTime.now().uptimeNanoseconds
        let tickUs: UInt64 = isHID ? UInt64(max(4_000, (usesLiveSink ? Self.strokePacingMicros(at: p) : strokeFloorMicros) / 2)) : 4_000
        for (idx, tick) in ticks.enumerated() {
            if idx > 0 { Self.advanceDeadline(&scrollDeadline, byMicros: tickUs) }
            try checkpoint()
            guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: tick.dy, wheel2: tick.dx, wheel3: 0) else { continue }
            e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            if !isSyntheticTarget && ticks.count > 1 && isHID {
                // NSEvent.Phase raw values: began=1, changed=4, ended=8.
                let phase: Int64 = idx == 0 ? 1 : (idx == ticks.count - 1 ? 8 : 4)
                e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
            }
            e.location = CGPoint(x: p.x, y: p.y)
            e.flags = combinedFlags
            if let windowId {
                e.setIntegerValueField(CGEventField(rawValue: 91)!, value: Int64(windowId))
                e.setIntegerValueField(CGEventField(rawValue: 92)!, value: Int64(windowId))
            }
            Self.stamp(e)
            sink(e, dest)
        }
        _ = try modifierEvents(modifiers, down: false, target: target)
    }

    func key(_ combo: KeyCombo, target: Target, phase: KeyPhase = .press) throws {
        // A modifier named as the key (`keydown shift`, `keyup option+cmd`) is that modifier going down or up.
        if let named = KeyMap.modifier(named: combo.key) {
            let mods = Set(combo.modifiers).union([named])
            if phase != .up {
                _ = try modifierEvents(mods, down: true, target: target)
                if phase == .down { heldModifiers.formUnion(mods) }
            }
            if phase == .press { usleep(1500) }
            if phase != .down {
                heldModifiers.subtract(mods)
                _ = try modifierEvents(mods, down: false, target: target)
            }
            return
        }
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
    /// surrogate pair or combining sequence, and never more UTF-16 units than one event holds). A tab or a line break is
    /// the real Tab or Return key, as a person types it: it moves between cells and fields where text would not.
    func type(_ text: String, target: Target, perEvent: Int = 20) throws {
        let capacity = 20
        var pending: [UInt16] = []
        var count = 0
        func flush() throws {
            guard !pending.isEmpty else { return }
            try checkpoint()
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                e?.keyboardSetUnicodeString(stringLength: pending.count, unicodeString: &pending)
                if let e { sink(e, target) }
            }
            usleep(perEvent == 1 ? 1500 : 2000)
            pending.removeAll(keepingCapacity: true)
            count = 0
        }
        for c in text {
            if c == "\t" || c.isNewline, let stroke = KeyMap.shared.stroke(for: KeyCombo(key: c == "\t" ? "tab" : "return")) {
                try flush()
                try keyEvent(stroke.keyCode, down: true, flags: [], target: target)
                usleep(1500)
                try keyEvent(stroke.keyCode, down: false, flags: [], target: target)
                usleep(1500)
                continue
            }
            let units = Array(String(c).utf16)
            if count >= perEvent || pending.count + units.count > capacity { try flush() }
            pending += units
            count += 1
        }
        try flush()
    }
}
