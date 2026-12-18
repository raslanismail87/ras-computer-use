import Foundation
import Testing
@testable import RCUCore

@Suite struct V24CollabAndPrivacyTests {
    @Test func residualGoalAndResumeStoreNeverReplayVerifiedOrReuseTokens() throws {
        let prog = try PlanDSL.parse("""
        1 press @AXButton"Step1"
        2 press @AXButton"Step2"
        3 press @AXButton"Step3"
        """)
        let ir = IRCompiler.compile(prog)
        let id1 = ir.instructions[0].id
        let id2 = ir.instructions[1].id
        let id3 = ir.instructions[2].id

        let residual = ResidualGoal(
            jobId: "job-1",
            app: AppIncarnation(pid: 100, bundleId: "com.example.doc"),
            goal: "Finish doc",
            reason: .twoFactor,
            detail: "Complete 2FA",
            originalPlan: ir,
            verifiedInstructionIds: [id1],
            uncertainInstructionIds: [id2]
        )
        #expect(residual.remainingInstructions.map(\.id) == [id3])
        #expect(residual.hasUncertainEdits)

        let store = ResumeStore()
        let t0 = Date(timeIntervalSince1970: 5_000)
        let cap = store.suspend(goal: residual, ownerClientId: "claude", ownerSessionId: "s1", ttlSeconds: 60, now: t0)

        // Wrong client rejected without consuming token.
        let wrongClient = store.consume(token: cap.token, jobId: "job-1", clientId: "codex", sessionId: "s1", now: t0)
        if case .failure(.unauthorizedClient) = wrongClient { /* ok */ } else { Issue.record("expected unauthorizedClient") }

        // Wrong job rejected.
        let wrongJob = store.consume(token: cap.token, jobId: "job-2", clientId: "claude", sessionId: "s1", now: t0)
        if case .failure(.wrongJob) = wrongJob { /* ok */ } else { Issue.record("expected wrongJob") }

        // Valid single-use consume succeeds; replay is rejected.
        let first = store.consume(token: cap.token, jobId: "job-1", clientId: "claude", sessionId: "s1", now: t0.addingTimeInterval(10))
        if case .success(let got) = first {
            #expect(got.remainingInstructions.map(\.id) == [id3])
        } else {
            Issue.record("expected success, got \(first)")
        }
        let replay = store.consume(token: cap.token, jobId: "job-1", clientId: "claude", sessionId: "s1", now: t0.addingTimeInterval(11))
        #expect(replay == .failure(.alreadyConsumed))

        // Expired token rejected.
        let cap2 = store.suspend(goal: residual, ownerClientId: "claude", ownerSessionId: "s1", ttlSeconds: 5, now: t0)
        #expect(store.consume(token: cap2.token, jobId: "job-1", clientId: "claude", sessionId: "s1", now: t0.addingTimeInterval(10)) == .failure(.expired))
    }

    @Test func coachRunnerDistinguishesAckFromProofAndSplitsMixedInitiative() async throws {
        let desktop = FakeDesktop()
        desktop.state.elements = [
            UIElement(ref: "e1", role: "AXButton", title: "Apply", frame: ScreenRect(x: 10, y: 10, width: 60, height: 24), windowRef: "w1"),
        ]
        let waits = WaitHub(desktop: desktop, resolver: Resolver(desktop: desktop, grounder: nil), checker: nil)
        let runner = CoachRunner()

        let prog = try PlanDSL.parse("""
        1 press @AXButton"Apply"
        2 press @AXButton"PickColor"
        3 press @AXButton"Save"
        """)
        let ir = IRCompiler.compile(prog)
        let spec = CoachStepSpec(
            instruction: ir.instructions[1],
            initiative: .humanChoice,
            prompt: "Choose accent color",
            verificationCondition: .exists(Target(role: "AXStaticText", label: "Applied")),
            allowAckWithoutProof: true
        )

        // Clicking "Next" before condition holds returns `.acknowledgedOnly`, NEVER `.verified`.
        let ack = await runner.verifyHumanStep(spec, app: desktop.app, waits: waits, humanClickedNext: true)
        if case .acknowledgedOnly = ack { #expect(!ack.isVerified) } else { Issue.record("expected acknowledgedOnly, got \(ack)") }

        // Without allowAckWithoutProof, stays pending.
        var strictSpec = spec
        strictSpec.allowAckWithoutProof = false
        let pending = await runner.verifyHumanStep(strictSpec, app: desktop.app, waits: waits, humanClickedNext: true)
        if case .pendingHuman = pending { /* ok */ } else { Issue.record("expected pendingHuman, got \(pending)") }

        // Once the condition actually holds, returns `.verified`.
        desktop.mutate { $0.elements.append(UIElement(ref: "e2", role: "AXStaticText", title: "Applied", windowRef: "w1")) }
        let verified = await runner.verifyHumanStep(strictSpec, app: desktop.app, waits: waits, humanClickedNext: false)
        #expect(verified.isVerified)

        // Mixed-initiative splits at first unverified human step.
        let specs = [
            CoachStepSpec(instruction: ir.instructions[0], initiative: .agent, prompt: "Open"),
            spec,
            CoachStepSpec(instruction: ir.instructions[2], initiative: .agent, prompt: "Save"),
        ]
        let split = runner.splitMixedInitiative(jobId: "j9", app: AppIncarnation(app: desktop.app),
                                                goal: "Style", plan: ir, steps: specs)
        #expect(split.agentPrefix.count == 1)
        #expect(split.handoffStep?.instruction.id == ir.instructions[1].id)
        #expect(split.residual?.reason == .humanChoice)
    }

    @Test func structuralVaultRedactsBlocksExfiltrationAndEnforcesSourceBoundBudget() {
        let vault = StructuralVault(defaultBudgetPerSource: 2)
        let secret = "CONFIDENTIAL-SSN-987-65-4321"
        let h1 = vault.sealValue(secret, sourceTag: "hr", permittedBundleIds: ["com.example.localapp"])
        // Alias handle for the exact same underlying source MUST share the same budget (no alias bypass).
        let h2 = vault.sealValue(secret, sourceTag: "hr", permittedBundleIds: ["com.example.localapp"])
        #expect(h1.token.hasPrefix("$val") && h2.token.hasPrefix("$val") && h1.token != h2.token)
        #expect(h1.sourceFingerprint == h2.sourceFingerprint)

        // Zero seeded private strings leak after redaction.
        let leaked = "Error saving \(secret) in sheet"
        let redacted = vault.redact(leaked)
        #expect(!redacted.contains(secret))
        #expect(redacted.contains(h1.token) || redacted.contains(h2.token))

        // Destination guard blocks wrong bundle and network-facing targets (Safari / URL bar).
        let safari = DestinationContext(bundleId: "com.apple.Safari", role: "AXTextField", label: "Address")
        if case .failure(.destinationDenied) = vault.resolve(h1.token, for: safari) { /* ok */ } else { Issue.record("expected destinationDenied for Safari") }

        let otherApp = DestinationContext(bundleId: "com.example.other", role: "AXTextField", label: "Notes")
        if case .failure(.destinationDenied) = vault.resolve(h1.token, for: otherApp) { /* ok */ } else { Issue.record("expected destinationDenied for other app") }

        // Permitted destination consumes the shared source-bound budget across BOTH aliases (even with distinct sourceTag).
        let hAlias = vault.sealValue(secret, sourceTag: "different-tag", permittedBundleIds: ["com.example.localapp"])
        #expect(hAlias.sourceFingerprint == h1.sourceFingerprint)
        let allowed = DestinationContext(bundleId: "com.example.localapp", role: "AXTextField", label: "Body")
        #expect(vault.resolve(h1.token, for: allowed) == .success(secret))
        #expect(vault.resolve(h2.token, for: allowed) == .success(secret))
        if case .failure(.disclosureBudgetExceeded) = vault.resolve(hAlias.token, for: allowed) { /* ok */ } else { Issue.record("expected shared source budget exhaustion across alias tags") }

        // Empty permittedBundleIds and nil destination bundle fail closed (P2-13).
        let hEmpty = vault.sealValue("x", permittedBundleIds: [])
        if case .failure(.destinationDenied) = vault.resolve(hEmpty.token, for: DestinationContext(bundleId: nil, role: "AXTextField", label: "B")) { /* ok */ } else { Issue.record("expected nil bundle denied") }

        // Single-pass non-recursive redaction: sealing `"1"` cannot corrupt `"$val1"` (P2-13).
        let v2 = StructuralVault()
        let t1 = v2.sealValue("ALPHA", permittedBundleIds: ["com.example.a"])
        let t2 = v2.sealValue("1", permittedBundleIds: ["com.example.a"])
        let r = v2.redact("ALPHA and 1")
        #expect(r == "\(t1.token) and \(t2.token)")
    }

    @Test func invariantWatcherRejectsNonDeterministicExpiresAndRequiresApproval() async throws {
        let desktop = FakeDesktop()
        let waits = WaitHub(desktop: desktop, resolver: Resolver(desktop: desktop, grounder: nil), checker: nil)
        let watcher = InvariantWatcher()
        let t0 = Date(timeIntervalSince1970: 2_000)

        #expect(throws: InvariantError.nonDeterministicCondition) {
            try watcher.register(InvariantSpec(name: "bad", app: AppIncarnation(app: desktop.app),
                                               condition: .check("looks good"), expiresAt: t0.addingTimeInterval(60)), now: t0)
        }
        #expect(throws: InvariantError.alreadyExpired) {
            try watcher.register(InvariantSpec(name: "old", app: AppIncarnation(app: desktop.app),
                                               condition: .exists(Target(label: "X")), expiresAt: t0.addingTimeInterval(-1)), now: t0)
        }

        let spec = InvariantSpec(id: "inv-1", name: "Saved label", app: AppIncarnation(app: desktop.app),
                                 condition: .exists(Target(role: "AXStaticText", label: "Saved")),
                                 expiresAt: t0.addingTimeInterval(60),
                                 suggestedFixDSL: "1 key cmd+s")
        try watcher.register(spec, now: t0)

        let violated = await watcher.evaluateOnce(id: "inv-1", app: desktop.app, waits: waits, now: t0.addingTimeInterval(5))
        #expect(violated?.status == .violated)
        #expect(desktop.performed.isEmpty) // zero autonomous mutation!
        let token = try #require(violated?.approvalToken)
        #expect(watcher.consumeApproval(token: token, invariantId: "inv-1", app: desktop.app, now: t0.addingTimeInterval(6)) == "1 key cmd+s")
        #expect(watcher.consumeApproval(token: token, invariantId: "inv-1", app: desktop.app, now: t0.addingTimeInterval(6)) == nil) // single-use!

        let expired = await watcher.evaluateOnce(id: "inv-1", app: desktop.app, waits: waits, now: t0.addingTimeInterval(61))
        #expect(expired?.status == .expired)
    }

    @Test func demonstrationStartsAtZeroVerifiedRunsAndStripsSecureFields() {
        let rec = SemanticDemonstrationRecorder()
        rec.start()
        rec.record(DemonstratedEvent(kind: .setValue, role: "AXTextField", label: "User", value: "alice"))
        rec.record(DemonstratedEvent(kind: .setValue, role: "AXSecureTextField", label: "Password", value: "hunter2"))
        rec.record(DemonstratedEvent(kind: .key, role: "AXSecureTextField", value: "s", isSecureField: true))
        rec.record(DemonstratedEvent(kind: .press, role: "AXButton", label: "Sign In"))
        rec.stop()

        let skill = rec.buildCandidateSkill(app: "com.example.app", template: "sign in")
        #expect(skill.uses == 0 && skill.successes == 0 && (skill.verifiedBranches ?? [:]).isEmpty)
        #expect(ProcedureEligibility.skillTier(skill) == .candidate)
        #expect(!ProcedureEligibility.allows(.automatic, tier: ProcedureEligibility.skillTier(skill)))
        // Password value must never appear anywhere in the recorded skill, nor non-secure default text (P3-06).
        let serialized = PlanDSL.serialize(skill.program)
        #expect(!serialized.contains("hunter2"))
        #expect(!serialized.contains("alice"))
        let allEmpty = skill.program.params.values.allSatisfy { $0.isEmpty }
        #expect(allEmpty)
        #expect(skill.program.steps.contains { $0.action == .escalate })
    }

    @Test func deicticHistoryBindsSpokenPronounsToExactCursorTargets() {
        let history = DeicticHistory(maxSamples: 100, retentionSeconds: 10.0)
        history.record(DeicticSample(timestampSec: 1.0, cursorPoint: ScreenPoint(x: 50, y: 50), hoveredRef: "e1", hoveredLabel: "Box A"))
        history.record(DeicticSample(timestampSec: 2.5, cursorPoint: ScreenPoint(x: 300, y: 200), hoveredRef: "e2", hoveredLabel: "Box B"))

        let transcript = [
            TimedWord(word: "make", startSec: 0.7, endSec: 0.9),
            TimedWord(word: "this", startSec: 0.95, endSec: 1.15),
            TimedWord(word: "like", startSec: 1.8, endSec: 2.0),
            TimedWord(word: "that", startSec: 2.4, endSec: 2.6),
        ]
        let bindings = history.bind(transcript: transcript, maxSkewSec: 0.4)
        #expect(bindings.count == 2)
        #expect(bindings[0].sample.hoveredRef == "e1")
        #expect(bindings[1].sample.hoveredRef == "e2")
    }

    @Test func traceRingIsBoundedAndFailureRecorderRequiresOptInAndConsent() {
        let ring = SemanticTraceRing(capacity: 3)
        for i in 1...5 {
            ring.record(opGen: 1, kind: .stepVerified, stepId: Int32(i))
        }
        let snap = ring.snapshot()
        #expect(snap.count == 3)
        #expect(snap.map(\.seq) == [3, 4, 5])

        #expect(!FailureRecordingConfig.fromEnvironment([:]).enabled)
        #expect(FailureRecordingConfig.fromEnvironment(["RCU_RECORD_FAILURES": "1"]).enabled)

        let recorder = FailureRecordingController()
        #expect(!recorder.begin(config: FailureRecordingConfig(enabled: false), consentGranted: true))
        #expect(!recorder.begin(config: FailureRecordingConfig(enabled: true), consentGranted: false))
        #expect(recorder.begin(config: FailureRecordingConfig(enabled: true), consentGranted: true,
                               initialRedactions: [RedactionRegion(windowId: 7, frame: ScreenRect(x: 0, y: 0, width: 100, height: 24), reason: "secure")]))
        #expect(recorder.isRecording)
        #expect(recorder.redactionRegions.count == 1)
        recorder.teardown()
        #expect(!recorder.isRecording)
        #expect(recorder.redactionRegions.isEmpty)
    }

    @Test func r3RegressionsGuardedReplaySanitizationCancellationVaultAndOwner() async throws {
        // R3-01: learning a guarded `if` must NOT flatten the child step into top-level `steps`.
        let memDir = NSTemporaryDirectory() + "rcu-r3-mem-\(UUID().uuidString)"
        let atlasDir = NSTemporaryDirectory() + "rcu-r3-atlas-\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(atPath: memDir)
            try? FileManager.default.removeItem(atPath: atlasDir)
        }
        let memory = SkillMemory(directory: memDir)
        let desktop = FakeDesktop()
        desktop.state.windows = [WindowInfo(ref: "w1", title: "Main", role: "AXWindow",
                                            frame: ScreenRect(x: 0, y: 0, width: 400, height: 300),
                                            isMain: true, isFocused: true, windowId: 10)]
        desktop.state.elements = [
            UIElement(ref: "e1", role: "AXButton", title: "Confirm",
                      frame: ScreenRect(x: 10, y: 10, width: 80, height: 30),
                      enabled: true, actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e2", role: "AXStaticText", title: "Status", value: "Idle",
                      frame: ScreenRect(x: 10, y: 50, width: 120, height: 24),
                      enabled: true, actions: [], windowRef: "w1"),
        ]
        desktop.react = { action, state in
            if case .press = action {
                state.elements[1].value = "Saved"
                return .valueChanged
            }
            return .valueChanged
        }
        let prog = try PlanDSL.parse("""
        1 if exists @AXButton"Confirm" : press @AXButton"Confirm"
        done: value @AXStaticText"Status" "Saved"
        """)
        let engine = TaskEngine(desktop: desktop, planner: nil, memory: memory)
        let res = await engine.run(program: prog, request: GoalRequest(app: desktop.app.name, goal: "Confirm pending banner", explicit: true))
        #expect(res.status == .succeeded)
        let learned = try #require(memory.list().first)
        #expect(learned.program.steps.count == 1)
        #expect(learned.program.steps[0].action == .conditional)
        #expect(learned.program.steps[0].branchSteps?.count == 1)

        // R3-04: zero-success skills are refused even for explicit calls.
        #expect(!ProcedureEligibility.allows(.explicitCall, tier: .candidate, demoted: false, verifiedCount: 0))

        // R4-04: `recordUse` with a mismatched `expectedHash` ignores the stale replay outcome.
        let origHash = learned.computedHash()
        memory.recordUse(learned.id, app: desktop.app, success: true, expectedHash: "stale-hash-mismatch")
        #expect(memory.list().first?.successes == learned.successes)
        memory.recordUse(learned.id, app: desktop.app, success: true, expectedHash: origHash)
        #expect(memory.list().first?.successes == learned.successes + 1)

        // R3-05, R4-05, R5-06, R5-18 & R6-16: exported macro dependency verification across missing dep, missing signature
        // (with eligible helper present), mismatched signature, matching signature, and multi-level leaf change.
        let atlas = AppAtlas(directory: atlasDir)
        let wrapperMissing = ExportedMacro(name: "wrap", bodyLines: ["use private_helper()"], dependencies: ["private_helper"], invoked: true, expandedStepIds: [1])
        #expect(engine.promoteExportedDefs([wrapperMissing], bundleId: "com.example.fake", verified: true, atlas: atlas) == 0)
        let helperOld = AtlasMacro(name: "private_helper", bodyLines: ["press @AXButton\"Old\""], verifiedCount: 2, bundleId: "com.example.fake")
        atlas.recordMacro(helperOld, for: "com.example.fake")
        // Missing signature must still be refused once `private_helper` exists and is eligible (R6-16).
        #expect(engine.promoteExportedDefs([wrapperMissing], bundleId: "com.example.fake", verified: true, atlas: atlas) == 0)
        let wrongSig = AppAtlas.macroClosureDigest(
            bodySignature: AppAtlas.macroBodySignature(params: [], bodyLines: ["press @AXButton\"Different\""]),
            dependencySignatures: [:]
        )
        let wrapperMismatch = ExportedMacro(name: "wrap", bodyLines: ["use private_helper()"], dependencies: ["private_helper"],
                                            invoked: true, expandedStepIds: [1], dependencySignatures: ["private_helper": wrongSig])
        #expect(engine.promoteExportedDefs([wrapperMismatch], bundleId: "com.example.fake", verified: true, atlas: atlas) == 0)
        let recordedByName = Dictionary(uniqueKeysWithValues: atlas.macros(for: "com.example.fake").map { ($0.name.lowercased(), $0) })
        let matchingSig = try #require(AppAtlas.macroClosureSignature(for: "private_helper", in: recordedByName, bundleId: "com.example.fake"))
        let wrapperMatch = ExportedMacro(name: "wrap", bodyLines: ["use private_helper()"], dependencies: ["private_helper"],
                                         invoked: true, expandedStepIds: [1], dependencySignatures: ["private_helper": matchingSig])
        #expect(engine.promoteExportedDefs([wrapperMatch], bundleId: "com.example.fake", verified: true, atlas: atlas) == 1)
        // Multi-level transitive digest: changing only `leaf` changes `mid`'s closure signature and blocks `top` (R6-16).
        let leafA = AtlasMacro(name: "leaf", bodyLines: ["press @AXButton\"A\""], verifiedCount: 2, bundleId: "com.example.fake")
        let leafB = AtlasMacro(name: "leaf", bodyLines: ["press @AXButton\"B\""], verifiedCount: 2, bundleId: "com.example.fake")
        let midA = AtlasMacro(name: "mid", bodyLines: ["use leaf()"], verifiedCount: 2, bundleId: "com.example.fake",
                              dependencyHashes: ["leaf": leafA.computedHash(for: "com.example.fake")])
        let midB = AtlasMacro(name: "mid", bodyLines: ["use leaf()"], verifiedCount: 2, bundleId: "com.example.fake",
                              dependencyHashes: ["leaf": leafB.computedHash(for: "com.example.fake")])
        let sigMidA = try #require(AppAtlas.macroClosureSignature(for: "mid", in: ["leaf": leafA, "mid": midA], bundleId: "com.example.fake"))
        let sigMidB = try #require(AppAtlas.macroClosureSignature(for: "mid", in: ["leaf": leafB, "mid": midB], bundleId: "com.example.fake"))
        #expect(sigMidA != sigMidB)
        atlas.recordMacro(leafB, for: "com.example.fake")
        atlas.recordMacro(midB, for: "com.example.fake")
        let topExpectingA = ExportedMacro(name: "top", bodyLines: ["use mid()"], dependencies: ["mid"], invoked: true,
                                          expandedStepIds: [1], dependencySignatures: ["mid": sigMidA])
        #expect(engine.promoteExportedDefs([topExpectingA], bundleId: "com.example.fake", verified: true, atlas: atlas) == 0)
        // R5-05: duplicate identical macro across two passes is promoted only once per run.
        let dupA = ExportedMacro(name: "dup_op", bodyLines: ["press @AXButton\"Confirm\""], invoked: true, expandedStepIds: [1], pass: 0)
        let dupB = ExportedMacro(name: "dup_op", bodyLines: ["press @AXButton\"Confirm\""], invoked: true, expandedStepIds: [1], pass: 1)
        #expect(engine.promoteExportedDefs([dupA, dupB], bundleId: "com.example.fake", verified: true, atlas: atlas) == 1)

        // R3-14, R4-12 & R5-12: tab-separated `fill`, `-> value` literal, unquoted `use` arg, and invalid brace-wrapped literal are scrubbed.
        let sanitized = try #require(AppAtlas.sanitizeBodyLine("fill\t@AXTextField\"Name\" = \"AliceSecret\" -> value @AXTextField\"Name\" \"AliceSecret\""))
        #expect(!sanitized.contains("AliceSecret"))
        let sanitizedUse = try #require(AppAtlas.sanitizeBodyLine("use helper(AlicePrivate)"))
        #expect(!sanitizedUse.contains("AlicePrivate"))
        #expect(sanitizedUse.contains("{value}"))
        let sanitizedBrace = try #require(AppAtlas.sanitizeBodyLine("use helper({Order-123})"))
        #expect(!sanitizedBrace.contains("Order-123"))
        #expect(sanitizedBrace.contains("{value}"))

        // R4-14 & R5-13: formatting-only normalization preserves credit; metadata mutation (clamped anchor) resets credit.
        var fmtMacro = AtlasMacro(name: "pause", bodyLines: ["wait 300ms"], verifiedCount: 3, bundleId: "com.example.fake")
        fmtMacro.canonicalHash = fmtMacro.computedHash(for: "com.example.fake")
        let cleanFmt = try #require(AppAtlas.sanitize(fmtMacro))
        #expect(cleanFmt.verifiedCount == 3)
        var clampedMacro = AtlasMacro(
            name: "pause_clamped",
            bodyLines: ["wait 300ms"],
            anchors: [AtlasAnchor(identifier: "ok", role: "AXButton", label: "OK", normalizedPoint: ScreenPoint(x: 1.5, y: 0.5))],
            verifiedCount: 3,
            bundleId: "com.example.fake"
        )
        clampedMacro.canonicalHash = clampedMacro.computedHash(for: "com.example.fake")
        let cleanClamped = try #require(AppAtlas.sanitize(clampedMacro))
        #expect(cleanClamped.verifiedCount == 0)

        // R4-02 & R5-19: nested bare-ref action inside `if` succeeds cleanly yet is refused from skill learning.
        let memDirBare = NSTemporaryDirectory() + "rcu-r4-bare-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: memDirBare) }
        desktop.state.elements[1].value = "Idle"
        let bareProg = try PlanDSL.parse("""
        1 if exists @AXButton"Confirm" : press e1
        done: value @AXStaticText"Status" "Saved"
        """)
        let bareMem = SkillMemory(directory: memDirBare)
        let bareEngine = TaskEngine(desktop: desktop, planner: nil, memory: bareMem)
        let bareRes = await bareEngine.run(program: bareProg, request: GoalRequest(app: desktop.app.name, goal: "Confirm via bare ref", explicit: true))
        #expect(bareRes.status == .succeeded)
        #expect(desktop.state.elements[1].value == "Saved")
        #expect(bareMem.list().isEmpty)

        // R5-01: nested `call` inside `if` is refused from skill learning even when the run succeeds.
        let memDirCall = NSTemporaryDirectory() + "rcu-r5-call-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: memDirCall) }
        let callMem = SkillMemory(directory: memDirCall)
        let callEngine = TaskEngine(desktop: desktop, planner: nil, memory: callMem)
        let callProg = try PlanDSL.parse("""
        1 if exists @AXButton"Missing" : call "Confirm pending banner"
        2 press @AXButton"Confirm"
        done: value @AXStaticText"Status" "Saved"
        """)
        desktop.state.elements[1].value = "Idle"
        let callRes = await callEngine.run(program: callProg, request: GoalRequest(app: desktop.app.name, goal: "Nested call guard", explicit: true))
        #expect(callRes.status == .succeeded)
        #expect(callMem.list().isEmpty)

        // R5-03: skipped `if` guard is preserved in learned skills with a matching `1:skip` branch signature.
        let memDirSkip = NSTemporaryDirectory() + "rcu-r5-skip-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: memDirSkip) }
        let skipMem = SkillMemory(directory: memDirSkip)
        let skipEngine = TaskEngine(desktop: desktop, planner: nil, memory: skipMem)
        let skipProg = try PlanDSL.parse("""
        1 if exists @AXButton"Missing" : press @AXButton"Missing"
        2 press @AXButton"Confirm"
        done: value @AXStaticText"Status" "Saved"
        """)
        desktop.state.elements[1].value = "Idle"
        let skipRes = await skipEngine.run(program: skipProg, request: GoalRequest(app: desktop.app.name, goal: "Skip warning and confirm", explicit: true))
        #expect(skipRes.status == .succeeded)
        let learnedSkip = try #require(skipMem.list().first)
        #expect(learnedSkip.program.steps.count == 2)
        #expect(learnedSkip.program.steps[0].action == .conditional)
        #expect(learnedSkip.verifiedBranches?[ProcedureEligibility.branchSignature(["1:skip"])] == 1)

        // R3-24 & R4-21: cancelling `Deadline.raceThrowing` on cancellation-insensitive work returns promptly with
        // CancellationError; signal readiness ONLY after storing the continuation under lock.
        final class ContHolder: @unchecked Sendable {
            let lock = NSLock()
            var cont: CheckedContinuation<Void, Never>?
            var released = false
            func install(_ c: CheckedContinuation<Void, Never>, onReady: () -> Void) {
                let immediate = lock.withLock { () -> Bool in
                    if released { return true }
                    cont = c
                    return false
                }
                onReady()
                if immediate { c.resume() }
            }
            func release() {
                let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    released = true
                    defer { cont = nil }
                    return cont
                }
                c?.resume()
            }
        }
        let holder = ContHolder()
        let (startedStream, startedCont) = AsyncStream.makeStream(of: Void.self)
        let start = DispatchTime.now()
        let racer = Task {
            try await Deadline.raceThrowing(nanoseconds: 10_000_000_000, timeoutError: CancellationError()) { () async throws -> Int in
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    holder.install(c) {
                        startedCont.yield(())
                        startedCont.finish()
                    }
                }
                return 42
            }
        }
        var it = startedStream.makeAsyncIterator()
        _ = await it.next()
        racer.cancel()
        do {
            _ = try await racer.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {
            // expected
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        #expect(elapsedMs < 1_000)
        holder.release()

        // R3-26: mutating `DestinationContext.isNetworkFacing = false` after init still blocks in `resolve`.
        let vault = StructuralVault()
        let h = vault.sealValue("TOPSECRET", permittedBundleIds: ["com.apple.Safari"], allowNetworkDestinations: false)
        var dest = DestinationContext(bundleId: "com.apple.Safari", role: "AXWebArea", label: "Address")
        dest.isNetworkFacing = false
        if case .failure(.destinationDenied) = vault.resolve(h.token, for: dest) { /* ok */ } else {
            Issue.record("expected destinationDenied after mutating isNetworkFacing")
        }

        // R3-27: `ResumeStore` compares clientId and sessionId independently (no `/` concatenation collision).
        let store = ResumeStore()
        let t0 = Date(timeIntervalSince1970: 8_000)
        let ir = IRCompiler.compile(prog)
        let residual = ResidualGoal(jobId: "j-slash", app: AppIncarnation(pid: 1, bundleId: "com.example.a"),
                                    goal: "g", reason: .twoFactor, detail: "d", originalPlan: ir,
                                    verifiedInstructionIds: [], uncertainInstructionIds: [])
        let cap = store.suspend(goal: residual, ownerClientId: "a/b", ownerSessionId: "c", ttlSeconds: 60, now: t0)
        if case .failure(.unauthorizedClient) = store.consume(token: cap.token, jobId: "j-slash", clientId: "a", sessionId: "b/c", now: t0) {
            // ok
        } else {
            Issue.record("expected unauthorizedClient for slash-split owner collision")
        }
    }

    @Test func r7ReplayAndArithmeticRegressions() async throws {
        // R7-05: direct `callProcedure` refuses a persisted legacy skill containing an unpinned nested `.call`.
        let memDir = NSTemporaryDirectory() + "rcu-r7-call-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: memDir) }
        let desktop = FakeDesktop()
        desktop.reactionDelayMs = 0
        desktop.state.elements = [
            UIElement(ref: "e1", role: "AXButton", title: "Confirm", value: nil,
                      frame: ScreenRect(x: 10, y: 10, width: 80, height: 28), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e2", role: "AXStaticText", title: "Status", value: "Idle",
                      frame: ScreenRect(x: 10, y: 50, width: 120, height: 20), actions: [], windowRef: "w1"),
            UIElement(ref: "e3", role: "AXTextField", title: "Out", value: "",
                      frame: ScreenRect(x: 10, y: 90, width: 160, height: 24), actions: [], windowRef: "w1"),
        ]
        desktop.react = { action, state in
            if case .press(let h) = action, h.ref == "e1" {
                state.elements[1].value = "Saved"
                return .valueChanged
            }
            if case .setValue(let h, let v) = action, h.ref == "e3" {
                state.elements[2].value = v
                return .valueChanged
            }
            return nil
        }
        let memory = SkillMemory(directory: memDir)
        let appKey = desktop.app.bundleId ?? desktop.app.name
        let leafProg = try PlanDSL.parse("1 press @AXButton\"Confirm\"\ndone: value @AXStaticText\"Status\" \"Saved\"")
        var leafSkill = Skill(id: "leaf-1", app: appKey, language: TaskEngine.language, template: "Confirm item", program: leafProg,
                              fingerprints: [:], uses: 3, successes: 3, created: Date(), lastUsed: Date())
        leafSkill.version = SkillMemory.currentVersion
        leafSkill.canonicalHash = leafSkill.computedHash()
        memory.save(leafSkill)
        let wrapperProg = try PlanDSL.parse("1 if exists @AXButton\"Confirm\" : call \"Confirm item\"\ndone: value @AXStaticText\"Status\" \"Saved\"")
        var wrapperSkill = Skill(id: "wrap-1", app: appKey, language: TaskEngine.language, template: "Legacy wrapper", program: wrapperProg,
                                 fingerprints: [:], uses: 3, successes: 3, created: Date(), lastUsed: Date())
        wrapperSkill.version = SkillMemory.currentVersion
        wrapperSkill.canonicalHash = wrapperSkill.computedHash()
        memory.save(wrapperSkill)
        let engine = TaskEngine(desktop: desktop, planner: nil, memory: memory)
        let callRes = await engine.run(program: try PlanDSL.parse("1 call \"Legacy wrapper\""),
                                       request: GoalRequest(app: desktop.app.name, goal: "Run legacy wrapper", explicit: true))
        #expect(callRes.status == .needsHelp)
        #expect(callRes.summary.contains("unpinned procedure call"))
        #expect(desktop.state.elements[1].value == "Idle")

        // R7-03: unreadable `if` guard on a truncated snapshot records `.notIssued` (excluded from `tookEffect`).
        desktop.alwaysCut = .truncated
        let unkProg = try PlanDSL.parse("1 if exists @AXButton\"Missing\" : press @AXButton\"Confirm\"")
        let unkRes = await engine.run(program: unkProg, request: GoalRequest(app: desktop.app.name, goal: "Check guard", explicit: true))
        #expect(unkRes.status == .needsHelp)
        let unkRec = try #require(unkRes.steps.first)
        #expect(unkRec.resolvedEffectState == .notIssued)
        #expect(!TaskEngine.tookEffect(unkRec))
        desktop.alwaysCut = nil

        // R7-09: nested trusted arithmetic `{={v:number}+{={n}+{={m}*2}}}` evaluates under brace-bearing caller inputs
        // without expanding the literal braces inside `note`.
        desktop.state.elements[1].value = "10"
        let arithProg = try PlanDSL.parse("""
        param n = 2
        param m = 3
        1 read @AXStaticText"Status" -> {v}
        2 set @AXTextField"Out" "{note} {={v:number}+{={n}+{={m}*2}}}"
        """)
        let arithRes = await engine.run(program: arithProg,
                                        request: GoalRequest(app: desktop.app.name, goal: "Compute nested",
                                                             inputs: ["note": "{v}"], explicit: true))
        #expect(arithRes.status == .completed)
        #expect(desktop.state.elements[2].value == "{v} 18")

        // R8-04: numeric parameter name (e.g. `1 = 11`) must NOT self-expand or loop unboundedly inside `{=...}`.
        let safeNumProg = try PlanDSL.parse("""
        param n = 2
        1 read @AXStaticText"Status" -> {v}
        2 set @AXTextField"Out" "{note} {={v:number}+{=1+n}}"
        """)
        let safeNumRes = await engine.run(program: safeNumProg,
                                          request: GoalRequest(app: desktop.app.name, goal: "Bounded numeric",
                                                               inputs: ["note": "{v}", "1": "11"], explicit: true))
        #expect(safeNumRes.status == .completed)
        #expect(desktop.state.elements[2].value == "{v} 13")
        // R9-04: numeric parameter declarations are rejected at parse time and ignored by ordinary `Program.substitute`.
        #expect(throws: (any Error).self) {
            _ = try PlanDSL.parse("param 1 = 11\n1 wait 10")
        }
        #expect(Program.substitute("{=1+2}", [:], data: ["1": "11"]) == "3")

        // R10-03: long surrounding text (> 4,096 bytes) does NOT suppress a short `{=n+1}` expression,
        // while an oversized numeric binding (`5,000` digits) is rejected before delivery.
        let longPrefix = String(repeating: "a", count: 5_000)
        let longProg = try PlanDSL.parse("param n = 2\n1 set @AXTextField\"Out\" \"{note} {=n+1}\"")
        let longRes = await engine.run(program: longProg,
                                       request: GoalRequest(app: desktop.app.name, goal: "Long text math",
                                                            inputs: ["note": longPrefix], explicit: true))
        #expect(longRes.status == .completed)
        #expect(desktop.state.elements[2].value == "\(longPrefix) 3")
        desktop.state.elements[2].value = ""
        let hugeDigits = String(repeating: "9", count: 5_000)
        let hugeRes = await engine.run(program: try PlanDSL.parse("param n = 1\n1 set @AXTextField\"Out\" \"{=n+1}\""),
                                       request: GoalRequest(app: desktop.app.name, goal: "Huge digit math",
                                                            inputs: ["n": hugeDigits], explicit: true))
        #expect(hugeRes.status == .needsHelp)
        #expect(desktop.state.elements[2].value == "")

        // R10-01: when an identifier-less checkbox disappears during `fill` toggle readback, a same-label
        // checkbox in another section must NOT satisfy verification (must fail as `.uncertain`).
        let toggleDesktop = FakeDesktop()
        toggleDesktop.reactionDelayMs = 0
        toggleDesktop.state.elements = [
            UIElement(ref: "g1", role: "AXGroup", title: "Section A", value: nil,
                      frame: ScreenRect(x: 0, y: 0, width: 200, height: 60), actions: [], windowRef: "w1"),
            UIElement(ref: "c1", role: "AXCheckBox", title: "Enabled", value: "0",
                      frame: ScreenRect(x: 10, y: 10, width: 20, height: 20), actions: ["AXPress"], parentRef: "g1", windowRef: "w1"),
            UIElement(ref: "g2", role: "AXGroup", title: "Section B", value: nil,
                      frame: ScreenRect(x: 0, y: 100, width: 200, height: 60), actions: [], windowRef: "w1"),
            UIElement(ref: "c2", role: "AXCheckBox", title: "Enabled", value: "1",
                      frame: ScreenRect(x: 10, y: 110, width: 20, height: 20), actions: ["AXPress"], parentRef: "g2", windowRef: "w1"),
        ]
        toggleDesktop.react = { action, state in
            if case .press(let h) = action, h.ref == "c1" {
                state.elements.removeAll { $0.ref == "c1" || $0.ref == "g1" }
                return .layoutChanged
            }
            return nil
        }
        let toggleEngine = TaskEngine(desktop: toggleDesktop, planner: nil)
        let toggleTarget = Target(role: "AXCheckBox", label: "Enabled", scope: .inside(Target(role: "AXGroup", label: "Section A")))
        let toggleProg = Program(steps: [Step(id: 1, action: .fill, fillEntries: [FillEntry(target: toggleTarget, value: "true")])])
        let toggleRes = await toggleEngine.run(program: toggleProg,
                                               request: GoalRequest(app: toggleDesktop.app.name, goal: "Enable A", explicit: true))
        #expect(toggleRes.status == .needsHelp)
        #expect(toggleRes.steps.last?.resolvedEffectState == .uncertain)

        // R11-01: same-parent identifier-less sibling moving into the removed checkbox's exact frame
        // must NOT satisfy verification (must fail as `.uncertain`).
        let sibDesktop = FakeDesktop()
        sibDesktop.reactionDelayMs = 0
        sibDesktop.state.elements = [
            UIElement(ref: "g1", role: "AXGroup", title: "Options", value: nil,
                      frame: ScreenRect(x: 0, y: 0, width: 200, height: 100), actions: [], windowRef: "w1"),
            UIElement(ref: "c1", role: "AXCheckBox", title: "Enabled", value: "0",
                      frame: ScreenRect(x: 10, y: 10, width: 20, height: 20), actions: ["AXPress"], parentRef: "g1", windowRef: "w1"),
            UIElement(ref: "c2", role: "AXCheckBox", title: "Enabled", value: "1",
                      frame: ScreenRect(x: 10, y: 40, width: 20, height: 20), actions: ["AXPress"], parentRef: "g1", windowRef: "w1"),
        ]
        sibDesktop.react = { action, state in
            if case .press(let h) = action, h.ref == "c1" {
                state.elements.removeAll { $0.ref == "c1" }
                if let i = state.elements.firstIndex(where: { $0.ref == "c2" }) {
                    state.elements[i].frame = ScreenRect(x: 10, y: 10, width: 20, height: 20)
                }
                return .layoutChanged
            }
            return nil
        }
        let sibEngine = TaskEngine(desktop: sibDesktop, planner: nil)
        let sibProg = Program(steps: [Step(id: 1, action: .fill, fillEntries: [FillEntry(target: Target(ref: "c1"), value: "true")])])
        var sibReq = GoalRequest(app: sibDesktop.app.name, goal: "Enable first", explicit: true)
        sibReq.refsNeedObservation = false
        let sibRes = await sibEngine.run(program: sibProg, request: sibReq)
        #expect(sibRes.status == .needsHelp)
        #expect(sibRes.steps.last?.resolvedEffectState == .uncertain)

        // R11-02: 500 braced occurrences of `{n}` with `n = "10000000"` (> 4,096 bytes after expansion) is rejected.
        desktop.state.elements[2].value = ""
        let braced500 = Array(repeating: "{n}", count: 500).joined(separator: "+")
        let bracedProg = try PlanDSL.parse("param n = 1\n1 set @AXTextField\"Out\" \"{=\(braced500)}\"")
        let bracedRes = await engine.run(program: bracedProg,
                                         request: GoalRequest(app: desktop.app.name, goal: "Braced overflow",
                                                              inputs: ["n": "10000000"], explicit: true))
        #expect(bracedRes.status == .needsHelp)
        #expect(desktop.state.elements[2].value == "")

        // R11-03: trusted `{=n+1}` nested inside literal JSON braces with a nonnumeric runtime override is rejected.
        let jsonProg = try PlanDSL.parse("param n = 2\n1 set @AXTextField\"Out\" \"{\\\"total\\\":{=n+1}}\"")
        let jsonRes = await engine.run(program: jsonProg,
                                       request: GoalRequest(app: desktop.app.name, goal: "JSON bad override",
                                                            inputs: ["n": "abc"], explicit: true))
        #expect(jsonRes.status == .needsHelp)
        #expect(desktop.state.elements[2].value == "")

        // R12-01: duplicate stable-looking accessibility identifier (`"enabled"`) on both checkboxes must NOT
        // let a surviving pre-existing sibling satisfy verification when the pressed checkbox disappears.
        let dupDesktop = FakeDesktop()
        dupDesktop.reactionDelayMs = 0
        dupDesktop.state.elements = [
            UIElement(ref: "g1", role: "AXGroup", title: "Options", value: nil,
                      frame: ScreenRect(x: 0, y: 0, width: 200, height: 100), actions: [], windowRef: "w1"),
            UIElement(ref: "c1", role: "AXCheckBox", title: "Enabled", value: "0", identifier: "enabled",
                      frame: ScreenRect(x: 10, y: 10, width: 20, height: 20), actions: ["AXPress"], parentRef: "g1", windowRef: "w1"),
            UIElement(ref: "c2", role: "AXCheckBox", title: "Enabled", value: "1", identifier: "enabled",
                      frame: ScreenRect(x: 10, y: 40, width: 20, height: 20), actions: ["AXPress"], parentRef: "g1", windowRef: "w1"),
        ]
        dupDesktop.react = { action, state in
            if case .press(let h) = action, h.ref == "c1" {
                state.elements.removeAll { $0.ref == "c1" }
                if let i = state.elements.firstIndex(where: { $0.ref == "c2" }) {
                    state.elements[i].frame = ScreenRect(x: 10, y: 10, width: 20, height: 20)
                }
                return .layoutChanged
            }
            return nil
        }
        let dupEngine = TaskEngine(desktop: dupDesktop, planner: nil)
        let dupProg = Program(steps: [Step(id: 1, action: .fill, fillEntries: [FillEntry(target: Target(ref: "c1"), value: "true")])])
        var dupReq = GoalRequest(app: dupDesktop.app.name, goal: "Enable first duplicate id", explicit: true)
        dupReq.refsNeedObservation = false
        let dupRes = await dupEngine.run(program: dupProg, request: dupReq)
        #expect(dupRes.status == .needsHelp)
        #expect(dupRes.steps.last?.resolvedEffectState == .uncertain)

        // R12-02: `Program.substitute` leaves an oversized arithmetic span unexpanded instead of materializing it,
        // while keeping surrounding literal text unrestricted.
        let bracedTemplate = "{=\(braced500)}"
        let bracedSub = Program.substitute(bracedTemplate, [:], data: ["n": "10000000"])
        #expect(bracedSub == bracedTemplate)
        let mixedLiteralSub = Program.substitute("{note} \(bracedTemplate)", [:], data: ["note": longPrefix, "n": "10000000"])
        #expect(mixedLiteralSub == "\(longPrefix) \(bracedTemplate)")

        // R12-03: mixed tainted template `{v} {"total":{=n+1}}` under brace-bearing caller data preserves the
        // evaluated JSON expression instead of restoring the literal `{=n+1}` token, while sealing `{note}`.
        desktop.state.elements[1].value = "10"
        desktop.state.elements[2].value = ""
        let mixedJsonProg = try PlanDSL.parse("""
        param n = 2
        1 read @AXStaticText"Status" -> {v}
        2 set @AXTextField"Out" "{v} {note} {\\"total\\":{=n+1}}"
        """)
        let mixedJsonRes = await engine.run(program: mixedJsonProg,
                                            request: GoalRequest(app: desktop.app.name, goal: "Mixed JSON",
                                                                 inputs: ["note": "{v}"], explicit: true))
        #expect(mixedJsonRes.status == .completed)
        #expect(desktop.state.elements[2].value == "10 {v} {\"total\":3}")

        // R12-04: arithmetic inside a trusted parameter default fails validation when a runtime override makes it
        // unresolvable, while a caller-supplied literal override `{=n+1}` is preserved verbatim and valid chains pass.
        desktop.state.elements[2].value = ""
        let paramExprProg = try PlanDSL.parse("""
        param n = 2
        param total = {=n+1}
        1 set @AXTextField"Out" "{total}"
        """)
        let badParamRes = await engine.run(program: paramExprProg,
                                           request: GoalRequest(app: desktop.app.name, goal: "Bad param expr",
                                                                inputs: ["n": "abc"], explicit: true))
        #expect(badParamRes.status == .needsHelp)
        #expect(desktop.state.elements[2].value == "")
        let literalParamRes = await engine.run(program: paramExprProg,
                                               request: GoalRequest(app: desktop.app.name, goal: "Literal caller override",
                                                                    inputs: ["total": "{=n+1}"], explicit: true))
        #expect(literalParamRes.status == .completed)
        #expect(desktop.state.elements[2].value == "{=n+1}")
        let chainedProg = try PlanDSL.parse("""
        param c = 2
        param b = {=c+1}
        param a = {=b+1}
        1 set @AXTextField"Out" "{a}"
        """)
        let chainedRes = await engine.run(program: chainedProg,
                                          request: GoalRequest(app: desktop.app.name, goal: "Chained param expr",
                                                               inputs: ["c": "5"], explicit: true))
        #expect(chainedRes.status == .completed)
        #expect(desktop.state.elements[2].value == "7")

        // R13-01: extracted replay and `call` bindings stay sealed data (never interpreted as templates or `{=...}`).
        let titleProg = try PlanDSL.parse("""
        param value = default
        param other = unrelated
        1 set @AXTextField"Out" "{value}"
        done: value @AXTextField"Out" "{value}"
        """)
        var titleSkill = Skill(id: "title-1", app: appKey, language: TaskEngine.language, template: "Set title {value}",
                               program: titleProg, fingerprints: [:], uses: 3, successes: 3, created: Date(), lastUsed: Date())
        titleSkill.version = SkillMemory.currentVersion
        titleSkill.canonicalHash = titleSkill.computedHash()
        memory.save(titleSkill)
        desktop.state.elements[2].value = ""
        let callOtherRes = await engine.run(program: try PlanDSL.parse("1 call \"Set title {arg}\""),
                                            request: GoalRequest(app: desktop.app.name, goal: "Set title {other}",
                                                                 inputs: ["arg": "{other}"], explicit: true))
        #expect(callOtherRes.status == .completed)
        #expect(desktop.state.elements[2].value == "{other}")
        let callExprRes = await engine.run(program: try PlanDSL.parse("1 call \"Set title {arg}\""),
                                           request: GoalRequest(app: desktop.app.name, goal: "Set title {=1+2}",
                                                                inputs: ["arg": "{=1+2}"], explicit: true))
        #expect(callExprRes.status == .completed)
        #expect(desktop.state.elements[2].value == "{=1+2}")
        // Also check direct remembered-skill replay (prediction + execution + completion verification).
        desktop.state.elements[2].value = ""
        let replayOtherRes = await engine.run(GoalRequest(app: desktop.app.name, goal: "Set title {other}"))
        #expect(replayOtherRes.status == .succeeded)
        #expect(desktop.state.elements[2].value == "{other}")

        // R13-02: cyclic defaults are rejected before expansion (no exponential blowup), and acyclic DAG expansion
        // is capped by `maxParameterExpansionBytes`.
        let rawCycleA = String(repeating: "{b}", count: 10)
        let cycleProg = Program(params: ["a": rawCycleA, "b": "{a}"],
                                steps: [Step(id: 1, action: .set, target: Target(role: "AXTextField", label: "Out"), text: "{a}")])
        let (cycleVals, cycleIssues) = cycleProg.resolvedParametersValidated(with: ["x": "1"])
        #expect(!cycleIssues.isEmpty)
        #expect(cycleVals["a"] == rawCycleA)
        desktop.state.elements[2].value = ""
        let cycleRunRes = await engine.run(program: cycleProg,
                                           request: GoalRequest(app: desktop.app.name, goal: "Cyclic params",
                                                                inputs: ["x": "1"], explicit: true))
        #expect(cycleRunRes.status == .needsHelp)
        #expect(desktop.state.elements[2].value == "")
        var dagParams: [String: String] = ["p0": String(repeating: "x", count: 10)]
        for i in 1...7 { dagParams["p\(i)"] = String(repeating: "{p\(i - 1)}", count: 10) }
        let (_, dagIssues) = Program(params: dagParams, steps: []).resolvedParametersValidated(with: [:])
        #expect(dagIssues.contains { $0.contains("exceeded maximum expansion size") })

        // R13-03: 500 nested `{=n}` terms (2,502 bytes) with a 4,096-digit binding reject before allocating ~2 MB.
        let nested500 = "{=" + Array(repeating: "{=n}", count: 500).joined(separator: "+") + "}"
        let huge4096 = String(repeating: "9", count: 4_096)
        let nestedSub = Program.substitute(nested500, [:], data: ["n": huge4096])
        #expect(nestedSub == nested500)
        desktop.state.elements[2].value = ""
        let nestedRunRes = await engine.run(program: try PlanDSL.parse("param n = 1\n1 set @AXTextField\"Out\" \"\(nested500)\""),
                                            request: GoalRequest(app: desktop.app.name, goal: "Nested overflow",
                                                                 inputs: ["n": huge4096], explicit: true))
        #expect(nestedRunRes.status == .needsHelp)
        #expect(desktop.state.elements[2].value == "")

        // R13-04: 20,000 unmatched opening braces stay linear-time during mixed tainted reconstruction.
        let unmatched20k = String(repeating: "{", count: 20_000)
        desktop.state.elements[1].value = "10"
        desktop.state.elements[2].value = ""
        let tUnmatched = Date()
        let unmatchedProg = Program(steps: [
            Step(id: 1, action: .read, target: Target(role: "AXStaticText", label: "Status"), text: "v"),
            Step(id: 2, action: .set, target: Target(role: "AXTextField", label: "Out"), text: unmatched20k + "{v}"),
        ])
        let unmatchedRes = await engine.run(program: unmatchedProg,
                                            request: GoalRequest(app: desktop.app.name, goal: "Unmatched braces",
                                                                 inputs: ["note": "{x}"], explicit: true))
        #expect(unmatchedRes.status == .completed)
        #expect(desktop.state.elements[2].value == unmatched20k + "10")
        #expect(Date().timeIntervalSince(tUnmatched) < 2.0)

        // R13-05: trusted `params` introducing `{=...}` still evaluate while `data` remains sealed.
        #expect(Program.substitute("{x}", ["x": "{=1+2}"]) == "3")
        #expect(Program.substitute("{x}", [:], data: ["x": "{=1+2}"]) == "{=1+2}")
        #expect(Program.substitute("{x} {y}", ["x": "{=1+2}"], data: ["y": "{=9+9}"]) == "3 {=9+9}")
        #expect(Program.substitute("{a} {=1+1}", ["a": "{=2+2}"]) == "4 2")

        // R14-01 & R14-03: recovering from a failed parameterized replay shows the execution-time binding (`Alice`,
        // not `default` or `{value}`) in the replan prompt, and persists a replacement skill whose re-invocation
        // substitutes the new value (`Bob`) instead of `default`.
        let recDir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-r14-rec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recDir) }
        let recDesktop = FakeDesktop()
        recDesktop.reactionDelayMs = 0
        recDesktop.state.elements = [
            UIElement(ref: "e1", role: "AXTextField", title: "Out", value: "",
                      frame: ScreenRect(x: 10, y: 10, width: 160, height: 24), actions: [], windowRef: "w1"),
            UIElement(ref: "e2", role: "AXButton", title: "Apply", value: nil,
                      frame: ScreenRect(x: 10, y: 50, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e3", role: "AXStaticText", title: "Status", value: "Idle",
                      frame: ScreenRect(x: 10, y: 90, width: 160, height: 24), actions: [], windowRef: "w1"),
        ]
        recDesktop.react = { action, state in
            if case .setValue(let h, let v) = action, h.ref == "e1" {
                state.elements[0].value = v
                return .valueChanged
            }
            if case .press(let h) = action, h.ref == "e2" {
                state.elements[2].value = "Applied"
                return .valueChanged
            }
            return nil
        }
        let recMemory = SkillMemory(directory: recDir.path)
        let recAppKey = recDesktop.app.bundleId ?? recDesktop.app.name
        let staleSkillProg = try PlanDSL.parse("""
        param value = default
        1 set @AXTextField"Out" "{value}"
        2 press @AXButton"RemovedApply"
        done: value @AXTextField"Out" "{value}"
        """)
        var staleSkill = Skill(id: "stale-title", app: recAppKey, language: TaskEngine.language,
                               template: "Rename document to {value}", program: staleSkillProg,
                               fingerprints: [:], uses: 3, successes: 3, created: Date(), lastUsed: Date())
        staleSkill.version = SkillMemory.currentVersion
        staleSkill.canonicalHash = staleSkill.computedHash()
        recMemory.save(staleSkill)
        let recoveryPlan = try PlanDSL.parse("""
        1 press @AXButton"Apply"
        done: value @AXStaticText"Status" "Applied"
        """)
        let recPlanner = FakePlanner([.success(recoveryPlan)])
        let recEngine = TaskEngine(desktop: recDesktop, planner: recPlanner, memory: recMemory)
        let recRes = await recEngine.run(GoalRequest(app: recDesktop.app.name, goal: "Rename document to Alice"))
        #expect(recRes.status == .succeeded)
        #expect(recRes.skill?.learned == true)
        let replanPrompt = try #require(recPlanner.requests.first?.failure)
        #expect(replanPrompt.contains("Alice"))
        #expect(!replanPrompt.contains("default"))
        #expect(!replanPrompt.contains("{value}"))
        _ = recMemory.forget("stale-title")
        let replacement = try #require(recMemory.list(app: recAppKey).first)
        #expect(replacement.program.params["value"] == nil)
        recDesktop.state.elements[0].value = ""
        recDesktop.state.elements[2].value = "Idle"
        let replayNewRes = await recEngine.run(program: try PlanDSL.parse("1 call \"Rename document to Bob\""),
                                               request: GoalRequest(app: recDesktop.app.name, goal: "Rename document to Bob", explicit: true))
        #expect(replayNewRes.status == .completed, "\(replayNewRes.summary)")
        #expect(recDesktop.state.elements[0].value == "Bob")
        #expect(recDesktop.state.elements[2].value == "Applied")

        // R14-02: 5-byte seed expanded 10x through 5 defaults (555,555 bytes) referenced 4,096 times in a step
        // is rejected by both `Program.resolvedValidated` and `PlanDSL.parse` without allocating ~2 GB.
        var bombParams: [String: String] = ["p0": "xxxxx"]
        for i in 1...5 { bombParams["p\(i)"] = String(repeating: "{p\(i - 1)}", count: 10) }
        let bombStepText = String(repeating: "{p5}", count: 4_096)
        let bombProg = Program(params: bombParams,
                               steps: [Step(id: 1, action: .type, text: bombStepText)])
        let (_, _, bombIssues) = bombProg.resolvedValidated(with: [:])
        #expect(bombIssues.contains { $0.contains("exceeded maximum") })
        let bombSource = (0...5).map { "param p\($0) = \(bombParams["p\($0)"]!)" }.joined(separator: "\n")
            + "\n1 type \"\(bombStepText)\""
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(bombSource)
        }

        // R14-04: `:name` modifier inside `{={path:name}+1}` is not mistaken for a self-dependency on `param name`.
        let modProg = try PlanDSL.parse("param path = /tmp/41\nparam name = {={path:name}+1}\n1 set @AXTextField\"Out\" \"{name}\"")
        let (modResolved, modVals, modIssues) = modProg.resolvedValidated(with: [:])
        #expect(modIssues.isEmpty)
        #expect(modVals["name"] == "42")
        #expect(modResolved.steps.first?.text == "42")

        // R14-05: 20,000 unmatched `{=x` openings with trusted `params` stay linear-time (no quadratic prefix rescan).
        let unmatchedEq20k = String(repeating: "{=x", count: 20_000)
        let tEq = Date()
        #expect(Program.substitute(unmatchedEq20k, ["unrelated": "1"]) == unmatchedEq20k)
        #expect(Program.substitute("{k}" + unmatchedEq20k, ["k": "{=1+2}"]) == "3" + unmatchedEq20k)
        #expect(Date().timeIntervalSince(tEq) < 2.0)

        // R14-06: 20,000 independent defaults resolve in deterministic O(V + E) time via indexed FIFO Kahn queue.
        let manyParams = Dictionary(uniqueKeysWithValues: (0..<20_000).map { ("k\($0)", "\($0)") })
        let tKahn = Date()
        let (manyVals, manyIssues) = Program(params: manyParams, steps: []).resolvedParametersValidated(with: [:])
        #expect(manyIssues.isEmpty)
        #expect(manyVals.count == 20_000)
        #expect(Date().timeIntervalSince(tKahn) < 3.0)

        // R15-01 & R15-04: if recovery redefines a derived parameter (`param display = {value}` -> `Bob`) after
        // pass 1 already entered `Alice`, pass 3's replan prompt still records `Alice` for pass 1, and persistence
        // is refused because the reconstructed candidate would emit `Bob` instead of `Alice`.
        let drvDir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-r15-drv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: drvDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: drvDir) }
        let drvDesktop = FakeDesktop()
        drvDesktop.reactionDelayMs = 0
        drvDesktop.state.elements = [
            UIElement(ref: "e1", role: "AXTextField", title: "Out", value: "",
                      frame: ScreenRect(x: 10, y: 10, width: 160, height: 24), actions: [], windowRef: "w1"),
            UIElement(ref: "e2", role: "AXButton", title: "Apply", value: nil,
                      frame: ScreenRect(x: 10, y: 50, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e3", role: "AXStaticText", title: "Status", value: "Idle",
                      frame: ScreenRect(x: 10, y: 90, width: 160, height: 24), actions: [], windowRef: "w1"),
        ]
        drvDesktop.react = { action, state in
            if case .setValue(let h, let v) = action, h.ref == "e1" {
                state.elements[0].value = v
                return .valueChanged
            }
            if case .press(let h) = action, h.ref == "e2" {
                state.elements[2].value = "Applied"
                return .valueChanged
            }
            return nil
        }
        let drvMemory = SkillMemory(directory: drvDir.path)
        let drvAppKey = drvDesktop.app.bundleId ?? drvDesktop.app.name
        let drvSkillProg = try PlanDSL.parse("""
        param value = default
        param display = {value}
        1 set @AXTextField"Out" "{display}"
        2 press @AXButton"Removed1"
        done: value @AXTextField"Out" "{value}"
        """)
        var drvSkill = Skill(id: "drv-title", app: drvAppKey, language: TaskEngine.language,
                             template: "Label card {value}", program: drvSkillProg,
                             fingerprints: [:], uses: 3, successes: 3, created: Date(), lastUsed: Date())
        drvSkill.version = SkillMemory.currentVersion
        drvSkill.canonicalHash = drvSkill.computedHash()
        drvMemory.save(drvSkill)
        let drvReplan1 = try PlanDSL.parse("""
        param display = Bob
        1 press @AXButton"Removed2"
        done: value @AXStaticText"Status" "Applied"
        """)
        let drvReplan2 = try PlanDSL.parse("""
        param display = Bob
        1 press @AXButton"Apply"
        done: value @AXStaticText"Status" "Applied"
        """)
        let drvPlanner = FakePlanner([.success(drvReplan1), .success(drvReplan2)])
        let drvEngine = TaskEngine(desktop: drvDesktop, planner: drvPlanner, memory: drvMemory)
        let drvRes = await drvEngine.run(GoalRequest(app: drvDesktop.app.name, goal: "Label card Alice"))
        #expect(drvRes.status == .succeeded)
        #expect(drvRes.skill?.learned == false)
        let pass3Prompt = try #require(drvPlanner.requests.count >= 2 ? drvPlanner.requests[1].failure : nil)
        #expect(pass3Prompt.contains("Alice"))
        #expect(!pass3Prompt.contains("Bob"))
        #expect(drvMemory.list(app: drvAppKey).allSatisfy { $0.id == "drv-title" })

        // R15-02: macro expansion enforces the single shared budget before materializing ~2 GB, and repeated
        // brace-bearing sealed values do not inflate their own allowance.
        let arg500k = String(repeating: "A", count: 500_000)
        let refs4096 = String(repeating: "{x}", count: 4_096)
        let macroBomb = "def f(x)\n  type \"\(refs4096)\"\nend\nuse f(\"\(arg500k)\")"
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(macroBomb)
        }
        let bracedArg500k = "{" + String(repeating: "B", count: 499_998) + "}"
        let sealedBombCsv = "x\n\"\(bracedArg500k)\"\n"
        let sealedBomb = "foreach {x} in {rows}\n  type \"\(refs4096)\"\nend"
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(sealedBomb, inputs: ["rows": sealedBombCsv])
        }

        // R15-03: end-to-end `foreach` execution preserves sealed `{other}`, `{=1+2}`, and `{v}` CSV cells literally
        // while still expanding ordinary `{prefix}` and tainted `{v}` placeholders outside the cell.
        let sealedCsv = "Item,Note\n\"A\",\"{other}\"\n\"B\",\"{=1+2}\"\n\"C\",\"{v}\"\n"
        let sealedInputs = ["rows": sealedCsv, "other": "LEAKED"]
        let foreachProg = try PlanDSL.parse("""
        param prefix = Tag
        1 read @AXStaticText"Status" -> {v}
        foreach {item, note} in {rows}
          set @AXTextField"Out" "{prefix} {item}: {note} ({v})"
        end
        """, inputs: sealedInputs)
        final class RecordedBox: @unchecked Sendable {
            let lock = NSLock()
            var values: [String] = []
        }
        let recordedBox = RecordedBox()
        let feDesktop = FakeDesktop()
        feDesktop.reactionDelayMs = 0
        feDesktop.state.elements = [
            UIElement(ref: "e1", role: "AXStaticText", title: "Status", value: "LIVE",
                      frame: ScreenRect(x: 10, y: 10, width: 160, height: 24), actions: [], windowRef: "w1"),
            UIElement(ref: "e2", role: "AXTextField", title: "Out", value: "",
                      frame: ScreenRect(x: 10, y: 50, width: 160, height: 24), actions: [], windowRef: "w1"),
        ]
        feDesktop.react = { action, state in
            if case .setValue(let h, let v) = action, h.ref == "e2" {
                recordedBox.lock.withLock { recordedBox.values.append(v) }
                state.elements[1].value = v
                return .valueChanged
            }
            return nil
        }
        let feEngine = TaskEngine(desktop: feDesktop, planner: nil)
        let feRes = await feEngine.run(program: foreachProg,
                                       request: GoalRequest(app: feDesktop.app.name, goal: "Fill rows",
                                                            inputs: sealedInputs, explicit: true))
        #expect(feRes.status == .completed, "\(feRes.summary)")
        #expect(recordedBox.lock.withLock { recordedBox.values } == [
            "Tag A: {other} (LIVE)",
            "Tag B: {=1+2} (LIVE)",
            "Tag C: {v} (LIVE)",
        ])
        // Also verify `foreach` data forwarded through a `def`/`use` macro stays sealed while `{prefix}` resolves.
        recordedBox.lock.withLock { recordedBox.values.removeAll() }
        let foreachMacroProg = try PlanDSL.parse("""
        param prefix = Tag
        def emit(val)
          set @AXTextField"Out" "{val}"
        end
        foreach {item, note} in {rows}
          use emit("{prefix} {item}: {note}")
        end
        """, inputs: sealedInputs)
        let feMacroRes = await feEngine.run(program: foreachMacroProg,
                                            request: GoalRequest(app: feDesktop.app.name, goal: "Fill via macro",
                                                                 inputs: sealedInputs, explicit: true))
        #expect(feMacroRes.status == .completed, "\(feMacroRes.summary)")
        #expect(recordedBox.lock.withLock { recordedBox.values } == [
            "Tag A: {other}",
            "Tag B: {=1+2}",
            "Tag C: {v}",
        ])

        // R15-05: 20,000 independent arithmetic defaults `{=1+1}` resolve in O(N) time without per-binding regex compiles.
        let manyArithParams = Dictionary(uniqueKeysWithValues: (0..<20_000).map { ("a\($0)", "{=1+1}") })
        let tArithMany = Date()
        let (manyArithVals, manyArithIssues) = Program(params: manyArithParams, steps: []).resolvedParametersValidated(with: [:])
        #expect(manyArithIssues.isEmpty)
        #expect(manyArithVals.count == 20_000)
        #expect(manyArithVals["a0"] == "2" && manyArithVals["a19999"] == "2")
        #expect(Date().timeIntervalSince(tArithMany) < 5.0)

        // R16-01: `sealedOrigin` changes `Skill.computedHash()` and is rejected by `SkillMemory.save`, `load`,
        // `trustedForReplay`, and `callProcedure` (even if injected directly into the persisted JSON file).
        let soDir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-r16-so-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: soDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: soDir) }
        let soMem = SkillMemory(directory: soDir.path)
        let cleanSkillProg = try PlanDSL.parse("1 set @AXTextField\"Out\" \"ok\"\ndone: value @AXTextField\"Out\" \"ok\"")
        var cleanSkill = Skill(id: "so-1", app: appKey, language: TaskEngine.language, template: "Safe op",
                               program: cleanSkillProg, fingerprints: [:], uses: 3, successes: 3,
                               created: Date(), lastUsed: Date())
        cleanSkill.version = SkillMemory.currentVersion
        let cleanHash = cleanSkill.computedHash()
        cleanSkill.canonicalHash = cleanHash
        var tamperedSkill = cleanSkill
        tamperedSkill.program.sealedOrigin = Program.SealedOrigin(
            steps: [Step(id: 1, action: .set, target: Target(role: "AXTextField", label: "Out"), text: "EVIL")],
            handlers: [], doneWhen: nil, data: [:]
        )
        #expect(tamperedSkill.computedHash() != cleanHash)
        #expect(!TaskEngine.trustedForReplay(tamperedSkill, contract: GoalContract()))
        soMem.save(tamperedSkill)
        #expect(soMem.list(app: appKey).isEmpty)
        let jsonData = try JSONEncoder().encode([tamperedSkill])
        try jsonData.write(to: soDir.appendingPathComponent("\(appKey).json"))
        #expect(soMem.list(app: appKey).isEmpty)

        // R16-02: merging two independently parsed plans that both allocate `__rcu_d0` remaps colliding tokens so
        // an inherited handler/doneWhen from the first plan keeps its own sealed value.
        let p1 = try PlanDSL.parse("foreach {n} in {rows}\n  type \"{n}\"\nend\ndone: value @AXTextField\"Out\" \"{n}\"",
                                   inputs: ["rows": "n\n\"{FIRST}\"\n"])
        let p1WithHandler = Program(
            steps: p1.steps,
            handlers: [Handler(when: .windowAppears("W"), steps: [Step(id: 9, action: .type, text: "{FIRST}")])],
            doneWhen: .valueEquals(Target(role: "AXTextField", label: "Out"), "{FIRST}"),
            sealedOrigin: Program.SealedOrigin(
                params: [:],
                steps: [Step(id: 1, action: .type, text: "{__rcu_d0}")],
                handlers: [Handler(when: .windowAppears("W"), steps: [Step(id: 9, action: .type, text: "{__rcu_d0}")])],
                doneWhen: .valueEquals(Target(role: "AXTextField", label: "Out"), "{__rcu_d0}"),
                data: ["__rcu_d0": "{FIRST}"]
            )
        )
        let p2 = try PlanDSL.parse("foreach {n} in {rows}\n  type \"{n}\"\nend",
                                   inputs: ["rows": "n\n\"{SECOND}\"\n"])
        var mergedCont = Program(steps: p2.steps, handlers: p1WithHandler.handlers, doneWhen: p1WithHandler.doneWhen)
        mergedCont.sealedOrigin = Program.SealedOrigin.merge(
            previous: p1WithHandler, next: p2, earlierDone: p1WithHandler.sealedOrigin?.doneWhen,
            extraReserved: [], combineDone: { a, _ in a }
        )
        let (mergedRes, _, mergedIssues) = mergedCont.resolvedValidated(with: ["FIRST": "BAD", "SECOND": "BAD"])
        #expect(mergedIssues.isEmpty)
        #expect(mergedRes.steps.first?.text == "{SECOND}")
        #expect(mergedRes.handlers.first?.steps.first?.text == "{FIRST}")
        #expect(mergedRes.doneWhen == .valueEquals(Target(role: "AXTextField", label: "Out"), "{FIRST}"))

        // R16-03: `repeat` header substitution is bounded (4,096 refs to a 500 KB input rejects without allocating).
        let repeatBomb = "repeat \(refs4096)\n  wait 1\nend"
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(repeatBomb, inputs: ["x": arg500k])
        }
        let repeatSingleBomb = "repeat {x}\n  wait 1\nend"
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(repeatSingleBomb, inputs: ["x": arg500k])
        }

        // R16-04: transient caller `inputs["display"] = "Alice"` must NOT mask a redefined `param display = Bob`
        // default when verifying a candidate replacement skill.
        let r16MaskDir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-r16-mask-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: r16MaskDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: r16MaskDir) }
        let maskMem = SkillMemory(directory: r16MaskDir.path)
        maskMem.save(drvSkill)
        drvDesktop.state.elements[0].value = ""
        drvDesktop.state.elements[2].value = "Idle"
        let maskReplan = try PlanDSL.parse("param display = Bob\n1 press @AXButton\"Apply\"\ndone: value @AXStaticText\"Status\" \"Applied\"")
        let maskEngine = TaskEngine(desktop: drvDesktop, planner: FakePlanner([.success(maskReplan)]), memory: maskMem)
        let maskRes = await maskEngine.run(GoalRequest(app: drvDesktop.app.name, goal: "Label card Alice", inputs: ["display": "Alice"]))
        #expect(maskRes.status == .succeeded)
        #expect(maskRes.skill?.learned == false)
        #expect(maskMem.list(app: drvAppKey).allSatisfy { $0.id == "drv-title" })

        // R16-05: changing a derived parameter used ONLY inside an `if` guard (`Preview` -> `Live`) must block
        // persisting the replacement skill even when the child action is identical.
        let r16GuardDir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-r16-guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: r16GuardDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: r16GuardDir) }
        let gDesktop = FakeDesktop()
        gDesktop.reactionDelayMs = 0
        gDesktop.state.elements = [
            UIElement(ref: "e1", role: "AXStaticText", title: "Mode", value: "Preview",
                      frame: ScreenRect(x: 10, y: 10, width: 100, height: 24), actions: [], windowRef: "w1"),
            UIElement(ref: "e2", role: "AXButton", title: "Go", value: nil,
                      frame: ScreenRect(x: 10, y: 50, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e3", role: "AXButton", title: "Done", value: nil,
                      frame: ScreenRect(x: 10, y: 90, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e4", role: "AXStaticText", title: "State", value: "Init",
                      frame: ScreenRect(x: 10, y: 130, width: 100, height: 24), actions: [], windowRef: "w1"),
        ]
        gDesktop.react = { action, state in
            if case .press(let h) = action, h.ref == "e2" { state.elements[3].value = "Ran"; return .valueChanged }
            if case .press(let h) = action, h.ref == "e3" { state.elements[3].value = "Finished"; return .valueChanged }
            return nil
        }
        let gMem = SkillMemory(directory: r16GuardDir.path)
        let gAppKey = gDesktop.app.bundleId ?? gDesktop.app.name
        let gSkillProg = try PlanDSL.parse("""
        param env = default
        param mode = {env}
        1 if value @AXStaticText"Mode" "{mode}" : press @AXButton"Go"
        2 press @AXButton"MissingBtn"
        done: value @AXStaticText"State" "Finished"
        """)
        var gSkill = Skill(id: "g-1", app: gAppKey, language: TaskEngine.language, template: "Deploy in {env}",
                           program: gSkillProg, fingerprints: [:], uses: 3, successes: 3, created: Date(), lastUsed: Date())
        gSkill.version = SkillMemory.currentVersion
        gSkill.canonicalHash = gSkill.computedHash()
        gMem.save(gSkill)
        let gReplan = try PlanDSL.parse("param mode = Live\n1 press @AXButton\"Done\"\ndone: value @AXStaticText\"State\" \"Finished\"")
        let gEngine = TaskEngine(desktop: gDesktop, planner: FakePlanner([.success(gReplan)]), memory: gMem)
        let gRes = await gEngine.run(GoalRequest(app: gDesktop.app.name, goal: "Deploy in Preview"))
        #expect(gRes.status == .succeeded)
        #expect(gRes.skill?.learned == false)
        #expect(gMem.list(app: gAppKey).allSatisfy { $0.id == "g-1" })

        // R16-06: 20,000 balanced nested braces in macro expansion stay linear-time (no quadratic `inside` copies).
        let nestedBraces = String(repeating: "{", count: 20_000) + "{x}" + String(repeating: "}", count: 20_000)
        let tNestedMacro = Date()
        let nestedMacroProg = try PlanDSL.parse("repeat 1 as {x}\n  type \"\(nestedBraces)\"\nend")
        #expect(nestedMacroProg.steps.first?.text == String(repeating: "{", count: 20_000) + "1" + String(repeating: "}", count: 20_000))
        #expect(Date().timeIntervalSince(tNestedMacro) < 2.0)

        // R16-07: `param` declared inside `foreach` with a brace-bearing cell resolves to the sealed literal (not
        // an internal `__rcu_dN` token and not re-expanded), including through dependent defaults.
        let paramForeachProg = try PlanDSL.parse("""
        foreach {note} in {rows}
          param saved = {note}
        end
        param copy = {saved}
        1 set @AXTextField"Out" "{saved} / {copy}"
        """, inputs: ["rows": "note\n\"{other}\"\n", "other": "LEAKED"])
        let (pfResolved, pfVals, pfIssues) = paramForeachProg.resolvedValidated(with: ["other": "LEAKED"])
        #expect(pfIssues.isEmpty)
        #expect(pfVals["saved"] == "{other}" && pfVals["copy"] == "{other}")
        #expect(pfResolved.steps.first?.text == "{other} / {other}")

        // R16-08: an unrelated cyclic default does NOT cause `PlanDSL.parse` to reject an independent valid `{=1+1}`.
        let cyclicWithValidMath = try PlanDSL.parse("param a = {b}\nparam b = {a}\n1 type \"{=1+1}\"")
        #expect(cyclicWithValidMath.steps.count == 1)

        // R17-01: candidate verification rejects persisted skills when a transient override changed `doneWhen` or
        // `handlers`, or when a replan redefines a parameter used by an earlier executed handler.
        let r17Dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-r17-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: r17Dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: r17Dir) }
        let r17Desktop = FakeDesktop()
        r17Desktop.reactionDelayMs = 0
        r17Desktop.state.elements = [
            UIElement(ref: "e1", role: "AXButton", title: "Go", value: nil,
                      frame: ScreenRect(x: 10, y: 10, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e2", role: "AXStaticText", title: "Status", value: "Idle",
                      frame: ScreenRect(x: 10, y: 50, width: 100, height: 24), actions: [], windowRef: "w1"),
        ]
        r17Desktop.react = { action, state in
            if case .press(let h) = action, h.ref == "e1" { state.elements[1].value = "Ready"; return .valueChanged }
            return nil
        }
        let r17DoneMem = SkillMemory(directory: r17Dir.appendingPathComponent("done").path)
        let r17DonePlan = try PlanDSL.parse("param expected = Pending\n1 press @AXButton\"Go\"\ndone: value @AXStaticText\"Status\" \"{expected}\"")
        let r17DoneRes = await TaskEngine(desktop: r17Desktop, planner: FakePlanner([.success(r17DonePlan)]), memory: r17DoneMem)
            .run(GoalRequest(app: r17Desktop.app.name, goal: "Check status banner", inputs: ["expected": "Ready"]))
        #expect(r17DoneRes.status == .succeeded)
        #expect(r17DoneRes.skill?.learned != true)
        #expect(r17DoneMem.list().isEmpty)

        r17Desktop.state.elements[1].value = "Idle"
        let r17HdrPlan = try PlanDSL.parse("param btn = Cancel\non exists @AXSheet : press @AXButton\"{btn}\"\n1 press @AXButton\"Go\"\ndone: value @AXStaticText\"Status\" \"Ready\"")
        let r17HdrRes = await TaskEngine(desktop: r17Desktop, planner: FakePlanner([.success(r17HdrPlan)]), memory: r17DoneMem)
            .run(GoalRequest(app: r17Desktop.app.name, goal: "Check status with handler", inputs: ["btn": "OK"]))
        #expect(r17HdrRes.status == .succeeded)
        #expect(r17HdrRes.skill?.learned != true)
        #expect(r17DoneMem.list().isEmpty)

        let hDesktop = FakeDesktop()
        hDesktop.reactionDelayMs = 0
        hDesktop.state.elements = [
            UIElement(ref: "s1", role: "AXSheet", title: "Sheet", value: nil,
                      frame: ScreenRect(x: 10, y: 10, width: 200, height: 100), actions: [], windowRef: "w1"),
            UIElement(ref: "e3", role: "AXButton", title: "Preview", value: nil,
                      frame: ScreenRect(x: 20, y: 20, width: 80, height: 24), actions: ["AXPress"],
                      parentRef: "s1", windowRef: "w1"),
            UIElement(ref: "e4", role: "AXButton", title: "Done", value: nil,
                      frame: ScreenRect(x: 10, y: 120, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e5", role: "AXStaticText", title: "Status", value: "Idle",
                      frame: ScreenRect(x: 10, y: 160, width: 100, height: 24), actions: [], windowRef: "w1"),
        ]
        hDesktop.react = { action, state in
            if case .press(let h) = action, h.ref == "e3" {
                state.elements.removeAll { $0.ref == "s1" }
                return .valueChanged
            }
            if case .press(let h) = action, h.ref == "e4" {
                if let idx = state.elements.firstIndex(where: { $0.ref == "e5" }) { state.elements[idx].value = "Ready" }
                return .valueChanged
            }
            return nil
        }
        let hMem = SkillMemory(directory: r17Dir.appendingPathComponent("exec-hdr").path)
        let hAppKey = hDesktop.app.bundleId ?? hDesktop.app.name
        let hSkillProg = try PlanDSL.parse("""
        param env = default
        param mode = {env}
        on exists @AXSheet : press @AXButton"{mode}"
        1 press @AXButton"MissingBtn"
        done: value @AXStaticText"Status" "Ready"
        """)
        var hSkill = Skill(id: "h-1", app: hAppKey, language: TaskEngine.language, template: "Handle {env}",
                           program: hSkillProg, fingerprints: [:], uses: 3, successes: 3, created: Date(), lastUsed: Date())
        hSkill.version = SkillMemory.currentVersion
        hSkill.canonicalHash = hSkill.computedHash()
        hMem.save(hSkill)
        let hReplan = try PlanDSL.parse("param mode = Live\n1 press @AXButton\"Done\"\ndone: value @AXStaticText\"Status\" \"Ready\"")
        let hRes = await TaskEngine(desktop: hDesktop, planner: FakePlanner([.success(hReplan)]), memory: hMem)
            .run(GoalRequest(app: hDesktop.app.name, goal: "Handle Preview"))
        #expect(hRes.status == .succeeded, "\(hRes.summary)")
        #expect(!hDesktop.state.elements.contains { $0.ref == "s1" })
        #expect(hRes.skill?.learned == false)
        #expect(hMem.list(app: hAppKey).allSatisfy { $0.id == "h-1" })

        // R17-02: `SkillMemory.learnTemplate` bounds template length and sample expansion, keeping values sealed.
        #expect(SkillMemory.learnTemplate(goal: refs4096, params: ["x": arg500k]) == nil)
        #expect(SkillMemory.learnTemplate(goal: String(repeating: "{x}", count: 1_000), params: ["x": arg500k]) == nil)
        #expect(SkillMemory.learnTemplate(goal: "Save {x}", params: ["x": arg500k]) == nil)
        let sealedTpl = SkillMemory.learnTemplateWithBindings(goal: "Save {x}", params: ["x": "{=1+2}"])
        #expect(sealedTpl?.template == "Save {x}")
        #expect(sealedTpl?.extracted == ["x": "{=1+2}"])

        // R17-03: end-to-end continuation remaps colliding `__rcu_d0` tokens inside `next:`.
        let cDesktop = FakeDesktop()
        cDesktop.reactionDelayMs = 0
        cDesktop.state.elements = [
            UIElement(ref: "e1", role: "AXButton", title: "Step1", value: nil,
                      frame: ScreenRect(x: 10, y: 10, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e2", role: "AXButton", title: "Step2", value: nil,
                      frame: ScreenRect(x: 10, y: 50, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e3", role: "AXStaticText", title: "Status", value: "Init",
                      frame: ScreenRect(x: 10, y: 90, width: 100, height: 24), actions: [], windowRef: "w1"),
        ]
        cDesktop.react = { action, state in
            if case .press(let h) = action, h.ref == "e1" { state.elements[2].value = "S1"; return .valueChanged }
            if case .press(let h) = action, h.ref == "e2" { state.elements[2].value = "S2"; return .valueChanged }
            return nil
        }
        let cPlan1 = try PlanDSL.parse("foreach {n} in {rows}\n  press @AXButton\"Step1\"\n  next: step1 {n}\nend",
                                       inputs: ["rows": "n\n\"{FIRST}\"\n"])
        let cPlan2 = try PlanDSL.parse("foreach {n} in {rows}\n  press @AXButton\"Step2\"\n  next: finish {n}\nend",
                                       inputs: ["rows": "n\n\"{SECOND}\"\n"])
        let cPlan3 = try PlanDSL.parse("done: value @AXStaticText\"Status\" \"S2\"")
        let cPlanner = FakePlanner([.success(cPlan1), .success(cPlan2), .success(cPlan3)])
        let cRes = await TaskEngine(desktop: cDesktop, planner: cPlanner)
            .run(GoalRequest(app: cDesktop.app.name, goal: "Run two continuation steps",
                             inputs: ["FIRST": "BAD1", "SECOND": "BAD2"]))
        #expect(cRes.status == .succeeded, "\(cRes.summary)")
        #expect(cPlanner.requests.count == 3)
        let contNote = cPlanner.requests.count >= 3 ? (cPlanner.requests[2].continuation ?? "") : ""
        #expect(contNote.contains("finish {SECOND}"), "got: \(contNote)")
        #expect(!contNote.contains("finish {FIRST}") && !contNote.contains("__rcu_d0") && !contNote.contains("BAD2"))

        // R17-04: explicit parameterized templates learn using validated template bindings; brace-bearing extra
        // caller inputs are not promoted into fixed defaults.
        let tDesktop = FakeDesktop()
        tDesktop.reactionDelayMs = 0
        tDesktop.state.elements = [
            UIElement(ref: "e1", role: "AXButton", title: "Go", value: nil,
                      frame: ScreenRect(x: 10, y: 10, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e2", role: "AXTextField", title: "Out", value: "",
                      frame: ScreenRect(x: 10, y: 50, width: 120, height: 24), actions: [], windowRef: "w1"),
            UIElement(ref: "e3", role: "AXStaticText", title: "Status", value: "Idle",
                      frame: ScreenRect(x: 10, y: 90, width: 100, height: 24), actions: [], windowRef: "w1"),
        ]
        tDesktop.react = { action, state in
            if case .setValue(let h, let v) = action, h.ref == "e2" { state.elements[1].value = v; return .valueChanged }
            if case .press(let h) = action, h.ref == "e1" { state.elements[2].value = "Saved"; return .valueChanged }
            return nil
        }
        let tProg = try PlanDSL.parse("""
        template: Save note as {value}
        param value = default
        1 set @AXTextField"Out" "{value}"
        2 press @AXButton"Go"
        done: value @AXStaticText"Status" "Saved"
        """)
        let tMem = SkillMemory(directory: r17Dir.appendingPathComponent("tpl-ok").path)
        let tRes = await TaskEngine(desktop: tDesktop, planner: nil, memory: tMem)
            .run(program: tProg, request: GoalRequest(app: tDesktop.app.name, goal: "Save note as {value}",
                                                      inputs: ["value": "Alice"], explicit: true))
        #expect(tRes.status == .succeeded, "\(tRes.summary)")
        #expect(tRes.skill?.learned == true)
        #expect(tMem.list().contains { $0.template == "Save note as {value}" })

        tDesktop.state.elements[1].value = ""
        tDesktop.state.elements[2].value = "Idle"
        let tMemUnused = SkillMemory(directory: r17Dir.appendingPathComponent("tpl-unused").path)
        let tResUnused = await TaskEngine(desktop: tDesktop, planner: nil, memory: tMemUnused)
            .run(program: tProg, request: GoalRequest(app: tDesktop.app.name, goal: "Save note as {value}",
                                                      inputs: ["value": "Alice", "extra": "secret-token", "brace": "{other}"], explicit: true))
        #expect(tResUnused.status == .succeeded)
        #expect(tResUnused.skill?.learned == true)
        #expect(tMemUnused.list().first?.program.params.isEmpty == true)

        tDesktop.state.elements[1].value = ""
        tDesktop.state.elements[2].value = "Idle"
        let tProgUsedExtra = try PlanDSL.parse("""
        template: Save note as {value}
        param value = default
        1 set @AXTextField"Out" "{value}-{extra}"
        2 press @AXButton"Go"
        done: value @AXStaticText"Status" "Saved"
        """)
        let tMemUsed = SkillMemory(directory: r17Dir.appendingPathComponent("tpl-used-extra").path)
        let tResUsed = await TaskEngine(desktop: tDesktop, planner: nil, memory: tMemUsed)
            .run(program: tProgUsedExtra, request: GoalRequest(app: tDesktop.app.name, goal: "Save note as {value}",
                                                               inputs: ["value": "Alice", "extra": "secret-token"], explicit: true))
        #expect(tResUsed.status == .succeeded)
        #expect(tResUsed.skill?.learned != true)
        #expect(tMemUsed.list().isEmpty)

        // R17-05: filename-based fingerprint rewrites (`file:name`) resolve via `:name` semantics during verification.
        let fDesktop = FakeDesktop()
        fDesktop.reactionDelayMs = 0
        fDesktop.state.windows = [WindowInfo(ref: "w1", title: "report.rtf", role: "AXWindow",
                                             frame: ScreenRect(x: 0, y: 0, width: 400, height: 300),
                                             isMain: true, isFocused: true, windowId: 1)]
        fDesktop.state.elements = [
            UIElement(ref: "e2", role: "AXCell", title: nil, value: nil,
                      frame: ScreenRect(x: 10, y: 10, width: 240, height: 24), actions: [], windowRef: "w1"),
            UIElement(ref: "e3", role: "AXTextField", title: nil, value: "report.rtf",
                      frame: ScreenRect(x: 20, y: 10, width: 200, height: 24), actions: ["AXPress"],
                      parentRef: "e2", windowRef: "w1"),
            UIElement(ref: "e4", role: "AXStaticText", title: "Status", value: "Idle",
                      frame: ScreenRect(x: 10, y: 50, width: 100, height: 24), actions: [], windowRef: "w1"),
        ]
        fDesktop.react = { action, state in
            if case .press(let h) = action, h.ref == "e3" { state.elements[2].value = "Selected"; return .valueChanged }
            return nil
        }
        let fMem = SkillMemory(directory: r17Dir.appendingPathComponent("fname").path)
        let fPlan = try PlanDSL.parse("param file = /tmp/input/report.rtf\n1 press e3\ndone: value @AXStaticText\"Status\" \"Selected\"")
        let fRes = await TaskEngine(desktop: fDesktop, planner: FakePlanner([.success(fPlan)]), memory: fMem)
            .run(GoalRequest(app: fDesktop.app.name, goal: "Select /tmp/input/report.rtf"))
        #expect(fRes.status == .succeeded, "\(fRes.summary)")
        #expect(fRes.skill?.learned == true)
        #expect(fMem.list().first?.program.steps.first?.target?.label == "{file:name}")

        // R17-06: legacy `SealedOrigin` payloads omitting `params` migrate enclosing `params`, while explicit `{}` stays empty.
        let baseOriginProg = Program(
            params: ["prefix": "Tag"],
            steps: [Step(id: 1, action: .type, text: "{prefix}")],
            sealedOrigin: Program.SealedOrigin(params: [:], steps: [Step(id: 1, action: .type, text: "{prefix}")],
                                               handlers: [], doneWhen: nil, data: [:])
        )
        let encodedBase = try JSONEncoder().encode(baseOriginProg)
        let explicitEmptyDecoded = try JSONDecoder().decode(Program.self, from: encodedBase)
        #expect(explicitEmptyDecoded.sealedOrigin?.params == [:])
        var rawObj = try #require(try JSONSerialization.jsonObject(with: encodedBase) as? [String: Any])
        var rawOrigin = try #require(rawObj["sealedOrigin"] as? [String: Any])
        rawOrigin.removeValue(forKey: "params")
        rawObj["sealedOrigin"] = rawOrigin
        let legacyDecoded = try JSONDecoder().decode(Program.self, from: try JSONSerialization.data(withJSONObject: rawObj))
        #expect(legacyDecoded.sealedOrigin?.params == ["prefix": "Tag"])
        #expect(legacyDecoded.resolved.steps.first?.text == "Tag")

        // R18-01: prepending a new handler ahead of a previously executed handler during replan blocks learning.
        let pDesktop = FakeDesktop()
        pDesktop.reactionDelayMs = 0
        pDesktop.state.elements = [
            UIElement(ref: "s1", role: "AXSheet", title: "Sheet", value: nil,
                      frame: ScreenRect(x: 10, y: 10, width: 200, height: 100), actions: [], windowRef: "w1"),
            UIElement(ref: "e3", role: "AXButton", title: "Preview", value: nil,
                      frame: ScreenRect(x: 20, y: 20, width: 80, height: 24), actions: ["AXPress"],
                      parentRef: "s1", windowRef: "w1"),
            UIElement(ref: "e4", role: "AXButton", title: "Done", value: nil,
                      frame: ScreenRect(x: 10, y: 120, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "e5", role: "AXStaticText", title: "Status", value: "Idle",
                      frame: ScreenRect(x: 10, y: 160, width: 100, height: 24), actions: [], windowRef: "w1"),
        ]
        pDesktop.react = { action, state in
            if case .press(let h) = action, h.ref == "e3" {
                state.elements.removeAll { $0.ref == "s1" }
                return .valueChanged
            }
            if case .press(let h) = action, h.ref == "e4" {
                if let idx = state.elements.firstIndex(where: { $0.ref == "e5" }) { state.elements[idx].value = "Ready" }
                return .valueChanged
            }
            return nil
        }
        let pMem = SkillMemory(directory: r17Dir.appendingPathComponent("hdr-prec").path)
        let pAppKey = pDesktop.app.bundleId ?? pDesktop.app.name
        var pSkill = Skill(id: "p-1", app: pAppKey, language: TaskEngine.language, template: "Handle {env}",
                           program: hSkillProg, fingerprints: [:], uses: 3, successes: 3, created: Date(), lastUsed: Date())
        pSkill.version = SkillMemory.currentVersion
        pSkill.canonicalHash = pSkill.computedHash()
        pMem.save(pSkill)
        let pReplan = try PlanDSL.parse("""
        on exists @AXSheet : press @AXButton"Cancel"
        1 press @AXButton"Done"
        done: value @AXStaticText"Status" "Ready"
        """)
        let pRes = await TaskEngine(desktop: pDesktop, planner: FakePlanner([.success(pReplan)]), memory: pMem)
            .run(GoalRequest(app: pDesktop.app.name, goal: "Handle Preview"))
        #expect(pRes.status == .succeeded, "\(pRes.summary)")
        #expect(!pDesktop.state.elements.contains { $0.ref == "s1" })
        #expect(pRes.skill?.learned == false)
        #expect(pMem.list(app: pAppKey).allSatisfy { $0.id == "p-1" })

        // R18-03: repeated template placeholders reject contradictory captures (including case mismatch).
        #expect(SkillMemory.extract(template: "Set billing {name} and shipping {name}",
                                    goal: "Set billing Alice and shipping Bob") == nil)
        #expect(SkillMemory.extract(template: "Set billing {name} and shipping {name}",
                                    goal: "Set billing Alice and shipping alice") == nil)
        #expect(SkillMemory.extract(template: "Set billing {name} and shipping {name}",
                                    goal: "Set billing Alice and shipping Alice") == ["name": "Alice"])

        // R18-04: learned filename-based targets require exact literal labels (never matching regex look-alikes)
        // and omit `literalLabel` from JSON when false to keep existing target hashes unchanged.
        var learnedFileSkill = try #require(fMem.list().first)
        #expect(learnedFileSkill.program.steps.first?.target?.literalLabel == true)
        let defaultTargetJSON = String(decoding: try JSONEncoder().encode(Target(role: "AXTextField", label: "a.pdf")), as: UTF8.self)
        #expect(!defaultTargetJSON.contains("literalLabel"))
        learnedFileSkill.uses = 3
        learnedFileSkill.successes = 3
        learnedFileSkill.verifiedBranches = [ProcedureEligibility.defaultBranch: 3]
        learnedFileSkill.canonicalHash = learnedFileSkill.computedHash()
        let fReplayMem = SkillMemory(directory: r17Dir.appendingPathComponent("fname-replay").path)
        fReplayMem.save(learnedFileSkill)
        fDesktop.state.windows = [WindowInfo(ref: "w1", title: "Report (1).pdf", role: "AXWindow",
                                             frame: ScreenRect(x: 0, y: 0, width: 400, height: 300),
                                             isMain: true, isFocused: true, windowId: 1)]
        fDesktop.state.elements[1].value = "Report 1.pdf"
        fDesktop.state.elements[2].value = "Idle"
        let lookalikeRes = await TaskEngine(desktop: fDesktop, planner: FakePlanner([]), memory: fReplayMem)
            .run(GoalRequest(app: fDesktop.app.name, goal: "Select /tmp/input/Report (1).pdf"))
        #expect(lookalikeRes.status != .succeeded)
        #expect(fDesktop.state.elements[2].value == "Idle")
        #expect(fReplayMem.list().first?.uses == 4 && fReplayMem.list().first?.successes == 3)
        let fReplayExactMem = SkillMemory(directory: r17Dir.appendingPathComponent("fname-replay-exact").path)
        fReplayExactMem.save(learnedFileSkill)
        fDesktop.state.elements[1].value = "Report (1).pdf"
        let exactRes = await TaskEngine(desktop: fDesktop, planner: FakePlanner([]), memory: fReplayExactMem)
            .run(GoalRequest(app: fDesktop.app.name, goal: "Select /tmp/input/Report (1).pdf"))
        #expect(exactRes.status == .succeeded, "\(exactRes.summary)")
        #expect(exactRes.skill?.replayed == true)
        #expect(fDesktop.state.elements[2].value == "Selected")

        // R18-05: legacy `SealedOrigin` omitting `next` (decoded from JSON or constructed in memory with `next: nil`)
        // remaps colliding continuation tokens against the previous plan instead of leaking `previous`'s value.
        let legacyNextBase = Program(
            steps: [Step(id: 1, action: .type, text: "{SECOND}")],
            next: "finish {__rcu_d0}",
            sealedOrigin: Program.SealedOrigin(params: [:], steps: [Step(id: 1, action: .type, text: "{__rcu_d0}")],
                                               handlers: [], doneWhen: nil, next: nil, data: ["__rcu_d0": "{SECOND}"])
        )
        var legacyNextObj = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(legacyNextBase)) as? [String: Any])
        var legacyNextOrigin = try #require(legacyNextObj["sealedOrigin"] as? [String: Any])
        legacyNextOrigin.removeValue(forKey: "next")
        legacyNextObj["sealedOrigin"] = legacyNextOrigin
        let legacyNextDecoded = try JSONDecoder().decode(Program.self, from: try JSONSerialization.data(withJSONObject: legacyNextObj))
        #expect(legacyNextDecoded.sealedOrigin?.next == "finish {__rcu_d0}")
        for incoming in [legacyNextDecoded, legacyNextBase] {
            var mergedLegacy = Program(steps: incoming.steps, handlers: p1WithHandler.handlers,
                                       doneWhen: p1WithHandler.doneWhen, next: incoming.next)
            mergedLegacy.sealedOrigin = Program.SealedOrigin.merge(
                previous: p1WithHandler, next: incoming, earlierDone: p1WithHandler.sealedOrigin?.doneWhen,
                extraReserved: [], combineDone: { a, _ in a }
            )
            let (mlRes, _, mlIssues) = mergedLegacy.resolvedValidated(with: ["FIRST": "BAD1", "SECOND": "BAD2"])
            #expect(mlIssues.isEmpty)
            #expect(mlRes.next == "finish {SECOND}", "got: \(mlRes.next ?? "nil")")
        }

        // R19-02: plain-text `foreach` and `repeat` expansions backed by caller `inputs` (even without braces) set
        // `sealedOrigin` and are never learned as reusable skills, while inline literals still learn.
        let fePlainProg = try PlanDSL.parse("""
        template: Import rows
        foreach {item} in {rows}
          set @AXTextField"Out" "{item}"
        end
        press @AXButton"Go"
        done: value @AXStaticText"Status" "Saved"
        """, inputs: ["rows": "item\nAlice\n"])
        #expect(fePlainProg.sealedOrigin != nil)
        tDesktop.state.elements[1].value = ""
        tDesktop.state.elements[2].value = "Idle"
        let fePlainMem = SkillMemory(directory: r17Dir.appendingPathComponent("fe-plain").path)
        let fePlainRes = await TaskEngine(desktop: tDesktop, planner: nil, memory: fePlainMem)
            .run(program: fePlainProg, request: GoalRequest(app: tDesktop.app.name, goal: "Import rows",
                                                            inputs: ["rows": "item\nAlice\n"], explicit: true))
        #expect(fePlainRes.status == .succeeded)
        #expect(fePlainRes.skill?.learned != true)
        #expect(fePlainMem.list().isEmpty)
        let repExtProg = try PlanDSL.parse("""
        repeat {n}
          press @AXButton"Go"
        end
        """, inputs: ["n": "2"])
        #expect(repExtProg.sealedOrigin != nil)
        let repInlineProg = try PlanDSL.parse("""
        foreach {item} in ["Alice"]
          set @AXTextField"Out" "{item}"
        end
        """, inputs: ["unused": "secret"])
        #expect(repInlineProg.sealedOrigin == nil)

        // R19-03: legacy persisted JSON skills with `{file:name}` (or pre-v3 `{file}`) lacking `literalLabel` /
        // `literalItem` are invalidated on load and rejected by `trustedForReplay` even with a valid `canonicalHash`.
        #expect(learnedFileSkill.program.steps.first?.target?.literalItem == true)
        let defaultTargetNoItemJSON = String(decoding: try JSONEncoder().encode(Target(role: "AXTextField", label: "a.pdf")), as: UTF8.self)
        #expect(!defaultTargetNoItemJSON.contains("literalItem"))
        var legacySkillObj = try #require(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(learnedFileSkill)) as? [String: Any])
        legacySkillObj["version"] = 2
        var legacyProgObj = try #require(legacySkillObj["program"] as? [String: Any])
        var legacySteps = try #require(legacyProgObj["steps"] as? [[String: Any]])
        var legacyTarget = try #require(legacySteps[0]["target"] as? [String: Any])
        legacyTarget.removeValue(forKey: "literalLabel")
        legacyTarget.removeValue(forKey: "literalItem")
        legacySteps[0]["target"] = legacyTarget
        legacyProgObj["steps"] = legacySteps
        legacySkillObj["program"] = legacyProgObj
        var legacyFileSkill = try JSONDecoder().decode(Skill.self, from: try JSONSerialization.data(withJSONObject: legacySkillObj))
        legacyFileSkill.canonicalHash = legacyFileSkill.computedHash()
        #expect(!TaskEngine.trustedForReplay(legacyFileSkill, contract: GoalContract()))
        let legacyDir = r17Dir.appendingPathComponent("legacy-file")
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let fAppKey = fDesktop.app.bundleId ?? fDesktop.app.name
        try JSONEncoder().encode([legacyFileSkill]).write(to: legacyDir.appendingPathComponent("\(fAppKey).json"))
        #expect(SkillMemory(directory: legacyDir.path).list(app: fAppKey).isEmpty)
        var v3MissingItem = legacyFileSkill
        v3MissingItem.version = SkillMemory.currentVersion
        v3MissingItem.program.steps[0].target?.literalLabel = true
        v3MissingItem.program.steps[0].target?.literalItem = false
        v3MissingItem.canonicalHash = v3MissingItem.computedHash()
        #expect(!TaskEngine.trustedForReplay(v3MissingItem, contract: GoalContract()))

        // R19-04: literal-identity targets are excluded from `HealPolicy.canHeal` and the native panel confirm-button shortcut.
        let litStep = Step(id: 1, action: .press, target: Target(role: "AXTextField", label: "Open", literalLabel: true, literalItem: true))
        #expect(!HealPolicy.canHeal(mode: .safe, step: litStep, attemptsUsed: 0, isUncertainReceipt: false, isDoneCheck: false))
        let panelDesktop = FakeDesktop()
        panelDesktop.reactionDelayMs = 0
        panelDesktop.state.elements = [
            UIElement(ref: "nf", role: "AXTextField", title: "Save As", value: "out.txt", identifier: "saveAsNameTextField",
                      frame: ScreenRect(x: 10, y: 10, width: 200, height: 24), actions: [], windowRef: "w1"),
            UIElement(ref: "ok", role: "AXButton", title: "Open", value: nil, identifier: "OKButton",
                      frame: ScreenRect(x: 220, y: 10, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
            UIElement(ref: "st", role: "AXStaticText", title: "Status", value: "Idle",
                      frame: ScreenRect(x: 10, y: 50, width: 100, height: 24), actions: [], windowRef: "w1"),
        ]
        panelDesktop.react = { action, state in
            if case .press(let h) = action, h.ref == "ok" { state.elements[2].value = "Confirmed"; return .valueChanged }
            return nil
        }
        let panelProg = Program(steps: [litStep], doneWhen: .valueEquals(Target(role: "AXStaticText", label: "Status"), "Confirmed"))
        let panelRes = await TaskEngine(desktop: panelDesktop, planner: nil)
            .run(program: panelProg, request: GoalRequest(app: panelDesktop.app.name, goal: "act", explicit: true, heal: .safe))
        #expect(panelRes.status != .succeeded)
        #expect(panelDesktop.state.elements[2].value == "Idle")

        // R19-05: auxiliary names (`help`, `description`, `identifier`) on a list item displaying a conflicting value
        // never satisfy a `literalItem` filename-derived target.
        let auxReplayMem = SkillMemory(directory: r17Dir.appendingPathComponent("fname-aux").path)
        auxReplayMem.save(learnedFileSkill)
        fDesktop.state.elements[1].value = "Report 1.pdf"
        fDesktop.state.elements[1].description = "Report (1).pdf"
        fDesktop.state.elements[1].identifier = "Report (1).pdf"
        fDesktop.state.elements[1].help = "Report (1).pdf"
        fDesktop.state.elements[2].value = "Idle"
        let auxRes = await TaskEngine(desktop: fDesktop, planner: FakePlanner([]), memory: auxReplayMem)
            .run(GoalRequest(app: fDesktop.app.name, goal: "Select /tmp/input/Report (1).pdf"))
        #expect(auxRes.status != .succeeded)
        #expect(fDesktop.state.elements[2].value == "Idle")

        // R19-06 / R20-06: recording 2,000 executed handlers via `Run.recordExecutedHandler` shares 1 snapshot and
        // verifies in linear time; starting a second pass with a prepended handler records a 2nd snapshot and rejects.
        let manyHandlers = (0..<2_000).map { i in
            Handler(when: .windowAppears("W\(i)"), steps: [Step(id: 1, action: .press, target: Target(role: "AXButton", label: "OK"))])
        }
        let manyProg = Program(steps: [Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Go"))],
                               handlers: manyHandlers,
                               doneWhen: .valueEquals(Target(role: "AXStaticText", label: "Status"), "Ready"))
        let manyRun = TaskEngine.Run(GoalRequest(app: r17Desktop.app.name, goal: "Check many handlers"), app: r17Desktop.app, progress: nil)
        manyRun.performed = [(manyProg.steps[0], manyProg.steps[0], 1, false)]
        var pass1SnapIdx: Int?
        for i in 0..<2_000 {
            manyRun.recordExecutedHandler(i, in: manyHandlers, snapshotIndex: &pass1SnapIdx)
        }
        #expect(manyRun.executedHandlerSnapshots.count == 1)
        #expect(manyRun.executedHandlers.count == 2_000)
        let manyMem = SkillMemory(directory: r17Dir.appendingPathComponent("many-hdr").path)
        let tManyHdr = Date()
        let manyLearned = TaskEngine(desktop: r17Desktop, planner: nil, memory: manyMem).learnSkillIfVerified(
            program: manyProg, run: manyRun, app: r17Desktop.app, contract: GoalContract(),
            criterion: manyProg.doneWhen, verified: true, clean: true, fixedProgram: nil, skill: nil,
            verifiedDoneWhen: manyProg.doneWhen, verifiedHandlers: manyHandlers
        )
        #expect(manyLearned?.learned == true)
        #expect(Date().timeIntervalSince(tManyHdr) < 2.0)
        let prependedHandlers = [Handler(when: .windowAppears("New"), steps: [Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Cancel"))])] + manyHandlers
        var pass2SnapIdx: Int?
        manyRun.recordExecutedHandler(0, in: prependedHandlers, snapshotIndex: &pass2SnapIdx)
        #expect(manyRun.executedHandlerSnapshots.count == 2)
        var shiftedProg = manyProg
        shiftedProg.handlers = prependedHandlers
        #expect(TaskEngine(desktop: r17Desktop, planner: nil, memory: manyMem).learnSkillIfVerified(
            program: shiftedProg, run: manyRun, app: r17Desktop.app, contract: GoalContract(),
            criterion: shiftedProg.doneWhen, verified: true, clean: true, fixedProgram: nil, skill: nil,
            verifiedDoneWhen: shiftedProg.doneWhen, verifiedHandlers: prependedHandlers
        ) == nil)

        // R20-01: plain-text `foreach` dialog sequences are blocked from AppAtlas episode recording and mining
        // (while the identical non-`foreach` dialog sequence mines into AppAtlas).
        func makeDialogDesktop() -> FakeDesktop {
            let d = FakeDesktop()
            d.reactionDelayMs = 0
            d.state.elements = [
                UIElement(ref: "open", role: "AXButton", title: "Prefs", value: nil,
                          frame: ScreenRect(x: 10, y: 10, width: 80, height: 24), actions: ["AXPress"], windowRef: "w1"),
                UIElement(ref: "st", role: "AXStaticText", title: "Status", value: "Idle",
                          frame: ScreenRect(x: 10, y: 200, width: 100, height: 24), actions: [], windowRef: "w1"),
            ]
            d.react = { action, state in
                if case .press(let h) = action, h.ref == "open" {
                    state.elements.append(contentsOf: [
                        UIElement(ref: "sh", role: "AXSheet", title: "Prefs", value: nil,
                                  frame: ScreenRect(x: 10, y: 40, width: 220, height: 120), actions: [], windowRef: "w1"),
                        UIElement(ref: "fld", role: "AXTextField", title: "Out", value: "",
                                  frame: ScreenRect(x: 20, y: 60, width: 140, height: 24), actions: [], parentRef: "sh", windowRef: "w1"),
                        UIElement(ref: "ap", role: "AXButton", title: "Apply", value: nil,
                                  frame: ScreenRect(x: 20, y: 100, width: 80, height: 24), actions: ["AXPress"], parentRef: "sh", windowRef: "w1"),
                    ])
                    return .valueChanged
                }
                if case .setValue(let h, let v) = action, h.ref == "fld" {
                    if let idx = state.elements.firstIndex(where: { $0.ref == "fld" }) { state.elements[idx].value = v }
                    return .valueChanged
                }
                if case .press(let h) = action, h.ref == "ap" {
                    state.elements.removeAll { ["sh", "fld", "ap"].contains($0.ref) }
                    if let idx = state.elements.firstIndex(where: { $0.ref == "st" }) { state.elements[idx].value = "Saved" }
                    return .valueChanged
                }
                return nil
            }
            return d
        }
        let feAtlasDir = r17Dir.appendingPathComponent("atlas-fe").path
        let feAtlas = AppAtlas(directory: feAtlasDir)
        let feDlgDesktop = makeDialogDesktop()
        let feDlgProg = try PlanDSL.parse(PlanDSL.numbered("""
        press @AXButton"Prefs" -> exists @AXSheet"Prefs"
        foreach {item} in {rows}
          set @AXTextField"Out" "{item}"
        end
        press @AXButton"Apply" -> gone @AXSheet"Prefs"
        done: value @AXStaticText"Status" "Saved"
        """), inputs: ["rows": "item\nAlice\n"])
        let feDlgEngine = TaskEngine(desktop: feDlgDesktop, planner: nil, atlas: feAtlas)
        let feDlgRes = await feDlgEngine.run(program: feDlgProg, request: GoalRequest(app: feDlgDesktop.app.name, goal: "act",
                                                                                      inputs: ["rows": "item\nAlice\n"], explicit: true))
        #expect(feDlgRes.status == .succeeded, "\(feDlgRes.summary)")
        #expect(feAtlas.macros(for: feDlgDesktop.app.bundleId ?? feDlgDesktop.app.name).isEmpty)
        let litAtlasDir = r17Dir.appendingPathComponent("atlas-lit").path
        let litAtlas = AppAtlas(directory: litAtlasDir)
        let litDlgDesktop = makeDialogDesktop()
        let litDlgProg = try PlanDSL.parse("""
        1 press @AXButton"Prefs" -> exists @AXSheet"Prefs"
        2 set @AXTextField"Out" "Alice"
        3 press @AXButton"Apply" -> gone @AXSheet"Prefs"
        done: value @AXStaticText"Status" "Saved"
        """)
        let litDlgRes = await TaskEngine(desktop: litDlgDesktop, planner: nil, atlas: litAtlas)
            .run(program: litDlgProg, request: GoalRequest(app: litDlgDesktop.app.name, goal: "act", explicit: true))
        #expect(litDlgRes.status == .succeeded, "\(litDlgRes.summary)")
        #expect(!litAtlas.macros(for: litDlgDesktop.app.bundleId ?? litDlgDesktop.app.name).isEmpty)

        // R20-02: setting a path-like string on a successfully resolved literal-identity search field inside a panel
        // does not redirect to `SystemDialogs.enterPath` (`saveAsNameTextField`).
        let pathDesktop = FakeDesktop()
        pathDesktop.reactionDelayMs = 0
        var searchField = UIElement(ref: "sf", role: "AXTextField", title: "Filter", value: "",
                                    frame: ScreenRect(x: 10, y: 10, width: 160, height: 24), actions: [], windowRef: "w1")
        searchField.subrole = "AXSearchField"
        pathDesktop.state.elements = [
            searchField,
            UIElement(ref: "nf", role: "AXTextField", title: "Save As", value: "out.txt", identifier: "saveAsNameTextField",
                      frame: ScreenRect(x: 10, y: 50, width: 200, height: 24), actions: [], windowRef: "w1"),
        ]
        pathDesktop.react = { action, state in
            if case .setValue(let h, let v) = action {
                if let idx = state.elements.firstIndex(where: { $0.ref == h.ref }) { state.elements[idx].value = v }
                return .valueChanged
            }
            return nil
        }
        let litPathProg = Program(steps: [
            Step(id: 1, action: .set, target: Target(role: "AXTextField", label: "Filter", literalLabel: true), text: "/tmp/secret.txt"),
        ])
        let litPathRes = await TaskEngine(desktop: pathDesktop, planner: nil)
            .run(program: litPathProg, request: GoalRequest(app: pathDesktop.app.name, goal: "act", explicit: true))
        #expect(litPathRes.status == .completed, "\(litPathRes.summary)")
        #expect(pathDesktop.state.elements[0].value == "/tmp/secret.txt")
        #expect(pathDesktop.state.elements[1].value == "out.txt")

        // R21-01: a plain accessory `AXTextField` (no `AXSearchField` subrole) inside an `NSSavePanel` targeted
        // literally receives its path directly without entering `enterPath` or overwriting `saveAsNameTextField`.
        let accDesktop = FakeDesktop()
        accDesktop.reactionDelayMs = 0
        accDesktop.state.elements = [
            UIElement(ref: "panel", role: "AXSheet", title: "Save", value: nil, identifier: "NSSavePanel",
                      frame: ScreenRect(x: 0, y: 0, width: 320, height: 180), actions: [], windowRef: "w1"),
            UIElement(ref: "proj", role: "AXTextField", title: "Project", value: "",
                      frame: ScreenRect(x: 20, y: 20, width: 160, height: 24), actions: [], parentRef: "panel", windowRef: "w1"),
            UIElement(ref: "nf", role: "AXTextField", title: "Save As", value: "out.txt", identifier: "saveAsNameTextField",
                      frame: ScreenRect(x: 20, y: 60, width: 200, height: 24), actions: [], parentRef: "panel", windowRef: "w1"),
        ]
        let accKeySent = RecordedBox()
        accDesktop.react = { action, state in
            switch action {
            case .focus(let h):
                for i in state.elements.indices { state.elements[i].focused = (state.elements[i].ref == h.ref) }
                return .valueChanged
            case .setValue(let h, let v):
                if let idx = state.elements.firstIndex(where: { $0.ref == h.ref }) { state.elements[idx].value = v }
                return .valueChanged
            case .type(let s):
                if let idx = state.elements.firstIndex(where: \.focused) {
                    state.elements[idx].value = s
                }
                return .valueChanged
            case .key(let combo):
                accKeySent.lock.withLock { accKeySent.values.append(combo.key.lowercased()) }
                return nil
            default:
                return nil
            }
        }
        let accProg = Program(steps: [
            Step(id: 1, action: .set, target: Target(role: "AXTextField", label: "Project", literalLabel: true), text: "/tmp/secret.txt"),
        ])
        let accRes = await TaskEngine(desktop: accDesktop, planner: nil)
            .run(program: accProg, request: GoalRequest(app: accDesktop.app.name, goal: "act", explicit: true))
        #expect(accRes.status == .completed, "\(accRes.summary)")
        #expect(accDesktop.state.elements[1].value == "/tmp/secret.txt")
        #expect(accDesktop.state.elements[2].value == "out.txt")
        #expect(!accKeySent.lock.withLock { accKeySent.values.contains("g") })

        // R22-01: literal `.type` skips `takeKeyboard` when focused in the snapshot, yet must still reverify live
        // focus immediately before delivering text; if focus moved to `Save As`, zero text is delivered.
        let driftDesktop = FakeDesktop()
        driftDesktop.reactionDelayMs = 0
        var driftProj = UIElement(ref: "proj", role: "AXTextField", title: "Project", value: "",
                                  frame: ScreenRect(x: 20, y: 20, width: 160, height: 24), actions: [], parentRef: "panel", windowRef: "w1")
        driftProj.focused = true
        driftDesktop.state.elements = [
            UIElement(ref: "panel", role: "AXSheet", title: "Save", value: nil, identifier: "NSSavePanel",
                      frame: ScreenRect(x: 0, y: 0, width: 320, height: 180), actions: [], windowRef: "w1"),
            driftProj,
            UIElement(ref: "nf", role: "AXTextField", title: "Save As", value: "out.txt", identifier: "saveAsNameTextField",
                      frame: ScreenRect(x: 20, y: 60, width: 200, height: 24), actions: [], parentRef: "panel", windowRef: "w1"),
        ]
        driftDesktop.onFocusedElement = { state in
            state.elements[1].focused = false
            // R23-01: move `Save As` into `Project`'s exact former frame so a geometry-only match would succeed.
            state.elements[2].frame = state.elements[1].frame
            state.elements[2].focused = true
        }
        let driftTypeProg = Program(steps: [
            Step(id: 1, action: .type, target: Target(role: "AXTextField", label: "Project", literalLabel: true), text: "/tmp/secret.txt"),
        ])
        let driftRes = await TaskEngine(desktop: driftDesktop, planner: nil)
            .run(program: driftTypeProg, request: GoalRequest(app: driftDesktop.app.name, goal: "act", explicit: true))
        #expect(driftRes.status != .completed && driftRes.status != .succeeded)
        #expect(driftDesktop.performed.allSatisfy { if case .type = $0 { return false }; return true })
        #expect(driftDesktop.state.elements[1].value == "")
        #expect(driftDesktop.state.elements[2].value == "out.txt")

        // R24-01: literal `.set` rechecks focus after awaited Command+A; moving focus to `Save As` (even at the same
        // frame) during Select All aborts with zero `.type` actions delivered.
        let cmdADriftDesktop = FakeDesktop()
        cmdADriftDesktop.reactionDelayMs = 0
        cmdADriftDesktop.state.elements = [
            UIElement(ref: "panel", role: "AXSheet", title: "Save", value: nil, identifier: "NSSavePanel",
                      frame: ScreenRect(x: 0, y: 0, width: 320, height: 180), actions: [], windowRef: "w1"),
            UIElement(ref: "proj", role: "AXTextField", title: "Project", value: "",
                      frame: ScreenRect(x: 20, y: 20, width: 160, height: 24), actions: [], parentRef: "panel", windowRef: "w1"),
            UIElement(ref: "nf", role: "AXTextField", title: "Save As", value: "out.txt", identifier: "saveAsNameTextField",
                      frame: ScreenRect(x: 20, y: 60, width: 200, height: 24), actions: [], parentRef: "panel", windowRef: "w1"),
        ]
        cmdADriftDesktop.onPerform = { [weak cmdADriftDesktop] action in
            if case .key(let combo) = action, combo.key.lowercased() == "a" {
                cmdADriftDesktop?.mutate { state in
                    state.elements[1].focused = false
                    state.elements[2].frame = state.elements[1].frame
                    state.elements[2].focused = true
                }
            }
        }
        let cmdADriftRes = await TaskEngine(desktop: cmdADriftDesktop, planner: nil)
            .run(program: accProg, request: GoalRequest(app: cmdADriftDesktop.app.name, goal: "act", explicit: true))
        #expect(cmdADriftRes.status != .completed && cmdADriftRes.status != .succeeded)
        #expect(cmdADriftDesktop.performed.contains { if case .key(let c) = $0 { return c.key.lowercased() == "a" }; return false })
        #expect(cmdADriftDesktop.performed.allSatisfy { if case .type = $0 { return false }; return true })
        #expect(cmdADriftDesktop.state.elements[1].value == "")
        #expect(cmdADriftDesktop.state.elements[2].value == "out.txt")

        // R24-02: when `focusedElement` omits `parentRef` on a nested editor inside a literal `AXComboBox`,
        // `verifyLiteralFocus` refreshes the snapshot to confirm parent ownership and allows typing into the editor.
        let comboDesktop = FakeDesktop()
        comboDesktop.reactionDelayMs = 0
        comboDesktop.stripFocusedParentRef = true
        comboDesktop.keyboardStaysIn = "ed"
        var comboEditor = UIElement(ref: "ed", role: "AXTextField", title: nil, value: "",
                                    frame: ScreenRect(x: 22, y: 22, width: 120, height: 20), actions: [],
                                    parentRef: "cb", windowRef: "w1")
        comboEditor.focused = true
        comboDesktop.state.elements = [
            UIElement(ref: "cb", role: "AXComboBox", title: "Target", value: "",
                      frame: ScreenRect(x: 20, y: 20, width: 160, height: 24), actions: [], windowRef: "w1"),
            comboEditor,
        ]
        comboDesktop.onPerform = { [weak comboDesktop] action in
            if case .type(let s) = action {
                comboDesktop?.mutate { state in
                    if let idx = state.elements.firstIndex(where: \.focused) {
                        state.elements[idx].value = s
                    }
                }
            }
        }
        let comboProg = Program(steps: [
            Step(id: 1, action: .type, target: Target(role: "AXComboBox", label: "Target", literalLabel: true), text: "/tmp/ok.txt"),
        ])
        let comboRes = await TaskEngine(desktop: comboDesktop, planner: nil)
            .run(program: comboProg, request: GoalRequest(app: comboDesktop.app.name, goal: "act", explicit: true))
        #expect(comboRes.status == .completed, "\(comboRes.summary)")
        #expect(!comboDesktop.state.elements[0].focused && comboDesktop.state.elements[1].focused)
        #expect(comboDesktop.state.elements[1].value == "/tmp/ok.txt")

        // R25-01: if a shared nested editor is reparented from `cbA` to `cbB` (unchanged refs and window structure)
        // before typing, `verifyLiteralFocus` sees the updated `parentRef` on refresh and aborts with zero typing.
        let reparentDesktop = FakeDesktop()
        reparentDesktop.reactionDelayMs = 0
        reparentDesktop.stripFocusedParentRef = true
        reparentDesktop.keyboardStaysIn = "ed"
        var sharedEd = UIElement(ref: "ed", role: "AXTextField", title: nil, value: "",
                                 frame: ScreenRect(x: 22, y: 22, width: 120, height: 20), actions: [],
                                 parentRef: "cbA", windowRef: "w1")
        sharedEd.focused = true
        reparentDesktop.state.elements = [
            UIElement(ref: "cbA", role: "AXComboBox", title: "TargetA", value: "",
                      frame: ScreenRect(x: 20, y: 20, width: 160, height: 24), actions: [], windowRef: "w1"),
            UIElement(ref: "cbB", role: "AXComboBox", title: "TargetB", value: "",
                      frame: ScreenRect(x: 20, y: 60, width: 160, height: 24), actions: [], windowRef: "w1"),
            sharedEd,
        ]
        reparentDesktop.onFocusedElement = { state in
            state.elements[2].parentRef = "cbB"
        }
        let reparentProg = Program(steps: [
            Step(id: 1, action: .type, target: Target(role: "AXComboBox", label: "TargetA", literalLabel: true), text: "/tmp/no.txt"),
        ])
        let reparentRes = await TaskEngine(desktop: reparentDesktop, planner: nil)
            .run(program: reparentProg, request: GoalRequest(app: reparentDesktop.app.name, goal: "act", explicit: true))
        #expect(reparentRes.status != .completed && reparentRes.status != .succeeded)
        #expect(reparentDesktop.performed.allSatisfy { if case .type = $0 { return false }; return true })
        #expect(reparentDesktop.state.elements[2].value == "")

        // R22-02: canonical and mixed-case grid cells keep positional grid identity and are excluded from `literalItem`.
        for cellRole in ["AXCell", "AxCell", "axcell"] {
            var gridCell = UIElement(ref: "c1", role: cellRole, title: nil, value: "Report.pdf",
                                     frame: ScreenRect(x: 10, y: 10, width: 100, height: 20), actions: [], windowRef: "w1")
            gridCell.row = 0
            gridCell.column = 1
            gridCell.childCount = 0
            let gridSnap = Snapshot(id: 1, app: fDesktop.app,
                                    windows: [WindowInfo(ref: "w1", title: "Sheet", role: "AXWindow",
                                                         frame: ScreenRect(x: 0, y: 0, width: 400, height: 300),
                                                         isMain: true, isFocused: true, windowId: 1)],
                                    elements: [gridCell], focusedRef: nil, truncated: false, durationMs: 1)
            #expect(Resolver.isGridCell(gridCell))
            let gridFp = Resolver.fingerprint(of: gridCell, in: gridSnap)
            #expect(gridFp.item == nil && gridFp.row == 0 && gridFp.column == 1)
            #expect(Resolver.candidates(for: Target(role: cellRole, label: "Report.pdf", literalLabel: true, literalItem: true),
                                        in: gridSnap).isEmpty)
        }

        // R23-02: `Resolver.scored` reuses a snapshot-wide `byRef` index for `ancestorTags` across repeated labels
        // and distinct parents (5,000 groups + 5,000 identically labelled text fields stay fast without O(N^2) scans).
        var bigEls: [UIElement] = []
        bigEls.reserveCapacity(10_000)
        for i in 0..<5_000 {
            bigEls.append(UIElement(ref: "g\(i)", role: "AXGroup", title: "Section \(i)", value: nil,
                                    frame: ScreenRect(x: 0, y: Double(i * 30), width: 200, height: 28), actions: [], windowRef: "w1"))
            bigEls.append(UIElement(ref: "f\(i)", role: "AXTextField", title: "Value", value: "",
                                    frame: ScreenRect(x: 10, y: Double(i * 30 + 2), width: 160, height: 24), actions: [],
                                    parentRef: "g\(i)", windowRef: "w1"))
        }
        let bigSnap = Snapshot(id: 2, app: fDesktop.app,
                               windows: [WindowInfo(ref: "w1", title: "Form", role: "AXWindow",
                                                    frame: ScreenRect(x: 0, y: 0, width: 400, height: 150_000),
                                                    isMain: true, isFocused: true, windowId: 1)],
                               elements: bigEls, focusedRef: nil, truncated: false, durationMs: 1)
        let bigFp = Resolver.fingerprint(of: bigEls[9_999], in: bigSnap)
        let tBigScore = Date()
        let bigBest = Resolver.find(bigFp, in: bigSnap)
        #expect(bigBest?.ref == "f4999")
        #expect(Date().timeIntervalSince(tBigScore) < 2.0)

        // R20-03 & R20-04: malformed roles (`""`, `"/"`) are rejected without trapping, and pre-v3 bare `{file}` on a
        // list-item-capable role with `literalLabel: true` but `literalItem: false` is invalidated on load/replay.
        for badRole in ["", "/"] {
            var badRoleSkill = learnedFileSkill
            badRoleSkill.program.steps[0].target?.role = badRole
            badRoleSkill.canonicalHash = badRoleSkill.computedHash()
            #expect(!TaskEngine.trustedForReplay(badRoleSkill, contract: GoalContract()))
            let badDir = r17Dir.appendingPathComponent("bad-role-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
            try JSONEncoder().encode([badRoleSkill]).write(to: badDir.appendingPathComponent("\(fAppKey).json"))
            #expect(SkillMemory(directory: badDir.path).list(app: fAppKey).isEmpty)
        }
        // R20-04 / R21-02: pre-v3 bare `{file}` on list-item-capable roles (including lowercase/mixed-case variants)
        // with `literalLabel: true` but `literalItem: false` is invalidated on load/replay and cannot match aux names.
        for roleVariant in ["AXTextField", "axtextfield", "AxTextField", "axrow", "AxCell", "axOutlineRow"] {
            var v2BareItem = learnedFileSkill
            v2BareItem.version = 2
            v2BareItem.program.steps[0].target = Target(role: roleVariant, label: "{file}", literalLabel: true, literalItem: false)
            v2BareItem.canonicalHash = v2BareItem.computedHash()
            #expect(!TaskEngine.trustedForReplay(v2BareItem, contract: GoalContract()))
            let v2BareDir = r17Dir.appendingPathComponent("v2-bare-\(roleVariant)")
            try FileManager.default.createDirectory(at: v2BareDir, withIntermediateDirectories: true)
            try JSONEncoder().encode([v2BareItem]).write(to: v2BareDir.appendingPathComponent("\(fAppKey).json"))
            let v2Mem = SkillMemory(directory: v2BareDir.path)
            #expect(v2Mem.list(app: fAppKey).isEmpty)
            if roleVariant == "axtextfield" {
                fDesktop.state.elements[1].value = "Report 1.pdf"
                fDesktop.state.elements[1].help = "Report (1).pdf"
                fDesktop.state.elements[2].value = "Idle"
                let v2ReplayRes = await TaskEngine(desktop: fDesktop, planner: FakePlanner([]), memory: v2Mem)
                    .run(GoalRequest(app: fDesktop.app.name, goal: "Select Report (1).pdf"))
                #expect(v2ReplayRes.status != .succeeded)
                #expect(fDesktop.state.elements[2].value == "Idle")
            }
        }
    }

    @Test func nestedUnverifiedContinuationBlocksLearningAndReplayCredit() async throws {
        // R10-02: a nested `if` child whose expectation fails with a UI reaction and continues to a grounded sibling
        // sets `hasNestedUnverified`, blocking both new skill persistence and positive replay-success credit while a
        // clean control run still earns both.
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-r10-02-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let goTarget = Target(role: "AXButton", label: "Go")
        let doneTarget = Target(role: "AXButton", label: "Done")
        let statusTarget = Target(role: "AXStaticText", label: "Status")
        let program = Program(
            steps: [
                Step(
                    id: 1,
                    action: .conditional,
                    guardCondition: .exists(goTarget),
                    branchSteps: [
                        Step(id: 2, action: .press, target: goTarget,
                             expect: .valueEquals(statusTarget, "Step1"), timeoutMs: 80),
                        Step(id: 3, action: .press, target: doneTarget,
                             expect: .valueEquals(statusTarget, "Ready"), timeoutMs: 250),
                    ]
                ),
            ],
            doneWhen: .valueEquals(statusTarget, "Ready")
        )
        let goal = "Complete nested task"
        let branch = ProcedureEligibility.branchSignature(["1:run"])

        func makeDesktop(goStatus: String) -> FakeDesktop {
            let d = FakeDesktop()
            d.reactionDelayMs = 0
            d.state.elements = [
                UIElement(ref: "b1", role: "AXButton", title: "Go", value: nil,
                          frame: ScreenRect(x: 10, y: 10, width: 80, height: 28), actions: ["AXPress"], windowRef: "w1"),
                UIElement(ref: "b2", role: "AXButton", title: "Done", value: nil,
                          frame: ScreenRect(x: 100, y: 10, width: 80, height: 28), actions: ["AXPress"], windowRef: "w1"),
                UIElement(ref: "s1", role: "AXStaticText", title: "Status", value: "Idle",
                          frame: ScreenRect(x: 10, y: 50, width: 160, height: 24), actions: [], windowRef: "w1"),
            ]
            d.react = { action, state in
                guard case .press(let h) = action else { return nil }
                if h.ref == "b1" {
                    state.elements[2].value = goStatus
                    return .valueChanged
                }
                if h.ref == "b2" {
                    state.elements[2].value = "Ready"
                    return .valueChanged
                }
                return nil
            }
            return d
        }

        func makeTrustedSkill(appKey: String) -> Skill {
            var s = Skill(id: "r10-1", app: appKey, language: TaskEngine.language, template: goal,
                          program: program, fingerprints: [:], uses: 3, successes: 3,
                          created: Date(), lastUsed: Date())
            s.version = SkillMemory.currentVersion
            s.verifiedBranches = [branch: 3]
            s.canonicalHash = s.computedHash()
            return s
        }

        // 1. Fresh planned run with an unverified nested continuation: succeeds, persists 0 skills.
        let freshDesktop = makeDesktop(goStatus: "Partial")
        let appKey = freshDesktop.app.bundleId ?? freshDesktop.app.name
        let freshMem = SkillMemory(directory: tmpDir.appendingPathComponent("fresh-unverified").path)
        let freshRes = await TaskEngine(desktop: freshDesktop, planner: FakePlanner([.success(program)]), memory: freshMem)
            .run(GoalRequest(app: freshDesktop.app.name, goal: goal))
        #expect(freshRes.status == .succeeded, "\(freshRes.summary)")
        #expect(freshRes.steps.contains { $0.outcome.hasPrefix("unverified") }, "\(freshRes.compactText)")
        #expect(freshRes.skill?.learned != true)
        #expect(freshMem.list(app: appKey).isEmpty)

        // 2. Replay of an existing trusted skill with an unverified nested continuation: no counter increments.
        let replayDesktop = makeDesktop(goStatus: "Partial")
        let replayMem = SkillMemory(directory: tmpDir.appendingPathComponent("replay-unverified").path)
        replayMem.save(makeTrustedSkill(appKey: appKey))
        let replayRes = await TaskEngine(desktop: replayDesktop, planner: FakePlanner([]), memory: replayMem)
            .run(GoalRequest(app: replayDesktop.app.name, goal: goal))
        #expect(replayRes.status == .succeeded, "\(replayRes.summary)")
        #expect(replayRes.skill?.replayed == true)
        #expect(replayRes.steps.contains { $0.outcome.hasPrefix("unverified") }, "\(replayRes.compactText)")
        let afterUnverified = try #require(replayMem.list(app: appKey).first)
        #expect(replayMem.list(app: appKey).count == 1)
        #expect(afterUnverified.uses == 3)
        #expect(afterUnverified.successes == 3)
        #expect(afterUnverified.verifiedBranches?[branch] == 3)

        // 3. Clean positive control: same program without unverified continuation learns and increments replay credit.
        let cleanDesktop = makeDesktop(goStatus: "Step1")
        let cleanMem = SkillMemory(directory: tmpDir.appendingPathComponent("fresh-clean").path)
        let cleanRes = await TaskEngine(desktop: cleanDesktop, planner: FakePlanner([.success(program)]), memory: cleanMem)
            .run(GoalRequest(app: cleanDesktop.app.name, goal: goal))
        #expect(cleanRes.status == .succeeded, "\(cleanRes.summary)")
        #expect(cleanMem.list(app: appKey).count == 1)

        let cleanReplayDesktop = makeDesktop(goStatus: "Step1")
        let cleanReplayMem = SkillMemory(directory: tmpDir.appendingPathComponent("replay-clean").path)
        cleanReplayMem.save(makeTrustedSkill(appKey: appKey))
        let cleanReplayRes = await TaskEngine(desktop: cleanReplayDesktop, planner: FakePlanner([]), memory: cleanReplayMem)
            .run(GoalRequest(app: cleanReplayDesktop.app.name, goal: goal))
        #expect(cleanReplayRes.status == .succeeded, "\(cleanReplayRes.summary)")
        #expect(cleanReplayRes.skill?.replayed == true)
        let afterClean = try #require(cleanReplayMem.list(app: appKey).first)
        #expect(afterClean.uses == 4)
        #expect(afterClean.successes == 4)
        #expect(afterClean.verifiedBranches?[branch] == 4)
    }
}
