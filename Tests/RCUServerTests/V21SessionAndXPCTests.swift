import Foundation
import Testing
@testable import RCUCore
@testable import RCUServer

@Suite struct V21SessionAndXPCTests {
    @Test func sessionManagerIsolatesClientsAndCancelsOnlyDisconnectedSubtree() async {
        let registry = OperationRegistry()
        let manager = SessionManager(
            registry: registry,
            ceilingPrivacy: .structural,
            ceilingAttention: .strictBackground
        )

        let sA = manager.session(clientId: "claude", sessionId: "s1", privacy: .full, attention: .foreground)
        let sB = manager.session(clientId: "codex", sessionId: "s1", privacy: .full, attention: .foreground)

        // Isolated ShownStates & StrokeBank instances per session.
        #expect(sA.shown !== sB.shown)
        #expect(sA.strokes !== sB.strokes)
        // Kernel ceilings cannot be loosened.
        #expect(sA.privacy == .structural)
        #expect(sA.attention == .strictBackground)
        #expect(manager.clientCount == 2 && manager.sessionCount == 2)

        let opA = OperationContext(id: "op-claude")
        let opB = OperationContext(id: "op-codex")
        let done = Flag()

        let taskA = Task { await registry.track(opA, scope: sA.scope) { while !done.isSet { await pause(5) } } }
        let taskB = Task { await registry.track(opB, scope: sB.scope) { while !done.isSet { await pause(5) } } }
        await pause(30)

        manager.disconnectClient("claude")
        #expect(opA.signal.isRevoked)
        #expect(!opB.signal.isRevoked, "disconnecting claude must not cancel codex")
        #expect(manager.clientCount == 1 && manager.sessionCount == 1)

        // Registry must remain unpoisoned for new connections.
        let sC = manager.session(clientId: "cli", sessionId: "s2")
        let opC = OperationContext(id: "op-cli")
        let revoked = await registry.track(opC, scope: sC.scope) { opC.signal.isRevoked }
        #expect(!revoked)

        // Pre-cancelled / missing-requirement probe fails closed without leaking continuation.
        let unauthed = await XPCKernelBackend.probe(serviceName: "de.raslan.rcu.nonexistent.\(UUID().uuidString)",
                                                    timeoutMs: 100, codeSigningRequirement: nil)
        #expect(!unauthed)
        #expect(RCUKernelConstants.isCompatiblePingReply("\(RCUKernelConstants.protocolVersion):pid=123"))
        #expect(!RCUKernelConstants.isCompatiblePingReply("2.1.0:pid=123"))
        #expect(!RCUKernelConstants.isCompatiblePingReply("arbitrary"))

        // Closing a session permanently fences its scope and changes incarnation on reopen (P0-08, P1-06).
        let oldScope = sC.scope
        let oldInc = sC.incarnation
        manager.closeSession(clientId: "cli", sessionId: "s2")
        let lateOp = OperationContext(id: "late-after-close")
        let denied = registry.reserve(lateOp, scope: oldScope, callId: "c-late")
        #expect(denied != nil && lateOp.signal.isRevoked)
        let sC2 = manager.session(clientId: "cli", sessionId: "s2")
        #expect(sC2.incarnation != oldInc && sC2.scope != oldScope)
        let freshOp = OperationContext(id: "fresh-after-reopen")
        #expect(registry.reserve(freshOp, scope: sC2.scope, callId: "c-fresh") == nil)
        registry.release(id: freshOp.id)
        done.set()
        await taskA.value
        await taskB.value
    }

    @Test func toolResultWireRoundTripsTextImageAndStructured() throws {
        let orig = ToolResult(
            [.text("hello"), .image(Data([1, 2, 3, 4]), mimeType: "image/jpeg")],
            isError: false,
            outcome: "succeeded",
            structured: ["count": .number(42)]
        )
        let data = try JSONEncoder().encode(ToolResultWire(result: orig))
        let decoded = try JSONDecoder().decode(ToolResultWire.self, from: data).toToolResult()
        #expect(decoded.content.count == 2)
        if case .text(let t) = decoded.content[0] { #expect(t == "hello") } else { Issue.record("expected text") }
        if case .image(let d, let m) = decoded.content[1] {
            #expect(d == Data([1, 2, 3, 4]) && m == "image/jpeg")
        } else {
            Issue.record("expected image")
        }
        #expect(decoded.outcome == "succeeded")
        #expect(!decoded.isError)
    }

    @Test func goalArgumentsParsesAttentionAndOverridesForegroundWhenStrict() throws {
        let req = try GoalArguments.goal([
            "goal": .string("click save"),
            "foreground": .bool(true),
            "attention": .string("strict_background"),
        ])
        #expect(req.attention == .strictBackground)
        #expect(req.delivery == .backgroundFirst)
        // attention=foreground alone selects foreground delivery (P1-03).
        let fg = try GoalArguments.goal([
            "goal": .string("click save"),
            "attention": .string("foreground"),
        ])
        #expect(fg.delivery == .foreground)

        let act = try GoalArguments.act([
            "program": .string("1 key return"),
            "attention": .string("background_first"),
        ])
        #expect(act.request.attention == .backgroundFirst)

        #expect(throws: (any Error).self) {
            _ = try GoalArguments.goal(["goal": .string("x"), "attention": .string("invalid")])
        }
    }
}
