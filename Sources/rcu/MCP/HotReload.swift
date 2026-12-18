import ArgumentParser
import Darwin
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

/// Coordinates zero-restart live hot-reload across `execv` with `replayd`-safe slot rotation, lossless stdin pause,
/// and `ShownStates` + `RefTable` counter handoff over an unlinked `0600` file descriptor.
enum HotReload {
    struct BootOutcome: Sendable {
        let reloaded: Bool
        let toolsChanged: Bool
        let restoredApps: Int
    }

    private final class FailedStampTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var stamp: String?

        func matches(_ candidate: String) -> Bool {
            lock.withLock { stamp == candidate }
        }

        func record(_ failed: String) {
            lock.withLock { stamp = failed }
        }
    }

    private static let failedStamps = FailedStampTracker()

    static func consumeBootHandoff(environment: [String: String]) -> BootOutcome {
        let rawFD = environment[PrivateCopy.handoffFDVariable]
        let wasReloaded = environment[PrivateCopy.hotReloadHandoffVariable] == "1" || rawFD != nil
        unsetenv(PrivateCopy.handoffFDVariable)
        unsetenv(PrivateCopy.hotReloadHandoffVariable)

        guard let rawFD, let fd = Int32(rawFD), fd >= 3 else {
            return BootOutcome(reloaded: wasReloaded, toolsChanged: false, restoredApps: 0)
        }
        guard let data = PrivateCopy.readAndCloseHandoffFD(fd) else {
            serverLog("hot-reload boot: failed to read handoff fd \(fd)")
            return BootOutcome(reloaded: true, toolsChanged: false, restoredApps: 0)
        }
        do {
            let payload = try JSONDecoder().decode(TaskEngine.ShownStates.HandoffPayload.self, from: data)
            EngineFactory.shown.restoreHandoff(payload, into: TaskEngine.ShownStates.RefCounterStore.shared)
            let changed = ToolCatalog.hasChanged(since: payload.toolCatalogHash)
            return BootOutcome(reloaded: true, toolsChanged: changed, restoredApps: payload.shown.count)
        } catch {
            serverLog("hot-reload boot: failed to decode handoff payload (\(error.localizedDescription))")
            return BootOutcome(reloaded: true, toolsChanged: false, restoredApps: 0)
        }
    }

    static func attemptIfNeeded(transport: StdioTransport, environment: [String: String]) async {
        guard PrivateCopy.isHotReloadEnabled(environment: environment) else { return }
        guard PrivateCopy.usePool(environment: environment) else { return }
        guard let source = PrivateCopy.currentSourcePath ?? environment[PrivateCopy.sourceVariable],
              let baseline = PrivateCopy.currentSourceStamp ?? environment[PrivateCopy.sourceStampVariable] else { return }
        guard PrivateCopy.sourceChanged(sourcePath: source, baselineStamp: baseline, environment: environment) else { return }
        if let candidateStamp = PrivateCopy.stamp(forPath: source), failedStamps.matches(candidateStamp) { return }

        guard transport.pauseIfEmpty() == .paused else { return }

        func abort(_ reason: String, closeFDs: [Int32] = [], failedStamp: String? = nil) {
            if let failedStamp { failedStamps.record(failedStamp) }
            for fd in closeFDs where fd >= 0 { close(fd) }
            transport.resume()
            serverLog("hot-reload aborted: \(reason)")
        }

        await desktop.settleAll()
        await desktop.cleanupAssistiveClients()
        guard OperationRegistry.shared.count == 0 else {
            abort("active desktop operation started before reload")
            return
        }

        let payload = EngineFactory.shown.exportHandoff(
            refCounters: TaskEngine.ShownStates.RefCounterStore.shared.snapshot(),
            toolCatalogHash: ToolCatalog.catalogHash()
        )
        guard let payloadData = try? JSONEncoder().encode(payload),
              let handoffFD = PrivateCopy.writeHandoffFD(payloadData) else {
            abort("failed to serialize handoff payload")
            return
        }

        let currentSlot = PrivateCopy.currentSlotIndex ?? environment[PrivateCopy.slotIndexVariable].flatMap(Int.init)
        guard let slot = PrivateCopy.acquireSlot(source: source, excluding: currentSlot) else {
            abort("no alternate pooled slot available (excluding \(currentSlot.map(String.init) ?? "none"))", closeFDs: [handoffFD])
            return
        }
        guard fcntl(slot.lockFD, F_SETFD, 0) == 0 else {
            abort("failed to clear FD_CLOEXEC on slot-\(slot.index)", closeFDs: [handoffFD, slot.lockFD])
            return
        }

        let envKeys = [
            PrivateCopy.variable,
            PrivateCopy.slotFDVariable,
            PrivateCopy.sourceVariable,
            PrivateCopy.sourceStampVariable,
            PrivateCopy.slotIndexVariable,
            PrivateCopy.hotReloadHandoffVariable,
            PrivateCopy.handoffFDVariable,
        ]
        let savedEnv: [(String, String?)] = envKeys.map { key in
            (key, getenv(key).map { String(cString: $0) })
        }

        setenv(PrivateCopy.variable, slot.binaryPath, 1)
        setenv(PrivateCopy.slotFDVariable, String(slot.lockFD), 1)
        setenv(PrivateCopy.sourceVariable, source, 1)
        setenv(PrivateCopy.sourceStampVariable, slot.sourceStamp, 1)
        setenv(PrivateCopy.slotIndexVariable, String(slot.index), 1)
        setenv(PrivateCopy.hotReloadHandoffVariable, "1", 1)
        setenv(PrivateCopy.handoffFDVariable, String(handoffFD), 1)

        serverLog("hot-reloading from slot-\(currentSlot.map(String.init) ?? "-") to slot-\(slot.index)")
        execv(slot.binaryPath, CommandLine.unsafeArgv)

        // Only reached when execv fails: restore env, release new resources, and keep serving on the old binary.
        let reason = String(cString: strerror(errno))
        for (key, value) in savedEnv {
            if let value { setenv(key, value, 1) } else { unsetenv(key) }
        }
        unlink(slot.binaryPath + ".stamp")
        abort("execv(\(slot.binaryPath)) failed (\(reason))", closeFDs: [handoffFD, slot.lockFD], failedStamp: slot.sourceStamp)
    }
}
