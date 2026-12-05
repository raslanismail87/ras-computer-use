import Foundation
import Synchronization
import Testing
@testable import RCUModels
@testable import RCUCore

private final class StubJudge: Judge, Sendable {
    let label: String
    let calls = Mutex<Int>(0)
    let handler: @Sendable ([JudgeItem], [Question]) async throws -> Verdict

    init(label: String, handler: @escaping @Sendable ([JudgeItem], [Question]) async throws -> Verdict) {
        self.label = label
        self.handler = handler
    }

    func decide(state: [JudgeItem], questions: [Question], sessionId: String) async throws -> Verdict {
        calls.withLock { $0 += 1 }
        return try await handler(state, questions)
    }
}

private final class StubHealer: CandidateHealer, Sendable {
    let result: HealResult?

    init(_ result: HealResult?) { self.result = result }

    func pickCandidate(query: String, roleHint: String?, candidates: [HealCandidate], deadlineMs: Int) async -> HealResult? {
        result
    }
}

@Suite("Wave 3 FoundationModels & HealPolicy")
struct Wave3FoundationModelsTests {

    @Test("HealMode defaults to off and HealResult formats exact audit string")
    func healModeDefaultAndAuditString() {
        #expect(HealMode.default == .off)
        let result = HealResult(
            candidateIndex: 1,
            originalQuery: "Weighted",
            resolvedRef: "e14",
            resolvedLabel: "Gewichtet",
            confidence: 0.92,
            reason: "German localization of Weighted"
        )
        #expect(result.auditNote == "healed: <Weighted -> e14 Gewichtet>")
    }

    @Test("HealPolicy.filterSafeCandidates strips destructive, save, overwrite, purchase, permission, and file-chooser controls while keeping harmless controls")
    func filterSafeCandidatesStripsUnsafeControls() {
        let elements: [UIElement] = [
            UIElement(ref: "e1", role: "AXButton", title: "Delete"),
            UIElement(ref: "e2", role: "AXButton", title: "Löschen"),
            UIElement(ref: "e3", role: "AXButton", title: "Save"),
            UIElement(ref: "e4", role: "AXButton", title: "Sichern…"),
            UIElement(ref: "e5", role: "AXButton", title: "Overwrite"),
            UIElement(ref: "e6", role: "AXButton", title: "Purchase"),
            UIElement(ref: "e7", role: "AXButton", title: "Send"),
            UIElement(ref: "e8", role: "AXButton", title: "Submit"),
            UIElement(ref: "e9", role: "AXButton", title: "Allow"),
            UIElement(ref: "e10", role: "AXButton", title: "Open…"),
            UIElement(ref: "e11", role: "AXButton", title: "Choose File…"),
            UIElement(ref: "e12", role: "AXButton", title: "Gewichtet"),
            UIElement(ref: "e13", role: "AXButton", title: "Größe"),
            UIElement(ref: "e14", role: "AXSlider", title: "Opacity"),
            UIElement(ref: "e15", role: "AXSecureTextField", title: "Password"),
            UIElement(ref: "e16", role: "AXButton", title: "Disabled Safe", enabled: false),
        ]

        let safe = HealPolicy.filterSafeCandidates(elements, allow: [])
        #expect(safe.map(\.label) == ["Gewichtet", "Größe", "Opacity"])
        #expect(safe.map(\.ref) == ["e12", "e13", "e14"])
        #expect(safe.map(\.index) == [0, 1, 2])
    }

    @Test("HealPolicy.filterSafeCandidates never allows file-chooser controls even when all RiskClass values are allowed")
    func fileChooserNeverAllowedEvenWithFullAllow() {
        let elements: [UIElement] = [
            UIElement(ref: "e1", role: "AXButton", title: "Open…"),
            UIElement(ref: "e2", role: "AXButton", title: "Choose File"),
            UIElement(ref: "e3", role: "AXButton", title: "Browse", identifier: "openPanelButton"),
            UIElement(ref: "e4", role: "AXButton", title: "Save"),
            UIElement(ref: "e5", role: "AXButton", title: "Delete"),
            UIElement(ref: "e6", role: "AXButton", title: "Opacity"),
        ]

        let allRisks = Set(RiskClass.allCases)
        let safe = HealPolicy.filterSafeCandidates(elements, allow: allRisks)
        #expect(safe.map(\.label) == ["Save", "Delete", "Opacity"])
        #expect(!safe.contains { ["Open…", "Choose File", "Browse"].contains($0.label) })
    }

    @Test("HealPolicy hard guardrails enforce max 1 attempt, no uncertain receipt retry, no done check, and >= 0.75 confidence")
    func healPolicyHardGuardrails() {
        let pressStep = Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Opacity"))
        let openFileStep = Step(id: 2, action: .openFile, target: nil, text: "/tmp/a.txt")

        #expect(HealPolicy.canHeal(mode: .off, step: pressStep, attemptsUsed: 0, isUncertainReceipt: false, isDoneCheck: false) == false)
        #expect(HealPolicy.canHeal(mode: .safe, step: pressStep, attemptsUsed: 0, isUncertainReceipt: false, isDoneCheck: false) == true)
        #expect(HealPolicy.canHeal(mode: .safe, step: pressStep, attemptsUsed: 1, isUncertainReceipt: false, isDoneCheck: false) == false)
        #expect(HealPolicy.canHeal(mode: .safe, step: pressStep, attemptsUsed: 0, isUncertainReceipt: true, isDoneCheck: false) == false)
        #expect(HealPolicy.canHeal(mode: .safe, step: pressStep, attemptsUsed: 0, isUncertainReceipt: false, isDoneCheck: true) == false)
        #expect(HealPolicy.canHeal(mode: .safe, step: openFileStep, attemptsUsed: 0, isUncertainReceipt: false, isDoneCheck: false) == false)

        let lowConf = HealResult(candidateIndex: 0, originalQuery: "Op", resolvedRef: "e1", resolvedLabel: "Opacity", confidence: 0.74, reason: "guess")
        let atFloor = HealResult(candidateIndex: 0, originalQuery: "Op", resolvedRef: "e1", resolvedLabel: "Opacity", confidence: 0.75, reason: "clear")
        let outOfRange = HealResult(candidateIndex: 2, originalQuery: "Op", resolvedRef: "e1", resolvedLabel: "Opacity", confidence: 0.99, reason: "oob")

        #expect(HealPolicy.accepts(nil, candidateCount: 2) == false)
        #expect(HealPolicy.accepts(lowConf, candidateCount: 2) == false)
        #expect(HealPolicy.accepts(atFloor, candidateCount: 2) == true)
        #expect(HealPolicy.accepts(outOfRange, candidateCount: 2) == false)
    }

    @Test("Graceful fallback when healer returns nil or low confidence < 0.75")
    func healerNilAndLowConfidenceFallback() async {
        let candidates = [HealCandidate(index: 0, ref: "e12", role: "AXButton", label: "Gewichtet")]

        let nilHealer = StubHealer(nil)
        let r1 = await nilHealer.pickCandidate(query: "Weighted", roleHint: "AXButton", candidates: candidates, deadlineMs: 500)
        #expect(!HealPolicy.accepts(r1, candidateCount: candidates.count))

        let lowHealer = StubHealer(HealResult(candidateIndex: 0, originalQuery: "Weighted", resolvedRef: "e12", resolvedLabel: "Gewichtet", confidence: 0.62, reason: "weak"))
        let r2 = await lowHealer.pickCandidate(query: "Weighted", roleHint: "AXButton", candidates: candidates, deadlineMs: 500)
        #expect(!HealPolicy.accepts(r2, candidateCount: candidates.count))
    }

    @Test("JudgeFactory routes RCU_LOCAL_JUDGE=1 to HybridJudge with cloud escalation on local failure or low confidence")
    func judgeFactoryPreferLocalAndEscalation() async throws {
        let client = OpenRouterClient(key: "sk-test-key")
        let localFail = StubJudge(label: "local") { _, _ in
            throw ModelError.unavailable("low confidence")
        }
        let remoteOK = StubJudge(label: "remote") { _, _ in
            Verdict(answers: ["q1": .yesNo(0.95)], usage: ModelUsage(model: "openrouter/test", latencyMs: 12))
        }

        let judge = JudgeFactory.makeJudge(
            remoteClient: client,
            preferLocal: true,
            localAvailable: true,
            makeLocal: { localFail },
            makeRemote: { _ in remoteOK }
        )
        #expect(judge is HybridJudge)

        let verdict = try await judge!.decide(state: [.text("window")], questions: [.yesNo("q1", "Is it ready?")], sessionId: "s1")
        #expect(localFail.calls.withLock { $0 } == 1)
        #expect(remoteOK.calls.withLock { $0 } == 1)
        #expect(verdict.answers["q1"] == .yesNo(0.95))
    }

    @Test("HybridJudge keeps high-confidence local verdict without calling remote")
    func hybridJudgeUsesLocalWhenConfident() async throws {
        let localOK = StubJudge(label: "local") { _, _ in
            Verdict(answers: ["q1": .yesNo(0.92)], usage: ModelUsage(model: LocalFoundationJudge.modelName, latencyMs: 5))
        }
        let remoteUnused = StubJudge(label: "remote") { _, _ in
            Verdict(answers: ["q1": .yesNo(0.1)], usage: ModelUsage(model: "openrouter/test", latencyMs: 50))
        }

        let hybrid = HybridJudge(local: localOK, remote: remoteUnused)
        let verdict = try await hybrid.decide(state: [.text("window")], questions: [.yesNo("q1", "Visible?")], sessionId: "s1")
        #expect(localOK.calls.withLock { $0 } == 1)
        #expect(remoteUnused.calls.withLock { $0 } == 0)
        #expect(verdict.answers["q1"] == .yesNo(0.92))
    }

    @Test("HybridJudge escalates to remote when local returns low-confidence choice")
    func hybridJudgeEscalatesOnLowConfidenceChoice() async throws {
        let localLow = StubJudge(label: "local") { _, _ in
            Verdict(answers: ["pick": .choice("1", probabilities: ["1": 0.55], confidence: 0.55)], usage: ModelUsage(model: LocalFoundationJudge.modelName, latencyMs: 5))
        }
        let remoteOK = StubJudge(label: "remote") { _, _ in
            Verdict(answers: ["pick": .choice("2", probabilities: ["2": 0.94], confidence: 0.94)], usage: ModelUsage(model: "openrouter/test", latencyMs: 40))
        }

        let hybrid = HybridJudge(local: localLow, remote: remoteOK)
        let verdict = try await hybrid.decide(
            state: [.text("marks")],
            questions: [.choice("pick", "Which mark?", ["1": "a", "2": "b"])],
            sessionId: "s1"
        )
        #expect(localLow.calls.withLock { $0 } == 1)
        #expect(remoteOK.calls.withLock { $0 } == 1)
        #expect(verdict.answers["pick"] == .choice("2", probabilities: ["2": 0.94], confidence: 0.94))
    }

    @Test("JudgeFactory provides zero-key offline fallback to local judge and healer when no cloud key is configured")
    func judgeFactoryZeroKeyOfflineFallback() {
        let localStub = StubJudge(label: "local") { _, _ in
            Verdict(answers: [:], usage: ModelUsage(model: LocalFoundationJudge.modelName, latencyMs: 1))
        }
        let zeroKeyJudge = JudgeFactory.makeJudge(
            remoteClient: nil,
            preferLocal: false,
            localAvailable: true,
            makeLocal: { localStub },
            makeRemote: { _ in fatalError("should not build remote") }
        )
        #expect(zeroKeyJudge != nil)
        #expect((zeroKeyJudge as? StubJudge)?.label == "local")

        let noModelJudge = JudgeFactory.makeJudge(
            remoteClient: nil,
            preferLocal: false,
            localAvailable: false,
            makeLocal: { localStub },
            makeRemote: { _ in fatalError("should not build remote") }
        )
        #expect(noModelJudge == nil)

        let healerAvailable = JudgeFactory.makeHealer(localAvailable: true, makeLocal: { StubHealer(nil) })
        let healerUnavailable = JudgeFactory.makeHealer(localAvailable: false, makeLocal: { StubHealer(nil) })
        #expect(healerAvailable != nil)
        #expect(healerUnavailable == nil)
    }
}
