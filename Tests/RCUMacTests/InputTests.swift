import CoreGraphics
import Foundation
import RCUCore
import Testing
@testable import RCUMac

private final class RecordedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events = [(CGEventType, CGPoint)]()

    var types: [CGEventType] { lock.withLock { events.map(\.0) } }
    var last: CGPoint? { lock.withLock { events.last?.1 } }
    func record(_ e: CGEvent) { lock.withLock { events.append((e.type, e.location)) } }
}

@Suite struct InputTests {
    @Test func takeoverDuringContactReleasesAtCurrentLocationImmediately() async throws {
        let signal = OperationSignal()
        let recorder = RecordedEvents()
        let p = ScreenPoint(x: 44, y: 33)
        let hand = try Hand(signal: signal, authorize: {}, readCursor: { ScreenPoint(x: 72, y: 49) }, sink: recorder.record)
        let gesture = Action.drag([.point(p), .point(.init(x: 80, y: 90))], .left, [.shift], 250)
        await #expect(throws: DesktopError.self) {
            try await hand.contact(gesture, at: [p, .init(x: 80, y: 90)], landing: {}, duringDrag: {
                signal.revoke("interrupted")
                #expect(recorder.types.contains(.leftMouseUp))
            })
        }
        let types = recorder.types
        #expect(hand.stage == .started)
        #expect(types.filter { $0 == .leftMouseDown }.count == 1)
        #expect(types.filter { $0 == .leftMouseUp }.count == 1)
        #expect(types.suffix(2).first == .leftMouseUp)
        #expect(types.count >= 4)
        hand.release()
        #expect(recorder.types == types)
    }

    @Test func movementDuringApproachNeverBecomesAClick() async throws {
        let signal = OperationSignal()
        let recorder = RecordedEvents()
        let p = ScreenPoint(x: 13, y: 19)
        let hand = try Hand(signal: signal, authorize: {}, readCursor: { p }, sink: recorder.record)
        await #expect(throws: DesktopError.self) {
            try await hand.contact(.click(.point(p), .left, 2, []), at: [p], landing: {
                throw DesktopError.destinationChanged("sheet appeared")
            }, duringDrag: {})
        }
        #expect(recorder.types.isEmpty)
        #expect(hand.stage == .untouched)
        #expect(hand.sentAt == nil)
    }

    @Test func movementAndModifiersRemainDistinctFromARefusedPress() async throws {
        let recorder = RecordedEvents()
        let start = ScreenPoint(x: 4, y: 7)
        let target = ScreenPoint(x: 26, y: 14)
        let hand = try Hand(signal: OperationSignal(), authorize: {}, readCursor: { start }, sink: recorder.record)
        try await hand.move(target, width: 18, check: {})
        #expect(hand.stage == .moved)
        #expect(hand.sentAt != nil)
        await #expect(throws: DesktopError.self) {
            try await hand.contact(.click(.point(target), .left, 1, [.shift]), at: [target], landing: {
                throw DesktopError.destinationChanged("target moved")
            }, duringDrag: {})
        }
        #expect(hand.stage == .modifiers)
        #expect(!recorder.types.contains(.leftMouseDown))
        #expect(recorder.types.filter { $0 == .flagsChanged }.count == 2)
    }

    @Test func takeoverBetweenTextChunksPreventsMoreTyping() async throws {
        let signal = OperationSignal()
        let recorder = RecordedEvents()
        let hand = try Hand(signal: signal, authorize: {}, sink: recorder.record)
        await #expect(throws: DesktopError.self) {
            try await hand.type("123456789012345üΑΒΓ") {
                if !recorder.types.isEmpty { signal.revoke("changed focus") }
            }
        }
        #expect(recorder.types == [.keyDown, .keyUp])
        #expect(hand.stage == .started)
    }

    @Test func monitorIgnoresOnlyItsOwnTagAndFailsClosedIfDisabled() {
        let life = OperationSignal()
        let w = Watch(stop: life)
        w.received(type: .mouseMoved, stamp: Watch.nonce)
        #expect(!life.isRevoked)
        w.received(type: .tapDisabledByTimeout, stamp: Watch.nonce)
        #expect(life.isRevoked)
        #expect(life.interruption == .monitorLost)
        let next = Watch(stop: OperationSignal())
        next.received(type: .scrollWheel, stamp: 0)
        #expect(next.stop.isRevoked)
        #expect(next.stop.interruption == .externalInput)
        #expect(next.stop.revocationReason == "takeover detected (external input)")
        next.received(type: .tapDisabledByUserInput, stamp: 0)
        #expect(next.stop.interruption == .externalInput)
    }

    @Test func approximateReadingsAreSearchHintsOnly() {
        #expect(Catalog.resembles("Commande enregistrcr", query: "Enregistrer"))
        #expect(!Catalog.resembles("ouvrir", query: "envoyer"))
        #expect(!Catalog.resembles("av", query: "au"))
    }
}

@Suite struct AdaptiveInputTests {
    let a = ScreenPoint(x: 10,y: 10)
    let b = ScreenPoint(x: 100,y: 100)

    @Test func correctionMovesReleaseAndRechecks() async throws {
        let signal = OperationSignal(), recorder = RecordedEvents()
        let c = ScreenPoint(x: 83,y: 109)
        let hand = try Hand(signal: signal, authorize: {}, sink: recorder.record)
        let receipt = try await hand.contact(.drag([.point(a),.name("L")],.left,[],100), at: [a,b],
            landing: {}, duringDrag: {}, guide: { _,_ in c }, checkPath: { _ in })
        #expect(recorder.last == CGPoint(x: 83, y: 109))
        #expect(recorder.types.filter { $0 == .leftMouseDown }.count == 1)
        #expect(recorder.types.filter { $0 == .leftMouseUp }.count == 1)
        #expect(receipt.contains("corrections 1"))
    }

    @Test func revocationWinsAgainstLateEvidence() async throws {
        let signal = OperationSignal(), recorder = RecordedEvents()
        let hand = try Hand(signal: signal, authorize: {}, readCursor: { ScreenPoint(x: 16,y: 20) }, sink: recorder.record)
        await #expect(throws: DesktopError.self) {
            try await hand.contact(.drag([.point(a),.name("L")],.left,[.shift],120), at: [a,b],
                landing: {}, duringDrag: {}, guide: { _,_ in
                    signal.revoke("human takeover")
                    #expect(recorder.types.suffix(2) == [.leftMouseUp, .flagsChanged])
                    return ScreenPoint(x: 34,y: 34)
                }, checkPath: { _ in Issue.record("late result authorized movement") })
        }
        #expect(recorder.types.filter { $0 == .leftMouseUp }.count == 1)
        #expect(recorder.types.suffix(2) == [.leftMouseUp, .flagsChanged])
    }

    @Test func ambiguousResultReleasesAtCurrentPoint() async throws {
        let recorder = RecordedEvents()
        let hand = try Hand(signal: OperationSignal(), authorize: {}, readCursor: { ScreenPoint(x: 25,y: 30) }, sink: recorder.record)
        await #expect(throws: DesktopError.self) {
            try await hand.contact(.drag([.point(a),.point(b)],.left,[],100,tracking:.visual), at: [a,b],
                landing: {}, duringDrag: {}, guide: { _,_ in throw DesktopError.destinationChanged("ambiguous") }, checkPath: { _ in })
        }
        #expect(recorder.last == CGPoint(x: 25,y: 30))
        #expect(recorder.types.filter { $0 == .leftMouseUp }.count == 1)
    }

    @Test func movingForeverStopsAndReleases() async throws {
        let recorder = RecordedEvents()
        let hand = try Hand(signal: OperationSignal(), authorize: {}, readCursor: { ScreenPoint(x: 53, y: 32) },
                            sink: recorder.record)
        await #expect(throws: DesktopError.self) {
            try await hand.contact(.drag([.point(a),.name("L")],.left,[],85), at: [a,b],
                landing: {}, duringDrag: {}, guide: { p, _ in .init(x:p.x+2,y:p.y) }, checkPath: { _ in })
        }
        #expect(recorder.types.filter { $0 == .leftMouseUp }.count == 1)
        #expect(recorder.last == CGPoint(x: 53,y: 32))
    }

    @Test func stopsWheelAfterVisibleRowAndOnTakeover() async throws {
        let recorder = RecordedEvents()
        let hand = try Hand(signal: OperationSignal(), authorize: {}, sink: recorder.record)
        let scroll = Action.scroll(.point(a),0,1000,[])
        let result = try await hand.contact(scroll, at:[a], landing: {}, duringDrag: {}, scrollCheck: { done in
            #expect(!done)
            return "text visible"
        })
        #expect(result.contains("text visible"))
        #expect(recorder.types.count < WheelPlan(dx: 0, dy: 1000).steps.count)
        let signal = OperationSignal(), second = RecordedEvents()
        let other = try Hand(signal: signal, authorize: {}, sink: second.record)
        await #expect(throws: DesktopError.self) {
            try await other.contact(scroll, at:[a], landing: {}, duringDrag: {}, scrollCheck: { _ in
                signal.revoke("human takeover")
                return nil
            })
        }
        #expect(second.types.count + 1 == recorder.types.count)
    }
}
