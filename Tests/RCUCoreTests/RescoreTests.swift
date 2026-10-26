import Foundation
import Testing
@testable import RCUCore

private let localSuite = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("bench/suite")

private func attempt(_ id: String, start: Double, seconds: Double, task: String = "G7", retained: [String] = []) -> StoredTrial {
    let provenance = retained.isEmpty ? nil : TrialProvenance(
        hostModel: "h", hostEffort: "e", build: "b", recorderBuild: nil, promptHash: nil, verifierVersion: "G7-v2", protocolName: nil,
        resetAt: nil, artifacts: retained.map { ArtifactIdentity(path: "sandbox/g7/circle.kra", sha256: "abc", bytes: 3, retainedAs: $0) })
    let record = TrialRecord(task: task, arm: "plugin", trial: 1, startedAt: Date(timeIntervalSince1970: start), seconds: seconds,
                             verified: true, hostTurns: 1, capSeconds: 600, attemptId: retained.isEmpty ? nil : id, provenance: provenance)
    return StoredTrial(id: id, path: id, record: record)
}

private func candidate(_ path: String, at time: Double) -> ArtifactCandidate {
    ArtifactCandidate(path: path, modifiedAt: Date(timeIntervalSince1970: time), sha256: "f00d", bytes: 10)
}

@Test func artifactIsAttributedOnlyToTheAttemptWhoseWindowContainsIt() {
    let attempts = [attempt("a", start: 100, seconds: 50), attempt("b", start: 300, seconds: 40)]
    let targets = Rescoring.plan(attempts: attempts, candidates: [candidate("sandbox/g7/circle.kra", at: 335)])
    #expect(targets.map(\.attempt.id) == ["a", "b"])
    #expect(targets[0].artifact == nil)
    #expect(targets[0].basis.contains("no artifact"))
    #expect(targets[1].artifact?.path == "sandbox/g7/circle.kra")
    #expect(targets[1].basis.contains("modified"))
}

@Test func artifactsOutsideEveryWindowOrInOverlapsStayUnattributed() {
    let attempts = [attempt("a", start: 100, seconds: 50), attempt("b", start: 120, seconds: 50)]
    let overlap = Rescoring.plan(attempts: attempts, candidates: [candidate("x.kra", at: 130)])
    #expect(overlap.allSatisfy { $0.artifact == nil })
    #expect(overlap.allSatisfy { $0.basis.contains("ambiguous") })
    let later = Rescoring.plan(attempts: attempts, candidates: [candidate("x.kra", at: 5000)])
    #expect(later.allSatisfy { $0.artifact == nil && !$0.basis.contains("ambiguous") })
    #expect(Rescoring.plan(attempts: attempts, candidates: [candidate("x.kra", at: 172)]).compactMap(\.artifact).count == 1)
}

@Test func retainedArtifactsAreUsedDirectly() {
    let kept = attempt("G7-plugin-new", start: 100, seconds: 50, retained: ["artifacts/G7-plugin-new/circle.kra"])
    let targets = Rescoring.plan(attempts: [kept], candidates: [], retained: ["artifacts/G7-plugin-new/circle.kra": candidate("artifacts/G7-plugin-new/circle.kra", at: 140)])
    #expect(targets.first?.artifact?.path == "artifacts/G7-plugin-new/circle.kra")
    #expect(targets.first?.basis.contains("retained") == true)
    let lost = Rescoring.plan(attempts: [kept], candidates: [], retained: [:])
    #expect(lost.first?.artifact == nil && lost.first?.basis.contains("missing") == true)
}

/// Reads the author's recorded benchmark trials, which stay local (git-ignored); skipped in a fresh checkout.
@Test(.enabled(if: FileManager.default.fileExists(atPath: localSuite.appendingPathComponent("results").path)))
func storedG7AttemptsMapToTheOneSurvivingSandboxArtifact() throws {
    let suite = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("bench/suite")
    let trials = try TrialStore.load(from: [suite.appendingPathComponent("results"), suite.appendingPathComponent("history")], relativeTo: suite)
        .filter { $0.record.task == "G7" }
    #expect(trials.count == 12)
    let mtime = try #require(ISO8601DateFormatter().date(from: "2026-10-13T09:06:30Z"))
    let targets = Rescoring.plan(attempts: trials, candidates: [ArtifactCandidate(path: "sandbox/g7/circle.kra", modifiedAt: mtime, sha256: "s", bytes: 1)])
    #expect(targets.count == trials.count)
    #expect(targets.filter { $0.artifact != nil }.map(\.attempt.id) == ["results/builtin/G7-3.json"])
}

@Test func reportKeepsEveryAttemptAndExposesOnlyRescoredVerdicts() throws {
    let report = RescoreReport(task: "G7", verifierVersion: "G7-v2", generatedAt: Date(timeIntervalSince1970: 0), thresholds: ["minIoU": 0.95],
                               searched: ["sandbox/g7/circle.kra"], entries: [
        RescoreEntry(attempt: "results/builtin/G7-3.json", arm: "builtin", trial: 3, startedAt: Date(timeIntervalSince1970: 0),
                     recordedVerified: true, recordedVerifierVersion: nil, status: .rescored,
                     artifact: candidate("sandbox/g7/circle.kra", at: 1), basis: "modified inside the window", verified: false,
                     issues: ["the background is not transparent"], metrics: ["iou": 0.97]),
        RescoreEntry(attempt: "results/plugin/G7-5.json", arm: "plugin", trial: 5, startedAt: Date(timeIntervalSince1970: 0),
                     recordedVerified: true, recordedVerifierVersion: nil, status: .unavailable, artifact: nil,
                     basis: "no artifact attributable to this attempt", verified: nil, issues: [], metrics: nil),
    ])
    let enc = JSONEncoder()
    enc.dateEncodingStrategy = .iso8601
    let dec = JSONDecoder()
    dec.dateDecodingStrategy = .iso8601
    let back = try dec.decode(RescoreReport.self, from: enc.encode(report))
    #expect(back == report)
    #expect(back.schema == RescoreReport.currentSchema)
    let verdicts = back.verdicts(source: "derived/g7-rescore-v2/rescore.json")
    #expect(verdicts.keys.sorted() == ["results/builtin/G7-3.json"])
    #expect(verdicts["results/builtin/G7-3.json"] == RescoreVerdict(verifierVersion: "G7-v2", verified: false,
                                                                     issues: ["the background is not transparent"],
                                                                     source: "derived/g7-rescore-v2/rescore.json"))
    #expect(back.markdown.contains("results/plugin/G7-5.json") && back.markdown.contains("unavailable"))
}
