import Foundation

/// What changed between two snapshots of one app, as text for a caller that has seen the first: what appeared, what
/// now reads differently (with what it showed before) and what is gone. Elements and windows are matched by ref, so
/// both snapshots must come from a desktop whose refs keep naming the same thing; a ref whose role differs counts as
/// one element gone and another new.
public enum ObservationDiff {
    /// Most changed or new lines of one window before the window is shown whole instead.
    static let lineLimit = 40
    static let goneLimit = 12

    /// What an observation says of an element, apart from where it is: a moved window changes every frame in it.
    struct Face: Equatable {
        var role: String
        var label: String?
        var value: String?
        var shown: String?
        var enabled: Bool
        var selected: Bool
        var hiddenRows: Int?

        init(_ el: UIElement) {
            role = el.role
            label = el.label
            value = el.value
            shown = el.visibleText
            enabled = el.enabled
            selected = el.selected
            hiddenRows = el.hiddenRows
        }
    }

    /// The most a window shown whole may take (≈ 4 characters per token).
    static let wholeWindowTokens = 2000
    /// From this many controls that only became enabled or disabled, they are told in one line.
    static let enabledGroup = 4

    /// What a report of changes says, and the refs it shows its reader.
    public struct Report: Sendable {
        public var text: String
        /// Whether the two snapshots show the same. Never true of a snapshot that was cut.
        public var unchanged: Bool
        public var refs: Set<String>
    }

    /// The changes as text, or nil when they cannot be listed: they would not fit `tokenBudget` (≈ 4 characters per
    /// token), or the first snapshot was cut, so that nothing can be called new against it. The caller then shows the
    /// whole observation instead.
    ///
    /// Lines read as a diff does: `-` what is gone, `~` what reads differently now (with what it showed before), `+`
    /// what is new, written as an observation writes it (a table's new rows as rows) under unmarked lines that say
    /// where it is. The focused window's changes come first; another window's follow its own header. A window that
    /// is new, or whose elements are read for the first time, or of which more changed than a list can tell, is
    /// shown whole. An element counts as shown when a line of the observation stands for it, before or after.
    /// A second snapshot that was cut proves nothing absent: nothing is then reported as gone, and nothing as closed
    /// when the app did not answer.
    public static func report(from before: Snapshot, to after: Snapshot, renderer: ObservationRenderer = ObservationRenderer(),
                              language: String? = nil, tokenBudget: Int = 3000) -> Report? {
        guard !before.truncated, !before.unanswered else { return nil }
        let cut = after.truncated || after.unanswered
        var lines: [String] = []
        var shownRefs = Set<String>()
        let oldWindows = Dictionary(before.windows.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
        let newWindows = Dictionary(after.windows.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
        func same(_ a: WindowInfo, _ b: WindowInfo) -> Bool { a.windowId == nil || b.windowId == nil || a.windowId == b.windowId }
        let openedRefs = Set(after.windows.filter { w in oldWindows[w.ref].map { !same($0, w) } ?? true }.map(\.ref))
        // An app that did not answer lists none of the windows it has: only an answered list tells that one is gone.
        if !after.unanswered {
            for w in before.windows where newWindows[w.ref].map({ !same(w, $0) }) ?? true { lines.append("- window \(w.ref) \"\(w.title)\" closed") }
        }

        // The buttons of a title bar come and go with the window's key state, which every run changes and hands back.
        let controls = Set(before.elements.filter { Self.isWindowControl($0, in: before) }.map(\.ref))
            .union(after.elements.filter { Self.isWindowControl($0, in: after) }.map(\.ref))
        // What a changed element shows now is told without where it is: the caller has its place already.
        let compact = renderer.compact
        let maxWholeWindowTokens = compact ? 1000 : wholeWindowTokens
        let maxDiffLines = compact ? 25 : lineLimit
        let maxGoneLines = compact ? 8 : goneLimit
        var placeless = renderer
        placeless.includeFrames = false
        var whole = renderer
        whole.tokenBudget = min(renderer.tokenBudget, maxWholeWindowTokens)
        whole.menuTokenBudget = 0
        let old = Dictionary(before.elements.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
        let now = Dictionary(after.elements.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
        let oldByWindow = Dictionary(grouping: before.elements.filter { !controls.contains($0.ref) }) { $0.windowRef ?? "" }
        let nowByWindow = Dictionary(grouping: after.elements.filter { !controls.contains($0.ref) }) { $0.windowRef ?? "" }
        var cachedOrder: [UIElement]?
        func readingOrder() -> [UIElement] {
            if let cachedOrder { return cachedOrder }
            let computed = Self.readingOrder(after)
            cachedOrder = computed
            return computed
        }
        var told = Set<String>()
        var wholeWindows = Set<String>()

        func notes(_ w: WindowInfo) -> [String] {
            guard let was = oldWindows[w.ref], !openedRefs.contains(w.ref) else { return [] }
            var notes: [String] = []
            if was.title != w.title { notes.append("was \"\(was.title)\"") }
            if was.isFocused != w.isFocused { notes.append(w.isFocused ? "now focused" : "no longer focused") }
            if was.placement != w.placement { notes.append(Self.placed(w.placement)) }
            return notes
        }
        // A window as an observation shows it: its structure says more than a list of additions.
        func shownWhole(_ w: WindowInfo, mark: String, _ notes: [String]) {
            var part = after
            part.windows = [w]
            part.elements = after.elements.filter { $0.windowRef == w.ref }
            let rendered = whole.rendered(part, language: language)
            let text = rendered.text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().map(String.init)
            lines.append(mark + " " + (text.first ?? "window \(w.ref) \"\(w.title)\"") + " (" + notes.joined(separator: ", ") + ")")
            lines.append(contentsOf: text.dropFirst())
            shownRefs.formUnion(rendered.refs)
            wholeWindows.insert(w.ref)
        }

        // The window in use first: its lines need no header to say where they are.
        let windows = after.windows.filter(\.isFocused) + after.windows.filter { !$0.isFocused }
        for w in windows {
            if openedRefs.contains(w.ref) {
                shownWhole(w, mark: "+", ["new"])
                continue
            }
            let was = oldWindows[w.ref]
            // A window listed by its header before (another document) and read now is new to the caller in all it
            // holds; one no longer read tells nothing about what it held.
            if w.walked, was?.walked == false {
                shownWhole(w, mark: "~", notes(w) + [compact ? "first read" : "its elements are listed for the first time"])
                continue
            }
            guard w.walked, let was, was.walked else {
                let notes = notes(w)
                if !notes.isEmpty {
                    lines.append("~ window \(w.ref) \"\(w.title)\" (\(notes.joined(separator: ", ")))")
                    shownRefs.insert(w.ref)
                }
                continue
            }

            // Lossless per-window unchanged fast-path: skip tree walks when title/focus/placement and all element
            // refs, parents, focus states and visible Faces match identically.
            if notes(w).isEmpty {
                let oldEls = oldByWindow[w.ref] ?? []
                let newEls = nowByWindow[w.ref] ?? []
                if oldEls.count == newEls.count,
                   zip(oldEls, newEls).allSatisfy({ a, b in
                       a.ref == b.ref && a.parentRef == b.parentRef && a.focused == b.focused && Face(a) == Face(b)
                   }) {
                    continue
                }
            }

            // An element is shown when a line stands for it: before, for what it was; after, for what it is.
            let entries = renderer.lines(of: w, in: after)
            let covered = Set(entries.flatMap(\.refs))
            let coveredBefore = Set(renderer.lines(of: was, in: before).flatMap(\.refs))
            func listed(_ el: UIElement) -> Bool { (covered.contains(el.ref) || el.focused) && !controls.contains(el.ref) }
            func listedBefore(_ el: UIElement) -> Bool { (coveredBefore.contains(el.ref) || el.focused) && !controls.contains(el.ref) }
            let inWindowNow = readingOrder().filter { $0.windowRef == w.ref }
            let inWindow = before.elements.filter { $0.windowRef == w.ref }
            var added: [UIElement] = [], changed: [(was: UIElement, now: UIElement)] = []
            // Every element of the window that is new, listed by a line of its own or by its row's.
            var fresh = Set<String>()
            for el in inWindowNow {
                if let was = old[el.ref], was.role == el.role {
                    // What was shown and shows nothing now (a message that was cleared) has no line left, and changed.
                    if listed(el) || listedBefore(was), Face(was) != Face(el) { changed.append((was, el)) }
                } else if !controls.contains(el.ref) {
                    fresh.insert(el.ref)
                    if listed(el) { added.append(el) }
                }
            }
            // Virtualized/culled containers (hiddenRows > 0 before or after) drop off-viewport rows on scroll:
            // never report their disappeared children as `- gone` while the container itself still exists.
            let culledContainers = Set(
                inWindow.filter { ($0.hiddenRows ?? 0) > 0 }.map(\.ref)
                + inWindowNow.filter { ($0.hiddenRows ?? 0) > 0 }.map(\.ref)
            )
            func culledAncestor(_ el: UIElement) -> String? {
                guard !culledContainers.isEmpty else { return nil }
                var ref = el.parentRef
                var seen = Set<String>()
                while let r = ref, seen.insert(r).inserted {
                    if culledContainers.contains(r), now[r] != nil { return r }
                    ref = old[r]?.parentRef
                }
                return nil
            }
            // Of what is gone, the outermost element stands for what was inside it (a sheet for its fields and buttons).
            // What a row held is told by the row's line as long as the row is there.
            var gone: [(UIElement, inside: Int)] = []
            var goneRefs = Set<String>()
            var culledOutByContainer: [String: Int] = [:]
            func inLastingRow(_ el: UIElement) -> Bool {
                var ref = el.parentRef
                var seen = Set<String>()
                while let r = ref, seen.insert(r).inserted, let p = old[r] {
                    if p.role == "AXRow", now[r]?.role == "AXRow" { return true }
                    ref = p.parentRef
                }
                return false
            }
            if !cut {
                for el in inWindow {
                    if let still = now[el.ref], still.role == el.role { continue }
                    if inLastingRow(el) { continue }
                    if let container = culledAncestor(el) {
                        culledOutByContainer[container, default: 0] += 1
                        continue
                    }
                    goneRefs.insert(el.ref)
                }
            }
            for el in inWindow where goneRefs.contains(el.ref) {
                var above = el.parentRef
                var covered = false
                var seen = Set<String>()
                while let p = above, seen.insert(p).inserted {
                    if goneRefs.contains(p) { covered = true; break }
                    above = old[p]?.parentRef
                }
                if covered {
                    if let i = gone.indices.last(where: { Self.holds(gone[$0].0, el, in: old) }) { gone[i].inside += listedBefore(el) ? 1 : 0 }
                } else if listedBefore(el) || el.childCount > 0 {
                    gone.append((el, 0))
                }
            }
            // An app that builds a view anew hands out new elements for what it showed before. A new element and a gone
            // one that are the only ones of their role and name in their window, before and after, are one control: it
            // is told as changed, with the ref it had, so the caller goes on with the new one.
            func name(_ el: UIElement) -> String? {
                // A text that states no name is the text it shows.
                let label = el.label ?? (el.role == "AXStaticText" ? el.value ?? "" : ""), id = el.identifier ?? ""
                guard !(label.isEmpty && id.isEmpty) else { return nil }
                return [el.role, el.subrole ?? "", label, id].joined(separator: "\u{1F}")
            }
            var namedBefore: [String: Int] = [:], namedNow: [String: Int] = [:]
            for el in inWindow { if let n = name(el) { namedBefore[n, default: 0] += 1 } }
            for el in inWindowNow { if let n = name(el) { namedNow[n, default: 0] += 1 } }
            let goneListed = inWindow.filter { goneRefs.contains($0.ref) && listedBefore($0) }
            var goneByName: [String: UIElement] = [:]
            for el in goneListed { if let n = name(el) { goneByName[n] = el } }
            var replacedBy: [String: UIElement] = [:]
            var silent = Set<String>(), accounted = Set<String>()
            for el in added {
                guard let n = name(el), namedBefore[n] == 1, namedNow[n] == 1, let was = goneByName[n] else { continue }
                accounted.insert(was.ref)
                // A text or picture built anew that shows what it showed is no news: nothing acts on it by its ref.
                if el.isInteractive || Face(was) != Face(el) || !["AXStaticText", "AXImage"].contains(el.role) {
                    replacedBy[el.ref] = was
                } else {
                    silent.insert(el.ref)
                }
            }
            // What is told as replaced is not told as gone, nor counted inside what is.
            gone = gone.compactMap { entry in
                if accounted.contains(entry.0.ref) { return nil }
                let inside = goneListed.filter { $0.ref != entry.0.ref && !accounted.contains($0.ref) && Self.holds(entry.0, $0, in: old) }
                // A bare container that held one thing is told as that thing.
                if !listedBefore(entry.0), inside.count == 1 { return (inside[0], 0) }
                return (entry.0, inside.count)
            }
            gone.removeAll { !listedBefore($0.0) && $0.inside == 0 }

            var body: [String] = []
            var bodyTold = Set<String>()
            // A row that was selected or deselected says so for its cells; controls that all became usable, or all
            // stopped being so (a sheet came or went), are told together.
            let reselected = Set(changed.filter { $0.now.role == "AXRow" && $0.was.selected != $0.now.selected }.map(\.now.ref))
            func inReselectedRow(_ el: UIElement) -> Bool {
                var ref = el.parentRef
                var seen = Set<String>()
                while let r = ref, seen.insert(r).inserted {
                    if reselected.contains(r) { return true }
                    ref = now[r]?.parentRef
                }
                return false
            }
            func differsOnly(_ a: UIElement, _ b: UIElement, in key: WritableKeyPath<Face, Bool>) -> Bool {
                var x = Face(a)
                x[keyPath: key] = Face(b)[keyPath: key]
                return x == Face(b)
            }
            let rowLines = Dictionary(entries.compactMap { e in e.row ? e.refs.first.map { ($0, e.text) } : nil }, uniquingKeysWith: { a, _ in a })
            let switched = changed.filter { differsOnly($0.was, $0.now, in: \.enabled) }.map(\.now)
            var groups: [String] = []
            var grouped = Set<String>()
            for (group, state) in [(switched.filter(\.enabled), "enabled"), (switched.filter { !$0.enabled }, "disabled")] where group.count >= enabledGroup {
                groups.append("~ \(group.count) controls are \(state) now: " + group.prefix(24).map(\.ref).joined(separator: " ")
                              + (group.count > 24 ? " …" : ""))
                grouped.formUnion(group.map(\.ref))
                bodyTold.formUnion(group.prefix(24).map(\.ref))
            }
            var single: [String] = []
            for (was, el) in changed where !grouped.contains(el.ref) {
                if el.role != "AXRow", differsOnly(was, el, in: \.selected), inReselectedRow(el) { continue }
                let shift = culledOutByContainer[el.ref].map { $0 > 0 ? "; viewport shifted" : "" } ?? ""
                if compact, el.role != "AXRow",
                   was.label == el.label, was.visibleText == el.visibleText, was.enabled == el.enabled,
                   was.selected == el.selected, was.hiddenRows == el.hiddenRows, was.value != el.value {
                    let roleToken = ObservationRenderer.shortRole(el.role)
                    let lbl = el.label.map { " \"\(ObservationRenderer.clip($0, 48))\"" } ?? ""
                    let oldV = ObservationRenderer.clip(was.value ?? "", 48)
                    let newV = ObservationRenderer.clip(el.value ?? "", 48)
                    single.append("~ \(el.ref) \(roleToken)\(lbl) \"\(oldV)\"→\"\(newV)\"\(shift)")
                } else {
                    // A table's row is told by its line, which shows what is in it.
                    let shows = (el.role == "AXRow" ? rowLines[el.ref] : nil).map { $0.trimmingCharacters(in: .whitespaces) } ?? placeless.describe(el)
                    single.append("~ " + shows + " (" + Self.difference(was, el) + shift + ")")
                }
                bodyTold.insert(el.ref)
            }
            for (ref, count) in culledOutByContainer.sorted(by: { $0.key < $1.key }) where count > 0 && !bodyTold.contains(ref) {
                guard let container = now[ref] else { continue }
                let hidden = container.hiddenRows ?? 0
                let note = hidden > 0 ? "viewport shifted; \(hidden) rows out of view" : "viewport shifted"
                single.append("~ " + placeless.describe(container) + " (\(note))")
                bodyTold.insert(ref)
            }

            // What is new, as the observation lists it, under the lines that say where it is. A row is new when its
            // own element is; one that got new cells is the row it was, told with what it holds now.
            var selected = [Bool](repeating: false, count: entries.count)
            var rebuilt: [Int] = []
            for (i, e) in entries.enumerated() {
                let news = e.refs.filter { fresh.contains($0) && !silent.contains($0) }
                guard !news.isEmpty else { continue }
                if e.row, let first = e.refs.first, !fresh.contains(first) {
                    if !bodyTold.contains(first) { rebuilt.append(i) }
                } else {
                    selected[i] = true
                }
            }
            var context = [Bool](repeating: false, count: entries.count)
            for i in entries.indices where selected[i] {
                var above = entries[i].parent
                while let a = above, !selected[a], !context[a] {
                    context[a] = true
                    above = entries[a].parent
                }
            }
            for i in rebuilt {
                single.append("~ " + entries[i].text.trimmingCharacters(in: .whitespaces) + " (its cells were built anew)")
                bodyTold.formUnion(entries[i].refs)
            }
            var tree: [String] = []
            var news = 0
            let indentDrop = compact ? 1 : 2
            let contextPad = compact ? " " : "  "
            for i in entries.indices where selected[i] || context[i] {
                let rawText = entries[i].text
                let text = rawText.count >= indentDrop ? String(rawText.dropFirst(indentDrop)) : rawText
                bodyTold.formUnion(entries[i].refs)
                guard selected[i] else { tree.append(contextPad + text); continue }
                news += 1
                if let ref = entries[i].refs.first, let was = replacedBy[ref], let el = now[ref] {
                    let difference = Face(was) == Face(el) ? "" : ", " + Self.difference(was, el)
                    tree.append("~ " + text + " (replaces \(was.ref)\(difference))")
                } else {
                    tree.append("+ " + text)
                }
            }

            let header = notes(w)
            if news > maxDiffLines || single.count > maxDiffLines {
                shownWhole(w, mark: "~", header + [compact ? "re-rendered" : "much of it changed; as it is now"])
                continue
            }
            body.append(contentsOf: single)
            body.append(contentsOf: groups)
            body.append(contentsOf: tree)
            for (el, inside) in gone.prefix(maxGoneLines) {
                let role: String
                if compact {
                    role = ObservationRenderer.shortRole(el.role)
                } else {
                    role = el.role + (el.subrole.flatMap { $0 == "AXUnknown" ? nil : "/" + $0.replacingOccurrences(of: "AX", with: "") } ?? "")
                }
                let shown = el.label ?? (el.role == "AXStaticText" ? el.value.flatMap { $0.isEmpty ? nil : $0 } : nil)
                let insideText = inside > 0 ? (compact ? " (+\(inside) inside)" : " and \(inside) element\(inside == 1 ? "" : "s") in it") : ""
                body.append("- \(el.ref) \(role)" + (shown.map { " \"\(ObservationRenderer.clip($0, compact ? 48 : 60))\"" } ?? "") + insideText)
            }
            if gone.count > maxGoneLines { body.append("- and \(gone.count - maxGoneLines) more gone") }

            if !header.isEmpty {
                lines.append("~ window \(w.ref) \"\(w.title)\" (\(header.joined(separator: ", ")))")
                shownRefs.insert(w.ref)
            } else if !body.isEmpty, !w.isFocused {
                lines.append("in window \(w.ref) \"\(w.title)\":")
                shownRefs.insert(w.ref)
            }
            lines.append(contentsOf: body)
            told.formUnion(bodyTold)
        }
        shownRefs.formUnion(told)

        if before.focusedRef != after.focusedRef {
            if let ref = after.focusedRef, let el = now[ref] {
                // An element just listed as new or changed, or in a window shown whole, already shows its focus.
                if !(el.windowRef.map(wholeWindows.contains) ?? false), !told.contains(ref) {
                    lines.append("focus: " + renderer.describe(el))
                    shownRefs.insert(ref)
                }
            } else if before.focusedRef != nil, !cut {
                lines.append(compact ? "focus: none" : "focus: no element has the keyboard")
            }
        }

        // What the app draws itself (a window without exposed content, a canvas) changes without a line here: its absence
        // is no unchanged screen.
        let compared = Set(after.windows.filter { w in oldWindows[w.ref].map { same($0, w) && $0.walked && w.walked } ?? false }.map(\.ref))
        let drawnWindows = ObservationRenderer.drawnWindows(after).filter(compared.contains)
        let canvases = ObservationRenderer.canvases(after).filter { ref in now[ref]?.windowRef.map(compared.contains) ?? false }.sorted()
        let drawn = !drawnWindows.isEmpty || !canvases.isEmpty
        let unchanged = lines.isEmpty && !cut && !drawn
        if lines.isEmpty {
            if compact {
                lines.append(cut ? "no change (truncated)" : drawn ? "no change in AX (canvas not diffed)" : "no change")
            } else {
                lines.append(cut ? "no change in what could be read of the app" : drawn ? "no change in what the app exposes to accessibility" : "no change in what the app shows")
            }
        }
        if !drawnWindows.isEmpty {
            let named = drawnWindows.map { "window \($0)" }.joined(separator: ", ")
            lines.append(compact ? "(canvas \(named) not diffed; image:true)"
                         : "(the content of \(named) is drawn by the app and not exposed to accessibility: what changed there is not compared; a picture shows it)")
            shownRefs.formUnion(drawnWindows)
        } else if !canvases.isEmpty {
            lines.append(compact ? "(\(canvases.joined(separator: ", ")) [canvas] not diffed; image:true)"
                         : "(\(canvases.joined(separator: ", ")) [canvas] is drawn by the app: what changed in it is not compared; a picture shows it)")
            shownRefs.formUnion(canvases)
        }
        if after.unanswered {
            lines.append(compact ? "(unanswered; nothing reported gone)"
                         : "(the app did not answer in time: what is missing here may still be there, and nothing is reported as gone or closed)")
        } else if after.truncated {
            lines.append(compact ? "(truncated; nothing reported gone)"
                         : "(the app's tree was read up to a limit: elements beyond it are not compared, and nothing is reported as gone)")
        }
        let text = lines.joined(separator: "\n")
        return text.count > tokenBudget * 4 ? nil : Report(text: text, unchanged: unchanged, refs: shownRefs)
    }

    /// `report` as its text and whether nothing changed.
    public static func render(from before: Snapshot, to after: Snapshot, renderer: ObservationRenderer = ObservationRenderer(),
                              language: String? = nil, tokenBudget: Int = 3000) -> (text: String, unchanged: Bool)? {
        report(from: before, to: after, renderer: renderer, language: language, tokenBudget: tokenBudget).map { ($0.text, $0.unchanged) }
    }

    static let windowButtons: Set<String> = ["AXCloseButton", "AXZoomButton", "AXMinimizeButton", "AXFullScreenButton"]

    /// What a title bar holds besides the app's own controls: the window's close, minimize and zoom buttons, the one
    /// menu button that stands for them while the window is key, and the title's text and icon, which the window's
    /// own line tells. All are direct children of the window, in the strip of its title bar.
    static func isWindowControl(_ el: UIElement, in s: Snapshot) -> Bool {
        guard el.parentRef == nil, ["AXButton", "AXMenuButton", "AXStaticText", "AXImage"].contains(el.role) else { return false }
        if let sub = el.subrole, windowButtons.contains(sub) { return true }
        guard let f = el.frame, let w = el.windowRef.flatMap({ s.window($0) })?.frame, f.maxY <= w.minY + 44 else { return false }
        switch el.role {
        case "AXMenuButton": return f.maxX <= w.minX + 100
        case "AXStaticText", "AXImage": return true
        default: return false
        }
    }

    /// Whether `outer` is `inner` or one of the elements it lies in.
    static func holds(_ outer: UIElement, _ inner: UIElement, in elements: [String: UIElement]) -> Bool {
        var ref: String? = inner.ref
        var seen = Set<String>()
        while let r = ref, seen.insert(r).inserted {
            if r == outer.ref { return true }
            ref = elements[r]?.parentRef
        }
        return false
    }

    /// What an element showed before, for the parts that differ now.
    static func difference(_ was: UIElement, _ el: UIElement) -> String {
        var parts: [String] = []
        if was.label != el.label { parts.append(was.label.map { "was \"\(ObservationRenderer.clip($0, 60))\"" } ?? "had no name") }
        if was.value != el.value { parts.append("was value=\"\(ObservationRenderer.clip(was.value ?? "", 80))\"") }
        if was.visibleText != el.visibleText, let t = was.visibleText { parts.append("was text\"\(ObservationRenderer.clip(t, 60))\"") }
        if was.enabled != el.enabled { parts.append(was.enabled ? "was enabled" : "was disabled") }
        if was.selected != el.selected { parts.append(was.selected ? "was selected" : "was not selected") }
        if was.hiddenRows != el.hiddenRows { parts.append("had \(was.hiddenRows ?? 0) rows out of view") }
        return parts.isEmpty ? "changed" : parts.joined(separator: ", ")
    }

    static func placed(_ p: WindowInfo.Placement?) -> String {
        switch p {
        case .otherSpace?: return "now on another Space"
        case .hidden?: return "now hidden"
        case .unlisted?: return "no longer listed by the app"
        case nil: return "now shown"
        }
    }

    /// The snapshot's elements window by window, each element before what lies in it.
    static func readingOrder(_ s: Snapshot) -> [UIElement] {
        let tree = ObservationRenderer.Tree(s)
        var out: [UIElement] = []
        out.reserveCapacity(s.elements.count)
        var placed = Set<Int>()
        for w in s.windows {
            for root in tree.roots[w.ref] ?? [] {
                for i in [root] + tree.descendants(of: root) where placed.insert(i).inserted { out.append(tree.elements[i]) }
            }
        }
        // An element whose window the snapshot does not list still counts.
        for i in tree.elements.indices where !placed.contains(i) { out.append(tree.elements[i]) }
        return out
    }
}
