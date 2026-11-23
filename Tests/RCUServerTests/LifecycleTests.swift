import Foundation
import Testing
@testable import RCUServer
@testable import RCUCore

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

@Suite struct DiagnosticsTests {
    /// Progress and logs go to stderr, which a pipeline may close (`rcu do … 2>&1 | head -3`) while the run goes on.
    @Test func aLineForAStreamNobodyReadsIsDropped() throws {
        signal(SIGPIPE, SIG_IGN)
        let closed = Pipe()
        try closed.fileHandleForReading.close()
        diagnosticLine("· step 3/9: key return", to: closed.fileHandleForWriting)
        let read = Pipe()
        diagnosticLine("· step 4/9: paste", to: read.fileHandleForWriting)
        #expect(String(decoding: read.fileHandleForReading.availableData, as: UTF8.self) == "· step 4/9: paste\n")
    }
}

@Suite struct OperationRegistryTests {
    @Test func stoppingRevokesEveryOperationAndWaitsForItsInput() async throws {
        let registry = OperationRegistry()
        let a = OperationContext(), b = OperationContext()
        let release = Flag()
        let holding = Task {
            await registry.track(a) {
                // Input in progress: the mutation ends only when the test lets it.
                try? a.signal.begin()
                while !release.isSet { await pause(5) }
                a.signal.end()
            }
        }
        let idle = Task { await registry.track(b) { while !release.isSet { await pause(5) } } }
        await pause(40)
        #expect(registry.count == 2)

        #expect(await registry.stop(reason: "the process was asked to stop (SIGTERM)", timeoutMs: 80) == false, "input was still in progress")
        #expect(a.signal.revocationReason == "the process was asked to stop (SIGTERM)" && b.signal.isRevoked)
        #expect(throws: (any Error).self) { try b.signal.begin() }

        let waiting = Task { await registry.stop(reason: "again", timeoutMs: 5_000) }
        await pause(40)
        let t0 = Date()
        release.set()
        #expect(await waiting.value, "returns as soon as the operations have ended")
        #expect(Date().timeIntervalSince(t0) < 2 && registry.count == 0)
        await holding.value
        await idle.value
    }

    @Test func anOperationThatDoesNotEndIsWaitedForOnlySoLong() async {
        let registry = OperationRegistry()
        let stuck = OperationContext()
        let release = Flag()
        let running = Task { await registry.track(stuck) { while !release.isSet { await pause(5) } } }
        await pause(30)
        let t0 = Date()
        #expect(await registry.stop(reason: "stop", timeoutMs: 120), "it has no input in progress")
        let waited = Date().timeIntervalSince(t0)
        #expect(waited >= 0.1 && waited < 1.5 && registry.count == 1)
        release.set()
        await running.value
        #expect(registry.count == 0)
    }

    @Test func anOperationStartedAfterTheStopCannotAct() async {
        let registry = OperationRegistry()
        #expect(await registry.stop(reason: "the host closed the connection", timeoutMs: 50))
        let late = OperationContext()
        let acted: Bool = await registry.track(late) { (try? late.signal.begin()) != nil }
        #expect(!acted && late.signal.revocationReason == "the host closed the connection")
    }

    @Test func revokeAllDoesNotWait() {
        let registry = OperationRegistry()
        registry.revokeAll("stop")
        #expect(registry.count == 0)
    }
}

@Suite struct ShutdownTests {
    @Test func closingTheConnectionStopsCallsJobsAndInputBeforeTheServerReturns() async throws {
        let callCancelled = Flag(), jobCancelled = Flag(), quiesced = Flag()
        let backend = ScriptedBackend(stopping: {
            await pause(150)
            quiesced.set()
            return true
        }) { _, a, _ in
            let flag = a["goal"]?.string == "job" ? jobCancelled : callCancelled
            while !Task.isCancelled { await pause(5) }
            flag.set()
            return ToolResult([.text("status: failed\nsummary: cancelled")], isError: true, outcome: "cancelled")
        }
        let t = MemoryTransport()
        let server = MCPServer(backend: backend, transport: t, policy: HandOffPolicy(ceilingMs: 60), shutdownMs: 1_000)
        let running = Task { await server.run() }
        #expect(jobId(await call(t, id: 1, #"{"goal":"job"}"#)) != nil)
        t.receive(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"do","arguments":{"goal":"call"}}}"#)
        await pause(30)
        #expect(backend.stops.isEmpty)

        t.close()
        await running.value
        #expect(quiesced.isSet, "run() returns only after the backend's input has stopped")
        #expect(backend.stops == ["the host closed the connection"])
        await pause(50)
        #expect(callCancelled.isSet && jobCancelled.isSet)
        #expect(await t.response(2, timeoutMs: 20) == nil, "nothing is written to a closed connection")
    }
}

@Suite struct WarmStartTests {
    @Test func theBackendIsWarmedOnceAfterTheHandshake() async throws {
        let backend = ScriptedBackend { _, _, _ in .text("ok") }
        let (_, t) = serve(backend)
        t.receive(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        #expect(await t.response(1) != nil)
        #expect(backend.warmUps == 0, "not before the host has finished the handshake")
        t.receive(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        t.receive(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        t.receive(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        #expect(await t.response(2) != nil)
        await pause(50)
        #expect(backend.warmUps == 1)
        #expect(t.all.count == 2, "warming sends nothing")
    }

    @Test func aSlowWarmUpDelaysNothing() async throws {
        let backend = ScriptedBackend(warm: { await pause(2_000) }) { _, _, _ in .text("status: succeeded") }
        let (_, t) = serve(backend)
        t.receive(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        let t0 = Date()
        t.receive(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#)
        #expect(await t.response(1) != nil)
        #expect(await call(t, id: 2, #"{"goal":"g"}"#)?["content"]?.array?.first?["text"] == "status: succeeded")
        #expect(Date().timeIntervalSince(t0) < 1.5)
    }

    @Test func theStatelessLifecycleWarmsOnDiscovery() async throws {
        let backend = ScriptedBackend { _, _, _ in .text("ok") }
        let (_, t) = serve(backend)
        t.receive(#"{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{\#(ModernLifecycleTests.meta)}}"#)
        #expect(await t.response(1) != nil)
        await pause(50)
        #expect(backend.warmUps == 1)
    }
}
