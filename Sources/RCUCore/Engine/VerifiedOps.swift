import Foundation

/// Desktop operations whose effect is verified, shared by goals and painting so neither trusts a click alone.
public enum VerifiedOps {
    public enum RowSelection: Sendable, Equatable {
        /// The highlight moved onto the row.
        case confirmed
        /// The highlight stayed elsewhere even after one more click.
        case notSelected
        /// The list shows no readable highlight (or the element is no list row): selection cannot be confirmed by pixels.
        case unreadable
    }

    /// After a click on `row`, confirms through the row highlight that it became the selected row; `reclick` runs once
    /// when the highlight did not move (toolkits such as Qt report no selection through accessibility).
    public static func confirmRowSelected(_ row: UIElement, in snap: Snapshot, app: AppRef, desktop: DesktopIO, timeoutMs: Int = 700,
                                          reclick: () async throws -> Void) async throws -> RowSelection {
        // A toolkit that reports selection (AppKit tables, a spreadsheet's selected cell) needs no highlight check: that
        // is for views that report none (Qt item views).
        if app.toolkit == "appkit" || snap.elements.contains(where: { $0.selected && $0.role == row.role && $0.windowRef == row.windowRef }) {
            return .unreadable
        }
        // Rows to compare: the list's rows, or for a two-row list its two rows and the empty background below them.
        var frames: [ScreenRect]
        var index: Int
        if let rows = RowHighlight.rows(of: row, in: snap), let i = rows.firstIndex(where: { $0.ref == row.ref }) {
            frames = rows.compactMap(\.frame)
            index = i
        } else if let short = RowHighlight.shortList(of: row, in: snap), let i = short.rows.firstIndex(where: { $0.ref == row.ref }) {
            frames = short.rows.compactMap(\.frame) + [short.background]
            index = i
        } else {
            return .unreadable
        }
        let window = row.windowRef.flatMap { snap.window($0)?.windowId }
        for attempt in 0..<2 {
            let check = await RowHighlight.confirm(index, rows: frames, window: window, app: app, desktop: desktop, timeoutMs: timeoutMs)
            if ProcessInfo.processInfo.environment["RCU_DEBUG_ROWS"] != nil {
                FileHandle.standardError.write(Data("row \(row.title ?? row.ref) (\(index + 1) of \(frames.count)): \(check)\n".utf8))
            }
            switch check {
            case .confirmed: return .confirmed
            case .unreadable: return .unreadable
            case .notMoved: if attempt == 0 { try await reclick() }
            }
        }
        return .notSelected
    }

    /// The app's focused text editor when it shows exactly `text` (any text when nil), read from a fresh snapshot: the
    /// only state in which typing into an in-place editor is safe.
    public static func focusedEditor(app: AppRef, desktop: DesktopIO, showing text: String? = nil) async throws -> (Snapshot, UIElement)? {
        let snap = try await desktop.snapshot(app, options: SnapshotOptions(allWindows: false))
        guard let e = TaskEngine.focusedElement(snap), TaskEngine.isTextInput(e) else { return nil }
        if let text, Resolver.fold(e.value ?? "") != Resolver.fold(text) { return nil }
        return (snap, e)
    }
}
