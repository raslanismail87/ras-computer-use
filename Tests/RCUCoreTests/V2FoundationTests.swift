import Foundation
import Testing
@testable import RCUCore

@Suite struct V2FoundationTests {
    private func makeTempDir() -> String {
        let dir = NSTemporaryDirectory() + "rcu-v2-core-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func solidImage(width: Int = 32, height: Int = 32, r: UInt8, g: UInt8, b: UInt8) -> CapturedImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            pixels[i * 4] = r
            pixels[i * 4 + 1] = g
            pixels[i * 4 + 2] = b
        }
        return CapturedImage(width: width, height: height, pixels: pixels, origin: ScreenPoint(x: 0, y: 0), scale: 1.0)
    }

    @Test func uninvokedExportDefIsNotEmittedOrPromoted() throws {
        let source = """
        export def unused_macro(x)
          press @AXButton"{x}"
        end
        export def used_macro()
          press @AXButton"OK"
        end
        use used_macro()
        """
        let program = try PlanDSL.parse(source)
        #expect(program.exportedMacros.map(\.name) == ["used_macro"])

        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let atlas = AppAtlas(directory: dir)
        let engine = TaskEngine(desktop: FakeDesktop(), planner: nil)
        let uninvoked = ExportedMacro(name: "never_called", bodyLines: ["press @AXButton\"OK\""], invoked: false)
        let invoked = ExportedMacro(name: "called", bodyLines: ["press @AXButton\"OK\""], invoked: true)
        #expect(engine.promoteExportedDefs([uninvoked], bundleId: "com.example.app", verified: true, atlas: atlas) == 0)
        #expect(engine.promoteExportedDefs([invoked], bundleId: "com.example.app", verified: true, atlas: atlas, invocationEffectObserved: false) == 0)
        #expect(engine.promoteExportedDefs([invoked], bundleId: "com.example.app", verified: true, atlas: atlas, invocationEffectObserved: true) == 1)
    }

    @Test func atlasMacroResetsVerifiedCountOnSemanticOrDependencyChange() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let atlas = AppAtlas(directory: dir)
        let bundle = "com.example.draw"

        let v1 = AtlasMacro(name: "apply_brush", bodyLines: ["press @AXButton\"Brush\""], verifiedCount: 1, bundleId: bundle, appVersion: "1.0")
        atlas.recordMacro(v1, for: bundle)
        atlas.recordMacro(v1, for: bundle)
        let promoted = atlas.macros(for: bundle).first { $0.name == "apply_brush" }
        #expect(promoted?.verifiedCount == 2)
        #expect(promoted?.eligibilityTier == .verified)

        // Modified body under the same name MUST reset verifiedCount instead of inheriting prior count.
        let v2 = AtlasMacro(name: "apply_brush", bodyLines: ["press @AXButton\"Eraser\""], verifiedCount: 1, bundleId: bundle, appVersion: "1.0")
        atlas.recordMacro(v2, for: bundle)
        let reset = atlas.macros(for: bundle).first { $0.name == "apply_brush" }
        #expect(reset?.verifiedCount == 1)
        #expect(reset?.eligibilityTier == .candidate)

        // Nested dependency hash change invalidates parent canonical hash and resets count.
        let parentA = AtlasMacro(name: "outer", bodyLines: ["use apply_brush()"], verifiedCount: 1, bundleId: bundle, appVersion: "1.0",
                                 dependencyHashes: ["apply_brush": "aaa"])
        atlas.recordMacro(parentA, for: bundle)
        atlas.recordMacro(parentA, for: bundle)
        #expect(atlas.macros(for: bundle).first { $0.name == "outer" }?.verifiedCount == 2)
        let parentB = AtlasMacro(name: "outer", bodyLines: ["use apply_brush()"], verifiedCount: 1, bundleId: bundle, appVersion: "1.0",
                                 dependencyHashes: ["apply_brush": "bbb"])
        atlas.recordMacro(parentB, for: bundle)
        #expect(atlas.macros(for: bundle).first { $0.name == "outer" }?.verifiedCount == 1)
    }

    @Test func procedureEligibilitySeparatesCandidateAndVerifiedByInvocationMode() {
        #expect(!ProcedureEligibility.allows(.automatic, tier: .candidate))
        #expect(!ProcedureEligibility.allows(.plannerCall, tier: .candidate))
        #expect(ProcedureEligibility.allows(.explicitCall, tier: .candidate))
        #expect(ProcedureEligibility.allows(.automatic, tier: .verified))
        #expect(ProcedureEligibility.allows(.plannerCall, tier: .verified))
        #expect(ProcedureEligibility.allows(.explicitCall, tier: .verified))
        #expect(!ProcedureEligibility.allows(.explicitCall, tier: .verified, demoted: true))
    }

    @Test func skillMemoryAccumulatesMatchingHashAndResetsOnBodyChange() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let mem = SkillMemory(directory: dir)
        let prog1 = Program(template: "export {name}", steps: [Step(id: 1, action: .press, target: Target(label: "Export"))], doneWhen: .fileExists("/tmp/a"))
        var s1 = Skill(id: "s1", app: "com.example.fake", appVersion: "1.0", language: "en", template: "export {name}",
                       program: prog1, fingerprints: [:], uses: 1, successes: 1, created: Date(), lastUsed: Date())
        s1.verifiedBranches = ["main": 1]
        mem.save(s1)
        #expect(ProcedureEligibility.skillTier(mem.list()[0]) == .candidate)

        // Second matching save promotes to verified.
        var s2 = s1
        s2.id = "s2"
        mem.save(s2)
        let afterTwo = mem.list()[0]
        #expect(afterTwo.successes == 2)
        #expect(ProcedureEligibility.skillTier(afterTwo) == .verified)

        // Changed step body resets back to candidate (1 success).
        let prog2 = Program(template: "export {name}", steps: [Step(id: 1, action: .press, target: Target(label: "Save As"))], doneWhen: .fileExists("/tmp/a"))
        var s3 = Skill(id: "s3", app: "com.example.fake", appVersion: "1.0", language: "en", template: "export {name}",
                       program: prog2, fingerprints: [:], uses: 1, successes: 1, created: Date(), lastUsed: Date())
        s3.verifiedBranches = ["main": 1]
        mem.save(s3)
        let afterChange = mem.list()[0]
        #expect(afterChange.successes == 1)
        #expect(ProcedureEligibility.skillTier(afterChange) == .candidate)
    }

    @Test func visualSignatureRejectsEqualLumaFlatColorSwap() {
        // Red (255, 0, 0) has luma ~76.2; green (0, 130, 0) has luma ~76.3.
        let redImg = solidImage(r: 255, g: 0, b: 0)
        let greenImg = solidImage(r: 0, g: 130, b: 0)
        let rect = ScreenRect(x: 4, y: 4, width: 24, height: 24)

        let redSig = VisualSignature.sample(from: redImg, rect: rect, borderPt: 0)
        let redSig2 = VisualSignature.sample(from: redImg, rect: rect, borderPt: 0)
        let greenSig = VisualSignature.sample(from: greenImg, rect: rect, borderPt: 0)

        // Legacy luma-only NCC collapsed both to uniform 128 and returned 1.0.
        #expect(VisualMark.ncc(redSig.lumaPatch, greenSig.lumaPatch) == 1.0)
        // VisualSignature rejects the equal-luma red vs green swap while matching identical red.
        #expect(VisualSignature.compare(redSig, redSig2).matched)
        #expect(!VisualSignature.compare(redSig, greenSig).matched)

        // Flat vs textured patch must also be rejected.
        var texturedPixels = redImg.pixels
        for y in 0..<32 {
            for x in 0..<32 where (x + y) % 2 == 0 {
                let i = (y * 32 + x) * 4
                texturedPixels[i] = 20
                texturedPixels[i + 1] = 220
                texturedPixels[i + 2] = 240
            }
        }
        let texImg = CapturedImage(width: 32, height: 32, pixels: texturedPixels, origin: ScreenPoint(x: 0, y: 0), scale: 1.0)
        let texSig = VisualSignature.sample(from: texImg, rect: rect, borderPt: 0)
        #expect(!VisualSignature.compare(redSig, texSig).matched)
    }

    @Test func conditionVerdictDistinguishesUnknownFromFalse() async {
        let desktop = FakeDesktop()
        let hub = WaitHub(desktop: desktop, resolver: Resolver(desktop: desktop, grounder: nil), checker: nil)
        let nonDet = await hub.evaluateVerdict(.check("looks right"), app: desktop.app)
        if case .unknown = nonDet {
            // expected
        } else {
            Issue.record("expected .unknown for non-deterministic condition, got \(nonDet)")
        }
        let missingFile = await hub.evaluateVerdict(.fileExists("/tmp/rcu-definitely-missing-\(UUID().uuidString)"), app: desktop.app)
        #expect(missingFile == .false)
    }

    @Test func effectStateDrivesTookEffectWithoutParsingOutcomeStrings() {
        let observed = StepRecord(id: 1, description: "custom", outcome: "custom label", ms: 1, effectState: .observed("changed"))
        let verified = StepRecord(id: 2, description: "custom", outcome: "custom label", ms: 1, effectState: .verified("done"))
        let disproven = StepRecord(id: 3, description: "custom", outcome: "ok", ms: 1, effectState: .disproven("reverted"))
        let notIssued = StepRecord(id: 4, description: "custom", outcome: "ok", ms: 1, effectState: .notIssued)

        #expect(TaskEngine.tookEffect(observed))
        #expect(TaskEngine.tookEffect(verified))
        #expect(!TaskEngine.tookEffect(disproven))
        #expect(!TaskEngine.tookEffect(notIssued))
    }

    @Test func jobManagerPausedAndNeedsAttentionAreActiveNonTerminalAndNotEvicted() async {
        let jm = JobManager(keepDelivered: 1, keepUnread: 1)
        let pausedId = await jm.start("paused-job") { _ in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return "done"
        }
        await jm.setState(pausedId, .paused, progress: "waiting for user")
        let st = await jm.status(pausedId)
        #expect(st?.state == .paused)
        #expect(st?.state.isActive == true)
        #expect(st?.state.isTerminal == false)
        #expect(JobManager.State.needsAttention.isActive == true)
        #expect(JobManager.State.needsAttention.isTerminal == false)
        #expect(JobManager.State.needsConfirmation.isTerminal == false)

        // Wait on a paused job returns immediately with .paused instead of blocking the full timeout.
        let waited = await jm.wait(pausedId, timeoutMs: 2_000)
        #expect(waited?.state == .paused)

        // Completing multiple unrelated jobs must not evict the paused job.
        for i in 0..<4 {
            let doneId = await jm.start("done-\(i)") { _ in "ok" }
            _ = await jm.wait(doneId, timeoutMs: 1_000)
            await jm.delivered(doneId)
        }
        #expect(await jm.status(pausedId)?.state == .paused)
        let cancelled = await jm.cancel(pausedId)
        #expect(cancelled?.state == .cancelled)
    }

    @Test func privacyPolicyCombinesAxesIndependentlyAndFailsClosed() {
        let localFull = PrivacyPolicy(inference: .localOnly, disclosure: .full)
        let remoteStruct = PrivacyPolicy(inference: .configured, disclosure: .structural)
        let combined = localFull.mostRestrictive(with: remoteStruct)
        #expect(combined == .localEngine)
        #expect(!combined.allowsRemoteInference)
        #expect(PrivacyPolicy.fromEnvironment([:]) == .full)
        #expect(PrivacyPolicy.fromEnvironment([PrivacyPolicy.ceilingVariable: "structural"]) == .structural)
        #expect(PrivacyPolicy.fromEnvironment([PrivacyPolicy.ceilingVariable: "local_only:full"]) == localFull)
        #expect(PrivacyPolicy.fromEnvironment([PrivacyPolicy.ceilingVariable: "bogus-value"]) == .localEngine)
    }

    @Test func taskEngineAcceptsInjectedStrokeBank() {
        let isolated = StrokeBank()
        let engine = TaskEngine(desktop: FakeDesktop(), planner: nil, strokes: isolated)
        #expect(engine.strokes === isolated)
        #expect(engine.strokes !== StrokeBank.shared)
    }
}
