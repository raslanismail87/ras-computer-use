import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

@Suite struct V21StageTests {
    @Test func stageCoordsConvertUsingPrimaryDisplayHeight() {
        let primaryH: CGFloat = 1080
        // Top-left (100, 50) in Quartz -> (100, 1030) in AppKit.
        let pt = StageCoords.quartzToAppKit(point: ScreenPoint(x: 100, y: 50), primaryHeight: primaryH)
        #expect(pt == CGPoint(x: 100, y: 1030))

        // Rect on secondary monitor stacked ABOVE primary (Quartz y = -900, height = 100) -> AppKit y = 1880.
        let r = StageCoords.quartzToAppKit(rect: ScreenRect(x: 20, y: -900, width: 200, height: 100), primaryHeight: primaryH)
        #expect(r == CGRect(x: 20, y: 1880, width: 200, height: 100))

        // Panel-local conversion for secondary monitor panel starting at (0, 1080).
        let local = StageCoords.toPanelLocal(rect: r, panelFrame: CGRect(x: 0, y: 1080, width: 1920, height: 1080))
        #expect(local == CGRect(x: 20, y: 800, width: 200, height: 100))
    }

    @Test func criticallyDampedSpringConvergesWithoutOvershootAndSnaps() {
        var spring = StageSpring2D(position: CGPoint(x: 0, y: 0))
        spring.setTarget(CGPoint(x: 400, y: 0))
        for _ in 0..<120 {
            spring.step(dt: 1.0 / 120.0)
            #expect(spring.position.x <= 400.01, "critically damped spring must not overshoot (got \(spring.position.x))")
        }
        #expect(abs(spring.position.x - 400) < 1.0)

        spring.snap(to: CGPoint(x: 123, y: 456))
        #expect(spring.position == CGPoint(x: 123, y: 456))
        #expect(spring.velocity == .zero)
    }

    @Test func occlusionMaskSubtractsOccludersAndFailsClosedOnFragmentation() {
        let target = CGRect(x: 0, y: 0, width: 400, height: 400)
        // Uncovered
        #expect(StageOcclusion.visibleRects(target: target, occluders: []) == [target])
        // Fully covered
        #expect(StageOcclusion.visibleRects(target: target, occluders: [CGRect(x: -10, y: -10, width: 500, height: 500)]) == [])
        // Partial center hole -> 4 disjoint strips whose total area = 400*400 - 100*100 = 150_000.
        let hole = CGRect(x: 150, y: 150, width: 100, height: 100)
        let strips = StageOcclusion.visibleRects(target: target, occluders: [hole])
        #expect(strips?.count == 4)
        let area = (strips ?? []).reduce(0.0) { $0 + $1.width * $1.height }
        #expect(abs(area - 150_000) < 1.0)
        // Many scattered holes exceeding maxFragments -> nil (suppress ghost conservatively).
        var many: [CGRect] = []
        for i in 0..<20 {
            many.append(CGRect(x: Double(i * 18 + 2), y: Double(i * 18 + 2), width: 10, height: 10))
        }
        #expect(StageOcclusion.visibleRects(target: target, occluders: many) == nil)
    }

    @Test func pillDodgeKeepsRelocatesOrDisablesHitTesting() {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let topRight = CGRect(x: 1440 - 340 - 16, y: 900 - 36 - 38, width: 340, height: 36)

        #expect(StagePillDodge.plan(currentFrame: topRight, avoiding: CGRect(x: 50, y: 50, width: 100, height: 100), inDisplay: display) == .keep)

        let moved = StagePillDodge.plan(currentFrame: topRight, avoiding: topRight.insetBy(dx: -10, dy: -10), inDisplay: display)
        if case .move(let dest) = moved {
            #expect(!dest.intersects(topRight))
        } else {
            Issue.record("expected pill to relocate, got \(moved)")
        }

        let full = StagePillDodge.plan(currentFrame: topRight, avoiding: display, inDisplay: display)
        #expect(full == .disableHitTesting)
    }

    @Test func interruptPolicyIsVimSafe() {
        #expect(!InterruptPolicy.shouldRegisterGlobalHotkey(state: .idle))
        #expect(InterruptPolicy.shouldRegisterGlobalHotkey(state: .background))
        #expect(InterruptPolicy.shouldRegisterGlobalHotkey(state: .foregroundHID))
        #expect(InterruptPolicy.shouldRegisterGlobalHotkey(state: .waitingForHuman))

        #expect(!InterruptPolicy.shouldTriggerDoubleEscape(state: .idle))
        #expect(!InterruptPolicy.shouldTriggerDoubleEscape(state: .background))
        #expect(!InterruptPolicy.shouldTriggerDoubleEscape(state: .waitingForHuman))
        #expect(!InterruptPolicy.shouldTriggerDoubleEscape(state: .interactiveLive, allowInLive: false))
        #expect(InterruptPolicy.shouldTriggerDoubleEscape(state: .interactiveLive, allowInLive: true))
        #expect(InterruptPolicy.shouldTriggerDoubleEscape(state: .foregroundHID))

        var det = DoubleEscapeDetector(windowSeconds: 0.35)
        let e1 = det.recordEscape(at: 10.0)
        let e2 = det.recordEscape(at: 10.5) // outside window
        let e3 = det.recordEscape(at: 10.7) // inside window from 10.5
        let e4 = det.recordEscape(at: 10.8) // reset after firing
        #expect(!e1 && !e2 && e3 && !e4)
    }

    @Test func peerAuthenticatorEnforcesTeamIdAndAdHocPolicy() {
        let signedPolicy = PeerAuthenticator.Policy(allowedTeamId: "TEAM123456", allowedIdentifiers: ["de.raslan.rcu.bridge"], allowAdHoc: false)
        let good = PeerAuthenticator.VerifiedPeer(pid: 1, uid: 501, auditSessionId: 100, signingIdentifier: "de.raslan.rcu.bridge", teamIdentifier: "TEAM123456", isAdHoc: false)
        let wrongTeam = PeerAuthenticator.VerifiedPeer(pid: 2, uid: 501, auditSessionId: 100, signingIdentifier: "de.raslan.rcu.bridge", teamIdentifier: "OTHER99999", isAdHoc: false)
        let wrongId = PeerAuthenticator.VerifiedPeer(pid: 3, uid: 501, auditSessionId: 100, signingIdentifier: "com.evil.tool", teamIdentifier: "TEAM123456", isAdHoc: false)
        let missingId = PeerAuthenticator.VerifiedPeer(pid: 5, uid: 501, auditSessionId: 100, signingIdentifier: nil, teamIdentifier: "TEAM123456", isAdHoc: false)
        let validHash = String(repeating: "a", count: 40)
        let otherHash = String(repeating: "b", count: 40)
        let adHoc = PeerAuthenticator.VerifiedPeer(pid: 4, uid: 501, auditSessionId: 100, signingIdentifier: "de.raslan.rcu.bridge", teamIdentifier: nil, isAdHoc: true, cdHash: validHash)
        let adHocWrongHash = PeerAuthenticator.VerifiedPeer(pid: 7, uid: 501, auditSessionId: 100, signingIdentifier: "de.raslan.rcu.bridge", teamIdentifier: nil, isAdHoc: true, cdHash: otherHash)
        let adHocEvil = PeerAuthenticator.VerifiedPeer(pid: 6, uid: 501, auditSessionId: 100, signingIdentifier: "com.evil.adhoc", teamIdentifier: nil, isAdHoc: true, cdHash: validHash)

        if case .allowed = PeerAuthenticator.evaluate(peer: good, policy: signedPolicy) {} else { Issue.record("expected matching team+id allowed") }
        if case .denied = PeerAuthenticator.evaluate(peer: wrongTeam, policy: signedPolicy) {} else { Issue.record("expected wrong team denied") }
        if case .denied = PeerAuthenticator.evaluate(peer: wrongId, policy: signedPolicy) {} else { Issue.record("expected wrong id denied") }
        if case .denied = PeerAuthenticator.evaluate(peer: missingId, policy: signedPolicy) {} else { Issue.record("expected missing id denied") }
        if case .denied = PeerAuthenticator.evaluate(peer: adHoc, policy: signedPolicy) {} else { Issue.record("expected ad-hoc denied") }

        let unpinnedAdHocPolicy = PeerAuthenticator.Policy(allowedTeamId: nil, allowAdHoc: true)
        if case .denied = PeerAuthenticator.evaluate(peer: adHoc, policy: unpinnedAdHocPolicy) {} else { Issue.record("expected unpinned ad-hoc peer denied") }
        let adHocPolicy = PeerAuthenticator.Policy(allowedTeamId: nil, allowAdHoc: true, allowedAdHocCDHashes: [validHash])
        if case .allowed = PeerAuthenticator.evaluate(peer: adHoc, policy: adHocPolicy) {} else { Issue.record("expected ad-hoc allowed when opted in with pinned CDHash") }
        if case .denied = PeerAuthenticator.evaluate(peer: adHocWrongHash, policy: adHocPolicy) {} else { Issue.record("expected ad-hoc with mismatched CDHash denied") }
        if case .denied = PeerAuthenticator.evaluate(peer: adHocEvil, policy: adHocPolicy) {} else { Issue.record("expected ad-hoc with unknown identifier denied") }
        if case .denied = PeerAuthenticator.evaluate(peer: good, policy: adHocPolicy) {} else { Issue.record("expected non-ad-hoc peer without trusted team denied") }
        let closedPolicy = PeerAuthenticator.Policy(allowedTeamId: nil, allowAdHoc: true, allowedAdHocCDHashes: [validHash], failClosed: true)
        if case .denied = PeerAuthenticator.evaluate(peer: adHoc, policy: closedPolicy) {} else { Issue.record("expected fail-closed policy to deny") }
    }

    @Test func stageExclusionRegistryAwaitsRegisteredStreams() async {
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var seenGen: UInt64 = 999
            var callCount = 0
            var completed = false
        }
        let reg = StageExclusionRegistry()
        let state = State()
        let tok = reg.registerStream { _, gen in
            try? await Task.sleep(nanoseconds: 25_000_000)
            state.lock.withLock {
                state.callCount += 1
                state.seenGen = gen
                state.completed = true
            }
            return true
        }
        let (gen, changed) = reg.setExcludedWindowIDs([])
        #expect(!changed && gen == 0)
        let ok = await reg.syncActiveStreams()
        #expect(ok)
        let snapshot = state.lock.withLock { (state.callCount, state.seenGen, state.completed) }
        #expect(snapshot.0 == 1)
        #expect(snapshot.1 == gen)
        #expect(snapshot.2 == true)

        reg.unregisterStream(tok)
        _ = await reg.syncActiveStreams()
        #expect(state.lock.withLock { state.callCount } == 1)
    }

    @Test func attentionGateBlocksPasteboardLendThroughEventPosterDispatch() async throws {
        let board = NSPasteboard.withUniqueName()
        let boardName = board.name
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        let saved = Pasteboard.save(board: board)
        let loan = PasteLoan<RCUMac.Pasteboard.Loan>(
            lend: { try RCUMac.Pasteboard.lend($0, over: saved, board: NSPasteboard(name: boardName)) },
            settle: { RCUMac.Pasteboard.settle($0) },
            mark: { nil }
        )
        let batch = MacDesktop.pasteBatch("overwrite", loan: loan)
        let strict = AttentionGate(policy: .strictBackground)
        await #expect(throws: (any Error).self) {
            try await AttentionGate.$current.withValue(strict) {
                try await EventPoster.shared.run { poster in
                    try batch(poster, .process(getpid())) {}
                }
            }
        }
        loan.settle()
        #expect(board.string(forType: .string) == "original")
    }
}
