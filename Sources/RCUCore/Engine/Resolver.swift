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

    public init(handle: ElementHandle?, element: UIElement?, frame: ScreenRect?, point: ScreenPoint, via: String,
                containerFrame: ScreenRect? = nil, containerWindow: String? = nil) {
        self.handle = handle
        self.element = element
        self.frame = frame
        self.point = point
        self.via = via
        self.containerFrame = containerFrame
        self.containerWindow = containerWindow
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

    /// The one candidate of exactly the role asked for, when the others are only relatives of it: a row named like one of
    /// its cells is not what `@AXCell"…"` names.
    static func onlyOfRole(_ wanted: String?, among options: [UIElement]) -> UIElement? {
        guard let role = wanted?.split(separator: "/").first.map(String.init) else { return nil }
        let exact = options.filter { $0.role.caseInsensitiveCompare(role) == .orderedSame }
        return exact.count == 1 && exact.count < options.count ? exact[0] : nil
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
                        app: AppRef, container: Bool = false) async throws -> (ResolvedTarget, [ModelUsage]) {
        if let p = target.point {
            return (ResolvedTarget(handle: nil, element: nil, frame: nil, point: p, via: "point"), [])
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
            let (found, usage) = try await locate(base, in: snapshot, planning: planning, fingerprint: fingerprint, app: app, container: true)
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
        if let ref = target.ref {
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
                let options = [best.element] + close.map(\.element)
                if let only = Self.onlyOfRole(target.role, among: options) {
                    return (Self.resolved(only, snapshot, via: "match"), [])
                }
                let frames = options.compactMap(\.frame)
                var usage: [ModelUsage] = []
                var unavailable = ""
                if frames.count == options.count {
                    let choice = try await chosen(target.description, among: frames, app: app, usage: &usage)
                    if let index = choice.index { return (Self.resolved(options[index], snapshot, via: "judge"), usage) }
                    unavailable = choice.note
                }
                throw ResolveError.ambiguous(target.description + ": " + options.map { Self.summary($0, in: snapshot) }.joined(separator: ", ")
                                             + "; name one by its ref" + unavailable)
            }
            if target.mark == nil && target.text == nil, let label = target.label {
                // Fractions of a caption's box are no point in the element it names: only `text"…"` and `mark"…"`
                // make a container of something drawn.
                if container { throw ResolveError.notFound("\(target.description) (no container with a frame)") }
                if let hit = try await ocrHit(label, target: target, snapshot: snapshot, app: app) { return hit }
                throw ResolveError.notFound(target.description)
            }
        }
        if let text = target.text {
            if let hit = try await ocrHit(text, target: target, snapshot: snapshot, app: app) { return hit }
            throw ResolveError.notFound(target.description + " (no element shows it and text recognition did not read it in the focused window; "
                                        + "mark\"…\" finds it by its look)")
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
        throw ResolveError.notFound(target.description)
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
        guard let ref = target.ref, target.relative == nil, target.role == nil, target.label == nil, target.identifier == nil else { return nil }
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
        guard let region = snapshot.windows.first(where: \.isFocused)?.frame ?? snapshot.windows.first?.frame else { return nil }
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
        guard let first = hits.min(by: { ($0.rank, $0.box.text.count) < ($1.rank, $1.box.text.count) }) else { return nil }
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
        return (ResolvedTarget(handle: nil, element: nil, frame: frame, point: frame.center, via: "ocr"), usage)
    }

    static func resolved(_ el: UIElement, _ s: Snapshot, via: String) -> ResolvedTarget {
        let frame = el.frame
        // An element can report a frame wider than the window it is shown in (popup list items): click the visible part.
        var point = frame?.center ?? ScreenPoint(x: 0, y: 0)
        var outside = false
        if let f = frame, !f.isEmpty, let w = el.windowRef.flatMap({ s.window($0) })?.frame {
            if let visible = f.intersection(w) { point = visible.center } else { outside = true }
        }
        var r = ResolvedTarget(handle: ElementHandle(snapshotId: s.id, ref: el.ref), element: el, frame: frame, point: point, via: via)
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
        let kind = String(role.split(separator: "/", maxSplits: 1)[0])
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
        let titled = t.label.map(matchers.matcher)
        let hits = s.windows.filter { w in
            switch kind {
            case "AXSheet": guard w.role == "AXSheet" || w.subrole == "AXSheet" else { return false }
            case "AXDialog": guard ["AXDialog", "AXSystemDialog"].contains(w.subrole ?? "") || w.role == "AXSheet" || w.ref == blocking else { return false }
            default: break
            }
            if parts.count == 2, w.subrole.map({ bare($0).caseInsensitiveCompare(bare(parts[1])) == .orderedSame }) != true { return false }
            if let titled, let label = t.label {
                return titled.score([w.title]) != nil || w.title.isEmpty && matchesNoText(label)
            }
            return w.isFocused || w.ref == blocking
        }
        return hits.sorted { a, b in (a.isFocused || a.ref == blocking) && !(b.isFocused || b.ref == blocking) }
    }

    public static func candidates(for target: Target, in snapshot: Snapshot) -> [Candidate] {
        // One compiled pattern per target, whatever the number of elements.
        let labelled = target.label.map(matchers.matcher)
        let windowRefs: Set<String>? = target.window.map(matchers.matcher).map { title in
            let matched = snapshot.windows.filter { title.score([$0.title]) != nil || $0.title.isEmpty && Self.matchesNoText(target.window ?? "") }
            // A window showing the title as written stands for it; one matching only the regex reading does not.
            let shown = matched.filter { title.matchesText([$0.title]) }
            return Set((shown.isEmpty ? matched : shown).map(\.ref))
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
            if let dialog, let w = el.windowRef, w != dialog, !isSheetShownAs(dialog, el, in: snapshot) { continue }
            if blocked.contains(el.ref) { continue }
            var score = 0.0
            var fullName = false
            if let id = target.identifier {
                // Without a label the identifier is the identity, also beside a role: another control is never it.
                if el.identifier == id { score += 5 } else if target.label == nil { continue }
            }
            if let labelled {
                let names = el.names + (el.value.map { [$0] } ?? []).filter { _ in itemName(el) }
                if let s = labelled.score(names) {
                    score += s
                    // A shortcut hint ("Bold (⌘B)") is not part of the name.
                    fullName = s >= 4 || (labelled.score(names.map(withoutHints)) ?? 0) >= 4
                } else if let words = el.identifier.flatMap(identifierWords), labelled.score([words]) != nil,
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
                // A window is matched among the windows: no other control is one (a button "Open" is no open panel), and
                // an element that is its window itself would count it twice.
                if windowKinds.contains(parts[0]) {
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
        let cell = isGridCell(el)
        let item = !cell && isListItem(el, in: s) ? el.value.flatMap { $0.isEmpty ? nil : $0 } : nil
        return Fingerprint(role: el.role, names: el.names, identifier: el.identifier, windowTitle: window?.title, relativeFrame: rel, item: item,
                           row: cell ? el.row : nil, column: cell ? el.column : nil)
    }

    /// A cell that shows its own text, or nothing at all: a spreadsheet's, whose place in the table is what it is. Its
    /// one child, if any, is the editor open on it. A cell whose text lies in elements inside it (a file in a list) is
    /// named by that text.
    public static func isGridCell(_ el: UIElement) -> Bool {
        el.role == "AXCell" && el.row != nil && el.column != nil
            && (el.childCount == 0 || el.childCount == 1 && [el.value, el.title].contains { !($0 ?? "").isEmpty })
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
    /// preview inside a group of the same size) count as one area, as they do for a point.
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
            let cell = fp.row != nil && fp.column != nil
            if cell {
                // What a cell shows changes as it is edited; the cell at the recorded place is the recorded one.
                guard isGridCell(el), el.row == fp.row, el.column == fp.column else { continue }
            } else if isListItem(el, in: s) {
                // A list item is the one showing the recorded name; one recorded without it (older skills) is no identity.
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
            let wanted = cell ? [] : Set(fp.names.map(fold))
            if !wanted.isEmpty {
                let overlap = names.intersection(wanted).count
                if overlap == 0 { continue }
                score += Double(overlap)
            }
            if let rel = fp.relativeFrame, let f = el.frame, let wf = el.windowRef.flatMap({ s.window($0) })?.frame {
                let dx = abs((f.x - wf.x) - rel.x), dy = abs((f.y - wf.y) - rel.y)
                score += max(0, 2 - (dx + dy) / 40)
                if el.role == "AXStaticText", Self.keepsRowAndEdge(f, relativeTo: wf, rel) { score += 1.5 }
                // A scrolled table moves its cells; cells of two tables at one place are told apart by distance.
                if dx + dy > 400, !cell { continue }
            }
            out.append((el, score))
        }
        return out.enumerated().sorted { $0.element.1 != $1.element.1 ? $0.element.1 > $1.element.1 : $0.offset < $1.offset }.map(\.element)
    }
}
