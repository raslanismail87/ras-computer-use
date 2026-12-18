import Foundation

/// Structural description of a UI control revealed by a verified state transition.
/// Contains ONLY structural UI metadata — never user text, field values, file paths, or document titles.
public struct AtlasControl: Codable, Hashable, Sendable {
    public var role: String
    public var identifier: String?
    public var label: String?
    public var container: String?

    public init(role: String, identifier: String? = nil, label: String? = nil, container: String? = nil) {
        self.role = role
        self.identifier = identifier
        self.label = label
        self.container = container
    }
}

/// Verified UI state-transition edge in an app's structural atlas (e.g. clicking a toolbar button reveals a panel).
public struct AtlasEdge: Codable, Hashable, Sendable {
    public var fromStateSig: String
    public var triggerAction: String
    public var triggerLabel: String
    public var revealedControls: [AtlasControl]
    public var verifiedCount: Int
    public var lastVerified: Date

    public init(fromStateSig: String, triggerAction: String, triggerLabel: String,
                revealedControls: [AtlasControl] = [], verifiedCount: Int = 1, lastVerified: Date = Date()) {
        self.fromStateSig = fromStateSig
        self.triggerAction = triggerAction
        self.triggerLabel = triggerLabel
        self.revealedControls = revealedControls
        self.verifiedCount = max(1, verifiedCount)
        self.lastVerified = lastVerified
    }
}

/// 4-tier live replay anchor for resolving a control in a fresh `Snapshot` without guessing on ambiguity.
/// Priority order:
/// 1. `AXIdentifier` (exact match, optionally constrained by role)
/// 2. `role + label + container`
/// 3. `role + label` (only when `container` is nil)
/// 4. `role + normalizedPoint` landmark within `tolerance` (default 5% of window dimensions)
/// Any tier with multiple matches fails cleanly (`nil`) rather than guessing or opening hidden panels.
public struct AtlasAnchor: Codable, Hashable, Sendable {
    public var identifier: String?
    public var role: String
    public var label: String?
    public var container: String?
    public var normalizedPoint: ScreenPoint?

    public init(identifier: String? = nil, role: String, label: String? = nil,
                container: String? = nil, normalizedPoint: ScreenPoint? = nil) {
        self.identifier = identifier
        self.role = role
        self.label = label
        self.container = container
        self.normalizedPoint = normalizedPoint
    }

    /// Builds a privacy-sanitized anchor from a live element in `snapshot`.
    public static func from(element: UIElement, in snapshot: Snapshot) -> AtlasAnchor {
        let byRef = Dictionary(uniqueKeysWithValues: snapshot.elements.map { ($0.ref, $0) })
        let containerLabel = Self.containerLabel(of: element, byRef: byRef)
        let normPoint = Self.normalizedCenter(of: element, in: snapshot)
        return AtlasAnchor(
            identifier: AppAtlas.sanitizeIdentifier(element.identifier),
            role: element.role,
            label: AppAtlas.sanitizeLabel(element.label),
            container: AppAtlas.sanitizeLabel(containerLabel),
            normalizedPoint: normPoint
        )
    }

    /// Resolves this anchor against `snapshot` using strict 4-tier priority.
    /// Returns `nil` on missing element, unanswered snapshot, or ambiguity (>1 candidate at a tier).
    public func resolve(in snapshot: Snapshot, tolerance: Double = 0.05) -> UIElement? {
        guard !snapshot.unanswered, !snapshot.elements.isEmpty else { return nil }
        let elements = snapshot.elements
        let byRef = Dictionary(uniqueKeysWithValues: elements.map { ($0.ref, $0) })

        // Tier 1: AXIdentifier (highest stability)
        if let id = identifier?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            let idMatches = elements.filter { el in
                guard el.identifier == id else { return false }
                return role.isEmpty || el.role == role
            }
            if idMatches.count == 1 { return idMatches[0] }
            if idMatches.count > 1 { return nil }
        }

        let wantLabel = label.map { Resolver.fold($0) }.flatMap { $0.isEmpty ? nil : $0 }
        let wantContainer = container.map { Resolver.fold($0) }.flatMap { $0.isEmpty ? nil : $0 }

        // Tier 2: role + label + container
        if let wantLabel, let wantContainer {
            let matches = elements.filter { el in
                guard el.role == role, Self.elementMatchesLabel(el, folded: wantLabel) else { return false }
                return Self.elementHasContainer(el, foldedContainer: wantContainer, byRef: byRef)
            }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 { return nil }
        }

        // Tier 3: role + label (only when anchor has no container constraint)
        if let wantLabel, wantContainer == nil {
            let matches = elements.filter { el in
                el.role == role && Self.elementMatchesLabel(el, folded: wantLabel)
            }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 { return nil }
        }

        // Tier 4: role + normalized landmark within tolerance (default 5%)
        if let targetPt = normalizedPoint {
            let tol = max(0.001, tolerance)
            let matches = elements.filter { el in
                guard el.role == role, let pt = Self.normalizedCenter(of: el, in: snapshot) else { return false }
                return pt.distance(to: targetPt) <= tol
            }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 { return nil }
        }

        return nil
    }

    private static func elementMatchesLabel(_ el: UIElement, folded: String) -> Bool {
        if let l = el.label, Resolver.fold(l) == folded { return true }
        return el.names.contains { Resolver.fold($0) == folded }
    }

    private static func elementHasContainer(_ el: UIElement, foldedContainer: String, byRef: [String: UIElement]) -> Bool {
        var parentRef = el.parentRef
        var hops = 0
        while let ref = parentRef, hops < 12, let parent = byRef[ref] {
            if let l = parent.label, Resolver.fold(l) == foldedContainer { return true }
            if let id = parent.identifier, Resolver.fold(id) == foldedContainer { return true }
            parentRef = parent.parentRef
            hops += 1
        }
        return false
    }

    private static func containerLabel(of el: UIElement, byRef: [String: UIElement]) -> String? {
        var parentRef = el.parentRef
        var hops = 0
        while let ref = parentRef, hops < 12, let parent = byRef[ref] {
            if let l = parent.label?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty {
                return l
            }
            parentRef = parent.parentRef
            hops += 1
        }
        return nil
    }

    private static func normalizedCenter(of el: UIElement, in snapshot: Snapshot) -> ScreenPoint? {
        guard let frame = el.frame else { return nil }
        let window = el.windowRef.flatMap { ref in snapshot.windows.first { $0.ref == ref } }
            ?? snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
        guard let wf = window?.frame, wf.width > 0, wf.height > 0 else { return nil }
        let nx = (frame.center.x - wf.minX) / wf.width
        let ny = (frame.center.y - wf.minY) / wf.height
        guard nx >= -0.05 && nx <= 1.05 && ny >= -0.05 && ny <= 1.05 else { return nil }
        return ScreenPoint(x: max(0, min(1, nx)), y: max(0, min(1, ny)))
    }
}

/// A verified, parameterized micro-skill stored in `AppAtlas` (from `export def` or dialog-envelope mining).
public struct AtlasMacro: Codable, Hashable, Sendable {
    public var name: String
    public var params: [String]
    public var paramTypes: [String: String]
    public var bodyLines: [String]
    public var anchors: [AtlasAnchor]
    public var verifiedCount: Int
    public var lastVerified: Date
    public var bundleId: String?
    public var appVersion: String?
    public var toolkit: String?
    public var canonicalHash: String?
    public var dependencyHashes: [String: String]?
    public var branchCounts: [String: Int]?

    public init(name: String, params: [String] = [], paramTypes: [String: String] = [:],
                bodyLines: [String], anchors: [AtlasAnchor] = [], verifiedCount: Int = 1,
                lastVerified: Date = Date(), bundleId: String? = nil, appVersion: String? = nil,
                toolkit: String? = nil, canonicalHash: String? = nil,
                dependencyHashes: [String: String]? = nil, branchCounts: [String: Int]? = nil) {
        self.name = name
        self.params = params
        self.paramTypes = paramTypes
        self.bodyLines = bodyLines
        self.anchors = anchors
        self.verifiedCount = max(0, verifiedCount)
        self.lastVerified = lastVerified
        self.bundleId = bundleId
        self.appVersion = appVersion
        self.toolkit = toolkit
        self.canonicalHash = canonicalHash
        self.dependencyHashes = dependencyHashes
        self.branchCounts = branchCounts
    }

    /// Compact signature for `look` advertisement, e.g. `set_color(hex)`.
    public var signature: String {
        "\(name)(\(params.joined(separator: ", ")))"
    }

    /// Content-addressed identity covering app scope, body, params, anchors, and nested dependencies.
    public func computedHash(for fallbackBundleId: String? = nil) -> String {
        ProcedureEligibility.macroDigest(
            bundleId: bundleId ?? fallbackBundleId,
            appVersion: appVersion,
            toolkit: toolkit,
            name: name,
            params: params,
            paramTypes: paramTypes,
            bodyLines: bodyLines,
            anchors: anchors,
            dependencyHashes: dependencyHashes ?? [:]
        )
    }

    public var eligibilityTier: ProcedureEligibility.Tier {
        ProcedureEligibility.macroTier(self)
    }
}

/// An exported macro definition parsed from `export def name(params)` in PlanDSL, ready for verified promotion.
public struct ExportedMacro: Codable, Hashable, Sendable {
    public var name: String
    public var params: [String]
    public var paramTypes: [String: String]
    public var bodyLines: [String]
    public var anchors: [AtlasAnchor]
    public var dependencies: [String]
    public var invoked: Bool
    /// Expanded step IDs emitted under this macro invocation so promotion requires verified proof from its own steps.
    public var expandedStepIds: [Int]
    /// Originating execution pass (`run.pass`) when expanded, preventing cross-pass step-ID collisions (R4-03).
    public var pass: Int?
    /// Canonical `(params, bodyLines)` SHA-256 digests of the dependency definitions actually expanded (R4-05).
    public var dependencySignatures: [String: String]

    public init(name: String, params: [String] = [], paramTypes: [String: String] = [:],
                bodyLines: [String], anchors: [AtlasAnchor] = [],
                dependencies: [String] = [], invoked: Bool = true, expandedStepIds: [Int] = [],
                pass: Int? = nil, dependencySignatures: [String: String] = [:]) {
        self.name = name
        self.params = params
        self.paramTypes = paramTypes
        self.bodyLines = bodyLines
        self.anchors = anchors
        self.dependencies = dependencies
        self.invoked = invoked
        self.expandedStepIds = expandedStepIds
        self.pass = pass
        self.dependencySignatures = dependencySignatures
    }

    private enum CodingKeys: String, CodingKey {
        case name, params, paramTypes, bodyLines, anchors, dependencies, invoked, expandedStepIds, pass, dependencySignatures
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.params = try c.decodeIfPresent([String].self, forKey: .params) ?? []
        self.paramTypes = try c.decodeIfPresent([String: String].self, forKey: .paramTypes) ?? [:]
        self.bodyLines = try c.decode([String].self, forKey: .bodyLines)
        self.anchors = try c.decodeIfPresent([AtlasAnchor].self, forKey: .anchors) ?? []
        self.dependencies = try c.decodeIfPresent([String].self, forKey: .dependencies) ?? []
        self.invoked = try c.decodeIfPresent(Bool.self, forKey: .invoked) ?? true
        self.expandedStepIds = try c.decodeIfPresent([Int].self, forKey: .expandedStepIds) ?? []
        self.pass = try c.decodeIfPresent(Int.self, forKey: .pass)
        self.dependencySignatures = try c.decodeIfPresent([String: String].self, forKey: .dependencySignatures) ?? [:]
    }
}

/// On-disk per-app structural atlas document.
public struct AtlasRecord: Codable, Hashable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var bundleId: String
    public var edges: [AtlasEdge]
    public var macros: [AtlasMacro]

    public init(version: Int = Self.currentVersion, bundleId: String,
                edges: [AtlasEdge] = [], macros: [AtlasMacro] = []) {
        self.version = version
        self.bundleId = bundleId
        self.edges = edges
        self.macros = macros
    }
}

/// Privacy-safe, `flock`-locked per-app structural UI atlas and dialog-envelope micro-skill miner.
/// Persists ONLY structural UI metadata (`AtlasEdge` + verified `AtlasMacro`) at
/// `~/Library/Application Support/ras-computer-use/atlas/<sanitizedBundleId>.json`.
/// Never persists user text, field values, file paths, window document titles, or input-delivery mode quirks.
public final class AppAtlas: @unchecked Sendable {
    /// A single recorded episode fed into dialog-envelope micro-skill mining.
    public struct Episode: Sendable {
        public var goal: String
        public var appKey: String
        public var steps: [Step]
        public var fingerprints: [Int: Fingerprint]
        public var verified: Bool
        public var timestamp: Date
        public var runId: String

        public init(goal: String, appKey: String, steps: [Step], fingerprints: [Int: Fingerprint] = [:],
                    verified: Bool, timestamp: Date = Date(), runId: String = UUID().uuidString.lowercased()) {
            self.goal = goal
            self.appKey = appKey
            self.steps = steps
            self.fingerprints = fingerprints
            self.verified = verified
            self.timestamp = timestamp
            self.runId = runId
        }

        public init(goal: String, appKey: String, program: Program, fingerprints: [Int: Fingerprint] = [:],
                    verified: Bool, timestamp: Date = Date(), runId: String = UUID().uuidString.lowercased()) {
            self.init(goal: goal, appKey: appKey, steps: program.steps, fingerprints: fingerprints,
                      verified: verified, timestamp: timestamp, runId: runId)
        }
    }

    private let store: LockedJSONStore<AtlasRecord>

    public static let maxEdgesPerApp = 64
    public static let maxMacrosPerApp = 32

    public init(directory: String = AppAtlas.defaultDirectory) {
        self.store = LockedJSONStore<AtlasRecord>(directory: directory)
    }

    /// Per-user location matching `AGENTS.md` (`~/Library/Application Support/ras-computer-use/atlas`).
    public static var defaultDirectory: String {
        let env = ProcessInfo.processInfo.environment
        if let d = env["RCU_ATLAS_DIR"], !d.isEmpty { return d }
        return NSHomeDirectory() + "/Library/Application Support/ras-computer-use/atlas"
    }

    /// Converts a bundle ID into a safe single-component filename key.
    public static func sanitizeBundleId(_ bundleId: String) -> String {
        let trimmed = bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "unknown" }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        var out = ""
        for scalar in trimmed.unicodeScalars {
            if allowed.contains(scalar) {
                out.unicodeScalars.append(scalar)
            } else {
                out.append("_")
            }
        }
        while out.hasPrefix(".") { out.removeFirst() }
        return out.isEmpty ? "unknown" : String(out.prefix(128))
    }

    // MARK: - Persistence (flock-locked atomic JSON)

    public func load(for bundleId: String) -> AtlasRecord {
        let key = Self.sanitizeBundleId(bundleId)
        return store.load(key, defaultValue: { AtlasRecord(bundleId: bundleId) }, sanitize: Self.sanitize)
    }

    public func edges(for bundleId: String) -> [AtlasEdge] {
        load(for: bundleId).edges
    }

    public func macros(for bundleId: String) -> [AtlasMacro] {
        load(for: bundleId).macros
    }

    public func recordEdge(_ edge: AtlasEdge, for bundleId: String) {
        guard let clean = Self.sanitize(edge) else { return }
        let key = Self.sanitizeBundleId(bundleId)
        store.modify(key, defaultValue: { AtlasRecord(bundleId: bundleId) }, sanitize: Self.sanitize) { rec in
            if let idx = rec.edges.firstIndex(where: {
                $0.fromStateSig == clean.fromStateSig
                    && $0.triggerAction == clean.triggerAction
                    && $0.triggerLabel.caseInsensitiveCompare(clean.triggerLabel) == .orderedSame
            }) {
                var merged = rec.edges[idx]
                merged.verifiedCount += clean.verifiedCount
                merged.lastVerified = max(merged.lastVerified, clean.lastVerified)
                var seen = Set(merged.revealedControls)
                for ctrl in clean.revealedControls where !seen.contains(ctrl) {
                    merged.revealedControls.append(ctrl)
                    seen.insert(ctrl)
                }
                rec.edges[idx] = merged
            } else {
                rec.edges.append(clean)
                if rec.edges.count > Self.maxEdgesPerApp {
                    rec.edges.sort { ($0.verifiedCount, $0.lastVerified) > ($1.verifiedCount, $1.lastVerified) }
                    rec.edges = Array(rec.edges.prefix(Self.maxEdgesPerApp))
                }
            }
            return (true, ())
        }
    }

    public func recordMacro(_ macro: AtlasMacro, for bundleId: String) {
        let key = Self.sanitizeBundleId(bundleId)
        var stamped = macro
        if stamped.bundleId == nil || stamped.bundleId?.isEmpty == true { stamped.bundleId = bundleId }
        guard var clean = Self.sanitize(stamped) else { return }
        clean.bundleId = bundleId
        let incomingHash = clean.computedHash(for: bundleId)
        clean.canonicalHash = incomingHash
        store.modify(key, defaultValue: { AtlasRecord(bundleId: bundleId) }, sanitize: Self.sanitize) { rec in
            if let idx = rec.macros.firstIndex(where: { $0.name.lowercased() == clean.name.lowercased() }) {
                let existing = rec.macros[idx]
                let existingHash = existing.computedHash(for: bundleId)
                var updated = clean
                if existingHash == incomingHash && existing.appVersion == updated.appVersion {
                    // Only accumulate reputation when the canonical macro identity and app version match.
                    updated.verifiedCount = existing.verifiedCount + clean.verifiedCount
                    var mergedBranches = existing.branchCounts ?? [:]
                    if let incomingBranches = clean.branchCounts, !incomingBranches.isEmpty {
                        for (k, v) in incomingBranches { mergedBranches[k, default: 0] += v }
                    } else if clean.verifiedCount > 0, !mergedBranches.isEmpty {
                        mergedBranches[ProcedureEligibility.defaultBranch, default: 0] += clean.verifiedCount
                    }
                    updated.branchCounts = mergedBranches.isEmpty ? nil : mergedBranches
                } else {
                    // Any semantic change resets reputation to the incoming run's own count (never inherited).
                    updated.verifiedCount = max(0, clean.verifiedCount)
                }
                updated.lastVerified = max(existing.lastVerified, clean.lastVerified)
                rec.macros[idx] = updated
            } else {
                rec.macros.append(clean)
                if rec.macros.count > Self.maxMacrosPerApp {
                    rec.macros.sort { ($0.verifiedCount, $0.lastVerified) > ($1.verifiedCount, $1.lastVerified) }
                    rec.macros = Array(rec.macros.prefix(Self.maxMacrosPerApp))
                }
            }
            return (true, ())
        }
    }

    // MARK: - Compact `look` Advertisement (~50 tokens)

    /// Renders a compact (~50 token) advertisement of verified macros and known panel triggers for `look`.
    /// Example: `atlas macros: set_color(hex) · export_png(path) | panels: "Farbe…", "Ebenen"`
    public func advertise(for bundleId: String, maxMacros: Int = 6, maxPanels: Int = 4) -> String? {
        let rec = load(for: bundleId)
        let sortedMacros = rec.macros
            .sorted { ($0.verifiedCount, $0.lastVerified) > ($1.verifiedCount, $1.lastVerified) }
            .prefix(max(0, maxMacros))
            .map(\.signature)

        var seenPanels: Set<String> = []
        var panelLabels: [String] = []
        for edge in rec.edges.sorted(by: { ($0.verifiedCount, $0.lastVerified) > ($1.verifiedCount, $1.lastVerified) }) {
            let label = edge.triggerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }
            let fold = label.lowercased()
            if seenPanels.insert(fold).inserted {
                panelLabels.append("\"\(label)\"")
                if panelLabels.count >= max(0, maxPanels) { break }
            }
        }

        var sections: [String] = []
        if !sortedMacros.isEmpty {
            sections.append("macros: " + sortedMacros.joined(separator: " · "))
        }
        if !panelLabels.isEmpty {
            sections.append("panels: " + panelLabels.joined(separator: ", "))
        }
        guard !sections.isEmpty else { return nil }
        let full = "atlas " + sections.joined(separator: " | ")
        // Keep within ~50 tokens (~220 characters).
        if full.count <= 220 { return full }
        return String(full.prefix(217)) + "…"
    }

    // MARK: - Privacy & Invariant Sanitizer

    private static let forbiddenQuirkTokens: [String] = [
        "backgrounddrawdrop", "background_draw_drop", "deliverymode", "delivery_mode",
        "droppedkind", "dropped_kind", "foregroundfallback", "foreground_fallback",
        "realinputkinds", "real_input_kinds", "backgroundinput", "background_input"
    ]

    private static let documentExtensions: Set<String> = [
        "txt", "rtf", "rtfd", "md", "pdf", "doc", "docx", "pages", "numbers", "key",
        "csv", "tsv", "json", "xml", "yaml", "yml", "html", "htm", "svg", "png", "jpg",
        "jpeg", "webp", "tiff", "tif", "gif", "bmp", "psd", "kra", "ora", "blend",
        "swift", "py", "js", "ts", "rs", "go", "c", "cpp", "h", "zip", "tar", "gz", "dmg", "mp4", "mov"
    ]

    private static let pathRegex = try! NSRegularExpression(
        pattern: #"(?:file://[^\s"']+|[~/](?:Users|tmp|var|private|Volumes|Applications|Library|Desktop|Documents|Downloads|home|etc)[^\s"']*|[A-Za-z]:\\[^\s"']+)"#,
        options: [.caseInsensitive]
    )
    private static let emailRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#,
        options: []
    )
    private static let urlRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s"']+"#,
        options: [.caseInsensitive]
    )
    private static let hexColorRegex = try! NSRegularExpression(
        pattern: #"^#[0-9A-Fa-f]{6}$|^#[0-9A-Fa-f]{3}$"#,
        options: []
    )
    private static let quotedValueRegex = try! NSRegularExpression(
        pattern: #""((?:\\.|[^"\\])*)""#,
        options: []
    )
    private static let paramTokenRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z_][A-Za-z0-9_]*$"#,
        options: []
    )

    /// Returns true if `s` contains file paths, URLs, emails, document filenames, or delivery-mode quirk tokens.
    public static func containsForbiddenContent(_ s: String) -> Bool {
        let lower = s.lowercased()
        if forbiddenQuirkTokens.contains(where: { lower.contains($0) }) { return true }
        let range = NSRange(s.startIndex..., in: s)
        if pathRegex.firstMatch(in: s, range: range) != nil { return true }
        if emailRegex.firstMatch(in: s, range: range) != nil { return true }
        if urlRegex.firstMatch(in: s, range: range) != nil { return true }
        return false
    }

    /// Returns true if `s` looks like a user document title (e.g. `"report.pdf"`, `"Untitled 2 — Edited"`).
    public static func looksLikeDocumentTitle(_ s: String) -> Bool {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains(" — ") || trimmed.contains(" – ") { return true }
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace || $0 == "(" || $0 == ")" || $0 == "[" || $0 == "]" })
        for tok in tokens {
            let word = String(tok).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:\"'"))
            if let dot = word.lastIndex(of: "."), dot != word.startIndex {
                let ext = String(word[word.index(after: dot)...]).lowercased()
                if documentExtensions.contains(ext) { return true }
            }
        }
        return false
    }

    /// Sanitizes an accessibility identifier (keeps structural IDs, drops paths/PII/quirks/long strings).
    public static func sanitizeIdentifier(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64, !trimmed.contains("\n"), !trimmed.contains("\r") else { return nil }
        guard !containsForbiddenContent(trimmed), !looksLikeDocumentTitle(trimmed) else { return nil }
        return trimmed
    }

    /// Sanitizes a UI chrome label (drops paths, emails, URLs, document titles, multi-line user text, and delivery quirks).
    public static func sanitizeLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48, !trimmed.contains("\n"), !trimmed.contains("\r") else { return nil }
        guard !containsForbiddenContent(trimmed), !looksLikeDocumentTitle(trimmed) else { return nil }
        return trimmed
    }

    /// Sanitizes a state signature (structural tokens only).
    public static func sanitizeStateSig(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsForbiddenContent(trimmed), !looksLikeDocumentTitle(trimmed) else {
            return "state"
        }
        let cleaned = trimmed.replacingOccurrences(of: #"\s+"#, with: "_", options: .regularExpression)
        return String(cleaned.prefix(64))
    }

    /// Sanitizes a single PlanDSL macro body line so literal user text, paths, emails, URLs, document titles,
    /// and delivery-mode quirks can NEVER leak into persisted atlas JSON.
    public static func sanitizeBodyLine(_ raw: String, allowedParams: Set<String>? = nil) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n"), !trimmed.contains("\r") else { return nil }
        let lower = trimmed.lowercased()
        if forbiddenQuirkTokens.contains(where: { lower.contains($0) }) { return nil }

        // Scrub any literal paths/URLs/emails inside the line.
        var line = trimmed
        let ns = line as NSString
        var range = NSRange(location: 0, length: ns.length)
        line = pathRegex.stringByReplacingMatches(in: line, range: range, withTemplate: "{path}")
        range = NSRange(location: 0, length: (line as NSString).length)
        line = urlRegex.stringByReplacingMatches(in: line, range: range, withTemplate: "{url}")
        range = NSRange(location: 0, length: (line as NSString).length)
        line = emailRegex.stringByReplacingMatches(in: line, range: range, withTemplate: "{email}")

        // Scrub any remaining window-title `in "DocName.ext"` references before parsing so legacy lines parse cleanly.
        while let inRange = line.range(of: #"\s+in\s+"[^"]+""#, options: .regularExpression) {
            let segment = String(line[inRange])
            if looksLikeDocumentTitle(segment) || containsForbiddenContent(segment) {
                line.removeSubrange(inRange)
            } else {
                break
            }
        }
        line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        // Tokenize on arbitrary whitespace (matching `PlanLexer`, so tabs/non-breaking spaces cannot bypass — R3-14).
        let words = line.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        guard let first = words.first else { return nil }
        let hasStepNumber = Int(first.trimmingCharacters(in: CharacterSet(charactersIn: ".):"))) != nil
        let actionWord = (hasStepNumber && words.count >= 2 ? words[1] : first).lowercased()

        // Macro `use helper(...)` directives are not standalone PlanDSL steps; parse with the DSL's actual macro-call
        // grammar and sanitize EVERY argument (both quoted and unquoted — R4-12).
        if actionWord == "use" {
            let afterUse: String
            if hasStepNumber {
                let noNum = line.drop(while: { !$0.isWhitespace }).drop(while: { $0.isWhitespace })
                afterUse = String(noNum.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else {
                afterUse = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            }
            guard let (callee, args) = try? PlanDSL.parseMacroCall(afterUse), !callee.isEmpty else { return nil }
            let cleanArgs = args.map { PlanDSL.quote(sanitizePayload($0, isPath: false, strict: true, allowedParams: allowedParams)) }
            let prefix = hasStepNumber ? "\(words[0]) " : ""
            return "\(prefix)use \(callee)(\(cleanArgs.joined(separator: ", ")))"
        }

        // Parse the line via `PlanDSL.parse`, sanitize the full Step and Condition AST, and serialize back (R3-14).
        // Reject statements that fail to parse as a single valid step so sensitive payloads cannot evade sanitization.
        let parseInput = hasStepNumber ? line : "1 \(line)"
        guard let parsed = try? PlanDSL.parse(parseInput),
              parsed.steps.count == 1,
              parsed.handlers.isEmpty,
              parsed.doneWhen == nil,
              parsed.exportedMacros.isEmpty,
              let cleanStep = sanitizeStep(parsed.steps[0], allowedParams: allowedParams) else {
            return nil
        }
        let serialized = PlanDSL.serialize(cleanStep)
        let rendered = hasStepNumber ? serialized : String(serialized.drop(while: { $0 != " " }).dropFirst())
        return rendered.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let safeBoolLiterals: Set<String> = ["true", "false", "on", "off", "0", "1", "checked", "unchecked"]
    private static let syntheticPlaceholders: Set<String> = ["value", "path", "url", "email"]

    private static func sanitizePayload(_ raw: String, isPath: Bool, strict: Bool,
                                        allowedParams: Set<String>?) -> String {
        if raw.isEmpty || isPurePlaceholder(raw, allowedParams: allowedParams) { return raw }
        if isPath { return "{path}" }
        if safeBoolLiterals.contains(raw.lowercased()) { return raw }
        if strict { return "{value}" }
        if raw.count > 12 || looksLikeDocumentTitle(raw) || raw.contains(where: \.isWhitespace)
            || raw.contains("{") || containsForbiddenContent(raw) {
            return "{value}"
        }
        return raw
    }

    private static func targetContainsBareRef(_ t: Target?) -> Bool {
        guard let t else { return false }
        if t.ref != nil && t.role == nil && t.label == nil && t.identifier == nil && t.anchor == nil { return true }
        if let scope = t.scope {
            switch scope {
            case .inside(let inner), .spatial(_, let inner):
                if targetContainsBareRef(inner) { return true }
            case .ordinal, .cell:
                break
            }
        }
        return t.fallbacks.contains(where: targetContainsBareRef)
    }

    private static func sanitizeStep(_ step: Step, allowedParams: Set<String>?) -> Step? {
        var s = step
        // Reject unpinned procedure calls in persisted atlas macros (R6-04).
        if s.action == .call { return nil }
        switch s.action {
        case .type, .set, .paste, .openFile:
            if let text = s.text {
                s.text = sanitizePayload(text, isPath: s.action == .openFile, strict: false, allowedParams: allowedParams)
            }
        case .fill:
            guard let entries = s.fillEntries else { return nil }
            // Reject ephemeral bare refs (direct, scoped, or fallback) inside persisted macro `fill` targets (R6-05).
            if entries.contains(where: { targetContainsBareRef($0.target) }) { return nil }
            s.fillEntries = entries.map { entry in
                FillEntry(target: entry.target, value: sanitizePayload(entry.value, isPath: false, strict: true, allowedParams: allowedParams))
            }
        case .conditional, .ensure:
            guard let branch = s.branchSteps, !branch.isEmpty else { return nil }
            var cleanBranch: [Step] = []
            for child in branch {
                guard let c = sanitizeStep(child, allowedParams: allowedParams) else { return nil }
                cleanBranch.append(c)
            }
            s.branchSteps = cleanBranch
        default:
            break
        }
        if let g = s.guardCondition {
            s.guardCondition = sanitizeCondition(g, allowedParams: allowedParams)
        }
        if let e = s.expect {
            s.expect = sanitizeCondition(e, allowedParams: allowedParams)
        }
        return s
    }

    private static func sanitizeCondition(_ c: Condition, allowedParams: Set<String>?) -> Condition {
        switch c {
        case .valueEquals(let t, let v):
            return .valueEquals(t, sanitizePayload(v, isPath: false, strict: true, allowedParams: allowedParams))
        case .contains(let t, let v):
            return .contains(t, sanitizePayload(v, isPath: false, strict: true, allowedParams: allowedParams))
        case .ocrContains(let t, let v):
            return .ocrContains(t, sanitizePayload(v, isPath: false, strict: true, allowedParams: allowedParams))
        case .styled(let t, let v, let traits):
            return .styled(t, sanitizePayload(v, isPath: false, strict: true, allowedParams: allowedParams), traits)
        case .fileExists(let p):
            return .fileExists(sanitizePayload(p, isPath: true, strict: true, allowedParams: allowedParams))
        case .fileContains(let p, let v):
            return .fileContains(sanitizePayload(p, isPath: true, strict: true, allowedParams: allowedParams),
                                 sanitizePayload(v, isPath: false, strict: true, allowedParams: allowedParams))
        case .visualMatch(let t, let p, let score):
            return .visualMatch(t, sanitizePayload(p, isPath: true, strict: true, allowedParams: allowedParams), score)
        case .windowAppears(let w):
            return .windowAppears(sanitizePayload(w, isPath: false, strict: false, allowedParams: allowedParams))
        case .windowGone(let w):
            return .windowGone(sanitizePayload(w, isPath: false, strict: false, allowedParams: allowedParams))
        case .check(let q):
            return .check(sanitizePayload(q, isPath: false, strict: true, allowedParams: allowedParams))
        case .all(let cs):
            return .all(cs.map { sanitizeCondition($0, allowedParams: allowedParams) })
        case .any(let cs):
            return .any(cs.map { sanitizeCondition($0, allowedParams: allowedParams) })
        case .not(let inner):
            return .not(sanitizeCondition(inner, allowedParams: allowedParams))
        case .exists, .gone, .focused, .frontmost, .regionChanged, .colorIs, .regionColor:
            return c
        }
    }

    /// Canonicalizes a single macro body line via `PlanDSL` WITHOUT scrubbing payloads so formatting-only
    /// normalization (e.g. `wait 300ms` -> `wait 300`) is distinguished from semantic edits (R4-14).
    static func canonicalizeUnscrubbed(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n"), !trimmed.contains("\r") else { return nil }
        let words = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        guard let first = words.first else { return nil }
        let hasStepNumber = Int(first.trimmingCharacters(in: CharacterSet(charactersIn: ".):"))) != nil
        let actionWord = (hasStepNumber && words.count >= 2 ? words[1] : first).lowercased()
        if actionWord == "use" {
            let afterUse: String
            if hasStepNumber {
                let noNum = trimmed.drop(while: { !$0.isWhitespace }).drop(while: { $0.isWhitespace })
                afterUse = String(noNum.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else {
                afterUse = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            }
            guard let (callee, args) = try? PlanDSL.parseMacroCall(afterUse), !callee.isEmpty else { return nil }
            let canonicalArgs = args.map { PlanDSL.quote($0) }
            let prefix = hasStepNumber ? "\(words[0]) " : ""
            return "\(prefix)use \(callee)(\(canonicalArgs.joined(separator: ", ")))"
        }
        let parseInput = hasStepNumber ? trimmed : "1 \(trimmed)"
        guard let parsed = try? PlanDSL.parse(parseInput),
              parsed.steps.count == 1,
              parsed.handlers.isEmpty,
              parsed.doneWhen == nil,
              parsed.exportedMacros.isEmpty else {
            return nil
        }
        let serialized = PlanDSL.serialize(parsed.steps[0])
        let rendered = hasStepNumber ? serialized : String(serialized.drop(while: { $0 != " " }).dropFirst())
        return rendered.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// SHA-256 signature of a macro's parameters and canonicalized body lines (for pinning executed dependencies — R4-05).
    public static func macroBodySignature(params: [String], bodyLines: [String]) -> String {
        let canonical = bodyLines.map { canonicalizeUnscrubbed($0) ?? $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return ProcedureEligibility.sha256Hex("v1-body\u{00}" + params.joined(separator: ",") + "\u{00}" + canonical.joined(separator: "\n"))
    }

    /// Transitive closure digest combining a macro's own body signature with the lowercased dependency closure signatures (R5-06).
    public static func macroClosureDigest(bodySignature: String, dependencySignatures: [String: String]) -> String {
        let sorted = dependencySignatures
            .map { (key: $0.key.lowercased(), value: $0.value) }
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ",")
        return ProcedureEligibility.sha256Hex("v2-closure\u{00}\(bodySignature)\u{00}\(sorted)")
    }

    /// Computes the transitive closure signature for a persisted atlas macro, returning `nil` on cycle, missing
    /// dependency, or mismatched pinned dependency hash (R5-06).
    public static func macroClosureSignature(for name: String, in macrosByLowerName: [String: AtlasMacro],
                                             bundleId: String?, visiting: Set<String> = []) -> String? {
        let lower = name.lowercased()
        guard !visiting.contains(lower), let macro = macrosByLowerName[lower] else { return nil }
        var nextVisiting = visiting
        nextVisiting.insert(lower)
        var depSigs: [String: String] = [:]
        if let deps = macro.dependencyHashes {
            for (depName, expectedHash) in deps {
                let dk = depName.lowercased()
                guard let depMacro = macrosByLowerName[dk],
                      depMacro.computedHash(for: bundleId) == expectedHash,
                      let depSig = macroClosureSignature(for: dk, in: macrosByLowerName, bundleId: bundleId, visiting: nextVisiting) else {
                    return nil
                }
                depSigs[dk] = depSig
            }
        }
        let bodySig = macroBodySignature(params: macro.params, bodyLines: macro.bodyLines)
        return macroClosureDigest(bodySignature: bodySig, dependencySignatures: depSigs)
    }

    private static func isPurePlaceholder(_ payload: String, allowedParams: Set<String>?) -> Bool {
        guard payload.hasPrefix("{"), payload.hasSuffix("}"), payload.count >= 3 else { return false }
        let inner = String(payload.dropFirst().dropLast())
        guard !inner.contains("{"), !inner.contains("}"), !inner.contains(where: \.isWhitespace) else { return false }
        let base: String
        if inner.hasSuffix(":name") {
            base = String(inner.dropLast(5))
        } else if inner.hasSuffix(":number") {
            base = String(inner.dropLast(7))
        } else {
            base = inner
        }
        guard !base.isEmpty,
              paramTokenRegex.firstMatch(in: base, range: NSRange(base.startIndex..., in: base)) != nil else {
            return false
        }
        if let allowedParams {
            return allowedParams.contains(base) || syntheticPlaceholders.contains(base)
        }
        return true
    }

    public static func sanitize(_ control: AtlasControl) -> AtlasControl? {
        let role = control.role.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !role.isEmpty, !containsForbiddenContent(role) else { return nil }
        let id = sanitizeIdentifier(control.identifier)
        let label = sanitizeLabel(control.label)
        let container = sanitizeLabel(control.container)
        guard id != nil || label != nil else { return nil }
        return AtlasControl(role: role, identifier: id, label: label, container: container)
    }

    public static func sanitize(_ anchor: AtlasAnchor) -> AtlasAnchor? {
        let role = anchor.role.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !role.isEmpty, !containsForbiddenContent(role) else { return nil }
        let id = sanitizeIdentifier(anchor.identifier)
        let label = sanitizeLabel(anchor.label)
        let container = sanitizeLabel(anchor.container)
        let pt = anchor.normalizedPoint.flatMap { p -> ScreenPoint? in
            guard p.x.isFinite, p.y.isFinite else { return nil }
            return ScreenPoint(x: max(0, min(1, p.x)), y: max(0, min(1, p.y)))
        }
        guard id != nil || label != nil || pt != nil else { return nil }
        return AtlasAnchor(identifier: id, role: role, label: label, container: container, normalizedPoint: pt)
    }

    public static func sanitize(_ edge: AtlasEdge) -> AtlasEdge? {
        guard let triggerLabel = sanitizeLabel(edge.triggerLabel) else { return nil }
        let action = edge.triggerAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !action.isEmpty, !containsForbiddenContent(action) else { return nil }
        let sig = sanitizeStateSig(edge.fromStateSig)
        let controls = edge.revealedControls.compactMap(sanitize)
        return AtlasEdge(
            fromStateSig: sig,
            triggerAction: action,
            triggerLabel: triggerLabel,
            revealedControls: controls,
            verifiedCount: edge.verifiedCount,
            lastVerified: edge.lastVerified
        )
    }

    public static func sanitize(_ macro: AtlasMacro) -> AtlasMacro? {
        let name = macro.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 48,
              paramTokenRegex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil,
              !containsForbiddenContent(name) else { return nil }
        let cleanParams = macro.params.filter { p in
            paramTokenRegex.firstMatch(in: p, range: NSRange(p.startIndex..., in: p)) != nil
        }
        let cleanTypes = macro.paramTypes.filter { k, v in
            cleanParams.contains(k) && !containsForbiddenContent(v) && v.count <= 24
        }
        // Reject the entire macro if any parameter or body line fails sanitization so dropping a rejected line
        // can never silently alter the surviving program's semantics.
        guard cleanParams.count == macro.params.count else { return nil }
        let allowedParams = Set(cleanParams)
        var cleanBody: [String] = []
        cleanBody.reserveCapacity(macro.bodyLines.count)
        for rawLine in macro.bodyLines {
            guard let sanitized = sanitizeBodyLine(rawLine, allowedParams: allowedParams) else { return nil }
            cleanBody.append(sanitized)
        }
        guard !cleanBody.isEmpty else { return nil }
        let cleanAnchors = macro.anchors.compactMap(sanitize)
        let cleanBundle = macro.bundleId.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        var result = AtlasMacro(
            name: name,
            params: cleanParams,
            paramTypes: cleanTypes,
            bodyLines: cleanBody,
            anchors: cleanAnchors,
            verifiedCount: macro.verifiedCount,
            lastVerified: macro.lastVerified,
            bundleId: cleanBundle,
            appVersion: macro.appVersion,
            toolkit: macro.toolkit,
            canonicalHash: macro.canonicalHash,
            dependencyHashes: macro.dependencyHashes,
            branchCounts: macro.branchCounts
        )
        let expectedHash = result.computedHash(for: cleanBundle)
        let rawLines = macro.bodyLines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        // Compare canonicalized AST semantics rather than raw syntax so harmless normalization
        // (e.g. `wait 300ms` -> `wait 300`) does not wipe valid verification counts (R4-14).
        let bodyModified: Bool = {
            guard cleanBody.count == rawLines.count else { return true }
            return zip(cleanBody, rawLines).contains { clean, raw in
                guard let canonicalRaw = canonicalizeUnscrubbed(raw) else { return clean != raw }
                return clean != canonicalRaw
            }
        }()
        let metadataModified = (cleanAnchors != macro.anchors)
            || (cleanTypes != macro.paramTypes)
            || (name != macro.name)
            || (cleanParams != macro.params)
            || (cleanBundle != macro.bundleId)
        let rawHashMatches = macro.canonicalHash != nil && macro.canonicalHash == macro.computedHash(for: cleanBundle)
        let hashMismatched = macro.canonicalHash != nil
            && macro.canonicalHash != expectedHash
            && !(rawHashMatches && !bodyModified && !metadataModified)
        if bodyModified || metadataModified || hashMismatched {
            // Reset inherited reputation whenever sanitization altered semantics/metadata or persisted digest mismatched (R2-21, R4-14, R5-13).
            result.verifiedCount = 0
            result.branchCounts = nil
        }
        result.canonicalHash = expectedHash
        return result
    }

    public static func sanitize(_ record: AtlasRecord) -> AtlasRecord {
        AtlasRecord(
            version: record.version,
            bundleId: sanitizeBundleId(record.bundleId),
            edges: record.edges.compactMap(sanitize),
            macros: record.macros.compactMap(sanitize)
        )
    }

    // MARK: - Dialog-Envelope Micro-Skill Miner

    private static let confirmLabels: Set<String> = [
        "ok", "apply", "save", "export", "done", "confirm", "create", "open", "replace",
        "anwenden", "speichern", "exportieren", "fertig", "bestätigen", "erstellen", "öffnen"
    ]

    /// Mines parameterized micro-skills from verified `Episode` runs by slicing on dialog/sheet envelopes:
    /// `(dialog/sheet appeared → interior edits → confirm/window gone)`.
    /// Unverified episodes are strictly ignored. Typed/set literals are parameterized (`#RRGGBB` → `{hex}`,
    /// numeric values → `{px}`/`{n}`, file paths → `{path}`).
    public static func mineDialogMacros(from episodes: [Episode]) -> [AtlasMacro] {
        var byDigest: [String: AtlasMacro] = [:]
        var order: [String] = []
        var seenRunIds: Set<String> = []

        for episode in episodes where episode.verified && episode.steps.count >= 2 {
            guard seenRunIds.insert(episode.runId).inserted else { continue }
            var seenInEpisode: Set<String> = []
            let slices = dialogEnvelopeSlices(in: episode.steps)
            for slice in slices {
                guard var macro = buildMacro(from: slice, episode: episode) else { continue }
                let digest = macro.computedHash(for: episode.appKey)
                // Deduplicate by (runId, canonicalDigest) so two matching slices in one run yield at most 1 credit (R2-23).
                guard seenInEpisode.insert(digest).inserted else { continue }
                macro.canonicalHash = digest
                if var existing = byDigest[digest] {
                    existing.verifiedCount += 1
                    existing.lastVerified = max(existing.lastVerified, macro.lastVerified)
                    byDigest[digest] = existing
                } else {
                    byDigest[digest] = macro
                    order.append(digest)
                }
            }
        }
        return order.compactMap { byDigest[$0] }
    }

    private struct DialogSlice {
        var openIndex: Int
        var closeIndex: Int
        var dialogName: String?
    }

    private static func dialogEnvelopeSlices(in steps: [Step]) -> [DialogSlice] {
        var slices: [DialogSlice] = []
        var i = 0
        while i < steps.count {
            if let dialogName = dialogOpened(by: steps[i]) {
                // Find the matching close/confirm step after at least one interior step.
                var closeIdx: Int?
                for j in (i + 1)..<steps.count {
                    if dialogClosed(by: steps[j], matching: dialogName) {
                        closeIdx = j
                        break
                    }
                }
                if let closeIdx, closeIdx >= i + 2 {
                    let interior = steps[(i + 1)..<closeIdx]
                    let hasEdit = interior.contains { [.type, .set, .paste, .select, .click, .press].contains($0.action) }
                    if hasEdit {
                        slices.append(DialogSlice(openIndex: i, closeIndex: closeIdx, dialogName: dialogName))
                        i = closeIdx + 1
                        continue
                    }
                }
            }
            i += 1
        }
        return slices
    }

    private static func dialogOpened(by step: Step) -> String? {
        if let expect = step.expect {
            switch expect {
            case .windowAppears(let title):
                return title
            case .exists(let target):
                if let role = target.role, ["AXSheet", "AXDialog", "AXPopover"].contains(role) {
                    return target.label ?? role
                }
            default:
                break
            }
        }
        return nil
    }

    private static func dialogClosed(by step: Step, matching dialogName: String) -> Bool {
        if let expect = step.expect {
            switch expect {
            case .windowGone:
                return true
            case .gone(let target):
                if let role = target.role, ["AXSheet", "AXDialog", "AXPopover"].contains(role) {
                    return true
                }
                if let label = target.label, !dialogName.isEmpty,
                   label.localizedCaseInsensitiveContains(dialogName) {
                    return true
                }
            default:
                break
            }
        }
        if [.press, .click].contains(step.action), let label = step.target?.label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           confirmLabels.contains(label) {
            return true
        }
        if step.action == .key, let k = step.text?.lowercased(), k == "return" || k == "enter" {
            return true
        }
        return false
    }

    private static func buildMacro(from slice: DialogSlice, episode: Episode) -> AtlasMacro? {
        let sliceSteps = Array(episode.steps[slice.openIndex...slice.closeIndex])
        var params: [String] = []
        var paramTypes: [String: String] = [:]
        var bodyLines: [String] = []
        var anchors: [AtlasAnchor] = []
        var seenAnchors: Set<AtlasAnchor> = []

        func allocParam(base: String, type: String) -> String {
            var candidate = base
            var suffix = 2
            while params.contains(candidate) {
                candidate = "\(base)\(suffix)"
                suffix += 1
            }
            params.append(candidate)
            paramTypes[candidate] = type
            return candidate
        }

        for step in sliceSteps {
            var s = step
            if [.type, .set, .paste, .openFile].contains(s.action), let rawVal = s.text?.trimmingCharacters(in: .whitespacesAndNewlines), !rawVal.isEmpty {
                if !rawVal.contains("{") {
                    if let (base, type) = classifyLiteral(rawVal, step: s) {
                        let name = allocParam(base: base, type: type)
                        s.text = "{\(name)}"
                        if let exp = s.expect {
                            s.expect = exp.mapValues { $0 == rawVal ? "{\(name)}" : $0 }
                        }
                    }
                }
            }
            if let fp = episode.fingerprints[step.id] {
                let anchor = AtlasAnchor(
                    identifier: sanitizeIdentifier(fp.identifier),
                    role: fp.role,
                    label: sanitizeLabel(fp.names.first),
                    container: nil,
                    normalizedPoint: nil
                )
                if let cleanAnchor = sanitize(anchor), seenAnchors.insert(cleanAnchor).inserted {
                    anchors.append(cleanAnchor)
                }
            }
            let serialized = PlanDSL.serialize(s)
            guard let cleanLine = sanitizeBodyLine(serialized) else { return nil }
            bodyLines.append(cleanLine)
        }

        guard !bodyLines.isEmpty else { return nil }
        let name = deriveMacroName(dialogName: slice.dialogName, triggerStep: sliceSteps.first, paramTypes: paramTypes)
        let macro = AtlasMacro(
            name: name,
            params: params,
            paramTypes: paramTypes,
            bodyLines: bodyLines,
            anchors: anchors,
            verifiedCount: 1,
            lastVerified: episode.timestamp
        )
        return sanitize(macro)
    }

    private static func classifyLiteral(_ value: String, step: Step) -> (base: String, type: String)? {
        let range = NSRange(value.startIndex..., in: value)
        if hexColorRegex.firstMatch(in: value, range: range) != nil {
            return ("hex", "hex")
        }
        if value.hasPrefix("/") || value.hasPrefix("~/") || step.action == .openFile || pathRegex.firstMatch(in: value, range: range) != nil {
            return ("path", "path")
        }
        let lowerVal = value.lowercased()
        let numericNoUnit = lowerVal
            .replacingOccurrences(of: "px", with: "")
            .replacingOccurrences(of: "pt", with: "")
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: .whitespaces)
        if numericNoUnit.range(of: #"^-?\d+(?:[.,]\d+)?$"#, options: .regularExpression) != nil {
            let targetHint = (step.target?.label ?? "").lowercased()
            let isPx = lowerVal.contains("px")
                || ["width", "height", "size", "radius", "breite", "höhe", "größe", "px"].contains { targetHint.contains($0) }
            return (isPx ? "px" : "n", isPx ? "px" : "number")
        }
        return nil
    }

    private static func deriveMacroName(dialogName: String?, triggerStep: Step?, paramTypes: [String: String]) -> String {
        let rawSource = sanitizeLabel(dialogName)
            ?? sanitizeLabel(triggerStep?.target?.label)
            ?? sanitizeLabel(triggerStep?.menu?.last)
            ?? "dialog"
        let folded = Resolver.fold(rawSource)
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let stem = folded.isEmpty ? "dialog" : String(folded.prefix(24))
        if paramTypes.values.contains("hex") && !stem.hasPrefix("set_") {
            return "set_\(stem)"
        }
        if paramTypes.values.contains("path") && !stem.contains("export") && !stem.contains("save") {
            return "save_\(stem)"
        }
        return stem.first?.isNumber == true ? "m_\(stem)" : stem
    }
}
