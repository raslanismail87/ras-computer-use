import Foundation
import Testing
@testable import RCUCore

final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ v: T) { _value = v }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
    func update(_ f: (inout T) -> Void) { lock.withLock { f(&_value) } }
}

@Suite struct OperationTests {
    @Test func revokedSignalRefusesNewMutations() throws {
        let s = OperationSignal()
        try s.mutation { }
        s.revoke("cancelled")
        #expect(throws: DesktopError.self) { try s.mutation { } }
        #expect(s.activeMutations == 0)
    }

    @Test func cancelledQueuedRequestNeverStarts() async throws {
        let lease = DesktopLease()
        let gate = Box(false)
        let started = Box<[String]>([])
        let holder = Task {
            try await lease.run(OperationContext(id: "a")) {
                started.update { $0.append("a") }
                while !gate.value { try? await Task.sleep(nanoseconds: 2_000_000) }
            }
        }
        while started.value.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        let queued = Task {
            try await lease.run(OperationContext(id: "b")) { started.update { $0.append("b") } }
        }
        while await lease.waiting == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        queued.cancel()
        let outcome = await queued.result
        #expect((try? outcome.get()) == nil)
        gate.value = true
        _ = await holder.result
        #expect(started.value == ["a"])
        let holderAfter = await lease.currentHolder, waitingAfter = await lease.waiting
        #expect(holderAfter == nil && waitingAfter == 0)
        // The lease is free again for the next request.
        try await lease.run(OperationContext(id: "c")) { started.update { $0.append("c") } }
        #expect(started.value == ["a", "c"])
    }

    @Test func acquisitionAndCancellationRacesReleaseExactlyOnce() async throws {
        let lease = DesktopLease()
        let inside = Box(0)
        let maxInside = Box(0)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<60 {
                group.addTask {
                    let t = Task {
                        try await lease.run(OperationContext(id: "op\(i)")) {
                            inside.update { $0 += 1 }
                            maxInside.update { $0 = max($0, inside.value) }
                            try? await Task.sleep(nanoseconds: UInt64(i % 3) * 300_000)
                            inside.update { $0 -= 1 }
                        }
                    }
                    if i % 2 == 0 { t.cancel() }
                    _ = await t.result
                }
            }
        }
        #expect(maxInside.value <= 1)
        let holderAfter = await lease.currentHolder, waitingAfter = await lease.waiting
        #expect(holderAfter == nil && waitingAfter == 0)
        try await lease.run(OperationContext()) { }
    }

    @Test func ownershipIsHandedOnOnlyAfterNativeWorkStops() async throws {
        let lease = DesktopLease()
        let ended = Box<Date?>(nil)
        // The first call returns (as a deadline would) while one of its native mutations is still running.
        try await lease.run(OperationContext(id: "a")) {
            let signal = OperationContext.current!.signal
            try signal.begin()
            Task.detached {
                try? await Task.sleep(nanoseconds: 150_000_000)
                ended.value = Date()
                signal.end()
            }
        }
        let secondStart = Box<Date?>(nil)
        try await lease.run(OperationContext(id: "b")) { secondStart.value = Date() }
        let end = try #require(ended.value), start = try #require(secondStart.value)
        #expect(start >= end)
    }

    @Test func finishedOperationCannotActAgain() async throws {
        let lease = DesktopLease()
        let ctx = OperationContext()
        try await lease.run(ctx) { }
        #expect(ctx.signal.isRevoked)
        #expect(throws: DesktopError.self) { try ctx.signal.mutation { } }
    }
}

/// A desktop that records the order of performed actions and lets a test act when a given action arrives.
@Suite struct CancellationTests {
    @Test func cancellationDuringAReactionWaitSendsNoLaterInput() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Go")] }
        let program = Program(steps: [
            Step(id: 1, action: .key, text: "a", expect: .windowAppears("Never")),
            Step(id: 2, action: .key, text: "b"),
        ], doneWhen: .exists(Target(label: "Go")))
        let engine = TaskEngine(desktop: d, planner: nil)
        let started = Date()
        let task = Task { await engine.run(program: program, request: GoalRequest(app: "Fake", goal: "keys")) }
        while d.performed.isEmpty { try? await Task.sleep(nanoseconds: 2_000_000) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let r = await task.value
        #expect(r.status != .succeeded)
        #expect(r.cancellation != nil, "\(r.compactText)")
        #expect(d.performed.count == 1)
        #expect(Date().timeIntervalSince(started) < 2.5)
    }

    @Test func revokedOperationStopsBeforeTheNextStep() async {
        let d = FakeDesktop()
        let ctx = OperationContext()
        d.mutate { $0.elements = [el("e1", "AXButton", "One"), el("e2", "AXButton", "Two")] }
        d.onPerform = { action in
            if case .press(let h) = action, h.ref == "e1" { ctx.signal.revoke("the time budget ran out") }
        }
        let program = Program(steps: [
            Step(id: 1, action: .press, target: Target(ref: "e1")),
            Step(id: 2, action: .press, target: Target(ref: "e2")),
        ], doneWhen: .exists(Target(label: "Two")))
        let r = await OperationContext.$current.withValue(ctx) {
            await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "press"))
        }
        let pressed = d.performed.compactMap { a -> String? in if case .press(let h) = a { return h.ref }; return nil }
        #expect(pressed == ["e1"])
        #expect(r.status == .failed && r.cancellation == "the time budget ran out")
    }

    @Test func expiredBudgetRevokesTheOperation() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "One")] }
        let ctx = OperationContext()
        let program = Program(steps: [Step(id: 1, action: .wait, amount: 6000), Step(id: 2, action: .press, target: Target(ref: "e1"))])
        let r = await OperationContext.$current.withValue(ctx) {
            await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "wait", timeBudgetMs: 200))
        }
        #expect(r.status == .failed && r.cancellation != nil)
        #expect(ctx.signal.isRevoked)
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(!d.performed.contains { if case .press = $0 { return true }; return false })
    }
}

@Suite struct DeliveryEvidenceTests {
    static func buttonDesktop(reactAfterMs: Int?) -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "New")] }
        if let delay = reactAfterMs {
            d.reactionDelayMs = delay
            d.react = { action, s in
                guard case .press = action else { return nil }
                s.windows.append(WindowInfo(ref: "w2", title: "Untitled", role: "AXWindow", isFocused: true))
                return .windowCreated
            }
        }
        return d
    }

    static func presses(_ d: FakeDesktop) -> Int {
        d.performed.filter { a in if case .press = a { return true }; if case .click = a { return true }; return false }.count
    }

    @Test func aDelayedEffectIsNotRepeated() async {
        let d = Self.buttonDesktop(reactAfterMs: 500)
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"), expect: .windowAppears("Untitled"), timeoutMs: 200)])
        _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "new document"))
        #expect(Self.presses(d) == 1)
    }

    @Test func inputWithNoEffectAtAllIsRepeatedWithRealInputOnce() async {
        let d = Self.buttonDesktop(reactAfterMs: nil)
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"), expect: .windowAppears("Untitled"), timeoutMs: 300)])
        _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "new document"))
        #expect(Self.presses(d) == 2)
        #expect(d.performed.contains { if case .click = $0 { return true }; return false })
    }

    @Test func anUnrelatedNotificationDoesNotProveTheEffect() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Apply"), el("e2", "AXTextField", "Name", value: "old")] }
        d.react = { _, _ in .layoutChanged }
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"),
                                           expect: .valueEquals(Target(role: "AXTextField", label: "Name"), "new"), timeoutMs: 300)],
                              doneWhen: .valueEquals(Target(role: "AXTextField", label: "Name"), "new"))
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "apply"))
        #expect(r.status != .succeeded)
        #expect(Self.presses(d) == 1)
    }
}

/// A planner whose round takes `ms` and reports two parallel drafts of `ms` each.
final class ParallelPlanner: Planner, @unchecked Sendable {
    let ms: Double
    let program: Program
    init(ms: Double, program: Program) { self.ms = ms; self.program = program }
    func plan(_ request: PlanRequest) async throws -> PlanResponse {
        try? await Task.sleep(nanoseconds: UInt64(ms * 1e6))
        return PlanResponse(program: program, raw: "", usage: [ModelUsage(model: "m", latencyMs: ms, cost: 0.001),
                                                                ModelUsage(model: "m", latencyMs: ms, costReported: false)])
    }
    func answer(question: String, observation: String, sessionId: String) async throws -> (String, ModelUsage) { ("", ModelUsage(model: "m", latencyMs: 0)) }
}

@Suite struct TimingTests {
    @Test func parallelDraftsCountOnceAsElapsedAndTwiceAsProviderTime() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Go")] }
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))], doneWhen: .exists(Target(ref: "e1")))
        let r = await TaskEngine(desktop: d, planner: ParallelPlanner(ms: 200, program: program)).run(GoalRequest(app: "Fake", goal: "go"))
        let t = r.timing
        #expect(t.planMs >= 190 && t.planMs < 320, "\(t.planMs)")
        #expect(t.planProviderMs == 400 && t.planningCalls == 2 && t.planningRounds == 1)
        #expect(t.planMs <= t.totalMs)
        // Phases never overlap: the remainder is the engine's own time and is not negative.
        #expect(t.engineMs >= -1, "\(t.engineMs)")
        #expect(!t.costComplete && abs(t.modelCost - 0.001) < 1e-9)
    }

    @Test func nestedObservationsAreCountedOnce() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXIncrementor", "Width", value: "10")] }
        d.react = { action, s in
            if case .type(let t) = action { s.elements[0].value = t; return .valueChanged }
            return nil
        }
        // A `set` whose value write is ignored reads the value back inside the action (observations nested in it).
        let program = Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "800")], doneWhen: .valueEquals(Target(ref: "e1"), "800"))
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "width"))
        let t = r.timing
        let phases = t.observeMs + t.planMs + t.judgeMs + t.actionMs + t.waitMs
        #expect(phases <= t.totalMs + 1, "phases \(phases) total \(t.totalMs)")
    }
}
