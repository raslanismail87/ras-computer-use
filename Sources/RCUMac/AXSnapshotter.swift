import ApplicationServices
import Foundation
import RCUCore

/// Walks an app's windows with batched attribute reads and produces a referenced element list.
struct AXSnapshotter {
    struct Result {
        var snapshot: Snapshot
        var registry: [String: AXUIElement]
    }

    private static let labelRoles: Set<String> = ["AXStaticText"]
    /// Roles whose actions are fixed by AppKit/Qt semantics; skipping the per-element action IPC saves ~10–20 % of a walk.
    private static let inferredActions: [String: [String]] = [
        "AXButton": ["AXPress"], "AXCheckBox": ["AXPress"], "AXRadioButton": ["AXPress"], "AXMenuItem": ["AXPress"],
        "AXMenuButton": ["AXPress"], "AXPopUpButton": ["AXPress", "AXShowMenu"], "AXDisclosureTriangle": ["AXPress"],
        "AXIncrementor": ["AXIncrement", "AXDecrement"], "AXSlider": ["AXIncrement", "AXDecrement"],
        "AXTextField": ["AXConfirm"], "AXSearchField": ["AXConfirm"], "AXTextArea": [], "AXStaticText": [],
    ]
    private static let skippedRoles: Set<String> = ["AXMenuBar"]
    /// A panel whose only text field carries no name of its own ("Go to Folder") names that field after itself.
    static func nameLoneFields(_ elements: inout [UIElement], windows: [WindowInfo]) {
        for w in windows where !w.title.isEmpty {
            let fields = elements.indices.filter { elements[$0].windowRef == w.ref && textInputRoles.contains(elements[$0].role) }
            guard fields.count == 1, let i = fields.first else { continue }
            let e = elements[i]
            if [e.title, e.description, e.placeholder, e.nearbyLabel, e.rowLabel].allSatisfy({ ($0 ?? "").isEmpty }) {
                elements[i].nearbyLabel = w.title
            }
        }
    }

    private static let textInputRoles: Set<String> = ["AXTextField", "AXSearchField", "AXComboBox", "AXTextArea"]
    private static let collectionRoles: Set<String> = ["AXTable", "AXOutline", "AXList", "AXGrid"]

    /// For form fields: the closest static text to the left whose vertical centre lies within the field's row.
    static func assignRowLabels(_ elements: inout [UIElement]) {
        let texts = elements.filter { $0.role == "AXStaticText" && $0.frame != nil && ($0.value ?? $0.title)?.isEmpty == false }
        guard !texts.isEmpty else { return }
        let controls = elements.filter { $0.isInteractive && $0.role != "AXStaticText" && $0.frame != nil && $0.frame!.height < 80 }
        for i in elements.indices where elements[i].isInteractive && elements[i].role != "AXStaticText" {
            guard let f = elements[i].frame, f.height < 80 else { continue }
            var best: (String, Double)?
            for t in texts where t.windowRef == elements[i].windowRef {
                guard let tf = t.frame else { continue }
                let cy = tf.minY + tf.height / 2
                guard cy >= f.minY - 2, cy <= f.maxY + 2, tf.maxX <= f.minX + 4 else { continue }
                let gap = f.minX - tf.maxX
                guard gap < 220 else { continue }
                if best == nil || gap < best!.1 { best = ((t.value ?? t.title)!, gap) }
            }
            // A text labels the control right of it, not one further along the row behind another control.
            if best != nil, controls.contains(where: { c in
                c.ref != elements[i].ref && c.windowRef == elements[i].windowRef && c.frame.map { cf in
                    cf.minX >= f.minX - best!.1 - 2 && cf.maxX <= f.minX + 2 && cf.minY < f.maxY && cf.maxY > f.minY
                } == true
            }) { best = nil }
            if let (text, _) = best, text != elements[i].label { elements[i].rowLabel = text }
        }
    }

    static let workers = max(1, Int(ProcessInfo.processInfo.environment["RCU_AX_WORKERS"] ?? "") ?? 2)

    static func snapshot(app: AppRef, id: UInt64, options: SnapshotOptions) -> Result {
        let start = DispatchTime.now()
        let appEl = AX.app(app.pid)
        var registry: [String: AXUIElement] = [:]
        var elements: [UIElement] = []
        var windows: [WindowInfo] = []
        var counter = 0
        var truncated = false
        var readMs = 0.0

        let tHead = DispatchTime.now()
        var windowEls = AX.elements(appEl, kAXWindowsAttribute)
        let focusedWindow = Background.keyboardWindow(appEl, among: windowEls)
        let mainWindow = AX.element(appEl, kAXMainWindowAttribute)
        if let fw = focusedWindow, !windowEls.contains(where: { CFEqual($0, fw) }) { windowEls.insert(fw, at: 0) }
        windowEls.sort { a, b in
            let af = focusedWindow.map { CFEqual($0, a) } ?? false
            let bf = focusedWindow.map { CFEqual($0, b) } ?? false
            return af && !bf
        }
        if !options.allWindows { windowEls = Array(windowEls.prefix(1)) }
        let focusedEl = AX.element(appEl, kAXFocusedUIElementAttribute)
        var focusedRef: String?
        if AX.debugCounters { FileHandle.standardError.write(Data("snapshot head: \(Int(Double(DispatchTime.now().uptimeNanoseconds - tHead.uptimeNanoseconds) / 1e6)) ms\n".utf8)) }

        for (wi, win) in windowEls.enumerated() {
            let wref = "w\(wi + 1)"
            registry[wref] = win
            let wv = AX.batch(win, [kAXTitleAttribute, kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute])
            let frame: ScreenRect? = {
                guard let p = AX.point(wv[3]), let s = AX.size(wv[4]) else { return nil }
                return ScreenRect(x: p.x, y: p.y, width: s.width, height: s.height)
            }()
            windows.append(WindowInfo(
                ref: wref, title: AX.stringValue(wv[0]) ?? "", role: AX.stringValue(wv[1]) ?? "AXWindow",
                subrole: AX.stringValue(wv[2]), frame: frame,
                isMain: mainWindow.map { CFEqual($0, win) } ?? false,
                isFocused: focusedWindow.map { CFEqual($0, win) } ?? false,
                windowId: AX.windowId(win)))

            // Breadth-first, one level at a time: the level's batched reads run on parallel workers (the app's AX server
            // overlaps them), then elements are numbered in the same order as a sequential walk.
            var level: [(AXUIElement, Int, String?)] = AX.elements(win, kAXChildrenAttribute).map { ($0, 1, nil) }
            var lastLabelByParent: [String: String] = [:]
            while !level.isEmpty, !truncated {
              let tRead = DispatchTime.now()
              let values = AX.batch(level.map(\.0), AX.batchAttributes, workers: workers)
              readMs += Double(DispatchTime.now().uptimeNanoseconds - tRead.uptimeNanoseconds) / 1e6
              var next: [(AXUIElement, Int, String?)] = []
              for (i, (el, depth, parentRef)) in level.enumerated() {
                if counter >= options.maxElements { truncated = true; break }
                let v = values[i]
                let role = AX.stringValue(v[0]) ?? "AXUnknown"
                if skippedRoles.contains(role) { continue }
                counter += 1
                let ref = "e\(counter)"
                registry[ref] = el
                let title = AX.stringValue(v[2])
                let rawValue = v[3]
                var value = AX.stringValue(rawValue)
                if let s = value, s.count > 400 { value = String(s.prefix(400)) + "…" }
                let frame: ScreenRect? = {
                    guard let p = AX.point(v[6]), let s = AX.size(v[7]) else { return nil }
                    return ScreenRect(x: p.x, y: p.y, width: s.width, height: s.height)
                }()
                var children = (v[9] as? [AXUIElement]) ?? []
                var hiddenRows: Int?
                // A long table, outline or list is walked only through its visible rows (plus its column header): the
                // rest cannot be acted on without scrolling and would swamp the observation (Finder lists: 1500 → ~150).
                if children.count > 40, collectionRoles.contains(role) {
                    let visible = AX.elements(el, role == "AXList" || role == "AXGrid" ? "AXVisibleChildren" : kAXVisibleRowsAttribute)
                    if !visible.isEmpty, visible.count < children.count {
                        let total = role == "AXList" || role == "AXGrid" ? children.count : AX.elements(el, kAXRowsAttribute).count
                        hiddenRows = max(0, total - visible.count)
                        children = (AX.element(el, kAXHeaderAttribute).map { [$0] } ?? []) + visible
                    }
                }
                var element = UIElement(
                    ref: ref, role: role, subrole: AX.stringValue(v[1]), title: title, value: value,
                    description: AX.stringValue(v[4]), identifier: AX.stringValue(v[5]), frame: frame,
                    enabled: AX.boolValue(v[8]) ?? true, focused: false,
                    selected: AX.boolValue(v[10]) ?? false, actions: [], depth: depth, parentRef: parentRef,
                    windowRef: wref, childCount: children.count)
                element.hiddenRows = hiddenRows
                // Placeholders only exist on text inputs, so they are read for those alone instead of on every element.
                if textInputRoles.contains(role), title == nil {
                    element.placeholder = AX.string(el, "AXPlaceholderValue")
                }
                if let inferred = Self.inferredActions[role] {
                    element.actions = inferred
                } else if UIElement.interactiveRoles.contains(role) || role == "AXGroup" && children.isEmpty {
                    if AX.debugCounters { AX.counterLock.withLock { AX.actionReads += 1 } }
                    element.actions = AX.actions(el).filter { $0 != "AXShowMenu" || role == "AXPopUpButton" }
                }
                let parentKey = parentRef ?? wref
                if labelRoles.contains(role), let text = (value ?? title)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    lastLabelByParent[parentKey] = text
                } else if element.isInteractive, let near = lastLabelByParent.removeValue(forKey: parentKey) {
                    // A label names the first control after it (a width field), not the unit menu beside that field.
                    if element.label == nil { element.nearbyLabel = near }
                }
                if let fe = focusedEl, CFEqual(fe, el) { focusedRef = ref; element.focused = true }
                elements.append(element)
                if depth < options.maxDepth {
                    for c in children { next.append((c, depth + 1, ref)) }
                }
              }
              level = next
            }
            if truncated { break }
        }
        // An in-place editor (a list item being renamed) can hold keyboard focus without being in the tree: add it, so
        // plans and waits can see it.
        if focusedRef == nil, let fe = focusedEl, counter < options.maxElements {
            let v = AX.batch(fe, AX.batchAttributes)
            let role = AX.stringValue(v[0]) ?? "AXUnknown"
            let frame: ScreenRect? = {
                guard let p = AX.point(v[6]), let s = AX.size(v[7]) else { return nil }
                return ScreenRect(x: p.x, y: p.y, width: s.width, height: s.height)
            }()
            counter += 1
            let ref = "e\(counter)"
            registry[ref] = fe
            var element = UIElement(ref: ref, role: role, subrole: AX.stringValue(v[1]), title: AX.stringValue(v[2]), value: AX.stringValue(v[3]),
                                    description: AX.stringValue(v[4]), identifier: AX.stringValue(v[5]), frame: frame,
                                    enabled: AX.boolValue(v[8]) ?? true, focused: true, selected: false, actions: [], depth: 1,
                                    parentRef: nil, windowRef: windows.first?.ref, childCount: 0)
            element.actions = Self.inferredActions[role] ?? []
            elements.append(element)
            focusedRef = ref
        }
        assignRowLabels(&elements)
        Self.nameLoneFields(&elements, windows: windows)
        if AX.debugCounters {
            let t = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            FileHandle.standardError.write(Data("snapshot: \(elements.count) elements, element reads \(Int(readMs)) ms, batch fallbacks \(AX.batchFallbacks), action reads \(AX.actionReads), \(Int(t)) ms\n".utf8))
            AX.counterLock.withLock { AX.batchFallbacks = 0; AX.actionReads = 0 }
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        return Result(
            snapshot: Snapshot(id: id, app: app, windows: windows, elements: elements, focusedRef: focusedRef,
                               truncated: truncated, durationMs: ms),
            registry: registry)
    }
}
