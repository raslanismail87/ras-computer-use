import Foundation

/// One timed attempt at a suite task by one arm (this plugin or a baseline computer use).
///
/// Schema 1 records (13 October 2026 and earlier) have no attempt identity, provenance or structured verifier
/// evidence; they stay readable and report every provenance fact as unknown. Schema 2 records carry all three.
public struct TrialRecord: Codable, Sendable, Equatable {
    public static let currentSchema = 2

    public var schemaVersion: Int
    /// The immutable identity of the attempt; also its file name. Absent in schema 1.
    public var attemptId: String?
    public var task: String
    public var arm: String
    /// The operator's ordinal label for the trial. Not an identity: two attempts can share it.
    public var trial: Int
    public var startedAt: Date
    public var endedAt: Date?
    /// Wall clock from the prompt to the recording call.
    public var seconds: Double
    /// Whether the task's verifier passed at the end of the trial.
    public var verified: Bool
    /// Host model turns (tool calls) the trial took.
    public var hostTurns: Int
    /// A failed or abandoned trial counts as this many seconds.
    public var capSeconds: Double
    public var environment: [String: String]
    public var notes: String?
    public var provenance: TrialProvenance?
    public var verifierIssues: [String]?
    /// The verifier's error when it threw instead of deciding.
    public var verifierError: String?

    public init(task: String, arm: String, trial: Int, startedAt: Date, seconds: Double, verified: Bool, hostTurns: Int,
                capSeconds: Double, environment: [String: String] = [:], notes: String? = nil, attemptId: String? = nil,
                provenance: TrialProvenance? = nil, endedAt: Date? = nil, verifierIssues: [String]? = nil, verifierError: String? = nil,
                schemaVersion: Int = TrialRecord.currentSchema) {
        self.schemaVersion = schemaVersion; self.attemptId = attemptId
        self.task = task; self.arm = arm; self.trial = trial; self.startedAt = startedAt; self.endedAt = endedAt; self.seconds = seconds
        self.verified = verified; self.hostTurns = hostTurns; self.capSeconds = capSeconds; self.environment = environment; self.notes = notes
        self.provenance = provenance; self.verifierIssues = verifierIssues; self.verifierError = verifierError
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, attemptId, task, arm, trial, startedAt, endedAt, seconds, verified, hostTurns, capSeconds, environment, notes,
             provenance, verifierIssues, verifierError
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        attemptId = try c.decodeIfPresent(String.self, forKey: .attemptId)
        task = try c.decode(String.self, forKey: .task)
        arm = try c.decode(String.self, forKey: .arm)
        trial = try c.decode(Int.self, forKey: .trial)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        seconds = try c.decode(Double.self, forKey: .seconds)
        verified = try c.decode(Bool.self, forKey: .verified)
        hostTurns = try c.decode(Int.self, forKey: .hostTurns)
        capSeconds = try c.decode(Double.self, forKey: .capSeconds)
        environment = try c.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        provenance = try c.decodeIfPresent(TrialProvenance.self, forKey: .provenance)
        verifierIssues = try c.decodeIfPresent([String].self, forKey: .verifierIssues)
        verifierError = try c.decodeIfPresent(String.self, forKey: .verifierError)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encodeIfPresent(attemptId, forKey: .attemptId)
        try c.encode(task, forKey: .task)
        try c.encode(arm, forKey: .arm)
        try c.encode(trial, forKey: .trial)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encodeIfPresent(endedAt, forKey: .endedAt)
        try c.encode(seconds, forKey: .seconds)
        try c.encode(verified, forKey: .verified)
        try c.encode(hostTurns, forKey: .hostTurns)
        try c.encode(capSeconds, forKey: .capSeconds)
        try c.encode(environment, forKey: .environment)
        try c.encodeIfPresent(notes, forKey: .notes)
        try c.encodeIfPresent(provenance, forKey: .provenance)
        try c.encodeIfPresent(verifierIssues, forKey: .verifierIssues)
        try c.encode(verifierError, forKey: .verifierError)
    }

    /// The time the comparison uses: failures count at the cap.
    public var scoredSeconds: Double { verified ? min(seconds, capSeconds) : capSeconds }

    /// Written before attempts carried provenance: host, effort, build and protocol are unknown.
    public var isLegacy: Bool { provenance == nil }

    public var unknownProvenance: [String] { provenance?.unknown ?? TrialProvenance.factNames }

    public var host: HostIdentity {
        if let provenance { return provenance.hostModel.map(HostIdentity.declared) ?? .unknown }
        guard let label = environment["host model"]?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty else { return .unknown }
        return .legacyLabel(label)
    }
}

/// Where a record's host model came from. Schema 1 labels never count as declared: the recorder used to write
/// `formerRecorderDefault` whenever `RCU_HOST_MODEL` was unset, so that value cannot be told apart from a default.
public enum HostIdentity: Sendable, Equatable, Hashable {
    case declared(String)
    case legacyLabel(String)
    case unknown

    public static let formerRecorderDefault = "claude-opus-5-5"

    public var declared: String? { if case .declared(let v) = self { return v }; return nil }

    public var value: String? {
        switch self {
        case .declared(let v), .legacyLabel(let v): return v
        case .unknown: return nil
        }
    }

    public var label: String {
        switch self {
        case .declared(let v): return v
        case .legacyLabel(let v):
            return v == Self.formerRecorderDefault ? "\(v) (legacy label; same as the former recorder default)" : "\(v) (legacy label)"
        case .unknown: return "unknown"
        }
    }
}

/// The facts that make attempts comparable. A nil fact is unknown and is written as an explicit `null`.
public struct TrialProvenance: Codable, Sendable, Equatable {
    public var hostModel: String?
    public var hostEffort: String?
    /// The declared identity of the build under test (for the plugin arm, its binary).
    public var build: String?
    /// SHA-256 of the binary that recorded the attempt (not necessarily the build under test).
    public var recorderBuild: String?
    public var promptHash: String?
    public var verifierVersion: String?
    /// The declared comparison protocol, e.g. `interleaved-ABAB`.
    public var protocolName: String?
    /// When the task's reset last ran before the recording.
    public var resetAt: Date?
    public var artifacts: [ArtifactIdentity]

    public static let factNames = ["hostModel", "hostEffort", "build", "recorderBuild", "promptHash", "verifierVersion", "protocol", "resetAt"]

    public init(hostModel: String?, hostEffort: String?, build: String?, recorderBuild: String?, promptHash: String?,
                verifierVersion: String?, protocolName: String?, resetAt: Date?, artifacts: [ArtifactIdentity]) {
        self.hostModel = hostModel; self.hostEffort = hostEffort; self.build = build; self.recorderBuild = recorderBuild
        self.promptHash = promptHash; self.verifierVersion = verifierVersion; self.protocolName = protocolName; self.resetAt = resetAt
        self.artifacts = artifacts
    }

    public var unknown: [String] {
        let present: [Bool] = [hostModel != nil, hostEffort != nil, build != nil, recorderBuild != nil, promptHash != nil,
                               verifierVersion != nil, protocolName != nil, resetAt != nil]
        return zip(Self.factNames, present).filter { !$0.1 }.map(\.0)
    }

    /// An explicitly supplied value (option first, then environment variable), or nil. Never a default.
    public static func declared(option: String?, environment: String?) -> String? {
        for value in [option, environment] {
            if let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return v }
        }
        return nil
    }

    private enum CodingKeys: String, CodingKey {
        case hostModel, hostEffort, build, recorderBuild, promptHash, verifierVersion, protocolName = "protocol", resetAt, artifacts, unknown
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostModel = try c.decodeIfPresent(String.self, forKey: .hostModel)
        hostEffort = try c.decodeIfPresent(String.self, forKey: .hostEffort)
        build = try c.decodeIfPresent(String.self, forKey: .build)
        recorderBuild = try c.decodeIfPresent(String.self, forKey: .recorderBuild)
        promptHash = try c.decodeIfPresent(String.self, forKey: .promptHash)
        verifierVersion = try c.decodeIfPresent(String.self, forKey: .verifierVersion)
        protocolName = try c.decodeIfPresent(String.self, forKey: .protocolName)
        resetAt = try c.decodeIfPresent(Date.self, forKey: .resetAt)
        artifacts = try c.decodeIfPresent([ArtifactIdentity].self, forKey: .artifacts) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hostModel, forKey: .hostModel)
        try c.encode(hostEffort, forKey: .hostEffort)
        try c.encode(build, forKey: .build)
        try c.encode(recorderBuild, forKey: .recorderBuild)
        try c.encode(promptHash, forKey: .promptHash)
        try c.encode(verifierVersion, forKey: .verifierVersion)
        try c.encode(protocolName, forKey: .protocolName)
        try c.encode(resetAt, forKey: .resetAt)
        try c.encode(artifacts, forKey: .artifacts)
        try c.encode(unknown, forKey: .unknown)
    }
}

/// A file the verifier judged, identified by content. `retainedAs` is the immutable copy kept with the attempt.
public struct ArtifactIdentity: Codable, Sendable, Equatable {
    /// Relative to the suite root.
    public var path: String
    public var sha256: String?
    public var bytes: Int?
    public var retainedAs: String?
    /// Why the artifact could not be hashed or kept (missing file, copy failure).
    public var problem: String?

    public init(path: String, sha256: String?, bytes: Int?, retainedAs: String? = nil, problem: String? = nil) {
        self.path = path; self.sha256 = sha256; self.bytes = bytes; self.retainedAs = retainedAs; self.problem = problem
    }
}

/// Builds attempt records. Platform-free so the recording rules are testable offline.
public enum TrialRecorder {
    /// Once recording is requested every outcome is stored: a throwing verifier becomes a failed attempt that keeps its
    /// measured duration and scores at the cap.
    public static func makeRecord(attemptId: String, task: String, arm: String, trial: Int, startedAt: Date, endedAt: Date,
                                  hostTurns: Int, capSeconds: Double, verification: Result<[String], any Error>,
                                  environment: [String: String], provenance: TrialProvenance, notes: String?) -> TrialRecord {
        var issues: [String] = [], error: String?
        switch verification {
        case .success(let found): issues = found
        case .failure(let thrown): error = String(describing: thrown)
        }
        var parts = [notes].compactMap { $0 }.filter { !$0.isEmpty }
        if !issues.isEmpty { parts.append("verifier: " + issues.joined(separator: "; ")) }
        if let error { parts.append("verifier error: " + error) }
        return TrialRecord(task: task, arm: arm, trial: trial, startedAt: startedAt, seconds: endedAt.timeIntervalSince(startedAt),
                           verified: error == nil && issues.isEmpty, hostTurns: hostTurns, capSeconds: capSeconds, environment: environment,
                           notes: parts.isEmpty ? nil : parts.joined(separator: " | "), attemptId: attemptId, provenance: provenance,
                           endedAt: endedAt, verifierIssues: issues, verifierError: error)
    }

    /// `<task>-<arm>-<UTC start>-<random>`: unique even when the operator reuses a trial number.
    public static func newAttemptId(task: String, arm: String, startedAt: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let random = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8)
        return "\(task)-\(arm)-\(f.string(from: startedAt))-\(random)"
    }

    /// Identifiers become file and directory names: letters, digits, `.`, `_` and `-`, not starting with a dot.
    public static func isValidIdentifier(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 128, !s.hasPrefix(".") else { return false }
        return s.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || "._-".unicodeScalars.contains($0) }
    }
}
