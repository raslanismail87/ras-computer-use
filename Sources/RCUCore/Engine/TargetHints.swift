import Foundation

/// Actionable nearest-match diagnostics appended when a target, OCR query or focus step misses,
/// so the host or planner can recover on the next turn without an extra discovery round-trip.
public enum TargetHints {
    public static let elementLimit = 5
    public static let ocrLimit = 6

    /// Up to `limit` unblocked elements in `snap` closest to `target` by role, fuzzy label words, or identifier words.
    public static func nearestElements(for target: Target, in snap: Snapshot, limit: Int = elementLimit) -> String? {
        guard !snap.elements.isEmpty else { return nil }
        let dialog = Resolver.blockingDialog(snap)
        let blocked = Resolver.blockedBySheet(snap)
        let focusedWindow = snap.windows.first(where: \.isFocused)?.ref
        let wantedRole = target.role.map { String($0.split(separator: "/", maxSplits: 1)[0]) }
        let labelAlts = (target.label ?? target.text ?? target.identifier ?? "")
            .split(separator: "|")
            .map { Resolver.fold(String($0)) }
            .filter { !$0.isEmpty }
        let wantedWords = Array(Set(labelAlts.flatMap(MenuHints.words)))

        let windowRefs: Set<String>? = target.window.map(Resolver.matchers.matcher).map { matcher in
            Set(snap.windows.filter { matcher.score([$0.title]) != nil }.map(\.ref))
        }

        var scored: [(el: UIElement, score: Double, order: Int)] = []
        for (order, el) in snap.elements.enumerated() {
            if let windowRefs, !windowRefs.isEmpty, let w = el.windowRef, !windowRefs.contains(w) { continue }
            if let dialog, let w = el.windowRef, w != dialog,
               !Resolver.insideSheetShownAs(dialog, el, in: snap), !Resolver.isSheetShownAs(dialog, el, in: snap) { continue }
            if blocked.contains(el.ref) { continue }

            var score = 0.0
            if let wantedRole {
                let r = Resolver.roleScore(wanted: wantedRole, actual: el.role)
                if r > 0 { score += r } else if wantedWords.isEmpty { continue }
            }

            let rawNames = el.names + (el.identifier.flatMap(Resolver.identifierWords).map { [$0] } ?? [])
            let foldedNames = rawNames.map(Resolver.fold).filter { !$0.isEmpty }
            if !wantedWords.isEmpty || !labelAlts.isEmpty {
                var textScore = 0.0
                for alt in labelAlts {
                    for name in foldedNames {
                        if name == alt { textScore = max(textScore, 5.0) }
                        else if name.contains(alt) || alt.contains(name) { textScore = max(textScore, 3.0) }
                    }
                }
                let elWords = foldedNames.flatMap(MenuHints.words)
                if !wantedWords.isEmpty && !elWords.isEmpty {
                    let hits = wantedWords.reduce(0) { sum, w in
                        sum + (elWords.contains { MenuHints.agree($0, w) } ? 1 : 0)
                    }
                    textScore = max(textScore, Double(hits) * 2.0)
                }
                if textScore == 0 && wantedRole == nil { continue }
                score += textScore
            } else if !el.isInteractive && el.label == nil {
                continue
            }

            if el.windowRef == focusedWindow { score += 0.5 }
            if el.isInteractive { score += 0.4 }
            if el.enabled { score += 0.3 }
            guard score > 0.8 else { continue }
            scored.append((el, score, order))
        }
        guard !scored.isEmpty else { return nil }
        let top = scored.sorted { a, b in a.score != b.score ? a.score > b.score : a.order < b.order }.prefix(limit)
        return ". Closest controls: " + top.map { Resolver.summary($0.el, in: snap) }.joined(separator: ", ")
    }

    /// Up to `limit` OCR text boxes closest to `pattern`, reusing already-computed `boxes` (zero extra OCR calls),
    /// formatted with normalized window coordinates `w1@(x,y)` when a window frame is available.
    public static func nearestOCR(for pattern: String, in boxes: [TextBox], window: WindowInfo?, limit: Int = ocrLimit) -> String? {
        let nonempty = boxes.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonempty.isEmpty else { return nil }
        let alts = pattern.split(separator: "|").map { Resolver.drawn(String($0)) }.filter { !$0.isEmpty }
        let wantedWords = Array(Set(alts.flatMap(MenuHints.words)))

        var scored: [(box: TextBox, score: Double, order: Int)] = []
        for (order, box) in nonempty.enumerated() {
            let shown = Resolver.drawn(box.text)
            var score = 0.0
            for alt in alts where !alt.isEmpty {
                if shown.contains(alt) || alt.contains(shown) { score = max(score, 4.0) }
            }
            if !wantedWords.isEmpty {
                let words = MenuHints.words(shown)
                let hits = wantedWords.reduce(0) { sum, w in
                    sum + (words.contains { MenuHints.agree($0, w) } ? 1 : 0)
                }
                score = max(score, Double(hits) * 2.0)
            }
            scored.append((box, score, order))
        }
        let matched = scored.filter { $0.score > 0 }
            .sorted { a, b in a.score != b.score ? a.score > b.score : a.order < b.order }
        let chosen: [TextBox]
        if !matched.isEmpty {
            chosen = Array(matched.prefix(limit).map(\.box))
        } else {
            chosen = Array(nonempty.sorted { ($0.frame.width * $0.frame.height) > ($1.frame.width * $1.frame.height) }.prefix(limit))
        }
        let wf = window?.frame
        let wRef = window?.ref ?? "w1"
        let items = chosen.map { box -> String in
            let text = box.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let wf, wf.width > 1, wf.height > 1 {
                let nx = min(1, max(0, (box.frame.center.x - wf.x) / wf.width))
                let ny = min(1, max(0, (box.frame.center.y - wf.y) / wf.height))
                let sx = String(format: "%.2f", nx)
                let sy = String(format: "%.2f", ny)
                return "\"\(text)\" \(wRef)@(\(sx),\(sy))"
            }
            return "\"\(text)\" at (\(Int(box.frame.center.x.rounded())),\(Int(box.frame.center.y.rounded())))"
        }
        return ". Visible OCR text: " + items.joined(separator: ", ")
    }

    /// Diagnostic showing what actually holds keyboard focus and which text fields exist in the focused window.
    public static func focusHint(for target: Target, in snap: Snapshot) -> String? {
        var parts: [String] = []
        if let focused = TaskEngine.focusedElement(snap) {
            parts.append("currently focused: \(Resolver.summary(focused, in: snap))")
        } else {
            parts.append("no element currently reports keyboard focus")
        }
        let focusedWin = snap.windows.first(where: \.isFocused)?.ref
        let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
        let fields = snap.elements.filter {
            textRoles.contains($0.role) && $0.enabled && (focusedWin == nil || $0.windowRef == focusedWin)
        }.prefix(3)
        if !fields.isEmpty {
            parts.append("editable fields: " + fields.map { Resolver.summary($0, in: snap) }.joined(separator: ", "))
        }
        return parts.isEmpty ? nil : " (" + parts.joined(separator: "; ") + ")"
    }
}
