import Foundation

extension TaskEngine {
    /// How long the app must have been silent before the state a caller's program left is read, and the longest that
    /// is waited for (views that keep arriving, an animation that keeps reporting).
    static let afterQuietMs = 80.0
    static let afterSettleMaxMs = 600.0
    /// What is kept of the grace after the budget when the after-run report is read.
    static let afterReserveMs = 1500.0

    /// The longest text waits for a field to take the keyboard after a step that may open one.
    static let textFocusMs = 700.0
    /// Bounded event-driven settle cap (ms) after `key cmd+t` / `key cmd+n` so a newly opened tab or window mounts
    /// and transfers focus before the next step takes its snapshot.
    static let newTabOrWindowSettleMs = 300.0
    /// How long an app must stay silent after an action before its input counts as dropped.
    static let dropEvidenceMs = 2000.0
    /// How long a remembered procedure's element may take to appear before its step fails.
    static let recordedElementWaitMs = 2500
    /// How long the app must stay silent before a window it opened that is not the expected one ends the wait for it.
    static let otherWindowSettleMs = 1200.0
    /// How long the app must stay silent before an unmet completion check is given up.
    static let completionSettleMs = 1500.0
    /// The shortest time between an action and the one that confirms or closes the dialog it was made in.
    static let confirmPacingMs = 250.0
    /// The least time between a step and a command on the document after it (`isDocumentCommand`: Save, Close, Print
    /// and their like). Preserves AppKit document-commit ordering.
    static let commandPacingMs = 250.0
    /// Said of a background drag that did not do what its step expected.
    static let dropHint = " (a drag that drops an item onto another, such as a file onto a folder, needs the real pointer: foreground: true)"

    /// Acts that reach the app through accessibility, or may: they must not overtake keyboard and pointer events the
    /// app has not handled yet.
    static let overtakesInput: Set<StepAction> = [.press, .menu, .set, .focus, .type, .select, .paste, .scrollTo]
    /// Acts that reach the app as events in its queue.
    static let queuedInput: Set<StepAction> = [.key, .keydown, .keyup, .click, .dclick, .rclick, .drag, .draw, .scroll]

    /// True for bare `key cmd+t` or `key cmd+n`: shortcuts that open a new tab or window whose address bar / editor
    /// mounts asynchronously after key delivery.
    static func opensTabOrWindow(_ step: Step) -> Bool {
        guard step.action == .key, let combo = step.text.flatMap(KeyCombo.init(parsing:)),
              combo.modifiers == [.command] else { return false }
        let k = combo.key.lowercased()
        return k == "t" || k == "n"
    }

    /// Waits event-driven up to `newTabOrWindowSettleMs` for a window, title, layout or focus transition after
    /// `key cmd+t` / `key cmd+n` before snapshotting the next step.
    func settleNewTabOrWindow(_ run: Run, since mark: Int) async {
        let budget = min(Self.newTabOrWindowSettleMs, Double(max(0, run.remainingMs)))
        guard budget > 0 else { return }
        await waits.listen(run.app)
        let wakeKinds = WaitHub.windowKinds.union(WaitHub.focusKinds).union([.titleChanged, .layoutChanged])
        let start = DispatchTime.now()
        var reacted = waits.windowsChanged(run.app, since: mark)
            || waits.focusChanged(run.app, since: mark)
            || waits.contentChanged(run.app, since: mark)
        while !reacted, Self.cancellationReason() == nil {
            let left = budget - ms(start)
            if left <= 0 { break }
            let seen = waits.events(run.app)
            _ = await run.measure(\.waitMs) {
                await self.waits.wake(run.app, after: seen, withinMs: left, kinds: wakeKinds)
            }
            if waits.events(run.app) > seen
                || waits.windowsChanged(run.app, since: mark)
                || waits.focusChanged(run.app, since: mark)
                || waits.contentChanged(run.app, since: mark) {
                reacted = true
            } else {
                break
            }
        }
        if reacted, Self.cancellationReason() == nil {
            let left = budget - ms(start)
            if left > 10 {
                let afterReact = waits.events(run.app)
                _ = await run.measure(\.waitMs) {
                    await self.waits.quiet(run.app, since: afterReact, quietMs: 40, minMs: 15,
                                           firstEventMs: min(left, 60), maxMs: left)
                }
            }
        }
    }

    /// A command, Return or Escape may open the field the next text is meant for (a new folder's name, a find bar, a
    /// cell's editor), and apps open it a moment after they report the command's first effect.
    static func mayOpenField(_ step: Step) -> Bool {
        if isCommand(step) { return true }
        guard step.action == .key, let c = step.text.flatMap(KeyCombo.init(parsing:)), c.modifiers.isEmpty else { return false }
        return ["return", "enter", "keypadenter", "escape", "f2"].contains(c.key)
    }

    /// Text without a target, typed right after a step that may open a field, waits until a text input has the
    /// keyboard: sent sooner, its first letters go to whatever had it before (a file list, where they select by name).
    /// Skipped immediately on custom-drawn windows that expose no AX text inputs.
    func awaitTextFocus(_ run: Run) async {
        if let snap = run.snapshot, let focusedWin = snap.windows.first(where: \.isFocused)?.ref,
           ObservationRenderer.drawnWindows(snap).contains(focusedWin) {
            return
        }
        let start = DispatchTime.now()
        await waits.listen(run.app)
        let focusWake = WaitHub.focusKinds.union(WaitHub.windowKinds)
        while Self.cancellationReason() == nil {
            let seen = waits.events(run.app)
            if let focused = await desktop.focusedElement(run.app), Self.isTextInput(focused) { return }
            let left = min(Self.textFocusMs, Double(run.remainingMs)) - ms(start)
            if left <= 0 { return }
            _ = await run.measure(\.waitMs) { await self.waits.wake(run.app, after: seen, withinMs: min(left, 120), kinds: focusWake) }
        }
    }

    /// The app once it has settled after confirming a file panel: what the file brings up (an import dialog, or an
    /// out-of-process "Replace?" confirmation sheet on a Save panel) shows a moment after confirming.
    /// For standalone panels that disappear cleanly on a complete window list, avoids burning the full 700 ms cap;
    /// for attached `AXSheet` panels or still-open panels, keeps the full settle window so "Replace?" is never raced.
    func afterOpening(_ run: Run, standalonePanel: Bool = false) async -> Snapshot? {
        if let mark = run.lastActionEventMark {
            if standalonePanel {
                _ = await run.measure(\.waitMs) {
                    await self.waits.quiet(run.app, since: mark, quietMs: 60, minMs: 40, firstEventMs: 120, maxMs: 250)
                }
                if let listed = try? await desktop.snapshot(run.app, options: SnapshotOptions(allWindows: true, maxElements: 0)),
                   !listed.truncated, !listed.unanswered,
                   Resolver.blockingDialog(listed) == nil,
                   !listed.windows.contains(where: { $0.role == "AXSheet" || $0.subrole == "AXDialog" || $0.subrole == "AXSystemDialog" }) {
                    return try? await freshSnapshot(run)
                }
            }
            _ = await run.measure(\.waitMs) {
                await self.waits.quiet(run.app, since: mark, quietMs: 150, minMs: 150, firstEventMs: 300, maxMs: 700)
            }
        }
        return try? await freshSnapshot(run)
    }

    func settleInput(_ run: Run) async {
        guard run.pendingInput else { return }
        _ = await run.measure(\.waitMs) { await waits.quiet(run.app, since: run.inputEventMark) }
        run.pendingInput = false
    }

    /// Input after which the keyboard may be somewhere else: a shortcut opens a sheet, Return starts or ends an edit,
    /// Escape closes what is in front, a click gives a field the keyboard.
    static func mayMoveKeyboard(_ step: Step) -> Bool {
        switch step.action {
        case .click, .dclick, .rclick: return true
        case .key, .keydown:
            guard let c = step.text.flatMap(KeyCombo.init(parsing:)) else { return false }
            return c.modifiers.contains(.command) || c.modifiers.contains(.control) || ["return", "enter", "keypadenter", "escape"].contains(c.key)
        // Text that ends with Return ends an edit, or confirms what is in front.
        case .type: return step.text?.last?.isNewline == true
        default: return false
        }
    }

    /// Whether a step's target lies in a document that an observation lists by its title only (neither the window in
    /// use nor the main one, and no dialog or panel): what the step expects is then looked for in every window too.
    static func actedElsewhere(_ resolved: ResolvedTarget?, in snap: Snapshot) -> Bool {
        guard let w = resolved?.element?.windowRef.flatMap({ snap.window($0) }) else { return false }
        return !(w.isFocused || w.isMain || (w.subrole ?? "AXStandardWindow") != "AXStandardWindow")
    }

    /// A step that would confirm a file panel: Return or Enter, or a press or click of a button named by a confirming
    /// word (Open, Save, OK).
    static func confirmsPanel(_ step: Step) -> Bool {
        switch step.action {
        case .key:
            guard let c = step.text.flatMap(KeyCombo.init(parsing:)) else { return false }
            return ["return", "enter", "keypadenter"].contains(c.key) && c.modifiers.isEmpty
        case .press, .click:
            guard let t = step.target, t.ref == nil, t.mark == nil, let label = t.label else { return false }
            return UIWords.confirms(label)
        default:
            return false
        }
    }

    /// Steps without a target whose meaning does not depend on what the screen shows right now.
    static func actsOnFocus(_ step: Step) -> Bool {
        guard step.target == nil, step.to == nil else { return false }
        switch step.action {
        case .wait, .keydown, .keyup: return true
        case .key:
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)) else { return false }
            // What Return, Escape, Space or a delete key does depends on the dialog or selection in front.
            return !["return", "enter", "escape", "space", "backspace", "forward_delete"].contains(combo.key.lowercased())
        default: return false
        }
    }

    /// Folded titles of standard non-document top-level menus (Edit, Format, View, Tools, Window, Help, etc. across
    /// locales) so an English menu path like `View › Zoom In` on a localized OS is not misclassified as a document command.
    static let nonDocumentMenus: Set<String> = Set([
        "edit", "bearbeiten", "edition", "edicion", "modifica", "bewerken", "editar",
        "format", "formato", "opmaak",
        "view", "darstellung", "ansicht", "presentation", "visualizacion", "vista", "weergave", "visualizar",
        "font", "schrift", "police", "fuente",
        "insert", "einfugen", "inserer", "insertar",
        "arrange", "anordnen", "organiser", "organizar",
        "tools", "werkzeuge", "outils", "herramientas", "strumenti",
        "window", "fenster", "fenetre", "ventana", "finestra", "venster", "janela",
        "help", "hilfe", "aide", "ayuda", "aiuto", "ajuda",
        "go", "gehe zu", "aller", "ir",
        "history", "verlauf", "historique", "historial",
        "bookmarks", "lesezeichen", "signets", "marcadores",
        "develop", "entwickler", "image", "bild", "layer", "ebene", "select", "auswahl", "filter",
    ].map(Resolver.fold))

    /// A command of the menus that hold an app's commands on its documents and on itself: by the platform's
    /// convention the application's own menu and the one after it (File), whatever they are called in the app's
    /// language. A shortcut no menu lists, a menu the index does not know, and any command while the menus could not
    /// be read count too: each may act on the document.
    static func isDocumentCommand(_ step: Step, menu: [MenuCommand], topLevelTitles: [String] = [], held: [Modifier] = []) -> Bool {
        guard isCommand(step) else { return false }
        var allTop: [String] = []
        if !topLevelTitles.isEmpty {
            for title in topLevelTitles {
                let folded = Resolver.fold(title)
                if !folded.isEmpty, !allTop.contains(folded) { allTop.append(folded) }
            }
        } else {
            for command in menu {
                guard let top = command.path.first.map(Resolver.fold), !top.isEmpty, !allTop.contains(top) else { continue }
                allTop.append(top)
            }
        }
        switch step.action {
        case .menu:
            guard let top = step.menu?.first.map(Resolver.fold), !top.isEmpty else { return true }
            if allTop.count >= 2 {
                let first = Array(allTop.prefix(2))
                if first.contains(top) { return true }
                if allTop.contains(top) || nonDocumentMenus.contains(top) { return false }
                return true
            }
            // Even when the background menu bar has not been indexed yet, known non-document menus
            // (Edit/Format/View/Window/Help across locales) never act on the document file.
            return !nonDocumentMenus.contains(top)
        default:
            guard allTop.count >= 2 else { return true }
            let first = Array(allTop.prefix(2))
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)).map({ SafetyGate.canonical($0, held: held) }) else { return true }
            let commands = menu.filter { $0.shortcut.flatMap(KeyCombo.init(parsing:)).map { SafetyGate.canonical($0) } == combo }
            return commands.isEmpty || commands.contains { $0.path.first.map(Resolver.fold).map(first.contains) == true }
        }
    }

    /// A menu command or the shortcut of one.
    static func isCommand(_ step: Step) -> Bool {
        switch step.action {
        case .menu: return true
        case .key, .keydown: return step.text.flatMap(KeyCombo.init(parsing:))?.modifiers.contains(.command) == true
        default: return false
        }
    }

    /// Whether a step ends a dialog: it expects a window to go, presses or clicks a button in a dialog or sheet, or
    /// sends Return, Enter or Escape while one is in front.
    static func dismisses(_ step: Step, resolved: ResolvedTarget?, in snap: Snapshot) -> Bool {
        if step.expect?.parts.contains(where: { if case .windowGone = $0 { return true }; return false }) == true { return true }
        switch step.action {
        case .press, .click:
            guard let el = resolved?.element, ["AXButton", "AXMenuButton"].contains(el.role), let window = el.windowRef else { return false }
            return dialogContext(window, in: snap) != nil
        case .key:
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)), combo.modifiers.isEmpty,
                  ["return", "enter", "escape"].contains(combo.key.lowercased()),
                  let front = snap.windows.first(where: \.isFocused)?.ref else { return false }
            return dialogContext(front, in: snap) != nil
        default:
            return false
        }
    }

    /// Return, Enter or Tab sent to whatever has focus: the keys that commit an edit.
    static func isCommitKey(_ s: Step) -> Bool {
        guard s.action == .key, s.target == nil, let c = s.text.flatMap(KeyCombo.init(parsing:)) else { return false }
        return ["return", "enter", "tab"].contains(c.key) && c.modifiers.isEmpty
    }

    /// A check only the input's effect can make true (a value, a window or element appearing or going, a file), as
    /// opposed to one about the screen in general.
    static func provesEffect(_ c: Condition) -> Bool {
        switch c {
        case .valueEquals, .contains, .windowAppears, .windowGone, .exists, .gone, .fileExists, .fileContains, .styled, .focused, .ocrContains, .regionColor, .visualMatch:
            return true
        case .all(let cs), .any(let cs): return cs.contains(where: provesEffect)
        case .not(let inner): return provesEffect(inner)
        default: return false
        }
    }

    /// Action-aware effect proof: `.regionChanged` proves an effect specifically for `.draw` strokes so a verified
    /// foreground retry of `draw -> changed` promotes `.draw` into `run.realInputKinds[pid]`.
    static func provesEffect(_ c: Condition, for action: StepAction) -> Bool {
        if action == .draw, containsRegionChanged(c) { return true }
        return provesEffect(c)
    }

    /// Whether a met expectation shows that all of the step's input was handled: some part of it that only the input's
    /// effect makes true did not hold on `before`, the screen the step started from (a field that already had focus proves
    /// nothing). Typed text is many keystrokes, so only a part showing the whole text counts for it; a drag or drawing is
    /// a stream of events whose first effects show long before its last one is handled.
    static func showsInputHandled(_ e: Condition, step: Step, before: Snapshot, filesBefore: [String: FileStamp],
                                  stamp: (String) -> FileStamp?) -> Bool {
        guard ![.drag, .draw].contains(step.action) else { return false }
        return showsEffect(e, step: step, before: before, filesBefore: filesBefore, stamp: stamp)
    }

    /// Whether a met expectation shows the step's effect: some part of it that only the input's effect makes true did
    /// not hold on `before` (typed text counts only as a part showing the whole text). Without `focusCounts`, focus
    /// checks are left out: bringing an app to the front for real input moves its focus by itself.
    static func showsEffect(_ e: Condition, step: Step, before: Snapshot, filesBefore: [String: FileStamp],
                            stamp: (String) -> FileStamp?, focusCounts: Bool = true) -> Bool {
        func flat(_ s: String) -> String { WaitHub.oneLine(Resolver.fold(s)) }
        let typed: String? = [.type, .set].contains(step.action) ? flat(step.text ?? "") : nil
        if typed?.isEmpty == true { return false }
        return e.parts.contains { part in
            if step.action == .draw, containsRegionChanged(part) { return true }
            guard provesEffect(part) else { return false }
            if !focusCounts, case .focused = part { return false }
            if let typed {
                let shown: String? = {
                    switch part {
                    case .valueEquals(_, let v), .contains(_, let v), .styled(_, let v, _), .fileContains(_, let v), .ocrContains(_, let v): return v
                    default: return nil
                    }
                }()
                guard let shown, flat(shown).contains(typed) else { return false }
            }
            switch part {
            case .fileExists(let path), .fileContains(let path, _):
                return stamp(path) != filesBefore[path]
            case .windowAppears, .windowGone:
                return !WaitHub.windowHolds(part, before)
            case .styled(_, let text, _):
                // A toggle whose style already showed is skipped before it acts; typed text that was not there is new.
                return typed == nil || !WaitHub.show(before.elements, text)
            case .exists(let t), .gone(let t):
                return t.mark == nil && !WaitHub.evaluateElements(part, before)
            case .ocrContains, .regionColor, .visualMatch:
                return true
            default:
                return !WaitHub.evaluateElements(part, before)
            }
        }
    }

    /// The kind of input a step's real-input repeat proved the app does not take in the background: the first attempt
    /// sent that one kind alone in the background, and the repeat met an expectation only its effect makes true, or
    /// typed text that read back.
    static func droppedKind(background kinds: Set<InputKind>, effectShown: Bool, action: StepAction, receipt: DeliveryReceipt?) -> InputKind? {
        guard kinds.count == 1, let kind = kinds.first else { return nil }
        return effectShown || (kind == .keys && action == .type && receipt == .applied) ? kind : nil
    }

    /// What the result says about delivery: the kinds of input the call switched to real input, and for a caller's
    /// program that did not succeed, the steps that showed no effect in the background and were not sent again.
    static func deliveryNote(app: String, realInput: Set<InputKind>, records: [StepRecord], explicit: Bool, status: GoalStatus) -> String? {
        var clauses: [String] = []
        if !realInput.isEmpty {
            let kinds = realInput.map(\.description).sorted().joined(separator: " and ")
            clauses.append("\(app) did not take background \(kinds); later ones in this call went as real input (the app came to the front), "
                           + "and foreground: true sends real input from the start")
        }
        if explicit, status != .succeeded {
            var ids: [Int] = []
            for r in records where r.mode == .background && r.outcome == "ok (no effect seen yet)" && !ids.contains(r.id) { ids.append(r.id) }
            if !ids.isEmpty {
                clauses.append("step(s) \(ids.map(String.init).joined(separator: ", ")) showed no effect in the background and were not sent again: "
                               + "a step whose expectation fails while \(app) shows no change is sent once more as real input, "
                               + "and foreground: true sends pointer and key input as real input from the start")
            }
        }
        return clauses.isEmpty ? nil : clauses.joined(separator: "; ")
    }

    static func awaitsWindow(_ c: Condition) -> Bool {
        switch c {
        case .windowAppears: return true
        case .all(let cs), .any(let cs): return cs.contains(where: awaitsWindow)
        default: return false
        }
    }

    static func containsRegionChanged(_ c: Condition) -> Bool {
        switch c {
        case .regionChanged: return true
        case .all(let cs), .any(let cs): return cs.contains(where: containsRegionChanged)
        default: return false
        }
    }

    static func isPointerOrKeys(_ s: Step) -> Bool { [.click, .dclick, .rclick, .key, .type, .drag, .scroll].contains(s.action) }

    /// Controls a real click operates the same way an accessibility press would.
    static let clickableRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXGroup", "AXRow", "AXCell", "AXStaticText",
                                              "AXImage", "AXLink", "AXTab", "AXSwitch", "AXDisclosureTriangle"]

    /// Whether a click at the resolved point presses exactly the resolved control: it is of a kind that takes clicks,
    /// lies inside its window, and nothing the snapshot knows covers the point.
    static func takesAClick(_ resolved: ResolvedTarget?, in snap: Snapshot) -> Bool {
        guard let r = resolved, let el = r.element, clickableRoles.contains(el.role), let frame = el.frame, frame.width >= 4, frame.height >= 4,
              frame.contains(r.point), let window = el.windowRef.flatMap({ snap.window($0) })?.frame, window.contains(r.point) else { return false }
        return control(at: r.point, in: snap)?.ref == el.ref
    }

    /// Qt's accessibility press of a checkable button (a toolbox tool, a check box) only toggles its state without
    /// firing its click handler, and visible Qt `AXButton` controls (`QToolButton`, `QDialog` OK) silently no-op or
    /// block modal teardown on `AXPress`. Such visible Qt controls outside standard file panels receive a pointer
    /// click instead, keeping `AXPress` for out-of-view controls and native macOS file panels.
    static func needsPointerClick(_ el: UIElement, app: AppRef, in snap: Snapshot?) -> Bool {
        guard app.toolkit == "qt", el.subrole != "AXTabButton", !(snap.map(panelInFront) ?? false) else { return false }
        if ["AXCheckBox", "AXRadioButton"].contains(el.role) { return true }
        guard el.role == "AXButton" else { return false }
        guard let f = el.frame, f.width >= 4, f.height >= 4 else { return false }
        if let snap, let win = el.windowRef.flatMap({ snap.window($0) })?.frame {
            guard win.contains(f.center) else { return false }
            if let hit = control(at: f.center, in: snap), hit.ref != el.ref { return false }
        }
        return true
    }

    /// Where a click operates `r`: its centre, except on a Qt check box or radio button stretched across a row, which
    /// takes a click only on its box and label, at the leading end (the right one for a label in a right-to-left
    /// script), when nothing else lies there.
    static func clickPoint(_ r: ResolvedTarget, app: AppRef, in snap: Snapshot?) -> ScreenPoint {
        guard let el = r.element, ["AXCheckBox", "AXRadioButton"].contains(el.role), needsPointerClick(el, app: app, in: snap),
              let f = el.frame, f.width > 3 * f.height, f.contains(r.point) else { return r.point }
        let rightToLeft = el.label.flatMap { $0.unicodeScalars.first { $0.properties.isAlphabetic } }
            .map { (0x0590...0x08FF).contains($0.value) || (0xFB1D...0xFDFF).contains($0.value) || (0xFE70...0xFEFF).contains($0.value) } ?? false
        let p = ScreenPoint(x: rightToLeft ? f.x + f.width - f.height / 2 : f.x + f.height / 2, y: f.y + f.height / 2)
        if let snap, control(at: p, in: snap)?.ref != el.ref { return r.point }
        return p
    }

    static let pressRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton",
                                          "AXDisclosureTriangle", "AXTab", "AXLink", "AXSwitch"]
    /// Roles a snapshot lists no actions for (they come by the hundred): a press is sent, and the desktop asks the
    /// element itself whether it offers one, clicking it otherwise.
    static let unlistedPressRoles: Set<String> = ["AXCell", "AXRow"]
}
