import CoreGraphics
import Foundation
import RCUCore

final class Hand: @unchecked Sendable {
    typealias Guard = @Sendable () throws -> Void
    typealias Sink = @Sendable (CGEvent) -> Void
    private let source: CGEventSource
    private let signal: OperationSignal
    private let authorize: Guard
    private let sink: Sink
    private let held: Contacts
    private var token: UUID?
    private(set) var stage = DispatchStage.untouched
    private(set) var sentAt: Double?

    func record(_ stage: DispatchStage) {
        self.stage = stage
        sentAt = Clock.now
    }

    private var previous: ScreenPoint?
    private var flags: CGEventFlags = []
    private let readCursor: @Sendable () -> ScreenPoint?

    init(signal: OperationSignal, authorize: @escaping Guard, readCursor: @escaping @Sendable () -> ScreenPoint? = Hand.cursor,
         sink: @escaping Sink = { $0.post(tap: .cghidEventTap) }) throws {
        guard let source = CGEventSource(stateID: .privateState) else { throw DesktopError.failed("no event source") }
        source.localEventsSuppressionInterval = 0
        self.source = source
        self.signal = signal
        self.authorize = authorize
        self.sink = sink
        self.readCursor = readCursor
        held = Contacts(sink: sink, cursor: readCursor)
        token = signal.addRevocationWaiter { [held] in held.releaseAll() }
    }

    deinit {
        signal.removeRevocationWaiter(token)
        held.releaseAll()
    }

    static func cursor() -> ScreenPoint? {
        CGEvent(source: nil).map { ScreenPoint(x: $0.location.x, y: $0.location.y) }
    }

    static func refresh(at p: ScreenPoint) -> Double {
        var display: CGDirectDisplayID = 0, count: UInt32 = 0
        guard CGGetDisplaysWithPoint(CGPoint(x: p.x, y: p.y), 1, &display, &count) == .success, count == 1,
              let rate = CGDisplayCopyDisplayMode(display)?.refreshRate, rate >= 30 else { return 60 }
        return min(120, rate)
    }

    private func emit(_ e: CGEvent, releasing up: CGEvent? = nil, stage: DispatchStage = .started) throws {
        e.setIntegerValueField(.eventSourceUserData, value: Watch.nonce)
        e.flags = flags
        up?.setIntegerValueField(.eventSourceUserData, value: Watch.nonce)
        try signal.check()
        try authorize()
        try OperationContext.checkLive()
        try signal.post {
            if let up { held.push(up) }
            sink(e)
            if stage != .modifiers || self.stage == .untouched || self.stage == .moved {
                record(stage)
            }
        }
    }

    func release() {
        flags = []
        held.releaseAll()
    }

    private func keyDown(_ code: CGKeyCode, text: [UInt16] = [], modifier: Bool = false) throws {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
            throw DesktopError.failed("cannot create key event")
        }
        if !text.isEmpty { text.withUnsafeBufferPointer { event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress!) } }
        if !text.isEmpty { text.withUnsafeBufferPointer { up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress!) } }
        try emit(event, releasing: up, stage: modifier ? .modifiers : .started)
    }

    private func modifiers(_ mods: [Modifier]) async throws {
        for m in [Modifier.control, .option, .shift, .command, .function] where mods.contains(m) {
            guard let code = KeyMap.modifierKeys[m] else { throw DesktopError.unsupported("modifier") }
            flags.formUnion(KeyMap.flags([m]))
            try keyDown(code, modifier: true)
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func key(_ combo: KeyCombo, check: Guard) async throws {
        guard let stroke = KeyMap.shared.stroke(for: combo) else { throw DesktopError.unsupported("unknown key") }
        defer { release() }
        try check()
        try await modifiers(Array(stroke.modifiers))
        try check()
        try keyDown(stroke.keyCode)
        try await Task.sleep(for: .milliseconds(4))
        held.pop(flags: flags)
    }

    func type(_ text: String, check: Guard) async throws {
        defer { release() }
        var chunk = [UInt16]()
        func flush() async throws {
            if chunk.isEmpty { return }
            try check()
            try keyDown(0, text: chunk)
            held.pop(flags: flags)
            chunk.removeAll(keepingCapacity: true)
            try await Task.sleep(for: .milliseconds(3))
        }
        for c in text {
            try signal.check()
            if c.isNewline {
                try await flush()
                try await key(KeyCombo(key: "return"), check: check)
            } else {
                let units = String(c).utf16
                if chunk.count + units.count > 16 { try await flush() }
                chunk.append(contentsOf: units)
            }
        }
        try await flush()
    }

    private enum Phase { case move, down, drag }
    private func mouse(_ button: MouseButton, _ phase: Phase, _ point: ScreenPoint, count: Int = 1) throws {
        let kinds: (CGMouseButton, CGEventType, CGEventType, CGEventType) = switch button {
        case .left: (.left, .leftMouseDown, .leftMouseDragged, .leftMouseUp)
        case .right: (.right, .rightMouseDown, .rightMouseDragged, .rightMouseUp)
        case .middle: (.center, .otherMouseDown, .otherMouseDragged, .otherMouseUp)
        }
        let kind: CGEventType = switch phase {
        case .move: .mouseMoved
        case .down: kinds.1
        case .drag: kinds.2
        }
        guard let event = CGEvent(mouseEventSource: source, mouseType: kind,
                                  mouseCursorPosition: CGPoint(x: point.x, y: point.y), mouseButton: kinds.0) else {
            throw DesktopError.failed("cannot create mouse event")
        }
        event.setIntegerValueField(.mouseEventClickState, value: phase == .move ? 0 : Int64(count))
        if let previous, phase == .move || phase == .drag {
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x.rounded() - previous.x.rounded()))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y.rounded() - previous.y.rounded()))
        }
        if phase == .down {
            guard let up = CGEvent(mouseEventSource: source, mouseType: kinds.3,
                                   mouseCursorPosition: event.location, mouseButton: kinds.0) else {
                throw DesktopError.failed("cannot create button release")
            }
            up.setIntegerValueField(.mouseEventClickState, value: Int64(count))
            try emit(event, releasing: up)
        } else {
            try emit(event, stage: phase == .move ? .moved : .started)
        }
        previous = point
    }

    private func play(_ samples: [Motion.Sample], button: MouseButton?, check: Guard) async throws {
        let origin = ContinuousClock.now
        var lastCheck = Clock.now
        for (i, sample) in samples.enumerated() {
            let when = origin + .seconds(sample.time)
            if when > ContinuousClock.now { try await Task.sleep(until: when, tolerance: .microseconds(250)) }
            try signal.check()
            if button == nil, i + 1 < samples.count, origin + .seconds(samples[i+1].time) <= ContinuousClock.now { continue }
            if Clock.now - lastCheck >= 0.045 { try check(); lastCheck = Clock.now }
            try mouse(button ?? .left, button == nil ? .move : .drag, sample.point)
        }
    }

    func move(_ point: ScreenPoint, width: Double, straight: Bool = false, check: Guard) async throws {
        guard let from = readCursor() else { throw DesktopError.failed("cursor unavailable") }
        try check()
        previous = from
        try await play(Motion.approach(from: from, to: point, width: width, straight: straight), button: nil, check: check)
    }

    typealias PathCheck = @Sendable ([ScreenPoint]) throws -> Void
    typealias Destination = @Sendable (ScreenPoint, Double) async throws -> ScreenPoint
    typealias ScrollCheck = @Sendable (Bool) async throws -> String?

    @discardableResult
    func contact(_ action: Action, at points: [ScreenPoint], landing: Guard, duringDrag: Guard,
                 prepared: [Motion.Sample]? = nil, guide: Destination? = nil, checkPath: PathCheck? = nil,
                 scrollCheck: ScrollCheck? = nil) async throws -> String {
        guard let at = points.first else { throw DesktopError.refused("no target") }
        defer { release() }
        switch action {
        case .click(_, let button, let count, let mods):
            try await modifiers(mods)
            for i in 1...count {
                try landing()
                try mouse(button, .down, at, count: i)
                try await Task.sleep(for: .milliseconds(14))
                try signal.check()
                held.pop(flags: flags)
                if i < count { try await Task.sleep(for: .milliseconds(36)) }
            }
        case .drag(_, let button, let mods, let duration, let tracking):
            let hz = Self.refresh(at: at)
            let path = try prepared ?? Motion.drag(points, durationMs: duration, hz: hz)
            try await modifiers(mods)
            try landing()
            let started = Clock.now
            let deadline = min(started + 10, (OperationContext.current?.deadlineUptime ?? .infinity) - 1.6)
            guard let last = path.last, started + last.time <= deadline else {
                throw DesktopError.timeout("insufficient time for drag")
            }
            guard guide == nil || checkPath != nil else { throw DesktopError.refused("missing drag guard") }
            try mouse(button, .down, at)
            let stop = guide != nil && tracking?.isReveal != true
                ? Motion.approachCheckpoint(path, waypoints: points) : path.count - 1
            try await play(Array(path[1...stop]), button: button, check: duringDrag)
            let cursor: ScreenPoint
            let receipt: String
            if let guide, let checkPath {
                let result = try await follow(path, after: stop, button: button, hz: hz, deadline: deadline,
                                              guide: guide, checkPath: checkPath)
                cursor = result.point
                receipt = "drag sent · destination rechecked · corrections \(result.corrections)"
            } else {
                try await Task.sleep(for: .seconds(1 / hz))
                try duringDrag()
                cursor = last.point
                receipt = "drag sent"
            }
            try signal.check()
            try authorize()
            try OperationContext.checkLive()
            held.pop(flags: flags, point: cursor)
            return receipt
        case .scroll(_, let dx, let dy, let mods, _):
            try await modifiers(mods)
            try landing()
            return try await scroll(at, dx: dx, dy: dy, guardPane: duringDrag, observe: scrollCheck)
        default: throw DesktopError.refused("invalid gesture")
        }
        return "pointer sent"
    }

    private func follow(_ path: [Motion.Sample], after stop: Int, button: MouseButton, hz: Double, deadline: Double,
                        guide: @escaping Destination, checkPath: PathCheck) async throws -> (point: ScreenPoint, corrections: Int) {
        var cursor = path[stop].point
        var corrections = 0
        let goal = path[path.count - 1].point
        var midway = stop != path.count - 1
        var distance = Motion.length(path[0...stop])
        while true {
            try signal.check()
            try await Task.sleep(for: .seconds(1 / hz))
            let current = cursor
            let left = min(2, deadline - Clock.now)
            guard left > 0 else { throw DesktopError.timeout("drag observation") }
            let target = try await Deadline.raceThrowing(nanoseconds: UInt64(left * 1e9),
                                                        timeoutError: DesktopError.timeout("drag observation")) {
                try await guide(current, deadline)
            }
            try signal.check()
            guard Clock.now < deadline else { throw DesktopError.timeout("drag deadline") }
            if target.distance(to: cursor) < 0.5 { break }
            let segment: [Motion.Sample]
            if midway && target.distance(to: goal) < 0.5 {
                let time = path[stop].time
                segment = path[(stop+1)...].map { Motion.Sample(point: $0.point, time: $0.time-time) }
            } else {
                guard corrections < 3 else { throw DesktopError.destinationChanged("target still moving") }
                corrections += 1
                segment = Array(try Motion.drag([cursor, target], durationMs: nil, hz: hz).dropFirst())
            }
            midway = false
            let route = segment.map(\.point)
            guard let start = segment.first, let end = segment.last, Clock.now + end.time < deadline else {
                throw DesktopError.timeout("insufficient time to correct drag")
            }
            distance += cursor.distance(to: start.point) + Motion.length(segment[...])
            guard distance <= 12_000 else { throw DesktopError.refused("drag travel limit") }
            try checkPath(route)
            try await play(segment, button: button) { try checkPath(route) }
            cursor = end.point
        }
        try checkPath([cursor])
        return (cursor, corrections)
    }

    private func scroll(_ at: ScreenPoint, dx: Int, dy: Int, guardPane: Guard, observe: ScrollCheck?) async throws -> String {
        let steps = WheelPlan(dx: dx, dy: dy).steps
        var x = 0, y = 0, sinceCheck = 0
        var note: String?
        for (index, step) in steps.enumerated() {
            if index % 3 == 0 { try guardPane() }
            try wheel(at, dx: step.dx, dy: step.dy, phase: steps.count == 1 ? 0 : (index == 0 ? 1 : 2))
            x += step.dx
            y += step.dy
            sinceCheck += max(abs(step.dx), abs(step.dy))
            let done = index == steps.count - 1
            if let observe, sinceCheck >= 72 || done {
                note = try await observe(done)
                sinceCheck = 0
                if note != nil { break }
            }
            if !done { try await Task.sleep(for: .milliseconds(9)) }
        }
        if steps.count > 1 {
            try guardPane()
            try wheel(at, dx: 0, dy: 0, phase: 4)
        }
        return "scroll sent [\(x),\(y)] of [\(dx),\(dy)] · " + (note ?? "displacement unverified")
    }

    private func wheel(_ at: ScreenPoint, dx: Int, dy: Int, phase: Int64) throws {
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0) else {
            throw DesktopError.failed("cannot create scroll event")
        }
        event.location = CGPoint(x: at.x, y: at.y)
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        if phase != 0 { event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase) }
        try emit(event)
    }

    func finishAccessibilityEvent() throws {
        guard let event = CGEvent(source: source) else { throw DesktopError.failed("cannot finish event") }
        event.type = .flagsChanged
        try emit(event, stage: stage)
    }
}

private final class Contacts: @unchecked Sendable {
    private let sink: Hand.Sink
    private let cursor: @Sendable () -> ScreenPoint?
    private let lock = NSLock()
    private var ups = [CGEvent]()

    init(sink: @escaping Hand.Sink, cursor: @escaping @Sendable () -> ScreenPoint?) {
        self.sink = sink
        self.cursor = cursor
    }

    func push(_ up: CGEvent) { lock.withLock { ups.append(up) } }

    func pop(flags: CGEventFlags, point: ScreenPoint? = nil) {
        lock.withLock {
            guard let event = ups.popLast() else { return }
            if let point { event.location = CGPoint(x: point.x, y: point.y) }
            event.flags = flags
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            sink(event)
        }
    }

    func releaseAll() {
        lock.withLock {
            while let event = ups.popLast() {
                if event.type != .keyUp, event.type != .flagsChanged, let p = cursor() {
                    event.location = CGPoint(x: p.x, y: p.y)
                }
                event.flags = []
                event.timestamp = DispatchTime.now().uptimeNanoseconds
                sink(event)
            }
        }
    }
}
