import Foundation

/// A rescored verdict from derived evidence; it supersedes the recorded verdict without changing the record.
public struct RescoreVerdict: Codable, Sendable, Equatable {
    public var verifierVersion: String
    public var verified: Bool
    public var issues: [String]
    public var source: String

    public init(verifierVersion: String, verified: Bool, issues: [String], source: String) {
        self.verifierVersion = verifierVersion; self.verified = verified; self.issues = issues; self.source = source
    }
}

public struct EvidenceTrial: Sendable, Equatable {
    public var id: String
    public var record: TrialRecord
    public var rescore: RescoreVerdict?

    public init(id: String, record: TrialRecord, rescore: RescoreVerdict? = nil) {
        self.id = id; self.record = record; self.rescore = rescore
    }

    public var verified: Bool { rescore?.verified ?? record.verified }
    public var verifierVersion: String? { rescore?.verifierVersion ?? record.provenance?.verifierVersion }
}

public struct EligibilityReason: Codable, Sendable, Equatable {
    public var code: String
    public var task: String?
    public var arm: String?
    public var detail: String
}

public enum AcceptanceStatus: String, Codable, Sendable {
    case eligiblePass = "eligible-pass"
    case eligibleFail = "eligible-fail"
    case ineligible
}

public struct CohortDiagnostic: Codable, Sendable, Equatable {
    public var label: String
    public var records: Int
    public var comparison: SuiteComparison
    /// The cohort's arithmetic with the verdicts as recorded, when rescoring changed any of them.
    public var recordedComparison: SuiteComparison?
}

public struct SeparateTaskReport: Codable, Sendable, Equatable {
    public var task: String
    public var reason: String
    public var pluginTrials: Int
    public var pluginFailures: Int
    public var pluginScoredMedian: Double?
    public var baselineTrials: Int
    public var baselineFailures: Int
    public var baselineScoredMedian: Double?
}

public struct RescoreChange: Codable, Sendable, Equatable {
    public var id: String
    public var task: String
    public var arm: String
    public var recordedVerified: Bool
    public var rescoredVerified: Bool
    public var verifierVersion: String
    public var source: String
}

public struct VerifierCoverage: Codable, Sendable, Equatable {
    public var task: String
    public var required: String
    public var current: Int
    public var rescored: Int
    public var older: Int
    public var unrecorded: Int
}

public struct HistoryFolder: Codable, Sendable, Equatable {
    public var name: String
    public var records: Int
    public var reason: String

    public static let undocumented = "reason not documented in the history index"

    /// Every folder that exists, with its documented reason or an explicit gap.
    public static func list(found: [(name: String, records: Int)], reasons: [String: String]) -> [HistoryFolder] {
        found.sorted { $0.name < $1.name }.map { HistoryFolder(name: $0.name, records: $0.records, reason: reasons[$0.name] ?? undocumented) }
    }
}

/// The outcome at the comparison boundary: the generic arithmetic as a numeric diagnostic, and a separate acceptance
/// verdict that is only eligible when the records satisfy the manifest.
public struct SuiteEvaluation: Codable, Sendable, Equatable {
    public var manifest: SuiteManifest
    public var status: AcceptanceStatus
    public var eligible: Bool
    public var accepted: Bool
    /// Whether every manifest task was compared in both arms (false while a task is reported separately).
    public var protocolComplete: Bool
    public var reasons: [EligibilityReason]
    /// All active speedup-task records, scored at the manifest cap with rescored verdicts where they exist.
    public var diagnostic: SuiteComparison
    /// The same arithmetic with the verdicts as recorded, when rescoring changed any of them.
    public var recordedDiagnostic: SuiteComparison?
    public var cohorts: [CohortDiagnostic]
    public var separate: [SeparateTaskReport]
    public var rescoreChanges: [RescoreChange]
    public var verifierCoverage: [VerifierCoverage]
    public var disclosures: [String]
    public var ignored: [String]
    public var history: [HistoryFolder]
}

public enum SuiteAcceptance {
    public static func evaluate(_ trials: [EvidenceTrial], manifest: SuiteManifest = .shortTasks, history: [HistoryFolder] = []) -> SuiteEvaluation {
        let sorted = trials.sorted { ($0.record.startedAt, $0.id) < ($1.record.startedAt, $1.id) }
        let known = sorted.filter { manifest.task($0.record.task) != nil && manifest.arms.contains($0.record.arm) }
        let ignored = sorted.filter { manifest.task($0.record.task) == nil || !manifest.arms.contains($0.record.arm) }.map(\.id).sorted()
        let speed = known.filter { manifest.task($0.record.task)?.inSpeedup == true }

        func scored(_ t: EvidenceTrial, rescored: Bool = true) -> TrialRecord {
            var r = t.record
            r.capSeconds = manifest.task(r.task)?.capSeconds ?? r.capSeconds
            if rescored { r.verified = t.verified }
            return r
        }
        func compare(_ ts: [EvidenceTrial], rescored: Bool = true) -> SuiteComparison {
            SuiteComparison.compare(ts.map { scored($0, rescored: rescored) }, plugin: manifest.pluginArm, baseline: manifest.baselineArm,
                                    target: manifest.targetGeometricMean, floor: manifest.floorSpeedup)
        }

        let diagnostic = compare(speed)
        let recorded = compare(speed, rescored: false)
        let reasons = eligibility(speed, manifest: manifest)
        let eligible = reasons.isEmpty
        let accepted = eligible && diagnostic.meetsNumericTargets

        let cohorts = Dictionary(grouping: speed) { "host " + $0.record.host.label }.sorted { $0.key < $1.key }
            .map { group -> CohortDiagnostic in
                let now = compare(group.value), then = compare(group.value, rescored: false)
                return CohortDiagnostic(label: group.key, records: group.value.count, comparison: now, recordedComparison: then == now ? nil : then)
            }

        let separate = manifest.tasks.filter { !$0.inSpeedup }.map { task -> SeparateTaskReport in
            let ts = known.filter { $0.record.task == task.id }.map { scored($0) }
            let p = ts.filter { $0.arm == manifest.pluginArm }, b = ts.filter { $0.arm == manifest.baselineArm }
            return SeparateTaskReport(task: task.id, reason: task.separateReason ?? "", pluginTrials: p.count, pluginFailures: p.filter { !$0.verified }.count,
                                      pluginScoredMedian: p.isEmpty ? nil : SuiteComparison.median(p.map(\.scoredSeconds)),
                                      baselineTrials: b.count, baselineFailures: b.filter { !$0.verified }.count,
                                      baselineScoredMedian: b.isEmpty ? nil : SuiteComparison.median(b.map(\.scoredSeconds)))
        }

        let changes = known.compactMap { t -> RescoreChange? in
            guard let r = t.rescore, r.verified != t.record.verified else { return nil }
            return RescoreChange(id: t.id, task: t.record.task, arm: t.record.arm, recordedVerified: t.record.verified, rescoredVerified: r.verified,
                                 verifierVersion: r.verifierVersion, source: r.source)
        }.sorted { $0.id < $1.id }

        let coverage = manifest.tasks.compactMap { task -> VerifierCoverage? in
            let ts = known.filter { $0.record.task == task.id }
            guard !ts.isEmpty else { return nil }
            let rescored = ts.filter { $0.rescore?.verifierVersion == task.verifierVersion }.count
            let rest = ts.filter { $0.rescore?.verifierVersion != task.verifierVersion }
            return VerifierCoverage(task: task.id, required: task.verifierVersion,
                                    current: rest.filter { $0.record.provenance?.verifierVersion == task.verifierVersion }.count, rescored: rescored,
                                    older: rest.filter { ($0.record.provenance?.verifierVersion).map { $0 != task.verifierVersion } ?? false }.count,
                                    unrecorded: rest.filter { $0.record.provenance?.verifierVersion == nil }.count)
        }

        var disclosures: [String] = []
        for task in manifest.tasks {
            let ts = known.filter { $0.record.task == task.id }
            guard ts.contains(where: { $0.rescore != nil }) else { continue }
            let counts = manifest.arms.map { arm -> String in
                let a = ts.filter { $0.record.arm == arm }
                return "\(arm) \(a.filter { $0.rescore != nil }.count) of \(a.count)"
            }
            let partial = ts.contains { $0.rescore == nil }
            disclosures.append("\(task.id) rescoring reached \(counts.joined(separator: ", ")) active records"
                               + (partial ? "; the others keep their recorded verdicts, so the stricter verifier was applied unevenly and the rescored "
                                  + "arithmetic is not a like-for-like correction" : ""))
        }
        let otherCaps = known.filter { $0.record.capSeconds != manifest.task($0.record.task)?.capSeconds }
        if !otherCaps.isEmpty {
            disclosures.append("\(otherCaps.count) record(s) declared a cap other than the manifest's; they are scored at the manifest cap: "
                               + otherCaps.map(\.id).sorted().joined(separator: ", "))
        }
        let overruns = known.filter { t in t.verified && t.record.seconds > (manifest.task(t.record.task)?.capSeconds ?? .infinity) }
        if !overruns.isEmpty {
            disclosures.append("\(overruns.count) verified record(s) exceeded the cap and score at the cap: " + overruns.map(\.id).sorted().joined(separator: ", "))
        }

        return SuiteEvaluation(manifest: manifest, status: accepted ? .eligiblePass : (eligible ? .eligibleFail : .ineligible), eligible: eligible,
                               accepted: accepted, protocolComplete: eligible && manifest.tasks.allSatisfy(\.inSpeedup), reasons: reasons,
                               diagnostic: diagnostic, recordedDiagnostic: recorded == diagnostic ? nil : recorded, cohorts: cohorts,
                               separate: separate, rescoreChanges: changes, verifierCoverage: coverage, disclosures: disclosures,
                               ignored: ignored, history: history)
    }

    static func eligibility(_ speed: [EvidenceTrial], manifest: SuiteManifest) -> [EligibilityReason] {
        var reasons: [EligibilityReason] = []
        func add(_ code: String, task: String? = nil, arm: String? = nil, _ detail: String) {
            reasons.append(EligibilityReason(code: code, task: task, arm: arm, detail: detail))
        }
        for task in manifest.speedupTasks {
            let ts = speed.filter { $0.record.task == task.id }
            guard !ts.isEmpty else { add("missing-task", task: task.id, "no records in either arm"); continue }
            for arm in manifest.arms {
                let n = ts.filter { $0.record.arm == arm }.count
                if n < task.minTrialsPerArm { add("insufficient-trials", task: task.id, arm: arm, "\(n) of \(task.minTrialsPerArm) required trials") }
            }
        }

        let legacy = speed.filter(\.record.isLegacy)
        if !legacy.isEmpty {
            add("legacy-provenance", "\(legacy.count) of \(speed.count) records predate provenance (schema 1): host, effort, build, prompt, "
                + "verifier and protocol are unknown, and their host labels cannot be told apart from the recorder's former default")
        }
        let modern = speed.filter { !$0.record.isLegacy }
        func distinct(_ values: [String?]) -> [String] { Array(Set(values.compactMap { $0 })).sorted() }

        let unknownHosts = modern.filter { $0.record.host == .unknown }.count
        if unknownHosts > 0 { add("unknown-host", "\(unknownHosts) record(s) have no declared host model") }
        let hosts = distinct(speed.map { $0.record.host.value })
        if hosts.count > 1 { add("mixed-host", "records come from different hosts: " + hosts.joined(separator: " / ")) }

        let efforts = modern.map { $0.record.provenance?.hostEffort }
        if efforts.contains(where: { $0 == nil }) { add("unknown-effort", "\(efforts.filter { $0 == nil }.count) record(s) have no declared host effort") }
        if distinct(efforts).count > 1 { add("mixed-effort", "records use different host efforts: " + distinct(efforts).joined(separator: " / ")) }

        let builds = modern.filter { $0.record.arm == manifest.pluginArm }.map { $0.record.provenance?.build }
        if builds.contains(where: { $0 == nil }) { add("unknown-build", arm: manifest.pluginArm, "\(builds.filter { $0 == nil }.count) plugin record(s) have no declared build") }
        if distinct(builds).count > 1 { add("mixed-build", arm: manifest.pluginArm, "plugin records come from different builds: " + distinct(builds).joined(separator: " / ")) }

        if let required = manifest.requiredProtocol {
            let protocols = modern.map { $0.record.provenance?.protocolName }
            if protocols.contains(where: { $0 == nil }) { add("unknown-protocol", "\(protocols.filter { $0 == nil }.count) record(s) declare no protocol") }
            let other = distinct(protocols).filter { $0 != required }
            if !other.isEmpty { add("protocol-mismatch", "required \(required), found " + other.joined(separator: " / ")) }
        }

        if manifest.requiresInterleaving {
            for task in manifest.speedupTasks {
                let order = speed.filter { $0.record.task == task.id }.map(\.record.arm)
                guard Set(order).count == 2 else { continue }
                if zip(order, order.dropFirst()).contains(where: { $0 == $1 }) {
                    add("not-interleaved", task: task.id, "start order " + order.map { $0 == manifest.pluginArm ? "P" : "B" }.joined(separator: " "))
                }
            }
        }

        for task in manifest.speedupTasks {
            let ts = speed.filter { $0.record.task == task.id }
            let stale = ts.filter { $0.verifierVersion != task.verifierVersion }
            if !stale.isEmpty {
                add("verifier-version", task: task.id,
                    "\(stale.count) of \(ts.count) records were judged by an older or unrecorded verifier and not rescored (required \(task.verifierVersion))")
            }
        }
        return reasons
    }
}

extension SuiteEvaluation {
    public var markdown: String {
        var lines = ["# Short-task suite comparison", ""]
        switch status {
        case .eligiblePass: lines.append("**Acceptance: ELIGIBLE PASS.** The records satisfy the manifest and the numbers meet the target and floor.")
        case .eligibleFail: lines.append("**Acceptance: ELIGIBLE FAIL.** The records satisfy the manifest; the numbers miss the target or floor.")
        case .ineligible: lines.append("**Acceptance: INELIGIBLE.** The records do not satisfy the manifest, so every number below is a numeric diagnostic, not an acceptance result.")
        }
        let speedIds = manifest.speedupTasks.map(\.id).joined(separator: ", ")
        let separateIds = manifest.tasks.filter { !$0.inSpeedup }.map(\.id)
        lines += ["", "Manifest: \(manifest.name) v\(manifest.version). Speedup tasks \(speedIds); arms \(manifest.pluginArm) vs \(manifest.baselineArm); "
                  + "at least \(manifest.tasks.map(\.minTrialsPerArm).max() ?? 0) trials per arm and task; "
                  + String(format: "%.0f s cap per task (failures and overruns count at the cap); ", manifest.tasks.map(\.capSeconds).max() ?? 0)
                  + String(format: "geometric mean ≥ %.0f× with every task ≥ %.0f×; ", manifest.targetGeometricMean, manifest.floorSpeedup)
                  + "protocol \(manifest.requiredProtocol ?? "any")\(manifest.requiresInterleaving ? " (arms alternate in start order)" : "") "
                  + "with one host model, one effort and one plugin build."
                  + (separateIds.isEmpty ? "" : " Reported separately: \(separateIds.joined(separator: ", ")).")]
        if !reasons.isEmpty {
            lines += ["", "## Why acceptance is not established", ""]
            lines += reasons.map { r in
                "- `\(r.code)`" + ([r.task, r.arm].compactMap { $0 }.isEmpty ? "" : " (\([r.task, r.arm].compactMap { $0 }.joined(separator: ", ")))") + ": \(r.detail)"
            }
        }
        lines += ["", "## Numeric diagnostic: all active speedup-task records", "", diagnostic.summaryLine, ""] + diagnostic.tableLines
        if !diagnostic.incomplete.isEmpty { lines += ["", "Incomplete (one arm only, not counted): " + diagnostic.incomplete.joined(separator: ", ")] }
        if let recordedDiagnostic {
            lines += ["", "As recorded, before rescored verdicts were applied: " + recordedDiagnostic.summaryLine]
        }
        lines += ["", "## Host-label cohorts (numeric diagnostics only)", "",
                  "Each cohort repeats the arithmetic over the records carrying one host label. Legacy labels are shown as recorded and are not "
                  + "declared provenance; `\(HostIdentity.formerRecorderDefault)` was also the recorder's default when no host was set."]
        for c in cohorts {
            lines += ["", "### \(c.label) — \(c.records) record(s)", "", c.comparison.summaryLine]
            if !c.comparison.tasks.isEmpty { lines += [""] + c.comparison.tableLines }
            if let recorded = c.recordedComparison { lines += ["", "As recorded, before rescored verdicts were applied: " + recorded.summaryLine] }
            if !c.comparison.incomplete.isEmpty { lines += ["", "One arm only in this cohort: " + c.comparison.incomplete.joined(separator: ", ")] }
        }
        if !separate.isEmpty {
            lines += ["", "## Reported separately", ""]
            for s in separate {
                func median(_ m: Double?) -> String { m.map { String(format: "%.1f s", $0) } ?? "—" }
                lines += ["### \(s.task)", "", "\(s.reason).", "", "| Arm | Active trials | Failures | Scored median |", "|---|---|---|---|",
                          "| \(manifest.pluginArm) | \(s.pluginTrials) | \(s.pluginFailures) | \(median(s.pluginScoredMedian)) |",
                          "| \(manifest.baselineArm) | \(s.baselineTrials) | \(s.baselineFailures) | \(median(s.baselineScoredMedian)) |", "",
                          "\(s.task) is excluded from the speedup arithmetic, so the full original protocol (every task compared in both arms) is not complete."]
            }
        }
        lines += ["", "## Verification and rescoring", "", "| Task | Required verifier | Current | Rescored | Older | Unrecorded |", "|---|---|---|---|---|---|"]
        lines += verifierCoverage.map { "| \($0.task) | \($0.required) | \($0.current) | \($0.rescored) | \($0.older) | \($0.unrecorded) |" }
        lines.append("")
        if rescoreChanges.isEmpty {
            lines.append("Rescored derived evidence changed no recorded verdict.")
        } else {
            lines.append("Rescored verdicts that differ from the record (the original records are unchanged):")
            lines += rescoreChanges.map { "- \($0.id) (\($0.task), \($0.arm)): recorded \($0.recordedVerified ? "verified" : "failed"), "
                + "\($0.verifierVersion) \($0.rescoredVerified ? "verified" : "failed") — \($0.source)" }
        }
        if !disclosures.isEmpty { lines += ["", "## Disclosures", ""] + disclosures.map { "- " + $0 } }
        if !ignored.isEmpty { lines += ["", "## Records outside the manifest (not counted)", ""] + ignored.map { "- " + $0 } }
        if !history.isEmpty {
            lines += ["", "## History folders (excluded from every aggregate)", "", "| Folder | Records | Reason |", "|---|---|---|"]
            lines += history.map { "| \($0.name) | \($0.records) | \($0.reason) |" }
        }
        for (arm, env) in diagnostic.environments.sorted(by: { $0.key < $1.key }) {
            lines += ["", "Environment (\(arm)): " + env.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")]
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
