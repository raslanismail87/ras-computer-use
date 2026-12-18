@preconcurrency import ApplicationServices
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

/// What one batched read tells about the app's top-level window and focus state.
struct AXAppHeader<Node> {
    var windows: [Node]?
    var focusedWindow: Node?
    var mainWindow: Node?
    var focusedElement: Node?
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
    /// Batched top-level app header read (defaults to separate calls for synthetic test sources).
    func appHeader(includeFocusedElement: Bool) -> AXAppHeader<Node>
    /// Reads window metadata and, when `includeChildren` is true, optionally folds `kAXChildrenAttribute` into the same IPC.
    func window(_ node: Node, includeChildren: Bool) -> (record: AXWindowRecord, children: [Node]?, loadedChildren: Bool)
}

extension AXSource {
    func appHeader(includeFocusedElement: Bool) -> AXAppHeader<Node> {
        let listed = windows()
        let windowNodes = listed ?? []
        let focusedWin = focusedWindow(among: windowNodes)
        let mainWin = mainWindow()
        let focusedEl = includeFocusedElement ? focusedElement() : nil
        return AXAppHeader(windows: listed, focusedWindow: focusedWin, mainWindow: mainWin, focusedElement: focusedEl)
    }

    func window(_ node: Node, includeChildren: Bool) -> (record: AXWindowRecord, children: [Node]?, loadedChildren: Bool) {
        (window(node), nil, false)
    }
}

/// Thread-safe latch capturing whether any AX read in a snapshot encountered `kAXErrorAPIDisabled`.
final class AXDeniedLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var _denied = false
    var denied: Bool { lock.withLock { _denied } }
    func mark() { lock.withLock { _denied = true } }
}

/// The accessibility tree of a running app.
struct LiveAXSource: AXSource {
    let app: AXUIElement
    let denied = AXDeniedLatch()

    init(pid: pid_t) { app = AX.app(pid) }

    func windows() -> [AXUIElement]? {
        switch AX.listedResult(app, kAXWindowsAttribute) {
        case .items(let items): return items
        case .stalled: return nil
        case .permissionDenied: denied.mark(); return nil
        }
    }
    func focusedWindow(among windows: [AXUIElement]) -> AXUIElement? { Background.keyboardWindow(app, among: windows) }
    func mainWindow() -> AXUIElement? { AX.element(app, kAXMainWindowAttribute) }
    func focusedElement() -> AXUIElement? { AX.element(app, kAXFocusedUIElementAttribute) }

    func appHeader(includeFocusedElement: Bool) -> AXAppHeader<AXUIElement> {
        let attrs = includeFocusedElement
            ? [kAXWindowsAttribute, kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXFocusedUIElementAttribute]
            : [kAXWindowsAttribute, kAXFocusedWindowAttribute, kAXMainWindowAttribute]
        switch AX.answer(app, attrs) {
        case .permissionDenied:
            denied.mark()
            return AXAppHeader(windows: nil, focusedWindow: nil, mainWindow: nil, focusedElement: nil)
        case .stalled:
            return AXAppHeader(windows: nil, focusedWindow: nil, mainWindow: nil, focusedElement: nil)
        case .gone:
            return AXAppHeader(windows: [], focusedWindow: nil, mainWindow: nil, focusedElement: nil)
        case .values(let v):
            let wins = (v[0] as? [AXUIElement]) ?? []
            let rawFocusedWin = v[1].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
            let mainWin = v[2].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
            let focusedEl = includeFocusedElement ? v[3].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil } : nil
            let focusedWin = Background.keyboardWindow(among: wins, focusedElement: focusedEl, focusedWindow: rawFocusedWin)
            return AXAppHeader(windows: wins, focusedWindow: focusedWin, mainWindow: mainWin, focusedElement: focusedEl)
        }
    }

    func window(_ node: AXUIElement) -> AXWindowRecord {
        window(node, includeChildren: false).record
    }

    func window(_ node: AXUIElement, includeChildren: Bool) -> (record: AXWindowRecord, children: [AXUIElement]?, loadedChildren: Bool) {
        let attrs = includeChildren
            ? [kAXTitleAttribute, kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute]
            : [kAXTitleAttribute, kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute]
        switch AX.answer(node, attrs) {
        case .values(let v):
            guard let role = AX.stringValue(v[1]), !role.isEmpty, role != "AXUnknown" else {
                return (AXWindowRecord(stalled: true), nil, includeChildren)
            }
            let rec = AXWindowRecord(title: AX.stringValue(v[0]) ?? "", role: role, subrole: AX.stringValue(v[2]),
                                     frame: AX.frame(position: v[3], size: v[4]), windowId: AX.windowId(node))
            if includeChildren {
                return (rec, (v[5] as? [AXUIElement]) ?? [], true)
            }
            return (rec, nil, false)
        case .gone:
            return (AXWindowRecord(stalled: true), nil, includeChildren)
        case .permissionDenied:
            denied.mark()
            return (AXWindowRecord(stalled: true), nil, includeChildren)
        case .stalled:
            return (AXWindowRecord(stalled: true), nil, includeChildren)
        }
    }

    func children(ofWindow node: AXUIElement) -> [AXUIElement]? {
        switch AX.listedResult(node, kAXChildrenAttribute) {
        case .items(let items): return items
        case .stalled: return nil
        case .permissionDenied: denied.mark(); return nil
        }
    }

    func read(_ nodes: [AXUIElement]) -> [AXRecord<AXUIElement>] {
        AX.answers(nodes, AX.batchAttributes, workers: AXSnapshotter.workers).map { answer in
            var silent = AXRecord<AXUIElement>()
            silent.answered = false
            switch answer {
            case .values(let values): return Self.record(values)
            case .gone: return silent
            case .permissionDenied:
                denied.mark()
                silent.stalled = true
                return silent
            case .stalled:
                silent.stalled = true
                return silent
            }
        }
    }

    func single(_ node: AXUIElement) -> AXRecord<AXUIElement>? {
        switch AX.answer(node, AX.singleAttributes) {
        case .values(let v):
            guard AX.stringValue(v[AX.Slot.role]) != nil else { return nil }
            return Self.record(v, single: true)
        case .permissionDenied:
            denied.mark()
            return nil
        case .gone, .stalled:
            return nil
        }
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
    private let pid: Int32?

    init(capacity: Int = 40_000, pid: Int32? = nil, seed: TaskEngine.ShownStates.RefCounters? = nil) {
        self.capacity = capacity
        self.pid = pid
        if let seed {
            self.lastElement = seed.lastElement
            self.lastWindow = seed.lastWindow
            self.windowIds = seed.windowIds
        }
    }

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

    /// Publishes current monotonic ref watermarks to `RefCounterStore.shared` for live hot-reload handoff.
    func syncCounters() {
        let state: (Int32, Int, Int, [UInt32: Int])? = lock.withLock {
            guard let pid else { return nil }
            return (pid, lastElement, lastWindow, windowIds)
        }
        if let (pid, lastEl, lastWin, winIds) = state {
            TaskEngine.ShownStates.RefCounterStore.shared.record(
                pid: pid, lastElement: lastEl, lastWindow: lastWin, windowIds: winIds
            )
        }
    }

    /// A walk has ended. Elements no walk has met for a while are forgotten once the table is large; their numbers
    /// stay unused, so a ref to one of them names nothing.
    func endWalk() {
        let state: (Int32, Int, Int, [UInt32: Int])? = lock.withLock {
            walk += 1
            if elements.count > capacity {
                let keep = walk > 12 ? walk - 12 : 0
                for (node, last) in seen where last < keep {
                    elements[node] = nil
                    seen[node] = nil
                }
            }
            guard let pid else { return nil }
            return (pid, lastElement, lastWindow, windowIds)
        }
        if let (pid, lastEl, lastWin, winIds) = state {
            TaskEngine.ShownStates.RefCounterStore.shared.record(
                pid: pid, lastElement: lastEl, lastWindow: lastWin, windowIds: winIds
            )
        }
    }
}

/// Walks an app's windows with batched attribute reads and produces a referenced element list.
struct AXSnapshotter {
    struct Result {
        var snapshot: Snapshot
        var registry: [String: AXUIElement]
        var permissionDenied = false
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
        "AXMenuBarItem": ["AXPress"], "AXTab": ["AXPress"], "AXSwitch": ["AXPress"], "AXColorWell": ["AXPress"],
        "AXMenuButton": ["AXPress", "AXShowMenu"], "AXPopUpButton": ["AXPress", "AXShowMenu"], "AXDisclosureTriangle": ["AXPress"],
        "AXIncrementor": ["AXIncrement", "AXDecrement"], "AXSlider": ["AXIncrement", "AXDecrement"],
        "AXTextField": ["AXConfirm"], "AXSearchField": ["AXConfirm"], "AXTextArea": [], "AXStaticText": [],
        "AXLink": ["AXPress"], "AXCell": [], "AXRow": [],
        "AXTabGroup": [], "AXToolbar": [], "AXScrollArea": [], "AXSplitGroup": [],
        "AXOutline": [], "AXTable": [], "AXList": [], "AXScrollBar": [], "AXSplitter": [], "AXHeading": [], "AXSheet": [],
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
    /// Single-child unlabeled wrapper chains of these roles (depth >= 3, e.g. Electron/Chromium DOM pyramids) are elided
    /// during the walk so semantic and off-viewport controls remain inside `maxElements`/`maxDepth` without truncation.
    private static let passThroughRoles: Set<String> = ["AXGroup", "AXLayoutItem", "AXUnknown"]
    private static let maxElidedChainHops = 64
    private static let rangedRoles: Set<String> = ["AXSlider", "AXScrollBar", "AXIncrementor", "AXSplitter"]
    /// Values are kept whole up to this length (checks compare against them); text for a planner is clipped on rendering.
    static let valueCap = WaitHub.shownValueLimit

    /// For form fields: the closest static text to the left whose vertical centre lies within the field's row. A text
    /// in a table's row labels only what is in that row, and a row or cell is named by what it shows: a file list's
    /// rows are not labelled by the sidebar that happens to stand left of them.
    /// Bucketed by `(windowRef, yBand)` for O(N log N) scaling on large trees.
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
        struct TextEntry {
            let cy: Double
            let maxX: Double
            let text: String
            let place: String?
        }
        struct ControlEntry {
            let ref: String
            let minX: Double
            let maxX: Double
            let minY: Double
            let maxY: Double
        }
        var textsByWindow: [String: [TextEntry]] = [:]
        for t in texts {
            guard let tf = t.frame, let str = t.value ?? t.title else { continue }
            let w = t.windowRef ?? ""
            textsByWindow[w, default: []].append(TextEntry(cy: tf.minY + tf.height / 2, maxX: tf.maxX, text: str, place: place(t)))
        }
        for key in textsByWindow.keys {
            textsByWindow[key]?.sort { $0.cy < $1.cy }
        }
        var controlsByWindow: [String: [ControlEntry]] = [:]
        for el in elements where el.isInteractive && el.role != "AXStaticText" {
            guard let f = el.frame, f.height < 80 else { continue }
            let w = el.windowRef ?? ""
            controlsByWindow[w, default: []].append(ControlEntry(ref: el.ref, minX: f.minX, maxX: f.maxX, minY: f.minY, maxY: f.maxY))
        }
        for key in controlsByWindow.keys {
            controlsByWindow[key]?.sort { $0.minY < $1.minY }
        }
        func lowerBound(_ arr: [TextEntry], target: Double) -> Int {
            var lo = 0, hi = arr.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if arr[mid].cy < target { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        for i in elements.indices where elements[i].isInteractive && !["AXStaticText", "AXRow", "AXCell"].contains(elements[i].role) {
            guard let f = elements[i].frame, f.height < 80 else { continue }
            let w = elements[i].windowRef ?? ""
            guard let winTexts = textsByWindow[w], !winTexts.isEmpty else { continue }
            let here = place(elements[i])
            let lo = lowerBound(winTexts, target: f.minY - 2)
            var best: (String, Double)?
            var idx = lo
            while idx < winTexts.count && winTexts[idx].cy <= f.maxY + 2 {
                let t = winTexts[idx]
                idx += 1
                guard t.place == here, t.maxX <= f.minX + 4 else { continue }
                let gap = f.minX - t.maxX
                guard gap < 220 else { continue }
                if best == nil || gap < best!.1 { best = (t.text, gap) }
            }
            // A text labels the control right of it, not one further along the row behind another control.
            if let found = best, let winControls = controlsByWindow[w] {
                let minAllowedX = f.minX - found.1 - 2
                let maxAllowedX = f.minX + 2
                var blocked = false
                for c in winControls {
                    if c.minY >= f.maxY { break }
                    if c.maxY > f.minY && c.ref != elements[i].ref && c.minX >= minAllowedX && c.maxX <= maxAllowedX {
                        blocked = true
                        break
                    }
                }
                if blocked { best = nil }
            }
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

    static let workers = max(1, Int(ProcessInfo.processInfo.environment["RCU_AX_WORKERS"] ?? "") ?? 4)

    static func snapshot(app: AppRef, id: UInt64, options: SnapshotOptions, refs: RefTable<AXUIElement>? = nil) -> Result {
        let source = LiveAXSource(pid: app.pid)
        let walked = walk(source, app: app, id: id, options: options, refs: refs)
        return Result(snapshot: walked.snapshot, registry: walked.registry, permissionDenied: source.denied.denied)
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
        let head = source.appHeader(includeFocusedElement: options.maxElements > 0)
        if head.windows == nil { stalled = true }
        var windowNodes = head.windows ?? []
        let focusedWindow = head.focusedWindow
        let mainWindow = head.mainWindow
        if let fw = focusedWindow, !windowNodes.contains(fw) { windowNodes.insert(fw, at: 0) }
        windowNodes = windowNodes.filter { $0 == focusedWindow } + windowNodes.filter { $0 != focusedWindow }
        if !options.allWindows { windowNodes = Array(windowNodes.prefix(1)) }
        // A snapshot that only lists windows reads nothing below them.
        let focusedNode = head.focusedElement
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
            let isFocused = win == focusedWindow, isMain = win == mainWindow
            // Fold `kAXChildrenAttribute` into the window header read only when we know the window will be walked:
            // `maxElements == 0` window-list calls and unwalked background documents never pay a children IPC.
            let preloadChildren = options.maxElements > 0 && !truncated && !stalled
                && (options.walkAllWindows || !anchored || isFocused || isMain)
            let (record, preloadedChildren, loadedChildren) = source.window(win, includeChildren: preloadChildren)
            let wref = refs?.window(win, id: record.windowId) ?? "w\(wi + 1)"
            registry[wref] = win
            if record.stalled { stalled = true }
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
            let roots = loadedChildren ? preloadedChildren : source.children(ofWindow: win)
            if roots == nil {
                stalled = true
                partial.insert(wref)
            }
            var level: [(node: S.Node, depth: Int, parent: String?, wrapperChain: Int, elidedHops: Int)] = (roots ?? []).map { ($0, 1, nil, 0, 0) }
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
                var built: [(element: UIElement, node: S.Node, children: [S.Node], nextChain: Int)] = []
                built.reserveCapacity(level.count)
                var elidedNext: [(node: S.Node, depth: Int, parent: String?, wrapperChain: Int, elidedHops: Int)] = []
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
                    let isPassThrough = r.answered && !r.stalled
                        && passThroughRoles.contains(r.role)
                        && r.children.count == 1
                        && r.title == nil && r.value == nil && r.description == nil
                        && r.identifier == nil && r.subrole == nil && r.help == nil && r.placeholder == nil
                        && item.node != focusedNode
                        && r.selectedCells.isEmpty && !r.selected
                    let nextChain = isPassThrough ? item.wrapperChain + 1 : 0
                    if isPassThrough, nextChain >= 3, item.elidedHops < Self.maxElidedChainHops {
                        elidedNext.append((r.children[0], item.depth, item.parent, nextChain, item.elidedHops + 1))
                        continue
                    }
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
                    // Roles with fixed actions skip the action read; zero-area custom leaves skip too; the rest are read together.
                    let degenerateCustom = customRoles.contains(r.role) && (r.frame.map { $0.width < 2 || $0.height < 2 } ?? false)
                    if r.answered, inferredActions[r.role] == nil,
                       UIElement.interactiveRoles.contains(r.role) || (children.isEmpty && customRoles.contains(r.role) && !degenerateCustom) {
                        unknownActions.append(built.count)
                    }
                    built.append((element, item.node, children, nextChain))
                }
                if !unknownActions.isEmpty, !stalled {
                    actionReads += unknownActions.count
                    let read = source.actions(unknownActions.map { built[$0].node })
                    for (k, i) in unknownActions.enumerated() { built[i].element.actions = read[k] }
                }
                var next: [(node: S.Node, depth: Int, parent: String?, wrapperChain: Int, elidedHops: Int)] = elidedNext
                for (var element, node, children, nextChain) in built {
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
                        for c in children { next.append((c, element.depth + 1, element.ref, nextChain, 0)) }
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

    /// Cached structural baseline for 3-part live-fenced fast snapshot refresh (~1–4 ms on warm targets).
    struct FastBaseline: @unchecked Sendable {
        var snapshot: Snapshot
        var registry: [String: AXUIElement]
        /// Reverse index from live `AXUIElement` to its slot in `snapshot.elements` for O(1) dirty-element refresh.
        var nodeIndex: [AXUIElement: Int]
        var options: SnapshotOptions
        var onScreenWindowIds: Set<CGWindowID>
        var axWindowIds: [CGWindowID]
        var focusedWindowId: CGWindowID?
        var mainWindowId: CGWindowID?
        var focusedWindowEl: AXUIElement?
        var focusedWindowChildren: [AXUIElement]
        var focusedElementEl: AXUIElement?
        var structuralCount: Int
        var eventCount: Int
        var capturedAtNs: UInt64
        var hasSheet: Bool
    }

    /// Small-tree threshold for parallel live re-reads even on silent/unobserved apps (covers Calculator 38 & dialogs).
    static let smallTreeLimit = 48
    static let traceRefresh = AX.debugCounters || ProcessInfo.processInfo.environment["RCU_DEBUG_STEPTIME"] != nil

    typealias Refresh = (result: Result, baseline: FastBaseline, unlisted: Set<CGWindowID>, dirtyGen: UInt64)

    /// Attempts a 3-part live-fenced targeted AX refresh against `prev`. Returns nil on ANY structural,
    /// window, sheet, unknown-element, or silent-notification delta so the caller transparently falls back to full `walk`.
    static func fastRefresh(app: AppRef, id: UInt64, options: SnapshotOptions,
                            baseline prev: FastBaseline,
                            actedSinceBaseline: Bool = true) -> Refresh? {
        func reject(_ reason: String) -> Refresh? {
            if traceRefresh { Diagnostics.write("snapshot fastRefresh: \(reason)\n") }
            return nil
        }
        let start = DispatchTime.now()
        guard options == prev.options else { return reject("optionsChanged") }
        guard options.maxElements > 0 else { return reject("windowListOnly") }
        guard !prev.snapshot.unanswered else { return reject("unanswered") }
        guard !prev.snapshot.truncated else { return reject("truncated") }
        guard !prev.snapshot.windows.isEmpty else { return reject("noWindows") }
        guard let focusedWinEl = prev.focusedWindowEl else { return reject("noFocusedWindow") }
        let liveStructural = AXEventCenter.shared.structuralCount(pid: app.pid)
        guard liveStructural == prev.structuralCount else { return reject("structureInvalidated") }

        // Fence 1: Live WindowServer on-screen non-desktop window set + batched AX app header.
        // Filtering `layer >= 0` matches `WindowServer.windows`'s `.excludeDesktopElements` so Finder's Desktop
        // window (layer = kCGDesktopWindowLevel < 0) never causes a perpetual `onScreenWindowIds` mismatch.
        let liveWS = Background.onScreenWindows(pid: app.pid).filter { $0.layer >= 0 }
        let liveOnScreenIds = Set(liveWS.map(\.id))
        guard liveOnScreenIds == prev.onScreenWindowIds else { return reject("onScreenWindowsChanged") }
        let appEl = AX.app(app.pid)
        guard case .values(let hv) = AX.answer(appEl, [kAXWindowsAttribute, kAXFocusedWindowAttribute, kAXMainWindowAttribute, kAXFocusedUIElementAttribute]) else {
            return reject("headerNil")
        }
        guard let axWins = hv[0] as? [AXUIElement] else { return reject("unusableAXWindows") }
        let liveAxIds = axWins.compactMap { AX.windowId($0) }
        // Any AXWindow lacking a CGWindowID (e.g. a transient popover/sheet) forces a full walk.
        guard liveAxIds.count == axWins.count else { return reject("axIdCountMismatch") }
        // `walk` reorders `focusedWindow` first, so compare window ID sets (unordered) rather than raw array order.
        if options.allWindows {
            guard Set(liveAxIds) == Set(prev.axWindowIds) else { return reject("axWindowSetChanged") }
        }
        let rawFocusedWin = hv[1].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let mainWin = hv[2].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let focusedEl = hv[3].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let liveFocusedWin = axWins.count <= 1 ? (rawFocusedWin ?? axWins.first)
            : Background.keyboardWindow(among: axWins, focusedElement: focusedEl, focusedWindow: rawFocusedWin)
        guard liveFocusedWin.flatMap({ AX.windowId($0) }) == prev.focusedWindowId else { return reject("focusChanged") }
        guard mainWin.flatMap({ AX.windowId($0) }) == prev.mainWindowId else { return reject("mainChanged") }

        // Allow focus to stay unchanged OR move between two elements already in `prev.nodeIndex`; any new focused
        // element (e.g. an inline rename editor) triggers a full walk.
        let focusMoved: Bool
        let nextFocusedRef: String?
        switch (prev.focusedElementEl, focusedEl) {
        case (nil, nil):
            focusMoved = false
            nextFocusedRef = prev.snapshot.focusedRef
        case (let a?, let b?) where CFEqual(a, b):
            focusMoved = false
            nextFocusedRef = prev.snapshot.focusedRef
        case (_, let b?):
            guard let idx = prev.nodeIndex[b] else { return reject("unknownFocusedElement") }
            focusMoved = true
            nextFocusedRef = prev.snapshot.elements[idx].ref
        case (.some, nil):
            focusMoved = true
            nextFocusedRef = nil
        }

        // Check window sizes stayed unchanged (origin move is permitted and tracked per window).
        var wsById: [CGWindowID: CGRect] = [:]
        for w in liveWS { wsById[w.id] = w.bounds }
        var deltas: [String: (dx: Double, dy: Double)] = [:]
        var updatedWindows = prev.snapshot.windows
        for i in updatedWindows.indices {
            guard let wid = updatedWindows[i].windowId, let nowRect = wsById[wid], let oldRect = updatedWindows[i].frame else { continue }
            if abs(nowRect.width - oldRect.width) >= 1 || abs(nowRect.height - oldRect.height) >= 1 { return reject("windowResized") }
            let dx = nowRect.minX - oldRect.minX
            let dy = nowRect.minY - oldRect.minY
            if abs(dx) >= 0.5 || abs(dy) >= 0.5 {
                deltas[updatedWindows[i].ref] = (dx, dy)
                updatedWindows[i].frame = ScreenRect(x: nowRect.minX, y: nowRect.minY, width: nowRect.width, height: nowRect.height)
            }
        }

        // Fence 2: Focused window structural stability (direct children count + title stability + CFEqual for small/silent windows).
        guard case .values(let wv) = AX.answer(focusedWinEl, [kAXChildrenAttribute, kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute]) else {
            return reject("unusableAXWindow")
        }
        guard let liveChildren = wv[0] as? [AXUIElement], let role = AX.stringValue(wv[1]), !role.isEmpty,
              role != "AXUnknown" else { return reject("unusableAXWindow") }
        if let old = prev.snapshot.windows.first(where: { $0.windowId == prev.focusedWindowId }),
           old.role != role || old.subrole != AX.stringValue(wv[2]) { return reject("windowRoleChanged") }
        guard liveChildren.count == prev.focusedWindowChildren.count else { return reject("childrenCountChanged") }
        if let prevFocusedWin = prev.snapshot.windows.first(where: \.isFocused) ?? prev.snapshot.windows.first,
           let liveTitle = AX.stringValue(wv[3]), liveTitle != prevFocusedWin.title {
            return reject("windowTitleChanged")
        }

        let observed = AXEventCenter.shared.isObserved(pid: app.pid)
        let liveEvents = AXEventCenter.shared.eventCount(pid: app.pid)
        let (dirtyGen, dirty) = AXEventCenter.shared.peekDirtyElements(pid: app.pid)
        let smallTree = prev.snapshot.elements.count <= Self.smallTreeLimit

        var updatedElements = prev.snapshot.elements
        if !deltas.isEmpty {
            for i in updatedElements.indices {
                if let wref = updatedElements[i].windowRef, let d = deltas[wref], let f = updatedElements[i].frame {
                    updatedElements[i].frame = ScreenRect(x: f.x + d.dx, y: f.y + d.dy, width: f.width, height: f.height)
                }
            }
        }

        let isKnownNode = Self.knownNodePredicate(
            in: prev.nodeIndex,
            windowRefs: prev.snapshot.windows.map(\.ref),
            registry: prev.registry
        )
        func refreshFailure(_ indices: [Int]) -> String? {
            guard !indices.isEmpty else { return nil }
            var nodes: [AXUIElement] = []
            nodes.reserveCapacity(indices.count)
            for idx in indices {
                guard let node = prev.registry[updatedElements[idx].ref] else { return "missingHandle" }
                nodes.append(node)
            }
            let answers = AX.answers(nodes, AX.singleAttributes, workers: min(Self.workers, max(1, nodes.count)))
            for (k, idx) in indices.enumerated() {
                guard case .values(let values) = answers[k], AX.stringValue(values[AX.Slot.role]) != nil else { return "unusableAXElement" }
                let rec = LiveAXSource.record(values, single: true)
                if rec.role != updatedElements[idx].role || rec.subrole != updatedElements[idx].subrole { return "elementRoleChanged" }
                var refreshed = Self.element(rec, ref: updatedElements[idx].ref)
                refreshed.focused = focusedEl.map { CFEqual(nodes[k], $0) } ?? rec.focused
                if !Self.parentStillMatches(
                    live: rec.parent,
                    recordedParentRef: updatedElements[idx].parentRef,
                    windowRef: updatedElements[idx].windowRef,
                    isFocused: refreshed.focused,
                    registry: prev.registry,
                    isKnownNode: isKnownNode,
                    equal: { CFEqual($0, $1) }
                ) {
                    return "parentChanged"
                }
                updatedElements[idx] = updatedElements[idx].refreshed(from: refreshed)
            }
            return nil
        }

        // Collect focus indices (both old and new when focus moved).
        var targetIndices = Set<Int>()
        if let oldRef = prev.snapshot.focusedRef, let oldIdx = prev.registry[oldRef].flatMap({ prev.nodeIndex[$0] }) {
            if focusMoved || liveEvents != prev.eventCount || smallTree {
                targetIndices.insert(oldIdx)
            }
        }
        if let fEl = focusedEl, let fIdx = prev.nodeIndex[fEl] {
            targetIndices.insert(fIdx)
        }

        // Fence 3: Live element refresh (dirty-element incremental on observed apps, full parallel on small trees).
        let canUseIncremental: Bool
        if observed {
            switch dirty {
            case .all:
                canUseIncremental = false
            case .none:
                // On large trees (> smallTreeLimit), only trust zero-event silence if the app has already proven it
                // emits AX notifications (liveEvents > 0) OR no RCU action mutated the app since `prev` (<5s fresh,
                // already live-fenced by WindowServer + AXHeader + focused window children + title).
                let freshReadOnly = !actedSinceBaseline && (start.uptimeNanoseconds >= prev.capturedAtNs)
                    && (start.uptimeNanoseconds - prev.capturedAtNs < 5_000_000_000)
                canUseIncremental = smallTree || liveEvents > 0 || freshReadOnly
            case .elements(let dirtyNodes):
                var allKnown = true
                for node in dirtyNodes {
                    if let idx = prev.nodeIndex[node] {
                        targetIndices.insert(idx)
                    } else {
                        allKnown = false
                        break
                    }
                }
                canUseIncremental = allKnown && (smallTree || liveEvents > 0)
            }
        } else {
            canUseIncremental = false
        }

        if canUseIncremental {
            if smallTree {
                guard zip(liveChildren, prev.focusedWindowChildren).allSatisfy({ CFEqual($0, $1) }) else { return reject("childrenChanged") }
            }
            if focusMoved, let oldRef = prev.snapshot.focusedRef, let oldIdx = updatedElements.firstIndex(where: { $0.ref == oldRef }) {
                updatedElements[oldIdx].focused = false
            }
            if let failure = refreshFailure(targetIndices.sorted()) { return reject(failure) }
            if let fRef = nextFocusedRef, let fIdx = updatedElements.firstIndex(where: { $0.ref == fRef }) {
                updatedElements[fIdx].focused = true
            }
        } else if smallTree {
            guard zip(liveChildren, prev.focusedWindowChildren).allSatisfy({ CFEqual($0, $1) }) else { return reject("childrenChanged") }
            if let failure = refreshFailure(Array(updatedElements.indices)) { return reject(failure) }
        } else {
            if !observed { return reject("notListening") }
            if case .all = dirty { return reject("allElementsDirty") }
            return reject(liveEvents == 0 ? "silentApp" : "unknownDirtyElement")
        }
        guard AXEventCenter.shared.structuralCount(pid: app.pid) == liveStructural else { return reject("structureInvalidated") }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let ms = Double(nowNs - start.uptimeNanoseconds) / 1e6
        let snap = Snapshot(id: id, app: app, windows: updatedWindows, elements: updatedElements,
                            focusedRef: nextFocusedRef, truncated: false, unanswered: false, durationMs: ms)
        let nextBaseline = FastBaseline(
            snapshot: snap, registry: prev.registry, nodeIndex: prev.nodeIndex, options: options,
            onScreenWindowIds: liveOnScreenIds, axWindowIds: prev.axWindowIds,
            focusedWindowId: prev.focusedWindowId, mainWindowId: prev.mainWindowId,
            focusedWindowEl: focusedWinEl, focusedWindowChildren: liveChildren,
            focusedElementEl: focusedEl, structuralCount: liveStructural, eventCount: liveEvents,
            capturedAtNs: nowNs, hasSheet: prev.hasSheet
        )
        let unlisted = liveOnScreenIds.subtracting(liveAxIds)
        // Caller acknowledges `dirtyGen` atomically only if `nextBaseline` wins compare-and-publish (R2-13).
        return (Result(snapshot: snap, registry: prev.registry), nextBaseline, unlisted, dirtyGen)
    }

    /// Returns whether a single-element re-read's live parent still matches the baseline's recorded parent (or
    /// enclosing window when `recordedParentRef` is `nil`), invalidating `fastRefresh` so a full BFS walk rebuilds
    /// `parentRef` on reparenting (R25-01). For the focused element, any mismatch — including `nil` or an
    /// Builds the `isKnownNode` predicate used by `fastRefresh`: treats both indexed elements (`nodeIndex`) and
    /// registered window handles (`windowRefs` in `registry`, which are not stored in `nodeIndex`) as known nodes.
    static func knownNodePredicate<Node: Hashable>(
        in nodeIndex: [Node: Int],
        windowRefs: [String],
        registry: [String: Node]
    ) -> (Node) -> Bool {
        let knownWindows = Set(windowRefs.compactMap { registry[$0] })
        return { node in nodeIndex[node] != nil || knownWindows.contains(node) }
    }

    /// unregistered/elided wrapper — fails closed; for unfocused elements, mismatches to another registered node
    /// (including windows) fail while unchanged elided wrappers retain incremental refresh.
    static func parentStillMatches<Node>(
        live: Node?,
        recordedParentRef: String?,
        windowRef: String?,
        isFocused: Bool,
        registry: [String: Node],
        isKnownNode: (Node) -> Bool,
        equal: (Node, Node) -> Bool
    ) -> Bool {
        if isFocused {
            if let recordedParentRef {
                guard let live, let expected = registry[recordedParentRef] else { return false }
                return equal(live, expected)
            }
            if let windowRef {
                guard let live, let expectedWin = registry[windowRef] else { return false }
                return equal(live, expectedWin)
            }
            return live == nil
        }
        guard let live, isKnownNode(live) else { return true }
        if let recordedParentRef {
            guard let expected = registry[recordedParentRef] else { return false }
            return equal(live, expected)
        }
        if let windowRef, let expectedWin = registry[windowRef] {
            return equal(live, expectedWin)
        }
        return false
    }

    /// Captures a `FastBaseline` from a completed full `walk` when the snapshot is whole and non-empty.
    static func captureBaseline(app: AppRef, result: Result, options: SnapshotOptions,
                                onScreenIds: Set<CGWindowID>,
                                dirtyGenerationBeforeWalk: UInt64? = nil) -> (baseline: FastBaseline?, unlisted: Set<CGWindowID>) {
        let axIds = result.snapshot.windows.compactMap { $0.windowId.map { CGWindowID($0) } }
        let unlisted = onScreenIds.subtracting(axIds)
        guard options.maxElements > 0, !result.snapshot.truncated, !result.snapshot.unanswered,
              let focusedWin = result.snapshot.windows.first(where: \.isFocused) ?? result.snapshot.windows.first,
              let focusedWinEl = result.registry[focusedWin.ref] else {
            return (nil, unlisted)
        }
        let mainWinId = result.snapshot.windows.first(where: \.isMain)?.windowId.map { CGWindowID($0) }
        let focusedWinId = focusedWin.windowId.map { CGWindowID($0) }
        let focusedChildren = AX.elements(focusedWinEl, kAXChildrenAttribute)
        let focusedEl = result.snapshot.focusedRef.flatMap { result.registry[$0] }
        var nodeIndex: [AXUIElement: Int] = [:]
        nodeIndex.reserveCapacity(result.snapshot.elements.count)
        var hasSheet = false
        for (i, el) in result.snapshot.elements.enumerated() {
            if el.role == "AXSheet" { hasSheet = true }
            if let node = result.registry[el.ref] { nodeIndex[node] = i }
        }
        // Caller acknowledges `dirtyGenerationBeforeWalk` atomically only if `baseline` wins compare-and-publish (R2-13).
        let baseline = FastBaseline(
            snapshot: result.snapshot, registry: result.registry, nodeIndex: nodeIndex, options: options,
            onScreenWindowIds: onScreenIds, axWindowIds: axIds,
            focusedWindowId: focusedWinId, mainWindowId: mainWinId,
            focusedWindowEl: focusedWinEl, focusedWindowChildren: focusedChildren,
            focusedElementEl: focusedEl,
            structuralCount: AXEventCenter.shared.structuralCount(pid: app.pid),
            eventCount: AXEventCenter.shared.eventCount(pid: app.pid),
            capturedAtNs: DispatchTime.now().uptimeNanoseconds,
            hasSheet: hasSheet
        )
        return (baseline, unlisted)
    }
}
