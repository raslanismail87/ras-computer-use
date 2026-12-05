import Foundation

/// Desktop operations whose effect is verified, so a goal never trusts a click alone.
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
        // AppKit tables/lists report selection through accessibility directly; non-AppKit toolkits (Qt, Electron,
        // Chromium, JVM) often omit AXSelected on item views, so check selection only among this list's own siblings.
        if app.toolkit == "appkit" {
            return .unreadable
        }
        // Rows to compare: the list's rows, or for a two-row list its two rows and the empty background below them.
        var siblings: [UIElement]
        var frames: [ScreenRect]
        var index: Int
        if let rows = RowHighlight.rows(of: row, in: snap), let i = rows.firstIndex(where: { $0.ref == row.ref }) {
            siblings = rows
            frames = rows.compactMap(\.frame)
            index = i
        } else if let short = RowHighlight.shortList(of: row, in: snap), let i = short.rows.firstIndex(where: { $0.ref == row.ref }) {
            siblings = short.rows
            frames = short.rows.compactMap(\.frame) + [short.background]
            index = i
        } else {
            return .unreadable
        }
        if siblings.contains(where: \.selected) {
            return .unreadable
        }
        let window = row.windowRef.flatMap { snap.window($0)?.windowId }
        for attempt in 0..<2 {
            let check = await RowHighlight.confirm(index, rows: frames, window: window, app: app, desktop: desktop, timeoutMs: timeoutMs)
            if ProcessInfo.processInfo.environment["RCU_DEBUG_ROWS"] != nil {
                Diagnostics.write("row \(row.title ?? row.ref) (\(index + 1) of \(frames.count)): \(check)\n")
            }
            switch check {
            case .confirmed: return .confirmed
            case .unreadable: return .unreadable
            case .notMoved:
                guard attempt == 0 else { break }
                // The click may have changed the list (rows renamed, removed, moved): a second click goes only to a row
                // that is still there.
                let fingerprint = Resolver.fingerprint(of: row, in: snap)
                guard let now = try? await desktop.snapshot(app, options: SnapshotOptions()), let center = row.frame?.center,
                      Resolver.find(fingerprint, in: now)?.frame?.contains(center) == true else {
                    return .unreadable
                }
                try await reclick()
            }
        }
        return .notSelected
    }
}
