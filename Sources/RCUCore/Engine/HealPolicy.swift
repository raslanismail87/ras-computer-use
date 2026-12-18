import Foundation

/// Opt-in selector healing mode for `act`. Defaults to `.off` so explicit programs remain 100% deterministic
/// unless the caller explicitly requests safe single-shot recovery.
public enum HealMode: String, Codable, Hashable, Sendable, CaseIterable {
    case off
    case safe

    public static let `default`: HealMode = .off
}

/// A pre-filtered, safety-cleared UI element candidate offered to a `CandidateHealer`.
public struct HealCandidate: Codable, Hashable, Sendable {
    public var index: Int
    public var ref: String
    public var role: String
    public var label: String
    public var identifier: String?
    public var container: String?

    public init(index: Int, ref: String, role: String, label: String, identifier: String? = nil, container: String? = nil) {
        self.index = index
        self.ref = ref
        self.role = role
        self.label = label
        self.identifier = identifier
        self.container = container
    }
}

/// The bounded 1-shot result of healing a missed selector onto a safe candidate.
public struct HealResult: Codable, Hashable, Sendable {
    public var candidateIndex: Int
    public var originalQuery: String
    public var resolvedRef: String
    public var resolvedLabel: String
    public var confidence: Double
    public var reason: String

    public init(candidateIndex: Int, originalQuery: String, resolvedRef: String, resolvedLabel: String, confidence: Double, reason: String) {
        self.candidateIndex = candidateIndex
        self.originalQuery = originalQuery
        self.resolvedRef = resolvedRef
        self.resolvedLabel = resolvedLabel
        self.confidence = confidence
        self.reason = reason
    }

    /// Compact audit string recorded in `act` output whenever a step was healed.
    public var auditNote: String {
        "healed: <\(originalQuery) -> \(resolvedRef) \(resolvedLabel)>"
    }
}

/// Picks at most one safe candidate for a missed UI selector within a tight deadline.
/// Implementations must return `nil` on uncertainty, timeout, or confidence below `HealPolicy.minConfidence`.
public protocol CandidateHealer: Sendable {
    func pickCandidate(query: String, roleHint: String?, candidates: [HealCandidate], deadlineMs: Int) async -> HealResult?
}

/// Safety-first policy and hard guardrails for opt-in `act(heal: "safe")` selector recovery.
/// Destructive, save/overwrite, outward-facing, permission, and file-chooser controls are stripped
/// deterministically BEFORE any model sees the candidate list.
public enum HealPolicy {
    /// Hard cap: at most one heal attempt per failed step.
    public static let maxAttemptsPerStep: Int = 1
    /// Minimum calibrated confidence required to accept a healed target.
    public static let minConfidence: Double = 0.75
    /// Default per-step healing deadline in milliseconds.
    public static let defaultDeadlineMs: Int = 1_500
    /// Maximum number of candidates exposed to a healer in a single call.
    public static let maxCandidates: Int = 24

    /// Actions eligible for target-selector healing (never file-open, app launch, raw key combos, menus, or escalation).
    public static let healableActions: Set<StepAction> = [
        .press, .click, .dclick, .hover, .focus, .type, .set, .paste, .read, .scroll, .scrollTo,
    ]

    /// Returns whether a failed step is eligible for a single safe heal attempt under the hard guardrails:
    /// - `mode == .safe` (never when `.off`)
    /// - `attemptsUsed < maxAttemptsPerStep` (max 1 attempt per failed step)
    /// - never retries uncertain receipts
    /// - never self-certifies `done:` checks
    public static func canHeal(
        mode: HealMode,
        step: Step,
        attemptsUsed: Int,
        isUncertainReceipt: Bool,
        isDoneCheck: Bool
    ) -> Bool {
        guard mode == .safe else { return false }
        guard attemptsUsed < maxAttemptsPerStep else { return false }
        guard !isUncertainReceipt, !isDoneCheck else { return false }
        guard let target = step.target, !target.isLiteralIdentity, healableActions.contains(step.action) else { return false }
        return true
    }

    /// Validates that a healer result meets the confidence floor and points at a valid candidate index.
    public static func accepts(_ result: HealResult?, candidateCount: Int) -> Bool {
        guard let result else { return false }
        guard result.confidence.isFinite, result.confidence >= minConfidence else { return false }
        guard (0..<candidateCount).contains(result.candidateIndex) else { return false }
        return true
    }

    /// Filters live UI elements through `SafetyGate` and heal-specific safety rules so that ANY destructive,
    /// delete, overwrite, save, send, submit, purchase, permission, or file-chooser control is stripped before
    /// any model sees it (unless explicitly covered by `allow` — and file-chooser / unnamed document selection
    /// is STILL never allowed regardless of `allow`).
    public static func filterSafeCandidates(
        _ elements: [UIElement],
        allow: Set<RiskClass>,
        snapshot: Snapshot? = nil,
        app: AppRef = AppRef(name: "", bundleId: nil, pid: 0),
        safety: SafetyGate = SafetyGate()
    ) -> [HealCandidate] {
        var out: [HealCandidate] = []
        out.reserveCapacity(min(elements.count, maxCandidates))

        for el in elements {
            guard out.count < maxCandidates else { break }
            guard el.enabled else { continue }
            guard el.role != "AXSecureTextField" else { continue }
            guard let label = displayLabel(of: el) else { continue }

            let containers = snapshot.map { SafetyGate.containerNames(of: el, in: $0) } ?? []
            if isUnsafeCandidate(el, containers: containers, allow: allow, app: app, safety: safety) {
                continue
            }

            out.append(HealCandidate(
                index: out.count,
                ref: el.ref,
                role: el.role,
                label: label,
                identifier: el.identifier,
                container: containers.first
            ))
        }
        return out
    }

    // MARK: - Private Safety Classification

    private static let fileChooserPhrases: [String] = [
        "open", "open file", "open document", "open recent", "choose", "choose file", "select file",
        "browse", "import", "attach", "attach file", "load file",
        "öffnen", "offnen", "datei öffnen", "datei offnen", "auswählen", "auswahlen", "durchsuchen", "importieren",
        "فتح", "فتح ملف", "اختر ملف", "تصفح", "استيراد",
    ]

    private static let fileChooserIdentifierHints: [String] = [
        "openpanel", "savepanel", "filechooser", "choosefile", "selectfile", "openfile", "opendocument", "recentdocument",
    ]

    private static let savePhrases: [String] = [
        "save", "save as", "save all", "save copy", "export", "export as",
        "sichern", "sichern unter", "speichern", "speichern unter", "exportieren",
        "حفظ", "حفظ باسم", "تصدير",
    ]

    private static let permissionPhrases: [String] = [
        "allow", "always allow", "allow once", "grant", "grant access", "authorize", "trust",
        "permission", "permissions", "enable access", "approve", "accept",
        "erlauben", "immer erlauben", "zulassen", "berechtigung", "autorisieren", "vertrauen", "genehmigen",
        "السماح", "سماح", "منح", "إذن", "أذونات", "تفويض", "وثوق",
    ]

    private static let destructiveExtraPhrases: [String] = [
        "uninstall", "format", "wipe", "factory reset", "reset all", "clear all", "empty trash", "destroy", "revoke",
        "deinstallieren", "formatieren", "zurücksetzen", "zurucksetzen", "papierkorb entleeren", "widerrufen",
        "إلغاء التثبيت", "تهيئة", "إعادة تعيين", "إفراغ",
    ]

    private static func displayLabel(of el: UIElement) -> String? {
        for raw in [el.label, el.visibleText, el.identifier] {
            if let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return nil
    }

    private static func isUnsafeCandidate(
        _ el: UIElement,
        containers: [String],
        allow: Set<RiskClass>,
        app: AppRef,
        safety: SafetyGate
    ) -> Bool {
        let allTexts = collectTexts(of: el)

        // 1. File-chooser / unnamed document selection: NEVER allowed, even if `allow` is non-empty.
        if isFileChooserOrDocumentPicker(el, texts: allTexts, containers: containers) {
            return true
        }

        // 2. Standard SafetyGate classification across all names, descriptions, identifiers, and containers.
        let step = Step(id: 0, action: .press, target: Target(ref: el.ref, role: el.role))
        let intent = SafetyGate.ActionIntent(
            step: step,
            app: app,
            targetNames: el.names,
            targetDescriptions: [el.identifier, el.help, el.visibleText, el.placeholder].compactMap { $0 },
            targetRole: el.role,
            targetContainers: containers
        )
        if let decision = safety.classify(intent), !decision.isLifted(by: allow) {
            return true
        }

        // 3. Save / Export controls (gated under `.overwrite`).
        if !allow.contains(.overwrite), matchesAny(texts: allTexts, phrases: savePhrases) {
            return true
        }

        // 4. Permission / Authorization controls (gated under `.system`).
        if !allow.contains(.system), matchesAny(texts: allTexts, phrases: permissionPhrases) {
            return true
        }

        // 5. Additional destructive / irreversible controls (gated under `.delete`).
        if !allow.contains(.delete), matchesAny(texts: allTexts, phrases: destructiveExtraPhrases) {
            return true
        }

        return false
    }

    private static func isFileChooserOrDocumentPicker(_ el: UIElement, texts: [String], containers: [String]) -> Bool {
        if containers.contains(where: { SafetyGate.isRecentDocumentsMenu($0) }) {
            return true
        }
        if let id = el.identifier?.lowercased() {
            let compact = id.filter { $0.isLetter || $0.isNumber }
            if fileChooserIdentifierHints.contains(where: { compact.contains($0) }) {
                return true
            }
        }
        if let sub = el.subrole?.lowercased(), sub.contains("open") || sub.contains("file") {
            return true
        }
        return matchesAny(texts: texts, phrases: fileChooserPhrases)
    }

    private static func collectTexts(of el: UIElement) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for raw in el.names + [el.identifier, el.help, el.visibleText, el.placeholder].compactMap({ $0 }) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                out.append(trimmed)
            }
        }
        return out
    }

    /// Tier-0 deterministic safe selector recovery (`< 0.1 ms`, zero model tokens, strict uniqueness invariant).
    /// Runs ONLY on candidates that already passed `filterSafeCandidates`. Resolves unambiguous compound-word,
    /// diacritic, and German/Nordic ASCII transliteration variants (e.g. `"Originalgroesse"` -> `"Originalgröße"`,
    /// `"Toggle Primary Sidebar"` -> `"Toggle Primary Side Bar"`), and strictly returns `nil` on any tie.
    public static func deterministicMatch(
        query: String,
        roleHint: String?,
        candidates: [HealCandidate]
    ) -> HealResult? {
        let qTokens = canonicalTokens(query)
        let qCompact = qTokens.joined()
        guard qCompact.count >= 3 else { return nil }

        let buttonFamily: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXMenuButton", "AXPopUpButton"]
        let pool: [HealCandidate]
        if let hint = roleHint, !hint.isEmpty {
            let exactRole = candidates.filter { $0.role == hint }
            if !exactRole.isEmpty {
                pool = exactRole
            } else if buttonFamily.contains(hint) {
                pool = candidates.filter { buttonFamily.contains($0.role) }
            } else {
                pool = candidates
            }
        } else {
            pool = candidates
        }
        guard !pool.isEmpty else { return nil }

        // Rule 1: Unique exact canonical compact match on label or identifier.
        let exactMatches = pool.filter { c in
            let labelCompact = canonicalTokens(c.label).joined()
            if labelCompact == qCompact { return true }
            if let id = c.identifier, !id.isEmpty, canonicalTokens(id).joined() == qCompact { return true }
            return false
        }
        if exactMatches.count == 1, let chosen = exactMatches.first {
            return HealResult(
                candidateIndex: chosen.index,
                originalQuery: query,
                resolvedRef: chosen.ref,
                resolvedLabel: chosen.label,
                confidence: 0.95,
                reason: "canonical-exact"
            )
        }
        if exactMatches.count > 1 { return nil }

        // Rule 2: Unique high-overlap token Jaccard match (>= 0.85 with >= 0.25 margin over runner-up).
        let qSet = Set(qTokens)
        guard !qSet.isEmpty else { return nil }
        var scored: [(HealCandidate, Double)] = []
        scored.reserveCapacity(pool.count)
        for c in pool {
            let cSet = Set(canonicalTokens(c.label))
            guard !cSet.isEmpty else { continue }
            let inter = qSet.intersection(cSet).count
            let union = qSet.union(cSet).count
            let jaccard = union > 0 ? Double(inter) / Double(union) : 0.0
            scored.append((c, jaccard))
        }
        scored.sort { $0.1 > $1.1 }
        if let best = scored.first, best.1 >= 0.85 {
            let second = scored.count > 1 ? scored[1].1 : 0.0
            if best.1 - second >= 0.25 {
                return HealResult(
                    candidateIndex: best.0.index,
                    originalQuery: query,
                    resolvedRef: best.0.ref,
                    resolvedLabel: best.0.label,
                    confidence: 0.88,
                    reason: "token-unique"
                )
            }
        }
        return nil
    }

    private static func canonicalTokens(_ raw: String) -> [String] {
        var s = raw.lowercased()
        let transliterations: [(String, String)] = [
            ("ä", "ae"), ("ö", "oe"), ("ü", "ue"), ("ß", "ss"),
            ("æ", "ae"), ("ø", "oe"), ("å", "aa"),
        ]
        for (from, to) in transliterations {
            s = s.replacingOccurrences(of: from, with: to)
        }
        s = s.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        var tokens: [String] = []
        var current = ""
        for ch in s {
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func matchesAny(texts: [String], phrases: [String]) -> Bool {
        for raw in texts {
            let norm = SafetyGate.normalized(SafetyGate.words(raw))
                .trimmingCharacters(in: CharacterSet(charactersIn: "….").union(.whitespacesAndNewlines))
            guard !norm.isEmpty else { continue }
            for phrase in phrases {
                let p = SafetyGate.normalized(phrase)
                if norm == p || SafetyGate.containsPhrase(norm, p) {
                    return true
                }
            }
        }
        return false
    }
}
