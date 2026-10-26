import Foundation
import Testing
@testable import RCUCore

private func scratchSuite() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-store-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func record(_ id: String?, seconds: Double = 10, arm: String = "plugin") -> TrialRecord {
    TrialRecord(task: "G1", arm: arm, trial: 1, startedAt: Date(timeIntervalSince1970: 100), seconds: seconds, verified: true,
                hostTurns: 1, capSeconds: 600, attemptId: id,
                provenance: TrialProvenance(hostModel: "h", hostEffort: "e", build: "b", recorderBuild: nil, promptHash: nil,
                                            verifierVersion: "G1-v1", protocolName: "interleaved-ABAB", resetAt: nil, artifacts: []))
}

@Test func writesANewAttemptUnderItsIdentity() throws {
    let root = try scratchSuite()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TrialStore(root: root)
    let url = try store.write(record("G1-plugin-a"))
    #expect(url.path == root.appendingPathComponent("results/plugin/G1-plugin-a.json").path)
    let loaded = try TrialStore.load(from: [root.appendingPathComponent("results")], relativeTo: root)
    #expect(loaded.map(\.id) == ["G1-plugin-a"])
    #expect(loaded.first?.record == record("G1-plugin-a"))
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("results/plugin").path)
    #expect(leftovers == ["G1-plugin-a.json"])
}

@Test func reusedIdentityLeavesTheOriginalBytesUnchanged() throws {
    let root = try scratchSuite()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TrialStore(root: root)
    let url = try store.write(record("G1-plugin-a", seconds: 10))
    let before = try Data(contentsOf: url)
    #expect(throws: TrialStoreError.alreadyExists(path: url.path)) { try store.write(record("G1-plugin-a", seconds: 99)) }
    #expect(try Data(contentsOf: url) == before)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
    #expect(leftovers == ["G1-plugin-a.json"])
    _ = try store.write(record("G1-plugin-b", seconds: 99))
    #expect(try Data(contentsOf: url) == before)
}

@Test func identityAlreadyArchivedInHistoryIsRefused() throws {
    let root = try scratchSuite()
    defer { try? FileManager.default.removeItem(at: root) }
    let archived = root.appendingPathComponent("history/build-X")
    try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: archived.appendingPathComponent("G1-plugin-a.json"))
    #expect(throws: TrialStoreError.duplicateAttemptId("G1-plugin-a", existing: "history/build-X/G1-plugin-a.json")) {
        try TrialStore(root: root).write(record("G1-plugin-a"))
    }
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("results/plugin/G1-plugin-a.json").path))
}

@Test func recordsWithoutASafeIdentityAreRefused() throws {
    let root = try scratchSuite()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TrialStore(root: root)
    #expect(throws: TrialStoreError.missingAttemptId) { try store.write(record(nil)) }
    #expect(throws: TrialStoreError.invalidIdentifier("../escape")) { try store.write(record("../escape")) }
    #expect(throws: TrialStoreError.invalidIdentifier("x/y")) { try store.write(record("ok", arm: "x/y")) }
}

@Test func storageFailuresAreReportedNotSwallowed() throws {
    let root = try scratchSuite()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("not a directory".utf8).write(to: root.appendingPathComponent("results"))
    do {
        _ = try TrialStore(root: root).write(record("G1-plugin-a"))
        Issue.record("write unexpectedly succeeded")
    } catch let error as TrialStoreError {
        guard case .io(let path, _) = error else { Issue.record("unexpected \(error)"); return }
        #expect(path.hasSuffix("results/plugin"))
        #expect(error.description.contains("NOT stored"))
    }
}

@Test func retainedArtifactsAreCopiedOnceUnderTheAttempt() throws {
    let root = try scratchSuite()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("sandbox/g7/circle.kra")
    try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("kra bytes".utf8).write(to: source)
    let store = TrialStore(root: root)
    let kept = try store.retain(artifacts: [source], attemptId: "G7-plugin-a")
    #expect(kept == ["artifacts/G7-plugin-a/circle.kra"])
    #expect(try Data(contentsOf: root.appendingPathComponent(kept[0])) == Data("kra bytes".utf8))
    try Data("changed".utf8).write(to: source)
    #expect(throws: TrialStoreError.alreadyExists(path: root.appendingPathComponent("artifacts/G7-plugin-a").path)) {
        try store.retain(artifacts: [source], attemptId: "G7-plugin-a")
    }
    #expect(try Data(contentsOf: root.appendingPathComponent(kept[0])) == Data("kra bytes".utf8))
}

@Test func resetMarkersRecordWhenTheTaskWasReset() throws {
    let root = try scratchSuite()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TrialStore(root: root)
    #expect(store.lastReset(task: "G2") == nil)
    try store.markReset(task: "G2", at: Date(timeIntervalSince1970: 50))
    #expect(store.lastReset(task: "G2") == Date(timeIntervalSince1970: 50))
    try store.markReset(task: "G2", at: Date(timeIntervalSince1970: 80))
    #expect(store.lastReset(task: "G2") == Date(timeIntervalSince1970: 80))
}
