import Foundation

extension ObservationRenderer {
    /// The part of the budget controls keep when the content alone would use all of it (a long page must not hide
    /// the toolbar that navigates it).
    static let chromeShare = 0.3

    /// Minimum contiguous run of homogeneous leaf siblings under a container before folding.
    static let foldRunThreshold = 8
    /// Maximum inline `[+N collapsed in eX]` summaries per window.
    static let maxCollapseNotes = 8

    /// One line of an observation: its text, the elements it stands for (a row's line stands for the row and its
    /// cells) and the line it is listed under.
    struct Line {
        var text: String
        var refs: [String]
        var parent: Int?
        /// A table's row, told with its cells.
        var row = false
    }

    func selectEntries(_ entries: [Entry], used: inout Int, budgetChars: Int) -> [Bool] {
        var chosen = [Bool](repeating: false, count: entries.count)
        func take(_ candidates: [Int], limit: Int) {
            for i in candidates where !chosen[i] {
                var chain = [i]
                var above = entries[i].parent
                while let a = above, !chosen[a] {
                    chain.append(a)
                    above = entries[a].parent
                }
                let cost = chain.reduce(0) { $0 + entries[$1].text.count + 1 }
                guard used + cost - 1 <= limit else { continue }
                for line in chain { chosen[line] = true }
                used += cost
            }
        }
        func bySalience(_ a: Int, _ b: Int) -> Bool {
            (entries[a].windowOrder, entries[a].distance, a) < (entries[b].windowOrder, entries[b].distance, b)
        }

        let t0 = entries.indices.filter { entries[$0].rank == 0 }.sorted(by: bySalience)
        let t2 = entries.indices.filter { entries[$0].rank == 2 }.sorted(by: bySalience)
        let t3Front = entries.indices.filter { entries[$0].rank == 3 && !entries[$0].behind }.sorted(by: bySalience)
        let t3Behind = entries.indices.filter { entries[$0].rank == 3 && entries[$0].behind }.sorted(by: bySalience)

        // Spatially stratify T1 interactive landmarks round-robin across window quadrants so all corners stay visible.
        var byQuad: [[Int]] = Array(repeating: [], count: 4)
        for i in entries.indices where entries[i].rank == 1 {
            byQuad[entries[i].quadrant & 3].append(i)
        }
        for q in 0..<4 { byQuad[q].sort(by: bySalience) }
        var t1: [Int] = []
        let maxBucket = byQuad.map(\.count).max() ?? 0
        for round in 0..<maxBucket {
            let slice = (0..<4).compactMap { round < byQuad[$0].count ? byQuad[$0][round] : nil }.sorted(by: bySalience)
            t1.append(contentsOf: slice)
        }

        let t1Cost = t1.reduce(0) { $0 + entries[$1].text.count + 1 }
        let reserve = min(t1Cost, Int(Double(budgetChars) * Self.chromeShare))
        take(t0, limit: budgetChars)
        take(t2, limit: max(used, budgetChars - reserve))
        take(t1, limit: budgetChars)
        take(t2, limit: budgetChars)
        take(t3Front, limit: budgetChars)
        take(t3Behind, limit: budgetChars)
        return chosen
    }

    // MARK: Lines

    struct PaletteItem {
        var role: String
        var ref: String
        var label: String
        var on: Bool
    }

    struct Entry {
        var text: String
        var indent: Int
        var window: String
        var windowOrder: Int
        /// 0: focus, sheets, canvases, selected rows. 1: spatially stratified interactive landmarks.
        /// 2: content (tables, text, web pages). 3: non-interactive chrome & elements behind a sheet or dialog.
        var rank: Int
        /// Window quadrant (0..3) used to stratify T1 interactive landmarks.
        var quadrant: Int
        /// True when the element lies behind a sheet or a blocking dialog.
        var behind: Bool
        /// How far the element is from the focused one.
        var distance: Double
        /// The line this one is listed under.
        var parent: Int?
        /// The elements the line stands for (empty for folded-run summaries).
        var refs: [String] = []
        var row = false
        /// Eligible leaf control for compact inline palette packing.
        var paletteItem: PaletteItem? = nil
    }

    /// One rendering: walks each window's tree in reading order and collects its lines with their importance.
    struct Pass {
        let renderer: ObservationRenderer
        let snapshot: Snapshot
        let tree: Tree
        let windows: [String: WindowInfo]
        let canvases: Set<Int>
        let browser: Set<String>
        let behindSheet: Set<String>
        let sheetWindows: Set<String>
        let blocking: String?
        let foldSiblings: Bool
        let expandParentRef: String?
        /// The focused element and everything it is in.
        let focusPath: Set<Int>
        let focusFrame: (window: String, frame: ScreenRect)?
        /// The places and file lists of native file panels, which are not listed, and what is said instead, by window.
        let panelBrowsers: Set<Int>
        let panelHints: [String: String]
        /// Title-bar window controls and duplicate labels precomputed for compact pruning.
        let windowControls: Set<String>
        let adjacentLabels: [String: Set<String>]
        let ambiguousLabels: Set<String>
        var entries: [Entry] = []
        var offscreenByWindow: [String: Int] = [:]
        var hasFoldedContainers = false
        private var window = ""
        private var windowOrder = 0
        private var done: Set<Int> = []
        private var consumed: Set<Int> = []
        private var deferred: Set<Int> = []

        init(renderer: ObservationRenderer, snapshot: Snapshot, blocking: String?, foldSiblings: Bool = true, expandParentRef: String? = nil) {
            let tree = Tree(snapshot)
            self.renderer = renderer
            self.snapshot = snapshot
            self.blocking = blocking
            self.tree = tree
            self.foldSiblings = foldSiblings
            self.expandParentRef = expandParentRef
            windows = Dictionary(snapshot.windows.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
            canvases = ObservationRenderer.canvases(tree, windows: snapshot.windows)
            browser = ObservationRenderer.browserControls(snapshot)
            behindSheet = Resolver.blockedBySheet(snapshot)
            sheetWindows = Set(snapshot.elements.filter { $0.role == "AXSheet" }.compactMap(\.windowRef))
            let focused = snapshot.focusedRef.flatMap { tree.position[$0] } ?? tree.elements.firstIndex(where: \.focused)
            focusPath = Set(focused.map { [$0] + tree.ancestors(of: $0) } ?? [])
            focusFrame = focused.flatMap { i in
                guard let w = tree.elements[i].windowRef, let f = tree.elements[i].frame else { return nil }
                return (w, f)
            }
            (panelBrowsers, panelHints) = ObservationRenderer.filePanels(tree, snapshot: snapshot, compact: renderer.compact)
            if renderer.compact {
                var wc = Set<String>()
                var adj: [String: Set<String>] = [:]
                var counts: [String: Int] = [:]
                for el in snapshot.elements {
                    if ObservationDiff.isWindowControl(el, in: snapshot) { wc.insert(el.ref) }
                    let w = el.windowRef ?? ""
                    if el.isInteractive {
                        if let nl = el.nearbyLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !nl.isEmpty {
                            adj[w, default: []].insert(nl.lowercased())
                        }
                        if let rl = el.rowLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !rl.isEmpty {
                            adj[w, default: []].insert(rl.lowercased())
                        }
                    }
                    if let lbl = el.label.map(ObservationRenderer.cleanLabel), !lbl.isEmpty {
                        counts["\(w)|\(el.role)|\(lbl)", default: 0] += 1
                    }
                }
                windowControls = wc
                adjacentLabels = adj
                ambiguousLabels = Set(counts.filter { $0.value > 1 }.keys)
            } else {
                windowControls = []
                adjacentLabels = [:]
                ambiguousLabels = []
            }
        }

        mutating func window(_ info: WindowInfo, order: Int) {
            window = info.ref
            windowOrder = order
            // In compact mode, collapse untitled non-focused backdrop windows (e.g. Desktop) when another window is focused.
            if renderer.compact, !info.isFocused, info.ref != blocking, !sheetWindows.contains(info.ref),
               info.title.isEmpty, snapshot.windows.contains(where: \.isFocused) {
                let count = snapshot.elements.filter { $0.windowRef == info.ref }.count
                if count > 0 {
                    hasFoldedContainers = true
                    entries.append(Entry(text: " [+\(count) elements; use all_windows:true]", indent: 1, window: info.ref,
                                         windowOrder: order, rank: 3, quadrant: 0, behind: false, distance: 0, parent: nil, refs: []))
                }
                return
            }
            let startIdx = entries.count
            let roots = tree.roots[info.ref] ?? []
            // A sheet takes the window's input: its elements come first.
            for i in tree.elements.indices where tree.elements[i].role == "AXSheet" && tree.elements[i].windowRef == info.ref {
                walk(i, indent: 1, inContent: false, under: nil)
            }
            for i in roots { walk(i, indent: 1, inContent: false, under: nil) }
            if renderer.compact, foldSiblings {
                packPalettes(from: startIdx)
            }
        }

        /// Walks the ancestor chain of `target` (root down) followed by `target`'s full subtree.
        mutating func subtree(at target: Int, in info: WindowInfo?) {
            window = info?.ref ?? tree.elements[target].windowRef ?? ""
            windowOrder = 0
            var indent = 1
            var under: Int? = nil
            for a in tree.ancestors(of: target).reversed() {
                let el = tree.elements[a]
                if renderer.keep(el, canvas: canvases.contains(a)) || el.label != nil {
                    let line = renderer.describe(el, browser: browser.contains(el.ref), canvas: canvases.contains(a),
                                                 outOfView: outOfView(a), ambiguous: isAmbiguous(el))
                    under = add(line, at: a, indent: indent, content: false, front: true, under: under)
                    indent += 1
                }
            }
            walk(target, indent: indent, inContent: false, under: under, forceKeep: true, forceFront: true)
        }

        private func isAmbiguous(_ el: UIElement) -> Bool {
            guard renderer.compact else { return true }
            guard let lbl = el.label.map(ObservationRenderer.cleanLabel), !lbl.isEmpty else { return true }
            return ambiguousLabels.contains("\(el.windowRef ?? "")|\(el.role)|\(lbl)")
        }

        private func hasKeptDescendant(_ i: Int) -> Bool {
            for d in tree.descendants(of: i) {
                let del = tree.elements[d]
                if !windowControls.contains(del.ref), renderer.keep(del, canvas: canvases.contains(d)) { return true }
            }
            return false
        }

        private mutating func markSubtreeDone(_ i: Int) {
            done.insert(i)
            for d in tree.descendants(of: i) { done.insert(d) }
        }

        /// `under` is the line the element's own line, or those of what it holds, are listed under. `inRow`: inside a
        /// table's row, whose line already tells what the row shows.
        private mutating func walk(_ i: Int, indent: Int, inContent: Bool, under: Int?, inRow: Bool = false,
                                   forceKeep: Bool = false, forceFront: Bool = false) {
            guard !deferred.contains(i), done.insert(i).inserted else { return }
            // A file panel's places and file list are not listed (see `filePanels`), nor anything in them.
            if panelBrowsers.contains(i) { return }
            let el = tree.elements[i]
            if renderer.compact, !forceKeep {
                if windowControls.contains(el.ref) || el.role == "AXScrollBar" { return }
                if el.role == "AXStaticText", !el.focused, !el.selected {
                    let t = (el.label ?? el.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if t.isEmpty || (adjacentLabels[window]?.contains(t) == true) { return }
                }
            }
            let canvas = canvases.contains(i)
            let hidden = outOfView(i)
            if renderer.compact, foldSiblings, expandParentRef == nil, hidden, !forceKeep, !canvas, !inRow,
               !el.focused, !el.selected, !focusPath.contains(i) {
                if renderer.keep(el, canvas: false) {
                    offscreenByWindow[window, default: 0] += 1
                    hasFoldedContainers = true
                }
                for d in tree.descendants(of: i) where !done.contains(d) {
                    done.insert(d)
                    if !windowControls.contains(tree.elements[d].ref), renderer.keep(tree.elements[d], canvas: canvases.contains(d)) {
                        offscreenByWindow[window, default: 0] += 1
                        hasFoldedContainers = true
                    }
                }
                return
            }
            var indent = indent, inContent = inContent, under = under
            var skipChildren = false
            if !consumed.contains(i) {
                if gridRoles.contains(el.role), let grid = Grid(table: i, tree: tree) { return table(grid, at: i, indent: indent, under: under) }
                // The icon beside a row's text is no control and tells nothing the row's line does not.
                let icon = inRow && el.role == "AXImage" && !el.isInteractive && !canvas
                if forceKeep || (!icon && renderer.keep(el, canvas: canvas)) {
                    var extraSuffix: String? = nil
                    if renderer.compact, foldSiblings, ["AXComboBox", "AXPopUpButton"].contains(el.role),
                       !el.focused, !focusPath.contains(i), el.ref != expandParentRef, !tree.children[i].isEmpty {
                        let desc = tree.descendants(of: i)
                        let optCount = desc.filter {
                            let r = tree.elements[$0].role
                            return r == "AXStaticText" || r == "AXMenuItem"
                        }.count
                        if optCount > 0 {
                            extraSuffix = "(+\(optCount) opts)"
                            for d in desc { done.insert(d) }
                            skipChildren = true
                            hasFoldedContainers = true
                        }
                    }
                    let line = renderer.describe(el, browser: browser.contains(el.ref), canvas: canvas, outOfView: hidden,
                                                 ambiguous: isAmbiguous(el), extraSuffix: extraSuffix)
                    let paletteItem: PaletteItem?
                    if renderer.compact, !inRow, !canvas, !hidden, !el.focused, el.enabled, !browser.contains(el.ref),
                       ObservationRenderer.paletteEligibleRoles.contains(el.role),
                       let rawLbl = el.label.map(ObservationRenderer.cleanLabel), !rawLbl.isEmpty,
                       (el.value == nil || el.value == "0" || el.value == "1"),
                       !hasKeptDescendant(i) {
                        paletteItem = PaletteItem(role: ObservationRenderer.shortRole(el.role), ref: el.ref,
                                                  label: ObservationRenderer.clip(rawLbl, 28), on: el.value == "1" || el.selected)
                    } else {
                        paletteItem = nil
                    }
                    under = add(line, at: i, indent: indent, content: inContent || contentRoles.contains(el.role),
                                front: forceFront || canvas, under: under, paletteItem: paletteItem)
                    indent += 1
                    inContent = inContent || el.role == "AXWebArea"
                }
            }
            if skipChildren { return }
            let children = tree.children[i]
            let threshold = renderer.compact ? 6 : ObservationRenderer.foldRunThreshold
            if foldSiblings, el.ref != expandParentRef, children.count >= threshold {
                walkChildrenWithFolding(children, parentRef: el.ref, indent: indent, inContent: inContent, under: under, inRow: inRow, threshold: threshold)
            } else {
                for c in children { walk(c, indent: indent, inContent: inContent, under: under, inRow: inRow) }
            }
        }

        private func isFoldableLeaf(_ c: Int, inRow: Bool) -> Bool {
            guard !deferred.contains(c), !done.contains(c), !consumed.contains(c), !panelBrowsers.contains(c) else { return false }
            guard !canvases.contains(c) else { return false }
            if renderer.compact {
                if hasKeptDescendant(c) { return false }
            } else {
                guard tree.children[c].isEmpty else { return false }
            }
            let el = tree.elements[c]
            if renderer.compact, windowControls.contains(el.ref) { return false }
            guard el.role != "AXSheet", !gridRoles.contains(el.role) else { return false }
            if inRow && el.role == "AXImage" && !el.isInteractive { return false }
            return renderer.keep(el, canvas: false)
        }

        private mutating func walkChildrenWithFolding(_ children: [Int], parentRef: String, indent: Int, inContent: Bool, under: Int?, inRow: Bool, threshold: Int) {
            var idx = 0
            while idx < children.count {
                let first = children[idx]
                guard isFoldableLeaf(first, inRow: inRow) else {
                    walk(first, indent: indent, inContent: inContent, under: under, inRow: inRow)
                    idx += 1
                    continue
                }
                let role = tree.elements[first].role
                var end = idx + 1
                while end < children.count, isFoldableLeaf(children[end], inRow: inRow), tree.elements[children[end]].role == role {
                    end += 1
                }
                let runCount = end - idx
                // In compact mode, let palette-eligible interactive runs (chk/btn/radio) pass through to inline palette packing
                // so all tools stay clickable in 1 turn, while still folding data/text/image/group runs.
                let packableInteractive = renderer.compact && !inRow && ObservationRenderer.paletteEligibleRoles.contains(role) && runCount <= 60
                guard !packableInteractive, runCount >= threshold else {
                    for k in idx..<end { walk(children[k], indent: indent, inContent: inContent, under: under, inRow: inRow) }
                    idx = end
                    continue
                }
                var kept: Set<Int> = renderer.compact ? Set([0, 1, runCount - 1]) : Set([0, 1, 2, runCount - 2, runCount - 1])
                for offset in 0..<runCount {
                    let node = children[idx + offset]
                    let el = tree.elements[node]
                    if el.focused || el.selected || focusPath.contains(node) {
                        kept.insert(max(0, offset - 1))
                        kept.insert(offset)
                        kept.insert(min(runCount - 1, offset + 1))
                    }
                }
                var offset = 0
                while offset < runCount {
                    if kept.contains(offset) {
                        walk(children[idx + offset], indent: indent, inContent: inContent, under: under, inRow: inRow)
                        offset += 1
                    } else {
                        let gapStart = offset
                        while offset < runCount, !kept.contains(offset) {
                            markSubtreeDone(children[idx + offset])
                            offset += 1
                        }
                        let hiddenCount = offset - gapStart
                        hasFoldedContainers = true
                        let sample = children[idx + gapStart]
                        let roleDisplay = renderer.compact ? ObservationRenderer.shortRole(role) : role
                        add("... (+\(hiddenCount) more \(roleDisplay)s in \(parentRef))", at: sample, indent: indent,
                            content: inContent, front: false, under: under, standsFor: [])
                    }
                }
                idx = end
            }
        }

        /// Packs contiguous runs of >=4 leaf interactive controls (`chk`/`btn`/`radio`) sharing `(parent, indent, role)`
        /// into compact inline lines (`<=110` chars) so every control stays visible and clickable without wasting lines.
        private mutating func packPalettes(from startIdx: Int) {
            guard entries.count - startIdx >= 4 else { return }
            var hasChild = [Bool](repeating: false, count: entries.count)
            for idx in startIdx..<entries.count {
                if let p = entries[idx].parent, p >= startIdx { hasChild[p] = true }
            }
            var newEntries: [Entry] = Array(entries[..<startIdx])
            var oldToNew = [Int](repeating: 0, count: entries.count)
            for i in 0..<startIdx { oldToNew[i] = i }

            var i = startIdx
            while i < entries.count {
                guard let firstItem = entries[i].paletteItem, !hasChild[i] else {
                    oldToNew[i] = newEntries.count
                    var e = entries[i]
                    if let p = e.parent { e.parent = oldToNew[p] }
                    newEntries.append(e)
                    i += 1
                    continue
                }
                let parent = entries[i].parent
                let indent = entries[i].indent
                let role = firstItem.role
                var j = i + 1
                while j < entries.count,
                      let nextItem = entries[j].paletteItem,
                      !hasChild[j],
                      entries[j].parent == parent,
                      entries[j].indent == indent,
                      nextItem.role == role {
                    j += 1
                }
                let runCount = j - i
                if runCount < 4 {
                    for k in i..<j {
                        oldToNew[k] = newEntries.count
                        var e = entries[k]
                        if let p = e.parent { e.parent = oldToNew[p] }
                        newEntries.append(e)
                    }
                    i = j
                    continue
                }
                let mappedParent = parent.map { oldToNew[$0] }
                let pad = String(repeating: " ", count: indent)
                var buf = "\(pad)\(role):"
                var chunkRefs: [String] = []
                var chunkDist = Double.infinity
                var chunkRank = 3
                var chunkBehind = true
                let sample = entries[i]

                func flushChunk() {
                    guard !chunkRefs.isEmpty else { return }
                    newEntries.append(Entry(text: buf, indent: indent, window: sample.window, windowOrder: sample.windowOrder,
                                            rank: chunkRank, quadrant: sample.quadrant, behind: chunkBehind,
                                            distance: chunkDist.isFinite ? chunkDist : 0, parent: mappedParent, refs: chunkRefs))
                    buf = "\(pad)\(role):"
                    chunkRefs = []
                    chunkDist = Double.infinity
                    chunkRank = 3
                    chunkBehind = true
                }

                for k in i..<j {
                    guard let item = entries[k].paletteItem else { continue }
                    let piece = " \(item.ref)\(item.on ? "*" : "")\"\(ObservationRenderer.escaped(item.label))\""
                    if !chunkRefs.isEmpty && buf.count + piece.count > 110 {
                        flushChunk()
                    }
                    buf += piece
                    chunkRefs.append(item.ref)
                    chunkDist = min(chunkDist, entries[k].distance)
                    chunkRank = min(chunkRank, entries[k].rank)
                    chunkBehind = chunkBehind && entries[k].behind
                    oldToNew[k] = newEntries.count
                }
                flushChunk()
                i = j
            }
            entries = newEntries
        }

        /// Adds a line and returns its place among the entries. `standsFor`: the elements a line tells besides `i`
        /// (empty array means a summary line carrying no shown refs).
        @discardableResult
        private mutating func add(_ line: String, at i: Int, indent: Int, content: Bool, front: Bool = false, under: Int?,
                                  standsFor: [Int]? = nil, paletteItem: PaletteItem? = nil) -> Int {
            let el = tree.elements[i]
            let behind = behindSheet.contains(el.ref) || (blocking != nil && blocking != window)
            let rank: Int
            if behind {
                rank = 3
            } else if front || focusPath.contains(i) || sheetWindows.contains(window) {
                rank = 0
            } else if content {
                rank = 2
            } else if el.isInteractive {
                rank = 1
            } else {
                rank = 3
            }
            // Under a short budget what lies nearest the focus is kept first: the rows around the cell being edited,
            // the newest messages above an input field, the controls beside a field.
            var distance = 0.0
            if rank >= 1, let focus = focusFrame, focus.window == window, let f = el.frame {
                let dx = max(0, f.minX - focus.frame.maxX, focus.frame.minX - f.maxX), dy = max(0, f.minY - focus.frame.maxY, focus.frame.minY - f.maxY)
                distance = (dx * dx + dy * dy).squareRoot()
            }
            var quadrant = 0
            if let wf = windows[window]?.frame, wf.width > 0, wf.height > 0, let f = el.frame {
                let midX = wf.minX + wf.width / 2, midY = wf.minY + wf.height / 2
                quadrant = (f.center.x >= midX ? 1 : 0) + (f.center.y >= midY ? 2 : 0)
            }
            let maxIndent = renderer.compact ? 4 : 8
            let indentUnit = renderer.compact ? " " : "  "
            let clampedIndent = min(indent, maxIndent)
            entries.append(Entry(text: String(repeating: indentUnit, count: clampedIndent) + line, indent: clampedIndent,
                                 window: window, windowOrder: windowOrder, rank: rank, quadrant: quadrant, behind: behind,
                                 distance: distance, parent: under, refs: (standsFor ?? [i]).map { tree.elements[$0].ref },
                                 paletteItem: paletteItem))
            return entries.count - 1
        }

        /// Scrolled out of its window or of a scroll area it is in.
        private func outOfView(_ i: Int) -> Bool {
            let el = tree.elements[i]
            guard let f = el.frame, !f.isEmpty else { return false }
            var visible = windows[window]?.frame
            for a in tree.ancestors(of: i) where tree.elements[a].role == "AXScrollArea" {
                guard let af = tree.elements[a].frame else { continue }
                guard let v = visible else { visible = af; continue }
                guard let clipped = v.intersection(af) else { return true }
                visible = clipped
            }
            return visible.map { f.intersection($0) == nil } ?? false
        }

        /// A table: its own line, what it holds besides rows (a header, scroll bars), then a line per row.
        private mutating func table(_ grid: Grid, at i: Int, indent: Int, under: Int?) {
            let el = tree.elements[i]
            var s: String
            if renderer.compact {
                s = "\(el.ref) \(ObservationRenderer.shortRole(el.role))"
                if let label = el.label { s += " \"\(ObservationRenderer.clip(label, 48))\"" }
                s += " \(grid.rows.count)×\(grid.columns)"
                var flags = ObservationRenderer.state(el)
                if let hidden = el.hiddenRows, hidden > 0 { flags.append("+\(hidden) hidden") }
                if !flags.isEmpty { s += " [\(flags.joined(separator: ","))]" }
            } else {
                s = "\(el.ref) \(el.role)"
                if let label = el.label { s += " \"\(ObservationRenderer.clip(label, 80))\"" }
                s += " \(grid.rows.count) rows × \(grid.columns) columns"
                if renderer.includeFrames, let f = el.frame { s += " @\(f.compact)" }
                let flags = ObservationRenderer.state(el)
                if !flags.isEmpty { s += " [\(flags.joined(separator: ","))]" }
                if let hidden = el.hiddenRows, hidden > 0 { s += " (+\(hidden) rows out of view; scroll to reach them)" }
            }
            let marked = grid.rows.contains { row in row.cells.contains { $0.selected || $0.focused } || row.element.map { tree.elements[$0].selected } == true }
            let line = add(s, at: i, indent: indent, content: true, front: marked, under: under)

            consumed.formUnion(grid.consumed)
            deferred.formUnion(grid.owned)
            for c in tree.children[i] { walk(c, indent: indent + 1, inContent: true, under: line) }

            // In compact mode, fold long unfocused 1-column sidebar outlines (>12 rows) keeping head 4 + selected ±1 + tail 2.
            let foldSidebarRows = renderer.compact && foldSiblings && el.ref != expandParentRef && grid.columns == 1 && !el.focused && !focusPath.contains(i) && grid.rows.count > 12
            var keptSidebarRows = Set<Int>()
            if foldSidebarRows {
                keptSidebarRows.formUnion([0, 1, 2, 3, grid.rows.count - 2, grid.rows.count - 1])
                for (rk, row) in grid.rows.enumerated() {
                    let isSel = row.element.map { tree.elements[$0].selected } == true || row.cells.contains { $0.selected || $0.focused }
                    if isSel {
                        keptSidebarRows.insert(max(0, rk - 1))
                        keptSidebarRows.insert(rk)
                        keptSidebarRows.insert(min(grid.rows.count - 1, rk + 1))
                    }
                }
            }

            var k = 0
            while k < grid.rows.count {
                if foldSidebarRows && !keptSidebarRows.contains(k) {
                    let gapStart = k
                    while k < grid.rows.count && !keptSidebarRows.contains(k) {
                        let r = grid.rows[k]
                        for root in roots(of: r) { markSubtreeDone(root) }
                        deferred.subtract(r.cells.map(\.position))
                        if let re = r.element { deferred.remove(re) }
                        k += 1
                    }
                    hasFoldedContainers = true
                    add("... (+\(k - gapStart) rows in \(el.ref))", at: i, indent: indent + 1, content: true, under: line, standsFor: [])
                    continue
                }
                // Rows showing nothing are told together.
                var end = k
                while end < grid.rows.count, blank(grid.rows[end]), end == k || grid.rows[end].index == grid.rows[end - 1].index + 1 { end += 1 }
                if end - k >= 2 {
                    add(blankRows(Array(grid.rows[k..<end])), at: i, indent: indent + 1, content: true, under: line,
                        standsFor: grid.rows[k..<end].flatMap { elements(of: $0, in: grid) })
                    k = end
                    continue
                }
                let row = grid.rows[k]
                let selected = row.element.map { tree.elements[$0].selected } == true
                var text: String
                if renderer.compact {
                    text = row.element.map { "\(tree.elements[$0].ref) r\(row.index + 1)\(selected ? "*" : "")" } ?? "row \(row.index + 1)"
                    if let r = row.element, let name = tree.elements[r].ownName, name != row.cells.first?.text { text += " \"\(quoted(name, 48))\"" }
                } else {
                    text = row.element.map { "\(tree.elements[$0].ref) AXRow \(row.index + 1)" } ?? "row \(row.index + 1)"
                    if let r = row.element, let name = tree.elements[r].ownName, name != row.cells.first?.text { text += " \"\(quoted(name, 60))\"" }
                    if selected { text += " [selected]" }
                }
                let cells = self.cells(row.cells, rowSelected: selected)
                if !cells.isEmpty { text += ": " + cells }
                let rowLine = add(text, at: row.element ?? row.cells.first?.position ?? i, indent: indent + 1, content: true,
                                  front: selected || row.cells.contains { $0.selected || $0.focused }, under: line, standsFor: elements(of: row, in: grid))
                entries[rowLine].row = true
                deferred.subtract(row.cells.map(\.position))
                if let element = row.element { deferred.remove(element) }
                for root in roots(of: row) { walk(root, indent: indent + 2, inContent: true, under: rowLine, inRow: true) }
                k += 1
            }
            // Whatever a row's line did not reach (a control in a cell of a row told as empty) still gets its line.
            for owned in grid.owned.sorted() where deferred.remove(owned) != nil { walk(owned, indent: indent + 1, inContent: true, under: line) }
        }

        /// The row's element, its cells, what stands for them, and the texts inside a cell that its text is read from:
        /// the row's line tells them all. The row's element comes first, where there is one.
        private func elements(of row: Grid.Row, in grid: Grid) -> [Int] {
            var out = row.element.map { [$0] } ?? []
            for cell in row.cells {
                out.append(cell.position)
                if cell.shown != cell.position { out.append(cell.shown) }
                out.append(contentsOf: tree.descendants(of: cell.position).filter { grid.consumed.contains($0) && $0 != cell.shown })
            }
            return out
        }

        /// Where a row's own elements start: its row element, and the cells that are not inside it.
        private func roots(of row: Grid.Row) -> [Int] {
            guard let element = row.element else { return row.cells.map(\.position) }
            return [element] + row.cells.map(\.position).filter { !tree.ancestors(of: $0).contains(element) }
        }

        /// A row with nothing to tell: no text, no selection, and no control in it that needs a line.
        private func blank(_ row: Grid.Row) -> Bool {
            guard row.cells.allSatisfy({ $0.isEmpty && !$0.selected && !$0.focused }) else { return false }
            if let r = row.element, tree.elements[r].selected || tree.elements[r].ownName != nil { return false }
            return !roots(of: row).contains { root in
                ([root] + tree.descendants(of: root)).contains { !consumed.contains($0) && renderer.keep(tree.elements[$0], canvas: canvases.contains($0)) }
            }
        }

        /// Whether the cell's ref is the number after the other's, so a range of refs between two cells means them all.
        private func follows(_ cell: Grid.Cell, _ before: Grid.Cell) -> Bool {
            guard let a = Int(tree.elements[before.shown].ref.dropFirst()), let b = Int(tree.elements[cell.shown].ref.dropFirst()) else { return false }
            return b == a + 1
        }

        private func quoted(_ text: String, _ limit: Int) -> String { ObservationRenderer.escaped(ObservationRenderer.clip(text, limit)) }

        private func name(_ cell: Grid.Cell) -> String {
            tree.elements[cell.shown].ref + (cell.label.map { "\"\(quoted($0, 24))\"" } ?? "")
        }

        /// A row's cells in column order: `ref="text"`, the bare ref for a cell that shows nothing, and three or more
        /// such cells in a row as a range. A text field standing for its cell is marked.
        private func cells(_ cells: [Grid.Cell], rowSelected: Bool = false) -> String {
            var parts: [String] = []
            var k = 0
            while k < cells.count {
                var end = k
                while end < cells.count, cells[end].isEmpty, !cells[end].selected, !cells[end].focused, cells[end].field == cells[k].field,
                      end == k || follows(cells[end], cells[end - 1]) { end += 1 }
                if end - k >= 3 {
                    parts.append("\(name(cells[k]))..\(name(cells[end - 1])) empty" + (cells[k].field ? " fields" : ""))
                    k = end
                    continue
                }
                let cell = cells[k]
                var s = name(cell)
                if !cell.text.isEmpty { s += "=\"\(quoted(cell.text, renderer.compact ? 48 : 60))\"" }
                var flags = cell.field ? ["field"] : []
                if cell.focused { flags.append("focused") }
                else if cell.selected && !(renderer.compact && rowSelected) { flags.append("selected") }
                if !flags.isEmpty { s += "[\(flags.joined(separator: ","))]" }
                parts.append(s)
                k += 1
            }
            return parts.joined(separator: " ")
        }

        /// Several empty rows in one line: each row's first cell, from which the others follow in column order.
        private func blankRows(_ rows: [Grid.Row]) -> String {
            var s = "rows \(rows[0].index + 1)-\(rows[rows.count - 1].index + 1) empty"
            let firsts = rows.compactMap { $0.cells.first }
            guard firsts.count == rows.count else { return s }
            s += ": first cells " + firsts.prefix(60).map(name).joined(separator: " ") + (firsts.count > 60 ? " …" : "")
            let widths = Set(rows.map(\.cells.count))
            let ordered = rows.allSatisfy { row in zip(row.cells.dropFirst(), row.cells).allSatisfy { follows($0, $1) } }
            if ordered, widths.count == 1, let n = widths.first, n > 1 { s += " (\(n) cells per row, refs in column order)" }
            return s
        }
    }

}
