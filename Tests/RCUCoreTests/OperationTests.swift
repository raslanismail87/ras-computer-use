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
    @Test func aRevokedWaiterExitsBeforeTheHolderFinishes() async throws {
        let lease = DesktopLease()
        let holder = OperationContext(id: "holder")
        try await lease.acquire(holder)
        let next = OperationContext(id: "waiting")
        let queued = Task { try await lease.run(next) { _ = Issue.record("revoked operation ran") } }
        let queuedInTime = await Deadline.race(ms: 1000, {
            while await lease.waiting == 0 && !Task.isCancelled { await Task.yield() }
            return true
        }, fallback: { false })
        #expect(queuedInTime)
        next.signal.revoke("turn deadline")
        let withdrew = await Deadline.race(ms: 1000, {
            do { try await queued.value } catch DesktopError.cancelled(let why) { return why == "turn deadline" }
            catch { return false }
            return false
        }, fallback: { false })
        #expect(withdrew)
        #expect(await lease.waiting == 0)
        #expect(await lease.currentHolder == holder.id)
        await lease.release(holder)
        _ = await queued.result
    }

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
