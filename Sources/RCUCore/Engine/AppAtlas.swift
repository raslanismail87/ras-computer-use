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

    public init(name: String, params: [String] = [], paramTypes: [String: String] = [:],
                bodyLines: [String], anchors: [AtlasAnchor] = [], verifiedCount: Int = 1,
                lastVerified: Date = Date()) {
        self.name = name
        self.params = params
        self.paramTypes = paramTypes
        self.bodyLines = bodyLines
        self.anchors = anchors
        self.verifiedCount = max(1, verifiedCount)
        self.lastVerified = lastVerified
    }

    /// Compact signature for `look` advertisement, e.g. `set_color(hex)`.
    public var signature: String {
        "\(name)(\(params.joined(separator: ", ")))"
    }
}

/// An exported macro definition parsed from `export def name(params)` in PlanDSL, ready for verified promotion.
public struct ExportedMacro: Codable, Hashable, Sendable {
    public var name: String
    public var params: [String]
    public var paramTypes: [String: String]
    public var bodyLines: [String]
    public var anchors: [AtlasAnchor]

    public init(name: String, params: [String] = [], paramTypes: [String: String] = [:],
                bodyLines: [String], anchors: [AtlasAnchor] = []) {
        self.name = name
        self.params = params
        self.paramTypes = paramTypes
        self.bodyLines = bodyLines
        self.anchors = anchors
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

        public init(goal: String, appKey: String, steps: [Step], fingerprints: [Int: Fingerprint] = [:],
                    verified: Bool, timestamp: Date = Date()) {
            self.goal = goal
            self.appKey = appKey
            self.steps = steps
            self.fingerprints = fingerprints
            self.verified = verified
            self.timestamp = timestamp
        }

        public init(goal: String, appKey: String, program: Program, fingerprints: [Int: Fingerprint] = [:],
                    verified: Bool, timestamp: Date = Date()) {
            self.init(goal: goal, appKey: appKey, steps: program.steps, fingerprints: fingerprints,
                      verified: verified, timestamp: timestamp)
        }
    }

    private struct FileStamp: Equatable {
        var modified: Date?
        var size: Int?
        var inode: Int?
    }

    private let directory: URL
    private let lock = NSLock()
    private var cache: [String: (record: AtlasRecord, stamp: FileStamp?)] = [:]

    public static let maxEdgesPerApp = 64
    public static let maxMacrosPerApp = 32

    public init(directory: String = AppAtlas.defaultDirectory) {
        self.directory = URL(fileURLWithPath: directory)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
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

    private func file(_ key: String) -> URL { directory.appendingPathComponent(key + ".json") }

    private func stamp(_ key: String) -> FileStamp? { stamp(at: file(key)) }

    private func stamp(at url: URL) -> FileStamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return FileStamp(
            modified: a[.modificationDate] as? Date,
            size: (a[.size] as? NSNumber)?.intValue,
            inode: (a[.systemFileNumber] as? NSNumber)?.intValue
        )
    }

    private func exclusive<T>(_ key: String, _ body: () -> T) -> T {
        let lockURL = directory.appendingPathComponent("." + key + ".lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        var locked = false
        if fd >= 0 {
            var r: Int32
            repeat { r = flock(fd, LOCK_EX) } while r != 0 && errno == EINTR
            locked = r == 0
        }
        defer {
            if locked { flock(fd, LOCK_UN) }
            if fd >= 0 { close(fd) }
        }
        return body()
    }

    private func loadUnlocked(_ key: String, bundleId: String) -> AtlasRecord {
        let current = stamp(key)
        if let c = cache[key], c.stamp == current { return c.record }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let decoded = (try? Data(contentsOf: file(key))).flatMap { try? dec.decode(AtlasRecord.self, from: $0) }
        let record = decoded.map(Self.sanitize) ?? AtlasRecord(bundleId: bundleId)
        cache[key] = (record, current)
        return record
    }

    private func storeUnlocked(_ key: String, _ rawRecord: AtlasRecord) {
        let record = Self.sanitize(rawRecord)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let temp = directory.appendingPathComponent(".\(key).\(UUID().uuidString).tmp")
        guard let data = try? enc.encode(record), (try? data.write(to: temp)) != nil else {
            cache[key] = nil
            return
        }
        let written = stamp(at: temp)
        guard rename(temp.path, file(key).path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            cache[key] = nil
            return
        }
        cache[key] = (record, written)
    }

    public func load(for bundleId: String) -> AtlasRecord {
        let key = Self.sanitizeBundleId(bundleId)
        return lock.withLock { loadUnlocked(key, bundleId: bundleId) }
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
        lock.withLock {
            exclusive(key) {
                var rec = loadUnlocked(key, bundleId: bundleId)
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
                storeUnlocked(key, rec)
            }
        }
    }

    public func recordMacro(_ macro: AtlasMacro, for bundleId: String) {
        guard let clean = Self.sanitize(macro) else { return }
        let key = Self.sanitizeBundleId(bundleId)
        lock.withLock {
            exclusive(key) {
                var rec = loadUnlocked(key, bundleId: bundleId)
                if let idx = rec.macros.firstIndex(where: { $0.name.lowercased() == clean.name.lowercased() }) {
                    var updated = clean
                    updated.verifiedCount = rec.macros[idx].verifiedCount + clean.verifiedCount
                    updated.lastVerified = max(rec.macros[idx].lastVerified, clean.lastVerified)
                    rec.macros[idx] = updated
                } else {
                    rec.macros.append(clean)
                    if rec.macros.count > Self.maxMacrosPerApp {
                        rec.macros.sort { ($0.verifiedCount, $0.lastVerified) > ($1.verifiedCount, $1.lastVerified) }
                        rec.macros = Array(rec.macros.prefix(Self.maxMacrosPerApp))
                    }
                }
                storeUnlocked(key, rec)
            }
        }
    }

    public func clear(for bundleId: String) {
        let key = Self.sanitizeBundleId(bundleId)
        lock.withLock {
            exclusive(key) {
                try? FileManager.default.removeItem(at: file(key))
                cache[key] = nil
            }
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
    public static func sanitizeBodyLine(_ raw: String) -> String? {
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

        // For value-entering steps (`type`, `set`, `paste`, `open`), ensure the payload is a pure `{param}`
        // placeholder or a safe short token rather than arbitrary user text or document titles.
        let words = line.split(separator: " ", maxSplits: 2).map(String.init)
        let actionWord: String = {
            guard let first = words.first else { return "" }
            if Int(first.trimmingCharacters(in: CharacterSet(charactersIn: ".):"))) != nil, words.count >= 2 {
                return words[1].lowercased()
            }
            return first.lowercased()
        }()
        if ["type", "set", "paste", "open"].contains(actionWord) {
            let matches = quotedValueRegex.matches(in: line, range: NSRange(line.startIndex..., in: line))
            if let lastMatch = matches.last, let innerRange = Range(lastMatch.range(at: 1), in: line) {
                let payload = String(line[innerRange])
                let isPurePlaceholder = payload.hasPrefix("{") && payload.hasSuffix("}")
                    && !payload.dropFirst().dropLast().contains("{")
                    && !payload.dropFirst().dropLast().contains("}")
                    && !payload.contains(" ")
                if !isPurePlaceholder, payload.count > 12 || looksLikeDocumentTitle(payload) || payload.contains(" ") || payload.contains("{") {
                    let replacement = actionWord == "open" ? "{path}" : "{value}"
                    line.replaceSubrange(innerRange, with: replacement)
                }
            }
        }

        // Scrub any remaining window-title `in "DocName.ext"` references.
        if let inRange = line.range(of: #" in "[^"]+""#, options: .regularExpression) {
            let segment = String(line[inRange])
            if looksLikeDocumentTitle(segment) || containsForbiddenContent(segment) {
                line.removeSubrange(inRange)
            }
        }
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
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
        let cleanBody = macro.bodyLines.compactMap(sanitizeBodyLine)
        guard !cleanBody.isEmpty else { return nil }
        let cleanAnchors = macro.anchors.compactMap(sanitize)
        return AtlasMacro(
            name: name,
            params: cleanParams,
            paramTypes: cleanTypes,
            bodyLines: cleanBody,
            anchors: cleanAnchors,
            verifiedCount: macro.verifiedCount,
            lastVerified: macro.lastVerified
        )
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
        var byName: [String: AtlasMacro] = [:]
        var order: [String] = []

        for episode in episodes where episode.verified && episode.steps.count >= 2 {
            let slices = dialogEnvelopeSlices(in: episode.steps)
            for slice in slices {
                guard let macro = buildMacro(from: slice, episode: episode) else { continue }
                if var existing = byName[macro.name] {
                    existing.verifiedCount += 1
                    existing.lastVerified = max(existing.lastVerified, macro.lastVerified)
                    byName[macro.name] = existing
                } else {
                    byName[macro.name] = macro
                    order.append(macro.name)
                }
            }
        }
        return order.compactMap { byName[$0] }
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
            if let cleanLine = sanitizeBodyLine(serialized) {
                bodyLines.append(cleanLine)
            }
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
