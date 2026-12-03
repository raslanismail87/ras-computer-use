import CoreGraphics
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
    // State of the batch being run; touched only on `queue`.
    private var signal: OperationSignal?
    private var heldButtons: [UInt32: (type: CGEventType, button: CGMouseButton, point: ScreenPoint, target: Target, window: CGWindowID?)] = [:]
    private var heldKeys: [CGKeyCode: Target] = [:]
    /// Modifiers a `keydown` holds across batches: every event sent meanwhile carries them, as with a key held by hand.
    private var heldModifiers: Set<Modifier> = []
    /// Where a pen was announced and not yet withdrawn.
    private var penNear: (point: ScreenPoint, target: Target, window: CGWindowID?)?
    /// The device id our pen events carry (an app accepts pen points only from a device that announced itself).
    static let penDevice: Int64 = 0x5243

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
        case .process(let pid): Background.post(e, to: pid)
        case .window(let pid, let id):
            if !Background.post(e, to: pid, window: id) {
                Background.noteUnaddressed()
                Background.post(e, to: pid)
            }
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
                       target: Target, windowId: CGWindowID? = nil, pressure: Double? = nil) throws {
        if !Self.isRelease(type) { try checkpoint() }
        emitMouse(type, p, button, clicks: clicks, flags: flags, target: target, windowId: windowId, pressure: pressure)
    }

    /// A pointer event for a process goes to its window when one is known (see `Background.post(_:to:window:)`).
    private static func destination(_ target: Target, _ windowId: CGWindowID?) -> Target {
        if case .process(let pid) = target, let windowId, Background.canAddressWindows { return .window(pid, windowId) }
        return target
    }

    private static func stamp(_ e: CGEvent) { e.timestamp = CGEventTimestamp(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }

    /// `pressure` makes the event a pen point (apps read stroke width and opacity from it).
    private func emitMouse(_ type: CGEventType, _ p: ScreenPoint, _ button: CGMouseButton, clicks: Int64, flags: CGEventFlags,
                           target: Target, windowId: CGWindowID?, pressure: Double? = nil) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: CGPoint(x: p.x, y: p.y), mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: clicks)
        e.flags = flags.union(KeyMap.flags(heldModifiers))
        if let windowId {
            e.setIntegerValueField(CGEventField(rawValue: 91)!, value: Int64(windowId))
            e.setIntegerValueField(CGEventField(rawValue: 92)!, value: Int64(windowId))
        }
        if let pressure {
            let value = min(1, max(0, pressure))
            e.setIntegerValueField(.mouseEventSubtype, value: 1)
            e.setIntegerValueField(.tabletEventDeviceID, value: Self.penDevice)
            e.setDoubleValueField(.mouseEventPressure, value: value)
            e.setDoubleValueField(.tabletEventPointPressure, value: value)
            e.setIntegerValueField(.tabletEventPointX, value: Int64(p.x.rounded()))
            e.setIntegerValueField(.tabletEventPointY, value: Int64(p.y.rounded()))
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

    func move(_ p: ScreenPoint, target: Target = .hid) throws {
        try mouse(.mouseMoved, p, .left, clicks: 0, flags: [], target: target)
    }

    func click(_ p: ScreenPoint, button: MouseButton, count: Int, modifiers: Set<Modifier>, target: Target, windowId: CGWindowID? = nil) throws {
        let t = Self.types(button)
        awaitFreeModifiers(target, upToMicros: 600_000)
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
        awaitFreeModifiers(target, upToMicros: 1_500_000)
        let flags = try modifierEvents(modifiers, down: true, target: target)
        try arrive(at: first, from: points.last ?? first, flags: flags, target: target, windowId: windowId) { if pacing > 0 { usleep(UInt32(pacing)) } }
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

    static let arrivalSteps = 4
    static let arrivalStride = 8.0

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

    /// The pace at which an app still receives every point of a stroke: apps merge drag events that arrive faster than
    /// they draw, which turns curves into polygons and drops corners.
    static var strokePacingMicros: Int { max(12_000, Int(Double(refreshPacingMicros) * 1.45)) }
    /// The shortest time between two points of a stroke; replaced in tests.
    var strokeFloorMicros: Int = EventPoster.strokePacingMicros

    /// Announces (or withdraws) a pen at the point. Apps accept pen points only from a device that announced itself.
    private func proximity(entering: Bool, at p: ScreenPoint, target: Target, windowId: CGWindowID?) {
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
        e.setIntegerValueField(.tabletProximityEventCapabilityMask, value: 0x0403)
        Self.stamp(e)
        penNear = entering ? (p, target, windowId) : nil
        sink(e, Self.destination(target, windowId))
    }

    /// Draws strokes one after another: every point is delivered as given, with no holds. A stroke with pressures is
    /// drawn as a pen. Stops like `drag` (button released first) when the person takes the pointer or the operation
    /// loses its permission.
    func draw(_ strokes: [Stroke], pacingMicros: Int?, modifiers: Set<Modifier>, target: Target, windowId: CGWindowID? = nil) throws {
        let strokes = strokes.filter { !$0.points.isEmpty }
        guard let origin = strokes.first?.points.first else { return }
        // A caller's pace is a wish: no faster than the app still receives every point on this display (a 60 Hz display
        // takes about twice as long between points as a 120 Hz one).
        let pacing = UInt64(max(strokeFloorMicros, pacingMicros ?? 0))
        awaitFreeModifiers(target, upToMicros: 1_500_000)
        let flags = try modifierEvents(modifiers, down: true, target: target)
        let watch: Bool = { if case .hid = target { return UserPresence.enabled }; return false }()
        let began = UserPresence.now()
        var deadline = DispatchTime.now().uptimeNanoseconds
        func pace() {
            deadline += pacing * 1000
            let now = DispatchTime.now().uptimeNanoseconds
            if deadline > now { usleep(UInt32((deadline - now) / 1000)) } else { deadline = now }
        }
        if strokes.contains(where: { $0.pressures != nil }) {
            try checkpoint()
            proximity(entering: true, at: origin, target: target, windowId: windowId)
            pace()
        }
        let all = strokes.flatMap(\.points)
        let middle = ScreenPoint(x: (all.map(\.x).min()! + all.map(\.x).max()!) / 2, y: (all.map(\.y).min()! + all.map(\.y).max()!) / 2)
        try arrive(at: origin, from: middle, flags: flags, target: target, windowId: windowId, pace: pace)
        for stroke in strokes {
            let first = stroke.points[0]
            func pressure(_ i: Int) -> Double? { stroke.pressures.map { i < $0.count ? $0[i] : ($0.last ?? 1) } }
            awaitFreeModifiers(target, upToMicros: 400_000)
            // The pointer arrives and presses in the same breath; only points that could merge with one another are paced.
            try mouse(.mouseMoved, first, .left, clicks: 0, flags: flags, target: target, windowId: windowId)
            try mouse(.leftMouseDown, first, .left, clicks: 1, flags: flags, target: target, windowId: windowId, pressure: pressure(0))
            var last = first, previous = first
            for (i, p) in stroke.points.enumerated().dropFirst() where p != last {
                pace()
                if watch, let c = UserPresence.cursor() {
                    let off = Self.distance(ScreenPoint(x: c.x, y: c.y), previous, last)
                    let typed = UserPresence.foreignKeyPress(since: began)
                    if off > 3 || typed {
                        try mouse(.leftMouseUp, last, .left, clicks: 1, flags: flags, target: target, windowId: windowId, pressure: stroke.pressures == nil ? nil : 0)
                        releaseHeld()
                        _ = try? modifierEvents(modifiers, down: false, target: target)
                        throw DesktopError.userBusy(String(format: "the %@ was used during a stroke (cursor %.1f pt off the path); it stopped after releasing the button",
                                                           typed ? "keyboard" : "mouse", off))
                    }
                }
                try mouse(.leftMouseDragged, p, .left, clicks: 1, flags: flags, target: target, windowId: windowId, pressure: pressure(i))
                // A pen rests at a sharp turn. An app that falls behind merges neighbouring samples; the repeated sample
                // keeps the corner, where a merged one would cut it off.
                if Self.turnsSharply(last, p, stroke.points[(i + 1)...].first { $0 != p }) {
                    pace()
                    try mouse(.leftMouseDragged, p, .left, clicks: 1, flags: flags, target: target, windowId: windowId, pressure: pressure(i))
                }
                previous = last
                last = p
            }
            usleep(2000)
            try mouse(.leftMouseUp, last, .left, clicks: 1, flags: flags, target: target, windowId: windowId, pressure: stroke.pressures == nil ? nil : 0)
            pace()
        }
        if let pen = penNear {
            pace()
            proximity(entering: false, at: pen.point, target: pen.target, windowId: pen.window)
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

    /// A wheel turn with modifiers held is another gesture in many apps (zoom with Command, sideways with Shift).
    func scroll(_ p: ScreenPoint, dx: Double, dy: Double, modifiers: Set<Modifier> = [], target: Target) throws {
        guard dx.isFinite, dy.isFinite else { throw DesktopError.failed("the scroll distance is not a finite number") }
        awaitFreeModifiers(target, upToMicros: 600_000)
        let flags = try modifierEvents(modifiers, down: true, target: target)
        try mouse(.mouseMoved, p, .left, clicks: 0, flags: flags, target: target)
        try checkpoint()
        let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: Self.wheelDelta(-dy), wheel2: Self.wheelDelta(-dx), wheel3: 0)
        e?.location = CGPoint(x: p.x, y: p.y)
        e?.flags = flags.union(KeyMap.flags(heldModifiers))
        if let e { sink(e, target) }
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
