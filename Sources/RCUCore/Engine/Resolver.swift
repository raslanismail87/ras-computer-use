import Foundation

public struct ResolvedTarget: Sendable {
    public var handle: ElementHandle?
    public var element: UIElement?
    public var frame: ScreenRect?
    public var point: ScreenPoint
    public var via: String

    public init(handle: ElementHandle?, element: UIElement?, frame: ScreenRect?, point: ScreenPoint, via: String) {
        self.handle = handle
        self.element = element
        self.frame = frame
        self.point = point
        self.via = via
    }
}

/// A stable description of an element used by skill memory to find it again without a model call.
public struct Fingerprint: Codable, Hashable, Sendable {
    public var role: String
    public var names: [String]
    public var identifier: String?
    public var windowTitle: String?
    /// Frame relative to its window's origin.
    public var relativeFrame: ScreenRect?
    /// The name a list item shows (a file in an open panel): its identity, which its position is not.
    public var item: String?
}

public enum ResolveError: Error, CustomStringConvertible, Sendable {
    case notFound(String)
    case ambiguous(String)
    case uncertain(String)
    case blocked(String)

    public var description: String {
        switch self {
        case .notFound(let t): return "no element matches \(t)"
        case .ambiguous(let t): return "several elements match \(t)"
        case .uncertain(let t): return "no certain match for \(t)"
        case .blocked(let t): return t
        }
    }
}

/// Accepted visual targets, relative to the window they were found in. An entry belongs to that window's identity and
/// size: another window, or the same one resized, is a different view and grounds afresh.
final class MarkCache: @unchecked Sendable {
    private let lock = NSLock()
    private var rects: [String: ScreenRect] = [:]
    static func key(_ pid: Int32, _ mark: String, view: String) -> String { "\(pid)|\(view)|\(mark)" }
    func get(pid: Int32, _ mark: String, view: String) -> ScreenRect? { lock.withLock { rects[Self.key(pid, mark, view: view)] } }
    func set(pid: Int32, _ mark: String, view: String, _ r: ScreenRect) { lock.withLock { rects[Self.key(pid, mark, view: view)] = r } }
    func clear(pid: Int32) { lock.withLock { rects = rects.filter { !$0.key.hasPrefix("\(pid)|") } } }
}

/// Late selector binding: the cheapest rung that works wins (fingerprint → ref → scored match → visual choice → OCR/mark).
public struct Resolver: Sendable {
    public let desktop: DesktopIO
    public let grounder: VisualGrounder?
    /// Visually grounded controls, relative to their window, so repeated use skips the visual model. A step whose
    /// expectation fails after using a cached mark drops it (see `forgetMarks`).
    let marks = MarkCache()

    public init(desktop: DesktopIO, grounder: VisualGrounder?) {
        self.desktop = desktop
        self.grounder = grounder
    }

    public func forgetMarks(app: AppRef) { marks.clear(pid: app.pid) }

    /// The focused window when it is a dialog in front of the main window: marked as one, or untitled (Qt reports
    /// neither modality nor a dialog subrole for its dialogs).
    static func blockingDialog(_ s: Snapshot) -> String? {
        guard let f = s.windows.first(where: \.isFocused) else { return nil }
        let others = s.windows.filter { $0.ref != f.ref }
        // A focused dialog in front of a document window blocks it, also when accessibility calls the dialog main (an open panel).
        if f.subrole == "AXDialog" || f.subrole == "AXSystemDialog" || f.role == "AXSheet",
           others.contains(where: { $0.isMain || $0.subrole == "AXStandardWindow" }) { return f.ref }
        guard !f.isMain, others.contains(where: \.isMain) else { return nil }
        return f.title.isEmpty && f.subrole != "AXFloatingWindow" ? f.ref : nil
    }

    /// Cells of one row that all carry the row's name (a name cell beside icon cells): the widest one shows the label.
    static func labelCell(_ best: UIElement, among others: [UIElement]) -> UIElement? {
        guard let bf = best.frame else { return nil }
        let all = [best] + others
        guard all.allSatisfy({ $0.title == best.title && $0.role == best.role }),
              all.allSatisfy({ guard let f = $0.frame else { return false }; return abs(f.center.y - bf.center.y) < min(f.height, bf.height) / 2 }) else { return nil }
        let widest = all.max { $0.frame!.width < $1.frame!.width }!
        return all.filter { $0.frame!.width * 2 > widest.frame!.width }.count == 1 ? widest : nil
    }

    public func resolve(_ target: Target, in snapshot: Snapshot, planning: Snapshot? = nil, fingerprint: Fingerprint? = nil,
                        app: AppRef) async throws -> (ResolvedTarget, [ModelUsage]) {
        let found = try await locate(target, in: snapshot, planning: planning, fingerprint: fingerprint, app: app)
        // An accessibility action reaches a window that a dialog blocks (it would open a second dialog behind the first).
        if let el = found.0.element, let reason = Self.blockedBy(el, in: snapshot) {
            throw ResolveError.blocked("\(target.description) is behind \(reason), which takes input until it closes")
        }
        return found
    }

    /// The dialog in front of the element's window ("the dialog w2" or "the sheet e127 \"Export\"") when the element is
    /// in a window it blocks.
    static func blockedBy(_ el: UIElement, in s: Snapshot) -> String? {
        if let dialog = blockingDialog(s), let w = el.windowRef, w != dialog {
            return "the dialog \(dialog)" + (s.window(dialog).map { $0.title.isEmpty ? "" : " \"\($0.title)\"" } ?? "")
        }
        guard blockedBySheet(s).contains(el.ref), let sheet = s.elements.last(where: { $0.role == "AXSheet" && $0.windowRef == el.windowRef }) else { return nil }
        return "the sheet \(sheet.ref)" + (sheet.label.map { " \"\($0)\"" } ?? "")
    }

    /// Elements of a window that shows a sheet (a dialog attached to it): they take no input until the sheet closes. The
    /// sheet and everything in it do.
    static func blockedBySheet(_ s: Snapshot) -> Set<String> {
        let windows = Set(s.elements.filter { $0.role == "AXSheet" }.compactMap(\.windowRef))
        guard !windows.isEmpty else { return [] }
        let byRef = Dictionary(s.elements.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
        var inside: [String: Bool] = [:]
        func inSheet(_ el: UIElement) -> Bool {
            if let known = inside[el.ref] { return known }
            inside[el.ref] = false
            let result = el.role == "AXSheet" || (el.parentRef.flatMap { byRef[$0] }.map(inSheet) ?? false)
            inside[el.ref] = result
            return result
        }
        return Set(s.elements.filter { $0.windowRef.map(windows.contains) == true && !inSheet($0) }.map(\.ref))
    }

    private func locate(_ target: Target, in snapshot: Snapshot, planning: Snapshot?, fingerprint: Fingerprint?,
                        app: AppRef) async throws -> (ResolvedTarget, [ModelUsage]) {
        if let p = target.point {
            return (ResolvedTarget(handle: nil, element: nil, frame: nil, point: p, via: "point"), [])
        }
        if target.relative != nil {
            // A remembered procedure names the container by the fingerprint recorded with it, not by a ref of its own run.
            var target = target
            if let fp = fingerprint, target.anchor == nil, target.role == nil, target.label == nil, target.identifier == nil,
               let ref = target.ref, snapshot.window(ref) == nil {
                target.anchor = .element(fp)
            }
            let r = try Self.relative(Self.rebound(target, in: snapshot, planning: planning), in: snapshot)
            return (ResolvedTarget(handle: r.container.map { ElementHandle(snapshotId: snapshot.id, ref: $0.ref) }, element: nil,
                                   frame: r.area, point: r.point, via: "relative"), [])
        }
        if let fp = fingerprint, let el = Self.find(fp, in: snapshot) {
            return (Self.resolved(el, snapshot, via: "fingerprint"), [])
        }
        // A recorded element that is gone must not be replaced by whatever now carries its old ref.
        if fingerprint != nil, target.ref != nil, target.role == nil, target.label == nil, target.identifier == nil {
            throw ResolveError.notFound("\(target.description) (the recorded element is not there)")
        }
        if let ref = target.ref {
            if planning == nil || planning?.id == snapshot.id, let el = snapshot.element(ref) {
                return (Self.resolved(el, snapshot, via: "ref"), [])
            }
            if let planning, planning.element(ref) != nil, let anchor = Self.anchor(ref, in: planning),
               let now = Self.locate(anchor, ref: ref, in: snapshot), let el = snapshot.element(now) {
                return (Self.resolved(el, snapshot, via: "ref→match"), [])
            }
        }
        if target.role != nil || target.label != nil || target.identifier != nil {
            let ranked = Self.candidates(for: target, in: snapshot)
            if let best = ranked.first {
                let close = ranked.dropFirst().prefix(5).filter { best.score - $0.score < Self.margin }
                if close.isEmpty {
                    return (Self.resolved(best.element, snapshot, via: "match"), [])
                }
                if let cell = Self.labelCell(best.element, among: close.map(\.element)) {
                    return (Self.resolved(cell, snapshot, via: "match"), [])
                }
                // Equal matches stay unresolved unless a visual choice clearly picks one: neither a missing judge nor an
                // uncertain answer may turn a tie into a click on the first candidate.
                let options = [best.element] + close.map(\.element)
                let frames = options.compactMap(\.frame)
                var usage: [ModelUsage] = []
                var unavailable = ""
                if let grounder, frames.count == options.count {
                    do {
                        if let pick = try await grounder.choose(target.description, app: app, candidates: frames), pick.index >= 0, pick.index < options.count {
                            usage.append(pick.usage)
                            if try await accepted(pick.probability, target.description, rect: frames[pick.index], app: app, usage: &usage) {
                                return (Self.resolved(options[pick.index], snapshot, via: "judge"), usage)
                            }
                        }
                    } catch {
                        // The tie is the finding; a visual choice that could not be made adds nothing a replan could use.
                        if error is CancellationError || Task.isCancelled { throw error }
                        unavailable = " (no visual choice: \(error))"
                    }
                }
                throw ResolveError.ambiguous(target.description + ": " + options.map { Self.summary($0, in: snapshot) }.joined(separator: ", ")
                                             + "; name one by its ref" + unavailable)
            }
            if target.mark == nil && target.text == nil, let label = target.label {
                if let hit = try await ocrHit(label, snapshot: snapshot, app: app) { return (hit, []) }
                throw ResolveError.notFound(target.description)
            }
        }
        if let text = target.text {
            if let hit = try await ocrHit(text, snapshot: snapshot, app: app) { return (hit, []) }
            throw ResolveError.notFound(target.description)
        }
        // A host with vision may locate a mark itself (`RCU_MARK_HINTS`); what the mark is for is still verified by its
        // own checks (a colour swatch by its pixels).
        if let mark = target.mark, let rect = Self.hint(for: mark) {
            return (ResolvedTarget(handle: nil, element: nil, frame: rect, point: rect.center, via: "hint"), [])
        }
        if let mark = target.mark, let grounder {
            let focusedWindow = snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
            let region = focusedWindow?.frame
            let window = snapshot.windows.first?.ref
            let hints = snapshot.elements.filter { $0.label == nil && $0.frame != nil && $0.windowRef == window }.compactMap(\.frame)
            // Controls that accessibility already names are reachable without marks, so they rank last.
            let covered = snapshot.elements.filter { $0.label != nil && $0.isInteractive && $0.windowRef == window }.compactMap(\.frame)
            let anchor = focusedWindow?.frame
            let view = focusedWindow.map { Self.viewIdentity($0) } ?? "-"
            if let anchor, let rel = marks.get(pid: app.pid, mark, view: view) {
                let rect = ScreenRect(x: anchor.x + rel.x, y: anchor.y + rel.y, width: rel.width, height: rel.height)
                return (ResolvedTarget(handle: nil, element: nil, frame: rect, point: rect.center, via: "mark-cache"), [])
            }
            if let g = try await grounder.ground(mark, app: app, region: region, hints: hints, covered: covered) {
                if ProcessInfo.processInfo.environment["RCU_DEBUG_MARKS"] != nil {
                    FileHandle.standardError.write(Data("mark \"\(mark)\" → \(g.rect) p=\(g.probability)\n".utf8))
                }
                var usage = [g.usage]
                // Only an accepted choice is clicked or remembered.
                guard try await accepted(g.probability, mark, rect: g.rect, app: app, usage: &usage) else {
                    throw ResolveError.uncertain("\(target.description) (the visual choice was not certain enough: p=\(String(format: "%.2f", g.probability)))")
                }
                if let anchor {
                    marks.set(pid: app.pid, mark, view: view, ScreenRect(x: g.rect.x - anchor.x, y: g.rect.y - anchor.y, width: g.rect.width, height: g.rect.height))
                }
                return (ResolvedTarget(handle: nil, element: nil, frame: g.rect, point: g.rect.center, via: "mark"), usage)
            }
        }
        throw ResolveError.notFound(target.description)
    }

    /// The point a relative target names inside its container (an element or a window, found in the live snapshot), with
    /// a small sample area around it. Refused when the point is outside the visible container, under a dialog in front,
    /// or under a control or panel drawn over the container (input there would go to that control).
    public static func relative(_ target: Target, in s: Snapshot) throws -> (point: ScreenPoint, area: ScreenRect, container: UIElement?) {
        guard let rel = target.relative else { throw ResolveError.notFound(target.description) }
        let base = target.container
        var frame: ScreenRect?
        var element: UIElement?
        var windowRef: String?
        if let ref = base.ref, base.role == nil, base.label == nil, let w = s.window(ref) {
            frame = w.frame
            windowRef = w.ref
        } else if let el = (base.ref.flatMap { s.element($0) }) ?? candidates(for: base, in: s).first?.element {
            element = el
            frame = el.frame
            windowRef = el.windowRef
        }
        guard let f = frame, f.width > 1, f.height > 1 else { throw ResolveError.notFound("\(base.description) (no container with a frame)") }
        let p = ScreenPoint(x: f.x + rel.x * f.width, y: f.y + rel.y * f.height)
        let window = windowRef.flatMap { s.window($0) }
        if let wf = window?.frame, !wf.contains(p) { throw ResolveError.notFound("\(target.description) (outside the visible window)") }
        if let dialog = blockingDialog(s), dialog != windowRef, s.window(dialog)?.frame?.contains(p) == true {
            throw ResolveError.uncertain("\(target.description) (a dialog is in front of that point)")
        }
        let blocked = blockedBySheet(s)
        if let element, let reason = blockedBy(element, in: s), blocked.contains(element.ref) {
            throw ResolveError.blocked("\(target.description) is behind \(reason), which takes input until it closes")
        }
        if element == nil, let w = windowRef, s.elements.contains(where: { $0.role == "AXSheet" && $0.windowRef == w }) {
            throw ResolveError.blocked("\(target.description) is behind a sheet open in that window, which takes input until it closes")
        }
        // Ancestors of the container are its background, not something on top of it.
        var ancestors = Set<String>()
        var parent = element?.parentRef
        while let ref = parent, !ancestors.contains(ref) { ancestors.insert(ref); parent = s.element(ref)?.parentRef }
        let panels: Set<String> = ["AXGroup", "AXToolbar", "AXList", "AXTable", "AXOutline", "AXTabGroup", "AXPopover", "AXMenu"]
        let limit = f.width * f.height * 0.5
        let covers = s.elements.filter { e in
            guard e.ref != element?.ref, !ancestors.contains(e.ref), e.windowRef == windowRef, let ef = e.frame, ef.contains(p),
                  ef.width * ef.height < limit else { return false }
            // Inside a whole window, labelled groups are its content (the canvas itself); inside an element, they are panels on top.
            return e.isInteractive || (element != nil && e.label != nil && panels.contains(e.role))
        }
        if let cover = covers.min(by: { ($0.frame!.width * $0.frame!.height) < ($1.frame!.width * $1.frame!.height) }) {
            throw ResolveError.notFound("\(target.description) (covered by \(summary(cover, in: s)); pick a point outside it)")
        }
        let side = max(3, min(9, min(f.width, f.height) / 8))
        return (p, ScreenRect(x: p.x - side / 2, y: p.y - side / 2, width: side, height: side), element)
    }

    /// Two candidates closer than this in score are a tie.
    static let margin = 0.5

    /// A window's identity for cached visual targets: its id (or ref) and size.
    static func viewIdentity(_ w: WindowInfo) -> String {
        "\(w.windowId.map(String.init) ?? w.ref)@\(Int(w.frame?.width ?? 0))x\(Int(w.frame?.height ?? 0))"
    }

    /// Applies the grounding policy, asking one confirming question about the chosen control when the choice is uncertain.
    func accepted(_ p: Double, _ description: String, rect: ScreenRect, app: AppRef, usage: inout [ModelUsage]) async throws -> Bool {
        switch GroundingPolicy.verdict(p) {
        case .accept: return true
        case .reject: return false
        case .confirm:
            guard let grounder, let c = try await grounder.confirm(description, app: app, rect: rect) else { return false }
            usage.append(c.usage)
            return c.pYes.isFinite && c.pYes >= GroundingPolicy.confirmAccept && c.pYes <= 1
        }
    }

    /// "e12 AXButton "Save" in "Untitled"" for ambiguity messages, so a replan can name one candidate.
    static func summary(_ el: UIElement, in s: Snapshot) -> String {
        let window = el.windowRef.flatMap { s.window($0)?.title }.map { " in \"\($0)\"" } ?? ""
        return "\(el.ref) \(el.role)\(el.label.map { " \"\($0)\"" } ?? "")\(window)"
    }

    func ocrHit(_ pattern: String, snapshot: Snapshot, app: AppRef) async throws -> ResolvedTarget? {
        guard let region = snapshot.windows.first(where: \.isFocused)?.frame ?? snapshot.windows.first?.frame else { return nil }
        let boxes = try await desktop.ocr(region, in: app)
        let alternatives = pattern.split(separator: "|").map { Self.fold(String($0)) }.filter { !$0.isEmpty }
        let hits = boxes.filter { box in alternatives.contains { Self.fold(box.text).contains($0) } }
        guard let best = hits.min(by: { $0.text.count < $1.text.count }) else { return nil }
        return ResolvedTarget(handle: nil, element: nil, frame: best.frame, point: best.frame.center, via: "ocr")
    }

    static func resolved(_ el: UIElement, _ s: Snapshot, via: String) -> ResolvedTarget {
        let frame = el.frame
        // An element can report a frame wider than the window it is shown in (popup list items): click the visible part.
        var point = frame?.center ?? ScreenPoint(x: 0, y: 0)
        if let f = frame, let w = el.windowRef.flatMap({ s.window($0) })?.frame, let visible = f.intersection(w) { point = visible.center }
        return ResolvedTarget(handle: ElementHandle(snapshotId: s.id, ref: el.ref), element: el, frame: frame, point: point, via: via)
    }

    // MARK: Scoring

    public struct Candidate: Sendable {
        public var element: UIElement
        public var score: Double
    }

    static let roleFamilies: [[String]] = [
        ["AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXDisclosureTriangle", "AXSwitch", "AXLink"],
        ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXIncrementor", "AXSecureTextField"],
        ["AXRow", "AXCell", "AXOutlineRow", "AXGroup", "AXStaticText", "AXImage"],
        ["AXSlider", "AXIncrementor", "AXValueIndicator"],
        ["AXWindow", "AXSheet", "AXDialog"],
    ]

    static func roleScore(wanted: String, actual: String) -> Double {
        if wanted.caseInsensitiveCompare(actual) == .orderedSame { return 2 }
        if roleFamilies.contains(where: { $0.contains(wanted) && $0.contains(actual) }) { return 0.8 }
        return -2
    }

    /// Case, diacritics and spacing folded away: any Unicode space (a no-break space before "…") is one plain space, and
    /// spaces, colons and ellipses at either end are dropped together.
    public static func fold(_ s: String) -> String {
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        let spaced = String(String.UnicodeScalarView(folded.unicodeScalars.map { CharacterSet.whitespaces.contains($0) ? " " : $0 }))
        let collapsed = spaced.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return collapsed.trimmingCharacters(in: edgeMarks)
    }

    static let edgeMarks = CharacterSet(charactersIn: " :….\n\r\t")

    /// A label pattern folded per alternative, so each loses its own trailing ellipsis or colon.
    static func foldPattern(_ pattern: String) -> String {
        pattern.components(separatedBy: "|").map(fold).joined(separator: "|")
    }

    /// Mark locations a host supplies: `RCU_MARK_HINTS` names a JSON file mapping words of a mark's description to a
    /// screen rectangle in points, e.g. {"foreground colour swatch": [246, 70, 14, 14]}.
    static let markHints: [(key: String, rect: ScreenRect)] = parseHints(ProcessInfo.processInfo.environment["RCU_MARK_HINTS"]
        .flatMap { FileManager.default.contents(atPath: ($0 as NSString).expandingTildeInPath) })

    static func parseHints(_ data: Data?) -> [(key: String, rect: ScreenRect)] {
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: [Double]] else { return [] }
        return object.compactMap { key, v in v.count == 4 && v[2] > 0 && v[3] > 0 ? (fold(key), ScreenRect(x: v[0], y: v[1], width: v[2], height: v[3])) : nil }
            .sorted { $0.key.count > $1.key.count }
    }

    static func hint(for mark: String, in hints: [(key: String, rect: ScreenRect)] = markHints) -> ScreenRect? {
        let m = fold(mark)
        return hints.first { !$0.key.isEmpty && m.contains($0.key) }?.rect
    }

    static func withoutHints(_ name: String) -> String {
        name.replacingOccurrences(of: #"\s*\([^()]*\)\s*$"#, with: "", options: .regularExpression)
    }

    /// Full-name match scores higher than a partial match; nil when the pattern matches no name.
    static func labelScore(pattern: String, names: [String]) -> Double? {
        let pattern = UIWords.expand(pattern)
        let folded = names.map(fold)
        let regex = try? NSRegularExpression(pattern: "^(?:\(foldPattern(pattern)))$", options: [.caseInsensitive])
        // A partial match covers whole words: "OK" is not inside "Dokument".
        let partial = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])(?:\(foldPattern(pattern)))(?![\\p{L}\\p{N}])", options: [.caseInsensitive])
        var best: Double?
        for n in folded where !n.isEmpty {
            let range = NSRange(n.startIndex..., in: n)
            if regex?.firstMatch(in: n, range: range) != nil { return 4 }
            if partial?.firstMatch(in: n, range: range) != nil { best = max(best ?? 0, 2.5) }
            if regex == nil, partial == nil {
                let alts = pattern.split(separator: "|").map { fold(String($0)) }
                if alts.contains(n) { return 4 }
                if alts.contains(where: { !$0.isEmpty && n.contains($0) }) { best = max(best ?? 0, 2.5) }
            }
        }
        return best
    }

    public static func candidates(for target: Target, in snapshot: Snapshot) -> [Candidate] {
        let windowRefs: Set<String>? = target.window.map { pattern in
            Set(snapshot.windows.filter { w in labelScore(pattern: pattern, names: [w.title]) != nil }.map(\.ref))
        }
        let focusedWindow = snapshot.windows.first(where: \.isFocused)?.ref
        // A text field inside a list row or cell shows the item's name as its value (Finder's list view).
        let roleOf = Dictionary(snapshot.elements.map { ($0.ref, $0.role) }, uniquingKeysWith: { a, _ in a })
        func itemName(_ el: UIElement) -> Bool {
            el.role == "AXStaticText" || el.role == "AXRow" || el.role == "AXCell"
                || (el.role == "AXTextField" && !el.focused && ["AXCell", "AXRow"].contains(el.parentRef.flatMap { roleOf[$0] } ?? ""))
        }
        // A dialog in front blocks the window behind it: a button there with a matching name is no target.
        let dialog = blockingDialog(snapshot)
        let blocked = blockedBySheet(snapshot)
        var out: [Candidate] = []
        for el in snapshot.elements {
            if let windowRefs, let w = el.windowRef, !windowRefs.contains(w) { continue }
            if let dialog, let w = el.windowRef, w != dialog { continue }
            if blocked.contains(el.ref) { continue }
            var score = 0.0
            var fullName = false
            if let id = target.identifier {
                if el.identifier == id { score += 5 } else if target.label == nil && target.role == nil { continue }
            }
            if let label = target.label {
                let names = el.names + (el.value.map { [$0] } ?? []).filter { _ in itemName(el) }
                if let s = labelScore(pattern: label, names: names) {
                    score += s
                    // A shortcut hint ("Bold (⌘B)") is not part of the name.
                    fullName = s >= 4 || labelScore(pattern: label, names: names.map(withoutHints)) == 4
                } else if let words = el.identifier.flatMap(identifierWords), labelScore(pattern: label, names: [words]) != nil,
                          target.role.map({ roleScore(wanted: String($0.split(separator: "/")[0]), actual: el.role) > 0 }) ?? true {
                    // AppKit identifiers name controls in English ("saveAsNameTextField"): a label written in English
                    // still finds the control in another UI language, below any match by a shown name, and only in the
                    // role asked for (a Save button is no "save as" text field).
                    score += 1.5
                } else {
                    continue
                }
            }
            if let wanted = target.role {
                // "AXButton/CloseButton": the subrole (as observations render it) refines the role.
                let parts = wanted.split(separator: "/", maxSplits: 1).map(String.init)
                let r = roleScore(wanted: parts[0], actual: el.role)
                if target.label == nil && target.identifier == nil && r < 2 { continue }
                // Another kind of control counts only under its full name: "Save" in a text field's identifier
                // ("saveAsNameTextField") makes it no Save button, and "Metadaten speichern" is no Save button either.
                if r < 0, target.label != nil, !fullName || containerRoles.contains(el.role) { continue }
                if r < 2, target.label != nil, !fullName { continue }
                score += r
                if parts.count == 2 {
                    let sub = { (s: String) in s.hasPrefix("AX") ? String(s.dropFirst(2)) : s }
                    score += el.subrole.map { sub($0).caseInsensitiveCompare(sub(parts[1])) == .orderedSame } == true ? 1 : -1
                }
            }
            if el.enabled { score += 0.3 }
            if el.frame != nil { score += 0.2 } else { score -= 1 }
            if el.windowRef == focusedWindow { score += 0.5 }
            if el.isInteractive { score += 0.3 }
            if el.focused { score += 0.1 }
            out.append(Candidate(element: el, score: score))
        }
        return out.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.element.depth > b.element.depth
        }
    }

    /// Roles that hold controls rather than being one: never the target of a press asked for by another role.
    static let containerRoles: Set<String> = ["AXSheet", "AXWindow", "AXDialog", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea",
                                              "AXList", "AXTable", "AXOutline", "AXWebArea", "AXBrowser", "AXTabGroup", "AXToolbar"]

    /// The words of a developer identifier ("saveAsNameTextField" → "save as name text field", "OKButton" → "ok button");
    /// nil for generated ones (digits, punctuation).
    static func identifierWords(_ id: String) -> String? {
        guard id.count >= 4, id.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        var words: [String] = []
        var current = ""
        let chars = Array(id)
        for (i, c) in chars.enumerated() {
            let next = i + 1 < chars.count ? chars[i + 1] : nil
            // A new word starts at an upper-case letter after a lower-case one, or at the last capital of an acronym.
            if c.isUppercase, !current.isEmpty, current.last!.isLowercase || (next?.isLowercase ?? false) {
                words.append(current)
                current = ""
            }
            current.append(c)
        }
        words.append(current)
        return words.count >= 2 ? words.joined(separator: " ").lowercased() : nil
    }

    // MARK: Fingerprints

    public static func fingerprint(of el: UIElement, in s: Snapshot) -> Fingerprint {
        let window = el.windowRef.flatMap { s.window($0) }
        var rel: ScreenRect?
        if let f = el.frame, let wf = window?.frame { rel = ScreenRect(x: f.x - wf.x, y: f.y - wf.y, width: f.width, height: f.height) }
        let item = isListItem(el, in: s) ? el.value.flatMap { $0.isEmpty ? nil : $0 } : nil
        return Fingerprint(role: el.role, names: el.names, identifier: el.identifier, windowTitle: window?.title, relativeFrame: rel, item: item)
    }

    /// A row, a cell, or a text field inside one: what it shows is an item's name (Finder and file panels).
    static func isListItem(_ el: UIElement, in s: Snapshot) -> Bool {
        if ["AXRow", "AXCell", "AXOutlineRow"].contains(el.role) { return true }
        return el.role == "AXTextField" && ["AXCell", "AXRow"].contains(el.parentRef.flatMap { s.element($0)?.role } ?? "")
    }

    /// A window title without its numbering and edit marks, so successive untitled documents compare equal.
    static func titleStem(_ t: String) -> String {
        t.replacingOccurrences(of: #"[\d\s—–\-*•]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// What a bare ref names in snapshot `s`, kept with a target so that later snapshots (which number elements and
    /// windows afresh) find the same thing again.
    public static func anchor(_ ref: String, in s: Snapshot) -> Target.Anchor? {
        if let w = s.window(ref) { return .window(id: w.windowId, title: w.title, frame: w.frame) }
        return s.element(ref).map { .element(fingerprint(of: $0, in: s)) }
    }

    /// The ref the anchored element or window carries in `s`. Among equally good matches the one still carrying the old
    /// ref wins (an unchanged UI is numbered the same way); with `sameFrameIsSame`, nested duplicates of one frame (a
    /// canvas inside a group of the same size) count as one area, as they do for a point.
    public static func locate(_ anchor: Target.Anchor, ref: String?, in s: Snapshot, sameFrameIsSame: Bool = false) -> String? {
        switch anchor {
        case .window(let id, let title, let frame):
            if let id, let w = s.windows.first(where: { $0.windowId == id }) { return w.ref }
            return s.windows.first { $0.title == title && $0.frame == frame }?.ref
        case .element(let fp):
            let ranked = scored(fp, in: s)
            guard let best = ranked.first else { return samePlace(fp, ref: ref, in: s) }
            let tied = ranked.dropFirst().filter { best.1 - $0.1 < 0.25 }
            if tied.isEmpty { return best.0.ref }
            if sameFrameIsSame, best.0.frame != nil, tied.allSatisfy({ $0.0.frame == best.0.frame }) { return best.0.ref }
            if let ref, best.0.ref == ref || tied.contains(where: { $0.0.ref == ref }) { return ref }
            return nil
        }
    }

    /// The element still carrying `ref` when it is the fingerprinted one renamed in place (a Play button now saying
    /// Pause): the same role at the same place in its window.
    static func samePlace(_ fp: Fingerprint, ref: String?, in s: Snapshot) -> String? {
        guard let ref, let el = s.element(ref), el.role == fp.role, let rel = fp.relativeFrame, let f = el.frame,
              let wf = el.windowRef.flatMap({ s.window($0) })?.frame else { return nil }
        let d = abs((f.x - wf.x) - rel.x) + abs((f.y - wf.y) - rel.y) + abs(f.width - rel.width) + abs(f.height - rel.height)
        return d <= 4 ? ref : nil
    }

    /// A relative target's container (a bare ref) as it is in `s`: by the target's anchor, else by what the ref named in
    /// the planning snapshot. A container that is gone fails instead of naming whatever now carries its ref.
    public static func rebound(_ target: Target, in s: Snapshot, planning: Snapshot?) throws -> Target {
        guard let ref = target.ref, target.role == nil, target.label == nil, target.identifier == nil else { return target }
        let anchor = target.anchor ?? planning.flatMap { $0.id == s.id ? nil : Self.anchor(ref, in: $0) }
        guard let anchor else { return target }
        guard let now = locate(anchor, ref: ref, in: s, sameFrameIsSame: true) else {
            throw ResolveError.notFound("\(target.description) (its container is not there any more)")
        }
        var t = target
        t.ref = now
        return t
    }

    public static func find(_ fp: Fingerprint, in s: Snapshot) -> UIElement? {
        let ranked = scored(fp, in: s)
        // Two equally good matches are no identity: neither is the recorded element.
        if ranked.count > 1, ranked[0].1 - ranked[1].1 < 0.25 { return nil }
        return ranked.first?.0
    }

    /// Every element that may be the fingerprinted one, best first.
    static func scored(_ fp: Fingerprint, in s: Snapshot) -> [(UIElement, Double)] {
        var out: [(UIElement, Double)] = []
        // Identical windows (several documents) carry identical elements: the focused one is the one being worked on.
        let focused = s.windows.first(where: \.isFocused)?.ref
        for el in s.elements where el.role == fp.role {
            // A list item is the one showing the recorded name; one recorded without it (older skills) is no identity.
            if isListItem(el, in: s) {
                guard let item = fp.item, fold(el.value ?? "") == fold(item) else { continue }
            }
            var score = el.windowRef != nil && el.windowRef == focused ? 0.5 : 0
            // A window like the recorded one ("Untitled 7" then, "Untitled 8" now) beats a differently named focused
            // window: a new document can open behind the one that keeps focus.
            if let want = fp.windowTitle.map(titleStem), !want.isEmpty,
               let title = el.windowRef.flatMap({ s.window($0)?.title }), titleStem(title) == want { score += 1 }
            if let id = fp.identifier, !id.isEmpty {
                if el.identifier == id { score += 4 } else { continue }
            }
            let names = Set(el.names.map(fold))
            let wanted = Set(fp.names.map(fold))
            if !wanted.isEmpty {
                let overlap = names.intersection(wanted).count
                if overlap == 0 { continue }
                score += Double(overlap)
            }
            if let rel = fp.relativeFrame, let f = el.frame, let wf = el.windowRef.flatMap({ s.window($0) })?.frame {
                let dx = abs((f.x - wf.x) - rel.x), dy = abs((f.y - wf.y) - rel.y)
                score += max(0, 2 - (dx + dy) / 40)
                if dx + dy > 400 { continue }
            }
            out.append((el, score))
        }
        return out.enumerated().sorted { $0.element.1 != $1.element.1 ? $0.element.1 > $1.element.1 : $0.offset < $1.offset }.map(\.element)
    }
}
