import Foundation

/// Agent S3-inspired compact `action -> verified effect` narrative builder for host LLM self-correction
/// and structured trajectory logs. Foundation-only and deterministic.
public enum BehaviorNarrative: Sendable {
    private static let maxSegmentLength = 72

    /// Distills step records, an optional visual diff summary, and a terminal outcome into a crisp
    /// 1–5 line timeline: e.g.
    /// `1. click e12 "Fill" -> focus=Fill | 2. draw canvas (14 strokes) -> changed=8.2% | outcome=succeeded`
    public static func distill(steps: [StepRecord], visualDiff: VisualDiffSummary? = nil,
                               outcome: String, maxLines: Int = 5) -> String {
        let clampedLines = max(1, min(5, maxLines))
        let cleanOutcome = compactOutcome(outcome)

        guard !steps.isEmpty else {
            if let diff = visualDiff {
                return "\(formatDiff(diff)) | outcome=\(cleanOutcome)"
            }
            return "outcome=\(cleanOutcome)"
        }

        // Attach visual diff to the last drawing/visual step if present, otherwise emit as trailing token.
        let diffStepIndex: Int? = visualDiff != nil ? (
            steps.lastIndex(where: { isVisualStep($0.description) }) ?? (steps.count - 1)
        ) : nil

        var items: [String] = []
        items.reserveCapacity(steps.count)
        for (idx, step) in steps.enumerated() {
            let action = compactAction(step.description, strokeCount: step.strokeCount)
            var effect = compactEffect(step.outcome)
            if let diff = visualDiff, diffStepIndex == idx {
                let diffText = formatDiff(diff)
                effect = effect == "ok" ? diffText : "\(effect), \(diffText)"
            }
            items.append("\(step.id). \(action) -> \(effect)")
        }

        // If the full narrative fits cleanly on 1 line (short runs), keep it single-line.
        let singleLine = (items + ["outcome=\(cleanOutcome)"]).joined(separator: " | ")
        if items.count <= 3 && singleLine.count <= 160 {
            return singleLine
        }

        // Otherwise group into at most `clampedLines` crisp lines, preserving first, failures, last, and outcome.
        let selected: [String]
        let maxEntries = clampedLines * 2
        if items.count <= maxEntries {
            selected = items
        } else {
            var keptIndices: [Int] = [0]
            for (idx, step) in steps.enumerated() where idx > 0 && idx < steps.count - 1 {
                let low = step.outcome.lowercased()
                if low.hasPrefix("failed") || low.hasPrefix("error") || low.hasPrefix("gated") || low.hasPrefix("cancelled") {
                    keptIndices.append(idx)
                }
            }
            let lastIdx = steps.count - 1
            if !keptIndices.contains(lastIdx) { keptIndices.append(lastIdx) }
            keptIndices.sort()
            if keptIndices.count > maxEntries {
                keptIndices = [keptIndices.first!] + Array(keptIndices.suffix(maxEntries - 1))
            }
            var built: [String] = []
            var prev = -1
            for idx in keptIndices {
                if prev >= 0 && idx - prev > 1 {
                    built.append("…(+\(idx - prev - 1) steps)")
                }
                built.append(items[idx])
                prev = idx
            }
            selected = built
        }

        var lines: [String] = []
        var current = ""
        for entry in selected {
            if current.isEmpty {
                current = entry
            } else if current.count + entry.count + 3 <= 120 && lines.count < clampedLines - 1 {
                current += " | " + entry
            } else if lines.count < clampedLines - 1 {
                lines.append(current)
                current = entry
            } else {
                current += " | " + entry
            }
        }
        let outcomeToken = "outcome=\(cleanOutcome)"
        if current.isEmpty {
            lines.append(outcomeToken)
        } else if current.count + outcomeToken.count + 3 <= 140 || lines.count >= clampedLines - 1 {
            lines.append(current + " | " + outcomeToken)
        } else {
            lines.append(current)
            lines.append(outcomeToken)
        }
        return lines.prefix(clampedLines).joined(separator: "\n")
    }

    private static func isVisualStep(_ description: String) -> Bool {
        let lower = description.trimmingCharacters(in: .whitespaces).lowercased()
        return lower.hasPrefix("draw ") || lower.hasPrefix("drag ") || lower.hasPrefix("click canvas") || lower.hasPrefix("click r")
    }

    private static func formatDiff(_ diff: VisualDiffSummary) -> String {
        guard diff.measured else { return "change unmeasured" }
        let pct = String(format: "%.1f%%", diff.changedFraction * 100.0)
        if diff.meanDeltaE >= 0.5 {
            return String(format: "changed=%@ (dE=%.1f)", pct, diff.meanDeltaE)
        }
        return "changed=\(pct)"
    }

    private static func compactAction(_ raw: String, strokeCount recordedCount: Int? = nil) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Collapse long draw stroke payloads into `draw <target> (N strokes)`.
        if singleLine.lowercased().hasPrefix("draw ") {
            let resolvedCount = (recordedCount.flatMap { $0 > 0 ? $0 : nil }) ?? countDrawStrokes(singleLine)
            if let strokeCount = resolvedCount, strokeCount > 0 {
                let parts = singleLine.split(separator: " ", maxSplits: 2)
                let target = parts.count >= 2 ? String(parts[1]) : "canvas"
                return "draw \(target) (\(strokeCount) stroke\(strokeCount == 1 ? "" : "s"))"
            }
        }
        return clip(singleLine, maxSegmentLength)
    }

    private static func countDrawStrokes(_ s: String) -> Int? {
        // Count SVG `M` move commands or `;`-separated polylines inside quoted draw data.
        // Never fabricate a count from a truncated `PlanDSL.brief` description when `StepRecord.strokeCount` is absent.
        if s.contains("…") { return nil }
        guard let firstQuote = s.firstIndex(of: "\""),
              let lastQuote = s.lastIndex(of: "\""),
              firstQuote < lastQuote else { return nil }
        let payload = s[s.index(after: firstQuote)..<lastQuote]
        guard payload.count > 24 else { return nil }
        let semicolonCount = payload.split(separator: ";").count
        if semicolonCount > 1 { return semicolonCount }
        let mCount = payload.filter { $0 == "M" || $0 == "m" }.count
        return max(1, mCount)
    }

    private static func compactEffect(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ok" }
        let lower = trimmed.lowercased()
        if lower == "ok" || lower == "succeeded" || lower == "done" { return "ok" }
        if lower.hasPrefix("ok ("), trimmed.hasSuffix(")") {
            let inner = String(trimmed.dropFirst(4).dropLast()).trimmingCharacters(in: .whitespaces)
            if inner.lowercased().hasPrefix("focused ") {
                let target = String(inner.dropFirst(8)).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                return "focus=\(clip(target, 32))"
            }
            return clip(inner, 48)
        }
        if lower.hasPrefix("focused ") {
            let target = String(trimmed.dropFirst(8)).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            return "focus=\(clip(target, 32))"
        }
        return clip(trimmed, 56)
    }

    private static func compactOutcome(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "unknown" : clip(trimmed, 48)
    }

    private static func clip(_ s: String, _ limit: Int) -> String {
        guard s.count > limit else { return s }
        return String(s.prefix(max(1, limit - 1))) + "…"
    }
}
