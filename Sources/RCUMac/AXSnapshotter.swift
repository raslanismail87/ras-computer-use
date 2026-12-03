import ApplicationServices
import Foundation
import RCUCore

/// What one batched read tells about an element.
struct AXRecord<Node> {
    var role = "AXUnknown"
    var subrole: String?
    var title: String?
    var value: String?
    var description: String?
    var identifier: String?
    var frame: ScreenRect?
    var enabled = true
    var selected = false
    /// Only a single re-read asks the element for this; the walk compares with the app's focused element instead.
    var focused = false
    var placeholder: String?
    var help: String?
    var minValue: Double?
    var maxValue: Double?
    var orientation: String?
    var rowStart: Int?
    var columnStart: Int?
    var index: Int?
    var children: [Node] = []
    var selectedCells: [Node] = []
    /// Only a single re-read asks for it.
    var parent: Node?
    /// False when the element did not answer the read (it is gone, or its app is busy): nothing more is asked of it.
    var answered = true
    /// The app did not answer in time, so what the element is and holds stays unknown. A gone element holds nothing.
    var stalled = false
}

struct AXWindowRecord {
    var title = ""
    var role = "AXWindow"
    var subrole: String?
    var frame: ScreenRect?
    var windowId: UInt32?
    /// The app did not answer in time: the window is there, what it is called stays unknown.
    var stalled = false
}

/// Where the walk reads from: the accessibility API of a running app, or a synthetic tree in tests.
protocol AXSource {
    associatedtype Node: Hashable
    /// Nil when the app did not answer in time (an app without windows lists none).
    func windows() -> [Node]?
    /// The window keyboard input reaches, one of `windows` or one the app does not list.
    func focusedWindow(among windows: [Node]) -> Node?
    func mainWindow() -> Node?
    func focusedElement() -> Node?
    func window(_ node: Node) -> AXWindowRecord
    /// Nil when the app did not answer in time.
    func children(ofWindow node: Node) -> [Node]?
    /// One batched read per node, in input order.
    func read(_ nodes: [Node]) -> [AXRecord<Node>]
    /// One element read on its own, in one batched read: what `read` tells of it without its children, with its own
    /// word on keyboard focus and with its parent. Nil when it is gone or does not answer.
    func single(_ node: Node) -> AXRecord<Node>?
    func actions(_ nodes: [Node]) -> [[String]]
    /// The header and the rows in view of a long table, outline or list, and how many of its rows are out of view;
    /// nil when the collection does not tell them apart.
    func rowsInView(of node: Node, role: String, children: Int) -> (children: [Node], hidden: Int)?
}

/// The accessibility tree of a running app.
struct LiveAXSource: AXSource {
    let app: AXUIElement

    init(pid: pid_t) { app = AX.app(pid) }

    func windows() -> [AXUIElement]? { AX.listed(app, kAXWindowsAttribute) }
    func focusedWindow(among windows: [AXUIElement]) -> AXUIElement? { Background.keyboardWindow(app, among: windows) }
    func mainWindow() -> AXUIElement? { AX.element(app, kAXMainWindowAttribute) }
    func focusedElement() -> AXUIElement? { AX.element(app, kAXFocusedUIElementAttribute) }

    func window(_ node: AXUIElement) -> AXWindowRecord {
        switch AX.answer(node, [kAXTitleAttribute, kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute]) {
        case .values(let v):
            return AXWindowRecord(title: AX.stringValue(v[0]) ?? "", role: AX.stringValue(v[1]) ?? "AXWindow", subrole: AX.stringValue(v[2]),
                                  frame: AX.frame(position: v[3], size: v[4]), windowId: AX.windowId(node))
        case .gone: return AXWindowRecord()
        case .stalled: return AXWindowRecord(stalled: true)
        }
    }

    func children(ofWindow node: AXUIElement) -> [AXUIElement]? { AX.listed(node, kAXChildrenAttribute) }

    func read(_ nodes: [AXUIElement]) -> [AXRecord<AXUIElement>] {
        AX.answers(nodes, AX.batchAttributes, workers: AXSnapshotter.workers).map { answer in
            var silent = AXRecord<AXUIElement>()
            silent.answered = false
            switch answer {
            case .values(let values): return Self.record(values)
            case .gone: return silent
            case .stalled:
                silent.stalled = true
                return silent
            }
        }
    }

    func single(_ node: AXUIElement) -> AXRecord<AXUIElement>? {
        guard let v = AX.read(node, AX.singleAttributes), AX.stringValue(v[AX.Slot.role]) != nil else { return nil }
        return Self.record(v, single: true)
    }

    func actions(_ nodes: [AXUIElement]) -> [[String]] { AX.actions(nodes, workers: AXSnapshotter.workers) }

    func rowsInView(of node: AXUIElement, role: String, children: Int) -> (children: [AXUIElement], hidden: Int)? {
        AXUIElementSetMessagingTimeout(node, AX.messagingTimeout)
        let flat = role == "AXList" || role == "AXGrid"
        let visible = AX.elements(node, flat ? "AXVisibleChildren" : kAXVisibleRowsAttribute)
        guard !visible.isEmpty, visible.count < children else { return nil }
        let total = flat ? children : AX.count(node, kAXRowsAttribute) ?? visible.count
        return ((AX.element(node, kAXHeaderAttribute).map { [$0] } ?? []) + visible, max(0, total - visible.count))
    }

    /// Decodes the values of `AX.batchAttributes`, or of `AX.singleAttributes` for a single re-read.
    static func record(_ v: [CFTypeRef?], single: Bool = false) -> AXRecord<AXUIElement> {
        var r = AXRecord<AXUIElement>()
        r.role = AX.stringValue(v[AX.Slot.role]) ?? "AXUnknown"
        r.subrole = AX.stringValue(v[AX.Slot.subrole])
        r.title = AX.stringValue(v[AX.Slot.title])
        r.value = AX.stringValue(v[AX.Slot.value])
        r.description = AX.stringValue(v[AX.Slot.description])
        r.identifier = AX.stringValue(v[AX.Slot.identifier])
        r.frame = AX.frame(position: v[AX.Slot.position], size: v[AX.Slot.size])
        r.enabled = AX.boolValue(v[AX.Slot.enabled]) ?? true
        r.selected = AX.boolValue(v[AX.Slot.selected]) ?? false
        r.placeholder = AX.stringValue(v[AX.Slot.placeholder])
        r.help = AX.stringValue(v[AX.Slot.help])
        r.minValue = AX.number(v[AX.Slot.minValue])
        r.maxValue = AX.number(v[AX.Slot.maxValue])
        switch AX.stringValue(v[AX.Slot.orientation]) {
        case "AXHorizontalOrientation": r.orientation = "horizontal"
        case "AXVerticalOrientation": r.orientation = "vertical"
        default: break
        }
        r.rowStart = AX.rangeStart(v[AX.Slot.rowRange])
        r.columnStart = AX.rangeStart(v[AX.Slot.columnRange])
        r.index = AX.index(v[AX.Slot.index])
        if single {
            r.focused = AX.boolValue(v[AX.Slot.focused]) ?? false
            if let parent = v[AX.Slot.parent], CFGetTypeID(parent) == AXUIElementGetTypeID() { r.parent = (parent as! AXUIElement) }
            r.selectedCells = (v[AX.Slot.singleSelectedCells] as? [AXUIElement]) ?? []
        } else {
            r.children = (v[AX.Slot.children] as? [AXUIElement]) ?? []
            r.selectedCells = (v[AX.Slot.selectedCells] as? [AXUIElement]) ?? []
        }
        return r
    }
}

/// Keeps the ref an element or window of one app was first given, so that a ref names the same thing in every
/// snapshot of this process: a caller can act on a ref from an earlier observation, and two snapshots can be compared
/// ref by ref. A number is never given twice; what the app has let go of leaves its number unused.
final class RefTable<Node: Hashable>: @unchecked Sendable {
    private let lock = NSLock()
    private var elements: [Node: Int] = [:]
    private var windows: [Node: Int] = [:]
    private var windowIds: [UInt32: Int] = [:]
    private var seen: [Node: UInt64] = [:]
    private var walk: UInt64 = 0
    private var lastElement = 0
    private var lastWindow = 0
    /// Entries kept before those of elements not met in the latest walks are dropped.
    private let capacity: Int

    init(capacity: Int = 40_000) { self.capacity = capacity }

    /// No walk has used the table yet: no ref of it has been handed to anyone.
    var isUnused: Bool { lock.withLock { walk == 0 && lastElement == 0 && lastWindow == 0 } }

    /// Starts the numbering again. Only for a table whose refs nobody was given: a first read that found an app's
    /// tree still hollow is read again, and numbers what it then finds in reading order, as a first read does. (Two
    /// processes that each read the app once, `rcu look` and then `rcu act`, so number alike.)
    func reset() {
        lock.withLock {
            elements = [:]
            windows = [:]
            windowIds = [:]
            seen = [:]
            walk = 0
            lastElement = 0
            lastWindow = 0
        }
    }

    func element(_ node: Node) -> String {
        lock.withLock {
            seen[node] = walk
            if let n = elements[node] { return "e\(n)" }
            lastElement += 1
            elements[node] = lastElement
            return "e\(lastElement)"
        }
    }

    /// A window is the one the window server knows by `id`, whichever element the app hands out for it; without an
    /// id it is its element.
    func window(_ node: Node?, id: UInt32?) -> String {
        lock.withLock {
            if let n = id.flatMap({ windowIds[$0] }) ?? node.flatMap({ windows[$0] }) {
                if let id { windowIds[id] = n }
                if let node { windows[node] = n }
                return "w\(n)"
            }
            lastWindow += 1
            if let id { windowIds[id] = lastWindow }
            if let node { windows[node] = lastWindow }
            return "w\(lastWindow)"
        }
    }

    /// A walk has ended. Elements no walk has met for a while are forgotten once the table is large; their numbers
    /// stay unused, so a ref to one of them names nothing.
    func endWalk() {
        lock.withLock {
            walk += 1
            guard elements.count > capacity else { return }
            let keep = walk > 12 ? walk - 12 : 0
            for (node, last) in seen where last < keep {
                elements[node] = nil
                seen[node] = nil
            }
        }
    }
}

/// Walks an app's windows with batched attribute reads and produces a referenced element list.
struct AXSnapshotter {
    struct Result {
        var snapshot: Snapshot
        var registry: [String: AXUIElement]
    }

    private static let labelRoles: Set<String> = ["AXStaticText"]
    /// Roles whose actions are fixed by AppKit/Qt semantics; skipping the per-element action IPC saves ~10–20 % of a walk.
    /// These lists are the role's standard actions, not what the element answered: an extra action one of them offers
    /// (its context menu, scrolling into view) is not listed.
    /// Cells, rows and links come by the hundred (a table, a page): a link is pressed. A cell or row states no action
    /// here although some offer a press (a web grid); `MacDesktop`'s press asks the element itself and clicks it when
    /// it offers none, so a caller that wants the press sends one for these roles without consulting this list.
    private static let inferredActions: [String: [String]] = [
        "AXButton": ["AXPress"], "AXCheckBox": ["AXPress"], "AXRadioButton": ["AXPress"], "AXMenuItem": ["AXPress"],
        "AXMenuButton": ["AXPress", "AXShowMenu"], "AXPopUpButton": ["AXPress", "AXShowMenu"], "AXDisclosureTriangle": ["AXPress"],
        "AXIncrementor": ["AXIncrement", "AXDecrement"], "AXSlider": ["AXIncrement", "AXDecrement"],
        "AXTextField": ["AXConfirm"], "AXSearchField": ["AXConfirm"], "AXTextArea": [], "AXStaticText": [],
        "AXLink": ["AXPress"], "AXCell": [], "AXRow": [],
    ]
    private static let skippedRoles: Set<String> = ["AXMenuBar"]
    /// A panel whose only text field carries no name of its own ("Go to Folder") names that field after itself. A
    /// window in `partial` was not read to its end, so a field of it may not be its only one.
    static func nameLoneFields(_ elements: inout [UIElement], windows: [WindowInfo], partial: Set<String> = []) {
        for w in windows where !w.title.isEmpty && !partial.contains(w.ref) {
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
    /// A leaf of these roles is a custom control as often as decoration: only its actions tell which.
    private static let customRoles: Set<String> = ["AXGroup", "AXUnknown", "AXImage", "AXLayoutItem"]
    private static let rangedRoles: Set<String> = ["AXSlider", "AXScrollBar", "AXIncrementor", "AXSplitter"]
    /// Values are kept whole up to this length (checks compare against them); text for a planner is clipped on rendering.
    static let valueCap = WaitHub.shownValueLimit

    /// For form fields: the closest static text to the left whose vertical centre lies within the field's row. A text
    /// in a table's row labels only what is in that row, and a row or cell is named by what it shows: a file list's
    /// rows are not labelled by the sidebar that happens to stand left of them.
    static func assignRowLabels(_ elements: inout [UIElement]) {
        let texts = elements.filter { $0.role == "AXStaticText" && $0.frame != nil && ($0.value ?? $0.title)?.isEmpty == false }
        guard !texts.isEmpty else { return }
        let position = Dictionary(elements.enumerated().map { ($1.ref, $0) }, uniquingKeysWith: { a, _ in a })
        // The row an element lies in, else the table or list around it.
        func place(_ el: UIElement) -> String? {
            var ref = el.parentRef, collection: String?
            var steps = 0
            while let r = ref, let i = position[r], steps < 64 {
                if elements[i].role == "AXRow" { return r }
                if collection == nil, collectionRoles.contains(elements[i].role) { collection = r }
                ref = elements[i].parentRef
                steps += 1
            }
            return collection
        }
        let textPlaces = texts.map(place)
        let controls = elements.filter { $0.isInteractive && $0.role != "AXStaticText" && $0.frame != nil && $0.frame!.height < 80 }
        for i in elements.indices where elements[i].isInteractive && !["AXStaticText", "AXRow", "AXCell"].contains(elements[i].role) {
            guard let f = elements[i].frame, f.height < 80 else { continue }
            let here = place(elements[i])
            var best: (String, Double)?
            for (t, textPlace) in zip(texts, textPlaces) where t.windowRef == elements[i].windowRef && textPlace == here {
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

    /// Gives rows and cells the index their app did not state, so every table reads as a grid.
    static func placeCells(_ elements: inout [UIElement]) {
        guard elements.contains(where: { ($0.role == "AXCell" || $0.role == "AXRow") && $0.row == nil }) else { return }
        let places = ObservationRenderer.gridPlaces(elements)
        for i in elements.indices {
            guard let place = places[elements[i].ref] else { continue }
            elements[i].row = place.row
            if let column = place.column { elements[i].column = column }
        }
    }

    static let workers = max(1, Int(ProcessInfo.processInfo.environment["RCU_AX_WORKERS"] ?? "") ?? 2)

    static func snapshot(app: AppRef, id: UInt64, options: SnapshotOptions, refs: RefTable<AXUIElement>? = nil) -> Result {
        let walked = walk(LiveAXSource(pid: app.pid), app: app, id: id, options: options, refs: refs)
        return Result(snapshot: walked.snapshot, registry: walked.registry)
    }

    /// Reads one element again in a single batched IPC: its role, names, value, frame and enabled, focused and selected
    /// state, as a snapshot would report them. Its place in the tree, the labels found beside it and its read actions
    /// are the snapshot's to keep (`UIElement.refreshed(from:)`). Nil when the element is gone or does not answer.
    /// A table cell that does not call itself selected costs up to three more reads: its table is asked.
    static func read(_ el: AXUIElement, ref: String) -> UIElement? {
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)
        return read(el, ref: ref, from: LiveAXSource(pid: pid))
    }

    static func read<S: AXSource>(_ node: S.Node, ref: String, from source: S) -> UIElement? {
        guard let r = source.single(node) else { return nil }
        var element = element(r, ref: ref, whole: true)
        if r.role == "AXCell", !element.selected { element.selected = tableSelects(node, parent: r.parent, in: source) }
        return element
    }

    /// Whether the table a cell is in names it among its selected cells. A spreadsheet tells its selection there and
    /// not on each cell, and a walk reads it there too.
    static func tableSelects<S: AXSource>(_ cell: S.Node, parent: S.Node?, in source: S) -> Bool {
        var node = parent
        for _ in 0..<3 {
            guard let n = node, let r = source.single(n) else { return false }
            if r.selectedCells.contains(cell) { return true }
            if collectionRoles.contains(r.role) { return false }
            node = r.parent
        }
        return false
    }

    /// The element holding keyboard focus, read without walking the tree: one IPC to find it and one batched read.
    /// Its ref is empty: the caller names it by the snapshot that holds it (`ref(of:pid:newestFirst:)`).
    static func focused(pid: pid_t) -> (node: AXUIElement, element: UIElement)? {
        guard let el = AX.element(AX.app(pid), kAXFocusedUIElementAttribute), var element = read(el, ref: "") else { return nil }
        element.focused = true
        return (el, element)
    }

    /// The ref a snapshot gave an element (nil when that snapshot does not hold it).
    static func ref<Node: Hashable>(of node: Node, in registry: [String: Node]) -> String? {
        registry.first { $0.key.hasPrefix("e") && $0.value == node }?.key
    }

    /// The ref an app's newest snapshot gave an element. Only the first registry (newest first) that is the app's and
    /// read any element is asked: an older snapshot numbers its elements differently, so its ref would name another
    /// element to whoever holds the newer one. Nil when that snapshot does not hold the element.
    static func ref<Node: Hashable>(of node: Node, newestFirst registries: some Sequence<[String: Node]>,
                                    belongs: ([String: Node]) -> Bool) -> String? {
        for registry in registries where registry.keys.contains(where: { $0.hasPrefix("e") }) && belongs(registry) {
            return ref(of: node, in: registry)
        }
        return nil
    }

    static func ref(of el: AXUIElement, pid: pid_t, newestFirst registries: some Sequence<[String: AXUIElement]>) -> String? {
        ref(of: el, newestFirst: registries) { registry in
            guard let any = registry.first?.value else { return false }
            var owner: pid_t = 0
            AXUIElementGetPid(any, &owner)
            return owner == pid
        }
    }

    /// The element one batched read describes. Where it sits in the tree is the caller's knowledge.
    static func element<Node>(_ r: AXRecord<Node>, ref: String, depth: Int = 0, parentRef: String? = nil, windowRef: String? = nil,
                              childCount: Int = 0, whole: Bool = false) -> UIElement {
        var value = r.value
        // A walk keeps long values short; one element read by itself is read for its text, all of it.
        if !whole, let s = value, s.count > valueCap { value = String(s.prefix(valueCap)) + "…" }
        var element = UIElement(
            ref: ref, role: r.role, subrole: r.subrole, title: r.title, value: value, description: r.description,
            identifier: r.identifier, frame: r.frame, enabled: r.enabled, focused: r.focused, selected: r.selected,
            actions: inferredActions[r.role] ?? [], depth: depth, parentRef: parentRef, windowRef: windowRef, childCount: childCount)
        // Placeholders only exist on text inputs.
        if textInputRoles.contains(r.role), r.title == nil { element.placeholder = r.placeholder }
        // A tooltip names a control that says nothing else about itself (an icon-only tool button).
        if element.ownName == nil, !labelRoles.contains(r.role), let help = r.help?.trimmingCharacters(in: .whitespacesAndNewlines), !help.isEmpty {
            element.help = String(help.prefix(120))
        }
        switch r.role {
        case "AXRow": element.row = r.index
        case "AXColumn": element.column = r.index
        default:
            element.row = r.rowStart
            element.column = r.columnStart
        }
        element.minValue = r.minValue
        element.maxValue = r.maxValue
        if r.minValue != nil || r.maxValue != nil || rangedRoles.contains(r.role) { element.orientation = r.orientation }
        return element
    }

    /// With `refs`, elements and windows keep the refs earlier walks gave them; without, every walk numbers them
    /// afresh in the order it reads them.
    static func walk<S: AXSource>(_ source: S, app: AppRef, id: UInt64, options: SnapshotOptions,
                                  refs: RefTable<S.Node>? = nil) -> (snapshot: Snapshot, registry: [String: S.Node]) {
        let start = DispatchTime.now()
        var registry: [String: S.Node] = [:]
        var elements: [UIElement] = []
        var windows: [WindowInfo] = []
        var counter = 0
        // The element limit was reached: no later window is read.
        var truncated = false
        // Children below `maxDepth` were left out.
        var deepCut = false
        // Part of the app did not answer in time: what is missing from the snapshot is then no proof of its absence.
        // The app is busy, and every further request would wait out the timeout as well: no more elements are read.
        var stalled = false
        // Windows not read to their end.
        var partial = Set<String>()
        var readMs = 0.0
        var actionReads = 0

        let tHead = DispatchTime.now()
        let listed = source.windows()
        if listed == nil { stalled = true }
        var windowNodes = listed ?? []
        let focusedWindow = source.focusedWindow(among: windowNodes)
        let mainWindow = source.mainWindow()
        if let fw = focusedWindow, !windowNodes.contains(fw) { windowNodes.insert(fw, at: 0) }
        windowNodes = windowNodes.filter { $0 == focusedWindow } + windowNodes.filter { $0 != focusedWindow }
        if !options.allWindows { windowNodes = Array(windowNodes.prefix(1)) }
        // A snapshot that only lists windows reads nothing below them.
        let focusedNode = options.maxElements > 0 ? source.focusedElement() : nil
        // Without a focused or main window nothing says which window matters: all are read.
        let anchored = windowNodes.contains { $0 == focusedWindow || $0 == mainWindow }
        var focusedRef: String?
        var selectedCells = Set<S.Node>()
        if AX.debugCounters { Diagnostics.write("snapshot head: \(Int(Double(DispatchTime.now().uptimeNanoseconds - tHead.uptimeNanoseconds) / 1e6)) ms\n") }

        // An app lists a panel as a window of its own and as a sheet of the window it belongs to: what is in it is
        // reached twice. It is listed where it was reached first (the focused window comes first).
        var reached = Set<S.Node>()
        var placedFocused = false
        // The focused element can be missing from the tree: an in-place editor (a list item being renamed) is no child
        // of anything, and a tree cut at the element limit may end before it. Plans and waits need it either way.
        // It is placed right after the window it belongs to is walked, so it gets the same ref whether the snapshot
        // goes on to other windows or not (`look` of the focused window alone, and `act`, read the same refs).
        func placeFocused() {
            guard focusedRef == nil, !stalled, let node = focusedNode, let r = source.single(node) else { return }
            // It hangs under the nearest of its parents the snapshot holds (an element, else a window), so what it is
            // in (a sheet, which takes its window's input) stays known. One read per parent on the way up.
            let known = Dictionary(registry.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })
            var above = r.parent
            var holder: String?
            for _ in 0..<options.maxDepth {
                guard let p = above else { break }
                if let ref = known[p] { holder = ref; break }
                above = source.single(p)?.parent
            }
            let parent = holder.flatMap { ref in elements.first { $0.ref == ref } }
            let window = parent != nil ? parent?.windowRef : holder ?? (windows.first(where: \.isFocused) ?? windows.first)?.ref
            counter += 1
            let ref = refs?.element(node) ?? "e\(counter)"
            registry[ref] = node
            var element = Self.element(r, ref: ref, depth: (parent?.depth ?? 0) + 1, parentRef: parent?.ref, windowRef: window)
            element.focused = true
            elements.append(element)
            focusedRef = ref
            placedFocused = true
        }
        for (wi, win) in windowNodes.enumerated() {
            let record = source.window(win)
            let wref = refs?.window(win, id: record.windowId) ?? "w\(wi + 1)"
            registry[wref] = win
            if record.stalled { stalled = true }
            let isFocused = win == focusedWindow, isMain = win == mainWindow
            // Every window is listed. Its elements are read for the window in use, the main window, and dialogs and
            // panels (which belong to the work in front); other documents cost a walk each and are read on request.
            let walked = options.maxElements > 0 && !truncated
                && (options.walkAllWindows || !anchored || isFocused || isMain || record.subrole != "AXStandardWindow")
            var info = WindowInfo(ref: wref, title: record.title, role: record.role, subrole: record.subrole, frame: record.frame,
                                  isMain: isMain, isFocused: isFocused, windowId: record.windowId)
            info.walked = walked
            windows.append(info)
            guard walked else { continue }
            if stalled {
                partial.insert(wref)
                continue
            }

            // Breadth-first, one level at a time: the level's batched reads run on parallel workers (the app's AX server
            // overlaps them), then elements are numbered in the same order as a sequential walk.
            let roots = source.children(ofWindow: win)
            if roots == nil {
                stalled = true
                partial.insert(wref)
            }
            var level: [(node: S.Node, depth: Int, parent: String?)] = (roots ?? []).map { ($0, 1, nil) }
            var lastLabelByParent: [String: String] = [:]
            while !level.isEmpty {
                let room = options.maxElements - counter
                // Only what still fits is read: a wide level (a long page, a big table) is not fetched to be dropped.
                if level.count > room {
                    level.removeSubrange(max(0, room)...)
                    truncated = true
                    partial.insert(wref)
                }
                if level.isEmpty { break }
                let tRead = DispatchTime.now()
                let records = source.read(level.map(\.node))
                readMs += Double(DispatchTime.now().uptimeNanoseconds - tRead.uptimeNanoseconds) / 1e6
                var built: [(element: UIElement, node: S.Node, children: [S.Node])] = []
                built.reserveCapacity(level.count)
                var unknownActions: [Int] = []
                for (i, item) in level.enumerated() {
                    let r = records[i]
                    if r.stalled {
                        stalled = true
                        partial.insert(wref)
                    }
                    if skippedRoles.contains(r.role) { continue }
                    if !reached.insert(item.node).inserted { continue }
                    // The focused element was placed after its own window already: it is listed once.
                    if placedFocused, item.node == focusedNode { continue }
                    counter += 1
                    let ref = refs?.element(item.node) ?? "e\(counter)"
                    registry[ref] = item.node
                    var children = r.children
                    var hiddenRows: Int?
                    // A long table, outline or list is walked only through its visible rows (plus its column header): the
                    // rest cannot be acted on without scrolling and would swamp the observation (Finder lists: 1500 → ~150).
                    if !stalled, children.count > 40, collectionRoles.contains(r.role),
                       let rows = source.rowsInView(of: item.node, role: r.role, children: children.count) {
                        children = rows.children
                        hiddenRows = rows.hidden
                    }
                    var element = Self.element(r, ref: ref, depth: item.depth, parentRef: item.parent, windowRef: wref, childCount: children.count)
                    element.hiddenRows = hiddenRows
                    // A spreadsheet tells its selection on the table, not on each cell.
                    selectedCells.formUnion(r.selectedCells)
                    if r.role == "AXCell", selectedCells.contains(item.node) { element.selected = true }
                    // Roles with fixed actions skip the action read; the others are read together, after the level.
                    if r.answered, inferredActions[r.role] == nil,
                       UIElement.interactiveRoles.contains(r.role) || children.isEmpty && customRoles.contains(r.role) {
                        unknownActions.append(built.count)
                    }
                    built.append((element, item.node, children))
                }
                if !unknownActions.isEmpty, !stalled {
                    actionReads += unknownActions.count
                    let read = source.actions(unknownActions.map { built[$0].node })
                    for (k, i) in unknownActions.enumerated() { built[i].element.actions = read[k] }
                }
                var next: [(node: S.Node, depth: Int, parent: String?)] = []
                for (var element, node, children) in built {
                    let parentKey = element.parentRef ?? wref
                    if labelRoles.contains(element.role), let text = (element.value ?? element.title)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                        lastLabelByParent[parentKey] = text
                    } else if element.isInteractive, let near = lastLabelByParent.removeValue(forKey: parentKey) {
                        // A label names the first control after it (a width field), not the unit menu beside that field.
                        if element.ownName == nil { element.nearbyLabel = near }
                    }
                    if node == focusedNode {
                        focusedRef = element.ref
                        element.focused = true
                    }
                    elements.append(element)
                    if element.depth < options.maxDepth {
                        for c in children { next.append((c, element.depth + 1, element.ref)) }
                    } else if !children.isEmpty {
                        deepCut = true
                        partial.insert(wref)
                    }
                }
                level = stalled ? [] : next
            }
            if isFocused { placeFocused() }
        }
        placeFocused()
        refs?.endWalk()
        assignRowLabels(&elements)
        Self.nameLoneFields(&elements, windows: windows, partial: partial)
        Self.placeCells(&elements)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        if AX.debugCounters {
            Diagnostics.write("snapshot: \(elements.count) elements, element reads \(Int(readMs)) ms, batch fallbacks \(AX.batchFallbacks), action reads \(actionReads), \(Int(ms)) ms\n")
            AX.counterLock.withLock { AX.batchFallbacks = 0 }
        }
        return (Snapshot(id: id, app: app, windows: windows, elements: elements, focusedRef: focusedRef,
                         truncated: truncated || deepCut, unanswered: stalled, durationMs: ms), registry)
    }
}
