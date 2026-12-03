import Foundation

/// Where a paragraph's lines are drawn inside their text column, as evidence of its alignment when an app does not report
/// it: a centred line has equal room on both sides, a left-aligned one starts at the paragraph's left edge with room on
/// the right, and so on. Only lines that settle it decide; anything else reads as unknown.
public enum TextLayout {
    /// The alignment `lines` (one paragraph, in order) show inside `column`, or nil when they do not settle it.
    public static func alignment(lines: [ScreenRect], column: ScreenRect) -> TextStyle.Alignment? {
        let width = column.width
        let tol = max(2, width * 0.01), room = max(12, width * 0.05)
        guard !lines.isEmpty, width >= 2 * room else { return nil }
        enum Kind { case full, centred, left, right }
        var kinds: [Kind] = [], gaps: [(left: Double, right: Double)] = []
        for r in lines {
            let left = r.x - column.x, right = column.x + width - (r.x + r.width)
            guard r.width > 0, r.height > 0, left >= -tol, right >= -tol else { return nil }
            gaps.append((left, right))
            if left + right < room { kinds.append(.full) }
            else if abs(left - right) <= tol { kinds.append(.centred) }
            else if left <= right - room { kinds.append(.left) }
            else if right <= left - room { kinds.append(.right) }
            else { return nil }
        }
        let open = kinds.indices.filter { kinds[$0] != .full }
        guard !open.isEmpty else { return nil }
        // A justified paragraph fills every line but its last to the same edges (the column's, or an inset's equal on both
        // sides); a ragged one ends its lines short of the right edge, each by its own amount.
        if lines.count >= 2, kinds.last == .left, kinds.dropLast().allSatisfy({ $0 == .full }) {
            let body = gaps.dropLast()
            if body.allSatisfy({ $0.right <= 1 || abs($0.right - $0.left) <= 1 }) { return .justified }
            if body.count == 1, body.allSatisfy({ $0.right <= tol }) { return nil }
        }
        if open.allSatisfy({ kinds[$0] == .centred }) { return .center }
        // Several lines on one edge show it whatever the indent; a single line only at the column's edge (a centred line
        // between unequal indents also sits nearer one side).
        func onEdge(_ edges: [Double]) -> Bool {
            (edges.max() ?? 0) - (edges.min() ?? 0) <= tol && (lines.count >= 2 || (edges.first ?? .infinity) <= room)
        }
        if open.allSatisfy({ kinds[$0] == .left }), onEdge(gaps.map(\.left)) { return .left }
        if open.allSatisfy({ kinds[$0] == .right }), onEdge(gaps.map(\.right)) { return .right }
        return nil
    }
}
