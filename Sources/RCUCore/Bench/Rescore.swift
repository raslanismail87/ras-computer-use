import Foundation

/// A file found where a verifier reads, identified by content and modification time. Paths are relative to the suite root.
public struct ArtifactCandidate: Codable, Sendable, Equatable {
    public var path: String
    public var modifiedAt: Date
    public var sha256: String
    public var bytes: Int

    public init(path: String, modifiedAt: Date, sha256: String, bytes: Int) {
        self.path = path; self.modifiedAt = modifiedAt; self.sha256 = sha256; self.bytes = bytes
    }
}

public struct RescoreTarget: Sendable, Equatable {
    public var attempt: StoredTrial
    public var artifact: ArtifactCandidate?
    /// How the artifact was linked to the attempt, or why none was.
    public var basis: String
}

/// Links historical attempts to the artifacts that can still be judged. Nothing is presumed: an artifact counts for an
/// attempt only when it was retained with it, or when its modification time falls inside exactly one attempt's window.
public enum Rescoring {
    public static func plan(attempts: [StoredTrial], candidates: [ArtifactCandidate], retained: [String: ArtifactCandidate] = [:],
                            slack: TimeInterval = 2) -> [RescoreTarget] {
        let iso = ISO8601DateFormatter()
        func window(_ t: StoredTrial) -> ClosedRange<Date> {
            let end = t.record.endedAt ?? t.record.startedAt.addingTimeInterval(max(0, t.record.seconds))
            return t.record.startedAt.addingTimeInterval(-slack)...end.addingTimeInterval(slack)
        }
        var owner: [String: String] = [:], ambiguous: [String: [String]] = [:]
        for c in candidates {
            let hits = attempts.filter { $0.record.provenance?.artifacts.isEmpty ?? true }.filter { window($0).contains(c.modifiedAt) }.map(\.id)
            if hits.count == 1 { owner[hits[0]] = c.path } else if hits.count > 1 { for h in hits { ambiguous[h] = hits } }
        }
        return attempts.sorted { $0.id < $1.id }.map { t in
            if let kept = t.record.provenance?.artifacts.compactMap(\.retainedAs), !kept.isEmpty {
                guard let found = kept.lazy.compactMap({ retained[$0] }).first else {
                    return RescoreTarget(attempt: t, artifact: nil, basis: "retained artifact missing: " + kept.joined(separator: ", "))
                }
                return RescoreTarget(attempt: t, artifact: found, basis: "retained by the recorder with this attempt")
            }
            if let others = ambiguous[t.id] {
                return RescoreTarget(attempt: t, artifact: nil, basis: "ambiguous: an artifact's modification time falls inside the windows of "
                                     + others.joined(separator: ", "))
            }
            if let path = owner[t.id], let c = candidates.first(where: { $0.path == path }) {
                let w = window(t)
                return RescoreTarget(attempt: t, artifact: c, basis: "\(c.path) modified \(iso.string(from: c.modifiedAt)), inside this attempt's window "
                                     + "\(iso.string(from: w.lowerBound))–\(iso.string(from: w.upperBound)) (±\(Int(slack)) s) and no other")
            }
            return RescoreTarget(attempt: t, artifact: nil, basis: "no artifact attributable to this attempt was found (schema 1 records keep no "
                                 + "copy and every reset clears the shared sandbox)")
        }
    }
}

public enum RescoreStatus: String, Codable, Sendable {
    case rescored
    case unavailable
    case unverifiable
}

public struct RescoreEntry: Codable, Sendable, Equatable {
    public var attempt: String
    public var arm: String
    public var trial: Int
    public var startedAt: Date
    public var recordedVerified: Bool
    public var recordedVerifierVersion: String?
    public var status: RescoreStatus
    public var artifact: ArtifactCandidate?
    public var basis: String
    public var verified: Bool?
    public var issues: [String]
    public var metrics: [String: Double]?

    public init(attempt: String, arm: String, trial: Int, startedAt: Date, recordedVerified: Bool, recordedVerifierVersion: String?,
                status: RescoreStatus, artifact: ArtifactCandidate?, basis: String, verified: Bool?, issues: [String], metrics: [String: Double]?) {
        self.attempt = attempt; self.arm = arm; self.trial = trial; self.startedAt = startedAt; self.recordedVerified = recordedVerified
        self.recordedVerifierVersion = recordedVerifierVersion; self.status = status; self.artifact = artifact; self.basis = basis
        self.verified = verified; self.issues = issues; self.metrics = metrics
    }
}

/// Versioned derived evidence: one entry per original attempt, written apart from the original records.
public struct RescoreReport: Codable, Sendable, Equatable {
    public static let currentSchema = "rcu.rescore/1"

    public var schema: String
    public var task: String
    public var verifierVersion: String
    public var generatedAt: Date
    public var thresholds: [String: Double]
    public var searched: [String]
    public var entries: [RescoreEntry]

    public init(task: String, verifierVersion: String, generatedAt: Date, thresholds: [String: Double], searched: [String], entries: [RescoreEntry]) {
        self.schema = Self.currentSchema; self.task = task; self.verifierVersion = verifierVersion; self.generatedAt = generatedAt
        self.thresholds = thresholds; self.searched = searched; self.entries = entries
    }

    /// Verdicts for the attempts whose artifact was actually rescored, keyed by attempt id.
    public func verdicts(source: String) -> [String: RescoreVerdict] {
        var out: [String: RescoreVerdict] = [:]
        for e in entries where e.status == .rescored {
            guard let verified = e.verified else { continue }
            out[e.attempt] = RescoreVerdict(verifierVersion: verifierVersion, verified: verified, issues: e.issues, source: source)
        }
        return out
    }

    public var markdown: String {
        let iso = ISO8601DateFormatter()
        var lines = ["# \(task) rescoring with verifier \(verifierVersion)", "",
                     "Derived evidence generated \(iso.string(from: generatedAt)). Original records are unchanged; each original attempt has one entry below.",
                     "", "Searched: " + searched.joined(separator: ", "), "",
                     "Thresholds: " + thresholds.sorted { $0.key < $1.key }.map { String(format: "%@ %g", $0.key, $0.value) }.joined(separator: ", "), "",
                     "| Attempt | Arm | Trial | Recorded | Status | \(verifierVersion) | Issues | Basis |", "|---|---|---|---|---|---|---|---|"]
        for e in entries {
            let verdict = e.verified.map { $0 ? "verified" : "failed" } ?? "—"
            lines.append("| \(e.attempt) | \(e.arm) | \(e.trial) | \(e.recordedVerified ? "verified" : "failed") | \(e.status.rawValue) | \(verdict) | "
                         + (e.issues.isEmpty ? "—" : e.issues.joined(separator: "; ")) + " | \(e.basis) |")
        }
        let rescored = entries.filter { $0.status == .rescored }
        let changed = rescored.filter { $0.verified != $0.recordedVerified }
        lines += ["", "\(rescored.count) of \(entries.count) attempts rescored; \(entries.count - rescored.count) without an attributable artifact; "
                  + "\(changed.count) verdict(s) differ from the record."]
        if let metrics = rescored.first?.metrics, !metrics.isEmpty {
            lines += ["", "Metrics of rescored artifacts:"]
            for e in rescored {
                lines.append("- \(e.attempt): " + (e.metrics ?? [:]).sorted { $0.key < $1.key }.map { String(format: "%@ %.4f", $0.key, $0.value) }.joined(separator: ", "))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
