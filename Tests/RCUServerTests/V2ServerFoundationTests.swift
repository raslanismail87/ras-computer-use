import Foundation
import Testing
@testable import RCUCore
@testable import RCUServer

@Suite struct V2ServerFoundationTests {
    private func makeTempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "rcu-v2-srv-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    @Test func crossProcessDesktopLockSerializesAndSupportsCancellation() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let lockA = CrossProcessDesktopLock(directory: dir)
        let lockB = CrossProcessDesktopLock(directory: dir)
        let sigA = OperationSignal()
        let sigB = OperationSignal()

        try await lockA.acquire(operationId: "op-a", signal: sigA)
        let gen1 = CrossProcessDesktopLock.currentMutationGeneration(directory: dir)
        #expect(gen1 >= 1)

        // Waiter B cancels cleanly while A holds the lock.
        let waitingB = Task {
            try await lockB.acquire(operationId: "op-b", signal: sigB)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        sigB.revoke("cancelled-by-test")
        do {
            try await waitingB.value
            Issue.record("lockB should not have acquired while lockA held lock")
        } catch {
            // expected cancellation
        }

        // Waiter C blocks until A releases, then acquires and advances generation.
        let acquiredC = Flag()
        let sigC = OperationSignal()
        let waitingC = Task {
            try await lockB.acquire(operationId: "op-c", signal: sigC)
            acquiredC.set()
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(!acquiredC.isSet)

        await lockA.release(operationId: "op-a")
        try await waitingC.value
        #expect(acquiredC.isSet)
        let gen2 = CrossProcessDesktopLock.currentMutationGeneration(directory: dir)
        #expect(gen2 > gen1)
        await lockB.release(operationId: "op-c")
    }

    @Test func crossProcessDesktopLockRecoversImmediatelyAfterSubprocessSIGKILL() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let lockPath = dir + "/desktop.lock"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [
            "-c",
            "import fcntl, os, sys, time; fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600); fcntl.flock(fd, fcntl.LOCK_EX); sys.stdout.write('LOCKED\\n'); sys.stdout.flush(); time.sleep(30)",
            lockPath,
        ]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try proc.run()
        defer { if proc.isRunning { kill(proc.processIdentifier, SIGKILL) } }

        let ready = pipe.fileHandleForReading.availableData
        #expect(String(decoding: ready, as: UTF8.self).contains("LOCKED"))

        let acquired = Flag()
        let lock = CrossProcessDesktopLock(directory: dir)
        let waiter = Task {
            try await lock.acquire(operationId: "after-kill", signal: OperationSignal())
            acquired.set()
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(!acquired.isSet, "must remain blocked while subprocess holds flock")

        let tKill = Date()
        kill(proc.processIdentifier, SIGKILL)
        proc.waitUntilExit()

        try await waiter.value
        #expect(acquired.isSet)
        #expect(Date().timeIntervalSince(tKill) < 1.5, "should acquire promptly after holder SIGKILL")
        await lock.release(operationId: "after-kill")
    }

    @Test func crossProcessDesktopLockRejectsWritableDirAndPreCancelledTaskAndFIFOOwner() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        // FIFO as desktop.owner.json must not block `currentOwner` (P1-11).
        let ownerPath = dir + "/desktop.owner.json"
        #expect(mkfifo(ownerPath, 0o600) == 0)
        #expect(CrossProcessDesktopLock.currentOwner(directory: dir) == nil)
        unlink(ownerPath)

        // Pre-cancelled task waiting on a held lock returns promptly without dropping continuation (P0-07).
        let lockA = CrossProcessDesktopLock(directory: dir)
        let lockB = CrossProcessDesktopLock(directory: dir)
        try await lockA.acquire(operationId: "holder", signal: OperationSignal())
        let cancelledTask = Task {
            try await lockB.acquire(operationId: "waiter", signal: OperationSignal())
        }
        cancelledTask.cancel()
        do {
            try await cancelledTask.value
            Issue.record("expected cancelled acquire to throw")
        } catch {
            // expected
        }
        await lockA.release(operationId: "holder")

        // World-writable directory rejected (P1-11).
        let badDir = NSTemporaryDirectory() + "rcu-bad-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: badDir, withIntermediateDirectories: true)
        chmod(badDir, 0o777)
        defer { try? FileManager.default.removeItem(atPath: badDir) }
        await #expect(throws: (any Error).self) {
            try await CrossProcessDesktopLock(directory: badDir).acquire(operationId: "x", signal: OperationSignal())
        }
    }

    @Test func desktopLeaseHoldsSystemLockUntilQuiesced() async throws {
        final class RecordingLock: SystemDesktopLock, @unchecked Sendable {
            let lock = NSLock()
            var released = false
            func acquire(operationId: String, signal: OperationSignal) async throws {}
            func release(operationId: String) async { lock.withLock { released = true } }
        }
        let sys = RecordingLock()
        let lease = DesktopLease(quiesceMs: 1_000, systemLock: sys)
        let ctx = OperationContext(id: "op-q")

        try await lease.acquire(ctx)
        try ctx.signal.begin()

        let releasing = Task { await lease.release(ctx) }
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(!sys.lock.withLock { sys.released }, "system lock must stay held while mutation is in flight")

        ctx.signal.end()
        await releasing.value
        #expect(sys.lock.withLock { sys.released })
    }

    @Test func operationRegistryRevokeScopeDoesNotPoisonRegistry() async throws {
        let registry = OperationRegistry()
        let a = OperationContext(id: "a")
        let b = OperationContext(id: "b")
        let done = Flag()

        let tA = Task {
            await registry.track(a, scope: "session-1") {
                while !done.isSet { await pause(5) }
            }
        }
        let tB = Task {
            await registry.track(b, scope: "session-2") {
                while !done.isSet { await pause(5) }
            }
        }
        await pause(30)
        registry.revoke(scope: "session-1", reason: "session paused")
        #expect(a.signal.isRevoked)
        #expect(!b.signal.isRevoked)

        // Subsequent operations must still start unrevoked.
        let c = OperationContext(id: "c")
        let cWasRevoked = await registry.track(c, scope: "session-1") { c.signal.isRevoked }
        #expect(!cWasRevoked)

        done.set()
        await tA.value
        await tB.value
    }

    @Test func goalArgumentsScopesMacrosByBundleIdAndRefusesAmbiguity() throws {
        let macroA = AtlasMacro(name: "export_img", bodyLines: ["press @AXButton\"ExportA\""], bundleId: "com.example.alpha")
        let macroB = AtlasMacro(name: "export_img", bodyLines: ["press @AXButton\"ExportB\""], bundleId: "com.example.beta")

        // Matching targetBundleId resolves unambiguously to alpha.
        let resolved = try GoalArguments.act(
            program: "use export_img()",
            app: "Alpha",
            atlasMacros: [macroA, macroB],
            targetBundleId: "com.example.alpha"
        )
        #expect(resolved.program.steps.first?.target?.label == "ExportA")

        // Without matching targetBundleId, ambiguous cross-app macro name is NOT injected (parse fails).
        #expect(throws: (any Error).self) {
            _ = try GoalArguments.act(
                program: "use export_img()",
                app: "UnknownApp",
                atlasMacros: [macroA, macroB],
                targetBundleId: nil
            )
        }
    }

    @Test func taskTransferRejectsPinnedTransferAfterJobConsumed() throws {
        let store = ResumeStore()
        let reg = TaskTransferRegistry()
        let t0 = Date(timeIntervalSince1970: 9_000)
        let ir = IRCompiler.compile(try PlanDSL.parse("1 wait 10"))
        let residual = ResidualGoal(jobId: "j-pin", app: AppIncarnation(pid: 1, bundleId: "com.example.a"),
                                    goal: "g", reason: .twoFactor, detail: "d", originalPlan: ir,
                                    verifiedInstructionIds: [], uncertainInstructionIds: [])
        let resumeCap = store.suspend(goal: residual, ownerClientId: "alice", ownerSessionId: "s1", ttlSeconds: 60, now: t0)
        let xfer = reg.issue(jobId: "j-pin", fromClientId: "alice", fromSessionId: "s1", toClientId: "bob",
                             fromPrivacy: .full, fromAttention: .backgroundFirst,
                             sourceGeneration: resumeCap.generation, now: t0)
        // Consume the suspended job before claiming the pinned transfer.
        _ = store.consume(token: resumeCap.token, jobId: "j-pin", clientId: "alice", sessionId: "s1", now: t0.addingTimeInterval(1))
        let claimed = reg.claim(token: xfer.token, byClientId: "bob", bySessionId: "s2", resumeStore: store, now: t0.addingTimeInterval(2))
        #expect(claimed == .failure(.staleOwner))
    }
}
