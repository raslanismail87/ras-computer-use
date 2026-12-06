import Foundation

/// Behaviour shared by every macOS app's native dialogs (not app-specific): typing a full path into a save panel's
/// name field must go through the Go-to-folder sheet, otherwise the panel saves a file literally named "/a/b/c".
enum SystemDialogs {
    static let savePanelIdentifiers: Set<String> = ["save-panel", "open-panel", "NSSavePanel", "NSOpenPanel"]
    static let saveOnlyPanelIdentifiers: Set<String> = ["save-panel", "NSSavePanel"]
    private static let nonNameFieldIdentifiers: Set<String> = ["PathTextField", "TagField"]

    /// A text field inside a native save panel (the panel may be listed as its own window or as a sheet element).
    /// Excludes search fields, Go-to-folder (`PathTextField`), tag fields, and Open-panel fields.
    static func isSavePanelField(_ el: UIElement?, in snap: Snapshot) -> Bool {
        guard let el, ["AXTextField", "AXComboBox"].contains(el.role), let f = el.frame else { return false }
        if el.subrole == "AXSearchField" || isGoToField(el) { return false }
        if let id = el.identifier, nonNameFieldIdentifiers.contains(id) { return false }
        // AppKit's own identifier for the panel's name field (Qt and other toolkits show the same native panel).
        if el.identifier == "saveAsNameTextField" { return true }
        if snap.elements.contains(where: { panel in
            guard let id = panel.identifier, saveOnlyPanelIdentifiers.contains(id), let pf = panel.frame else { return false }
            return pf.contains(f.center)
        }) {
            return true
        }
        // Native/XPC save dialogs (e.g. AWT/JBR Save-As sheets) that expose AppKit panel structure (`where popup` or
        // `OKButton` + `CancelButton` inside a Save/Export dialog) without tagging the filename field as `saveAsNameTextField`.
        if let wRef = el.windowRef, openPanelWindow(in: snap) != wRef {
            let siblings = snap.elements.filter { $0.windowRef == wRef }
            let siblingIds = Set(siblings.compactMap(\.identifier))
            let hasNativeSaveMarkers = siblingIds.contains("OKButton") && siblingIds.contains("CancelButton")
                && siblingIds.contains("where popup")
            if hasNativeSaveMarkers {
                let nameCandidates = siblings.filter {
                    ["AXTextField", "AXComboBox"].contains($0.role)
                        && $0.subrole != "AXSearchField"
                        && !isGoToField($0)
                        && !($0.identifier.map(nonNameFieldIdentifiers.contains) ?? false)
                }
                if nameCandidates.count == 1 && nameCandidates[0].ref == el.ref { return true }
                if el.focused && nameCandidates.contains(where: { $0.ref == el.ref }) { return true }
            }
        }
        return false
    }

    /// The window of a native open panel: AppKit's OK and Cancel buttons and location controls, but no name field.
    static func openPanelWindow(in snap: Snapshot) -> String? {
        for w in snap.windows {
            let ids = Set(snap.elements.filter { $0.windowRef == w.ref }.compactMap(\.identifier))
            if ids.contains("OKButton"), ids.contains("CancelButton"), ids.contains("where popup") || ids.contains("ListView"),
               !ids.contains("saveAsNameTextField") { return w.ref }
        }
        return nil
    }

    /// The default button of a native save or open panel (AppKit names it `OKButton` whatever its label: Save, Export,
    /// Open, Sichern, Exportieren), preferring the copy in the focused window.
    static func panelConfirmButton(in snap: Snapshot) -> UIElement? {
        guard snap.elements.contains(where: { $0.identifier == "saveAsNameTextField" }) || openPanelWindow(in: snap) != nil else { return nil }
        let focused = snap.windows.first(where: \.isFocused)?.ref
        let buttons = snap.elements.filter { $0.identifier == "OKButton" && $0.role == "AXButton" && $0.enabled }
        return buttons.first { $0.windowRef == focused } ?? buttons.first
    }

    /// AppKit's identifier for the text field of a panel's Go-to-folder sheet.
    static let goToFieldIdentifier = "PathTextField"

    /// The button that answers a save panel's question whether to replace an existing file: one named by a word for
    /// replacing and nothing else, in front of the panel that is still open. Nil when no such question is asked.
    static func replaceButton(in snap: Snapshot) -> UIElement? {
        guard snap.elements.contains(where: { $0.identifier == "saveAsNameTextField" || $0.identifier.map(savePanelIdentifiers.contains) == true }) else { return nil }
        return snap.elements.first { el in
            el.role == "AXButton" && el.enabled && el.names.contains { SafetyGate.replaceWords.contains(Resolver.fold($0)) }
        }
    }

    static func isGoToField(_ el: UIElement?) -> Bool { el?.role == "AXTextField" && el?.identifier == goToFieldIdentifier }

    static func isPath(_ text: String) -> Bool {
        text.hasPrefix("/") || text.hasPrefix("~/")
    }

    /// A panel takes keyboard input in the app's focused window, so watching it reads that window alone.
    static let panelOnly = SnapshotOptions(allWindows: false)
    /// Tight polling interval (ms) for lightweight direct AX probes during native panel transitions.
    static let transitionPollMs = 20.0
    /// Polling interval (ms) for panel snapshot waits during native Open/Save/Go-to-folder transitions.
    static let transitionSnapshotPollMs = 40.0

    /// Per-run memory of the last folder navigated in a save panel, keyed by `(runId, runStartNs, pid)` so redundant
    /// `Cmd+Shift+G` sheets are skipped when saving multiple files to the same folder in one run (never across runs).
    private final class FolderMemory: @unchecked Sendable {
        struct Key: Hashable {
            let runId: ObjectIdentifier
            let runStartNs: UInt64
            let pid: Int32
        }
        private let lock = NSLock()
        private var entries: [Key: (folder: String, at: Date)] = [:]

        func get(run: TaskEngine.Run, pid: Int32) -> String? {
            let key = Key(runId: ObjectIdentifier(run), runStartNs: run.start.uptimeNanoseconds, pid: pid)
            return lock.withLock { entries[key]?.folder }
        }

        func set(_ folder: String, run: TaskEngine.Run, pid: Int32) {
            let key = Key(runId: ObjectIdentifier(run), runStartNs: run.start.uptimeNanoseconds, pid: pid)
            lock.withLock {
                entries[key] = (folder, Date())
                if entries.count > 32, let oldest = entries.min(by: { $0.value.at < $1.value.at })?.key {
                    entries.removeValue(forKey: oldest)
                }
            }
        }
    }

    private static let folderMemory = FolderMemory()

    static func lastNavigatedFolder(for run: TaskEngine.Run, pid: Int32) -> String? {
        folderMemory.get(run: run, pid: pid)
    }

    static func recordNavigatedFolder(_ folder: String, for run: TaskEngine.Run, pid: Int32) {
        let standardized = ((folder as NSString).expandingTildeInPath as NSString).standardizingPath
        folderMemory.set(standardized, run: run, pid: pid)
    }

    /// True when the save panel is already showing `folder` (navigated earlier in this exact run for `pid`),
    /// `saveAsNameTextField` is present, no Go-to-folder sheet is open, and the live `where popup` matches
    /// `folder`'s last path component.
    static func canSkipGoTo(folder: String, in snap: Snapshot, run: TaskEngine.Run, pid: Int32) -> Bool {
        let standardized = ((folder as NSString).expandingTildeInPath as NSString).standardizingPath
        guard lastNavigatedFolder(for: run, pid: pid) == standardized else { return false }
        guard !snap.elements.contains(where: isGoToField) else { return false }
        guard let nameEl = snap.elements.first(where: { $0.identifier == "saveAsNameTextField" }) else { return false }
        let expectedLeaf = Resolver.fold((standardized as NSString).lastPathComponent)
        guard !expectedLeaf.isEmpty else { return false }
        let wherePopup = snap.elements.first { el in
            el.identifier == "where popup" && (nameEl.windowRef == nil || el.windowRef == nameEl.windowRef)
        } ?? snap.elements.first { $0.identifier == "where popup" }
        guard let wherePopup else { return false }
        let shown = (wherePopup.value ?? wherePopup.title ?? wherePopup.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !shown.isEmpty else { return false }
        return Resolver.fold(shown) == expectedLeaf
    }

    /// The run's snapshot while nothing has acted since it was taken, else a new one of every window. It tells which
    /// field the step named and what the other windows show; where the panel's fields are now is read again.
    static func current(_ run: TaskEngine.Run, desktop: DesktopIO) async throws -> Snapshot {
        if !run.stale, let s = run.snapshot { return s }
        return try await desktop.snapshot(run.app, options: SnapshotOptions())
    }

    /// Navigates the panel to the folder of `path` and puts the file name into `field`.
    static func enterPath(_ path: String, field: ResolvedTarget, engine: TaskEngine, run: TaskEngine.Run, transientPid: Int32? = nil) async throws -> DeliveryMode {
        let expanded = (path as NSString).expandingTildeInPath
        let folder = ((expanded as NSString).deletingLastPathComponent as NSString).standardizingPath
        let name = (expanded as NSString).lastPathComponent
        let desktop = engine.desktop, waits = engine.waits
        let app = run.app
        let before = try await current(run, desktop: desktop)
        let fp = field.element.map { Resolver.fingerprint(of: $0, in: before) }
        let after: Snapshot
        if canSkipGoTo(folder: folder, in: before, run: run, pid: app.pid) {
            after = before
        } else {
            let observedPid = transientPid ?? (before.app.pid != app.pid ? before.app.pid : app.pid)
            await desktop.observeTransientPID(observedPid)
            do {
                let (sheetField, sheetSnap) = try await openGoToSheet(waits: waits, app: app, before: before)
                after = try await submitGoTo(folder, field: sheetField, snap: sheetSnap, waits: waits, app: app)
                await desktop.unobserveTransientPID(observedPid)
            } catch {
                await desktop.unobserveTransientPID(observedPid)
                throw error
            }
            recordNavigatedFolder(folder, for: run, pid: app.pid)
        }
        func nameField(_ s: Snapshot) -> UIElement? {
            s.elements.first { $0.identifier == "saveAsNameTextField" }
                ?? fp.flatMap { Resolver.find($0, in: s) }
                ?? s.elements.first { isSavePanelField($0, in: s) }
        }
        // Put the file name into the (re-resolved) name field.
        guard let found = nameField(after) else { throw DesktopError.failed("save panel name field not found after navigating") }
        var nameHandle = ElementHandle(snapshotId: after.id, ref: found.ref)
        // A format pop-up left on another type writes "x.txt" as "x.txt.rtf". The panel (another process) takes a new
        // format a moment after the pop-up shows it, and shows it by rewriting the name's extension: the name goes in
        // with the old extension, and the new one appearing proves the format took before anything saves.
        if let change = formatChange(for: name, in: after, panel: found.windowRef) {
            let ext = (name as NSString).pathExtension.lowercased()
            if let old = change.shown {
                _ = try await desktop.perform(.setValue(nameHandle, (name as NSString).deletingPathExtension + "." + old), on: app, preference: .backgroundFirst)
            }
            let o = try await desktop.perform(.setValue(ElementHandle(snapshotId: after.id, ref: change.popup.ref), change.pattern), on: app, preference: .backgroundFirst)
            guard o.honored == true else { throw DesktopError.failed("the save panel's format pop-up offers no \(change.pattern) format") }
            if change.shown != nil {
                // The field is named by the snapshot that last showed it: the desktop keeps only its latest snapshots
                // readable, and an earlier one may be gone by the time the extension has changed.
                let rewritten = try await waits.until(app, timeoutMs: 2000, options: panelOnly, pollMs: transitionSnapshotPollMs) { s in
                    s.elements.first { isSavePanelField($0, in: s) }.flatMap { ($0.value ?? "").lowercased().hasSuffix("." + ext) ? $0 : nil }
                }
                if let (f, s) = rewritten {
                    nameHandle = ElementHandle(snapshotId: s.id, ref: f.ref)
                } else {
                    let s = try await desktop.snapshot(app, options: SnapshotOptions())
                    if let f = nameField(s) { nameHandle = ElementHandle(snapshotId: s.id, ref: f.ref) }
                }
            }
        }
        let o = try await desktop.perform(.setValue(nameHandle, name), on: app, preference: .backgroundFirst)
        if o.honored != true {
            // Replacing by keyboard selects all and types: only into the verified focused name field.
            guard try await desktop.perform(.focus(nameHandle), on: app, preference: .foreground).honored == true else {
                throw DesktopError.failed("the save panel's name field did not take keyboard focus, so nothing was typed")
            }
            _ = try await desktop.perform(.key(KeyCombo(key: "a", modifiers: [.command])), on: app, preference: .foreground)
            _ = try await desktop.perform(.type(name), on: app, preference: .foreground)
        }
        run.stale = true
        return .foreground
    }

    /// The panel's file-format pop-up and the pattern of the format `name` needs, when the pop-up lists file patterns and
    /// shows another one (Qt apps: "PNG-Bild ( *.png )").
    static func formatChange(for name: String, in s: Snapshot, panel: String?) -> (popup: UIElement, pattern: String, shown: String?)? {
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, let popup = s.elements.first(where: {
            $0.role == "AXPopUpButton" && (panel == nil || $0.windowRef == panel) && $0.identifier != "where popup" && ($0.value ?? "").contains("*.")
        }) else { return nil }
        let shown = (popup.value ?? "").lowercased()
        if shown.range(of: #"\*\.\#(NSRegularExpression.escapedPattern(for: ext))\b"#, options: .regularExpression) != nil { return nil }
        // The extension the shown format writes, when it lists exactly one.
        let patterns = shown.components(separatedBy: "*.").dropFirst().map { String($0.prefix { $0.isLetter || $0.isNumber }) }
        return (popup, "*.\(ext)", patterns.count == 1 ? patterns[0] : nil)
    }

    /// Opens the file at `path` from an open panel: the Go-to-folder sheet takes the full path (selecting the file),
    /// then the panel's Open button opens it.
    static func openPath(_ path: String, engine: TaskEngine, run: TaskEngine.Run, transientPid: Int32? = nil) async throws -> DeliveryMode {
        let desktop = engine.desktop, waits = engine.waits, app = run.app
        let before = try await current(run, desktop: desktop)
        let observedPid = transientPid ?? (before.app.pid != app.pid ? before.app.pid : app.pid)
        await desktop.observeTransientPID(observedPid)
        let after: Snapshot
        do {
            let (field, snap) = try await openGoToSheet(waits: waits, app: app, before: before)
            after = try await submitGoTo((path as NSString).expandingTildeInPath, field: field, snap: snap, waits: waits, app: app)
            await desktop.unobserveTransientPID(observedPid)
        } catch {
            await desktop.unobserveTransientPID(observedPid)
            throw error
        }
        if let ok = after.elements.first(where: { $0.identifier == "OKButton" && $0.enabled }) {
            _ = try await desktop.perform(.press(ElementHandle(snapshotId: after.id, ref: ok.ref)), on: app, preference: .backgroundFirst)
            // The panel closes once the app has taken the file; until then, input meant for the document would reach it.
            _ = try await waits.until(app, timeoutMs: 3000, pollMs: transitionSnapshotPollMs) { openPanelWindow(in: $0) == nil ? true : nil }
        }
        run.stale = true
        return .foreground
    }

    /// Opens the panel's Go-to-folder sheet and returns its text field: one that was not there before the key press.
    /// What was there is read from the focused window right before the key, because a panel that is still laying
    /// itself out has moved its fields since any earlier snapshot. `before`, an earlier snapshot of every window, only
    /// adds the other windows' fields for the last look at all of them. A field that moves while the sheet opens is
    /// known by its identifier, and the panel's own name field is never the sheet's: the folder path typed into it,
    /// followed by Return, would save a file of that name.
    static func openGoToSheet(waits: WaitHub, app: AppRef, before: Snapshot) async throws -> (UIElement, Snapshot) {
        let desktop = waits.desktop
        let panel = try await desktop.snapshot(app, options: panelOnly)
        // The sheet may be open already (the caller opened it): its field is the one to fill, and the key that opens
        // it would do nothing to find.
        if let open = panel.elements.first(where: isGoToField) { return (open, panel) }
        // Raise the save/open panel window and focus its name field before sending Cmd+Shift+G so the shortcut cannot
        // leak to a background document window (e.g. a Qt main window) when a standalone panel isn't key yet.
        let panelNameField: (element: UIElement, snapshotId: UInt64)? =
            panel.elements.first(where: { $0.identifier == "saveAsNameTextField" }).map { ($0, panel.id) }
            ?? before.elements.first(where: { $0.identifier == "saveAsNameTextField" }).map { ($0, before.id) }
            ?? panel.elements.first(where: { isSavePanelField($0, in: panel) }).map { ($0, panel.id) }
            ?? before.elements.first(where: { isSavePanelField($0, in: before) }).map { ($0, before.id) }
        let panelWindow: (ref: String, snapshotId: UInt64, isFocused: Bool)? = {
            if let nf = panelNameField, let wRef = nf.element.windowRef {
                let win = (nf.snapshotId == panel.id ? panel.window(wRef) : before.window(wRef))
                    ?? panel.window(wRef) ?? before.window(wRef)
                return (wRef, nf.snapshotId, win?.isFocused == true)
            }
            if let wRef = openPanelWindow(in: panel) {
                return (wRef, panel.id, panel.window(wRef)?.isFocused == true)
            }
            if let wRef = openPanelWindow(in: before) {
                return (wRef, before.id, before.window(wRef)?.isFocused == true)
            }
            if let wRef = panel.elements.first(where: { $0.identifier.map(savePanelIdentifiers.contains) == true })?.windowRef {
                return (wRef, panel.id, panel.window(wRef)?.isFocused == true)
            }
            if let wRef = before.elements.first(where: { $0.identifier.map(savePanelIdentifiers.contains) == true })?.windowRef {
                return (wRef, before.id, before.window(wRef)?.isFocused == true)
            }
            return nil
        }()
        // `.focus` on `saveAsNameTextField` already raises and makes its window key/main in `MacDesktop`; also emit an
        // explicit `.raise` whenever the panel window is not yet reported as focused or has no name field (Open panel).
        if let pw = panelWindow, !pw.isFocused || panelNameField == nil {
            _ = try? await desktop.perform(.raise(ElementHandle(snapshotId: pw.snapshotId, ref: pw.ref)), on: app, preference: .foreground)
        }
        if let nf = panelNameField {
            _ = try? await desktop.perform(.focus(ElementHandle(snapshotId: nf.snapshotId, ref: nf.element.ref)), on: app, preference: .foreground)
        }
        let known = (before.elements + panel.elements).filter { $0.role == "AXTextField" }
        let frames = Set(known.compactMap(\.frame))
        // AppKit numbers the views of each nib ("_NS:8"), so a sheet's field can carry the number of a field of the
        // panel; only an identifier a developer chose tells two fields apart.
        let identifiers = Set(known.compactMap(\.identifier).filter { !$0.hasPrefix("_NS:") })
        func sheetField(_ s: Snapshot) -> UIElement? {
            s.elements.first { e in
                guard e.role == "AXTextField", e.subrole != "AXSearchField", let frame = e.frame, !frames.contains(frame) else { return false }
                return e.identifier.map { $0 != "saveAsNameTextField" && !identifiers.contains($0) } ?? true
            }
        }
        _ = try await desktop.perform(.key(KeyCombo(key: "g", modifiers: [.command, .shift])), on: app, preference: .foreground)
        if let found = try await waits.until(app, timeoutMs: 2000, options: panelOnly, pollMs: transitionSnapshotPollMs, sheetField) { return found }
        // The panel may be a window accessibility does not report as focused: one look at every window before giving up.
        let all = try await desktop.snapshot(app, options: SnapshotOptions())
        if let field = sheetField(all) { return (field, all) }
        throw DesktopError.failed("the Go-to-folder sheet did not open")
    }

    /// How long the Go-to-folder sheet may take to close once its path was confirmed.
    static let sheetCloseMs = 2500.0

    /// Puts `text` into the sheet's field, confirms it and waits until the sheet has closed, returning a snapshot of
    /// every window taken once it was gone. A sheet that stays open did not take the path (a folder that does not
    /// exist): that is an error, because the panel would otherwise save into whatever folder it was showing.
    static func submitGoTo(_ text: String, field: UIElement, snap: Snapshot, waits: WaitHub, app: AppRef) async throws -> Snapshot {
        let desktop = waits.desktop
        let handle = ElementHandle(snapshotId: snap.id, ref: field.ref)
        if try await desktop.perform(.setValue(handle, text), on: app, preference: .foreground).honored != true {
            guard try await desktop.perform(.focus(handle), on: app, preference: .foreground).honored == true else {
                throw DesktopError.failed("the Go-to-folder field did not take keyboard focus, so nothing was typed")
            }
            _ = try await desktop.perform(.key(KeyCombo(key: "a", modifiers: [.command])), on: app, preference: .foreground)
            _ = try await desktop.perform(.type(text), on: app, preference: .foreground)
        }
        _ = try await desktop.perform(.key(KeyCombo(key: "return")), on: app, preference: .foreground)
        func open(_ s: Snapshot) -> Bool { s.elements.contains { $0.role == "AXTextField" && $0.frame == field.frame } }
        let start = DispatchTime.now()
        // Fast-path: confirm `PathTextField` dismissal via `desktop.pathFieldClosed(pid:)` (~1 ms direct AX check)
        // before falling back to full window snapshots.
        await waits.listen(app)
        if let initial = await desktop.pathFieldClosed(pid: app.pid) {
            var closed = initial
            while !closed {
                let left = sheetCloseMs - WaitHub.ms(since: start)
                guard left > 0 else { break }
                let seen = waits.events(app)
                await waits.wake(app, after: seen, withinMs: min(left, transitionPollMs))
                try OperationContext.checkLive()
                guard let next = await desktop.pathFieldClosed(pid: app.pid) else { break }
                closed = next
            }
            if closed {
                let all = try await desktop.snapshot(app, options: SnapshotOptions())
                if !open(all) { return all }
            }
        }
        // The focused window is watched for the sheet to go; every window then confirms it is gone, since another
        // window (an alert about the path) can take focus while the sheet stays open behind it.
        while try await waits.until(app, timeoutMs: sheetCloseMs - WaitHub.ms(since: start), options: panelOnly, pollMs: transitionSnapshotPollMs, { open($0) ? nil : true }) != nil {
            let seen = waits.events(app)
            let all = try await desktop.snapshot(app, options: SnapshotOptions())
            if !open(all) { return all }
            let left = sheetCloseMs - WaitHub.ms(since: start)
            guard left > 0 else { break }
            await waits.wake(app, after: seen, withinMs: min(left, 150))
        }
        throw DesktopError.failed("the Go-to-folder sheet stayed open after \"\(text)\" was entered (that folder may not exist), so nothing was saved or opened there")
    }
}
