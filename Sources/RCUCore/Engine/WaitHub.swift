import Foundation

/// Evaluates conditions and waits for them event-first: accessibility notifications wake the waiter immediately; a slow
/// poll is only a fallback for changes that emit no notification. There are no fixed sleeps.
public final class WaitHub: @unchecked Sendable {
    public struct Outcome: Sendable {
        public var satisfied: Bool
        public var ms: Double
        public var usage: [ModelUsage]
        public var detail: String?
    }

    let desktop: DesktopIO
    let resolver: Resolver
    let checker: ScreenChecker?
    /// Applied to every snapshot taken here (the engine restores text that only OCR could read).
    var decorate: (@Sendable (inout Snapshot) -> Void)?
    private let lock = NSLock()
    private var eventCounts: [Int32: Int] = [:]
    private var listeners: [Int32: Task<Void, Never>] = [:]

    public init(desktop: DesktopIO, resolver: Resolver, checker: ScreenChecker?) {
        self.desktop = desktop
        self.resolver = resolver
        self.checker = checker
    }

    deinit { for t in listeners.values { t.cancel() } }

    /// Starts counting accessibility notifications for the app (idempotent).
    public func listen(_ app: AppRef) async {
        let needs = lock.withLock { listeners[app.pid] == nil }
        guard needs else { return }
        let stream = await desktop.events(for: app)
        let task = Task { [weak self] in
            for await _ in stream { self?.lock.withLock { self?.eventCounts[app.pid, default: 0] += 1 } }
        }
        lock.withLock { listeners[app.pid] = task }
    }

    func events(_ app: AppRef) -> Int { lock.withLock { eventCounts[app.pid] ?? 0 } }

    /// Input barrier: waits until the app has reacted to queued keyboard/mouse input and then stopped emitting
    /// notifications for `quietMs`, so an accessibility action cannot overtake events still queued in the app. With
    /// `since` (the notification count before the input), it first waits up to `firstEventMs` for any reaction; input
    /// that changes nothing observable costs that bound once.
    public func quiet(_ app: AppRef, since mark: Int? = nil, quietMs: Double = 30, minMs: Double = 15,
                      firstEventMs: Double = 200, maxMs: Double = 400) async -> Double {
        let start = DispatchTime.now()
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        var last = events(app)
        var lastChange = 0.0
        var reacted = mark.map { last > $0 } ?? true
        while elapsed() < maxMs {
            await Self.tick()
            if Self.stopped { break }
            let now = events(app)
            if now != last {
                last = now
                lastChange = elapsed()
                reacted = true
            }
            if !reacted {
                if elapsed() >= firstEventMs { break }
                continue
            }
            if elapsed() >= minMs && elapsed() - lastChange >= quietMs { break }
        }
        return elapsed()
    }

    /// The 5 ms event-check tick of every wait loop (the only pause here; waits end on events, not on time).
    static func tick() async { try? await Task.sleep(nanoseconds: 5_000_000) }

    /// The waiting operation was cancelled or ran out of time: a wait ends instead of running to its timeout.
    static var stopped: Bool { Task.isCancelled || OperationContext.current?.signal.isRevoked == true }

    /// Waits up to `timeoutMs` for any notification from the app after `mark`; true when one arrived.
    public func reaction(_ app: AppRef, since mark: Int, timeoutMs: Double) async -> Bool {
        let start = DispatchTime.now()
        while Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 < timeoutMs {
            if events(app) > mark { return true }
            await Self.tick()
            if Self.stopped { break }
        }
        return events(app) > mark
    }

    static func needsElements(_ c: Condition) -> Bool {
        switch c {
        case .windowAppears, .windowGone, .frontmost, .fileExists, .fileContains, .check, .regionChanged: return false
        case .all(let cs): return cs.contains(where: needsElements)
        default: return true
        }
    }

    /// One evaluation of a deterministic condition against the current UI.
    public func evaluate(_ c: Condition, app: AppRef) async -> Bool {
        guard c.isDeterministic else { return false }
        switch c {
        case .fileExists(let path):
            // A file the operation watches must have been written since it started; an older copy proves nothing.
            if let before = OperationContext.current?.files.baseline(path) {
                return FileStamp.written(before: before, now: desktop.fileStamp(path))
            }
            return desktop.fileExists(path)
        case .fileContains(let path, let text):
            return desktop.fileText(path).map { GoalContract.contains($0, text) } ?? false
        case .frontmost(let name):
            guard let f = await desktop.frontmostApp() else { return false }
            return Resolver.labelScore(pattern: name, names: [f.name, f.bundleId ?? ""]) != nil
        case .windowAppears(let pattern), .windowGone(let pattern):
            let snap = try? await desktop.snapshot(app, options: SnapshotOptions(allWindows: true, maxElements: 0))
            let present = snap?.windows.contains { w in
                Resolver.labelScore(pattern: pattern, names: [w.title, w.subrole ?? "", w.role]) != nil
            } ?? false
            if case .windowAppears = c { return present }
            return !present
        case .all(let cs):
            for x in cs where !(await evaluate(x, app: app)) { return false }
            return true
        case .check, .regionChanged:
            return false
        case .colorIs(let target, let hex):
            guard var snap = try? await desktop.snapshot(app, options: SnapshotOptions()) else { return false }
            decorate?(&snap)
            // A colour well states its colour exactly ("rgb 1 0 0 1"); its few pixels are drawn in the display's space.
            if target.relative == nil, let well = Self.firstElement(target, snap), well.role == "AXColorWell", ColourPanel.components(well.value) != nil {
                return Self.shows(well.value, hex)
            }
            guard let (rect, window) = Self.colourRegion(target, snap), let want = ColourSample.parse(hex),
                  let c = await colour(rect, window: window, app: app) else { return false }
            return shows(c, want)
        case .styled(let target, let text, let traits):
            var handle: ElementHandle?
            if let target {
                guard var snap = try? await desktop.snapshot(app, options: SnapshotOptions()) else { return false }
                decorate?(&snap)
                guard let el = Self.styleSubject(target, text: text, snap) else { return false }
                handle = ElementHandle(snapshotId: snap.id, ref: el.ref)
            }
            guard let style = try? await desktop.textStyle(app, element: handle, text: text) else { return false }
            return style.matches(traits)
        default:
            // With a dialog in front, its own window (a fraction of the app's elements) usually holds the answer.
            if Self.positive(c), var dialog = try? await desktop.snapshot(app, options: SnapshotOptions(allWindows: false)),
               dialog.windows.first.map({ !$0.isMain }) == true {
                decorate?(&dialog)
                if Self.evaluateElements(c, dialog) { return true }
            }
            guard var snap = try? await desktop.snapshot(app, options: SnapshotOptions()) else { return false }
            decorate?(&snap)
            return Self.evaluateElements(c, snap)
        }
    }

    /// Where a colour check reads pixels: a relative point's small area, or the inner part of an element or window.
    static func colourRegion(_ t: Target, _ s: Snapshot) -> (ScreenRect, UInt32?)? {
        guard let t = try? Resolver.rebound(t, in: s, planning: nil) else { return nil }
        if t.relative != nil {
            guard let r = try? Resolver.relative(t, in: s) else { return nil }
            return (r.area, s.windows.first { $0.frame?.contains(r.point) == true }?.windowId)
        }
        if let ref = t.ref, let w = s.window(ref), let f = w.frame { return (f, w.windowId) }
        guard let el = firstElement(t, s), let f = el.frame else { return nil }
        return (f, el.windowRef.flatMap { s.window($0)?.windowId })
    }

    /// The median colour of a screen area, read from the app's own window (works while it is covered).
    /// A captured colour shows `want` when it matches it, or matches it as an app drawing without colour management
    /// shows it (its UI swatches put the numbers on a wide-gamut display unconverted).
    func shows(_ c: (r: Int, g: Int, b: Int), _ want: (r: Int, g: Int, b: Int)) -> Bool {
        ColourSample.matches(c, want) || desktop.uncorrected(want).map { ColourSample.matches(c, $0) } == true
    }

    func colour(_ rect: ScreenRect, window: UInt32?, app: AppRef) async -> (r: Int, g: Int, b: Int)? {
        guard let image = try? await desktop.capture(.window(app, windowId: window)) else { return nil }
        return ColourSample.median(in: image, rect: rect)
    }

    /// The numbers a displayed string can mean under either grouping convention ("1.234" is 1234 or 1.234; "1.5" is
    /// only 1.5), with direction marks and spaces that apps insert around numbers removed.
    static func numberReadings(_ raw: String) -> Set<Decimal> {
        let ignored = CharacterSet(charactersIn: "\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{00A0}\u{202F} '’")
        let s = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !ignored.contains($0) })).replacingOccurrences(of: "−", with: "-")
        guard s.range(of: #"^-?[0-9.,]*[0-9][0-9.,]*$"#, options: .regularExpression) != nil else { return [] }
        let negative = s.hasPrefix("-")
        let body = negative ? String(s.dropFirst()) : s
        var out = Set<Decimal>()
        for (group, decimal) in [(".", ","), (",", ".")] {
            let parts = body.components(separatedBy: decimal)
            guard parts.count <= 2, !(parts.count == 2 && parts[1].contains(group)) else { continue }
            let groups = parts[0].components(separatedBy: group)
            if groups.count > 1, !(groups[0].count >= 1 && groups[0].count <= 3 && groups.dropFirst().allSatisfy { $0.count == 3 }) { continue }
            let text = (negative ? "-" : "") + groups.joined() + (parts.count == 2 ? "." + parts[1] : "")
            if let d = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) { out.insert(d) }
        }
        return out
    }

    /// True when the condition can only be confirmed by finding something (no `gone` part), so one window suffices.
    static func positive(_ c: Condition) -> Bool {
        switch c {
        case .gone: return false
        case .all(let cs): return cs.allSatisfy(positive)
        default: return true
        }
    }

    static func firstElement(_ t: Target, _ snap: Snapshot) -> UIElement? {
        guard t.mark == nil else { return nil }
        if let ref = t.ref, t.role == nil, t.label == nil {
            guard let anchor = t.anchor else { return snap.element(ref) }
            return Resolver.locate(anchor, ref: ref, in: snap).flatMap { snap.element($0) }
        }
        return Resolver.candidates(for: t, in: snap).first?.element
    }

    /// Whether a shown value is the wanted one. A number must be the shown number, never part of a longer one
    /// ("7.006.561" is not in "7.006.561.234"), in any grouping or decimal convention.
    static func shows(_ shown: String?, _ wanted: String) -> Bool {
        // A colour well shows "rgb 1 0 0 1" for "#FF0000".
        if let rgb = ColourSample.parse(wanted), let c = ColourPanel.components(shown) {
            return ColourSample.matches((c.r, c.g, c.b), rgb, tolerance: 3) && c.a > 0.99
        }
        let want = Resolver.fold(wanted), have = Resolver.fold(shown ?? "")
        let b = numberReadings(wanted)
        if !b.isEmpty {
            let a = numberReadings(shown ?? "")
            return have == want || (!a.isEmpty && !a.isDisjoint(with: b))
        }
        if have == want || have.contains(want) { return true }
        // Observations show a value on one line, so an expectation written from one has spaces where the text breaks
        // lines: it matches when only the whitespace differs (an expectation with its own line breaks stays exact).
        guard !wanted.contains("\n") else { return false }
        let collapse = { (s: String) in s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let w = collapse(want)
        return !w.isEmpty && collapse(have).contains(w)
    }

    /// The element a style check reads: the target, or among several of a named role (a document's body and its header
    /// and footer fields) the one that shows the text.
    static func styleSubject(_ t: Target, text: String, _ snap: Snapshot) -> UIElement? {
        guard t.ref == nil, t.mark == nil else { return firstElement(t, snap) }
        let candidates = Resolver.candidates(for: t, in: snap).map(\.element)
        let want = Resolver.fold(text)
        return candidates.first { Resolver.fold($0.value ?? "").contains(want) } ?? candidates.first
    }

    /// Controls without a value attribute (spreadsheet cells, custom views) often lead their label with what they show
    /// ("12, Table 1, Row: 2, Column: 2"): only that leading item counts, never numbers further in.
    static func shownInLabel(_ el: UIElement, _ wanted: String) -> Bool {
        guard let label = el.title ?? el.description, let lead = label.split(separator: ",", maxSplits: 1).first,
              label.contains(",") else { return false }
        return Resolver.fold(String(lead)) == Resolver.fold(wanted) || numberReadings(String(lead)) == numberReadings(wanted) && !numberReadings(wanted).isEmpty
    }

    static func evaluateElements(_ c: Condition, _ snap: Snapshot) -> Bool {
        func first(_ t: Target) -> UIElement? { firstElement(t, snap) }
        switch c {
        case .exists(let t): return t.mark == nil && first(t) != nil
        case .gone(let t): return t.mark == nil && first(t) == nil
        case .valueEquals(let t, let v):
            guard let el = first(t) else { return false }
            return shows(el.value, v) || (el.value?.isEmpty ?? true) && shownInLabel(el, v)
        case .focused(let t):
            // List rows and cells show the user's choice by selection; they rarely take keyboard focus themselves.
            guard let el = first(t) else { return false }
            return el.focused || (el.selected && !["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(el.role))
        case .all(let cs): return cs.allSatisfy { evaluateElements($0, snap) }
        default: return false
        }
    }

    /// Waits for `c`. `regionWatch` must have been started before the action for `regionChanged`. With `settleMs` and
    /// `since` (the notification count before the action), a wait whose app reacted and then stayed silent for
    /// `settleMs` ends early: the expected change is not coming.
    public func wait(_ c: Condition, app: AppRef, timeoutMs: Int, regionWatch: (any RegionWatch)? = nil,
                     gatesIrreversible: Bool = false, settleMs: Double? = nil, since mark: Int? = nil) async -> Outcome {
        let start = DispatchTime.now()
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        switch c {
        case .check(let question):
            let r = await judge(question, app: app, gatesIrreversible: gatesIrreversible, timeoutMs: timeoutMs)
            return Outcome(satisfied: r.0, ms: elapsed(), usage: r.1, detail: r.2)
        case .exists(let target):
            if let mark = target.mark {
                return await wait(.check("Is the following visible on the screen: \(mark)?"), app: app,
                                  timeoutMs: timeoutMs, gatesIrreversible: gatesIrreversible)
            }
        case .gone(let target):
            if let mark = target.mark {
                return await wait(.check("Is the following absent from the screen: \(mark)?"), app: app,
                                  timeoutMs: timeoutMs, gatesIrreversible: gatesIrreversible)
            }
        case .colorIs(let target, let hex) where target.mark != nil:
            // A visual control is located once (a model call), then its pixels are read until they show the colour.
            guard var snap = try? await desktop.snapshot(app, options: SnapshotOptions()) else { break }
            decorate?(&snap)
            guard let (r, usage) = try? await resolver.resolve(target, in: snap, app: app), let rect = r.frame else {
                return Outcome(satisfied: false, ms: elapsed(), usage: [], detail: "\(target) not found")
            }
            let window = snap.windows.first { $0.frame?.contains(rect.center) == true }?.windowId
            var shown: String?
            while true {
                if let c = await colour(rect, window: window, app: app) {
                    shown = ColourSample.hex(c)
                    if let want = ColourSample.parse(hex), shows(c, want) { return Outcome(satisfied: true, ms: elapsed(), usage: usage, detail: nil) }
                }
                if elapsed() >= Double(timeoutMs) || Self.stopped { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            return Outcome(satisfied: false, ms: elapsed(), usage: usage, detail: "\(target) shows \(shown ?? "no readable colour"), not \(hex)")
        case .regionChanged:
            guard let regionWatch else { return Outcome(satisfied: true, ms: 0, usage: [], detail: "no watch") }
            let ok = await regionWatch.wait(for: .changed, quietMs: 0, timeoutMs: timeoutMs)
            return Outcome(satisfied: ok, ms: elapsed(), usage: [], detail: nil)
        case .all(let cs):
            var usage: [ModelUsage] = []
            for x in cs {
                if Self.stopped { return Outcome(satisfied: false, ms: elapsed(), usage: usage, detail: "cancelled") }
                let remaining = max(50, timeoutMs - Int(elapsed()))
                let o = await wait(x, app: app, timeoutMs: remaining, regionWatch: regionWatch, gatesIrreversible: gatesIrreversible)
                usage += o.usage
                if !o.satisfied { return Outcome(satisfied: false, ms: elapsed(), usage: usage, detail: "\(x) not met") }
            }
            return Outcome(satisfied: true, ms: elapsed(), usage: usage, detail: nil)
        default:
            break
        }
        await listen(app)
        let heavy = Self.needsElements(c)
        let pollMs: Double = heavy ? 150 : 40
        var lastEvents = events(app)
        var lastEval = -1e9
        var lastChange = 0.0
        var seen = lastEvents
        let reacted = mark.map { lastEvents > $0 } ?? false
        if await evaluate(c, app: app) { return Outcome(satisfied: true, ms: elapsed(), usage: [], detail: nil) }
        lastEval = elapsed()
        while elapsed() < Double(timeoutMs) {
            await Self.tick()
            if Self.stopped { return Outcome(satisfied: false, ms: elapsed(), usage: [], detail: "cancelled while waiting for \(c)") }
            let now = events(app)
            if now != seen {
                seen = now
                lastChange = elapsed()
            }
            let since = elapsed() - lastEval
            if now != lastEvents && since >= (heavy ? 20 : 0) || since >= pollMs {
                lastEvents = now
                if await evaluate(c, app: app) { return Outcome(satisfied: true, ms: elapsed(), usage: [], detail: nil) }
                lastEval = elapsed()
            }
            if let settleMs, reacted || lastChange > 0, elapsed() - lastChange >= settleMs {
                return Outcome(satisfied: false, ms: elapsed(), usage: [], detail: "the UI settled without \(c)")
            }
        }
        return Outcome(satisfied: false, ms: elapsed(), usage: [], detail: "timed out after \(timeoutMs) ms waiting for \(c)")
    }

    /// Visual yes/no with the reaction policy: accept, re-check once with more detail, or reject.
    func judge(_ question: String, app: AppRef, gatesIrreversible: Bool, timeoutMs: Int) async -> (Bool, [ModelUsage], String) {
        guard let checker else { return (false, [], "no visual checker available") }
        var usage: [ModelUsage] = []
        for attempt in 1...2 {
            if Self.stopped { return (false, usage, "cancelled") }
            do {
                let r = try await checker.check(question, app: app, detail: attempt == 2)
                usage.append(r.usage)
                switch ReactionPolicy.verdict(pYes: r.pYes, attempt: attempt, gatesIrreversible: gatesIrreversible) {
                case .accept: return (true, usage, String(format: "p(yes)=%.2f", r.pYes))
                case .reject: return (false, usage, String(format: "p(yes)=%.2f", r.pYes))
                case .recheck: continue
                }
            } catch {
                return (false, usage, "visual check unavailable: \(error)")
            }
        }
        return (false, usage, "uncertain after re-check")
    }
}
