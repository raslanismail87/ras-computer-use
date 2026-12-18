import Carbon.HIToolbox
import CoreGraphics
import Foundation
import RCUCore
@testable import RCUMac
import Testing

private final class SyntheticTap: @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks: [TapCallback] = []
    private var enableStates: [TapHealth] = []
    private var enableResult = true
    private var pointerCount = 0

    var latest: TapCallback? { lock.withLock { callbacks.last } }
    var creationCount: Int { lock.withLock { callbacks.count } }
    var attempts: [TapHealth] { lock.withLock { enableStates } }
    var pointers: Int { lock.withLock { pointerCount } }

    func failEnable() { lock.withLock { enableResult = false } }
    func notePointer() { lock.withLock { pointerCount += 1 } }

    func backend(permitted: Bool = true, createPort: Bool = true, makeSource: Bool = true) -> TapBackend {
        TapBackend(preflight: { permitted }, create: { [self] callback in
            lock.withLock { callbacks.append(callback) }
            guard createPort else { return nil }
            var context = CFMachPortContext()
            return CFMachPortCreate(nil, { _, _, _, _ in }, &context, nil)
        }, source: { port in
            makeSource ? CFMachPortCreateRunLoopSource(nil, port, 0) : nil
        }, enable: { [self] _ in
            guard let state = latest?.owner?.tapHealth else { return false }
            return lock.withLock {
                enableStates.append(state)
                return enableResult
            }
        }, invalidate: { CFMachPortInvalidate($0) })
    }
}

struct InterruptMonitorTests {
    @Test func deniedWithoutStartingOrRegistering() async {
        let tap = SyntheticTap()
        let monitor = InterruptMonitor(enableGlobalHotkey: false, backend: tap.backend(permitted: false))
        monitor.setState(.foregroundHID)
        #expect(monitor.tapHealth == .denied)
        #expect(await monitor.awaitTapReady() == .denied)
        #expect(tap.creationCount == 0)
        #expect(!monitor.isHotkeyRegistered)
        #expect(!monitor.hasHotkeyConflict)
        monitor.stopAll()
        #expect(monitor.tapHealth == .idle)
    }

    @Test(arguments: [0, 1, 2])
    func incompleteInstallationDegrades(failedStep: Int) async {
        let tap = SyntheticTap()
        if failedStep == 2 { tap.failEnable() }
        let backend = tap.backend(createPort: failedStep != 0, makeSource: failedStep != 1)
        let monitor = InterruptMonitor(enableGlobalHotkey: false, backend: backend)
        defer { monitor.stopAll() }
        monitor.setState(.foregroundHID)
        #expect(await monitor.awaitTapReady(timeoutMs: 1000) == .degraded)
        #expect(tap.attempts == (failedStep == 2 ? [.starting] : []))
    }

    @Test func readinessAndDisableRecovery() async throws {
        let tap = SyntheticTap()
        let monitor = InterruptMonitor(enableGlobalHotkey: false, backend: tap.backend())
        defer { monitor.stopAll() }
        monitor.setState(.foregroundHID)
        #expect(await monitor.awaitTapReady(timeoutMs: 1000) == .active)
        #expect(monitor.tapHealth == .active)
        #expect(!monitor.isHotkeyRegistered)
        let callback = try #require(tap.latest)
        callback.receive(.tapDisabledByTimeout)
        #expect(monitor.tapHealth == .active)
        tap.failEnable()
        callback.receive(.tapDisabledByUserInput)
        #expect(monitor.tapHealth == .degraded)
        #expect(tap.attempts == [.starting, .degraded, .degraded])
    }

    @Test func boundedStartupCancellationAndDisarm() async {
        let tap = SyntheticTap()
        var backend = tap.backend()
        let gate = DispatchSemaphore(value: 0)
        let (events, continuation) = AsyncStream.makeStream(of: String.self)
        let create = backend.create
        backend.create = { callback in
            let port = create(callback)
            continuation.yield("creating")
            _ = gate.wait(timeout: .now() + 3)
            return port
        }
        backend.invalidate = { port in
            CFMachPortInvalidate(port)
            continuation.yield("invalidated")
            continuation.finish()
        }
        @Sendable func nextEvent() async -> String? {
            await Deadline.race(ms: 1000, { await events.first { _ in true } }, fallback: { nil })
        }
        let monitor = InterruptMonitor(enableGlobalHotkey: false, backend: backend)
        monitor.setState(.foregroundHID)
        #expect(await nextEvent() == "creating")
        #expect(await monitor.awaitTapReady(timeoutMs: 1) == .starting)
        let waiting = Task { await monitor.awaitTapReady(timeoutMs: 2000) }
        waiting.cancel()
        #expect(await waiting.value == .starting)
        let stopped = Task { await monitor.awaitTapReady(timeoutMs: 2000) }
        monitor.setState(.idle)
        #expect(await stopped.value == .idle)
        gate.signal()
        #expect(await nextEvent() == "invalidated")
        #expect(tap.attempts.isEmpty)
        #expect(monitor.tapHealth == .idle)
    }

    @Test func oldCallbackCannotStopAnotherLease() async throws {
        let tap = SyntheticTap()
        let monitor = InterruptMonitor(enableGlobalHotkey: false, backend: tap.backend())
        monitor.onHardwarePointer = { tap.notePointer() }
        let first = OperationContext(), second = OperationContext()
        let lease = DesktopLease()
        let stale = try await lease.run(first) {
            try await monitor.withOperation(first, state: .foregroundHID) {
                #expect(await monitor.awaitTapReady(timeoutMs: 1000) == .active)
                let callback = try #require(tap.latest)
                callback.receive(.keyDown, keyCode: Int64(kVK_Escape))
                return callback
            }
        }
        #expect(monitor.tapHealth == .idle)
        try await lease.run(second) {
            try await monitor.withOperation(second, state: .background) {
                #expect(monitor.tapHealth == .idle)
                _ = await UserPresence.idleWait(enabled: false)
                #expect(await monitor.awaitTapReady(timeoutMs: 1000) == .active)
                #expect(monitor.state == .foregroundHID)
                let current = try #require(tap.latest)
                let escape = Int64(kVK_Escape)
                stale.receive(.mouseMoved)
                stale.receive(.tapDisabledByTimeout)
                stale.receive(.keyDown, keyCode: escape)
                stale.receive(.keyDown, keyCode: escape)
                #expect(tap.pointers == 0)
                #expect(tap.attempts == [.starting, .starting])
                current.receive(.keyDown, keyCode: escape)
                #expect(!second.signal.isRevoked)
                current.receive(.keyDown, keyCode: escape)
                #expect(second.signal.revocationReason == "stopped by double-Escape")
            }
        }
        #expect(monitor.tapHealth == .idle)
    }

    @Test func livePointerMonitoringRespectsEscapePolicyAndNonce() async throws {
        let tap = SyntheticTap()
        let monitor = InterruptMonitor(ownNonce: 123, enableGlobalHotkey: false, backend: tap.backend())
        let signal = OperationSignal()
        monitor.onStop = { signal.revoke($0) }
        monitor.onHardwarePointer = { tap.notePointer() }
        monitor.setState(.interactiveLive)
        defer { monitor.stopAll() }
        #expect(await monitor.awaitTapReady(timeoutMs: 1000) == .active)
        let current = try #require(tap.latest)
        current.receive(.mouseMoved, sourceUserData: 123)
        #expect(tap.pointers == 0)
        current.receive(.mouseMoved)
        #expect(tap.pointers == 1)
        current.receive(.keyDown, keyCode: Int64(kVK_Escape))
        current.receive(.keyDown, keyCode: Int64(kVK_Escape))
        #expect(!signal.isRevoked)
    }

    @Test func staleEscapeNeverReachesReplacementHandler() async throws {
        let tap = SyntheticTap()
        let monitor = InterruptMonitor(enableGlobalHotkey: false, backend: tap.backend())
        defer { monitor.stopAll() }
        monitor.setState(.foregroundHID)
        #expect(await monitor.awaitTapReady(timeoutMs: 1000) == .active)
        let stale = try #require(tap.latest)
        monitor.setState(.idle)
        let replacement = OperationSignal()
        monitor.onStop = { replacement.revoke($0) }
        monitor.setState(.foregroundHID)
        #expect(await monitor.awaitTapReady(timeoutMs: 1000) == .active)
        let current = try #require(tap.latest)
        let escape = Int64(kVK_Escape)
        stale.receive(.keyDown, keyCode: escape)
        stale.receive(.keyDown, keyCode: escape)
        current.receive(.keyDown, keyCode: escape)
        #expect(!replacement.isRevoked)
        current.receive(.keyDown, keyCode: escape)
        #expect(replacement.isRevoked)
    }
}
