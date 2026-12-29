import Foundation
import Testing
@testable import RCUCore

private let bounds = ScreenRect(x: -1600, y: 170, width: 1200, height: 900)
private let view = LiveView(bounds: bounds, width: 800, height: 600)
private let button = Landmark(role: "Button", name: "Sichern", frame: bounds)
private let click = Action.click(.name("@1"), .left, 1, [])

private actor Screen: DesktopIO {
    var received = [Action]()
    var failure: (index: Int, error: any Error)?
    var onCapture: (@Sendable (Turn) async throws -> Void)?
    var life: OperationSignal?
    var captures = 0

    func interrupt() { life?.revoke("physical takeover") }
    func failInput(_ index: Int, with error: any Error) { failure = (index, error) }
    func interceptCapture(_ hook: @escaping @Sendable (Turn) async throws -> Void) { onCapture = hook }
    func begin(_ name: String?, stop: OperationSignal) { life = stop }
    func inspect(_ turn: Turn) async throws -> Observation {
        captures += 1
        let hook = onCapture
        onCapture = nil
        try await hook?(turn)
        return Observation("Window", image: Data([1]), view: view, controls: turn.find == nil ? [button] : [])
    }
    func admit(_ actions: [Action]) {}
    func perform(_ action: Action, next: Action?, allow: Set<RiskClass>) throws -> String {
        received.append(action)
        if let failure, failure.index == received.count { throw failure.error }
        if case .move = action { interrupt() }
        return "fixture receipt \(received.count)"
    }
    func end() { life = nil }
}

private struct Session {
    let screen = Screen()
    let engine: TaskEngine
    let lease = DesktopLease()
    init() { engine = TaskEngine(desktop: screen) }

    func run(_ turn: Turn) async throws -> Reply {
        try await lease.run(OperationContext()) { try await engine.run(turn) }
    }
    func frame() async throws -> String {
        let reply = try await run(Turn(app: "Example"))
        return String(reply.text.split(separator: " ")[1])
    }
}

@Suite struct LiveTests {
    @Test func badLastTargetRefusesWholeBatch() async throws {
        let session = Session()
        let frame = try await session.frame()
        for bad in [Target.name("@2"), .name("missing"), .point(.init(x: 800, y: 0)), .point(.init(x: -1, y: 10))] {
            await #expect(throws: DesktopError.self) {
                try await session.run(Turn(frame: frame, actions: [click, .move(bad)]))
            }
        }
        #expect(await session.screen.received.isEmpty)
    }

    @Test func staleFramesAndFilteredControlsAreNeverRebound() async throws {
        let session = Session()
        let old = try await session.frame()
        let found = try await session.run(Turn(frame: old, find: "unknown"))
        let current = String(found.text.split(separator: " ")[1])
        for frame in [old, current] {
            await #expect(throws: DesktopError.self) { try await session.run(Turn(frame: frame, actions: [click])) }
        }
        #expect(await session.screen.received.isEmpty)
    }

    @Test func uncertaintyStopsTheBatchAndReturnsFreshEvidence() async throws {
        let session = Session()
        let frame = try await session.frame()
        await session.screen.failInput(1, with: DesktopError.failed("uncertain"))
        let reply = try await session.run(Turn(frame: frame, actions: [click, click]))
        #expect(reply.stopped)
        #expect(reply.text.contains("partial"))
        #expect(reply.image != nil)
        #expect(await session.screen.received == [click])
        #expect(await session.screen.captures == 2)
        await #expect(throws: DesktopError.self) { try await session.run(Turn(frame: frame, actions: [click])) }
    }

    @Test(arguments: [DispatchStage.untouched, .moved, .modifiers, .started, .menu, .sent, .text])
    func failedActionKeepsItsOwnEvidenceAndSkipsTheWait(stage: DispatchStage) async throws {
        let session = Session()
        let frame = try await session.frame()
        let failure = ActionFailure(DesktopError.failed("dispatch fault"), stage: stage)
        await session.screen.failInput(2, with: failure)
        await session.screen.interceptCapture { turn in
            #expect(turn.wait == nil)
            #expect(turn.keepZoom)
        }
        let reply = try await session.run(Turn(frame: frame, actions: [click, click, click],
                                               wait: ObservationWait(.dialog), keepZoom: true))
        #expect(reply.stopped && reply.image != nil)
        #expect(reply.text.contains("1/3"))
        #expect(reply.text.contains(stage.rawValue))
        #expect(reply.text.contains("dispatch fault"))
        if stage != .started { #expect(!reply.text.contains(DispatchStage.started.rawValue)) }
        #expect(await session.screen.received == [click, click])
        #expect(await session.screen.captures == 2)
    }

    @Test func captureFailurePreservesBothTheDispatchReceiptAndTheStopReason() async throws {
        let session = Session()
        let frame = try await session.frame()
        await session.screen.failInput(2, with: ActionFailure(DesktopError.failed("target shifted"), stage: .moved))
        await session.screen.interceptCapture { _ in throw DesktopError.failed("capture unavailable") }
        let reply = try await session.run(Turn(frame: frame, actions: [click, click]))
        #expect(reply.stopped && reply.image == nil)
        #expect(reply.text.contains("1/2") && reply.text.contains("fixture receipt 1"))
        #expect(reply.text.contains(DispatchStage.moved.rawValue))
        #expect(reply.text.contains("target shifted") && reply.text.contains("capture unavailable"))
        #expect(await session.screen.life == nil)
        await #expect(throws: DesktopError.self) { try await session.run(Turn(frame: frame, actions: [click])) }
        #expect(await session.screen.received == [click, click])
    }

    @Test func waitFollowsTheFinalActionOnceAndReplacesTheShownFrame() async throws {
        let session = Session()
        let old = try await session.frame()
        let wait = ObservationWait(.textFocus, timeoutMs: 200)
        await session.screen.interceptCapture { turn in
            #expect(turn.wait == wait)
            #expect(turn.keepZoom)
            #expect(await session.screen.received == [click, click])
            #expect(await session.lease.currentHolder == OperationContext.current?.id)
        }
        let reply = try await session.run(Turn(frame: old, actions: [click, click], wait: wait, keepZoom: true))
        #expect(!reply.stopped && reply.image != nil)
        await #expect(throws: DesktopError.self) { try await session.run(Turn(frame: old, wait: wait)) }
        #expect(await session.screen.received == [click, click])
        #expect(await session.screen.captures == 2)
    }

    @Test(arguments: [true, false])
    func takeoverDuringObservationDiscardsTheFinalCapture(waiting: Bool) async throws {
        let session = Session()
        let frame = try await session.frame()
        await session.screen.interceptCapture { turn in
            #expect((turn.wait != nil) == waiting)
            await session.screen.interrupt()
            #expect(OperationContext.current?.signal.isRevoked == true)
        }
        let reply = try await session.run(Turn(frame: frame, actions: [click], wait: waiting ? ObservationWait(.menu) : nil))
        #expect(reply.stopped && reply.image == nil)
        #expect(reply.text.contains("takeover") && reply.text.contains("1/1"))
        #expect(await session.lease.currentHolder == nil)
        #expect(await session.screen.life == nil)
        await #expect(throws: DesktopError.self) { try await session.run(Turn(frame: frame, actions: [click])) }
        #expect(await session.screen.received == [click])
    }

    @Test func cancellingARefreshWhileWaitingCannotPublishItsImage() async throws {
        let session = Session()
        let frame = try await session.frame()
        await session.screen.interceptCapture { turn in
            #expect(turn.wait?.condition == .window)
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let task = Task { try await session.run(Turn(frame: frame, wait: ObservationWait(.window))) }
        let reply = try await task.value
        #expect(reply.stopped && reply.image == nil)
        #expect(await session.screen.life == nil)
        #expect(await session.lease.currentHolder == nil)
        #expect(await session.screen.received.isEmpty)
    }

    @Test func alreadyElapsedDeadlineRevokesTheOperationBeforeDesktopWork() async throws {
        let session = Session()
        let frame = try await session.frame()
        let expired = OperationContext(deadlineUptime: ProcessInfo.processInfo.systemUptime - 1)
        try await session.lease.run(expired) {
            await #expect(throws: DesktopError.self) {
                try await session.engine.run(Turn(frame: frame, actions: [click]))
            }
            #expect(expired.signal.isRevoked)
        }
        #expect(await session.screen.received.isEmpty)
        #expect(await session.screen.captures == 1)
    }

    @Test func expiryDuringWaitKeepsSentReceiptAndDiscardsCapture() async throws {
        let session = Session()
        let frame = try await session.frame()
        await session.screen.interceptCapture { _ in
            OperationContext.current?.signal.revoke("expired during capture")
        }
        let reply = try await session.run(Turn(frame: frame, actions: [click], wait: ObservationWait(.dialog)))
        #expect(reply.stopped && reply.image == nil)
        #expect(reply.text.contains("1/1") && reply.text.contains("expired during capture"))
        #expect(await session.screen.received == [click])
        #expect(await session.screen.life == nil)
    }

    @Test func takeoverDuringBatchInvalidatesEverything() async throws {
        let session = Session()
        let frame = try await session.frame()
        let move = Action.move(.name("sichern"))
        let reply = try await session.run(Turn(frame: frame, actions: [move, click]))
        #expect(reply.stopped && reply.image == nil)
        #expect(reply.text.contains("takeover"))
        #expect(await session.screen.received == [move])
        #expect(await session.screen.captures == 1)
        #expect(await session.lease.currentHolder == nil)
        await #expect(throws: DesktopError.self) { try await session.run(Turn(frame: frame, actions: [click])) }
    }

    @Test func takeoverBetweenFramesBlocksInput() async throws {
        let session = Session()
        let frame = try await session.frame()
        await session.screen.interrupt()
        await #expect(throws: DesktopError.self) { try await session.run(Turn(frame: frame, actions: [click])) }
        #expect(await session.screen.received.isEmpty)
    }

    @Test func onlyEnabledVisibleMenuItemsCanBeChosen() throws {
        let options = [
            MenuCommand(path: ["Ablage", "Sichern"]),
            MenuCommand(path: ["Ablage", "Drucken"], enabled: false),
            MenuCommand(path: ["Ablage", "Sichern unter"], alternate: true)
        ]
        let observation = Observation("Menu", image: nil, view: view, commands: options)
        try observation.validate([.choose(1)])
        for i in [0,2,3,4] {
            #expect(throws: DesktopError.self) { try observation.validate([.choose(i)]) }
        }
    }

    @Test func duplicateLocalizedNamesRequireShownReference() throws {
        #expect(try Landmark.resolve("SICHERN", in: [button]) == 0)
        #expect(throws: DesktopError.self) { try Landmark.resolve("Sichern", in: [button, button]) }
        #expect(try Landmark.resolve("@2", in: [button, button]) == 1)
    }

    @Test func zoomHasItsOwnCoordinatesOnASecondaryDisplay() throws {
        let point = ScreenPoint(x: 790, y: 555)
        let actual = try view.screen(point)
        #expect(view.pixel(actual) == point)
        let crop = try view.detail(at: point, window: bounds)
        #expect(crop.maxX == bounds.maxX && crop.maxY == bounds.maxY)
        let detail = LiveView(bounds: crop, width: 960, height: 720)
        let pixel = try #require(detail.pixel(actual))
        #expect(try detail.screen(pixel) == actual)
        #expect(throws: DesktopError.self) { try detail.screen(.init(x: .nan, y: 8)) }
    }
}
