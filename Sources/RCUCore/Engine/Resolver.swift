import Foundation

public struct ResolvedTarget: Sendable {
    public var handle: ElementHandle?
    public var element: UIElement?
    public var frame: ScreenRect?
    public var point: ScreenPoint
    public var via: String
    /// For a point inside a container: the container's frame and window, also when it was found only by looking
    /// (drawn text, a visual mark), which leaves no element to read them from.
    public var containerFrame: ScreenRect?
    public var containerWindow: String?
    /// The element lies wholly outside its window (scrolled out of view): a pointer at it would miss the window.
    public var outsideWindow = false
    /// Nearest enclosing `AXScrollArea` when the element lives inside a scrollable viewport (used for auto-reveal).
    public var scrollContainer: UIElement? = nil
    /// Anchored visual mark (`m#`) when this target resolved through local visual perception.
    public var visualMark: VisualMark? = nil
    /// Live-guarded `CanvasFrame` when this target resolved against `canvas` or `r#`.
    public var canvasFrame: CanvasFrame? = nil
    /// Resolved `CanvasRegion` when this target named `r#` or `r#@seed`.
    public var canvasRegion: CanvasRegion? = nil

    public init(handle: ElementHandle?, element: UIElement?, frame: ScreenRect?, point: ScreenPoint, via: String,
                containerFrame: ScreenRect? = nil, containerWindow: String? = nil,
                scrollContainer: UIElement? = nil, visualMark: VisualMark? = nil,
                canvasFrame: CanvasFrame? = nil, canvasRegion: CanvasRegion? = nil) {
        self.handle = handle
        self.element = element
        self.frame = frame
        self.point = point
        self.via = via
        self.containerFrame = containerFrame
        self.containerWindow = containerWindow
        self.scrollContainer = scrollContainer
        self.visualMark = visualMark
        self.canvasFrame = canvasFrame
        self.canvasRegion = canvasRegion
    }
}

/// Compact summary of an ancestor control in a `Fingerprint` path.
public struct AncestorTag: Codable, Hashable, Sendable {
    public var role: String
    public var label: String?
    public var identifier: String?

    public init(role: String, label: String? = nil, identifier: String? = nil) {
        self.role = role
        self.label = label
        self.identifier = identifier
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
    /// A spreadsheet cell's place in its table: its identity, which what it shows is not.
    public var row: Int?
    public var column: Int?
    /// Optional subrole (e.g. `AXCloseButton`, `AXSearchField`).
    public var subrole: String?
    /// Up to 4 nearest ancestors (role + label/stable id) for structural disambiguation.
    public var ancestorPath: [AncestorTag]?
    /// Window-normalized (0..1) frame, resilient across window resizes.
    public var normalizedFrame: ScreenRect?
    /// Enclosing table/outline title or stable identifier for grid cells.
    public var tableAnchor: String?

    public init(role: String, names: [String], identifier: String? = nil, windowTitle: String? = nil,
                relativeFrame: ScreenRect? = nil, item: String? = nil, row: Int? = nil, column: Int? = nil,
                subrole: String? = nil, ancestorPath: [AncestorTag]? = nil, normalizedFrame: ScreenRect? = nil,
                tableAnchor: String? = nil) {
        self.role = role
        self.names = names
        self.identifier = identifier
        self.windowTitle = windowTitle
        self.relativeFrame = relativeFrame
        self.item = item
        self.row = row
        self.column = column
        self.subrole = subrole
        self.ancestorPath = ancestorPath
        self.normalizedFrame = normalizedFrame
        self.tableAnchor = tableAnchor
    }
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
    static let maxEntries = 256
    private let lock = NSLock()
    private var rects: [String: ScreenRect] = [:]
    private var order: [String] = []
    static func key(_ pid: Int32, _ mark: String, view: String) -> String { "\(pid)|\(view)|\(mark)" }
    func get(pid: Int32, _ mark: String, view: String) -> ScreenRect? { lock.withLock { rects[Self.key(pid, mark, view: view)] } }
    func set(pid: Int32, _ mark: String, view: String, _ r: ScreenRect) {
        let k = Self.key(pid, mark, view: view)
        lock.withLock {
            if rects[k] == nil { order.append(k) }
            rects[k] = r
            while rects.count > Self.maxEntries, !order.isEmpty {
                let oldest = order.removeFirst()
                rects.removeValue(forKey: oldest)
            }
        }
    }
    func clear(pid: Int32) {
        lock.withLock {
            rects = rects.filter { !$0.key.hasPrefix("\(pid)|") }
            order.removeAll { $0.hasPrefix("\(pid)|") }
        }
    }
}

/// A label pattern compiled once: scoring every element of a snapshot against it compiles nothing more.
public struct LabelMatcher: Sendable {
    let full: NSRegularExpression?
    let partial: NSRegularExpression?
    /// The text readings that differ from every regex reading, when one of those compiled: "Report (1).pdf" as a regex
    /// also matches "Report 1.pdf", and the row showing the text itself must outrank it.
    let literalFull: NSRegularExpression?
    let literalPartial: NSRegularExpression?

    /// What a match by the text reading adds over a match by the regex reading alone: more than `Resolver.margin` and
    /// the window bonus, so the element showing the text is never tied with a look-alike.
    static let literalBonus = 1.0

    /// A pattern is read both as a regex and as the text it is written as: "Report (1).pdf" names the row showing
    /// exactly that, which the regex reading never matches. An alternative that is no regex is read as text only.
    public init(_ pattern: String) {
        let regex = Resolver.alternatives(of: Resolver.foldPattern(UIWords.expand(pattern)), groups: true).filter { !$0.isEmpty }
        var seen = Set(regex)
        let literal = Resolver.alternatives(of: pattern, groups: true).map(Resolver.fold).filter { !$0.isEmpty }
            .map(NSRegularExpression.escapedPattern).filter { seen.insert($0).inserted }
        func compiles(_ alts: [String]) -> Bool { (try? NSRegularExpression(pattern: "(?:\(alts.joined(separator: "|")))")) != nil }
        let usable = compiles(regex) ? regex : regex.filter { compiles([$0]) }
        func whole(_ body: String) -> NSRegularExpression? { try? NSRegularExpression(pattern: "^(?:\(body))$", options: [.caseInsensitive]) }
        // A partial match covers whole words: "OK" is not inside "Dokument".
        func words(_ body: String) -> NSRegularExpression? {
            try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])(?:\(body))(?![\\p{L}\\p{N}])", options: [.caseInsensitive])
        }
        let body = (usable + literal).joined(separator: "|")
        let rival = !usable.isEmpty && !literal.isEmpty
        full = body.isEmpty ? nil : whole(body)
        partial = body.isEmpty ? nil : words(body)
        literalFull = rival ? whole(literal.joined(separator: "|")) : nil
        literalPartial = rival ? words(literal.joined(separator: "|")) : nil
    }

    /// Full-name match scores higher than a partial match, and a match by the text reading higher than one by the regex
    /// reading alone; nil when the pattern matches no name.
    public func score(_ names: [String]) -> Double? {
        var best: Double?
        for name in names {
            let n = Resolver.fold(name)
            guard !n.isEmpty else { continue }
            let range = NSRange(n.startIndex..., in: n)
            let s: Double
            if literalFull?.firstMatch(in: n, range: range) != nil { return 4 + Self.literalBonus }
            if full?.firstMatch(in: n, range: range) != nil { s = 4 }
            else if literalPartial?.firstMatch(in: n, range: range) != nil { s = 2.5 + Self.literalBonus }
            else if partial?.firstMatch(in: n, range: range) != nil { s = 2.5 }
            else { continue }
            best = max(best ?? 0, s)
        }
        return best
    }

    /// Whether a name matches the text reading where it differs from the regex reading.
    func matchesText(_ names: [String]) -> Bool {
        guard let literalPartial else { return false }
        return names.contains { name in
            let n = Resolver.fold(name)
            return literalPartial.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil
        }
    }
}

/// Compiled label patterns. A plan names few labels, and every scan, wait poll and check asks for them again.
final class MatcherCache: @unchecked Sendable {
    private let lock = NSLock()
    private var matchers: [String: LabelMatcher] = [:]
    private var count = 0
    /// How many patterns were compiled so far.
    var compiled: Int { lock.withLock { count } }

    func matcher(_ pattern: String) -> LabelMatcher {
        if let hit = lock.withLock({ matchers[pattern] }) { return hit }
        let made = LabelMatcher(pattern)
        lock.withLock {
            if matchers.count >= 512 { matchers.removeAll() }
            matchers[pattern] = made
            count += 1
        }
        return made
    }
}

/// Late selector binding: the cheapest rung that works wins (fingerprint → ref → scored match → visual choice → OCR/mark).
public struct Resolver: Sendable {
    public let desktop: DesktopIO
    public let grounder: VisualGrounder?
    /// Visually grounded controls, relative to their window, so repeated use skips the visual model. A step whose
    /// expectation fails after using a cached mark drops it (see `forgetMarks`).
    let marks = MarkCache()

    public init(desktop: DesktopIO, grounder: VisualGrounder? = nil) {
        self.desktop = desktop
        self.grounder = grounder
    }

    /// Standard actionable error when a persisted `CanvasFrame` fails its live geometry or border fingerprint guard.
    public static let staleCanvasMessage = "canvas frame changed (panned/zoomed/resized); re-run look(overlay: \"canvas\")"

    /// Resolves a native canvas target (`canvas`, `canvas@(u,v)`, `r#`, `r#@seed`, `r#@(u,v)`) against `canvas` and `snapshot`,
    /// enforcing window presence, `windowFrame` (±2 pt), and absence of covering dialogs/sheets.
    public static func resolveCanvasTarget(_ target: Target, canvas: CanvasFrame, in snapshot: Snapshot) throws -> ResolvedTarget {
        guard let canvasTarget = target.canvasTarget else {
            throw ResolveError.notFound(target.description)
        }
        guard let win = snapshot.windows.first(where: { $0.windowId == canvas.windowId }),
              win.placement != .hidden && win.placement != .otherSpace,
              let wf = win.frame, wf.width > 1, wf.height > 1 else {
            throw ResolveError.notFound(staleCanvasMessage)
        }
        if let dialog = blockingDialog(snapshot), dialog != win.ref {
            throw ResolveError.blocked("\(target.description) is behind the dialog \(dialog), which takes input until it closes")
        }
        if snapshot.elements.contains(where: { $0.role == "AXSheet" && $0.windowRef == win.ref && !isItsWindow($0, in: snapshot) }) {
            throw ResolveError.blocked("\(target.description) shows a sheet, which takes input until it closes")
        }
        guard abs(wf.width - canvas.windowFrame.width) <= 2.0 && abs(wf.height - canvas.windowFrame.height) <= 2.0 else {
            throw ResolveError.notFound(staleCanvasMessage)
        }
        let sr = canvas.screenRect(in: wf)
        guard !sr.isEmpty else { throw ResolveError.notFound(staleCanvasMessage) }

        switch canvasTarget {
        case .frame:
            if let rel = target.relative {
                let pt = canvas.screenPoint(fromCanvas: rel, in: wf)
                let side = min(12.0, min(sr.width, sr.height) / 4.0)
                let area = ScreenRect(x: max(sr.minX, pt.x - side / 2), y: max(sr.minY, pt.y - side / 2),
                                      width: max(2.0, side), height: max(2.0, side))
                return ResolvedTarget(handle: nil, element: nil, frame: area, point: pt, via: "canvas-point",
                                      containerFrame: sr, containerWindow: win.ref, canvasFrame: canvas)
            }
            return ResolvedTarget(handle: nil, element: nil, frame: sr, point: sr.center, via: "canvas",
                                  containerFrame: wf, containerWindow: win.ref, canvasFrame: canvas)

        case .region(let id, let useSeed):
            guard let region = canvas.region(id) else {
                throw ResolveError.notFound("\(id) (region \(id) not found in active canvas frame; re-run look(overlay: \"canvas\", topology: true))")
            }
            let regRect = ScreenRect(
                x: sr.x + region.normalizedRect.x * sr.width,
                y: sr.y + region.normalizedRect.y * sr.height,
                width: max(2.0, region.normalizedRect.width * sr.width),
                height: max(2.0, region.normalizedRect.height * sr.height)
            )
            let pt: ScreenPoint
            if let rel = target.relative {
                pt = ScreenPoint(x: regRect.x + rel.x * regRect.width, y: regRect.y + rel.y * regRect.height)
            } else {
                let seed = region.interiorSeed
                if (0...1).contains(seed.x) && (0...1).contains(seed.y) {
                    pt = canvas.screenPoint(fromCanvas: seed, in: wf)
                } else {
                    pt = regRect.center
                }
            }
            let side = min(12.0, min(regRect.width, regRect.height) / 2.0)
            let sampleFrame = (useSeed || target.relative != nil)
                ? ScreenRect(x: max(sr.minX, pt.x - side / 2), y: max(sr.minY, pt.y - side / 2),
                             width: max(2.0, side), height: max(2.0, side))
                : regRect
            return ResolvedTarget(handle: nil, element: nil, frame: sampleFrame, point: pt,
                                  via: useSeed ? "canvas-region-seed" : "canvas-region",
                                  containerFrame: sr, containerWindow: win.ref,
                                  canvasFrame: canvas, canvasRegion: region)
        }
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

    /// The one candidate of exactly the role asked for, when the others are only relatives of it: a row named like one of
    /// its cells is not what `@AXCell"…"` names.
    static func onlyOfRole(_ wanted: String?, among options: [UIElement]) -> UIElement? {
        guard let role = wanted?.split(separator: "/").first.map(String.init) else { return nil }
        let exact = options.filter { $0.role.caseInsensitiveCompare(role) == .orderedSame }
        return exact.count == 1 && exact.count < options.count ? exact[0] : nil
    }

    public func resolve(_ target: Target, in snapshot: Snapshot, planning: Snapshot? = nil, fingerprint: Fingerprint? = nil,
                        app: AppRef, allowAmbiguityJudge: Bool = true) async throws -> (ResolvedTarget, [ModelUsage]) {
        if !target.fallbacks.isEmpty {
            var primary = target
            primary.fallbacks = []
            var firstNotFound: ResolveError?
            for alt in [primary] + target.fallbacks {
                do {
                    return try await resolve(alt, in: snapshot, planning: planning, fingerprint: fingerprint, app: app,
                                             allowAmbiguityJudge: allowAmbiguityJudge)
                } catch let err as ResolveError {
                    // Fallbacks advance ONLY on .notFound; never mask ambiguity, dialog blocks, or low visual certainty.
                    if case .notFound = err {
                        if firstNotFound == nil { firstNotFound = err }
                        continue
                    }
                    throw err
                }
            }
            throw firstNotFound ?? ResolveError.notFound(target.description + (TargetHints.nearestElements(for: target, in: snapshot) ?? ""))
        }
        let found = try await locate(target, in: snapshot, planning: planning, fingerprint: fingerprint, app: app,
                                     allowAmbiguityJudge: allowAmbiguityJudge)
        // An accessibility action reaches a window that a dialog blocks (it would open a second dialog behind the first).
        if let el = found.0.element, let reason = Self.blockedBy(el, in: snapshot) {
            throw ResolveError.blocked("\(target.description) is behind \(reason), which takes input until it closes")
        }
        return found
    }

    /// The dialog in front of the element's window ("the dialog w2" or "the sheet e127 \"Export\"") when the element is
    /// in a window it blocks.
    static func blockedBy(_ el: UIElement, in s: Snapshot) -> String? {
        if let dialog = blockingDialog(s), let w = el.windowRef, w != dialog, !insideSheetShownAs(dialog, el, in: s), !isSheetShownAs(dialog, el, in: s) {
            return "the dialog \(dialog)" + (s.window(dialog).map { $0.title.isEmpty ? "" : " \"\($0.title)\"" } ?? "")
        }
        guard blockedBySheet(s).contains(el.ref), let sheet = s.elements.last(where: { $0.role == "AXSheet" && $0.windowRef == el.windowRef }) else { return nil }
        return "the sheet \(sheet.ref)" + (sheet.label.map { " \"\($0)\"" } ?? "")
    }

    /// Whether `el` lies in a sheet that accessibility also lists as the window `dialog`: a sheet is a child of its
    /// parent window and, for some apps, a window of its own too. The element is then in the dialog, not behind it.
    static func insideSheetShownAs(_ dialog: String, _ el: UIElement, in s: Snapshot) -> Bool {
        guard let df = s.window(dialog)?.frame else { return false }
        var parent = el.parentRef
        var seen = Set<String>()
        while let ref = parent, seen.insert(ref).inserted, let p = s.element(ref) {
            if p.role == "AXSheet", let f = p.frame {
                return abs(f.x - df.x) < 2 && abs(f.y - df.y) < 2 && abs(f.width - df.width) < 2 && abs(f.height - df.height) < 2
            }
            parent = p.parentRef
        }
        return false
    }

    /// Whether `el` is the sheet that accessibility also lists as the window `dialog` (a save panel is both): it is
    /// that dialog, not something behind it.
    static func isSheetShownAs(_ dialog: String, _ el: UIElement, in s: Snapshot) -> Bool {
        guard el.role == "AXSheet", let f = el.frame, let df = s.window(dialog)?.frame else { return false }
        return abs(f.x - df.x) < 2 && abs(f.y - df.y) < 2 && abs(f.width - df.width) < 2 && abs(f.height - df.height) < 2
    }

    /// A sheet that takes its whole window: an alert that accessibility lists as a window and, within it, as a sheet
    /// beside its own buttons. It covers nothing of that window.
    static func isItsWindow(_ sheet: UIElement, in s: Snapshot) -> Bool {
        guard let f = sheet.frame, let wf = sheet.windowRef.flatMap({ s.window($0) })?.frame else { return false }
        return abs(f.x - wf.x) < 2 && abs(f.y - wf.y) < 2 && abs(f.width - wf.width) < 2 && abs(f.height - wf.height) < 2
    }

    /// Elements of a window that shows a sheet (a dialog attached to it): they take no input until the sheet closes. The
    /// sheet and everything in it do.
    static func blockedBySheet(_ s: Snapshot) -> Set<String> {
        let windows = Set(s.elements.filter { $0.role == "AXSheet" && !isItsWindow($0, in: s) }.compactMap(\.windowRef))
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

    /// `container` marks the search for what a relative point lies in.
    private func locate(_ target: Target, in snapshot: Snapshot, planning: Snapshot?, fingerprint: Fingerprint?,
                        app: AppRef, container: Bool = false, allowAmbiguityJudge: Bool = true) async throws -> (ResolvedTarget, [ModelUsage]) {
        if let p = target.point {
            return (ResolvedTarget(handle: nil, element: nil, frame: nil, point: p, via: "point"), [])
        }
        if let offset = target.cursorOffset {
            guard let cur = await desktop.cursorPosition() else {
                throw ResolveError.notFound("\(target.description) (current cursor position is unavailable)")
            }
            let raw = ScreenPoint(x: cur.x + offset.x, y: cur.y + offset.y)
            let win = snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
            let pt: ScreenPoint
            if let wf = win?.frame, wf.width > 1, wf.height > 1 {
                pt = ScreenPoint(x: max(wf.minX, min(wf.maxX - 1, raw.x)), y: max(wf.minY, min(wf.maxY - 1, raw.y)))
            } else {
                pt = raw
            }
            return (ResolvedTarget(handle: nil, element: nil, frame: nil, point: pt, via: "cursor",
                                   containerFrame: win?.frame, containerWindow: win?.ref), [])
        }
        if case .visualMark(let mark)? = target.anchor {
            let win = mark.windowId.flatMap { id in snapshot.windows.first { $0.windowId == id } }
                ?? snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
            guard let win, let wf = win.frame, wf.width > 1, wf.height > 1 else {
                throw ResolveError.notFound("\(target.description) (visual mark window is no longer visible)")
            }
            if let dialog = Self.blockingDialog(snapshot), dialog != win.ref {
                throw ResolveError.blocked("\(target.description) is behind the dialog \(dialog), which takes input until it closes")
            }
            if snapshot.elements.contains(where: { $0.role == "AXSheet" && $0.windowRef == win.ref && !Self.isItsWindow($0, in: snapshot) }) {
                throw ResolveError.blocked("\(target.description) shows a sheet, which takes input until it closes")
            }
            let nr = mark.normalizedRect
            let rect = ScreenRect(x: wf.x + nr.x * wf.width, y: wf.y + nr.y * wf.height,
                                  width: max(2, nr.width * wf.width), height: max(2, nr.height * wf.height))
            return (ResolvedTarget(handle: nil, element: nil, frame: rect, point: rect.center, via: "visual-mark",
                                   containerFrame: wf, containerWindow: win.ref, visualMark: mark), [])
        }
        if let rel = target.relative {
            // A remembered procedure names the container by the fingerprint recorded with it, not by a ref of its own run.
            var target = target
            if let fp = fingerprint, target.anchor == nil, target.role == nil, target.label == nil, target.identifier == nil,
               let ref = target.ref, snapshot.window(ref) == nil {
                target.anchor = .element(fp)
            }
            let bound = try Self.rebound(target, in: snapshot, planning: planning)
            let base = bound.container
            if base.ref != nil, base.role == nil, base.label == nil, base.identifier == nil {
                let r = try Self.relative(bound, in: snapshot)
                return (ResolvedTarget(handle: r.container.map { ElementHandle(snapshotId: snapshot.id, ref: $0.ref) }, element: nil,
                                       frame: r.area, point: r.point, via: "relative"), [])
            }
            // A container named by role and label, by its drawn text or as a visual mark is found as any target is,
            // ties included; the point lies inside what was found.
            let (found, usage) = try await locate(base, in: snapshot, planning: planning, fingerprint: fingerprint, app: app,
                                                  container: true, allowAmbiguityJudge: allowAmbiguityJudge)
            guard let frame = found.frame, frame.width > 1, frame.height > 1 else {
                throw ResolveError.notFound("\(base.description) (no container with a frame)")
            }
            let window = found.element?.windowRef ?? Self.window(showing: frame, in: snapshot)
            let r = try Self.place(rel, in: frame, element: found.element, windowRef: window, hit: found.element == nil, of: target, in: snapshot)
            // A point inside a remembered mark is as stale as the mark: the caller drops it the same way.
            return (ResolvedTarget(handle: found.handle, element: nil, frame: r.area, point: r.point,
                                   via: found.via == "mark-cache" ? found.via : "relative", containerFrame: frame, containerWindow: window), usage)
        }
        if let fp = fingerprint, let el = Self.find(fp, in: snapshot) {
            return (Self.resolved(el, snapshot, via: "fingerprint"), [])
        }
        // A recorded element that is gone must not be replaced by whatever now carries its old ref.
        if fingerprint != nil, target.ref != nil, target.role == nil, target.label == nil, target.identifier == nil {
            throw ResolveError.notFound("\(target.description) (the recorded element is not there)")
        }
        // A bare window ref is the window itself: its frame, and its centre as the point.
        if let w = try Self.window(target, in: snapshot, planning: planning) {
            guard let frame = w.frame, frame.width > 1, frame.height > 1 else { throw ResolveError.notFound("\(target.description) (the window has no frame)") }
            if let dialog = Self.blockingDialog(snapshot), dialog != w.ref {
                throw ResolveError.blocked("\(target.description) is behind the dialog \(dialog), which takes input until it closes")
            }
            if snapshot.elements.contains(where: { $0.role == "AXSheet" && $0.windowRef == w.ref }) {
                throw ResolveError.blocked("\(target.description) shows a sheet, which takes input until it closes")
            }
            return (ResolvedTarget(handle: nil, element: nil, frame: frame, point: frame.center, via: "window"), [])
        }
        if let ref = target.ref, target.scope == nil {
            if planning == nil || planning?.id == snapshot.id, let el = snapshot.element(ref) {
                return (Self.resolved(el, snapshot, via: "ref"), [])
            }
            if let planning, planning.element(ref) != nil, let anchor = Self.anchor(ref, in: planning),
               let now = Self.locate(anchor, ref: ref, in: snapshot), let el = snapshot.element(now) {
                return (Self.resolved(el, snapshot, via: "ref→match"), [])
            }
            // The element that still carries the ref and still is what the ref named is that element wherever it has
            // moved to (its window was resized, its list scrolled).
            if let planning, let was = planning.element(ref), let el = snapshot.element(ref), Self.sameThing(was, el, then: planning, now: snapshot) {
                return (Self.resolved(el, snapshot, via: "ref"), [])
            }
        }
        if case .spatial(let relation, let anchorTarget)? = target.scope,
           anchorTarget.text != nil || anchorTarget.mark != nil {
            // Async spatial anchor (e.g. `@AXTextField right_of text"Email"`).
            let (anchorFound, anchorUsage) = try await locate(anchorTarget, in: snapshot, planning: planning, fingerprint: nil,
                                                              app: app, allowAmbiguityJudge: allowAmbiguityJudge)
            let anchorFrame = anchorFound.frame ?? ScreenRect(x: anchorFound.point.x, y: anchorFound.point.y, width: 1, height: 1)
            var base = target
            base.scope = nil
            let ranked = Self.spatiallyRanked(Self.candidates(for: base, in: snapshot), relation: relation, anchor: anchorFrame, excludeRef: anchorFound.element?.ref)
            if let best = ranked.first {
                let close = ranked.dropFirst().prefix(5).filter { best.score - $0.score < Self.margin }
                if close.isEmpty {
                    return (Self.resolved(best.element, snapshot, via: "spatial"), anchorUsage)
                }
                let options = [best.element] + close.map(\.element)
                let frames = options.compactMap(\.frame)
                var usage = anchorUsage
                var unavailable = ""
                if allowAmbiguityJudge, frames.count == options.count {
                    let choice = try await chosen(target.description, among: frames, app: app, usage: &usage)
                    if let index = choice.index { return (Self.resolved(options[index], snapshot, via: "judge"), usage) }
                    unavailable = choice.note
                }
                throw ResolveError.ambiguous(target.description + ": " + options.map { Self.summary($0, in: snapshot) }.joined(separator: ", ")
                                             + "; name one by its ref" + unavailable)
            }
            throw ResolveError.notFound(target.description + (TargetHints.nearestElements(for: base, in: snapshot) ?? ""))
        }
        if target.role != nil || target.label != nil || target.identifier != nil || target.scope != nil {
            if case .inside(let containerTarget)? = target.scope,
               containerTarget.ref == nil, !Self.namesWindowKind(containerTarget),
               containerTarget.role != nil || containerTarget.label != nil || containerTarget.identifier != nil {
                _ = try Self.unique(containerTarget, in: snapshot)
            }
            let ranked = Self.candidates(for: target, in: snapshot)
            if let best = ranked.first {
                let close = ranked.dropFirst().prefix(5).filter { best.score - $0.score < Self.margin }
                if close.isEmpty {
                    return (Self.resolved(best.element, snapshot, via: "match"), [])
                }
                if let cell = Self.labelCell(best.element, among: close.map(\.element)) {
                    return (Self.resolved(cell, snapshot, via: "match"), [])
                }
                let options = [best.element] + close.map(\.element)
                if let only = Self.onlyOfRole(target.role, among: options) {
                    return (Self.resolved(only, snapshot, via: "match"), [])
                }
                let frames = options.compactMap(\.frame)
                var usage: [ModelUsage] = []
                var unavailable = ""
                if allowAmbiguityJudge, frames.count == options.count {
                    let choice = try await chosen(target.description, among: frames, app: app, usage: &usage)
                    if let index = choice.index { return (Self.resolved(options[index], snapshot, via: "judge"), usage) }
                    unavailable = choice.note
                }
                throw ResolveError.ambiguous(target.description + ": " + options.map { Self.summary($0, in: snapshot) }.joined(separator: ", ")
                                             + "; name one by its ref" + unavailable)
            }
            if !target.isLiteralIdentity && target.mark == nil && target.text == nil && target.scope == nil, let label = target.label {
                // If an element matching this selector exists behind a blocking dialog or sheet, report `.blocked`
                // rather than falling back to OCR or a `|` fallback alternative.
                if let blockedEl = Self.baseCandidates(for: target, in: snapshot, includeBlocked: true).first?.element,
                   let reason = Self.blockedBy(blockedEl, in: snapshot) {
                    throw ResolveError.blocked("\(target.description) is behind \(reason), which takes input until it closes")
                }
                // Fractions of a caption's box are no point in the element it names: only `text"…"` and `mark"…"`
                // make a container of something drawn.
                if container { throw ResolveError.notFound("\(target.description) (no container with a frame)") }
                let (hit, boxes) = try await ocrHitWithBoxes(label, target: target, snapshot: snapshot, app: app)
                if let hit { return hit }
                let focusedWin = snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
                let hint = (TargetHints.nearestElements(for: target, in: snapshot) ?? "")
                    + (TargetHints.nearestOCR(for: label, in: boxes, window: focusedWin) ?? "")
                throw ResolveError.notFound(target.description + hint)
            }
            if target.scope == nil,
               let blockedEl = Self.baseCandidates(for: target, in: snapshot, includeBlocked: true).first?.element,
               let reason = Self.blockedBy(blockedEl, in: snapshot) {
                throw ResolveError.blocked("\(target.description) is behind \(reason), which takes input until it closes")
            }
            throw ResolveError.notFound(target.description + (TargetHints.nearestElements(for: target, in: snapshot) ?? ""))
        }
        if let text = target.text {
            let (hit, boxes) = try await ocrHitWithBoxes(text, target: target, snapshot: snapshot, app: app)
            if let hit { return hit }
            let focusedWin = snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
            let ocrHint = TargetHints.nearestOCR(for: text, in: boxes, window: focusedWin) ?? ""
            throw ResolveError.notFound(target.description + " (no element shows it and text recognition did not read it in the focused window; "
                                        + "mark\"…\" finds it by its look)" + ocrHint)
        }
        if let mark = target.mark, let grounder {
            let focusedWindow = snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first
            let region = focusedWindow?.frame
            let window = focusedWindow?.ref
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
                    Diagnostics.write("mark \"\(mark)\" → \(g.rect) p=\(g.probability)\n")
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
        throw ResolveError.notFound(target.description + (TargetHints.nearestElements(for: target, in: snapshot) ?? ""))
    }

    /// A visual choice among equally good matches, by index. Equal matches stay unresolved unless the choice clearly
    /// picks one: neither a missing judge nor an uncertain answer may turn a tie into input on the first candidate.
    private func chosen(_ description: String, among frames: [ScreenRect], app: AppRef,
                        usage: inout [ModelUsage]) async throws -> (index: Int?, note: String) {
        guard let grounder else { return (nil, "") }
        do {
            if let pick = try await grounder.choose(description, app: app, candidates: frames), pick.index >= 0, pick.index < frames.count {
                usage.append(pick.usage)
                if try await accepted(pick.probability, description, rect: frames[pick.index], app: app, usage: &usage) { return (pick.index, "") }
            }
            return (nil, "")
        } catch {
            // The tie is the finding; a visual choice that could not be made adds nothing a replan could use.
            if error is CancellationError || Task.isCancelled { throw error }
            return (nil, " (no visual choice: \(error))")
        }
    }

    /// The window a bare window ref names, found again by its anchor when the snapshot is newer than the plan's. Nil
    /// when the target is no bare ref or names no window.
    static func window(_ target: Target, in s: Snapshot, planning: Snapshot?) throws -> WindowInfo? {
        guard let ref = target.ref, target.relative == nil, target.role == nil, target.label == nil, target.identifier == nil, target.scope == nil else { return nil }
        let later = planning.map { $0.id != s.id } ?? false
        guard let anchor = target.anchor ?? (later ? planning.flatMap { Self.anchor(ref, in: $0) } : nil) else {
            return later ? nil : s.window(ref)
        }
        guard case .window = anchor else { return nil }
        guard let now = locate(anchor, ref: ref, in: s), let w = s.window(now) else {
            throw ResolveError.notFound("\(target.description) (the window is not there any more)")
        }
        return w
    }

    /// The window a frame found on screen (drawn text, a visual mark) lies in: the focused one when it does.
    static func window(showing frame: ScreenRect, in s: Snapshot) -> String? {
        let inside = s.windows.filter { $0.frame?.contains(frame.center) == true }
        return (inside.first(where: \.isFocused) ?? inside.first)?.ref
    }

    /// The element a role, label or identifier names when nothing else matches as well; nil when nothing matches.
    /// Equal matches are a tie, as they are for a plain target.
    static func unique(_ target: Target, in s: Snapshot) throws -> UIElement? {
        guard target.role != nil || target.label != nil || target.identifier != nil else { return nil }
        let ranked = candidates(for: target, in: s)
        guard let best = ranked.first else { return nil }
        let close = ranked.dropFirst().prefix(5).filter { best.score - $0.score < margin }
        if close.isEmpty { return best.element }
        if let cell = labelCell(best.element, among: close.map(\.element)) { return cell }
        throw ResolveError.ambiguous(target.description + ": " + ([best] + close).map { summary($0.element, in: s) }.joined(separator: ", ")
                                     + "; name one by its ref")
    }

    /// The point a relative target names inside its container (an element or a window, found in the live snapshot), with
    /// a small sample area around it. Refused when the point is outside the visible container, under a dialog in front,
    /// or under a control or panel drawn over the container (input there would go to that control). A container found
    /// only by looking (drawn text, a visual mark) needs `resolve`.
    public static func relative(_ target: Target, in s: Snapshot) throws -> (point: ScreenPoint, area: ScreenRect, container: UIElement?) {
        guard let rel = target.relative else { throw ResolveError.notFound(target.description) }
        let base = target.container
        var frame: ScreenRect?
        var element: UIElement?
        var windowRef: String?
        if let ref = base.ref, base.role == nil, base.label == nil, let w = s.window(ref) {
            frame = w.frame
            windowRef = w.ref
        } else if let el = try (base.ref.flatMap { s.element($0) }) ?? unique(base, in: s) {
            element = el
            frame = el.frame
            windowRef = el.windowRef
        }
        guard let f = frame, f.width > 1, f.height > 1 else { throw ResolveError.notFound("\(base.description) (no container with a frame)") }
        let r = try place(rel, in: f, element: element, windowRef: windowRef, hit: false, of: target, in: s)
        return (r.point, r.area, element)
    }

    /// The point at fractions `rel` of `f` and its sample area, with the refusals `relative` describes. `hit` marks a
    /// frame found by looking rather than an element or a whole window.
    static func place(_ rel: ScreenPoint, in f: ScreenRect, element: UIElement?, windowRef: String?, hit: Bool, of target: Target,
                      in s: Snapshot) throws -> (point: ScreenPoint, area: ScreenRect) {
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
        // Text or a mark found inside the sheet itself is the sheet's, not behind it.
        if element == nil, let w = windowRef, let sheet = s.elements.last(where: { $0.role == "AXSheet" && $0.windowRef == w }),
           !(hit && sheet.frame?.contains(p) == true) {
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
            // Inside a whole window, labelled groups are its content (the main view); inside an element, they are panels on top.
            return e.isInteractive || (element != nil && e.label != nil && panels.contains(e.role))
        }
        if let cover = covers.min(by: { ($0.frame!.width * $0.frame!.height) < ($1.frame!.width * $1.frame!.height) }) {
            throw ResolveError.notFound("\(target.description) (covered by \(summary(cover, in: s)); pick a point outside it)")
        }
        let side = max(3, min(9, min(f.width, f.height) / 8))
        return (p, ScreenRect(x: p.x - side / 2, y: p.y - side / 2, width: side, height: side))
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

    /// The drawn text that shows `pattern`, read as text: a caption equal to one of its alternatives, else the shortest
    /// caption holding one as whole words ("OK" is not inside "Book"). Captions that show it equally well (the same
    /// words drawn twice) are a tie, like equally named elements.
    func ocrHit(_ pattern: String, target: Target, snapshot: Snapshot, app: AppRef) async throws -> (ResolvedTarget, [ModelUsage])? {
        try await ocrHitWithBoxes(pattern, target: target, snapshot: snapshot, app: app).0
    }

    func ocrHitWithBoxes(_ pattern: String, target: Target, snapshot: Snapshot, app: AppRef) async throws -> ((ResolvedTarget, [ModelUsage])?, [TextBox]) {
        guard let region = snapshot.windows.first(where: \.isFocused)?.frame ?? snapshot.windows.first?.frame else { return (nil, []) }
        let boxes = try await desktop.ocr(region, in: app)
        let alternatives = pattern.split(separator: "|").map { Self.drawn(String($0)) }.filter { !$0.isEmpty }
        let words = alternatives.compactMap {
            try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: $0) + "(?![\\p{L}\\p{N}])")
        }
        // 0 for a caption equal to an alternative, 1 for one holding it, nil for any other.
        func rank(_ box: TextBox) -> Int? {
            let shown = Self.drawn(box.text)
            if alternatives.contains(shown) { return 0 }
            let range = NSRange(shown.startIndex..., in: shown)
            return words.contains { $0.firstMatch(in: shown, range: range) != nil } ? 1 : nil
        }
        let hits = boxes.compactMap { box in rank(box).map { (box: box, rank: $0) } }
        guard let first = hits.min(by: { ($0.rank, $0.box.text.count) < ($1.rank, $1.box.text.count) }) else { return (nil, boxes) }
        let best = first.box
        var options = [best]
        for hit in hits where hit.rank == first.rank && hit.box.text.count == best.text.count && !options.contains(where: { $0.frame == hit.box.frame }) {
            options.append(hit.box)
        }
        var usage: [ModelUsage] = []
        var pick = 0
        if options.count > 1 {
            let choice = try await chosen(target.description, among: options.map(\.frame), app: app, usage: &usage)
            guard let index = choice.index else {
                let places = options.map { "\"\($0.text)\" at (\(Int($0.frame.center.x.rounded())),\(Int($0.frame.center.y.rounded())))" }
                throw ResolveError.ambiguous(target.description + ": " + places.joined(separator: ", ") + "; name one by its point" + choice.note)
            }
            pick = index
        }
        let frame = options[pick].frame
        return ((ResolvedTarget(handle: nil, element: nil, frame: frame, point: frame.center, via: "ocr"), usage), boxes)
    }

    /// Computes the visible clip rectangle for `el` by intersecting its window frame with all enclosing `AXScrollArea`
    /// frames, returning both the clip rect and the nearest enclosing `AXScrollArea` (for auto-`scroll_into_view`).
    static func visibleClipRect(for el: UIElement, in s: Snapshot) -> (clip: ScreenRect?, scrollContainer: UIElement?) {
        var clip = el.windowRef.flatMap { s.window($0)?.frame }
        var nearestScroll: UIElement?
        var seen: Set<String> = [el.ref]
        var parent = el.parentRef
        while let p = parent, seen.insert(p).inserted, let anc = s.element(p) {
            if anc.role == "AXScrollArea" {
                if nearestScroll == nil { nearestScroll = anc }
                if let sf = anc.frame, !sf.isEmpty {
                    clip = clip.flatMap { $0.intersection(sf) } ?? sf
                }
            }
            parent = anc.parentRef
        }
        return (clip, nearestScroll)
    }

    static func resolved(_ el: UIElement, _ s: Snapshot, via: String) -> ResolvedTarget {
        let frame = el.frame
        // An element can report a frame wider than its window or scroll viewport: click the visible part, and mark
        // elements clipped out of their window or enclosing AXScrollArea as outsideWindow so auto-reveal can bring them in.
        var point = frame?.center ?? ScreenPoint(x: 0, y: 0)
        var outside = false
        let (clip, scrollContainer) = visibleClipRect(for: el, in: s)
        if let f = frame, !f.isEmpty, let clip {
            if let visible = f.intersection(clip), visible.width >= 2, visible.height >= 2 {
                point = visible.center
            } else {
                outside = true
            }
        }
        var r = ResolvedTarget(handle: ElementHandle(snapshotId: s.id, ref: el.ref), element: el, frame: frame, point: point, via: via,
                               scrollContainer: scrollContainer)
        r.outsideWindow = outside
        return r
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

    /// Text as recognition reads it off the screen: folded, with underscores as spaces (a line under a letter is often
    /// read as a gap, so "walk_cycle.tnz" comes back as "walk cycle.tnz").
    static func drawn(_ s: String) -> String { fold(s.replacingOccurrences(of: "_", with: " ")) }

    /// A label pattern folded per alternative, so each loses its own trailing ellipsis or colon. Unlike a name, an
    /// alternative keeps what it starts with (`.*Export`), and its escapes keep their case (`\S` is not `\s`): the
    /// regex is compiled case-insensitively.
    static func foldPattern(_ pattern: String) -> String {
        alternatives(of: pattern, groups: false).map(foldAlternative).joined(separator: "|")
    }

    /// The alternatives of a pattern, split at each `|` that is neither escaped nor in a character class; with `groups`,
    /// only at those outside parentheses too. A pattern with an unclosed group or class is split at every unescaped `|`:
    /// otherwise the opening bracket would swallow every later alternative.
    static func alternatives(of pattern: String, groups: Bool) -> [String] {
        split(pattern, groups: groups, classes: true) ?? split(pattern, groups: false, classes: false)!
    }

    /// The split, or nil when a group or class is still open at the end.
    private static func split(_ pattern: String, groups: Bool, classes: Bool) -> [String]? {
        var out: [String] = []
        var current = ""
        var escaped = false, inClass = false, depth = 0
        for c in pattern {
            if escaped { current.append(c); escaped = false; continue }
            switch c {
            case "\\": escaped = true
            case "[" where classes && !inClass: inClass = true
            case "]" where inClass: inClass = false
            case "(" where groups && !inClass: depth += 1
            case ")" where groups && !inClass: depth = max(0, depth - 1)
            case "|" where !inClass && depth == 0:
                out.append(current)
                current = ""
                continue
            default: break
            }
            current.append(c)
        }
        guard depth == 0, !inClass else { return nil }
        out.append(current)
        return out
    }

    /// One alternative of a pattern folded as `fold` folds a name, except that escape sequences (`\S`, `\p{Lu}`) stay as
    /// written, leading characters other than spaces stay, and a trailing mark is dropped with the backslash escaping it.
    static func foldAlternative(_ alt: String) -> String {
        // Each character with whether it belongs to an escape sequence.
        var chars: [(Character, Bool)] = []
        var plain = ""
        func flush() {
            let folded = plain.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            for scalar in folded.unicodeScalars {
                chars.append((CharacterSet.whitespaces.contains(scalar) ? " " : Character(scalar), false))
            }
            plain = ""
        }
        var rest = Substring(alt)
        while let c = rest.first {
            guard c == "\\", rest.dropFirst().first != nil else { plain.append(c); rest.removeFirst(); continue }
            flush()
            var escape = String(rest.prefix(2))
            rest.removeFirst(2)
            // `\p{…}`, `\x{…}` and `\N{…}` run to their closing brace.
            if "pPxN".contains(escape.last!), rest.first == "{", let close = rest.firstIndex(of: "}") {
                escape += rest[...close]
                rest = rest[rest.index(after: close)...]
            }
            chars += escape.map { ($0, true) }
        }
        flush()
        var out: [(Character, Bool)] = []
        for item in chars where !(item.1 == false && item.0 == " " && (out.last.map { $0.1 == false && $0.0 == " " } ?? true)) {
            out.append(item)
        }
        func isMark(_ c: Character) -> Bool { c.unicodeScalars.allSatisfy(edgeMarks.contains) }
        while let last = out.last, isMark(last.0) {
            if !last.1 { out.removeLast(); continue }
            // An escaped mark (`\.`): names lose it at their end, so the pattern does too.
            guard out.count >= 2, out[out.count - 2] == ("\\", true) else { break }
            out.removeLast(2)
        }
        return String(out.map(\.0))
    }

    static func withoutHints(_ name: String) -> String {
        name.replacingOccurrences(of: #"\s*\([^()]*\)\s*$"#, with: "", options: .regularExpression)
    }

    static let matchers = MatcherCache()

    /// Full-name match scores higher than a partial match; nil when the pattern matches no name.
    static func labelScore(pattern: String, names: [String]) -> Double? {
        matchers.matcher(pattern).score(names)
    }

    /// Whether a window title pattern names `w`, by its title or its kind (`AXDialog`). An untitled window (an alert)
    /// is named by a pattern that matches no text at all ("^$"): a name that is empty matches no label, but a window
    /// that is there must not count as gone.
    public static func windowMatches(_ pattern: String, _ w: WindowInfo) -> Bool {
        labelScore(pattern: pattern, names: [w.title, w.subrole ?? "", w.role]) != nil || w.title.isEmpty && matchesNoText(pattern)
    }

    static func matchesNoText(_ pattern: String) -> Bool {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return pattern.isEmpty }
        return re.firstMatch(in: "", range: NSRange(location: 0, length: 0)) != nil
    }

    /// Window kinds a target can name by role. A snapshot lists windows apart from elements, so they are matched there.
    static let windowKinds: Set<String> = ["AXWindow", "AXSheet", "AXDialog"]

    /// The window kind a target names by role (`@AXWindow"Resize"`, `@AXDialog`, `@AXWindow/Dialog`), if any.
    public static func windowKind(_ t: Target) -> String? {
        guard t.ref == nil, t.mark == nil, t.text == nil, t.point == nil, t.identifier == nil, let role = t.role else { return nil }
        guard let first = role.split(separator: "/", maxSplits: 1).first else { return nil }
        let kind = String(first)
        return windowKinds.contains(kind) ? kind : nil
    }

    public static func namesWindowKind(_ t: Target) -> Bool { windowKind(t) != nil }

    /// The listed windows a window-kind target names, the one in front first. A kind alone names only the window in
    /// front (the focused one, or the dialog that blocks the rest): apps keep windows of every kind nobody means (a zoom
    /// readout, a panel). A title is read as `in "…"` reads one.
    public static func windows(for t: Target, in s: Snapshot) -> [WindowInfo] {
        guard let kind = windowKind(t), let role = t.role else { return [] }
        let parts = role.split(separator: "/", maxSplits: 1).map(String.init)
        let bare = { (x: String) in x.hasPrefix("AX") ? String(x.dropFirst(2)) : x }
        let blocking = blockingDialog(s)
        let titled = t.isLiteralIdentity ? nil : t.label.map(matchers.matcher)
        let hits = s.windows.filter { w in
            switch kind {
            case "AXSheet": guard w.role == "AXSheet" || w.subrole == "AXSheet" else { return false }
            case "AXDialog": guard ["AXDialog", "AXSystemDialog"].contains(w.subrole ?? "") || w.role == "AXSheet" || w.ref == blocking else { return false }
            default: break
            }
            if parts.count == 2, w.subrole.map({ bare($0).caseInsensitiveCompare(bare(parts[1])) == .orderedSame }) != true { return false }
            if t.literalItem { return false }
            if t.isLiteralIdentity, let label = t.label {
                return !label.isEmpty && w.title.compare(label, options: [.caseInsensitive]) == .orderedSame
            }
            if let titled, let label = t.label {
                return titled.score([w.title]) != nil || w.title.isEmpty && matchesNoText(label)
            }
            return w.isFocused || w.ref == blocking
        }
        return hits.sorted { a, b in (a.isFocused || a.ref == blocking) && !(b.isFocused || b.ref == blocking) }
    }

    public static func candidates(for target: Target, in snapshot: Snapshot) -> [Candidate] {
        if let scope = target.scope {
            return scopedCandidates(for: target, scope: scope, in: snapshot)
        }
        return baseCandidates(for: target, in: snapshot)
    }

    private static func scopedCandidates(for target: Target, scope: TargetScope, in snapshot: Snapshot) -> [Candidate] {
        var base = target
        base.scope = nil
        switch scope {
        case .inside(let containerTarget):
            var restrictWindow: Set<String>?
            var restrictRefs: Set<String>?
            if let w = try? window(containerTarget, in: snapshot, planning: nil) {
                restrictWindow = [w.ref]
            } else if namesWindowKind(containerTarget) {
                let ws = Set(windows(for: containerTarget, in: snapshot).map(\.ref))
                guard !ws.isEmpty else { return [] }
                restrictWindow = ws
            } else {
                let containerEl: UIElement?
                if let ref = containerTarget.ref, containerTarget.role == nil, containerTarget.label == nil, containerTarget.identifier == nil {
                    containerEl = containerTarget.anchor.flatMap { locate($0, ref: ref, in: snapshot).flatMap { snapshot.element($0) } } ?? snapshot.element(ref)
                } else {
                    containerEl = candidates(for: containerTarget, in: snapshot).first?.element
                }
                guard let containerEl else { return [] }
                let inside = WaitHub.inside(containerEl, snapshot)
                restrictRefs = Set(inside.dropFirst().map(\.ref))
            }
            return baseCandidates(for: base, in: snapshot).filter { c in
                if let restrictWindow, let w = c.element.windowRef, !restrictWindow.contains(w) { return false }
                if let restrictRefs, !restrictRefs.contains(c.element.ref) { return false }
                return true
            }

        case .spatial(let relation, let anchorTarget):
            var anchorFrame: ScreenRect?
            var anchorRef: String?
            if let p = anchorTarget.point {
                anchorFrame = ScreenRect(x: p.x, y: p.y, width: 1, height: 1)
            } else if let w = try? window(anchorTarget, in: snapshot, planning: nil) {
                anchorFrame = w.frame
            } else if let ref = anchorTarget.ref, anchorTarget.role == nil, anchorTarget.label == nil, anchorTarget.identifier == nil {
                let el = anchorTarget.anchor.flatMap { locate($0, ref: ref, in: snapshot).flatMap { snapshot.element($0) } } ?? snapshot.element(ref)
                anchorFrame = el?.frame
                anchorRef = el?.ref
            } else if let el = candidates(for: anchorTarget, in: snapshot).first?.element {
                anchorFrame = el.frame
                anchorRef = el.ref
            }
            guard let anchorFrame else { return [] }
            let raw = base.ref != nil && base.role == nil && base.label == nil && base.identifier == nil
                ? (base.ref.flatMap { snapshot.element($0) }.map { [Candidate(element: $0, score: 5)] } ?? [])
                : baseCandidates(for: base, in: snapshot)
            return spatiallyRanked(raw, relation: relation, anchor: anchorFrame, excludeRef: anchorRef)

        case .ordinal(let n):
            guard n != 0 else { return [] }
            let raw = baseCandidates(for: base, in: snapshot)
            guard let best = raw.first else { return [] }
            let focusedWin = snapshot.windows.first(where: \.isFocused)?.ref
            let pool = (base.label != nil || base.identifier != nil)
                ? raw.filter { best.score - $0.score <= 1.5 }
                : raw
            let ordered = pool.enumerated().sorted { a, b in
                let aFocus = a.element.element.windowRef == focusedWin ? 0 : 1
                let bFocus = b.element.element.windowRef == focusedWin ? 0 : 1
                if aFocus != bFocus { return aFocus < bFocus }
                guard let af = a.element.element.frame, let bf = b.element.element.frame else { return a.offset < b.offset }
                let aRow = Int((af.y / 8.0).rounded(.down)), bRow = Int((bf.y / 8.0).rounded(.down))
                if aRow != bRow { return aRow < bRow }
                if af.x != bf.x { return af.x < bf.x }
                return a.offset < b.offset
            }.map(\.element)
            let idx = n > 0 ? n - 1 : ordered.count + n
            guard ordered.indices.contains(idx) else { return [] }
            return [Candidate(element: ordered[idx].element, score: best.score + 1.0)]

        case .cell(let rowSpec, let colSpec):
            return cellCandidates(base: base, rowSpec: rowSpec, colSpec: colSpec, in: snapshot)
        }
    }

    /// Filters and ranks candidates relative to `anchor` using half-plane geometry and a `d2 / d1 >= 1.5` ratio gate.
    /// When the closest two candidates fail the 1.5x ratio, they are returned tied so `locate` triggers disambiguation.
    static func spatiallyRanked(_ candidates: [Candidate], relation: SpatialRelation, anchor af: ScreenRect, excludeRef: String?) -> [Candidate] {
        let ac = af.center
        var entries: [(cand: Candidate, dist: Double)] = []
        for cand in candidates {
            if let excludeRef, cand.element.ref == excludeRef { continue }
            guard let ef = cand.element.frame else { continue }
            let c = ef.center
            let dx = c.x - ac.x, dy = c.y - ac.y
            let dist: Double?
            switch relation {
            case .rightOf:
                guard dx > 0, abs(dy) <= max(af.height, ef.height) + max(40, dx * 0.75) else { dist = nil; break }
                dist = hypot(max(0, ef.minX - af.maxX) + dx * 0.1, dy * 2.0)
            case .leftOf:
                guard dx < 0, abs(dy) <= max(af.height, ef.height) + max(40, abs(dx) * 0.75) else { dist = nil; break }
                dist = hypot(max(0, af.minX - ef.maxX) + abs(dx) * 0.1, dy * 2.0)
            case .below:
                guard dy > 0, abs(dx) <= max(af.width, ef.width) + max(40, dy * 0.75) else { dist = nil; break }
                dist = hypot(dx * 2.0, max(0, ef.minY - af.maxY) + dy * 0.1)
            case .above:
                guard dy < 0, abs(dx) <= max(af.width, ef.width) + max(40, abs(dy) * 0.75) else { dist = nil; break }
                dist = hypot(dx * 2.0, max(0, af.minY - ef.maxY) + abs(dy) * 0.1)
            case .near:
                let gapX = max(0, max(af.minX - ef.maxX, ef.minX - af.maxX))
                let gapY = max(0, max(af.minY - ef.maxY, ef.minY - af.maxY))
                dist = hypot(gapX, gapY) + 0.05 * hypot(dx, dy)
            }
            if let dist { entries.append((cand, dist)) }
        }
        guard !entries.isEmpty else { return [] }
        entries.sort { a, b in
            if abs(a.dist - b.dist) > 0.5 { return a.dist < b.dist }
            return a.cand.score > b.cand.score
        }
        let topScore = entries[0].cand.score
        if entries.count == 1 {
            return [Candidate(element: entries[0].cand.element, score: topScore + 1.0)]
        }
        let d1 = max(1.0, entries[0].dist)
        let d2 = entries[1].dist
        if d2 / d1 >= 1.5 {
            // Unambiguous spatial winner: gap exceeds `margin` (0.5).
            return entries.enumerated().map { i, e in
                Candidate(element: e.cand.element, score: i == 0 ? topScore + 1.0 : topScore)
            }
        }
        // Ratio < 1.5: leave close candidates tied so `locate` asks visual choice or reports `.ambiguous`.
        return entries.map { e in
            let tied = e.dist / d1 < 1.5
            return Candidate(element: e.cand.element, score: tied ? topScore : topScore - 1.0)
        }
    }

    /// Spreadsheet letters ("A".."ZZ") to 1-based column index.
    private static func spreadsheetColumn(_ raw: String) -> Int? {
        let s = raw.trimmingCharacters(in: .whitespaces).uppercased()
        guard (1...2).contains(s.count), s.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) else { return nil }
        var n = 0
        for u in s.unicodeScalars { n = n * 26 + Int(u.value - 64) }
        return n
    }

    private static func cellCandidates(base: Target, rowSpec: String?, colSpec: String?, in snapshot: Snapshot) -> [Candidate] {
        let tables: [UIElement]
        if let ref = base.ref, base.role == nil, base.label == nil, base.identifier == nil {
            let el = base.anchor.flatMap { locate($0, ref: ref, in: snapshot).flatMap { snapshot.element($0) } } ?? snapshot.element(ref)
            tables = el.map { [$0] } ?? []
        } else if base.role != nil || base.label != nil || base.identifier != nil {
            tables = baseCandidates(for: base, in: snapshot).map(\.element)
        } else {
            let focusedWin = snapshot.windows.first(where: \.isFocused)?.ref
            tables = snapshot.elements.filter { ["AXTable", "AXOutline", "AXGrid"].contains($0.role) }
                .sorted { ($0.windowRef == focusedWin ? 0 : 1) < ($1.windowRef == focusedWin ? 0 : 1) }
        }
        guard !tables.isEmpty else { return [] }
        for table in tables {
            let inside = WaitHub.inside(table, snapshot)
            let rawCells = inside.filter { $0.role == "AXCell" || ($0.row != nil && $0.column != nil) }
            guard !rawCells.isEmpty else { continue }

            // Derive (row, col) coordinates either from native AX row/column attributes or visual grid clustering.
            let hasNativeCoords = rawCells.contains { $0.row != nil && $0.column != nil }
            struct IndexedCell { let el: UIElement; let r: Int; let c: Int }
            let cells: [IndexedCell]
            if hasNativeCoords {
                cells = rawCells.compactMap { el in
                    guard let r = el.row, let c = el.column else { return nil }
                    return IndexedCell(el: el, r: r, c: c)
                }
            } else {
                let framed = rawCells.filter { $0.frame != nil }
                guard !framed.isEmpty else { continue }
                var yBands: [Double] = []
                for y in framed.map({ $0.frame!.center.y }).sorted() {
                    if let last = yBands.last, abs(y - last) <= 6 { continue }
                    yBands.append(y)
                }
                var xBands: [Double] = []
                for x in framed.map({ $0.frame!.center.x }).sorted() {
                    if let last = xBands.last, abs(x - last) <= 10 { continue }
                    xBands.append(x)
                }
                cells = framed.compactMap { el in
                    guard let f = el.frame else { return nil }
                    guard let r = yBands.indices.min(by: { abs(yBands[$0] - f.center.y) < abs(yBands[$1] - f.center.y) }),
                          let c = xBands.indices.min(by: { abs(xBands[$0] - f.center.x) < abs(xBands[$1] - f.center.x) }) else { return nil }
                    return IndexedCell(el: el, r: r, c: c)
                }
            }
            guard !cells.isEmpty else { continue }
            let minRow = cells.map(\.r).min() ?? 0
            let minCol = cells.map(\.c).min() ?? 0

            func cellTexts(_ el: UIElement) -> [String] {
                let kids = WaitHub.inside(el, snapshot)
                return kids.flatMap { $0.names + ($0.value.map { [$0] } ?? []) }.filter { !$0.isEmpty }
            }

            // Resolve column index: header match first, then 1-based integer, then A..ZZ letters.
            var wantedCols: Set<Int>?
            if let colSpec, !colSpec.isEmpty {
                let matcher = matchers.matcher(colSpec)
                var headerCols = Set<Int>()
                let headerElements = inside.filter { ["AXColumnHeader", "AXColumn", "AXButton"].contains($0.role) }
                for h in headerElements where matcher.score(cellTexts(h)) != nil {
                    if let c = h.column { headerCols.insert(c) }
                    else if let hf = h.frame {
                        for cell in cells where cell.el.frame.map({ abs($0.center.x - hf.center.x) <= max($0.width, hf.width) * 0.5 }) == true {
                            headerCols.insert(cell.c)
                        }
                    }
                }
                for cell in cells where cell.r == minRow && matcher.score(cellTexts(cell.el)) != nil {
                    headerCols.insert(cell.c)
                }
                if !headerCols.isEmpty {
                    wantedCols = headerCols
                } else if let n = Int(colSpec.trimmingCharacters(in: .whitespaces)), n >= 1 {
                    wantedCols = [minCol + n - 1]
                } else if let n = spreadsheetColumn(colSpec) {
                    wantedCols = [minCol + n - 1]
                } else {
                    continue
                }
            }

            // Resolve row index: 1-based integer first, else row header/first-column text match.
            var wantedRows: Set<Int>?
            if let rowSpec, !rowSpec.isEmpty {
                if let n = Int(rowSpec.trimmingCharacters(in: .whitespaces)), n >= 1 {
                    wantedRows = [minRow + n - 1]
                } else {
                    let matcher = matchers.matcher(rowSpec)
                    var matchedRows = Set<Int>()
                    for cell in cells where cell.c == minCol && matcher.score(cellTexts(cell.el)) != nil {
                        matchedRows.insert(cell.r)
                    }
                    if matchedRows.isEmpty {
                        for cell in cells where matcher.score(cellTexts(cell.el)) != nil {
                            matchedRows.insert(cell.r)
                        }
                    }
                    guard !matchedRows.isEmpty else { continue }
                    wantedRows = matchedRows
                }
            }

            let hits = cells.filter { cell in
                (wantedRows?.contains(cell.r) ?? true) && (wantedCols?.contains(cell.c) ?? true)
            }.sorted { ($0.r, $0.c) < ($1.r, $1.c) }
            if !hits.isEmpty {
                return hits.map { Candidate(element: $0.el, score: 6.0) }
            }
        }
        return []
    }

    private static func baseCandidates(for target: Target, in snapshot: Snapshot, includeBlocked: Bool = false) -> [Candidate] {
        // One compiled pattern per target, whatever the number of elements.
        let labelled = target.isLiteralIdentity ? nil : target.label.map(matchers.matcher)
        let windowRefs: Set<String>? = target.window.map(matchers.matcher).map { title in
            let matched = snapshot.windows.filter { title.score([$0.title]) != nil || $0.title.isEmpty && Self.matchesNoText(target.window ?? "") }
            // A window showing the title as written stands for it; one matching only the regex reading does not.
            let shown = matched.filter { title.matchesText([$0.title]) }
            return Set((shown.isEmpty ? matched : shown).map(\.ref))
        }
        let focusedWindow = snapshot.windows.first(where: \.isFocused)?.ref
        // A text field inside a list row or cell shows the item's name as its value (Finder's list view).
        let roleOf = Dictionary(snapshot.elements.map { ($0.ref, $0.role) }, uniquingKeysWith: { a, _ in a })
        func isListItemFast(_ el: UIElement) -> Bool {
            Self.isListItemRole(el.role, parentRole: el.parentRef.flatMap { roleOf[$0] })
        }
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
            if !includeBlocked {
                if let dialog, let w = el.windowRef, w != dialog,
                   !insideSheetShownAs(dialog, el, in: snapshot), !isSheetShownAs(dialog, el, in: snapshot) { continue }
                if blocked.contains(el.ref) { continue }
            }
            var score = 0.0
            var fullName = false
            if let id = target.identifier {
                // Without a label the identifier is the identity, also beside a role: another control is never it.
                if el.identifier == id { score += 5 } else if target.label == nil { continue }
            }
            if target.isLiteralIdentity, let wantedLabel = target.label {
                guard !wantedLabel.isEmpty else { continue }
                if target.literalItem {
                    // For list-item / filename-derived targets, only the live non-grid, non-editing list item's own
                    // `value` matches — never auxiliary names such as `identifier`, `nearbyLabel`, `rowLabel`, or `help` (R19-05).
                    guard !Self.isGridCell(el), isListItemFast(el),
                          !(el.role.caseInsensitiveCompare("AXTextField") == .orderedSame && el.focused),
                          let val = el.value, !val.isEmpty,
                          val.compare(wantedLabel, options: [.caseInsensitive]) == .orderedSame else {
                        continue
                    }
                } else {
                    let names = el.names + (el.value.map { [$0] } ?? []).filter { _ in itemName(el) }
                    guard names.contains(where: { $0.compare(wantedLabel, options: [.caseInsensitive]) == .orderedSame }) else {
                        continue
                    }
                }
                score += 4 + LabelMatcher.literalBonus
                fullName = true
            } else if let labelled {
                let names = el.names + (el.value.map { [$0] } ?? []).filter { _ in itemName(el) }
                if let s = labelled.score(names) {
                    score += s
                    // A shortcut hint ("Bold (⌘B)") is not part of the name.
                    fullName = s >= 4 || (labelled.score(names.map(withoutHints)) ?? 0) >= 4
                } else if let words = el.identifier.flatMap(identifierWords), labelled.score([words]) != nil,
                          target.role.map({ ($0.split(separator: "/").first.map { roleScore(wanted: String($0), actual: el.role) > 0 }) ?? false }) ?? true {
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
                guard let baseRole = parts.first else { continue }
                let r = roleScore(wanted: baseRole, actual: el.role)
                if target.label == nil && target.identifier == nil && r < 2 { continue }
                if target.isLiteralIdentity, r < 2 { continue }
                // A window is matched among the windows: no other control is one (a button "Open" is no open panel), and
                // an element that is its window itself would count it twice.
                if windowKinds.contains(baseRole) {
                    if r < 0 { continue }
                    if let w = el.windowRef.flatMap({ snapshot.window($0) }), ObservationRenderer.isWindowItself(el, w) { continue }
                }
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
            if el.enabled { score += 0.6 }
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

    /// True when an AX identifier looks developer-authored rather than framework-generated (`_NS:8`, UUID, pure digits,
    /// long hex hash, React `:r1:`).
    public static func isStableIdentifier(_ id: String) -> Bool {
        let t = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if t.range(of: #"^_NS:\d+$"#, options: .regularExpression) != nil { return false }
        if t.range(of: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#, options: .regularExpression) != nil { return false }
        if t.range(of: #"^\d+$"#, options: .regularExpression) != nil { return false }
        if t.range(of: #"^(?:0x)?[0-9a-fA-F]{8,}$"#, options: .regularExpression) != nil, t.contains(where: \.isNumber) { return false }
        if t.range(of: #"^:[rR][0-9a-zA-Z]+:$"#, options: .regularExpression) != nil { return false }
        return true
    }

    /// The words of a developer identifier ("saveAsNameTextField" → "save as name text field", "OKButton" → "ok button",
    /// "export_pdf_button" → "export pdf button"); nil for generated ones (`_NS:8`, UUIDs) or single words ("where").
    static func identifierWords(_ id: String) -> String? {
        guard id.count >= 4, isStableIdentifier(id) else { return nil }
        let separators: Set<Character> = ["_", ":", ".", "-"]
        guard id.allSatisfy({ $0.isASCII && ($0.isLetter || separators.contains($0)) }) else { return nil }
        let split = SafetyGate.words(id).lowercased().split(separator: " ").map(String.init).filter { !$0.isEmpty }
        return split.count >= 2 ? split.joined(separator: " ") : nil
    }

    // MARK: Fingerprints

    private static func ancestorTags(of el: UIElement, in s: Snapshot, limit: Int = 4,
                                     byRef: [String: UIElement]? = nil) -> [AncestorTag] {
        var out: [AncestorTag] = []
        var seen: Set<String> = [el.ref]
        var ref = el.parentRef
        while let r = ref, out.count < limit, seen.insert(r).inserted,
              let p = byRef?[r] ?? (byRef == nil ? s.element(r) : nil) {
            let stableId = p.identifier.flatMap { isStableIdentifier($0) ? $0 : nil }
            out.append(AncestorTag(role: p.role, label: p.label, identifier: stableId))
            ref = p.parentRef
        }
        return out
    }

    private static func enclosingTableAnchor(of el: UIElement, in s: Snapshot,
                                             byRef: [String: UIElement]? = nil) -> String? {
        var seen: Set<String> = [el.ref]
        var ref = el.parentRef
        while let r = ref, seen.insert(r).inserted,
              let p = byRef?[r] ?? (byRef == nil ? s.element(r) : nil) {
            if ["AXTable", "AXOutline", "AXGrid"].contains(p.role) {
                return p.identifier.flatMap { isStableIdentifier($0) ? $0 : nil } ?? p.label
            }
            ref = p.parentRef
        }
        return nil
    }

    public static func fingerprint(of el: UIElement, in s: Snapshot) -> Fingerprint {
        let window = el.windowRef.flatMap { s.window($0) }
        var rel: ScreenRect?
        var norm: ScreenRect?
        if let f = el.frame, let wf = window?.frame {
            rel = ScreenRect(x: f.x - wf.x, y: f.y - wf.y, width: f.width, height: f.height)
            if wf.width > 1, wf.height > 1 {
                norm = ScreenRect(x: (f.x - wf.x) / wf.width, y: (f.y - wf.y) / wf.height,
                                  width: f.width / wf.width, height: f.height / wf.height)
            }
        }
        let cell = isGridCell(el)
        let item = !cell && isListItem(el, in: s) ? el.value.flatMap { $0.isEmpty ? nil : $0 } : nil
        let ancestors = ancestorTags(of: el, in: s)
        return Fingerprint(role: el.role, names: el.names, identifier: el.identifier, windowTitle: window?.title,
                           relativeFrame: rel, item: item, row: cell ? el.row : nil, column: cell ? el.column : nil,
                           subrole: el.subrole, ancestorPath: ancestors.isEmpty ? nil : ancestors,
                           normalizedFrame: norm, tableAnchor: cell ? enclosingTableAnchor(of: el, in: s) : nil)
    }

    /// A cell that shows its own text, or nothing at all: a spreadsheet's, whose place in the table is what it is. Its
    /// one child, if any, is the editor open on it. A cell whose text lies in elements inside it (a file in a list) is
    /// named by that text.
    public static func isGridCell(_ el: UIElement) -> Bool {
        el.role.caseInsensitiveCompare("AXCell") == .orderedSame && el.row != nil && el.column != nil
            && (el.childCount == 0 || el.childCount == 1 && [el.value, el.title].contains { !($0 ?? "").isEmpty })
    }

    /// A row, a cell, or a text field inside one: what it shows is an item's name (Finder and file panels).
    private static let listItemContainerRolesLower: Set<String> = ["axrow", "axcell", "axoutlinerow"]
    private static let listItemCapableRolesLower: Set<String> = ["axrow", "axcell", "axoutlinerow", "axtextfield"]

    /// Shared case-insensitive classifier for roles that can represent list items (consistent with `roleScore` — R21-02).
    static func isListItemCapableRole(_ role: String) -> Bool {
        listItemCapableRolesLower.contains(role.lowercased())
    }

    static func isListItemRole(_ role: String, parentRole: @autoclosure () -> String?) -> Bool {
        let lower = role.lowercased()
        if listItemContainerRolesLower.contains(lower) { return true }
        guard lower == "axtextfield", let parent = parentRole()?.lowercased() else { return false }
        return parent == "axcell" || parent == "axrow"
    }

    static func isListItem(_ el: UIElement, in s: Snapshot) -> Bool {
        isListItemRole(el.role, parentRole: el.parentRef.flatMap { s.element($0)?.role })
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
    /// preview inside a group of the same size) count as one area, as they do for a point.
    public static func locate(_ anchor: Target.Anchor, ref: String?, in s: Snapshot, sameFrameIsSame: Bool = false) -> String? {
        switch anchor {
        case .window(let id, let title, let frame):
            if let id, let w = s.windows.first(where: { $0.windowId == id }) { return w.ref }
            return s.windows.first { $0.title == title && $0.frame == frame }?.ref
        case .element(let fp):
            let ranked = scored(fp, in: s, allowRenamedWithStableId: ref == nil)
            guard let best = ranked.first else { return samePlace(fp, ref: ref, in: s) }
            let tied = ranked.dropFirst().filter { best.1 - $0.1 < 0.25 }
            if tied.isEmpty { return best.0.ref }
            if sameFrameIsSame, best.0.frame != nil, tied.allSatisfy({ $0.0.frame == best.0.frame }) { return best.0.ref }
            if let ref, best.0.ref == ref || tied.contains(where: { $0.0.ref == ref }) { return ref }
            return nil
        case .visualMark(let mark):
            return mark.ref
        }
    }

    /// Whether two elements that carry one ref in two snapshots are one element by what they say of themselves: the
    /// same role and identifier and a name in common; for a list item the name it shows, for a spreadsheet cell its
    /// place in the table. An element that states no name is not told apart this way.
    static func sameThing(_ was: UIElement, _ el: UIElement, then: Snapshot, now: Snapshot) -> Bool {
        guard was.role == el.role, (was.identifier ?? "") == (el.identifier ?? "") else { return false }
        if isLastingCollection(el, in: now) { return true }
        if isGridCell(was) || isGridCell(el) { return isGridCell(was) && isGridCell(el) && was.row == el.row && was.column == el.column }
        if isListItem(was, in: then) || isListItem(el, in: now) {
            let name = fold(was.value ?? "")
            return !name.isEmpty && name == fold(el.value ?? "")
        }
        let names = Set(was.names.map(fold).filter { !$0.isEmpty })
        return !names.isEmpty && !names.isDisjoint(with: el.names.map(fold))
    }

    static let collections: Set<String> = ["AXTable", "AXOutline", "AXList", "AXGrid", "AXBrowser"]

    /// A table, outline or list that is not itself part of a row: under one ref it is one collection for as long as it
    /// exists. Apps reuse the views of rows and cells for other content, not the collection that holds them, while its
    /// name may count what it holds ("Table 1, 22 rows, 7 columns") and its size follows.
    static func isLastingCollection(_ el: UIElement, in s: Snapshot) -> Bool {
        guard collections.contains(el.role) else { return false }
        var parent = el.parentRef.flatMap { s.element($0) }
        for _ in 0..<40 {
            guard let p = parent else { return true }
            if ["AXRow", "AXCell", "AXOutlineRow"].contains(p.role) { return false }
            parent = p.parentRef.flatMap { s.element($0) }
        }
        return false
    }

    /// The element still carrying `ref` when it is the fingerprinted one renamed in place (a Play button now saying
    /// Pause): the same role at the same place in its window. A text grows or shrinks from the edge it is aligned to
    /// (a calculator's readout widens to the left): it keeps its row and that edge.
    static func samePlace(_ fp: Fingerprint, ref: String?, in s: Snapshot) -> String? {
        guard let ref, let el = s.element(ref), el.role == fp.role, let rel = fp.relativeFrame, let f = el.frame,
              let wf = el.windowRef.flatMap({ s.window($0) })?.frame else { return nil }
        if isLastingCollection(el, in: s), (el.identifier ?? "") == (fp.identifier ?? "") { return ref }
        let x: Double = f.x - wf.x, y: Double = f.y - wf.y
        let dx: Double = abs(x - rel.x), dy: Double = abs(y - rel.y)
        let dw: Double = abs(f.width - rel.width), dh: Double = abs(f.height - rel.height)
        if dx + dy + dw + dh <= 4 { return ref }
        return el.role == "AXStaticText" && keepsRowAndEdge(f, relativeTo: wf, rel) ? ref : nil
    }

    /// A text that grew or shrank from the edge it is aligned to: the same row and height, and the same left or right edge.
    static func keepsRowAndEdge(_ f: ScreenRect, relativeTo wf: ScreenRect, _ rel: ScreenRect) -> Bool {
        let x: Double = f.x - wf.x, y: Double = f.y - wf.y
        guard abs(y - rel.y) <= 2, abs(f.height - rel.height) <= 2 else { return false }
        let right: Double = abs((x + f.width) - (rel.x + rel.width))
        return abs(x - rel.x) <= 2 || right <= 2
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
        let ranked = scored(fp, in: s, allowRenamedWithStableId: true)
        // Two equally good matches are no identity: neither is the recorded element.
        if ranked.count > 1, ranked[0].1 - ranked[1].1 < 0.25 { return nil }
        return ranked.first?.0
    }

    /// Every element that may be the fingerprinted one, best first.
    static func scored(_ fp: Fingerprint, in s: Snapshot, allowRenamedWithStableId: Bool = false) -> [(UIElement, Double)] {
        var out: [(UIElement, Double)] = []
        // Identical windows (several documents) carry identical elements: the focused one is the one being worked on.
        let focused = s.windows.first(where: \.isFocused)?.ref
        let hasStableFpId = fp.identifier.map { isStableIdentifier($0) } ?? false
        let needsIndex = fp.role.caseInsensitiveCompare("AXTextField") == .orderedSame
            || (fp.ancestorPath?.isEmpty == false)
            || (fp.row != nil && fp.column != nil && fp.tableAnchor != nil)
        let byRef: [String: UIElement]? = needsIndex
            ? Dictionary(s.elements.map { ($0.ref, $0) }, uniquingKeysWith: { a, _ in a })
            : nil
        for el in s.elements where el.role == fp.role {
            let cell = fp.row != nil && fp.column != nil
            if cell {
                // What a cell shows changes as it is edited; the cell at the recorded place is the recorded one.
                guard isGridCell(el), el.row == fp.row, el.column == fp.column else { continue }
            } else if isListItemRole(el.role, parentRole: el.parentRef.flatMap { byRef?[$0]?.role }) {
                // A list item is the one showing the recorded name; one recorded without it (older skills) is no identity.
                guard let item = fp.item, fold(el.value ?? "") == fold(item) else { continue }
            }
            var score = el.windowRef != nil && el.windowRef == focused ? 0.5 : 0
            // A window like the recorded one ("Untitled 7" then, "Untitled 8" now) beats a differently named focused
            // window: a new document can open behind the one that keeps focus.
            if let want = fp.windowTitle.map(titleStem), !want.isEmpty,
               let title = el.windowRef.flatMap({ s.window($0)?.title }), titleStem(title) == want { score += 1 }
            if let wantSub = fp.subrole, let gotSub = el.subrole {
                score += wantSub == gotSub ? 0.6 : -0.6
            }
            var matchedStableId = false
            if let id = fp.identifier, !id.isEmpty {
                if hasStableFpId {
                    if el.identifier == id { score += 4; matchedStableId = true } else { continue }
                } else if el.identifier == id {
                    // Ephemeral IDs (e.g. `_NS:8`) break ties when unchanged but never reject a rebuilt control.
                    score += 0.8
                }
            }
            let names = Set(el.names.map(fold))
            let wanted = cell ? [] : Set(fp.names.map(fold))
            if !wanted.isEmpty {
                let overlap = names.intersection(wanted).count
                if overlap == 0 {
                    // Cold skill replay may re-anchor a renamed control ONLY when a developer-authored stable ID matches.
                    guard allowRenamedWithStableId && matchedStableId else { continue }
                } else {
                    score += Double(overlap)
                }
            }
            if let wantAnc = fp.ancestorPath, !wantAnc.isEmpty {
                let gotAnc = ancestorTags(of: el, in: s, limit: wantAnc.count, byRef: byRef)
                var ancBonus = 0.0
                for (a, b) in zip(wantAnc, gotAnc) where a.role == b.role {
                    ancBonus += 0.25
                    if let aid = a.identifier, aid == b.identifier { ancBonus += 0.4 }
                    else if let al = a.label, let bl = b.label, fold(al) == fold(bl) { ancBonus += 0.35 }
                }
                score += min(1.5, ancBonus)
            }
            if cell, let wantTable = fp.tableAnchor, let gotTable = enclosingTableAnchor(of: el, in: s, byRef: byRef) {
                score += fold(wantTable) == fold(gotTable) ? 1.0 : -1.0
            }
            if let rel = fp.relativeFrame, let f = el.frame, let wf = el.windowRef.flatMap({ s.window($0) })?.frame {
                let dx = abs((f.x - wf.x) - rel.x), dy = abs((f.y - wf.y) - rel.y)
                var dist = dx + dy
                if let nf = fp.normalizedFrame, wf.width > 1, wf.height > 1 {
                    let ndx = abs((f.x - wf.x) / wf.width - nf.x) * wf.width
                    let ndy = abs((f.y - wf.y) / wf.height - nf.y) * wf.height
                    dist = min(dist, ndx + ndy)
                }
                score += 2.0 / (1.0 + dist / 40.0)
                if el.role == "AXStaticText", Self.keepsRowAndEdge(f, relativeTo: wf, rel) { score += 1.5 }
                // Unnamed, un-identified non-cells cannot hijack an unrelated element across the window.
                if dist > 400, !cell, wanted.isEmpty, !matchedStableId, fp.item == nil { continue }
            }
            out.append((el, score))
        }
        return out.enumerated().sorted { $0.element.1 != $1.element.1 ? $0.element.1 > $1.element.1 : $0.offset < $1.offset }.map(\.element)
    }
}
