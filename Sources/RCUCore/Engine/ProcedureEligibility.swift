import Foundation

/// Unified replay and promotion eligibility policy shared by both `AppAtlas` macros and `SkillMemory` skills.
///
/// Key guarantees:
/// - Identity is content-addressed (including app bundle, version, toolkit, canonical body, parameters,
///   nested dependency hashes, and target anchors). Any semantic change resets reputation to `.candidate`.
/// - Automatic replay and autonomous planner `call` require `>= requiredVerifiedRuns` (2) independently verified
///   executions of the matching canonical procedure (and branch path when branched).
/// - Explicit caller-written `act` programs may invoke a `.candidate` procedure with full live guards.
/// - Destructive/gated steps are never pre-approved by replay; they still pass `SafetyGate` against concrete
///   runtime arguments and live targets at execution time.
public enum ProcedureEligibility {
    public static let requiredVerifiedRuns = 2
    public static let defaultBranch = "main"

    public enum Tier: String, Codable, Hashable, Sendable {
        case candidate
        case verified
    }

    public enum InvocationMode: String, Sendable {
        /// Silent top-level replay in `do` mode.
        case automatic
        /// Autonomous planner emitting `call "..."` in `do` mode.
        case plannerCall
        /// Explicit caller-written `act` program invoking `call "..."` or `use ...`.
        case explicitCall
    }

    /// Computes the eligibility tier from verified run counts (and optional branch-specific count).
    public static func tier(verifiedCount: Int, branchCount: Int? = nil, demoted: Bool = false) -> Tier {
        guard !demoted else { return .candidate }
        let effective = branchCount.map { min(verifiedCount, $0) } ?? verifiedCount
        return effective >= requiredVerifiedRuns ? .verified : .candidate
    }

    /// Whether a procedure at `tier` may run under `mode`. When `verifiedCount` is supplied, requires at least 1
    /// verified run even for `.explicitCall` (zero-verification / invalidated records are never eligible — R3-04).
    public static func allows(_ mode: InvocationMode, tier: Tier, demoted: Bool = false, verifiedCount: Int? = nil) -> Bool {
        guard !demoted else { return false }
        if let verifiedCount, verifiedCount < 1 { return false }
        switch mode {
        case .automatic, .plannerCall:
            return tier == .verified
        case .explicitCall:
            return true
        }
    }

    /// Evaluates eligibility for a specific ordered branch signature on a stored `Skill`.
    /// Pass `branch: nil` only for pre-execution advertisement (true if *any* recorded branch is verified).
    public static func skillTier(_ skill: Skill, branch: String? = defaultBranch) -> Tier {
        let branchCount: Int?
        if let branches = skill.verifiedBranches, !branches.isEmpty {
            if let branch {
                branchCount = branches[branch] ?? 0
            } else {
                branchCount = branches.values.max() ?? 0
            }
        } else {
            // Legacy skills without recorded branch maps fall back to total verified `successes`
            // (requiring `>= requiredVerifiedRuns` either way).
            branchCount = nil
        }
        return tier(verifiedCount: skill.successes, branchCount: branchCount, demoted: skill.demoted)
    }

    /// Evaluates eligibility for a stored `AtlasMacro`.
    public static func macroTier(_ macro: AtlasMacro, branch: String = defaultBranch) -> Tier {
        let branchCount: Int?
        if let branches = macro.branchCounts, !branches.isEmpty {
            branchCount = branches[branch] ?? 0
        } else {
            branchCount = nil
        }
        return tier(verifiedCount: macro.verifiedCount, branchCount: branchCount, demoted: false)
    }

    /// Ordered hash of branch decisions (`if`, `|`, `on`, nested calls). Empty list yields `"main"`.
    public static func branchSignature(_ decisions: [String]) -> String {
        guard !decisions.isEmpty else { return defaultBranch }
        return "br-" + String(sha256Hex(decisions.joined(separator: "\u{1F}")).prefix(16))
    }

    /// Content-addressed SHA-256 hex digest for an `AtlasMacro`.
    public static func macroDigest(
        bundleId: String?,
        appVersion: String?,
        toolkit: String?,
        name: String,
        params: [String],
        paramTypes: [String: String],
        bodyLines: [String],
        anchors: [AtlasAnchor],
        dependencyHashes: [String: String] = [:],
        contractHash: String? = nil
    ) -> String {
        var parts: [String] = [
            "v2-macro",
            (bundleId ?? "").lowercased(),
            appVersion ?? "",
            (toolkit ?? "").lowercased(),
            name.lowercased(),
            params.joined(separator: ","),
            paramTypes.keys.sorted().map { "\($0)=\(paramTypes[$0] ?? "")" }.joined(separator: ","),
            bodyLines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n"),
            anchors.map { a in
                let pt = a.normalizedPoint.map { String(format: "%.4f,%.4f", $0.x, $0.y) } ?? ""
                return "\(a.identifier ?? "")|\(a.role)|\(a.label ?? "")|\(a.container ?? "")|\(pt)"
            }.joined(separator: "\u{1E}"),
            dependencyHashes.keys.sorted().map { "\($0.lowercased())=\(dependencyHashes[$0] ?? "")" }.joined(separator: ","),
            contractHash ?? "",
        ]
        parts.append("end")
        return sha256Hex(parts.joined(separator: "\u{00}"))
    }

    /// Content-addressed SHA-256 hex digest for a `Skill`, encoding full `program` parameters, steps (including
    /// `Target` coordinates, table/cell scopes, `fillEntries`, `branchSteps`), handlers, `doneWhen`, and `fingerprints`.
    public static func skillDigest(
        app: String,
        appVersion: String?,
        language: String?,
        template: String,
        program: Program,
        fingerprints: [Int: Fingerprint]
    ) -> String {
        struct CanonicalEnvelope: Encodable {
            var params: [String: String]
            var steps: [Step]
            var handlers: [Handler]
            var doneWhen: Condition?
            var sealedOrigin: Program.SealedOrigin?
            var fingerprints: [String: Fingerprint]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let fpDict = Dictionary(uniqueKeysWithValues: fingerprints.map { (String($0.key), $0.value) })
        let env = CanonicalEnvelope(
            params: program.params,
            steps: program.steps,
            handlers: program.handlers,
            doneWhen: program.doneWhen,
            sealedOrigin: program.sealedOrigin,
            fingerprints: fpDict
        )
        let encoded = (try? encoder.encode(env)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let payload = [
            "v3-skill",
            app.lowercased(),
            appVersion ?? "",
            (language ?? "").lowercased(),
            template.lowercased(),
            encoded,
        ].joined(separator: "\u{00}")
        return sha256Hex(payload)
    }

    // MARK: - Pure-Swift SHA-256 (FIPS 180-4, Foundation-only)

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    public static func sha256Hex(_ data: Data) -> String {
        let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
        ]
        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ]
        @inline(__always) func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

        var msg = [UInt8](data)
        let bitLen = UInt64(msg.count) &* 8
        msg.append(0x80)
        while (msg.count % 64) != 56 { msg.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            msg.append(UInt8((bitLen >> shift) & 0xff))
        }

        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: msg.count, by: 64) {
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] = (UInt32(msg[j]) << 24) | (UInt32(msg[j + 1]) << 16) | (UInt32(msg[j + 2]) << 8) | UInt32(msg[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let t1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1
                d = c; c = b; b = a; a = t1 &+ t2
            }
            h[0] &+= a; h[1] &+= b; h[2] &+= c; h[3] &+= d
            h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
        }
        let hex = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(64)
        for word in h {
            for shift in stride(from: 28, through: 0, by: -4) {
                out.append(hex[Int((word >> shift) & 0xf)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
