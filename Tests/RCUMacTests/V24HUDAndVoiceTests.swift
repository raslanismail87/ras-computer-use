import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

@Suite struct V24HUDAndVoiceTests {
    private final class FakeVoiceBackend: VoiceInputBackend, @unchecked Sendable {
        let lock = NSLock()
        var startCount = 0
        var stopCount = 0
        var handler: (@Sendable (String, [TimedWord], Bool) -> Void)?

        func start(onTranscript: @escaping @Sendable (String, [TimedWord], Bool) -> Void) throws {
            lock.withLock {
                startCount += 1
                handler = onTranscript
            }
        }

        func emit(_ text: String, words: [TimedWord], isFinal: Bool) {
            let h = lock.withLock { handler }
            h?(text, words, isFinal)
        }

        func stop() {
            lock.withLock {
                stopCount += 1
                handler = nil
            }
        }
    }

    @Test func hudModeDefaultsOffInCIAndBench() {
        #expect(HUDMode.fromEnvironment([:]) == .auto)
        #expect(HUDMode.fromEnvironment(["CI": "1"]) == .off)
        #expect(HUDMode.fromEnvironment(["RCU_BENCH": "1"]) == .off)
        #expect(HUDMode.fromEnvironment(["CI": "1", "RCU_HUD": "on"]) == .on)
    }

    @Test func voiceSessionGateRequiresConsentBindsDeicticsAndTearsDown() throws {
        let history = DeicticHistory()
        history.record(DeicticSample(timestampSec: 1.0, cursorPoint: ScreenPoint(x: 10, y: 10), hoveredRef: "e7"))
        let gate = VoiceSessionGate(history: history)
        let backend = FakeVoiceBackend()

        // Without consent, backend is never started.
        let denied = try gate.start(consentGranted: false, backend: backend) { _ in }
        #expect(!denied && !gate.isListening)
        #expect(backend.lock.withLock { backend.startCount } == 0)

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var updates: [VoiceTranscriptUpdate] = []
        }
        let box = Box()
        let started = try gate.start(consentGranted: true, backend: backend) { update in
            box.lock.withLock { box.updates.append(update) }
        }
        #expect(started && gate.isListening)
        backend.emit("move this", words: [TimedWord(word: "this", startSec: 0.9, endSec: 1.1)], isFinal: true)
        let received = box.lock.withLock { box.updates }
        #expect(received.count == 1)
        #expect(received[0].deicticBindings.first?.sample.hoveredRef == "e7")

        gate.teardown()
        #expect(!gate.isListening)
        #expect(backend.lock.withLock { backend.stopCount } == 1)
        #expect(history.count == 0)
    }

    @Test func stageExclusionPreservesAuxiliaryHUDWindowAcrossStageUpdates() {
        let reg = StageExclusionRegistry()
        _ = reg.setAuxiliaryExcluded(999, excluded: true)
        _ = reg.setExcludedWindowIDs([100, 101])
        #expect(reg.isExcluded(999))
        #expect(reg.excludedWindowIDs == [100, 101, 999])
        _ = reg.setExcludedWindowIDs([])
        #expect(reg.isExcluded(999))
        _ = reg.setAuxiliaryExcluded(999, excluded: false)
        #expect(!reg.isExcluded(999))
    }
}
