import Foundation

extension TaskEngine {
    /// Nil when a text element (or web area) of `snap` shows exactly `lines` (spacing aside); otherwise the text of
    /// the focused editor, or of the longest text, for the report.
    static func replacementMissing(_ lines: [String], in snap: Snapshot) -> String? {
        func collapse(_ s: String) -> String { Resolver.fold(s).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        let want = collapse(lines.joined(separator: "\n"))
        let roles = WaitHub.textRoles.union(["AXWebArea"])
        let texts = snap.elements.filter { roles.contains($0.role) }
        if texts.contains(where: { collapse($0.value ?? "") == want }) { return nil }
        let editor = texts.first(where: \.focused) ?? texts.max { ($0.value ?? "").count < ($1.value ?? "").count }
        return editor?.value ?? ""
    }

    /// Async wrapper for `replacementMissing` that uncuts any 20k-truncated text area via `desktop.refresh` before
    /// concluding the replacement is missing.
    func replacementMissing(_ lines: [String], in snap: Snapshot, app: AppRef) async -> String? {
        if Self.replacementMissing(lines, in: snap) == nil { return nil }
        let roles = WaitHub.textRoles.union(["AXWebArea"])
        let cut = snap.elements.filter { roles.contains($0.role) && WaitHub.isCut($0.value) }
        guard !cut.isEmpty else { return Self.replacementMissing(lines, in: snap) }
        var whole = snap
        for el in cut.prefix(WaitHub.wholeValueReads) {
            if let value = await desktop.refresh(ElementHandle(snapshotId: snap.id, ref: el.ref), app: app)?.value,
               !WaitHub.isCut(value),
               let i = whole.elements.firstIndex(where: { $0.ref == el.ref }) {
                whole.elements[i].value = value
            }
        }
        return Self.replacementMissing(lines, in: whole)
    }

    /// How a text that is not yet exactly the requested lines is put right: in one write of all of it, then its formatting.
    static func replacementHint(_ detail: String?, contract: GoalContract) -> String {
        guard let detail, detail.contains(Self.notExactly), let lines = contract.replacement else { return "" }
        let text = lines.joined(separator: "\\n")
        return " Write all of the text in one step, set T \"\(text)\" on the text element, then select the line the goal formats and format it again."
    }

    static let notExactly = "the text is not exactly the requested lines"

    /// Whether a "replace?" dialog asks about a file the goal saves to that this run wrote itself: it did not exist when
    /// the run began and does now. Replacing it destroys nothing the person had. The dialog must name the file and its
    /// folder: a file of that name elsewhere is someone's.
    func replacesOwnOutput(_ dialogText: String?, contract: GoalContract?) -> Bool {
        guard let dialogText, let outputs = contract?.outputs, let files = OperationContext.current?.files else { return false }
        return outputs.contains { path in
            Self.namesFileAndFolder(dialogText, path) && { if case .some(.none) = files.baseline(path) { return true }; return false }()
                && desktop.fileStamp(path) != nil
        }
    }

    static func namesFileAndFolder(_ text: String, _ path: String) -> Bool {
        let expanded = (path as NSString).expandingTildeInPath as NSString
        let name = expanded.lastPathComponent, folder = (expanded.deletingLastPathComponent as NSString).lastPathComponent
        guard !name.isEmpty, !folder.isEmpty, text.contains(name) else { return false }
        let word = "(?<![\\p{L}\\p{N}._-])" + NSRegularExpression.escapedPattern(for: folder) + "(?![\\p{L}\\p{N}._-])"
        return text.replacingOccurrences(of: name, with: " ").range(of: word, options: .regularExpression) != nil
    }

    /// How a line the goal leaves unformatted is put right, when the check that failed is about it: the planner tends to
    /// format the named line again instead.
    static func unformattedHint(_ detail: String?, contract: GoalContract) -> String {
        guard let detail, let (text, traits) = (contract.unformatted ?? [:]).sorted(by: { $0.key < $1.key }).first(where: { detail.contains($0.key) }) else { return "" }
        return " The goal formats no part of \"\(text)\": select that text alone and turn off what it shows of \(traits.map { String($0.dropFirst()) }.joined(separator: ", "))."
    }

    /// The formatting of the text a goal formats part of, as the run found it: the focused text area, else the longest.
    func styleBefore(_ snap: Snapshot, app: AppRef) async -> (windowId: UInt32, style: TextStyle)? {
        let texts = snap.elements.filter { $0.role == "AXTextArea" && !($0.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let el = texts.first(where: \.focused) ?? texts.max(by: { ($0.value ?? "").count < ($1.value ?? "").count }),
              let id = el.windowRef.flatMap({ snap.window($0)?.windowId }), let value = el.value,
              let style = try? await desktop.textStyle(app, element: ElementHandle(snapshotId: snap.id, ref: el.ref), text: value) else { return nil }
        return (id, style)
    }

    /// The formatting the checked text already had before the run, when the plan's style check reads the window it was
    /// read in: lines the goal leaves alone may keep it. A new document has none of it.
    func styleKept(_ run: Run, done: Condition?, contract: GoalContract) async -> TextStyle? {
        guard contract.unformatted != nil, let before = run.styleBefore,
              let (target, text) = (done?.parts ?? []).lazy.compactMap({ part -> (Target, String)? in
                  if case .styled(let t?, let text, _) = part { return (t, text) }
                  return nil
              }).first,
              let snap = try? await currentSnapshot(run), let el = WaitHub.styleSubject(target, text: text, snap),
              el.windowRef.flatMap({ snap.window($0)?.windowId }) == before.windowId else { return nil }
        return before.style
    }

    /// The check that decides completion: the plan's completion check plus every obligation of the goal's contract.
    /// `styledBefore` is the formatting the text had before the run: a line the goal leaves alone may keep it.
    static func completion(_ done: Condition?, contract: GoalContract, styledBefore: TextStyle? = nil) -> Condition? {
        // A plan's check of a bare file name ("letter.rtf") means the output of that name the goal gives in full.
        var parts = (done?.parts ?? []).map { part -> Condition in
            guard case .fileExists(let p) = part, !p.contains("/"),
                  let full = contract.outputs.first(where: { ($0 as NSString).lastPathComponent == p }) else { return part }
            return .fileExists(full)
        }
        parts += contract.outputs.map { .fileExists($0) }
        for (path, texts) in (contract.contents ?? [:]).sorted(by: { $0.key < $1.key }) { parts += texts.map { .fileContains(path, $0) } }
        // Lines the goal formats no part of are read where the plan reads the formatted one: only an app that reports
        // text styles is asked, and a plan that checks by eye is not held to them.
        if let unformatted = contract.unformatted, let target = parts.lazy.compactMap({ part -> Target?? in
            if case .styled(let t, _, _) = part { return .some(t) }
            return nil
        }).first {
            for (text, traits) in unformatted.sorted(by: { $0.key < $1.key }) {
                let spread = traits.filter { !(styledBefore?.matches([String($0.dropFirst())]) ?? false) }
                if !spread.isEmpty { parts.append(.styled(target, text, spread)) }
            }
        }
        if let c = contract.criterion { parts.append(.check(c)) }
        if let a = contract.activation { parts.append(.frontmost(NSRegularExpression.escapedPattern(for: a))) }
        var seen = Set<Condition>()
        parts = parts.filter { seen.insert($0).inserted }
        if parts.isEmpty { return nil }
        return parts.count == 1 ? parts[0] : .all(parts)
    }

    /// A replan's completion check that keeps every earlier outcome check about a file, value, styled text or question
    /// unless the replan checks the same thing again; without a check of its own the earlier one stays.
    static func mergedDone(_ previous: Condition?, _ next: Condition?) -> Condition? {
        guard let next else { return previous }
        let new = next.parts
        let replaced = Set(new.compactMap(\.bindingSubject))
        let kept = (previous?.parts ?? []).filter { c in c.bindingSubject.map { !replaced.contains($0) } ?? false }
        var seen = Set<Condition>()
        let all = (kept + new).filter { seen.insert($0).inserted }
        return all.count == 1 ? all[0] : .all(all)
    }

    /// What the elements show that an information goal's failing checks read, when every failing check compares a
    /// guessed answer (a value the goal does not state); nil otherwise.
    func shownAnswer(_ c: Condition, run: Run, contract: GoalContract) async -> String? {
        guard Self.asksForInformation(run.request.goal), contract.isEmpty else { return nil }
        // Words of three letters or more and numbers: an expected value built from the goal's own ("3 x Atlas") is a
        // prediction the actions should have made true, not a guess about something unknown.
        func tokens(_ s: String) -> Set<String> {
            Set(Resolver.fold(s).split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 || $0.allSatisfy(\.isNumber) })
        }
        let goal = tokens(run.request.goal)
        var shown: [String] = []
        for part in c.parts {
            if await waits.evaluate(part, app: run.app) { continue }
            // Only an element the plan saw (a ref) is read: a guessed label may find another text.
            guard case .valueEquals(let t, let v) = part, t.ref != nil, tokens(v).isDisjoint(with: goal), let snap = try? await freshSnapshot(run) else { return nil }
            // A label that is the value display ("160 x 120 (…)" then, "123 x 77 (…)" now) no longer matches its anchor's
            // name: the element at the same ref and role is the one read.
            let sameRef: UIElement? = {
                guard case .element(let fp)? = t.anchor, let ref = t.ref, let el = snap.element(ref), el.role == fp.role else { return nil }
                return el
            }()
            guard let el = WaitHub.firstElement(t, snap) ?? sameRef,
                  let text = el.value.flatMap({ $0.isEmpty ? nil : $0 }) ?? el.label else { return nil }
            // After the run entered something, what the element showed before is no answer it produced (a display
            // cleared again). A goal that only reads may find its answer shown from the start.
            if run.performed.contains(where: { [.type, .paste, .set, .fill].contains($0.step.action) }),
               let first = run.initialSnapshot, let was = Resolver.find(Resolver.fingerprint(of: el, in: snap), in: first),
               Resolver.fold(was.value.flatMap({ $0.isEmpty ? nil : $0 }) ?? was.label ?? "") == Resolver.fold(text) { return nil }
            shown.append(text)
        }
        return shown.isEmpty ? nil : shown.joined(separator: "; ")
    }

    /// The first step that started after a goal output was last written and changed the document (typing, a command, a
    /// drag; not confirming or closing a dialog or window, or saving): the file does not contain its effect.
    /// Uses per-step `outputStampsAfter` when recorded (avoiding filesystem `.000` mtime quantization false positives
    /// on steps at or before the save step) and resolved target labels (so `press e12` resolved to "Save" is excluded).
    static func changedAfterSave(_ timeline: [(step: Step, started: Date, inPanel: Bool)], contract: GoalContract,
                                 stamp: (String) -> FileStamp?,
                                 resolvedLabels: [Int: String] = [:],
                                 outputStampsAfter: [Int: [String: FileStamp?]] = [:]) -> (path: String, step: Step)? {
        for path in contract.outputs {
            guard let currentStamp = stamp(path), let written = currentStamp.modified else { continue }
            // When per-step stamps were recorded, find the step index that produced `currentStamp`.
            if !outputStampsAfter.isEmpty {
                var saveIdx: Int?
                for i in timeline.indices {
                    if let seen = outputStampsAfter[i]?[path] ?? nil, seen == currentStamp {
                        saveIdx = i
                        break
                    }
                }
                if let saveIdx {
                    // Only steps strictly AFTER the step that produced the file can have mutated the document after saving.
                    for i in (saveIdx + 1)..<timeline.count {
                        let entry = timeline[i]
                        if !entry.inPanel && changesDocument(entry.step, resolvedLabel: resolvedLabels[i]) {
                            return (path, entry.step)
                        }
                    }
                    continue
                }
            }
            for (i, entry) in timeline.enumerated() {
                if entry.started > written && !entry.inPanel && changesDocument(entry.step, resolvedLabel: resolvedLabels[i]) {
                    return (path, entry.step)
                }
            }
        }
        return nil
    }

    /// True only when an out-of-process macOS native AppKit file panel (`NSSavePanel` / `NSOpenPanel`) is open.
    /// Used for delivery/queue barriers (`pressThroughQueue`, `needsPointerClick`, and native replace-sheet handling),
    /// where in-process non-native Qt/Electron/JVM Save dialogs still need pointer clicks and queue ordering.
    static func nativePanelInFront(_ snap: Snapshot) -> Bool {
        snap.elements.contains(where: { $0.identifier == "saveAsNameTextField" || $0.identifier.map(SystemDialogs.savePanelIdentifiers.contains) == true })
            || SystemDialogs.openPanelWindow(in: snap) != nil
    }

    /// A native file panel (or non-native Save/Export dialog) takes the input in front of the document: what a step
    /// enters there (another file's path, its format) does not edit the document. Other sheets and dialogs (cell
    /// formats, page setup) do edit it.
    static func panelInFront(_ snap: Snapshot) -> Bool {
        if nativePanelInFront(snap) { return true }
        // Non-native Save/Export dialogs (Qt, Electron, LibreOffice): blocking dialog or sheet explicitly titled
        // Save/Export with an editable text field and a Save/Export confirm button.
        let saveWords = ["save", "save as", "export", "speichern", "sichern", "exportieren"]
        guard let dialogRef = Resolver.blockingDialog(snap)
            ?? snap.elements.last(where: { $0.role == "AXSheet" && !Resolver.isItsWindow($0, in: snap) })?.windowRef,
              let dialogWin = snap.window(dialogRef) else { return false }
        let titleFold = Resolver.fold(dialogWin.title)
        let titleIsSave = saveWords.contains { titleFold.contains($0) }
        guard titleIsSave else { return false }
        let inside = snap.elements.filter { $0.windowRef == dialogRef }
        let hasField = inside.contains { ["AXTextField", "AXComboBox"].contains($0.role) }
        let hasConfirm = inside.contains { el in
            el.role == "AXButton" && (el.label.map { l in saveWords.contains { Resolver.fold(l).hasPrefix($0) } } ?? false)
        }
        return hasField && hasConfirm
    }

    /// A file the goal opens whose name no window title showed during the run.
    static func unopenedInput(_ contract: GoalContract, titles: Set<String>, initial: Set<String> = []) -> String? {
        // A document already open with unsaved changes when the run began holds more than the file does.
        let edited = #"(\*\s*$|\*\s|•|—\s*(edited|bearbeitet)|–\s*(edited|bearbeitet))"#
        let shown = titles.filter { !(initial.contains($0) && $0.range(of: edited, options: [.regularExpression, .caseInsensitive]) != nil) }.map(Resolver.fold)
        return (contract.inputs ?? []).first { path in
            let name = Resolver.fold((path as NSString).lastPathComponent)
            let stem = Resolver.fold(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
            return !shown.contains { $0.contains(name) || (stem.count >= 3 && $0.range(of: "(^|[^\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: stem) + "([^\\p{L}\\p{N}]|$)", options: .regularExpression) != nil) }
        }
    }

    static func changesDocument(_ s: Step, resolvedLabel: String? = nil) -> Bool {
        let leave = UIWords.groups.filter { ["save", "save as", "export", "done", "close", "cancel", "ok", "don't save"].contains($0[0]) }.flatMap { $0 }
        func leaves(_ name: String?) -> Bool {
            guard let name = name.map(Resolver.fold), !name.isEmpty else { return false }
            return UIWords.confirms(name) || leave.contains { name.hasPrefix(Resolver.fold($0)) }
        }
        switch s.action {
        case .type, .set, .drag, .dclick, .select, .draw, .paste, .fill, .adjust, .ensure:
            return true
        case .keydown:
            // Holding a modifier changes nothing by itself; any other key held down is typed.
            guard let k = s.text.flatMap(KeyCombo.init(parsing:)), modifier(named: k.key) == nil else { return false }
            return changesDocument(Step(id: s.id, action: .key, text: s.text))
        case .press, .click:
            return !(leaves(s.target?.label) || leaves(s.target?.text) || leaves(resolvedLabel))
        case .menu:
            return !leaves(s.menu?.last)
        case .key:
            guard let k = s.text.flatMap(KeyCombo.init(parsing:)) else { return false }
            if k.modifiers.isEmpty { return !["return", "enter", "escape", "tab"].contains(k.key.lowercased()) }
            return !(k.modifiers.contains(.command) && ["s", "w"].contains(k.key.lowercased()))
        default:
            return false
        }
    }

    static func onlyFrontmost(_ c: Condition) -> Bool {
        switch c {
        case .frontmost: return true
        case .all(let cs): return cs.allSatisfy(onlyFrontmost)
        default: return false
        }
    }

    /// Whether a satisfied condition is evidence of the outcome. A UI change, a closed dialog or the app being in front are
    /// reactions, except that being in front is the whole outcome of an activation goal.
    static func provesOutcome(_ c: Condition, contract: GoalContract = GoalContract()) -> Bool {
        switch c {
        case .regionChanged, .windowGone: return false
        case .frontmost: return contract.activation != nil
        case .all(let cs), .any(let cs): return cs.contains { provesOutcome($0, contract: contract) }
        case .not(let inner):
            if case .windowAppears = inner { return false }
            if case .regionChanged = inner { return false }
            return provesOutcome(inner, contract: contract)
        default: return true
        }
    }

    /// Verbs indicating the goal asks to delete, remove, hide or clear a named item.
    static let removalVerbs = try! NSRegularExpression(
        pattern: #"(?i)\b(?:delete|remove|trash|erase|hide|clear|drop|archive|dismiss|lösch\w*|entfern\w*|ausblend\w*|حذف|مسح|إزالة)\b"#)

    /// Roles excluded from deciding an outcome via `.gone` (dismissing a dialog/window/sheet/menu is only a step on the way).
    static let nonItemGoneRoles: Set<String> = ["AXWindow", "AXSheet", "AXDialog", "AXPopover", "AXMenu", "AXTextField"]

    /// Whether a satisfied completion check shows the goal's result by itself, not only where the run got. A file written,
    /// formatting or a colour read, the goal's own obligations, a control's value and text the goal names are results.
    /// A window, element or focus that exists, the planner's own visual question, a value that names its own element, and
    /// text the run entered itself (unless the goal asks for that text to be entered) are steps on the way.
    static func decidesOutcome(_ c: Condition, contract: GoalContract, goal: String, entered: [String],
                               inputs: [String: String] = [:], initialSnapshot: Snapshot? = nil) -> Bool {
        if contract.replacement != nil { return true }
        func collapse(_ s: String) -> String { Resolver.fold(s).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        let wanted = collapse(([goal] + inputs.values).joined(separator: " "))
        func names(_ text: String, in haystack: String) -> Bool {
            !text.isEmpty && haystack.range(of: "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: text) + "(?![\\p{L}\\p{N}])",
                                            options: .regularExpression) != nil
        }
        let asksToEnter = entering.firstMatch(in: goal, range: NSRange(location: 0, length: (goal as NSString).length)) != nil
        let asksToRemove = removalVerbs.firstMatch(in: goal, range: NSRange(location: 0, length: (goal as NSString).length)) != nil
        func ownEntry(_ value: String) -> Bool {
            let v = collapse(value)
            guard !v.isEmpty, entered.map(collapse).contains(where: { $0 == v || (v.count >= 4 && names(v, in: $0)) }) else { return false }
            return !(asksToEnter && names(v, in: wanted))
        }
        func checkPart(_ part: Condition) -> Bool {
            switch part {
            case .fileExists, .fileContains, .styled, .colorIs, .regionColor, .visualMatch: return true
            case .check(let q): return q == contract.criterion
            case .frontmost: return contract.activation != nil
            case .valueEquals(let t, let v): return !ownEntry(v) && t.label.map { collapse($0) != collapse(v) } ?? true
            case .contains(_, let v): return names(collapse(v), in: wanted) && !ownEntry(v)
            case .ocrContains(_, let v): return names(collapse(v), in: wanted) && !ownEntry(v)
            case .gone(let t):
                // Strict 4-gate `.gone` acceptance: never self-certifies dialog/window/sheet dismissal or bare refs.
                guard asksToRemove, let initial = initialSnapshot else { return false }
                let label: String? = t.label ?? {
                    if case .element(let fp)? = t.anchor { return fp.item ?? fp.names.first(where: { !$0.isEmpty }) }
                    return nil
                }()
                guard let label = label.map(collapse), !label.isEmpty else { return false }
                let role: String? = t.role ?? {
                    if case .element(let fp)? = t.anchor { return fp.role }
                    return nil
                }()
                guard let role, !nonItemGoneRoles.contains(role) else { return false }
                guard names(label, in: wanted) else { return false }
                return WaitHub.firstElement(t, initial) != nil
            case .all(let cs), .any(let cs):
                return cs.contains(where: checkPart)
            default: return false
            }
        }
        return c.parts.contains(where: checkPart)
    }

    /// Words of a goal that asks for text to be entered: "type …", "a new note with …".
    static let entering = try! NSRegularExpression(
        pattern: #"(?i)\b(type|typed|typing|enter|write|input|fill|paste|insert|put|add|set|change|rename|replace|with|tippe\w*|schreib\w*|eingeben|gib|füge\w*|trage\w*|ändere\w*|benenne\w*|ersetze\w*|mit)\b"#)

    /// The question the screen is asked when the planner's checks show only a step on the way.
    static func resultQuestion(_ goal: String) -> String {
        let task = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        return "The task is: \"\(task.count > 400 ? String(task.prefix(400)) + "…" : task)\". Does this window show the result the task asks for, already achieved? A step on the way to it (a search typed, a pane or an app opened) is not the result."
    }

    static let resultNotShown = "the screen does not show the goal's result"
    static let resultShownDescription = "the screen shows the goal's result"

    /// Whether a completion check compares an answer: a value the goal itself does not contain (a computed result).
    static func checksAnswer(_ done: Condition?, goal: String) -> Bool {
        let g = Resolver.fold(goal)
        return (done?.parts ?? []).contains { part in
            if case .valueEquals(_, let v) = part { return !Resolver.fold(v).isEmpty && !g.contains(Resolver.fold(v)) }
            return false
        }
    }

    /// Whether the goal asks for something the app shows. Quoted text is what the goal types or names, never its request;
    /// "report" asks only as a verb ("report the total", "…, then report back"), not as a noun ("the quarterly report").
    public static func asksForInformation(_ goal: String) -> Bool {
        let text = goal.replacingOccurrences(of: #""[^"\n]*"|“[^”\n]*”|„[^“\n]*“|‘[^’\n]*’|(?<![\p{L}\d])'[^'\n]*'(?![\p{L}\d])"#, with: " ",
                                             options: .regularExpression)
        let asks = #"\b(tell me|what is|what's|what are|how many|how much|read (out|me)|show me|sag mir|nenne|wie viel|wie viele|was ist|teile mir)\b|\?"#
        let reports = #"(^|[.;:!?]\s*|\b(and|then)\s+)report\b|\breport\s+(back|to me|the|its|their|it|them|how|what|which|whether|who|where|when|why)\b"#
        return [asks, reports].contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// The texts the focused window shows (labels and values of static texts), compact enough to quote back.
    func shownText(_ app: AppRef) async -> String? {
        guard let snap = try? await desktop.snapshot(app, options: SnapshotOptions(allWindows: false)) else { return nil }
        var seen = Set<String>()
        let texts = snap.elements.filter { ["AXStaticText", "AXTextField", "AXTextArea"].contains($0.role) }
            .compactMap { ($0.value ?? $0.title)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .map { String($0.unicodeScalars.filter { !"\u{200E}\u{200F}".unicodeScalars.contains($0) }) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !texts.isEmpty else { return nil }
        // Where the answer is shown: the window by title and place, and whether it can be seen at all.
        var out = ""
        if let w = snap.windows.first(where: \.isFocused) ?? snap.windows.first {
            let place: String = w.frame.map { " at \($0.compact)" } ?? ""
            var state = ""
            if w.placement == .hidden { state = " (not shown while the app is in the background)" }
            if w.placement == .otherSpace { state = " (on another Space)" }
            out = "in window \"\(w.title)\"\(place)\(state), "
        }
        out += "the app shows: "
        for t in texts.prefix(40) {
            let quoted = "\"" + String(t.prefix(200)) + "\""
            if out.count + quoted.count > 1200 { break }
            out += (out.hasSuffix(": ") ? "" : ", ") + quoted
        }
        return out
    }

    static func isStyleCheck(_ c: Condition) -> Bool {
        switch c {
        case .styled: return true
        case .all(let cs): return !cs.isEmpty && cs.allSatisfy(isStyleCheck)
        default: return false
        }
    }

    /// A failure of the visual judge itself (a rejected key, an outage, a timeout), not of what the screen shows.
    static func visualFailure(_ text: String) -> Bool {
        ["visual check unavailable", "no visual choice", "OpenRouter rejected the API key", "OPENROUTER_API_KEY not found",
         "model unavailable:", "model call timed out: judge", "model call timed out: decisions"].contains { text.contains($0) }
    }

    /// An escalating handler is for a dialog that asks about an irreversible step (a window appearing, a sheet, a
    /// "Replace" or "Delete" button); one that escalates on ordinary content ("the word was found") stops nothing real.
    static func handlerApplies(_ h: Handler) -> Bool {
        guard h.steps.contains(where: { $0.action == .escalate }) else { return true }
        func dialogLike(_ c: Condition) -> Bool {
            switch c {
            case .windowAppears: return true
            case .exists(let t):
                return ["AXSheet", "AXDialog", "AXWindow"].contains(t.role ?? "") || [t.label, t.text].compactMap { $0 }.contains { SafetyGate.match($0) != nil }
            case .all(let cs), .any(let cs): return cs.contains(where: dialogLike)
            default: return false
            }
        }
        return dialogLike(h.when)
    }

    /// True when `c` watches for a sheet or dialog element that can be checked against the current snapshot before a step.
    static func isSheetOrDialogHandler(_ c: Condition) -> Bool {
        switch c {
        case .exists(let t): return ["AXSheet", "AXDialog"].contains(t.role ?? "")
        case .all(let cs), .any(let cs): return cs.contains(where: isSheetOrDialogHandler)
        default: return false
        }
    }
}
