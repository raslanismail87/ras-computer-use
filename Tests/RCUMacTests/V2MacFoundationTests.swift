@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

@Suite struct V2MacFoundationTests {
    @Test func embeddedAXErrorExtractsAPIDisabled() throws {
        var code = AXError.apiDisabled
        let wrapped = try #require(AXValueCreate(.axError, &code))
        let extracted = AX.embeddedAXError(wrapped)
        #expect(extracted == .apiDisabled)
        #expect(AX.isPermissionDenied(extracted ?? .success))
        #expect(!AX.isPermissionDenied(.noValue))
    }

    @Test func permissionPromptStateDeduplicatesByHostAndBundleId() {
        let state = PermissionPromptState()
        #expect(state.claimTarget(host: "Antigravity.app", bundleId: "com.apple.Safari", force: false))
        #expect(!state.claimTarget(host: "antigravity.app", bundleId: "com.apple.safari", force: false))
        #expect(state.claimTarget(host: "Antigravity.app", bundleId: "com.apple.Notes", force: false))
        #expect(state.claimTarget(host: "OtherHost.app", bundleId: "com.apple.Safari", force: false))
        #expect(state.claimTarget(host: "Antigravity.app", bundleId: "com.apple.Safari", force: true))
    }

    @Test func axEventCenterPeekAndAcknowledgeRespectsGeneration() {
        let pid: pid_t = 99_421
        let center = AXEventCenter.shared
        center.clearDirtyElements(pid: pid)
        defer { center.clearDirtyElements(pid: pid) }

        center.note(kAXValueChangedNotification, pid: pid, element: nil)
        let first = center.peekDirtyElements(pid: pid)
        if case .all = first.dirty {
            // expected
        } else {
            Issue.record("expected .all dirty elements after nil-element value change")
        }

        // Peeking again without acknowledging must preserve dirty state.
        let second = center.peekDirtyElements(pid: pid)
        #expect(second.generation == first.generation)
        if case .all = second.dirty {} else { Issue.record("peek must be non-destructive") }

        // A stale generation acknowledgement must NOT clear a newer dirty generation.
        center.note(kAXTitleChangedNotification, pid: pid, element: nil)
        center.acknowledgeDirtyElements(pid: pid, generation: first.generation)
        let afterStaleAck = center.peekDirtyElements(pid: pid)
        if case .all = afterStaleAck.dirty {} else { Issue.record("stale ack cleared newer dirty state") }

        // Acknowledging the latest generation clears dirty state.
        center.acknowledgeDirtyElements(pid: pid, generation: afterStaleAck.generation)
        let afterFreshAck = center.peekDirtyElements(pid: pid)
        if case .none = afterFreshAck.dirty {} else { Issue.record("fresh ack should clear dirty state") }
    }

    @Test func assistiveTrackerRefusesUnreadableAndFailedWriteOrReadback() {
        // 1. Unreadable / permissionDenied prior state -> never writes or claims ownership.
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var writes = 0
        }
        let box = Box()
        let unreadableWiring = AssistiveClientTracker.Wiring(
            readState: { _, _ in .unreadable },
            writeBool: { _, _, _ in box.lock.withLock { box.writes += 1 }; return true },
            isVoiceOverEnabled: { false },
            isProcessAlive: { _ in true }
        )
        let t1 = AssistiveClientTracker(wiring: unreadableWiring)
        #expect(!t1.announce(pid: 5001, toolkit: "electron"))
        #expect(box.lock.withLock { box.writes } == 0)
        #expect(!t1.hasRCUOwned)

        // 2. Write fails -> never records rcuOwned.
        let failWriteWiring = AssistiveClientTracker.Wiring(
            readState: { _, _ in .absent },
            writeBool: { _, _, _ in false },
            isVoiceOverEnabled: { false },
            isProcessAlive: { _ in true }
        )
        let t2 = AssistiveClientTracker(wiring: failWriteWiring)
        #expect(!t2.announce(pid: 5002, toolkit: "electron"))
        #expect(!t2.hasRCUOwned)

        // 3. Write returns true, but readback stays false -> never records rcuOwned.
        let failReadbackWiring = AssistiveClientTracker.Wiring(
            readState: { _, _ in .value(false) },
            writeBool: { _, _, _ in true },
            isVoiceOverEnabled: { false },
            isProcessAlive: { _ in true }
        )
        let t3 = AssistiveClientTracker(wiring: failReadbackWiring)
        #expect(!t3.announce(pid: 5003, toolkit: "electron"))
        #expect(!t3.hasRCUOwned)
    }

    @Test func assistiveTrackerTwoFileLockRefcountsConcurrentReaders() throws {
        let dir = NSTemporaryDirectory() + "rcu-assistive-lock-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        final class SharedAX: @unchecked Sendable {
            let lock = NSLock()
            var values: [String: Bool] = [:]
            func wiring() -> AssistiveClientTracker.Wiring {
                AssistiveClientTracker.Wiring(
                    readState: { _, attr in
                        self.lock.withLock {
                            if let v = self.values[attr] { return .value(v) }
                            return .absent
                        }
                    },
                    writeBool: { _, attr, val in
                        self.lock.withLock { self.values[attr] = val }
                        return true
                    },
                    isVoiceOverEnabled: { false },
                    isProcessAlive: { _ in true },
                    processStartMicros: { _ in 123_456_789 }
                )
            }
        }

        let ax = SharedAX()
        let procA = AssistiveClientTracker(wiring: ax.wiring(), lockDirectory: dir)
        let procB = AssistiveClientTracker(wiring: ax.wiring(), lockDirectory: dir)

        #expect(procA.announce(pid: 7001, toolkit: "electron"))
        #expect(ax.lock.withLock { ax.values["AXManualAccessibility"] } == true)

        // Second process joins as a co-owner (does not classify A's write as external).
        _ = procB.announce(pid: 7001, toolkit: "electron")
        #expect(procB.record(for: 7001)?.rcuOwned == [.manualAccessibility])
        #expect(procB.record(for: 7001)?.externallyOwned.isEmpty == true)

        // Process A exits while B still holds its shared reader lock -> attribute stays enabled.
        procA.cleanup(idleOnly: false)
        #expect(ax.lock.withLock { ax.values["AXManualAccessibility"] } == true)

        // Process B exits last -> exclusive probe succeeds -> attribute is cleanly unset.
        procB.cleanup(idleOnly: false)
        #expect(ax.lock.withLock { ax.values["AXManualAccessibility"] } == false)

        // R25-01 / R26-01 / R26-02: `AXSnapshotter.parentStillMatches` invalidates `fastRefresh` when a shared editor
        // is reparented between registered controls or windows, or when a focused direct-window child loses its parent.
        let reg = ["w1": "WIN", "w2": "WIN_B", "e1": "COMBO_A", "e2": "COMBO_B", "e3": "EDITOR"]
        let known = Set(reg.values)
        func check(_ live: String?, parent: String?, focused: Bool) -> Bool {
            AXSnapshotter.parentStillMatches(
                live: live, recordedParentRef: parent, windowRef: "w1",
                isFocused: focused, registry: reg,
                isKnownNode: { known.contains($0) }, equal: ==
            )
        }
        #expect(check("COMBO_A", parent: "e1", focused: true))
        #expect(!check("COMBO_B", parent: "e1", focused: true))
        #expect(!check(nil, parent: "e1", focused: true))
        #expect(!check("ELIDED_GROUP", parent: "e1", focused: true))
        #expect(check("WIN", parent: nil, focused: true))
        #expect(!check(nil, parent: nil, focused: true))
        #expect(!check("COMBO_B", parent: nil, focused: true))
        #expect(!AXSnapshotter.parentStillMatches(
            live: "WIN", recordedParentRef: nil, windowRef: "w_missing",
            isFocused: true, registry: reg, isKnownNode: { known.contains($0) }, equal: ==
        ))
        #expect(!check("COMBO_B", parent: "e1", focused: false))
        #expect(!check("WIN", parent: "e1", focused: false))
        #expect(check("WIN", parent: nil, focused: false))
        #expect(!check("WIN_B", parent: nil, focused: false))
        #expect(!check("COMBO_B", parent: nil, focused: false))
        #expect(check("ELIDED_GROUP", parent: "e1", focused: false))
    }
}
