import Foundation
import Testing
@testable import RCUCore

private let manifest = SuiteManifest.shortTasks
private let speedTasks = ["G1", "G2", "G3", "G4", "G5", "G7"]

private func evidence(_ task: String, _ arm: String, _ seconds: Double, n: Int, verified: Bool = true, host: String? = "claude-opus-5-5",
                      effort: String? = "high", build: String? = "sha256:L", proto: String? = "interleaved-ABAB",
                      verifier: String? = nil, cap: Double = 600, legacy: Bool = false) -> EvidenceTrial {
    let start = Date(timeIntervalSince1970: Double(speedTasks.firstIndex(of: task) ?? 9) * 10_000 + Double(n) * 200 + (arm == "plugin" ? 0 : 100))
    let provenance = legacy ? nil : TrialProvenance(hostModel: host, hostEffort: effort, build: arm == "plugin" ? build : nil, recorderBuild: nil,
                                                    promptHash: "p", verifierVersion: verifier ?? manifest.task(task)?.verifierVersion,
                                                    protocolName: proto, resetAt: nil, artifacts: [])
    var record = TrialRecord(task: task, arm: arm, trial: n, startedAt: start, seconds: seconds, verified: verified, hostTurns: 1,
                             capSeconds: cap, attemptId: legacy ? nil : "\(task)-\(arm)-\(n)", provenance: provenance)
    if legacy { record.schemaVersion = 1; record.environment = ["host model": host ?? ""] }
    return EvidenceTrial(id: legacy ? "results/\(arm)/\(task)-\(n).json" : "\(task)-\(arm)-\(n)", record: record)
}

private func fullSuite(plugin: Double = 10, baseline: Double = 60, _ change: (String, String, Int, inout EvidenceTrial) -> Void = { _, _, _, _ in }) -> [EvidenceTrial] {
    var all: [EvidenceTrial] = []
    for task in speedTasks { for n in 1...3 { for arm in ["plugin", "builtin"] {
        var e = evidence(task, arm, arm == "plugin" ? plugin : baseline, n: n)
        change(task, arm, n, &e)
        all.append(e)
    } } }
    return all
}

private func codes(_ e: SuiteEvaluation) -> Set<String> { Set(e.reasons.map(\.code)) }

@Test func manifestDeclaresTheOriginalProtocol() throws {
    #expect(manifest.tasks.map(\.id) == ["G1", "G2", "G3", "G4", "G5", "G6", "G7"])
    #expect(manifest.speedupTasks.map(\.id) == speedTasks)
    #expect(manifest.tasks.allSatisfy { $0.capSeconds == 600 && $0.minTrialsPerArm == 3 })
    #expect(manifest.targetGeometricMean == 5 && manifest.floorSpeedup == 3)
    #expect(try #require(manifest.task("G6")).separateReason != nil)
    #expect(manifest.task("G7")?.verifierVersion == "G7-v2")
    #expect(manifest.requiredProtocol == "interleaved-ABAB")
}

@Test func eligibleCompleteSuiteCanPass() {
    let e = SuiteAcceptance.evaluate(fullSuite(), manifest: manifest)
    #expect(e.reasons.isEmpty, "\(e.reasons)")
    #expect(e.eligible && e.accepted && e.status == .eligiblePass)
    #expect(abs(e.diagnostic.geometricMeanSpeedup - 6) < 1e-9)
    #expect(e.markdown.contains("ELIGIBLE PASS"))
}

@Test func eligibleSuiteKeepsTheTargetAndFloor() {
    let slowTask = fullSuite { task, arm, _, e in if task == "G3" && arm == "builtin" { e.record.seconds = 29 } }
    let floor = SuiteAcceptance.evaluate(slowTask, manifest: manifest)
    #expect(floor.eligible && !floor.accepted && floor.status == .eligibleFail)
    #expect(floor.diagnostic.minimumSpeedup < 3)
    let lowMean = SuiteAcceptance.evaluate(fullSuite(plugin: 10, baseline: 49), manifest: manifest)
    #expect(lowMean.eligible && !lowMean.accepted)
    let aboveTarget = SuiteAcceptance.evaluate(fullSuite(plugin: 10, baseline: 50.5), manifest: manifest)
    #expect(aboveTarget.accepted)
}

@Test func oneFastG1PairIsANumericDiagnosticOnly() {
    let e = SuiteAcceptance.evaluate([evidence("G1", "plugin", 1, n: 1), evidence("G1", "builtin", 100, n: 1)], manifest: manifest)
    #expect(e.diagnostic.tasks.map(\.task) == ["G1"])
    #expect(e.diagnostic.meetsNumericTargets)
    #expect(!e.eligible && !e.accepted && e.status == .ineligible)
    #expect(codes(e).isSuperset(of: ["missing-task", "insufficient-trials"]))
    #expect(e.reasons.filter { $0.code == "missing-task" }.map(\.task) == ["G2", "G3", "G4", "G5", "G7"])
    #expect(e.markdown.contains("INELIGIBLE") && e.markdown.contains("numeric diagnostic"))
}

@Test func fewerThanThreeTrialsCannotPass() {
    let e = SuiteAcceptance.evaluate(fullSuite().filter { !($0.record.task == "G4" && $0.record.arm == "builtin" && $0.record.trial == 3) },
                                     manifest: manifest)
    #expect(!e.eligible)
    #expect(e.reasons.map(\.code) == ["insufficient-trials"])
    #expect(e.reasons.first?.task == "G4" && e.reasons.first?.arm == "builtin")
}

@Test func mixedOrUnknownHostCannotPass() {
    let mixed = SuiteAcceptance.evaluate(fullSuite { task, arm, _, e in
        if task == "G5" && arm == "plugin" { e.record.provenance?.hostModel = "GPT-6" } }, manifest: manifest)
    #expect(!mixed.eligible && codes(mixed) == ["mixed-host"])
    #expect(mixed.cohorts.map(\.label) == ["host GPT-6", "host claude-opus-5-5"])
    let unknown = SuiteAcceptance.evaluate(fullSuite { _, _, n, e in if n == 2 { e.record.provenance?.hostModel = nil } }, manifest: manifest)
    #expect(!unknown.eligible && codes(unknown).contains("unknown-host"))
    #expect(unknown.cohorts.contains { $0.label == "host unknown" })
}

@Test func incompatibleEffortBuildOrProtocolCannotPass() {
    let effort = SuiteAcceptance.evaluate(fullSuite { _, arm, _, e in if arm == "builtin" { e.record.provenance?.hostEffort = "low" } }, manifest: manifest)
    #expect(codes(effort) == ["mixed-effort"])
    let build = SuiteAcceptance.evaluate(fullSuite { task, arm, _, e in if task == "G7" && arm == "plugin" { e.record.provenance?.build = "sha256:M" } },
                                         manifest: manifest)
    #expect(codes(build) == ["mixed-build"])
    let noBuild = SuiteAcceptance.evaluate(fullSuite { _, arm, n, e in if arm == "plugin" && n == 1 { e.record.provenance?.build = nil } }, manifest: manifest)
    #expect(codes(noBuild) == ["unknown-build"])
    let proto = SuiteAcceptance.evaluate(fullSuite { _, _, _, e in e.record.provenance?.protocolName = "sequential" }, manifest: manifest)
    #expect(codes(proto) == ["protocol-mismatch"])
    let noProto = SuiteAcceptance.evaluate(fullSuite { _, _, n, e in if n == 3 { e.record.provenance?.protocolName = nil } }, manifest: manifest)
    #expect(codes(noProto) == ["unknown-protocol"])
    for e in [effort, build, noBuild, proto, noProto] { #expect(!e.eligible && !e.accepted) }
}

@Test func blockedArmsAreNotInterleaved() {
    let blocked = fullSuite { task, arm, n, e in
        if task == "G5" { e.record.startedAt = Date(timeIntervalSince1970: 900_000 + Double((arm == "plugin" ? 10 : 0) + n)) }
    }
    let e = SuiteAcceptance.evaluate(blocked, manifest: manifest)
    #expect(codes(e) == ["not-interleaved"])
    #expect(e.reasons.first?.task == "G5")
}

@Test func legacyRecordsAndOlderVerifiersAreNotEligible() {
    let legacy = SuiteAcceptance.evaluate(fullSuite { task, arm, n, e in
        if task == "G2" { e = evidence(task, arm, arm == "plugin" ? 10 : 60, n: n, legacy: true) } }, manifest: manifest)
    #expect(codes(legacy).isSuperset(of: ["legacy-provenance"]))
    #expect(!legacy.eligible)
    #expect(legacy.cohorts.contains { $0.label == "host claude-opus-5-5 (legacy label; same as the former recorder default)" })
    let oldVerifier = SuiteAcceptance.evaluate(fullSuite { task, _, _, e in if task == "G7" { e.record.provenance?.verifierVersion = "G7-v1" } },
                                               manifest: manifest)
    #expect(codes(oldVerifier) == ["verifier-version"])
}

@Test func rescoredVerdictsReplaceOlderVerifiersAndAreDisclosed() {
    var trials = fullSuite { task, _, _, e in if task == "G7" { e.record.provenance?.verifierVersion = "G7-v1" } }
    for i in trials.indices where trials[i].record.task == "G7" {
        let fails = trials[i].record.arm == "builtin" && trials[i].record.trial == 1
        trials[i].rescore = RescoreVerdict(verifierVersion: "G7-v2", verified: !fails, issues: fails ? ["the background is not transparent"] : [],
                                           source: "derived/g7-rescore-v2/rescore.json")
    }
    let e = SuiteAcceptance.evaluate(trials, manifest: manifest)
    #expect(!codes(e).contains("verifier-version"))
    #expect(e.rescoreChanges.map(\.id) == ["G7-builtin-1"])
    #expect(e.rescoreChanges.first?.recordedVerified == true && e.rescoreChanges.first?.rescoredVerified == false)
    let g7 = e.diagnostic.tasks.first { $0.task == "G7" }
    #expect(g7?.baselineFailures == 1 && g7?.baselineMedian == 60)
    #expect(e.recordedDiagnostic != nil && e.recordedDiagnostic != e.diagnostic)
    #expect(e.cohorts.first?.recordedComparison == e.recordedDiagnostic)
    #expect(e.disclosures == ["G7 rescoring reached plugin 3 of 3, builtin 3 of 3 active records"])
    var partial = trials
    for i in partial.indices where partial[i].record.task == "G7" && partial[i].record.arm == "plugin" { partial[i].rescore = nil }
    let uneven = SuiteAcceptance.evaluate(partial, manifest: manifest)
    #expect(codes(uneven) == ["verifier-version"])
    #expect(uneven.disclosures.first?.contains("plugin 0 of 3, builtin 3 of 3") == true)
    #expect(uneven.disclosures.first?.contains("unevenly") == true)
}

@Test func failuresAndOverrunsCountAtTheManifestCap() {
    let trials = fullSuite { task, arm, n, e in
        guard task == "G1", arm == "plugin" else { return }
        if n == 1 { e.record.verified = false; e.record.seconds = 20; e.record.capSeconds = 120 }
        if n == 2 { e.record.seconds = 16_614; e.record.capSeconds = 99_999 }
    }
    let e = SuiteAcceptance.evaluate(trials, manifest: manifest)
    let g1 = e.diagnostic.tasks.first { $0.task == "G1" }
    #expect(g1?.pluginMedian == 600)
    #expect(g1?.pluginFailures == 1)
    #expect(e.disclosures.contains { $0.contains("cap") })
}

@Test func g6IsReportedSeparatelyAndNeverEntersTheSpeedup() throws {
    var trials = fullSuite()
    for n in 1...3 { trials.append(evidence("G6", "plugin", 30, n: n, verified: false)) }
    let e = SuiteAcceptance.evaluate(trials, manifest: manifest)
    #expect(!e.diagnostic.tasks.contains { $0.task == "G6" })
    #expect(!e.diagnostic.incomplete.contains("G6"))
    #expect(e.accepted)
    let g6 = try #require(e.separate.first)
    #expect(g6.task == "G6" && g6.pluginTrials == 3 && g6.pluginFailures == 3 && g6.pluginScoredMedian == 600 && g6.baselineTrials == 0)
    #expect(e.markdown.contains("Reported separately") && e.markdown.contains(manifest.task("G6")?.separateReason ?? "?"))
    #expect(e.protocolComplete == false)
}

@Test func unknownTasksAndArmsAreDisclosedNotCounted() {
    var trials = fullSuite()
    trials.append(evidence("G9", "plugin", 1, n: 1))
    trials.append(evidence("G1", "other", 1, n: 1))
    let e = SuiteAcceptance.evaluate(trials, manifest: manifest)
    #expect(e.accepted)
    #expect(e.ignored.sorted() == ["G1-other-1", "G9-plugin-1"])
}

@Test func historyFoldersAreAllListedWithReasons() {
    let folders = HistoryFolder.list(found: [("build-A", 2), ("new-folder", 1), ("build-H-hang", 2)],
                                     reasons: ["build-A": "G3 gate and formatting failures", "build-H-hang": "unbounded wait", "gone": "x"])
    #expect(folders.map(\.name) == ["build-A", "build-H-hang", "new-folder"])
    #expect(folders.last?.reason == HistoryFolder.undocumented)
    let e = SuiteAcceptance.evaluate(fullSuite(), manifest: manifest, history: folders)
    #expect(e.markdown.contains("build-H-hang") && e.markdown.contains("unbounded wait") && e.markdown.contains(HistoryFolder.undocumented))
}

@Test func evaluationIsIndependentOfInputOrder() {
    let trials = fullSuite { task, arm, n, e in if task == "G4" && arm == "plugin" && n == 2 { e.record.verified = false } }
    #expect(SuiteAcceptance.evaluate(trials, manifest: manifest) == SuiteAcceptance.evaluate(trials.reversed(), manifest: manifest))
}
