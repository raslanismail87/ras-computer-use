import Foundation

extension ObservationRenderer {
    /// Most lines a search of the observation returns.
    static let findLimit = 60

    /// The lines of the observation that show `needle` (case and accents aside; in a label, a value, a role or a
    /// ref), each under the lines that say where it is, without a budget: what a crowded window's budget would cut
    /// is found by what it is called. Menu commands that show it follow.
    public func render(_ snapshot: Snapshot, finding needle: String, menu: [MenuCommand] = [], language: String? = nil) -> String {
        rendered(snapshot, finding: needle, menu: menu, language: language).text
    }

    public func rendered(_ snapshot: Snapshot, finding needle: String, menu: [MenuCommand] = [], language: String? = nil) -> Rendered {
        let wanted = Resolver.fold(needle)
        var shown = Set<String>()
        var out = ["app: \(snapshot.app.name)" + (snapshot.app.bundleId.map { " (\($0))" } ?? "") + (language.map { " language: \($0)" } ?? "")]
        var found = 0, more = 0
        for window in snapshot.windows {
            let lines = self.lines(of: window, in: snapshot)
            var chosen = [Bool](repeating: false, count: lines.count)
            var hits = Set<Int>()
            for (i, line) in lines.enumerated() where Resolver.fold(line.text).contains(wanted) {
                guard found < Self.findLimit else { more += 1; continue }
                found += 1
                hits.insert(i)
                var above: Int? = i
                while let a = above, !chosen[a] {
                    chosen[a] = true
                    above = lines[a].parent
                }
            }
            let titled = Resolver.fold(window.title).contains(wanted)
            guard !hits.isEmpty || titled else { continue }
            out.append("window \(window.ref) \"\(window.title)\"" + (window.isFocused ? " focused" : "") + (window.walked ? "" : " " + Self.unreadNote))
            out.append(contentsOf: lines.indices.filter { chosen[$0] }.map { lines[$0].text })
            shown.insert(window.ref)
            for i in lines.indices where chosen[i] { shown.formUnion(lines[i].refs) }
        }
        let commands = menu.filter { Resolver.fold($0.displayPath).contains(wanted) }
        if !commands.isEmpty {
            out.append("menu:")
            out.append(contentsOf: commands.prefix(Self.findLimit).map { "  " + $0.displayPath + ($0.shortcut.map { " (\($0))" } ?? "") + ($0.checked ? " ✓" : "") })
        }
        if out.count == 1 {
            out.append("nothing shows \"\(needle)\"" + (snapshot.windows.contains { !$0.walked } ? " in the windows listed with their elements" : "")
                       + (snapshot.truncated ? " (the app's tree was read up to a limit)" : ""))
        }
        if more > 0 { out.append("(\(more) more lines show it)") }
        return Rendered(text: out.joined(separator: "\n"), refs: shown)
    }

    func renderSubtree(_ snapshot: Snapshot, under targetRef: String, appLine: String, budgetChars: Int,
                               visual: VisualScene?, canvas: CanvasScene? = nil,
                               canvasFrame: CanvasFrame? = nil, topology: CanvasTopologyResult? = nil,
                               procedures: [String], atlasHint: String? = nil) -> Rendered {
        let blocking = Resolver.blockingDialog(snapshot)
        var pass = Pass(renderer: self, snapshot: snapshot, blocking: blocking, foldSiblings: true, expandParentRef: targetRef)
        guard let targetIdx = pass.tree.position[targetRef] else {
            return Rendered(text: "\(appLine)\n(element \(targetRef) not found in snapshot)", refs: [])
        }
        var lines = [appLine]
        var used = appLine.count
        var shown = Set<String>()
        var omitted = 0
        let winRef = pass.tree.elements[targetIdx].windowRef
        if let winRef, let win = snapshot.windows.first(where: { $0.ref == winRef }) {
            let header = windowHeader(win, snapshot: snapshot, blocking: blocking, drawn: Set(Self.drawnWindows(snapshot)), panelHints: pass.panelHints)
            lines.append(header)
            used += header.count + 1
            shown.insert(win.ref)
            pass.subtree(at: targetIdx, in: win)
        } else {
            pass.subtree(at: targetIdx, in: nil)
        }
        let entries = pass.entries
        let chosen = selectEntries(entries, used: &used, budgetChars: budgetChars)
        for i in entries.indices {
            if chosen[i] {
                lines.append(entries[i].text)
                shown.formUnion(entries[i].refs)
            } else {
                omitted += 1
            }
        }
        let marks = appendVisualScene(visual, ocr: [], snapshot: snapshot, lines: &lines, shown: &shown,
                                      used: &used, budgetChars: budgetChars, omitted: &omitted)
        if canvasFrame != nil || topology != nil {
            appendCanvasFrame(canvasFrame, topology: topology, snapshot: snapshot, lines: &lines, shown: &shown,
                              used: &used, budgetChars: budgetChars, omitted: &omitted)
        } else {
            appendCanvasScene(canvas, snapshot: snapshot, lines: &lines, used: &used, budgetChars: budgetChars, omitted: &omitted)
        }
        appendProcedures(procedures, lines: &lines)
        appendAtlasHint(atlasHint, lines: &lines)
        if omitted > 0 { lines.append("(omitted \(omitted) lines to fit the budget)") }
        return Rendered(text: lines.joined(separator: "\n"), refs: shown, visualMarks: marks, hasFoldedContainers: pass.hasFoldedContainers)
    }

    func appendVisualScene(_ visual: VisualScene?, ocr: [TextBox], snapshot: Snapshot, lines: inout [String],
                                   shown: inout Set<String>, used: inout Int, budgetChars: Int, omitted: inout Int) -> [VisualMark] {
        var emittedMarks: [VisualMark] = []
        let targetWindow = visual?.windowId.flatMap { id in snapshot.windows.first { $0.windowId == id } }
            ?? snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
        let wRef = targetWindow?.ref ?? "w1"
        if let visual, !visual.marks.isEmpty {
            lines.append("visual marks (\(wRef)):")
            used += 20
            for mark in visual.marks {
                let cx = max(0, min(1, mark.normalizedRect.x + mark.normalizedRect.width / 2))
                let cy = max(0, min(1, mark.normalizedRect.y + mark.normalizedRect.height / 2))
                var line = "  \(mark.ref) @(\(String(format: "%.2f", cx)),\(String(format: "%.2f", cy)))"
                if let text = mark.ocrText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    line += " \"\(Self.clip(text, 60))\""
                }
                if let panel = mark.enclosingPanelText?.trimmingCharacters(in: .whitespacesAndNewlines), !panel.isEmpty {
                    line += " [in \"\(Self.clip(panel, 40))\"]"
                }
                if used + line.count > budgetChars { omitted += 1; continue }
                lines.append(line)
                used += line.count + 1
                shown.insert(mark.ref)
                emittedMarks.append(mark)
            }
        }
        let ocrBoxes = !(visual?.textBoxes.isEmpty ?? true) ? visual!.textBoxes : ocr
        if !ocrBoxes.isEmpty {
            lines.append("visible text (OCR):")
            let wf = visual?.windowFrame ?? targetWindow?.frame
            for box in ocrBoxes.prefix(80) {
                let line: String
                if visual != nil, let wf, wf.width > 0, wf.height > 0 {
                    let nx = max(0, min(1, (box.frame.center.x - wf.minX) / wf.width))
                    let ny = max(0, min(1, (box.frame.center.y - wf.minY) / wf.height))
                    let pad = compact ? " " : "  "
                    if compact {
                        line = "\(pad)text\"\(Self.clip(box.text, 60))\" \(wRef)@(\(String(format: "%.2f", nx)),\(String(format: "%.2f", ny)))"
                    } else {
                        line = "\(pad)text\"\(Self.clip(box.text, 80))\" \(wRef)@(\(String(format: "%.2f", nx)),\(String(format: "%.2f", ny))) @\(box.frame.compact)"
                    }
                } else {
                    line = "\(compact ? " " : "  ")text\"\(box.text)\" @\(box.frame.compact)"
                }
                if used + line.count > budgetChars { omitted += 1; continue }
                lines.append(line)
                used += line.count + 1
            }
        }
        return emittedMarks
    }

    func appendCanvasFrame(_ frame: CanvasFrame?, topology: CanvasTopologyResult?, snapshot: Snapshot,
                                   lines: inout [String], shown: inout Set<String>,
                                   used: inout Int, budgetChars: Int, omitted: inout Int) {
        func rectStr(_ r: ScreenRect) -> String {
            String(format: "(%.2f,%.2f,%.2f,%.2f)", r.x, r.y, r.width, r.height)
        }
        func ptStr(_ p: ScreenPoint) -> String {
            String(format: "@(%.2f,%.2f)", p.x, p.y)
        }
        if let frame {
            let targetWindow = snapshot.windows.first { $0.windowId == frame.windowId }
                ?? snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
            let wRef = targetWindow?.ref ?? "w1"
            let borderNote = frame.borderVisible ? "" : " [no paper border visible]"
            let header = "canvas (\(wRef)): \(frame.kind.rawValue) \(frame.unitsWidth)x\(frame.unitsHeight) rect=\(rectStr(frame.normalizedRect))\(borderNote)"
            lines.append(header)
            used += header.count + 1
            shown.insert("canvas")
        }
        let regions = !(topology?.regions.isEmpty ?? true) ? topology!.regions : (frame?.regions ?? [])
        if !regions.isEmpty {
            let regHeader = " regions:"
            if used + regHeader.count <= budgetChars {
                lines.append(regHeader)
                used += regHeader.count + 1
                for region in regions.prefix(24) {
                    let pct = Int((region.areaFraction * 100).rounded())
                    var line = "  \(region.id) seed=canvas\(ptStr(region.interiorSeed)) box=\(rectStr(region.normalizedRect)) area=\(pct)%"
                    if region.clearancePx > 0 { line += " clr=\(Int(region.clearancePx.rounded()))px" }
                    if !region.avgRGB.isEmpty { line += " \(region.avgRGB)" }
                    if used + line.count > budgetChars { omitted += 1; continue }
                    lines.append(line)
                    used += line.count + 1
                    shown.insert(region.id)
                }
            } else {
                omitted += regions.count
            }
        }
        if let gaps = topology?.gaps, !gaps.isEmpty {
            let gapHeader = " gaps:"
            if used + gapHeader.count <= budgetChars {
                lines.append(gapHeader)
                used += gapHeader.count + 1
                for gap in gaps.prefix(16) {
                    var line = "  \(gap.id) canvas\(ptStr(gap.point)) w=\(Int(gap.widthPx.rounded()))px"
                    if let leaks = gap.leaksTo, !leaks.isEmpty { line += " leaks=\(leaks)" }
                    if !gap.repair.isEmpty { line += " repair=\"\(gap.repair)\"" }
                    if used + line.count > budgetChars { omitted += 1; continue }
                    lines.append(line)
                    used += line.count + 1
                }
            } else {
                omitted += gaps.count
            }
        }
        if let topo = topology, let enclosed = topo.previewEnclosed {
            var parts = ["preview_fill: enclosed=\(enclosed)"]
            if let seed = topo.previewSeed { parts.append("seed=canvas\(ptStr(seed))") }
            if let area = topo.previewAreaFraction { parts.append("area=\(Int((area * 100).rounded()))%") }
            if let leaks = topo.previewLeaksTo, !leaks.isEmpty { parts.append("leaks=\(leaks)") }
            if !topo.previewGapIds.isEmpty { parts.append("gaps=[\(topo.previewGapIds.joined(separator: ","))]") }
            let line = " " + parts.joined(separator: " ")
            if used + line.count <= budgetChars {
                lines.append(line)
                used += line.count + 1
            } else {
                omitted += 1
            }
        }
    }

    func appendCanvasScene(_ canvas: CanvasScene?, snapshot: Snapshot, lines: inout [String],
                                   used: inout Int, budgetChars: Int, omitted: inout Int) {
        guard let canvas else { return }
        let targetWindow = canvas.windowId.flatMap { id in snapshot.windows.first { $0.windowId == id } }
            ?? snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
        let wRef = targetWindow?.ref ?? "w1"
        func rectStr(_ r: ScreenRect) -> String {
            String(format: "(%.2f,%.2f,%.2f,%.2f)", r.x, r.y, r.width, r.height)
        }
        func ptStr(_ p: ScreenPoint) -> String {
            String(format: "@(%.2f,%.2f)", p.x, p.y)
        }
        var header = "canvas (\(wRef)): viewport \(rectStr(canvas.viewport)) bg=\(canvas.backgroundRGB)"
        if let ink = canvas.inkBounds { header += " ink=\(rectStr(ink))" }
        lines.append(header)
        used += header.count + 1
        if !canvas.openSpaces.isEmpty {
            let openLine = " open: " + canvas.openSpaces.prefix(3).map(rectStr).joined(separator: " ")
            if used + openLine.count <= budgetChars {
                lines.append(openLine)
                used += openLine.count + 1
            } else {
                omitted += 1
            }
        }
        if !canvas.regions.isEmpty {
            let regHeader = " regions:"
            if used + regHeader.count <= budgetChars {
                lines.append(regHeader)
                used += regHeader.count + 1
                for region in canvas.regions.prefix(24) {
                    let pct = Int((region.areaFraction * 100).rounded())
                    var line = "  \(region.id) seed=\(wRef)\(ptStr(region.interiorSeed)) box=\(rectStr(region.bounds)) area=\(pct)% \(region.avgRGB)"
                    if !region.vertices.isEmpty && region.vertices.count <= 8 {
                        let poly = region.vertices.map { String(format: "%.2f,%.2f", $0.x, $0.y) }.joined(separator: " ")
                        if line.count + poly.count + 8 <= 130 { line += " poly=[\(poly)]" }
                    }
                    if used + line.count > budgetChars { omitted += 1; continue }
                    lines.append(line)
                    used += line.count + 1
                }
            } else {
                omitted += canvas.regions.count
            }
        }
    }

    static func compactShortcut(_ raw: String) -> String {
        raw.replacingOccurrences(of: "cmd+", with: "⌘")
            .replacingOccurrences(of: "shift+", with: "⇧")
            .replacingOccurrences(of: "option+", with: "⌥")
            .replacingOccurrences(of: "ctrl+", with: "⌃")
    }

    func appendMenu(_ menu: [MenuCommand], menuState: MenuState, lines: inout [String], omitted: inout Int) {
        guard !menu.isEmpty else { return }
        if compact {
            let staleMenu = menuState == .stale || menu.contains(where: \.stale)
            lines.append(staleMenu ? "menu (bg; states may be stale):" : "menu:")
            var groupOrder: [String] = []
            var grouped: [String: [String]] = [:]
            var disabledOmitted = 0
            for cmd in menu {
                let isStaleItem = menuState == .stale || cmd.stale
                if !cmd.enabled && !isStaleItem {
                    disabledOmitted += 1
                    continue
                }
                let parent = cmd.path.count > 1 ? cmd.path.dropLast().joined(separator: " › ") : ""
                let leaf = cmd.path.last ?? cmd.displayPath
                var entry = leaf
                if let sc = cmd.shortcut, !sc.isEmpty { entry += " (\(Self.compactShortcut(sc)))" }
                if cmd.checked { entry += " ✓" }
                if !cmd.enabled { entry += "✗" }
                if grouped[parent] == nil { groupOrder.append(parent) }
                grouped[parent, default: []].append(entry)
            }
            var menuUsed = 0
            let budget = menuTokenBudget * 4
            for parent in groupOrder {
                guard let items = grouped[parent], !items.isEmpty else { continue }
                let line: String
                if parent.contains(" › ") && items.count > 8 {
                    line = " \(parent): (+\(items.count) items; use find)"
                } else if parent.isEmpty {
                    line = " " + items.joined(separator: " | ")
                } else {
                    line = " \(parent): " + items.joined(separator: " | ")
                }
                if menuUsed + line.count > budget { omitted += items.count; continue }
                lines.append(line)
                menuUsed += line.count + 1
            }
            if disabledOmitted > 0 {
                lines.append(" (+\(disabledOmitted) disabled omitted)")
            }
            return
        }
        // Commands kept from an earlier reading carry their own mark: the app was used since they were read.
        lines.append(menuState == .stale ? "menu (the app is in the background: enabled states may be stale until a command runs):"
                     : menu.contains(where: \.stale) ? "menu (read before the latest actions: enabled states may be stale):" : "menu:")
        var menuUsed = 0
        for cmd in menu {
            let state = cmd.enabled ? "" : (menuState == .current && !cmd.stale ? " [disabled]" : " [disabled?]")
            let line = "  " + cmd.displayPath + (cmd.shortcut.map { " (\($0))" } ?? "") + (cmd.checked ? " ✓" : "") + state
            if menuUsed + line.count > menuTokenBudget * 4 { omitted += 1; continue }
            lines.append(line)
            menuUsed += line.count + 1
        }
    }

    func appendProcedures(_ procedures: [String], lines: inout [String]) {
        guard !procedures.isEmpty else { return }
        lines.append("skills (replay via call \"<template>\"):")
        for template in procedures.prefix(5) {
            lines.append("  - \(template)")
        }
    }

    func appendAtlasHint(_ atlasHint: String?, lines: inout [String]) {
        guard let trimmed = atlasHint?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
        lines.append(trimmed)
    }

}
