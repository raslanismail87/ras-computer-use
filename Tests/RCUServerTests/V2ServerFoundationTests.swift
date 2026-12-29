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
}
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
