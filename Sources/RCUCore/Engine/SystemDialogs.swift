import Foundation

/// Behaviour shared by every macOS app's native dialogs (not app-specific): typing a full path into a save panel's
/// name field must go through the Go-to-folder sheet, otherwise the panel saves a file literally named "/a/b/c".
enum SystemDialogs {
    static let savePanelIdentifiers: Set<String> = ["save-panel", "open-panel", "NSSavePanel", "NSOpenPanel"]

    /// A text field inside a native save/open panel (the panel may be listed as its own window or as a sheet element).
    static func isSavePanelField(_ el: UIElement?, in snap: Snapshot) -> Bool {
        guard let el, ["AXTextField", "AXComboBox"].contains(el.role), let f = el.frame else { return false }
        // AppKit's own identifier for the panel's name field (Qt and other toolkits show the same native panel).
        if el.identifier == "saveAsNameTextField" { return true }
        return snap.elements.contains { panel in
            guard let id = panel.identifier, savePanelIdentifiers.contains(id), let pf = panel.frame else { return false }
            return pf.contains(f.center)
        }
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

    /// The run's snapshot while nothing has acted since it was taken, else a new one of every window. It tells which
    /// field the step named and what the other windows show; where the panel's fields are now is read again.
    static func current(_ run: TaskEngine.Run, desktop: DesktopIO) async throws -> Snapshot {
        if !run.stale, let s = run.snapshot { return s }
        return try await desktop.snapshot(run.app, options: SnapshotOptions())
    }

    /// Navigates the panel to the folder of `path` and puts the file name into `field`.
    static func enterPath(_ path: String, field: ResolvedTarget, engine: TaskEngine, run: TaskEngine.Run) async throws -> DeliveryMode {
        let expanded = (path as NSString).expandingTildeInPath
        let folder = (expanded as NSString).deletingLastPathComponent
        let name = (expanded as NSString).lastPathComponent
        let desktop = engine.desktop, waits = engine.waits
        let app = run.app
        let before = try await current(run, desktop: desktop)
        let fp = field.element.map { Resolver.fingerprint(of: $0, in: before) }
        let (sheetField, sheetSnap) = try await openGoToSheet(waits: waits, app: app, before: before)
        let after = try await submitGoTo(folder, field: sheetField, snap: sheetSnap, waits: waits, app: app)
        func nameField(_ s: Snapshot) -> UIElement? {
            fp.flatMap { Resolver.find($0, in: s) } ?? s.elements.first { isSavePanelField($0, in: s) }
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
                let rewritten = try await waits.until(app, timeoutMs: 2000, options: panelOnly) { s in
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
    static func openPath(_ path: String, engine: TaskEngine, run: TaskEngine.Run) async throws -> DeliveryMode {
        let desktop = engine.desktop, waits = engine.waits, app = run.app
        let before = try await current(run, desktop: desktop)
        let (field, snap) = try await openGoToSheet(waits: waits, app: app, before: before)
        let after = try await submitGoTo((path as NSString).expandingTildeInPath, field: field, snap: snap, waits: waits, app: app)
        if let ok = after.elements.first(where: { $0.identifier == "OKButton" && $0.enabled }) {
            _ = try await desktop.perform(.press(ElementHandle(snapshotId: after.id, ref: ok.ref)), on: app, preference: .backgroundFirst)
            // The panel closes once the app has taken the file; until then, input meant for the document would reach it.
            _ = try await waits.until(app, timeoutMs: 3000) { openPanelWindow(in: $0) == nil ? true : nil }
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
        if let found = try await waits.until(app, timeoutMs: 2000, options: panelOnly, sheetField) { return found }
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
        // The focused window is watched for the sheet to go; every window then confirms it is gone, since another
        // window (an alert about the path) can take focus while the sheet stays open behind it.
        while try await waits.until(app, timeoutMs: sheetCloseMs - WaitHub.ms(since: start), options: panelOnly, { open($0) ? nil : true }) != nil {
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
