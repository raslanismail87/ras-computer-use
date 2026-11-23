import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

/// What a posted event carried, read while it is posted.
struct PostedEvent: Sendable {
    var type: CGEventType
    var point: ScreenPoint
    var pressure: Double
    var subtype: Int64
    var keyCode: Int64
    var text: [UInt16]
    var flags: CGEventFlags
    var entering: Bool
    var revoked: Bool
}

final class PostedLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [PostedEvent] = []
    let signal: OperationSignal
    var revokeAfter: ((PostedEvent, Int) -> Bool)?

    init(signal: OperationSignal = OperationSignal()) { self.signal = signal }

    func sink(_ e: CGEvent, _ t: EventPoster.Target) {
        var length = 0
        var units = [UInt16](repeating: 0, count: 64)
        if e.type == .keyDown || e.type == .keyUp { e.keyboardGetUnicodeString(maxStringLength: 64, actualStringLength: &length, unicodeString: &units) }
        let posted = PostedEvent(type: e.type, point: ScreenPoint(x: e.location.x, y: e.location.y),
                                 pressure: e.getDoubleValueField(.mouseEventPressure), subtype: e.getIntegerValueField(.mouseEventSubtype),
                                 keyCode: e.getIntegerValueField(.keyboardEventKeycode), text: Array(units.prefix(length)), flags: e.flags,
                                 entering: e.getIntegerValueField(.tabletProximityEventEnterProximity) == 1, revoked: signal.isRevoked)
        let n: Int = lock.withLock {
            events.append(posted)
            return events.count
        }
        if revokeAfter?(posted, n) == true { signal.revoke("cancelled") }
    }

    var all: [PostedEvent] { lock.withLock { events } }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
    var value: Int { lock.withLock { n } }
}

@Suite struct StrokeInputTests {
    static func poster(_ log: PostedLog, _ label: String) -> EventPoster {
        let poster = EventPoster(sink: { log.sink($0, $1) }, label: label)
        poster.strokeFloorMicros = 1000
        // The machine running the tests may have a key held; what the person holds is each test's own choice.
        poster.modifierHeldByPerson = { false }
        return poster
    }

    @Test func aDrawBatchDeliversEveryPointOfEveryStrokeWithoutHolds() async throws {
        let log = PostedLog()
        let a = [ScreenPoint(x: 10, y: 10), ScreenPoint(x: 20, y: 10), ScreenPoint(x: 31, y: 16)]
        let b = [ScreenPoint(x: 50, y: 50), ScreenPoint(x: 60, y: 55)]
        try await Self.poster(log, "test.draw").run(signal: log.signal) {
            try $0.draw([Stroke(points: a), Stroke(points: b)], pacingMicros: 1000, modifiers: [], target: .process(0))
        }
        let types = log.all.map(\.type)
        let arrival = Array(repeating: CGEventType.mouseMoved, count: EventPoster.arrivalSteps)
        #expect(types == arrival + [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp,
                                    .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp])
        #expect(log.all.filter { $0.type == .leftMouseDragged }.map(\.point) == [a[1], a[2], b[1]])
        #expect(log.all.first { $0.type == .leftMouseDown }?.point == a[0])
        // A plain stroke is plain pointer input: no pen is announced.
        #expect(!types.contains(.tabletProximity))
        #expect(log.all.allSatisfy { $0.subtype == 0 })
    }

    @Test func thePointerGlidesOntoTheFirstPointBeforeItPresses() async throws {
        let log = PostedLog()
        let a = [ScreenPoint(x: 100, y: 100), ScreenPoint(x: 300, y: 100)]
        let b = [ScreenPoint(x: 100, y: 300), ScreenPoint(x: 300, y: 300)]
        try await Self.poster(log, "test.arrive").run(signal: log.signal) {
            try $0.draw([Stroke(points: a), Stroke(points: b)], pacingMicros: 1000, modifiers: [], target: .process(0))
        }
        let all = log.all
        let press = all.firstIndex { $0.type == .leftMouseDown }!
        let glide = all[..<press].filter { $0.type == .mouseMoved }.map(\.point)
        #expect(glide.count == EventPoster.arrivalSteps + 1 && glide.last == a[0])
        // Each sample is nearer than the one before, and all lie on the side where the strokes are.
        let distances = glide.map { hypot($0.x - a[0].x, $0.y - a[0].y) }
        #expect(zip(distances, distances.dropFirst()).allSatisfy { $0 > $1 })
        #expect(glide.allSatisfy { $0.x >= 100 && $0.y >= 100 })
        // Only the first press of a batch needs it: the second stroke starts with one move.
        let second = all.firstIndex { $0.type == .leftMouseDown && $0.point == b[0] }!
        let up = all.firstIndex { $0.type == .leftMouseUp }!
        #expect(all[(up + 1)..<second].map(\.type) == [.mouseMoved])
    }

    @Test func aGestureForAnotherAppWaitsWhileThePersonHoldsAModifier() async throws {
        let log = PostedLog()
        let asked = Counter()
        let poster = Self.poster(log, "test.modifier.wait")
        // Held for the first five looks, as while a capital letter is typed elsewhere.
        poster.modifierHeldByPerson = { asked.next() <= 5 }
        let postedBeforeRelease = Counter()
        log.revokeAfter = { _, _ in if asked.value <= 5 { _ = postedBeforeRelease.next() }; return false }
        try await poster.run(signal: log.signal) {
            try $0.draw([Stroke(points: [ScreenPoint(x: 10, y: 10), ScreenPoint(x: 30, y: 10)])], pacingMicros: 1000, modifiers: [], target: .process(0))
        }
        #expect(asked.value > 5 && postedBeforeRelease.value == 0)
        #expect(log.all.contains { $0.type == .leftMouseDown })
    }

    @Test func aModifierHeldByAKeydownStepRidesOnEveryEventUntilItIsReleased() async throws {
        let log = PostedLog()
        let poster = Self.poster(log, "test.modifier.held")
        try await poster.run(signal: log.signal) {
            try $0.key(KeyCombo(key: "shift"), target: .process(0), phase: .down)
            try $0.click(ScreenPoint(x: 5, y: 5), button: .left, count: 1, modifiers: [], target: .process(0))
            try $0.key(KeyCombo(key: "shift"), target: .process(0), phase: .up)
            try $0.click(ScreenPoint(x: 9, y: 9), button: .left, count: 1, modifiers: [], target: .process(0))
        }
        let presses = log.all.filter { $0.type == .leftMouseDown }
        #expect(presses.count == 2)
        guard presses.count == 2 else { return }
        #expect(presses[0].flags.contains(.maskShift) && !presses[1].flags.contains(.maskShift))
        // The key itself went down and up as a modifier does: one flags change each way, no ordinary key event.
        #expect(log.all.filter { $0.type == .flagsChanged }.count == 2 && !log.all.contains { $0.type == .keyDown })
    }

    @Test func aPlainClickCarriesNoModifierWhateverTheSourceRemembers() async throws {
        let log = PostedLog()
        try await Self.poster(log, "test.flags.plain").run(signal: log.signal) {
            try $0.click(ScreenPoint(x: 5, y: 5), button: .left, count: 1, modifiers: [.command], target: .process(0))
            try $0.click(ScreenPoint(x: 5, y: 5), button: .left, count: 1, modifiers: [], target: .process(0))
        }
        let presses = log.all.filter { $0.type == .leftMouseDown }
        #expect(presses.count == 2 && presses[0].flags.contains(.maskCommand))
        #expect(presses.last?.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl]).isEmpty == true)
    }

    @Test func aSharpTurnIsSampledTwiceAndAGentleBendOnce() async throws {
        let log = PostedLog()
        // A hatch: right, down, back left. Both turns are right angles; the last point ends the stroke.
        let hatch = [ScreenPoint(x: 0, y: 0), ScreenPoint(x: 40, y: 0), ScreenPoint(x: 40, y: 6), ScreenPoint(x: 0, y: 6)]
        let bend = [ScreenPoint(x: 0, y: 20), ScreenPoint(x: 10, y: 21), ScreenPoint(x: 20, y: 24), ScreenPoint(x: 30, y: 29)]
        try await Self.poster(log, "test.corners").run(signal: log.signal) {
            try $0.draw([Stroke(points: hatch, pressures: [0.4, 0.5, 0.6, 0.7]), Stroke(points: bend)], pacingMicros: 1000, modifiers: [], target: .process(0))
        }
        let drags = log.all.filter { $0.type == .leftMouseDragged }
        #expect(drags.map(\.point) == [hatch[1], hatch[1], hatch[2], hatch[2], hatch[3], bend[1], bend[2], bend[3]])
        // The repeated sample is the same sample: same place, same pressure.
        #expect(abs(drags[0].pressure - drags[1].pressure) < 0.001 && abs(drags[2].pressure - drags[3].pressure) < 0.001)
    }

    @Test func aPenStrokeAnnouncesThePenCarriesItsPressuresAndWithdrawsIt() async throws {
        let log = PostedLog()
        let points = (0..<5).map { ScreenPoint(x: Double($0) * 10, y: 5) }
        let pressures = [0.2, 0.6, 1.0, 0.6, 0.2]
        try await Self.poster(log, "test.pen").run(signal: log.signal) {
            try $0.draw([Stroke(points: points, pressures: pressures)], pacingMicros: 1000, modifiers: [], target: .process(0))
        }
        let all = log.all
        #expect(all.first?.type == .tabletProximity && all.first?.entering == true)
        #expect(all.last?.type == .tabletProximity && all.last?.entering == false)
        let pen = all.filter { $0.type == .leftMouseDown || $0.type == .leftMouseDragged }
        #expect(pen.map(\.subtype) == Array(repeating: 1, count: 5))
        #expect(zip(pen.map(\.pressure), pressures).allSatisfy { abs($0 - $1) < 0.001 })
        #expect(all.first { $0.type == .leftMouseUp }?.pressure == 0)
    }

    @Test func aCancelledPenStrokeReleasesTheButtonAndWithdrawsThePen() async {
        let log = PostedLog()
        log.revokeAfter = { e, _ in e.type == .leftMouseDragged && log.all.filter { $0.type == .leftMouseDragged }.count == 3 }
        let points = (0..<40).map { ScreenPoint(x: Double($0), y: 5) }
        await #expect(throws: DesktopError.self) {
            try await Self.poster(log, "test.pen.cancel").run(signal: log.signal) {
                try $0.draw([Stroke(points: points, pressures: Array(repeating: 0.5, count: 40)), Stroke(points: points)],
                            pacingMicros: 1000, modifiers: [], target: .process(0))
            }
        }
        #expect(log.all.filter { $0.type == .leftMouseDragged }.count == 3)
        let after = log.all.filter(\.revoked)
        #expect(after.map(\.type) == [.leftMouseUp, .tabletProximity])
        #expect(after.last?.entering == false)
    }

    @Test func tabsAndLineBreaksAreTypedAsTheirKeys() async throws {
        let log = PostedLog()
        try await Self.poster(log, "test.type.keys").run(signal: log.signal) { try $0.type("ab\tc\nd", target: .process(0)) }
        let downs = log.all.filter { $0.type == .keyDown }
        #expect(downs.count == 5)
        guard downs.count == 5 else { return }
        #expect(String(utf16CodeUnits: downs[0].text, count: downs[0].text.count) == "ab")
        #expect(downs[1].keyCode == Int64(kVK_Tab))
        #expect(String(utf16CodeUnits: downs[2].text, count: downs[2].text.count) == "c")
        #expect(downs[3].keyCode == Int64(kVK_Return))
        #expect(String(utf16CodeUnits: downs[4].text, count: downs[4].text.count) == "d")
    }

    @Test func oneKeyEventNeverCarriesMoreThanItCanHoldOrHalfACharacter() async throws {
        let log = PostedLog()
        let text = String(repeating: "👩‍🎨", count: 9) + "é" + String(repeating: "x", count: 30)
        try await Self.poster(log, "test.type.units").run(signal: log.signal) { try $0.type(text, target: .process(0)) }
        let chunks = log.all.filter { $0.type == .keyDown }.map(\.text)
        #expect(chunks.allSatisfy { $0.count <= 20 && !$0.isEmpty })
        #expect(chunks.reduce([], +) == Array(text.utf16))
        // No chunk ends between the halves of a surrogate pair.
        #expect(chunks.allSatisfy { !UTF16.isLeadSurrogate($0.last!) })
    }

    @Test func aModifierReleaseCarriesOnlyTheModifiersStillDown() async throws {
        let log = PostedLog()
        try await Self.poster(log, "test.mods").run(signal: log.signal) {
            try $0.click(ScreenPoint(x: 1, y: 1), button: .left, count: 1, modifiers: [.shift, .command], target: .process(0))
        }
        // Modifier keys arrive as flags-changed events: two presses, then two releases.
        let changes = log.all.filter { $0.type == .flagsChanged }
        #expect(changes.count == 4)
        guard changes.count == 4 else { return }
        #expect(changes[2].flags.contains(.maskShift) && !changes[2].flags.contains(.maskCommand))
        #expect(!changes[3].flags.contains(.maskShift) && !changes[3].flags.contains(.maskCommand))
    }

    @Test func aStrokeIsNeverDrawnFasterThanTheAppReceivesItsPoints() async throws {
        let log = PostedLog()
        let poster = Self.poster(log, "floor")
        poster.strokeFloorMicros = 20_000
        let points = (0..<6).map { ScreenPoint(x: 10 + Double($0) * 10, y: 10) }
        let start = DispatchTime.now()
        try await poster.run { try $0.draw([Stroke(points: points)], pacingMicros: 1000, modifiers: [], target: .process(0)) }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        // Five gaps between six points at no less than 20 ms each, whatever pace the caller asked for.
        #expect(ms >= 95, "\(ms) ms")
    }
}
