import Foundation
import Testing
@testable import RCUCore

private let localSuite = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("bench/suite")

private let legacyJSON = """
{
  "arm" : "plugin",
  "capSeconds" : 600,
  "environment" : {
    "Krita" : "5.3.4",
    "host model" : "claude-opus-5-5",
    "macOS" : "Version 26.5.2 (Build 25F84)"
  },
  "hostTurns" : 1,
  "notes" : "build H",
  "seconds" : 41.04096078872681,
  "startedAt" : "2026-10-13T07:19:49Z",
  "task" : "G7",
  "trial" : 6,
  "verified" : true
}
"""

private struct VerifierCrash: Error, CustomStringConvertible {
    var description: String { "mergedimage.png is not a readable image" }
}

private func decoder() -> JSONDecoder {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return d
}

private func provenance(host: String? = "claude-opus-5-5") -> TrialProvenance {
    TrialProvenance(hostModel: host, hostEffort: "high", build: "sha256:abc", recorderBuild: "sha256:rec", promptHash: "p1",
                    verifierVersion: "G7-v2", protocolName: "interleaved-ABAB", resetAt: nil, artifacts: [])
}

@Test func legacyRecordLoadsWithUnknownProvenance() throws {
    let record = try decoder().decode(TrialRecord.self, from: Data(legacyJSON.utf8))
    #expect(record.schemaVersion == 1)
    #expect(record.attemptId == nil)
    #expect(record.provenance == nil)
    #expect(record.isLegacy)
    #expect(record.seconds == 41.04096078872681 && record.verified && record.trial == 6)
    #expect(record.host == .legacyLabel("claude-opus-5-5"))
    #expect(record.host.declared == nil)
    #expect(record.host.label == "claude-opus-5-5 (legacy label; same as the former recorder default)")
    #expect(HostIdentity.legacyLabel("GPT-6").label == "GPT-6 (legacy label)")
    #expect(record.unknownProvenance == TrialProvenance.factNames)
}

/// Reads the author's recorded benchmark trials, which stay local (git-ignored); skipped in a fresh checkout.
@Test(.enabled(if: FileManager.default.fileExists(atPath: localSuite.appendingPathComponent("results").path)))
func everyStoredSuiteRecordStillLoads() throws {
    let suite = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("bench/suite")
    let trials = try TrialStore.load(from: [suite.appendingPathComponent("results"), suite.appendingPathComponent("history")],
                                     relativeTo: suite)
    #expect(trials.count >= 50)
    #expect(trials.filter(\.record.isLegacy).allSatisfy { $0.record.unknownProvenance == TrialProvenance.factNames })
    #expect(trials.filter { !$0.record.isLegacy }.allSatisfy { $0.record.attemptId != nil && $0.record.provenance != nil })
    #expect(Set(trials.map(\.id)).count == trials.count)
    #expect(trials.contains { $0.id == "results/plugin/G7-5.json" } && trials.contains { $0.id == "history/build-G-protocol/G7-5.json" })
}

@Test func provenanceWritesExplicitUnknownsAndRoundTrips() throws {
    var p = provenance(host: nil)
    p.hostEffort = nil
    let record = TrialRecord(task: "G1", arm: "plugin", trial: 1, startedAt: Date(timeIntervalSince1970: 100), seconds: 12,
                             verified: true, hostTurns: 1, capSeconds: 600, attemptId: "G1-plugin-1", provenance: p)
    let data = try TrialStore.encode(record)
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let stored = try #require(object["provenance"] as? [String: Any])
    #expect(stored["hostModel"] is NSNull)
    #expect(stored["hostEffort"] is NSNull)
    #expect((stored["unknown"] as? [String]) == ["hostModel", "hostEffort", "resetAt"])
    #expect(object["schemaVersion"] as? Int == TrialRecord.currentSchema)
    let back = try decoder().decode(TrialRecord.self, from: data)
    #expect(back == record)
    #expect(back.host == .unknown)
}

@Test func missingHostNeverBecomesADefaultModel() {
    #expect(TrialProvenance.declared(option: nil, environment: nil) == nil)
    #expect(TrialProvenance.declared(option: "  ", environment: "") == nil)
    #expect(TrialProvenance.declared(option: nil, environment: " GPT-6 ") == "GPT-6")
    #expect(TrialProvenance.declared(option: "claude-opus-5-5", environment: "GPT-6") == "claude-opus-5-5")
    let record = TrialRecorder.makeRecord(attemptId: "G3-plugin-x", task: "G3", arm: "plugin", trial: 1,
                                          startedAt: Date(timeIntervalSince1970: 0), endedAt: Date(timeIntervalSince1970: 9),
                                          hostTurns: 1, capSeconds: 600, verification: .success([]), environment: ["macOS": "26"],
                                          provenance: provenance(host: nil), notes: nil)
    #expect(record.host == .unknown)
    #expect(record.provenance?.hostModel == nil)
    #expect(record.environment["host model"] == nil)
    #expect(record.unknownProvenance.contains("hostModel"))
}

@Test func verifierExceptionBecomesACappedFailedAttempt() {
    let record = TrialRecorder.makeRecord(attemptId: "G7-plugin-y", task: "G7", arm: "plugin", trial: 2,
                                          startedAt: Date(timeIntervalSince1970: 1000), endedAt: Date(timeIntervalSince1970: 1042.5),
                                          hostTurns: 1, capSeconds: 600, verification: .failure(VerifierCrash()), environment: [:],
                                          provenance: provenance(), notes: "operator note")
    #expect(!record.verified)
    #expect(record.seconds == 42.5)
    #expect(record.scoredSeconds == 600)
    #expect(record.verifierError == "mergedimage.png is not a readable image")
    #expect(record.verifierIssues == [])
    #expect(record.notes == "operator note | verifier error: mergedimage.png is not a readable image")
    #expect(record.endedAt == Date(timeIntervalSince1970: 1042.5))
}

@Test func verifierIssuesFailAndPassingVerificationSucceeds() {
    let failed = TrialRecorder.makeRecord(attemptId: "a", task: "G1", arm: "builtin", trial: 1, startedAt: Date(timeIntervalSince1970: 0),
                                          endedAt: Date(timeIntervalSince1970: 30), hostTurns: 4, capSeconds: 600,
                                          verification: .success(["the first line is not bold"]), environment: [:], provenance: provenance(), notes: nil)
    #expect(!failed.verified && failed.verifierIssues == ["the first line is not bold"] && failed.verifierError == nil)
    #expect(failed.notes == "verifier: the first line is not bold")
    let passed = TrialRecorder.makeRecord(attemptId: "b", task: "G1", arm: "builtin", trial: 2, startedAt: Date(timeIntervalSince1970: 0),
                                          endedAt: Date(timeIntervalSince1970: 30), hostTurns: 4, capSeconds: 600,
                                          verification: .success([]), environment: [:], provenance: provenance(), notes: nil)
    #expect(passed.verified && passed.scoredSeconds == 30 && passed.notes == nil)
}

@Test func attemptIdentifiersAreFreshAndPathSafe() {
    let start = Date(timeIntervalSince1970: 1_791_874_937)
    let a = TrialRecorder.newAttemptId(task: "G7", arm: "plugin", startedAt: start)
    let b = TrialRecorder.newAttemptId(task: "G7", arm: "plugin", startedAt: start)
    #expect(a != b)
    #expect(a.hasPrefix("G7-plugin-20261013T070217Z-"))
    #expect(TrialRecorder.isValidIdentifier(a))
    for bad in ["", "../G7-1", "a/b", "G7 1", ".hidden", String(repeating: "x", count: 129)] {
        #expect(!TrialRecorder.isValidIdentifier(bad), "\(bad)")
    }
}
