import Foundation
import Testing
@testable import RCUCore
@testable import RCUServer

@Suite struct V24TransferTests {
    @Test func taskTransferIsScopedSingleUseNonEscalatingAndReassignsResumeToken() throws {
        let prog = try PlanDSL.parse("1 press @AXButton\"OK\"")
        let ir = IRCompiler.compile(prog)
        let resumeStore = ResumeStore()
        let t0 = Date(timeIntervalSince1970: 9_000)
        let originalResume = resumeStore.suspend(
            goal: ResidualGoal(jobId: "job-7", app: AppIncarnation(pid: 55), goal: "Done",
                               reason: .paused, detail: "handoff", originalPlan: ir),
            ownerClientId: "claude", ownerSessionId: "s1", ttlSeconds: 300, now: t0
        )

        let transfers = TaskTransferRegistry()
        // Issuer is restricted to `localEngine` + `strictBackground`; requesting `.full` + `.foreground` MUST NOT escalate.
        let cap = transfers.issue(
            jobId: "job-7", fromClientId: "claude", fromSessionId: "s1", toClientId: "codex",
            fromPrivacy: .localEngine, fromAttention: .strictBackground,
            requestedPrivacy: .full, requestedAttention: .foreground,
            ttlSeconds: 60, sourceGeneration: originalResume.generation, now: t0
        )
        #expect(cap.maxPrivacy == .localEngine)
        #expect(cap.maxAttention == .strictBackground)

        // Wrong recipient rejected without consuming.
        let wrong = transfers.claim(token: cap.token, byClientId: "rogue", bySessionId: "s9", resumeStore: resumeStore, now: t0)
        if case .failure(.unauthorizedRecipient) = wrong { /* ok */ } else { Issue.record("expected unauthorizedRecipient") }

        // Valid recipient succeeds; old resume token is invalidated and new one belongs to `codex/s2`.
        let claimed = transfers.claim(token: cap.token, byClientId: "codex", bySessionId: "s2",
                                      recipientPrivacy: .full, recipientAttention: .foreground,
                                      resumeStore: resumeStore, now: t0.addingTimeInterval(5))
        guard case .success(let res) = claimed else {
            Issue.record("expected transfer success, got \(claimed)")
            return
        }
        #expect(res.effectivePrivacy == .localEngine)
        #expect(res.effectiveAttention == .strictBackground)
        #expect(resumeStore.consume(token: originalResume.token, jobId: "job-7", clientId: "claude", sessionId: "s1", now: t0) == .failure(.alreadyConsumed))
        let newCap = try #require(res.resumeCapability)
        if case .success = resumeStore.consume(token: newCap.token, jobId: "job-7", clientId: "codex", sessionId: "s2", now: t0) { /* ok */ } else {
            Issue.record("expected new owner resume token to succeed")
        }

        // Transfer token itself is single-use.
        #expect(transfers.claim(token: cap.token, byClientId: "codex", bySessionId: "s2", now: t0) == .failure(.alreadyConsumed))
    }

    @Test func concurrentSiblingTransferCannotSupersedeNewerOwner() async throws {
        let prog = try PlanDSL.parse("1 press @AXButton\"OK\"")
        let ir = IRCompiler.compile(prog)
        let resumeStore = ResumeStore()
        let t0 = Date(timeIntervalSince1970: 10_000)
        let g1 = resumeStore.suspend(
            goal: ResidualGoal(jobId: "job-cas", app: AppIncarnation(pid: 99), goal: "Done",
                               reason: .paused, detail: "handoff", originalPlan: ir),
            ownerClientId: "A", ownerSessionId: "s1", ttlSeconds: 300, now: t0
        )
        let transfers = TaskTransferRegistry()
        // Exercise true simultaneous claims from 8 sibling recipients (R2-45).
        let caps = (0..<8).map { i in
            transfers.issue(jobId: "job-cas", fromClientId: "A", fromSessionId: "s1", toClientId: "W\(i)",
                            fromPrivacy: .full, fromAttention: .backgroundFirst, ttlSeconds: 60,
                            sourceGeneration: g1.generation, now: t0)
        }
        var winners = 0
        await withTaskGroup(of: Bool.self) { group in
            for (i, cap) in caps.enumerated() {
                group.addTask {
                    if case .success = transfers.claim(token: cap.token, byClientId: "W\(i)", bySessionId: "s\(i)",
                                                       resumeStore: resumeStore, now: t0) {
                        return true
                    }
                    return false
                }
            }
            for await won in group where won { winners += 1 }
        }
        #expect(winners == 1, "exactly one concurrent sibling transfer may win (got \(winners))")

        // Re-suspending the same job increments generation monotonically; unpinned or old-generation transfers fail (R2-38).
        let g2 = resumeStore.suspend(
            goal: ResidualGoal(jobId: "job-cas", app: AppIncarnation(pid: 99), goal: "Done",
                               reason: .paused, detail: "resuspend", originalPlan: ir),
            ownerClientId: "A", ownerSessionId: "s1", ttlSeconds: 300, now: t0
        )
        #expect(g2.generation > g1.generation)
        let oldGenCap = transfers.issue(jobId: "job-cas", fromClientId: "A", fromSessionId: "s1", toClientId: "Late",
                                        fromPrivacy: .full, fromAttention: .backgroundFirst, ttlSeconds: 60,
                                        sourceGeneration: g1.generation, now: t0)
        #expect(transfers.claim(token: oldGenCap.token, byClientId: "Late", bySessionId: "sl",
                                resumeStore: resumeStore, now: t0) == .failure(.staleOwner))
        let unpinnedCap = transfers.issue(jobId: "job-cas", fromClientId: "A", fromSessionId: "s1", toClientId: "Unpinned",
                                          fromPrivacy: .full, fromAttention: .backgroundFirst, ttlSeconds: 60,
                                          sourceGeneration: nil, now: t0)
        #expect(transfers.claim(token: unpinnedCap.token, byClientId: "Unpinned", bySessionId: "su",
                                resumeStore: resumeStore, now: t0) == .failure(.staleOwner))
    }

    @Test func sessionManagerClearsVaultAndCallerViewsOnDisconnect() {
        let mgr = SessionManager(registry: OperationRegistry())
        let sA = mgr.session(clientId: "A", sessionId: "1")
        let sB = mgr.session(clientId: "B", sessionId: "1")
        let hA = sA.vault.sealValue("secret-A", permittedBundleIds: ["com.example.a"])
        let hB = sB.vault.sealValue("secret-B", permittedBundleIds: ["com.example.b"])
        #expect(sA.vault.metadata(for: hA.token) != nil)
        #expect(sB.vault.metadata(for: hB.token) != nil)

        mgr.disconnectClient("A")
        #expect(sA.vault.metadata(for: hA.token) == nil)
        #expect(sB.vault.metadata(for: hB.token) != nil)
    }
}
