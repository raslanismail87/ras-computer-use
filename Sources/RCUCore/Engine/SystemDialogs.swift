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

    static func isPath(_ text: String) -> Bool {
        text.hasPrefix("/") || text.hasPrefix("~/")
    }

    /// Navigates the panel to the folder of `path` and puts the file name into `field`.
    static func enterPath(_ path: String, field: ResolvedTarget, engine: TaskEngine, run: TaskEngine.Run) async throws -> DeliveryMode {
        let expanded = (path as NSString).expandingTildeInPath
        let folder = (expanded as NSString).deletingLastPathComponent
        let name = (expanded as NSString).lastPathComponent
        let desktop = engine.desktop
        let app = run.app
        let before = try await desktop.snapshot(app, options: SnapshotOptions())
        let (sheetField, sheetSnap) = try await openGoToSheet(desktop: desktop, app: app)
        try await submitGoTo(folder, field: sheetField, snap: sheetSnap, desktop: desktop, app: app)
        // Put the file name into the (re-resolved) name field.
        let after = try await desktop.snapshot(app, options: SnapshotOptions())
        let fp = field.element.map { Resolver.fingerprint(of: $0, in: before) }
        guard let nameField = fp.flatMap({ Resolver.find($0, in: after) }) ?? after.elements.first(where: { isSavePanelField($0, in: after) }) else {
            throw DesktopError.failed("save panel name field not found after navigating")
        }
        let nameHandle = ElementHandle(snapshotId: after.id, ref: nameField.ref)
        // A format pop-up left on another type writes "x.kra" as "x.kra.png". The panel (another process) takes a new
        // format a moment after the pop-up shows it, and shows it by rewriting the name's extension: the name goes in
        // with the old extension, and the new one appearing proves the format took before anything saves.
        if let change = formatChange(for: name, in: after, panel: nameField.windowRef) {
            let ext = (name as NSString).pathExtension.lowercased()
            if let old = change.shown {
                _ = try await desktop.perform(.setValue(nameHandle, (name as NSString).deletingPathExtension + "." + old), on: app, preference: .backgroundFirst)
            }
            let o = try await desktop.perform(.setValue(ElementHandle(snapshotId: after.id, ref: change.popup.ref), change.pattern), on: app, preference: .backgroundFirst)
            guard o.honored == true else { throw DesktopError.failed("the save panel's format pop-up offers no \(change.pattern) format") }
            let deadline = Date().addingTimeInterval(2)
            while change.shown != nil, Date() < deadline {
                let s = try await desktop.snapshot(app, options: SnapshotOptions())
                if let f = s.elements.first(where: { isSavePanelField($0, in: s) }), (f.value ?? "").lowercased().hasSuffix("." + ext) { break }
                await WaitHub.tick()
                try OperationContext.checkLive()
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
        let desktop = engine.desktop, app = run.app
        let (field, snap) = try await openGoToSheet(desktop: desktop, app: app)
        try await submitGoTo((path as NSString).expandingTildeInPath, field: field, snap: snap, desktop: desktop, app: app)
        let after = try await desktop.snapshot(app, options: SnapshotOptions())
        if let ok = after.elements.first(where: { $0.identifier == "OKButton" && $0.enabled }) {
            _ = try await desktop.perform(.press(ElementHandle(snapshotId: after.id, ref: ok.ref)), on: app, preference: .backgroundFirst)
            // The panel closes once the app has taken the file; until then, input meant for the document would reach it.
            let gone = Date().addingTimeInterval(3)
            while Date() < gone, openPanelWindow(in: try await desktop.snapshot(app, options: SnapshotOptions())) != nil {
                await WaitHub.tick()
                try OperationContext.checkLive()
            }
        }
        run.stale = true
        return .foreground
    }

    /// Opens the panel's Go-to-folder sheet and returns its text field (one that was not there before).
    static func openGoToSheet(desktop: DesktopIO, app: AppRef) async throws -> (UIElement, Snapshot) {
        let before = try await desktop.snapshot(app, options: SnapshotOptions())
        let fieldsBefore = Set(before.elements.filter { $0.role == "AXTextField" }.compactMap(\.frame))
        _ = try await desktop.perform(.key(KeyCombo(key: "g", modifiers: [.command, .shift])), on: app, preference: .foreground)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let s = try await desktop.snapshot(app, options: SnapshotOptions())
            if let f = s.elements.first(where: { $0.role == "AXTextField" && $0.subrole != "AXSearchField" && $0.frame != nil && !fieldsBefore.contains($0.frame!) }) {
                return (f, s)
            }
            try await Task.sleep(nanoseconds: 15_000_000)
            try OperationContext.checkLive()
        }
        throw DesktopError.failed("the Go-to-folder sheet did not open")
    }

    /// Puts `text` into the sheet's field, confirms it and waits until the sheet has closed.
    static func submitGoTo(_ text: String, field: UIElement, snap: Snapshot, desktop: DesktopIO, app: AppRef) async throws {
        let handle = ElementHandle(snapshotId: snap.id, ref: field.ref)
        if try await desktop.perform(.setValue(handle, text), on: app, preference: .foreground).honored != true {
            guard try await desktop.perform(.focus(handle), on: app, preference: .foreground).honored == true else {
                throw DesktopError.failed("the Go-to-folder field did not take keyboard focus, so nothing was typed")
            }
            _ = try await desktop.perform(.key(KeyCombo(key: "a", modifiers: [.command])), on: app, preference: .foreground)
            _ = try await desktop.perform(.type(text), on: app, preference: .foreground)
        }
        _ = try await desktop.perform(.key(KeyCombo(key: "return")), on: app, preference: .foreground)
        let gone = Date().addingTimeInterval(2.5)
        while Date() < gone {
            let s = try await desktop.snapshot(app, options: SnapshotOptions())
            if !s.elements.contains(where: { $0.role == "AXTextField" && $0.frame == field.frame }) { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
