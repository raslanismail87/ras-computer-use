import Darwin
import Foundation
import Testing
@testable import RCUServer

/// Each server runs from a copy of its own; pooled slots (`slot-0`..`slot-15`) keep an exclusive kernel `flock`
/// across `execv` and reuse already-validated inodes across sequential sessions while legacy `rcu-<pid>` copies are
/// swept once their process ends.
@Suite struct PrivateCopyTests {
    @Test func aCopyIsNamedByItsProcess() {
        #expect(PrivateCopy.name(for: 4242) == "rcu-4242")
        #expect(PrivateCopy.slotName(for: 0) == "slot-0")
        #expect(PrivateCopy.slotCount == 16)
    }

    @Test func onlyCopiesOfEndedProcessesAreSwept() {
        let names = ["rcu-100", "rcu-200", "rcu-abc", "rcu--5", "notes.txt", "rcu-0", "slot-0", "slot-0.lock", "slot-0.stamp"]
        let stale = PrivateCopy.stale(names, alive: { $0 == 200 })
        #expect(stale == ["rcu-100"], "a running server keeps its copy; pooled slots and other files are never touched")
    }

    @Test func thisProcessCountsAsRunning() {
        #expect(PrivateCopy.isRunning(getpid()))
        #expect(PrivateCopy.directory.path.hasSuffix("Library/Caches/ras-computer-use/servers"))
    }

    @Test func poolEscapeHatchDisablesSlotPool() {
        #expect(PrivateCopy.usePool(environment: [:]))
        #expect(PrivateCopy.usePool(environment: ["RCU_PRIVATE_COPY_POOL": "1"]))
        #expect(!PrivateCopy.usePool(environment: ["RCU_PRIVATE_COPY_POOL": "0"]))
    }

    @Test func slotPoolAcquiresDistinctConcurrentSlotsAndReusesAfterRelease() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-slotpool-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = dir.appendingPathComponent("source-rcu").path
        try Data("#!/bin/sh\necho v1\n".utf8).write(to: URL(fileURLWithPath: source))
        #expect(chmod(source, 0o755) == 0)

        let slot0 = try #require(PrivateCopy.acquireSlot(source: source, in: dir, slotCount: 4))
        let slot1 = try #require(PrivateCopy.acquireSlot(source: source, in: dir, slotCount: 4))
        #expect(slot0.index == 0 && !slot0.reused)
        let fdFlags = fcntl(slot0.lockFD, F_GETFD)
        #expect(fdFlags >= 0 && (fdFlags & FD_CLOEXEC) != 0)
        #expect(slot1.index == 1 && !slot1.reused)
        #expect(slot0.binaryPath != slot1.binaryPath)
        #expect(access(slot0.binaryPath, X_OK) == 0)
        #expect(access(slot1.binaryPath, X_OK) == 0)

        // Releasing slot 0 makes it immediately reusable without re-cloning when the source binary is unchanged.
        close(slot0.lockFD)
        let reused0 = try #require(PrivateCopy.acquireSlot(source: source, in: dir, slotCount: 4))
        #expect(reused0.index == 0 && reused0.reused)
        #expect(reused0.binaryPath == slot0.binaryPath)

        close(reused0.lockFD)
        close(slot1.lockFD)
    }

    @Test func slotPoolInvalidatesOnSourceChangeAndReturnsNilWhenFull() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-slotinv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let source = dir.appendingPathComponent("source-rcu").path
        try Data("#!/bin/sh\necho v1\n".utf8).write(to: URL(fileURLWithPath: source))
        #expect(chmod(source, 0o755) == 0)

        let first = try #require(PrivateCopy.acquireSlot(source: source, in: dir, slotCount: 2))
        let second = try #require(PrivateCopy.acquireSlot(source: source, in: dir, slotCount: 2))
        // Pool full -> nil triggers legacy per-PID fallback.
        #expect(PrivateCopy.acquireSlot(source: source, in: dir, slotCount: 2) == nil)
        close(first.lockFD)
        close(second.lockFD)

        // Update source binary -> stamp changes -> slot 0 is re-populated (not reused).
        try Data("#!/bin/sh\necho version-two-longer\n".utf8).write(to: URL(fileURLWithPath: source))
        #expect(chmod(source, 0o755) == 0)
        let refreshed = try #require(PrivateCopy.acquireSlot(source: source, in: dir, slotCount: 2))
        defer { close(refreshed.lockFD) }
        #expect(refreshed.index == 0 && !refreshed.reused)
        let content = try String(contentsOfFile: refreshed.binaryPath, encoding: .utf8)
        #expect(content.contains("version-two-longer"))
    }
}
