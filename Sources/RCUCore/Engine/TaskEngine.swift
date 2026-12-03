import Foundation

/// Executes whole goals: observe → (skill | plan) → bind → act → react → verify → learn, with bounded recovery.
public final class TaskEngine: @unchecked Sendable {
    public let desktop: DesktopIO
    public let planner: Planner?
    public let grounder: VisualGrounder?
    public let checker: ScreenChecker?
    public let memory: SkillMemory?
    public let safety: SafetyGate
    public let renderer: ObservationRenderer
    public let sessionId: String
    public let maxReplans: Int
    let resolver: Resolver
    let waits: WaitHub
    let visibleText = VisibleTextMemory()
    let shown: ShownStates

    /// `shown` outlives an engine that is replaced (a server makes a new one once a model key is there): what the
    /// caller was shown is the caller's, whichever engine showed it.
    public init(desktop: DesktopIO, planner: Planner?, grounder: VisualGrounder? = nil, checker: ScreenChecker? = nil,
                memory: SkillMemory? = nil, safety: SafetyGate = SafetyGate(), renderer: ObservationRenderer = ObservationRenderer(),
                sessionId: String = "rcu", maxReplans: Int = 2, shown: ShownStates = ShownStates()) {
        self.shown = shown
        self.desktop = desktop
        self.planner = planner
        self.grounder = grounder
        self.checker = checker
        self.memory = memory
        self.safety = safety
        self.renderer = renderer
        self.sessionId = sessionId
        self.maxReplans = maxReplans
        resolver = Resolver(desktop: desktop, grounder: grounder)
        waits = WaitHub(desktop: desktop, resolver: resolver, checker: checker)
        let memory = visibleText
        waits.decorate = { memory.apply(&$0) }
    }

    public static var language: String? { Locale.preferredLanguages.first.map { String($0.prefix(2)) } }

    /// What each app showed in the observation its caller was last handed (a `look`, or the state a caller's program
    /// reported): the snapshot a caller's refs come from, and what the next report of changes is compared with.
    public final class ShownStates: @unchecked Sendable {
        public struct Record: Sendable {
            public var snapshot: Snapshot
            /// Every ref an observation of this app has shown the caller: a ref outside it comes from somewhere else
            /// (a server that has since restarted, another app) and names nothing here.
            public var refs: Set<String>
            /// How the observation was read; the next report of changes reads the app the same way.
            public var options: SnapshotOptions
        }

        private let lock = NSLock()
        private var states: [Int32: Record] = [:]
        static let refLimit = 60_000

        public init() {}

        func last(_ app: AppRef) -> Record? { lock.withLock { states[app.pid] } }

        func set(_ snap: Snapshot, refs: Set<String>, options: SnapshotOptions) {
            lock.withLock {
                // A pid that another app has taken starts with nothing shown.
                let earlier = states[snap.app.pid].flatMap { $0.snapshot.app.bundleId == snap.app.bundleId && $0.snapshot.app.name == snap.app.name ? $0.refs : nil } ?? []
                states[snap.app.pid] = Record(snapshot: snap, refs: earlier.count > Self.refLimit ? refs : earlier.union(refs), options: options)
                // Apps that have quit since are not asked about again: the oldest observations go.
                while states.count > 16, let oldest = states.min(by: { $0.value.snapshot.capturedAt < $1.value.snapshot.capturedAt })?.key { states[oldest] = nil }
            }
        }
    }

    /// Records an observation handed to the caller outside a run (`look`): the snapshot it rendered, the refs its text
    /// showed, and how it was read. One that the app did not answer shows nothing and is not recorded.
    public func noteShown(_ snap: Snapshot, refs: Set<String>, options: SnapshotOptions = SnapshotOptions()) {
        guard !(snap.unanswered && snap.windows.isEmpty) else { return }
        shown.set(snap, refs: refs, options: options)
    }

    /// A snapshot as this engine's own observations show it (with the captions it remembers for controls that state
    /// none), so that what `look` records compares with what a run reads.
    public func shownForm(_ snap: Snapshot) -> Snapshot {
        var snap = snap
        visibleText.apply(&snap)
        return snap
    }

    /// The observation of `app` its caller was last handed, if any.
    public func lastShown(_ app: AppRef) -> Snapshot? { shown.last(app)?.snapshot }

    // MARK: Observation

    public func observe(_ app: AppRef, budget: Int? = nil, withMenu: Bool = true) async throws -> (Snapshot, String) {
        var snap = try await desktop.snapshot(app, options: SnapshotOptions())
        // An app that did not answer for its window list is asked once more: a plan made from no windows would look
        // for what to work on somewhere else.
        if snap.unanswered, snap.windows.isEmpty, let again = try? await desktop.snapshot(app, options: SnapshotOptions()) { snap = again }
        // Outside AppKit, controls often draw their captions themselves (Qt sliders, Electron widgets) or carry wrong
        // accessibility names, so the focused window's visible text is read once and attached to the controls.
        let focused = snap.windows.first(where: \.isFocused) ?? snap.windows.first
        async let ocrBoxes: [TextBox] = (app.toolkit != "appkit" && focused?.frame != nil)
            ? ((try? await desktop.ocr(focused!.frame!, in: app)) ?? []) : []
        let menu = withMenu ? ((try? await desktop.menuIndex(app)) ?? []) : []
        Self.attachVisibleText(await ocrBoxes, to: &snap)
        if app.toolkit != "appkit" { visibleText.remember(snap) }
        var r = renderer
        if let budget { r.tokenBudget = budget }
        let current = await desktop.frontmostApp()?.pid == app.pid
        return (snap, r.render(snap, menu: menu, language: Self.language, menuState: current ? .current : .stale))
    }

    /// OCR-read captions keyed by control (pid, role, frame), so snapshots taken after planning still carry them.
    final class VisibleTextMemory: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [Int32: [String: String]] = [:]

        static func key(_ e: UIElement) -> String? {
            guard let f = e.frame else { return nil }
            return "\(e.role)|\(Int(f.x.rounded()))|\(Int(f.y.rounded()))|\(Int(f.width.rounded()))|\(Int(f.height.rounded()))"
        }

        func remember(_ snap: Snapshot) {
            var map: [String: String] = [:]
            for e in snap.elements { if let t = e.visibleText, let k = Self.key(e) { map[k] = t } }
            lock.withLock { texts[snap.app.pid] = map }
        }

        func apply(_ snap: inout Snapshot) {
            guard let map = lock.withLock({ texts[snap.app.pid] }), !map.isEmpty else { return }
            for i in snap.elements.indices where snap.elements[i].visibleText == nil {
                if let k = Self.key(snap.elements[i]), let t = map[k] {
                    // A caption that showed a value (e.g. "Size: 12 px") is kept only as a name: drop the stale number.
                    snap.elements[i].visibleText = t.replacingOccurrences(of: #"[-+]?\d+([.,]\d+)?"#, with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespaces)
                }
            }
        }
    }

    /// Gives each OCR line to the smallest interactive element whose frame contains its centre.
    static func attachVisibleText(_ boxes: [TextBox], to snap: inout Snapshot) {
        guard !boxes.isEmpty else { return }
        var texts: [Int: [TextBox]] = [:]
        for box in boxes where box.confidence >= 0.3 {
            let c = box.frame.center
            var best: (Int, Double)?
            for (i, el) in snap.elements.enumerated() where el.isInteractive {
                guard let f = el.frame, f.width > 0, f.height > 0, f.contains(c) else { continue }
                let area = f.width * f.height
                if best == nil || area < best!.1 { best = (i, area) }
            }
            if let (i, _) = best { texts[i, default: []].append(box) }
        }
        for (i, list) in texts {
            let text = list.sorted { ($0.frame.y, $0.frame.x) < ($1.frame.y, $1.frame.x) }.map(\.text).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { snap.elements[i].visibleText = text }
        }
    }

    // MARK: Goals

    final class Run {
        let request: GoalRequest
        /// When the run's time budget started counting (before the app was found or launched).
        let start: DispatchTime
        var timing = Timing()
        var records: [StepRecord] = []
        /// Each record's step as `comparable` writes it (by record index): what it acted on, not how its ref was spelled.
        var comparables: [Int: String] = [:]
        var app: AppRef
        var snapshot: Snapshot?
        var stale = true
        var planningSnapshot: Snapshot?
        var fingerprints: [Int: Fingerprint] = [:]
        /// The last action used keyboard/mouse events (ordering barrier before the next accessibility action).
        var pendingInput = false
        var unverifiedContinues = 0
        var lastShownValue: String?
        var nextStep: Step?
        /// The last step opened a file from a native open panel (the executor confirmed the panel itself).
        var openedThroughPanel = false
        /// A typing step's check that holds only once the edit is committed by the key that follows.
        var deferredCheck: Condition?
        /// The step being performed is a press that is delivered as a click, behind input the app has not handled yet.
        var pressThroughQueue = false
        /// When the run's last action was delivered, and the app's notification count just before it.
        var lastActionAt: DispatchTime?
        var lastActionEventMark: Int?
        /// The text input the last step resolved, and the one the previous click or focus step aimed typing at.
        var lastResolvedTextInput: Fingerprint?
        var typingTarget: Fingerprint?
        /// The visual judge failed for a reason that is not the screen (rejected key, outage, timeouts): replans avoid it.
        var visualUnavailable = false
        /// The element whose row highlight the last click confirmed.
        var confirmedRow: String?
        /// What the desktop reported about the last input it sent.
        var lastReceipt: DeliveryReceipt?
        /// The kinds of event input the current attempt at a step sent in the background.
        var stepBackgroundKinds: Set<InputKind> = []
        /// The current attempt met an expectation that proves its effect.
        var stepEffectShown = false
        /// Per app process: the kinds of input this run proved the app does not take in the background. Later input of
        /// such a kind in the run goes as real input; nothing of it outlives the run.
        var realInputKinds: [Int32: Set<InputKind>] = [:]
        /// What the goal must achieve (set before planning).
        var contract: GoalContract?
        /// The focused editor whose text the last select-all is about to have replaced by typing.
        var replacing: Fingerprint?
        /// The same editor as the snapshot that found it names it, for reading it again by itself.
        var replacingHandle: ElementHandle?
        /// Notification count just before the last keyboard/mouse input, so the barrier can tell whether it was processed.
        var inputEventMark = 0
        /// The queued input still on its way may put the keyboard somewhere else (see `mayMoveKeyboard`).
        var keyboardMayMove = false
        /// The step before this one may open a field for what is typed next (see `awaitTextFocus`).
        var fieldMayOpen = false
        /// Set by an action that was carried out whole and whose own check then missed: the step took effect and is
        /// told as unverified, never as one that failed and may be sent again.
        var appliedUnverified: String?
        /// Execution pass (the first plan is 0, each replan adds one); fingerprint keys are unique per pass.
        var pass = 0
        /// Template steps whose action took effect, in order, with their fingerprint keys: what a learned skill replays.
        var performed: [(step: Step, key: Int, unverified: Bool)] = []
        /// Procedures that failed in this run: not offered or run again (the UI they were recorded on has changed).
        var failedProcedures: Set<String> = []
        /// Window titles seen in any snapshot of the run (a document the goal opens shows its name in one), and those of
        /// the first snapshot (documents already open when the run began).
        var titlesSeen: Set<String> = []
        var initialTitles: Set<String>?
        /// The first snapshot of the run: the app before any of its actions.
        var initialSnapshot: Snapshot?
        /// The formatting of the text a goal formats part of, before the run, with the window that shows it.
        var styleBefore: (windowId: UInt32, style: TextStyle)?
        /// Every step that took effect (handlers and called procedures included) with the time it started and whether
        /// it acted inside a file panel or a dialog in front of the document.
        var timeline: [(step: Step, started: Date, inPanel: Bool)] = []
        /// The last step acted while a file panel, sheet or blocking dialog was in front.
        var lastStepInPanel = false
        /// The caller wrote the program (`act`): its steps are done as written. Guards that second-guess a planner's
        /// choice of field or key do not apply; ownership, focus, secure-field and risk checks always do.
        var explicit = false
        /// Where the run's wrapper reads what must be undone when the run ends.
        var target: TargetBox?
        /// The app's notification count when `snapshot` was taken: unchanged, the app has reported nothing since.
        var snapshotMark = 0
        /// The current snapshot was taken by the wait that found the last expectation met, the instant it held: a
        /// target missing from it may only not have appeared yet.
        var snapshotFromWait = false
        let progress: (@Sendable (String) -> Void)?

        init(_ r: GoalRequest, app: AppRef, progress: (@Sendable (String) -> Void)?, start: DispatchTime = .now()) {
            request = r
            self.start = start
            self.app = app
            self.progress = progress
        }

        /// Text the run typed, pasted or set itself, in every step that took effect.
        var enteredTexts: [String] {
            timeline.compactMap { [.type, .paste, .set].contains($0.step.action) ? $0.step.text : nil }
        }

        /// The steps that took effect, as `comparable` writes them; a step whose target cannot be identified matches nothing.
        var comparableDone: [String] {
            records.indices.filter { TaskEngine.tookEffect(records[$0]) }.map { comparables[$0] ?? "\u{1}unidentified step \($0)" }
        }

        /// The comparable form of the last attempt at `step`, or a form no other step has when it is unknown.
        func comparableAttempt(_ step: Step) -> String {
            let description = PlanDSL_describe(step)
            guard let i = records.lastIndex(where: { $0.id == step.id && $0.description == description }), let c = comparables[i] else {
                return "\u{1}unidentified attempt"
            }
            return c
        }

        var elapsedMs: Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }
        var remainingMs: Int { max(0, request.timeBudgetMs - Int(elapsedMs)) }

        /// Elapsed time of the open spans' nested spans, innermost last.
        private var nested: [Double] = []

        /// Runs `body` as one span of the run; nested spans count in their own phase only, so phases never overlap.
        /// Returns the span's own (exclusive) time.
        func span<T>(_ body: () async throws -> T) async rethrows -> (T, Double) {
            let start = DispatchTime.now()
            nested.append(0)
            let value: T
            do {
                value = try await body()
            } catch {
                close(start)
                throw error
            }
            return (value, close(start))
        }

        @discardableResult
        private func close(_ start: DispatchTime) -> Double {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            let inner = nested.removeLast()
            if !nested.isEmpty { nested[nested.count - 1] += elapsed }
            return elapsed - inner
        }

        func measure<T>(_ phase: WritableKeyPath<Timing, Double>, _ body: () async throws -> T) async rethrows -> T {
            let (value, own) = try await span(body)
            timing[keyPath: phase] += own
            return value
        }

        /// A wait whose visual checks count as judging and the rest as waiting.
        func measureWait(_ body: () async -> WaitHub.Outcome) async -> WaitHub.Outcome {
            let (o, own) = await span(body)
            attributeVisual(own, o.usage, rest: \.waitMs)
            return o
        }

        /// Splits a span between the visual model (at most its answers' latency) and `rest` (nil: the engine's own time).
        func attributeVisual(_ own: Double, _ usage: [ModelUsage], rest: WritableKeyPath<Timing, Double>?) {
            let visual = min(own, usage.map(\.latencyMs).reduce(0, +))
            timing.judgeMs += visual
            if let rest { timing[keyPath: rest] += own - visual }
            for u in usage { timing.add(u, planning: false) }
        }
    }

    enum ExecOutcome {
        /// The run used up its step budget (no plan can go on from there).
        case outOfSteps(step: Step)
        case completed
        case failed(step: Step, reason: String)
        /// The step took effect and the app reacted, but into a screen the program did not foresee (its expectation
        /// missed and the next step's target is not there): the rest is planned from what the screen shows now.
        case checkpoint(step: Step, reason: String)
        case gated(step: Step, decision: SafetyGate.Decision)
        case escalated(step: Step, reason: String)
        case outOfTime(step: Step)
        /// Foreground input was held back or stopped because the person was using the mouse or keyboard.
        case userBusy(step: Step, reason: String)
        /// The operation lost its permission to act; no later step ran.
        case cancelled(step: Step, reason: String)
    }

    /// Runs a caller-supplied program (the `act` tool): no planning, no skill memory; stops at the first failed guard.
    public func run(program: Program, request: GoalRequest, progress: (@Sendable (String) -> Void)? = nil) async -> GoalResult {
        await run(request, fixedProgram: program, progress: progress)
    }

    public func run(_ request: GoalRequest, progress: (@Sendable (String) -> Void)? = nil) async -> GoalResult {
        await run(request, fixedProgram: nil, progress: progress)
    }

    /// Steps check the budget between themselves; the race is the hard stop for a step that never returns.
    func run(_ request: GoalRequest, fixedProgram: Program?, progress: (@Sendable (String) -> Void)?) async -> GoalResult {
        let started = DispatchTime.now()
        let last = Deadline.Note()
        let tracked: @Sendable (String) -> Void = { m in last.set(m); progress?(m) }
        // The goal acts under one operation: once it returns (or its budget runs out) nothing of it may act again.
        let owned = OperationContext.current == nil
        let ctx = OperationContext.current ?? OperationContext()
        let result = await OperationContext.$current.withValue(ctx) {
            await Deadline.race(ms: request.timeBudgetMs + Self.budgetGraceMs, {
                await self.runWithinBudget(request, fixedProgram: fixedProgram, progress: tracked, started: started)
            }, fallback: {
                ctx.signal.revoke("the time budget ran out")
                var t = Timing()
                t.totalMs = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
                t.account(ctx.requests)
                var r = GoalResult(status: .failed, summary: "time budget of \(request.timeBudgetMs) ms ran out while stuck at: \(last.value ?? "the start")",
                                   timing: t, app: request.app)
                r.cancellation = "the time budget ran out"
                return r
            })
        }
        if owned { ctx.signal.revoke("finished") }
        // A host's program is answered in the brief form however it ended: with what the app shows in words where
        // that was read, and without a picture it did not ask for.
        if request.explicit, request.refsNeedObservation {
            var brief = result
            brief.reportsAfter = true
            return brief
        }
        return result
    }

    /// Why the current operation may no longer act (cancelled, out of time), or nil while it may.
    static func cancellationReason() -> String? {
        if let r = OperationContext.current?.signal.revocationReason { return r }
        if Task.isCancelled {
            OperationContext.current?.signal.revoke("cancelled")
            return "cancelled"
        }
        return nil
    }

    public static let budgetGraceMs = 3_000

    /// The app a run acts on, known once it is resolved.
    /// What a run leaves behind for its wrapper: the app it worked in and the keys its `keydown` steps still hold.
    final class TargetBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _app: AppRef?
        private var _held: [KeyCombo] = []
        var app: AppRef? {
            get { lock.withLock { _app } }
            set { lock.withLock { _app = newValue } }
        }
        var held: [KeyCombo] { lock.withLock { _held } }
        func hold(_ combo: KeyCombo) { lock.withLock { if !_held.contains(combo) { _held.append(combo) } } }
        func release(_ combo: KeyCombo) { lock.withLock { _held.removeAll { $0 == combo } } }

        private var _shown: ShownStates.Record?
        private var _lastActionMark: Int?
        private var _inputPending = false
        /// What the caller had last been shown of the app when the run began (nil: nothing yet).
        var shownRecord: ShownStates.Record? {
            get { lock.withLock { _shown } }
            set { lock.withLock { _shown = newValue } }
        }
        var shownBefore: Snapshot? { shownRecord?.snapshot }
        private var _showWhole = false
        /// The caller named a ref it was never shown: the result shows the app whole, so that it has refs to go on with.
        var showWhole: Bool {
            get { lock.withLock { _showWhole } }
            set { lock.withLock { _showWhole = newValue } }
        }
        /// The app's notification count just before the run's last action, and whether that action was queued input.
        var lastAction: (mark: Int?, inputPending: Bool) { lock.withLock { (_lastActionMark, _inputPending) } }
        func noteLastAction(mark: Int?, inputPending: Bool) { lock.withLock { _lastActionMark = mark; _inputPending = inputPending } }
    }

    private func runWithinBudget(_ request: GoalRequest, fixedProgram: Program?, progress: (@Sendable (String) -> Void)?,
                                 started: DispatchTime) async -> GoalResult {
        let previousFront = await desktop.frontmostApp()
        let box = TargetBox()
        var result = await runCore(request, fixedProgram: fixedProgram, progress: progress, target: box, started: started)
        // A key a `keydown` step pressed is let go however the run ended (a release is allowed after cancellation too):
        // a modifier left down would turn the person's next click into another gesture.
        if let app = box.app {
            await releaseHeld(box, app: app, delivery: request.delivery)
            await desktop.settle(app)
        }
        // However the run ended, the app the person was working in is in front again when the run brought its own
        // forward (a goal that asks for the app to be in front keeps it there).
        let wantsFront = result.status == .succeeded && GoalContract.derive(goal: request.goal, criterion: request.successCriterion).activation != nil
        if request.restoreFocus, !wantsFront, Self.cancellationReason() == nil, let prev = previousFront, let app = box.app, prev.pid != app.pid,
           let now = await desktop.frontmostApp(), now.pid == app.pid {
            try? await desktop.activate(prev)
        }
        // What the caller is told of the app is read once the app has been handed back and the person's own app is in
        // front again: as it stays, and as the caller's next look finds it (a window that was key for the run shows
        // other title-bar controls, and a panel that hides with its app is gone).
        if let app = box.app, request.after != .none, result.cancellation == nil, Self.cancellationReason() == nil {
            await observeAfter(&result, app: app, box: box, request: request, started: started)
        }
        return result
    }

    /// How long the app must have been silent before the state a caller's program left is read, and the longest that
    /// is waited for (views that keep arriving, an animation that keeps reporting).
    static let afterQuietMs = 80.0
    static let afterSettleMaxMs = 600.0
    /// What is kept of the grace after the budget when the after-run report is read.
    static let afterReserveMs = 1500.0

    /// Adds what the app shows after a caller's program to the result: the changes since the observation the caller
    /// last had, or the whole observation when it had none, asked for all of it, or the changes are too many to list.
    /// What is reported becomes the observation the caller has.
    func observeAfter(_ result: inout GoalResult, app: AppRef, box: TargetBox, request: GoalRequest, started: DispatchTime) async {
        let t0 = DispatchTime.now()
        // The report is part of the call: it is read only while the time the call has left allows, well before the
        // hard stop that would replace the run's own result.
        let left = Double(request.timeBudgetMs + Self.budgetGraceMs) - ms(started) - Self.afterReserveMs
        guard left > 0 else { return }
        var waited = 0.0
        let last = box.lastAction
        if let mark = last.mark {
            // Input still on its way and views still arriving belong to the state the program leaves. Queued input that
            // the app has shown nothing of yet gets longer to show it than an accessibility action, which was answered.
            waited = await waits.quiet(app, since: mark, quietMs: Self.afterQuietMs, minMs: 30, firstEventMs: last.inputPending ? 200 : 100,
                                       maxMs: min(Self.afterSettleMaxMs, left / 2))
        }
        // What the caller was shown of this app; a run that went on in another app (a `launch` step) reports that one.
        let record = box.shownRecord.flatMap { $0.snapshot.app.pid == app.pid ? $0 : nil } ?? (box.shownRecord == nil ? nil : shown.last(app))
        // The app is read as it was for the caller: the same windows listed, the same ones with their elements.
        let options = record?.options ?? SnapshotOptions()
        guard var now = try? await desktop.snapshot(app, options: options) else { return }
        if now.unanswered, now.windows.isEmpty, let again = try? await desktop.snapshot(app, options: options) { now = again }
        // A call that was stopped meanwhile hands nothing to its caller: nothing is recorded as shown.
        guard Self.cancellationReason() == nil else { return }
        visibleText.apply(&now)
        var plain = renderer
        plain.menuTokenBudget = 0
        let refs: Set<String>
        if request.after == .changes, !box.showWhole, let before = record?.snapshot,
           let changes = ObservationDiff.report(from: before, to: now, renderer: plain, language: Self.language) {
            result.observation = "changes since your last observation of \(app.name):\n" + changes.text
            refs = changes.refs
        } else {
            let whole = plain.rendered(now, language: Self.language)
            result.observation = request.after == .changes && record != nil && !box.showWhole
                ? "\(app.name) as it is now (the changes are too many to list, or the last observation was not complete):\n" + whole.text : whole.text
            refs = whole.refs
        }
        noteShown(now, refs: refs, options: options)
        result.reportsAfter = true
        let spent = ms(t0)
        result.timing.waitMs += waited
        result.timing.observeMs += max(0, spent - waited)
        result.timing.totalMs = ms(started)
    }

    /// Lets go of every key a `keydown` step still holds; a release is allowed after cancellation too.
    func releaseHeld(_ box: TargetBox, app: AppRef, delivery: DeliveryPreference) async {
        for combo in box.held.reversed() {
            _ = try? await desktop.perform(.keyUp(combo), on: app, preference: delivery)
            box.release(combo)
        }
    }

    /// `started` is when the run's budget began, the origin of its hard stop.
    private func runCore(_ request: GoalRequest, fixedProgram: Program?, progress: (@Sendable (String) -> Void)?, target: TargetBox,
                         started: DispatchTime) async -> GoalResult {
        let timing = Timing()
        func finish(_ r: Run?, _ status: GoalStatus, _ summary: String, observation: String? = nil, pending: String? = nil,
                    skill: SkillUse? = nil) -> GoalResult {
            if let r { target.noteLastAction(mark: r.lastActionEventMark, inputPending: r.pendingInput) }
            var t = r?.timing ?? timing
            t.totalMs = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
            if let ledger = OperationContext.current?.requests { t.account(ledger) }
            let note = r.flatMap { run in
                Self.deliveryNote(app: run.app.name, realInput: run.realInputKinds.values.reduce(into: Set<InputKind>()) { $0.formUnion($1) },
                                  records: run.records, explicit: run.explicit, status: status)
            }
            return GoalResult(status: status, summary: note.map { "\(summary); \($0)" } ?? summary, steps: r?.records ?? [], timing: t,
                              observation: observation, pending: pending, skill: skill, app: r?.app.name)
        }
        func cancelled(_ r: Run?, _ reason: String, at step: Step? = nil) -> GoalResult {
            let done = Self.performed(r?.records ?? []).count
            var result = finish(r, .failed, "cancelled\(step.map { " at step \($0.id)" } ?? ""): \(reason)"
                                + (done > 0 ? " (\(done) step(s) had already taken effect)" : ""))
            result.cancellation = reason
            return result
        }

        // App.
        let app: AppRef
        do {
            if let q = request.app, !q.isEmpty {
                // A denied app is refused by its name, before it is looked for or launched.
                if safety.isDenied(name: q) { return finish(nil, .failed, "\(q) is on the deny list; drive it through the host's own tools") }
                if let running = try? await desktop.resolveApp(q) {
                    app = running
                } else {
                    app = try await desktop.launch(q)
                }
            } else {
                app = try await desktop.resolveApp(nil)
            }
        } catch {
            return finish(nil, .needsHelp, "could not find or launch the app: \(error)")
        }
        if safety.isDenied(app) { return finish(nil, .failed, "\(app.name) is on the deny list; drive it through the host's own tools") }
        if let reason = Self.cancellationReason() { return cancelled(nil, reason) }
        let run = Run(request, app: app, progress: progress, start: started)
        run.target = target
        run.explicit = fixedProgram != nil && request.explicit
        target.app = app
        await waits.listen(app)

        // What the goal must achieve, fixed before any plan: plans may add checks but cannot replace these.
        var contract = GoalContract.derive(goal: request.goal, criterion: request.successCriterion, inputs: request.inputs)
        if let a = contract.activation,
           Resolver.labelScore(pattern: NSRegularExpression.escapedPattern(for: a), names: [app.name, app.bundleId ?? ""]) == nil {
            contract.activation = nil
        }
        run.contract = contract
        // A remembered procedure is found from the goal alone: its replay needs targets, not a planning observation.
        let remembered: (Skill, [String: String])? = fixedProgram == nil
            ? memory?.match(goal: request.goal, app: app, language: Self.language).flatMap { Self.trustedForReplay($0.0, contract: contract, goal: request.goal) ? $0 : nil }
            : nil

        // Observe.
        var observation: String = ""
        do {
            try await run.measure(\.observeMs) {
            if fixedProgram != nil || remembered != nil {
                // A given program needs targets, not a planning observation: no OCR, menu index or rendering. Its refs
                // come from `look`, which numbers the elements of every window, so they are read the same way here.
                var snap = try await desktop.snapshot(app, options: SnapshotOptions(walkAllWindows: fixedProgram != nil))
                visibleText.apply(&snap)
                run.snapshot = snap
                // A caller's refs come from the observation it was last handed, which this snapshot may differ from:
                // they are bound to what they named there, never to whatever carries them now.
                let record = run.explicit ? shown.last(app) : nil
                target.shownRecord = record
                run.planningSnapshot = record?.snapshot ?? snap
                observation = ""
            } else {
                let (snap, text) = try await observe(app)
                run.snapshot = snap
                run.planningSnapshot = snap
                observation = text
            }
            run.initialSnapshot = run.snapshot
            run.stale = false
            }
        } catch {
            return finish(run, .needsHelp, "could not observe \(app.name): \(error)")
        }
        if contract.unformatted != nil, let first = run.initialSnapshot { run.styleBefore = await styleBefore(first, app: app) }
        // A ref names what an observation numbered. Before this engine has shown the app, a ref a caller writes comes
        // from somewhere else (another session, another app) and would name whatever carries that number here.
        if let fixedProgram, run.explicit, request.refsNeedObservation {
            let named = Self.bareRefs(fixedProgram)
            if target.shownRecord == nil, let ref = named.first {
                return finish(run, .needsHelp, "the program names \(ref), but \(app.name) has not been looked at in this session: refs come from "
                              + "`look` or from an earlier result and name nothing before that. Look first, or name the target by role and label "
                              + "(@AXButton\"Save\")")
            }
            // A ref no observation has shown is not this session's: taken on trust, it would name whatever carries
            // that number now.
            if let seen = target.shownRecord?.refs, let ref = named.first(where: { !seen.contains($0) }) {
                target.showWhole = true
                return finish(run, .needsHelp, "the program names \(ref), which no observation of \(app.name) in this session has shown you "
                              + "(it may come from before the server restarted, or from another app). Use a ref from `look` or from a result, "
                              + "or name the target by role and label (@AXButton\"Save\")")
            }
        }

        let files = OperationContext.current?.files
        for path in contract.outputs { files?.register(path, desktop.fileStamp(path)) }
        // The snapshot the current program was planned on: its bare refs are numbered there, and a later round is shown
        // them by what they named in it.
        var plannedOn = run.planningSnapshot
        func accept(_ p: Program) -> Program {
            plannedOn = run.planningSnapshot
            // A file a plan checks counts only when written from now on, not because an older copy exists. Values the
            // caller supplied by name are filled in wherever the program is read; they never become part of it.
            for path in Self.filePaths(p.resolved(with: request.inputs)) { files?.register(path, desktop.fileStamp(path)) }
            return Self.anchored(p, in: run.planningSnapshot)
        }

        // Skill memory or plan.
        var program: Program
        var skill: Skill?
        var skillUse: SkillUse?
        let replanBudget = fixedProgram == nil ? maxReplans : 0
        if let fixedProgram {
            program = accept(fixedProgram)
        } else if let (s, params) = remembered {
            skill = s
            program = s.program
            program.params.merge(params) { _, new in new }
            program = accept(program)
            run.fingerprints = Dictionary(s.fingerprints.map { (Self.stepKey($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
            skillUse = SkillUse(template: s.template, replayed: true, learned: false)
            progress?("replaying skill \"\(s.template)\"")
        } else {
            guard let planned = await plan(run, observation: observation, failure: nil, previous: nil) else {
                return finish(run, .needsHelp, "the planner is unavailable or returned no valid plan", observation: compact(run))
            }
            program = accept(planned)
        }
        func continuing(_ next: Program) -> Program {
            // A check question an earlier plan wrote cannot be answered while the visual judge is unavailable: it would keep
            // the run from ever verifying, so only deterministic checks carry over (the caller's criterion always stays).
            var earlier = program.doneWhen
            if run.visualUnavailable, let parts = earlier?.parts {
                let kept = parts.filter { if case .check = $0 { return false }; return true }
                earlier = kept.isEmpty ? nil : kept.count == 1 ? kept[0] : .all(kept)
            }
            return accept(Program(template: program.template, params: program.params.merging(next.params) { _, n in n },
                                  steps: next.steps, handlers: next.handlers + program.handlers,
                                  doneWhen: Self.mergedDone(earlier, next.doneWhen), next: next.next))
        }
        func refreshObservation() async {
            if let (snap, text) = try? await run.measure(\.observeMs, { try await observe(run.app) }) {
                run.snapshot = snap
                run.planningSnapshot = snap
                run.stale = false
                observation = text
            }
        }
        func alreadyDone() -> String {
            let done = Self.readable(run.performed, fingerprints: run.fingerprints, params: program.params, now: run.planningSnapshot)
                .enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "; ")
            guard !done.isEmpty else { return "" }
            let circling = Self.circling(run.comparableDone).map { " The last of these was done \($0) times without the goal getting closer: reach it another way." } ?? ""
            return " Already done: \(done). Do not redo these.\(circling)"
        }

        // Execute with bounded recovery. A replan from a state no earlier plan started from follows progress (a menu or
        // dialog the last plan opened): up to `progressReplans` of those come on top of the budget for being stuck.
        var replans = 0
        var stuck = 0
        var planStates: Set<Int> = run.planningSnapshot.map { [Self.digest($0)] } ?? []
        func mayReplan() async -> Bool {
            guard replanBudget > 0, planner != nil, skill == nil, run.remainingMs > 1500,
                  replans < replanBudget + Self.progressReplans else { return false }
            await refreshObservation()
            let fresh = (run.planningSnapshot.map { planStates.insert(Self.digest($0)).inserted } ?? false) && Self.circling(run.comparableDone) == nil
            if !fresh {
                guard stuck < replanBudget else { return false }
                stuck += 1
            }
            replans += 1
            run.pass += 1
            return true
        }
        // Looking again after the screen changed is how the goal moves on, not a failure: a program stops where its next
        // steps depend on a screen it has not seen (`next:`), or the app reacts in a way it did not foresee, and the rest
        // is planned from the new screen. Rounds that leave the screen as an earlier plan saw it count as being stuck.
        var continuations = 0
        func mayContinue() async -> Bool {
            guard replanBudget > 0, planner != nil, skill == nil, run.remainingMs > 1500, continuations < Self.maxContinuations else { return false }
            await refreshObservation()
            let fresh = (run.planningSnapshot.map { planStates.insert(Self.digest($0)).inserted } ?? false) && Self.circling(run.comparableDone) == nil
            if !fresh {
                guard stuck < replanBudget else { return false }
                stuck += 1
            }
            continuations += 1
            run.pass += 1
            return true
        }
        func continueFromScreen(_ note: String, after step: Step?) async -> Bool {
            guard let next = await plan(run, observation: observation, failure: nil, previous: Self.described(program, in: plannedOn, now: run.planningSnapshot),
                                        continuation: note) else { return false }
            program = continuing(next)
            let completed = run.comparableDone
            let repeated = max(Self.restartedPrefix(program, completed: completed, inputs: request.inputs, planning: run.planningSnapshot),
                               step == nil ? 0 : Self.repeatedTail(program, completed: completed, failed: "", inputs: request.inputs, planning: run.planningSnapshot))
            if repeated > 0 {
                progress?("skipping \(repeated) planned step(s) that repeat work already done")
                program.steps.removeFirst(repeated)
            }
            return true
        }
        var verified = false
        var unresolved: [String] = []
        // Set when the planner's checks held but showed only a step on the way: the screen did not show the result
        // (`unconfirmed`), or could not be asked (`screenUnchecked`, why).
        var unconfirmed = false
        var screenUnchecked: String?
        while true {
            let resolvedProgram = program.resolved(with: request.inputs)
            // What a given value turns a step into is known only now: a key that names no key, path data that is none.
            let unfit = PlanDSL.stepIssues(resolvedProgram)
            var outcome = unfit.isEmpty ? await execute(resolvedProgram, source: program, run: run)
                : ExecOutcome.failed(step: resolvedProgram.steps.first ?? Step(id: 0, action: .wait), reason: "the program cannot run as written: " + unfit.prefix(3).joined(separator: "; "))
            // A program that stopped early may leave a key down; the next program is admitted as if none were held.
            if !target.held.isEmpty { await releaseHeld(target, app: run.app, delivery: request.delivery) }
            // A remembered procedure or a given program has no planner to continue with: an unforeseen reaction fails it.
            if case .checkpoint(let step, let reason) = outcome, skill != nil || replanBudget == 0 { outcome = .failed(step: step, reason: reason) }
            if case .cancelled(let step, let reason) = outcome { return cancelled(run, reason, at: step) }
            if case .failed = outcome, let reason = Self.cancellationReason() { return cancelled(run, reason) }
            switch outcome {
            case .cancelled:
                break
            case .gated(let step, let d) where d.refused:
                return finish(run, .needsHelp, "stopped before step \(step.id) (\(PlanDSL_describe(step))): \(d.reason)",
                              observation: compact(run), skill: skillUse)
            case .gated(let step, let d):
                return finish(run, .needsConfirmation, "stopped before a \(d.risk.rawValue) step",
                              pending: "step \(step.id) (\(PlanDSL_describe(step))): \(d.reason). Re-run with allow: [\"\(d.risk.rawValue)\"] to proceed.",
                              skill: skillUse)
            case .escalated(let step, let reason):
                return finish(run, .needsConfirmation, "the plan asked for a decision", observation: compact(run),
                              pending: "step \(step.id): \(reason)", skill: skillUse)
            case .userBusy(let step, let reason):
                return finish(run, .needsHelp, "paused at step \(step.id) because you were using the Mac (\(reason)); call again when you are done",
                              observation: compact(run), skill: skillUse)
            case .outOfTime(let step):
                return finish(run, .failed, "time budget of \(request.timeBudgetMs) ms ran out at step \(step.id)", observation: compact(run), skill: skillUse)
            case .outOfSteps(let step):
                return finish(run, .needsHelp, "the budget of \(request.maxSteps) steps is used up before step \(step.id) (\(PlanDSL_describe(step))); call again to continue, or allow more steps",
                              observation: compact(run), skill: skillUse)
            case .checkpoint(let step, let reason):
                guard await mayContinue() else {
                    return finish(run, .needsHelp, "step \(step.id) failed: \(reason)", observation: compact(run), skill: skillUse)
                }
                progress?("step \(step.id): the screen is not what the plan foresaw; looking at it again")
                let note = "At step \(step.id) (\(PlanDSL_describe(Self.described(step, in: plannedOn, now: run.planningSnapshot)))) the screen was not what the program foresaw: \(reason)."
                    + "\(alreadyDone()) Plan the next steps from the CURRENT observation."
                guard await continueFromScreen(note, after: step) else {
                    return finish(run, .needsHelp, "planning from the new screen failed after step \(step.id)", observation: compact(run), skill: skillUse)
                }
                continue
            case .failed(let step, let reason):
                if let s = skill {
                    // One failed guard may be a passing state of the app: the skill is kept for another try, but not
                    // offered again in this run.
                    memory?.recordGuardFailure(s.id, app: app)
                    run.failedProcedures.insert(s.template)
                    skill = nil
                    skillUse = SkillUse(template: s.template, replayed: false, learned: false)
                    // The replay changed the UI before failing: the new plan binds to a fresh observation (its refs number
                    // that view, not the old one) and is told what already took effect.
                    run.pass += 1
                    progress?("skill guard failed (\(reason)); planning afresh")
                    await refreshObservation()
                    let failure = "A remembered procedure failed at step \(step.id) (\(PlanDSL_describe(step))): \(reason).\(alreadyDone())"
                    guard let fresh = await plan(run, observation: observation, failure: failure, previous: nil) else {
                        return finish(run, .needsHelp, "skill replay failed and planning is unavailable", observation: compact(run))
                    }
                    program = continuing(fresh)
                    let restarted = Self.restartedPrefix(program, completed: run.comparableDone, inputs: request.inputs, planning: run.planningSnapshot)
                    if restarted > 0 { program.steps.removeFirst(restarted) }
                    continue
                }
                if Self.visualFailure(reason) { run.visualUnavailable = true }
                guard await mayReplan() else {
                    return finish(run, .needsHelp, "step \(step.id) failed: \(reason)", observation: compact(run), skill: skillUse)
                }
                progress?("step \(step.id) failed (\(reason)); replanning (\(replans)/\(replanBudget + Self.progressReplans), \(stuck) without progress)")
                let failure = "Step \(step.id) (\(PlanDSL_describe(Self.described(step, in: plannedOn, now: run.planningSnapshot)))) failed: \(reason).\(alreadyDone())"
                guard let next = await plan(run, observation: observation, failure: failure, previous: Self.described(program, in: plannedOn, now: run.planningSnapshot)) else {
                    return finish(run, .needsHelp, "replanning failed after: \(reason)", observation: compact(run), skill: skillUse)
                }
                program = continuing(next)
                let completed = run.comparableDone
                let restarted = max(Self.restartedPrefix(program, completed: completed, inputs: request.inputs, planning: run.planningSnapshot),
                                    Self.repeatedTail(program, completed: completed, failed: run.comparableAttempt(step), inputs: request.inputs,
                                                      planning: run.planningSnapshot))
                if restarted > 0 {
                    progress?("skipping \(restarted) replanned step(s) that repeat work already done")
                    program.steps.removeFirst(restarted)
                }
                continue
            case .completed:
                // A program that stops at a new screen continues there, unless the goal is already proven.
                let proven: Bool = await {
                    guard program.resolved(with: request.inputs).next != nil else { return false }
                    guard let c = Self.completion(program.resolved(with: request.inputs).doneWhen, contract: contract), Self.provesOutcome(c, contract: contract) else { return false }
                    return await waits.evaluate(c, app: run.app)
                }()
                if let remaining = program.resolved(with: request.inputs).next, !proven {
                    // The last step opened something (a dialog, a menu, a page): it is read once the app has settled.
                    _ = await run.measure(\.waitMs) { await waits.quiet(run.app, quietMs: 250, minMs: 100, maxMs: min(2500, Double(max(0, run.remainingMs)))) }
                    guard await mayContinue() else {
                        return finish(run, .needsHelp, "the steps ran, but the rest of the goal (\(remaining)) could not be planned within the run's budget",
                                      observation: compact(run), skill: skillUse)
                    }
                    progress?("looking at the new screen; still to do: \(remaining)")
                    let note = "The previous program ran to its end.\(alreadyDone()) Still to do: \(remaining). Plan the next steps from the CURRENT observation."
                    guard await continueFromScreen(note, after: nil) else {
                        return finish(run, .needsHelp, "planning from the new screen failed (still to do: \(remaining))", observation: compact(run), skill: skillUse)
                    }
                    continue
                }
            }
            // Verify: the plan's own checks and the goal's obligations, which no plan can drop.
            let done = program.resolved(with: request.inputs).doneWhen
            let criterion = Self.completion(done, contract: contract, styledBefore: await styleKept(run, done: done, contract: contract))
            if let criterion {
                // The last action's effects had their time in its own wait: once the app has gone quiet, an unmet check is
                // not waited out in full.
                var o = await run.measureWait {
                    await waits.wait(criterion, app: run.app, timeoutMs: min(4000, max(500, run.remainingMs)),
                                     settleMs: Self.awaitsWindow(criterion) ? nil : Self.completionSettleMs,
                                     since: run.lastActionEventMark, otherWindowSettleMs: Self.otherWindowSettleMs)
                }
                if let reason = Self.cancellationReason() { return cancelled(run, reason) }
                // The goal's own file must have been open, whatever else the checks and the screen show.
                let unopened = Self.unopenedInput(contract, titles: run.titlesSeen, initial: run.initialTitles ?? [])
                if let missing = unopened {
                    let earlier = o.satisfied ? nil : o.detail
                    o.satisfied = false
                    o.unobserved = false
                    o.detail = (earlier.map { $0 + "; " } ?? "") + "no window showed \((missing as NSString).lastPathComponent) during the run, so the document worked on is not the file the goal opens (\(missing)); open that file"
                }
                // A saved file proves the outcome only when nothing changed the document after it was written.
                if o.satisfied, let stale = Self.changedAfterSave(run.timeline, contract: contract, stamp: desktop.fileStamp) {
                    o.satisfied = false
                    o.unobserved = false
                    o.detail = ("\(stale.path) was written before step \(stale.step.id) (\(PlanDSL_describe(stale.step))) changed the document, so the file misses that change; save it again after the last change")
                }
                // A goal that replaces a text's content is done when a text shows exactly the new lines, not merely them.
                if o.satisfied, let lines = contract.replacement, let snap = try? await freshSnapshot(run), let shown = Self.replacementMissing(lines, in: snap) {
                    o.satisfied = false
                    o.unobserved = false
                    o.detail = "\(Self.notExactly); it shows \"\(Self.quoted(String(shown.prefix(160))))\""
                }
                // A planner cannot certify its own work: checks it wrote that only show where the run got (a window or
                // field that exists, text the run typed itself) are confirmed by asking the screen about the goal.
                unconfirmed = false
                screenUnchecked = nil
                if o.satisfied, fixedProgram == nil, !Self.asksForInformation(request.goal), Self.provesOutcome(criterion, contract: contract),
                   !Self.decidesOutcome(criterion, contract: contract, goal: request.goal, entered: run.enteredTexts) {
                    let seen = await run.measureWait {
                        await waits.wait(.check(Self.resultQuestion(request.goal)), app: run.app, timeoutMs: min(8000, max(1000, run.remainingMs)))
                    }
                    if let reason = Self.cancellationReason() { return cancelled(run, reason) }
                    if !seen.satisfied, checker == nil || seen.judgeUnavailable || seen.unobserved {
                        if seen.judgeUnavailable { run.visualUnavailable = true }
                        screenUnchecked = seen.detail ?? "no visual check is available"
                    } else if !seen.satisfied {
                        o.satisfied = false
                        o.detail = "\(Self.resultNotShown) (\(seen.detail ?? "no"))"
                        unconfirmed = true
                    }
                }
                // An information goal whose plan guessed the answer: the element it reads shows the real one.
                if !o.satisfied, unopened == nil, let shown = await shownAnswer(criterion, run: run, contract: contract) {
                    var r = finish(run, .succeeded, "the app shows \(shown); that is the answer (read from the screen; the plan had guessed another value)",
                                   observation: compact(run), skill: skillUse)
                    r.verification = .answerShown
                    return r
                }
                if !o.satisfied {
                    if o.judgeUnavailable || Self.visualFailure(o.detail ?? "") { run.visualUnavailable = true }
                    // A remembered procedure that ran to its end without proving the outcome (one learned when the app
                    // saved by itself) counts as a failed use, and the goal is planned afresh, as when its guard fails.
                    if let s = skill {
                        memory?.recordFailedReplay(s.id, app: app)
                        skill = nil
                        skillUse = SkillUse(template: s.template, replayed: false, learned: false)
                        run.pass += 1
                        progress?("skill replay not verified (\(o.detail ?? "\(criterion) not met")); planning afresh")
                        await refreshObservation()
                        let failure = "A remembered procedure ran but the goal is not verified (\(criterion) → \(o.detail ?? "not met")).\(alreadyDone()) Plan the remaining work only."
                        if let fresh = await plan(run, observation: observation, failure: failure, previous: nil) {
                            program = continuing(fresh)
                            continue
                        }
                    }
                    if await mayReplan() {
                        progress?("goal not verified (\(o.detail ?? "\(criterion) not met")); replanning")
                        let failure = unconfirmed
                            ? "All steps ran and their checks held (\(criterion)), but \(o.detail ?? Self.resultNotShown). Those checks show only a step on the way. Plan the remaining work only, and check the result itself."
                            : "All steps ran but the goal is not verified (\(criterion) → \(o.detail ?? "not met")).\(Self.unformattedHint(o.detail, contract: contract))\(Self.replacementHint(o.detail, contract: contract)) Plan the remaining work only."
                        if let next = await plan(run, observation: observation, failure: failure, previous: Self.described(program, in: plannedOn, now: run.planningSnapshot)) {
                            program = continuing(next)
                            continue
                        }
                    }
                    if let s = skill { memory?.recordUse(s.id, app: app, success: false) }
                    if unconfirmed {
                        // The look at the screen is an opinion, not a reading: the run is unproven rather than failed.
                        var r = finish(run, .needsHelp, "all \(run.records.count) step(s) ran and their checks held (\(criterion)), but \(o.detail ?? Self.resultNotShown); check what the app shows",
                                       observation: compact(run), skill: skillUse)
                        r.verification = .unverified
                        r.unresolved = [Self.resultShownDescription]
                        return r
                    }
                    if o.unobserved {
                        // What could not be read is no evidence against the outcome: the run is unproven, not failed.
                        var r = finish(run, .needsHelp, "the goal could not be verified: \(o.detail ?? "\(criterion) not met"); check what the app shows",
                                       observation: compact(run), skill: skillUse)
                        r.verification = .unverified
                        return r
                    }
                    return finish(run, .failed, "the goal could not be verified: \(o.detail ?? "\(criterion) not met")", observation: compact(run), skill: skillUse)
                }
            }
            // "Something changed", a closed dialog or a frontmost app prove no outcome (except for an activation goal):
            // such a run is reported unverified and never learned.
            verified = (criterion.map { Self.provesOutcome($0, contract: contract) } ?? false) && screenUnchecked == nil
            if let detail = screenUnchecked {
                unresolved = ["\(Self.resultShownDescription) (the checks held show only a step on the way, and the screen could not be checked: \(detail))"]
            } else if !verified {
                unresolved = contract.descriptions.isEmpty ? ["no completion check proves the goal's outcome"] : contract.descriptions
            }
            break
        }

        // Learn.
        // A run that had to work around a step whose effect was not the expected one may have done things twice;
        // only clean runs become skills.
        let clean: Bool = {
            guard let first = run.performed.firstIndex(where: { $0.unverified }) else { return true }
            let before = run.performed[...first].map { PlanDSL.serialize(Step(id: 0, action: $0.step.action, target: $0.step.target, to: $0.step.to,
                                                                           text: $0.step.text, menu: $0.step.menu)) }
            return !run.performed[(first + 1)...].contains { p in
                before.contains(PlanDSL.serialize(Step(id: 0, action: p.step.action, target: p.step.target, to: p.step.to, text: p.step.text, menu: p.step.menu)))
            }
        }()
        if let memory, verified, clean, fixedProgram == nil {
            if let s = skill {
                memory.recordUse(s.id, app: app, success: true)
                if s.version == nil { memory.markCurrent(s.id, app: app) }
            } else if !program.steps.isEmpty, let (template, fixed) = SkillMemory.learnTemplate(goal: request.goal, params: program.params,
                                                                                                    order: Self.parameterOrder(run.performed.map(\.step) + program.steps),
                                                                                                    appNames: SkillMemory.names(of: app)) {
                var generic = program
                generic.template = template
                generic.params = fixed
                generic.next = nil
                // Replay the steps that took effect across every pass (a replan continues earlier work, so its program
                // alone would start mid-way); an expectation that proved wrong is dropped.
                var fingerprints: [Int: Fingerprint] = [:]
                if !run.performed.isEmpty {
                    generic.steps = run.performed.enumerated().map { i, p in
                        var step = p.step
                        step.id = i + 1
                        if p.unverified { step.expect = nil }
                        if let fp = run.fingerprints[p.key] {
                            // An element named after a parameter value ("the folder Archive") is found by that parameter next
                            // time; its recorded names would only match the old value.
                            if step.target?.ref != nil, let param = Self.parameterNaming(fp, params: program.params, template: template) {
                                step.target = Target(role: fp.role, label: "{\(param)}")
                            } else {
                                fingerprints[i + 1] = fp
                            }
                        }
                        return Self.namingFiles(step, params: program.params, template: template)
                    }
                    run.fingerprints = fingerprints
                } else {
                    generic.steps = generic.steps.map { Self.namingFiles($0, params: program.params, template: template) }
                }
                generic.steps = generic.steps.map { Self.namingValues($0, params: program.params, template: template) }
                generic.handlers = generic.handlers.map { Handler(when: $0.when, steps: $0.steps.map { Self.namingValues($0, params: program.params, template: template) }) }
                generic.doneWhen = generic.doneWhen.map { Self.namingValues($0, params: program.params, template: template) }
                // A parameter's value still written out in what the procedure enters would be entered again for every
                // other goal it replays for: such a run teaches nothing.
                if Self.literalParameterValues(generic, params: program.params, template: template).isEmpty {
                    var skillRecord = Skill(id: UUID().uuidString.lowercased(), app: app.bundleId ?? app.name, appVersion: app.version,
                                            language: Self.language, template: template, program: generic, fingerprints: run.fingerprints,
                                            uses: 1, successes: 1, created: Date(), lastUsed: Date())
                    skillRecord.version = SkillMemory.currentVersion
                    memory.save(skillRecord)
                    skillUse = SkillUse(template: template, replayed: false, learned: true)
                }
            }
        } else if let memory, let s = skill, !verified {
            memory.recordUse(s.id, app: app, success: false)
        }

        target.app = run.app
        // An answer is read once the app has settled: results and definitions load after the last key.
        var shown: String?
        if Self.asksForInformation(request.goal) {
            _ = await run.measure(\.waitMs, { await waits.quiet(run.app, quietMs: 250, minMs: 100, maxMs: min(2000, Double(max(0, run.remainingMs)))) })
            shown = await shownText(run.app)
        }
        if !verified, fixedProgram != nil {
            // A caller-written program is done when its steps ran and its own checks held: the caller named no outcome
            // beyond them, and judges the result itself.
            let unobservable = run.records.filter { $0.outcome.hasPrefix("ok (not observable") }.count
            let held = unobservable == 0 ? "their checks held" : "their checks held, except \(unobservable) that could not be observed"
            var r = finish(run, .completed, "all \(run.records.count) step(s) ran and \(held); the program names no outcome that proves a result",
                           observation: shown, skill: skillUse)
            r.verification = .unverified
            return r
        }
        if !verified {
            var r = finish(run, .needsHelp, "all \(run.records.count) step(s) ran, but the outcome is unverified: \(unresolved.joined(separator: "; ")); check what the app shows",
                           observation: shown ?? compact(run), skill: skillUse)
            r.verification = .unverified
            r.unresolved = unresolved
            return r
        }
        // A question whose answer no check compared (only the steps that led there were checked) reports what the app
        // shows without claiming it is right.
        if Self.asksForInformation(request.goal), contract.isEmpty, !Self.checksAnswer(program.resolved(with: request.inputs).doneWhen, goal: request.goal) {
            var r = finish(run, .succeeded, "the steps ran and their checks held; the answer is what the app shows (read from the screen, not checked)",
                           observation: shown, skill: skillUse)
            r.verification = .answerShown
            return r
        }
        // A goal that asks for information gets what the app now shows, so the host needs no extra look.
        var r = finish(run, .succeeded, "goal completed in \(run.records.count) step(s)", observation: shown, skill: skillUse)
        r.verification = .verified
        return r
    }

    /// Nil when a text element of `snap` shows exactly `lines` (spacing aside); otherwise the text of the focused editor,
    /// or of the longest text, for the report.
    static func replacementMissing(_ lines: [String], in snap: Snapshot) -> String? {
        func collapse(_ s: String) -> String { Resolver.fold(s).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        let want = collapse(lines.joined(separator: "\n"))
        let texts = snap.elements.filter { WaitHub.textRoles.contains($0.role) }
        if texts.contains(where: { collapse($0.value ?? "") == want }) { return nil }
        let editor = texts.first(where: \.focused) ?? texts.max { ($0.value ?? "").count < ($1.value ?? "").count }
        return editor?.value ?? ""
    }

    /// How a text that is not yet exactly the requested lines is put right: in one write of all of it, then its formatting.
    static func replacementHint(_ detail: String?, contract: GoalContract) -> String {
        guard let detail, detail.contains(Self.notExactly), let lines = contract.replacement else { return "" }
        let text = lines.joined(separator: "\\n")
        return " Write all of the text in one step, set T \"\(text)\" on the text element, then select the line the goal formats and format it again."
    }

    static let notExactly = "the text is not exactly the requested lines"

    /// Whether a "replace?" dialog asks about a file the goal saves to that this run wrote itself: it did not exist when
    /// the run began and does now. Replacing it destroys nothing the person had. The dialog must name the file and its
    /// folder: a file of that name elsewhere is someone's.
    func replacesOwnOutput(_ dialogText: String?, contract: GoalContract?) -> Bool {
        guard let dialogText, let outputs = contract?.outputs, let files = OperationContext.current?.files else { return false }
        return outputs.contains { path in
            Self.namesFileAndFolder(dialogText, path) && { if case .some(.none) = files.baseline(path) { return true }; return false }()
                && desktop.fileStamp(path) != nil
        }
    }

    static func namesFileAndFolder(_ text: String, _ path: String) -> Bool {
        let expanded = (path as NSString).expandingTildeInPath as NSString
        let name = expanded.lastPathComponent, folder = (expanded.deletingLastPathComponent as NSString).lastPathComponent
        guard !name.isEmpty, !folder.isEmpty, text.contains(name) else { return false }
        let word = "(?<![\\p{L}\\p{N}._-])" + NSRegularExpression.escapedPattern(for: folder) + "(?![\\p{L}\\p{N}._-])"
        return text.replacingOccurrences(of: name, with: " ").range(of: word, options: .regularExpression) != nil
    }

    /// How a line the goal leaves unformatted is put right, when the check that failed is about it: the planner tends to
    /// format the named line again instead.
    static func unformattedHint(_ detail: String?, contract: GoalContract) -> String {
        guard let detail, let (text, traits) = (contract.unformatted ?? [:]).sorted(by: { $0.key < $1.key }).first(where: { detail.contains($0.key) }) else { return "" }
        return " The goal formats no part of \"\(text)\": select that text alone and turn off what it shows of \(traits.map { String($0.dropFirst()) }.joined(separator: ", "))."
    }

    /// The formatting of the text a goal formats part of, as the run found it: the focused text area, else the longest.
    func styleBefore(_ snap: Snapshot, app: AppRef) async -> (windowId: UInt32, style: TextStyle)? {
        let texts = snap.elements.filter { $0.role == "AXTextArea" && !($0.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let el = texts.first(where: \.focused) ?? texts.max(by: { ($0.value ?? "").count < ($1.value ?? "").count }),
              let id = el.windowRef.flatMap({ snap.window($0)?.windowId }), let value = el.value,
              let style = try? await desktop.textStyle(app, element: ElementHandle(snapshotId: snap.id, ref: el.ref), text: value) else { return nil }
        return (id, style)
    }

    /// The formatting the checked text already had before the run, when the plan's style check reads the window it was
    /// read in: lines the goal leaves alone may keep it. A new document has none of it.
    func styleKept(_ run: Run, done: Condition?, contract: GoalContract) async -> TextStyle? {
        guard contract.unformatted != nil, let before = run.styleBefore,
              let (target, text) = (done?.parts ?? []).lazy.compactMap({ part -> (Target, String)? in
                  if case .styled(let t?, let text, _) = part { return (t, text) }
                  return nil
              }).first,
              let snap = try? await currentSnapshot(run), let el = WaitHub.styleSubject(target, text: text, snap),
              el.windowRef.flatMap({ snap.window($0)?.windowId }) == before.windowId else { return nil }
        return before.style
    }

    /// The check that decides completion: the plan's completion check plus every obligation of the goal's contract.
    /// `styledBefore` is the formatting the text had before the run: a line the goal leaves alone may keep it.
    static func completion(_ done: Condition?, contract: GoalContract, styledBefore: TextStyle? = nil) -> Condition? {
        // A plan's check of a bare file name ("letter.rtf") means the output of that name the goal gives in full.
        var parts = (done?.parts ?? []).map { part -> Condition in
            guard case .fileExists(let p) = part, !p.contains("/"),
                  let full = contract.outputs.first(where: { ($0 as NSString).lastPathComponent == p }) else { return part }
            return .fileExists(full)
        }
        parts += contract.outputs.map { .fileExists($0) }
        for (path, texts) in (contract.contents ?? [:]).sorted(by: { $0.key < $1.key }) { parts += texts.map { .fileContains(path, $0) } }
        // Lines the goal formats no part of are read where the plan reads the formatted one: only an app that reports
        // text styles is asked, and a plan that checks by eye is not held to them.
        if let unformatted = contract.unformatted, let target = parts.lazy.compactMap({ part -> Target?? in
            if case .styled(let t, _, _) = part { return .some(t) }
            return nil
        }).first {
            for (text, traits) in unformatted.sorted(by: { $0.key < $1.key }) {
                let spread = traits.filter { !(styledBefore?.matches([String($0.dropFirst())]) ?? false) }
                if !spread.isEmpty { parts.append(.styled(target, text, spread)) }
            }
        }
        if let c = contract.criterion { parts.append(.check(c)) }
        if let a = contract.activation { parts.append(.frontmost(NSRegularExpression.escapedPattern(for: a))) }
        var seen = Set<Condition>()
        parts = parts.filter { seen.insert($0).inserted }
        if parts.isEmpty { return nil }
        return parts.count == 1 ? parts[0] : .all(parts)
    }

    /// A replan's completion check that keeps every earlier outcome check about a file, value, styled text or question
    /// unless the replan checks the same thing again; without a check of its own the earlier one stays.
    static func mergedDone(_ previous: Condition?, _ next: Condition?) -> Condition? {
        guard let next else { return previous }
        let new = next.parts
        let replaced = Set(new.compactMap(\.bindingSubject))
        let kept = (previous?.parts ?? []).filter { c in c.bindingSubject.map { !replaced.contains($0) } ?? false }
        var seen = Set<Condition>()
        let all = (kept + new).filter { seen.insert($0).inserted }
        return all.count == 1 ? all[0] : .all(all)
    }

    /// The program with every bare ref in its checks anchored to what it names in the snapshot the program was planned
    /// on, so later snapshots (numbered afresh) check that element, not whatever then carries the ref. Checks kept from an
    /// earlier plan keep their own anchors.
    static func anchored(_ p: Program, in s: Snapshot?) -> Program {
        guard let s else { return p }
        func anchor(_ t: Target) -> Target {
            guard t.anchor == nil, let ref = t.ref, t.role == nil, t.label == nil, t.identifier == nil else { return t }
            var t = t
            t.anchor = Resolver.anchor(ref, in: s)
            return t
        }
        func steps(_ ss: [Step]) -> [Step] { ss.map { var st = $0; st.expect = st.expect?.mapTargets(anchor); return st } }
        var p = p
        p.steps = steps(p.steps)
        p.handlers = p.handlers.map { Handler(when: $0.when.mapTargets(anchor), steps: steps($0.steps)) }
        p.doneWhen = p.doneWhen?.mapTargets(anchor)
        return p
    }

    /// The program as a planner working from a later snapshot can read it: refs are numbered afresh in every snapshot,
    /// so each bare ref is replaced by the role and name of what it named in `s`, the snapshot the program was planned
    /// on. A check keeps the anchor `anchored` gave it.
    static func described(_ p: Program, in s: Snapshot?, now: Snapshot? = nil) -> Program {
        var p = p
        p.steps = p.steps.map { described($0, in: s, now: now) }
        p.handlers = p.handlers.map { Handler(when: $0.when.mapTargets { named($0, in: s, now: now) }, steps: $0.steps.map { described($0, in: s, now: now) }) }
        p.doneWhen = p.doneWhen?.mapTargets { named($0, in: s, now: now) }
        return p
    }

    static func described(_ step: Step, in s: Snapshot?, now: Snapshot? = nil) -> Step {
        var step = step
        step.target = step.target.map { named($0, in: s, now: now) }
        step.to = step.to.map { named($0, in: s, now: now) }
        step.expect = step.expect?.mapTargets { named($0, in: s, now: now) }
        return step
    }

    static func named(_ t: Target, in s: Snapshot?, now: Snapshot? = nil) -> Target {
        guard let ref = t.ref, t.role == nil, t.label == nil, t.identifier == nil,
              case .element(let fp)? = t.anchor ?? s.flatMap({ Resolver.anchor(ref, in: $0) }) else { return t }
        return named(fp, relative: t.relative, now: now)
    }

    /// A cell's name is what it showed, which editing changes: it is told by its ref in `now`, the snapshot the
    /// planner reads, where that finds it.
    static func named(_ fp: Fingerprint, relative: ScreenPoint? = nil, now: Snapshot?) -> Target {
        if fp.row != nil, let now, let ref = Resolver.locate(.element(fp), ref: nil, in: now) {
            return Target(ref: ref, relative: relative)
        }
        return Target(role: fp.role, label: fp.item ?? fp.names.first { !$0.isEmpty }, relative: relative)
    }

    /// The refs a program names by themselves (`e12`, `w1`, the container of `e12@(0.3,0.6)`), in the order written.
    static func bareRefs(_ p: Program) -> [String] {
        var out: [String] = []
        func note(_ t: Target?) {
            guard let t, let ref = (t.relative == nil ? t : t.container).ref, t.role == nil, t.label == nil, t.identifier == nil,
                  !out.contains(ref) else { return }
            out.append(ref)
        }
        func note(_ c: Condition?) { _ = c?.mapTargets { note($0); return $0 } }
        func note(_ steps: [Step]) { for s in steps { note(s.target); note(s.to); note(s.expect) } }
        note(p.steps)
        for h in p.handlers { note(h.when); note(h.steps) }
        note(p.doneWhen)
        return out
    }

    /// Paths of every file check in a program.
    static func filePaths(_ p: Program) -> [String] {
        func paths(_ c: Condition?) -> [String] {
            guard let c else { return [] }
            return c.parts.compactMap { part in
                switch part {
                case .fileExists(let path), .fileContains(let path, _): return path
                default: return nil
                }
            }
        }
        return paths(p.doneWhen) + p.steps.flatMap { paths($0.expect) } + p.handlers.flatMap { paths($0.when) + $0.steps.flatMap { paths($0.expect) } }
    }

    /// A skill saved before outcome contracts is replayed only if its completion check proves an outcome.
    /// Nor is one that checks none of the formatting `goal` names on the text itself: what it remembers as done
    /// may be a button that showed "on".
    static func trustedForReplay(_ s: Skill, contract: GoalContract, goal: String = "") -> Bool {
        let proves = s.program.doneWhen.map { provesOutcome($0, contract: contract) } ?? false
        return (s.version != nil || proves) && PlanScore.uncheckedFormats(s.program, goal: goal).isEmpty
    }

    /// Parameter names in order of first use in the steps.
    static func parameterOrder(_ steps: [Step]) -> [String] {
        var order: [String] = []
        let re = try! NSRegularExpression(pattern: #"\{([A-Za-z_][A-Za-z0-9_]*)\}"#)
        for step in steps {
            let text = PlanDSL.serialize(step)
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let r = Range(m.range(at: 1), in: text), !order.contains(String(text[r])) { order.append(String(text[r])) }
            }
        }
        return order
    }

    /// Steps whose action took effect, including those whose expectation was unmet although the app reacted.
    static func performed(_ records: [StepRecord]) -> [StepRecord] { records.filter(tookEffect) }

    static func tookEffect(_ r: StepRecord) -> Bool { r.outcome == "ok" || r.outcome.hasPrefix("ok (") || r.outcome.hasPrefix("unverified") }

    /// What the elements show that an information goal's failing checks read, when every failing check compares a
    /// guessed answer (a value the goal does not state); nil otherwise.
    func shownAnswer(_ c: Condition, run: Run, contract: GoalContract) async -> String? {
        guard Self.asksForInformation(run.request.goal), contract.isEmpty else { return nil }
        // Words of three letters or more and numbers: an expected value built from the goal's own ("3 x Atlas") is a
        // prediction the actions should have made true, not a guess about something unknown.
        func tokens(_ s: String) -> Set<String> {
            Set(Resolver.fold(s).split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 || $0.allSatisfy(\.isNumber) })
        }
        let goal = tokens(run.request.goal)
        var shown: [String] = []
        for part in c.parts {
            if await waits.evaluate(part, app: run.app) { continue }
            // Only an element the plan saw (a ref) is read: a guessed label may find another text.
            guard case .valueEquals(let t, let v) = part, t.ref != nil, tokens(v).isDisjoint(with: goal), let snap = try? await freshSnapshot(run) else { return nil }
            // A label that is the value display ("160 x 120 (…)" then, "123 x 77 (…)" now) no longer matches its anchor's
            // name: the element at the same ref and role is the one read.
            let sameRef: UIElement? = {
                guard case .element(let fp)? = t.anchor, let ref = t.ref, let el = snap.element(ref), el.role == fp.role else { return nil }
                return el
            }()
            guard let el = WaitHub.firstElement(t, snap) ?? sameRef,
                  let text = el.value.flatMap({ $0.isEmpty ? nil : $0 }) ?? el.label else { return nil }
            // After the run entered something, what the element showed before is no answer it produced (a display
            // cleared again). A goal that only reads may find its answer shown from the start.
            if run.performed.contains(where: { [.type, .paste, .set].contains($0.step.action) }),
               let first = run.initialSnapshot, let was = Resolver.find(Resolver.fingerprint(of: el, in: snap), in: first),
               Resolver.fold(was.value.flatMap({ $0.isEmpty ? nil : $0 }) ?? was.label ?? "") == Resolver.fold(text) { return nil }
            shown.append(text)
        }
        return shown.isEmpty ? nil : shown.joined(separator: "; ")
    }

    /// A check only the input's effect can make true (a value, a window or element appearing or going, a file), as
    /// opposed to one about the screen in general.
    static func provesEffect(_ c: Condition) -> Bool {
        switch c {
        case .valueEquals, .contains, .windowAppears, .windowGone, .exists, .gone, .fileExists, .fileContains, .styled, .focused: return true
        case .all(let cs): return cs.contains(where: provesEffect)
        default: return false
        }
    }

    /// Whether a met expectation shows that all of the step's input was handled: some part of it that only the input's
    /// effect makes true did not hold on `before`, the screen the step started from (a field that already had focus proves
    /// nothing). Typed text is many keystrokes, so only a part showing the whole text counts for it; a drag or drawing is
    /// a stream of events whose first effects show long before its last one is handled.
    static func showsInputHandled(_ e: Condition, step: Step, before: Snapshot, filesBefore: [String: FileStamp],
                                  stamp: (String) -> FileStamp?) -> Bool {
        guard ![.drag, .draw].contains(step.action) else { return false }
        return showsEffect(e, step: step, before: before, filesBefore: filesBefore, stamp: stamp)
    }

    /// Whether a met expectation shows the step's effect: some part of it that only the input's effect makes true did
    /// not hold on `before` (typed text counts only as a part showing the whole text). Without `focusCounts`, focus
    /// checks are left out: bringing an app to the front for real input moves its focus by itself.
    static func showsEffect(_ e: Condition, step: Step, before: Snapshot, filesBefore: [String: FileStamp],
                            stamp: (String) -> FileStamp?, focusCounts: Bool = true) -> Bool {
        func flat(_ s: String) -> String { WaitHub.oneLine(Resolver.fold(s)) }
        let typed: String? = [.type, .set].contains(step.action) ? flat(step.text ?? "") : nil
        if typed?.isEmpty == true { return false }
        return e.parts.contains { part in
            guard provesEffect(part) else { return false }
            if !focusCounts, case .focused = part { return false }
            if let typed {
                let shown: String? = {
                    switch part {
                    case .valueEquals(_, let v), .contains(_, let v), .styled(_, let v, _), .fileContains(_, let v): return v
                    default: return nil
                    }
                }()
                guard let shown, flat(shown).contains(typed) else { return false }
            }
            switch part {
            case .fileExists(let path), .fileContains(let path, _):
                return stamp(path) != filesBefore[path]
            case .windowAppears, .windowGone:
                return !WaitHub.windowHolds(part, before)
            case .styled(_, let text, _):
                // A toggle whose style already showed is skipped before it acts; typed text that was not there is new.
                return typed == nil || !WaitHub.show(before.elements, text)
            case .exists(let t), .gone(let t):
                return t.mark == nil && !WaitHub.evaluateElements(part, before)
            default:
                return !WaitHub.evaluateElements(part, before)
            }
        }
    }

    /// The first step that started after a goal output was last written and changed the document (typing, a command, a
    /// drag; not confirming or closing a dialog or window, or saving): the file does not contain its effect.
    static func changedAfterSave(_ timeline: [(step: Step, started: Date, inPanel: Bool)], contract: GoalContract,
                                 stamp: (String) -> FileStamp?) -> (path: String, step: Step)? {
        for path in contract.outputs {
            guard let written = stamp(path)?.modified else { continue }
            if let later = timeline.first(where: { $0.started > written && !$0.inPanel && changesDocument($0.step) }) { return (path, later.step) }
        }
        return nil
    }

    /// A native file panel takes the input in front of the document: what a step enters there (another file's path,
    /// its format) does not edit the document. Other sheets and dialogs (cell formats, page setup) do edit it.
    static func panelInFront(_ snap: Snapshot) -> Bool {
        snap.elements.contains { $0.identifier == "saveAsNameTextField" || $0.identifier.map(SystemDialogs.savePanelIdentifiers.contains) == true }
            || SystemDialogs.openPanelWindow(in: snap) != nil
    }

    /// A file the goal opens whose name no window title showed during the run.
    static func unopenedInput(_ contract: GoalContract, titles: Set<String>, initial: Set<String> = []) -> String? {
        // A document already open with unsaved changes when the run began holds more than the file does.
        let edited = #"(\*\s*$|\*\s|•|—\s*(edited|bearbeitet)|–\s*(edited|bearbeitet))"#
        let shown = titles.filter { !(initial.contains($0) && $0.range(of: edited, options: [.regularExpression, .caseInsensitive]) != nil) }.map(Resolver.fold)
        return (contract.inputs ?? []).first { path in
            let name = Resolver.fold((path as NSString).lastPathComponent)
            let stem = Resolver.fold(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
            return !shown.contains { $0.contains(name) || (stem.count >= 3 && $0.range(of: "(^|[^\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: stem) + "([^\\p{L}\\p{N}]|$)", options: .regularExpression) != nil) }
        }
    }

    static func changesDocument(_ s: Step) -> Bool {
        let leave = UIWords.groups.filter { ["save", "save as", "export", "done", "close", "cancel", "ok", "don't save"].contains($0[0]) }.flatMap { $0 }
        func leaves(_ name: String?) -> Bool {
            guard let name = name.map(Resolver.fold), !name.isEmpty else { return false }
            return UIWords.confirms(name) || leave.contains { name.hasPrefix(Resolver.fold($0)) }
        }
        switch s.action {
        case .type, .set, .drag, .dclick, .select, .draw, .paste:
            return true
        case .keydown:
            // Holding a modifier changes nothing by itself; any other key held down is typed.
            guard let k = s.text.flatMap(KeyCombo.init(parsing:)), modifier(named: k.key) == nil else { return false }
            return changesDocument(Step(id: s.id, action: .key, text: s.text))
        case .press, .click:
            return !(leaves(s.target?.label) || leaves(s.target?.text))
        case .menu:
            return !leaves(s.menu?.last)
        case .key:
            guard let k = s.text.flatMap(KeyCombo.init(parsing:)) else { return false }
            if k.modifiers.isEmpty { return !["return", "enter", "escape", "tab"].contains(k.key.lowercased()) }
            return !(k.modifiers.contains(.command) && ["s", "w"].contains(k.key.lowercased()))
        default:
            return false
        }
    }

    /// What earlier steps did, in words a plan made from a later screen can follow: a ref names an element of an old
    /// snapshot, so it is replaced by the role and name of the element it acted on.
    static func readable(_ performed: [(step: Step, key: Int, unverified: Bool)], fingerprints: [Int: Fingerprint], params: [String: String],
                         now: Snapshot? = nil) -> [String] {
        performed.map { p in
            var step = p.step.substituting(params)
            if step.target?.ref != nil, let fp = fingerprints[p.key] { step.target = named(fp, now: now) }
            return PlanDSL_describe(step)
        }
    }

    /// A target whose spelling does not say what it names in another snapshot: a ref (numbered afresh by every snapshot),
    /// a visual mark or a point.
    static func needsIdentity(_ t: Target) -> Bool { t.ref != nil || t.mark != nil || t.point != nil || t.relative != nil }

    /// What an element is across snapshots: its role, names, identifier, item, window and place in that window. The
    /// window is its window-server id where known (a title changes as the document is edited).
    static func identity(_ el: UIElement, in snap: Snapshot) -> String {
        let fp = Resolver.fingerprint(of: el, in: snap)
        let window = el.windowRef.flatMap { snap.window($0) }.map(identity) ?? ""
        let frame = fp.relativeFrame.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded())),\(Int($0.width.rounded())),\(Int($0.height.rounded()))" } ?? ""
        let names = fp.row.flatMap { row in fp.column.map { "cell \(row),\($0)" } } ?? fp.names.joined(separator: "|")
        return ["element", fp.role, names, fp.identifier ?? "", fp.item ?? "", window, frame].joined(separator: "\u{1F}")
    }

    static func identity(_ w: WindowInfo) -> String {
        ["window", w.windowId.map(String.init) ?? Resolver.titleStem(w.title)].joined(separator: "\u{1F}")
    }

    /// What a target names in the snapshot a program was planned on: a bare ref's element or window, or the one
    /// element a role and label find there without a close second. Nil for a mark, a point, or what is not there.
    static func subject(_ t: Target, in snap: Snapshot?) -> String? {
        guard let snap, t.mark == nil, t.point == nil, t.relative == nil, t.text == nil else { return nil }
        if let ref = t.ref {
            if let el = snap.element(ref) { return identity(el, in: snap) }
            return snap.window(ref).map(identity)
        }
        guard t.role != nil || t.label != nil || t.identifier != nil else { return nil }
        let ranked = Resolver.candidates(for: t, in: snap)
        guard let best = ranked.first, ranked.dropFirst().first.map({ best.score - $0.score >= Resolver.margin }) ?? true else { return nil }
        return identity(best.element, in: snap)
    }

    /// A step as the repeat checks compare it: a target whose identity is known is written as what it names (`target`,
    /// `destination`), so a ref of a new snapshot never passes for the element an old one numbered alike, and a step a
    /// later round wrote by role and label is the step an earlier round wrote by ref. Nil when a target that
    /// `needsIdentity` has none; a label without one is compared as written.
    static func comparable(_ step: Step, target: String?, destination: String?) -> String? {
        var s = step
        if let t = s.target {
            if let target { s.target = Target(label: target) } else if needsIdentity(t) { return nil }
        }
        if let t = s.to {
            if let destination { s.to = Target(label: destination) } else if needsIdentity(t) { return nil }
        }
        return PlanDSL_describe(s)
    }

    /// The program's steps as `comparable` writes them, their refs read in `planning`; a step that cannot be identified
    /// gets a form nothing else has.
    static func comparableSteps(_ program: Program, inputs: [String: String], planning: Snapshot?) -> [String] {
        program.resolved(with: inputs).steps.enumerated().map { i, step in
            comparable(step, target: step.target.flatMap { subject($0, in: planning) }, destination: step.to.flatMap { subject($0, in: planning) })
                ?? "\u{2}unidentified planned step \(i)"
        }
    }

    /// A replan sometimes resumes by repeating the steps that just succeeded (creating the same item twice):
    /// those leading steps would duplicate their effects. A repeat of the failed step itself is a retry and is kept.
    /// `completed` and `failed` are written by `comparable`; `planning` is the snapshot the program's refs number.
    static func repeatedTail(_ program: Program, completed: [String], failed: String, inputs: [String: String] = [:], planning: Snapshot? = nil) -> Int {
        let steps = comparableSteps(program, inputs: inputs, planning: planning)
        guard let first = steps.first, first != failed else { return 0 }
        for k in stride(from: min(completed.count, steps.count - 1), through: 1, by: -1) where Array(steps[..<k]) == Array(completed.suffix(k)) {
            return k
        }
        return 0
    }

    /// A replan sometimes starts the goal over ("new document", the same typing). The leading steps that repeat, in
    /// order, the steps this run already completed would duplicate their effects, so they are skipped.
    static func restartedPrefix(_ program: Program, completed: [String], inputs: [String: String] = [:], planning: Snapshot? = nil) -> Int {
        let steps = comparableSteps(program, inputs: inputs, planning: planning)
        var n = 0
        while n < steps.count, n < completed.count, steps[n] == completed[n] { n += 1 }
        return n == steps.count ? 0 : n
    }

    func ms(_ t: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6 }

    /// Keyboard focus on a large surface that is neither a text input nor a control (a document surface or preview).
    static func focusIsNonTextSurface(_ snap: Snapshot) -> Bool {
        guard let ref = snap.focusedRef, let el = snap.element(ref), let f = el.frame else { return false }
        let text: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXIncrementor", "AXSecureTextField", "AXWebArea"]
        if text.contains(el.role) || UIElement.interactiveRoles.contains(el.role) { return false }
        guard let w = el.windowRef.flatMap({ snap.window($0) })?.frame, w.width > 0, w.height > 0 else { return false }
        return f.width * f.height >= 0.4 * w.width * w.height
    }

    static func onlyFrontmost(_ c: Condition) -> Bool {
        switch c {
        case .frontmost: return true
        case .all(let cs): return cs.allSatisfy(onlyFrontmost)
        default: return false
        }
    }

    /// Whether a satisfied condition is evidence of the outcome. A UI change, a closed dialog or the app being in front are
    /// reactions, except that being in front is the whole outcome of an activation goal.
    static func provesOutcome(_ c: Condition, contract: GoalContract = GoalContract()) -> Bool {
        switch c {
        case .regionChanged, .windowGone: return false
        case .frontmost: return contract.activation != nil
        case .all(let cs): return cs.contains { provesOutcome($0, contract: contract) }
        default: return true
        }
    }

    /// Whether a satisfied completion check shows the goal's result by itself, not only where the run got. A file written,
    /// formatting or a colour read, the goal's own obligations, a control's value and text the goal names are results.
    /// A window, element or focus that exists, the planner's own visual question, a value that names its own element, and
    /// text the run entered itself (unless the goal asks for that text to be entered) are steps on the way.
    static func decidesOutcome(_ c: Condition, contract: GoalContract, goal: String, entered: [String]) -> Bool {
        if contract.replacement != nil { return true }
        func collapse(_ s: String) -> String { Resolver.fold(s).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
        let wanted = collapse(goal)
        func names(_ text: String, in haystack: String) -> Bool {
            !text.isEmpty && haystack.range(of: "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: text) + "(?![\\p{L}\\p{N}])",
                                            options: .regularExpression) != nil
        }
        let asksToEnter = entering.firstMatch(in: goal, range: NSRange(location: 0, length: (goal as NSString).length)) != nil
        func ownEntry(_ value: String) -> Bool {
            let v = collapse(value)
            guard !v.isEmpty, entered.map(collapse).contains(where: { $0 == v || (v.count >= 4 && names(v, in: $0)) }) else { return false }
            return !(asksToEnter && names(v, in: wanted))
        }
        return c.parts.contains { part in
            switch part {
            case .fileExists, .fileContains, .styled, .colorIs: return true
            case .check(let q): return q == contract.criterion
            case .frontmost: return contract.activation != nil
            case .valueEquals(let t, let v): return !ownEntry(v) && t.label.map { collapse($0) != collapse(v) } ?? true
            case .contains(_, let v): return names(collapse(v), in: wanted) && !ownEntry(v)
            default: return false
            }
        }
    }

    /// Words of a goal that asks for text to be entered: "type …", "a new note with …".
    static let entering = try! NSRegularExpression(
        pattern: #"(?i)\b(type|typed|typing|enter|write|input|fill|paste|insert|put|add|set|change|rename|replace|with|tippe\w*|schreib\w*|eingeben|gib|füge\w*|trage\w*|ändere\w*|benenne\w*|ersetze\w*|mit)\b"#)

    /// The question the screen is asked when the planner's checks show only a step on the way.
    static func resultQuestion(_ goal: String) -> String {
        let task = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        return "The task is: \"\(task.count > 400 ? String(task.prefix(400)) + "…" : task)\". Does this window show the result the task asks for, already achieved? A step on the way to it (a search typed, a pane or an app opened) is not the result."
    }

    static let resultNotShown = "the screen does not show the goal's result"
    static let resultShownDescription = "the screen shows the goal's result"

    /// Whether a completion check compares an answer: a value the goal itself does not contain (a computed result).
    static func checksAnswer(_ done: Condition?, goal: String) -> Bool {
        let g = Resolver.fold(goal)
        return (done?.parts ?? []).contains { part in
            if case .valueEquals(_, let v) = part { return !Resolver.fold(v).isEmpty && !g.contains(Resolver.fold(v)) }
            return false
        }
    }

    /// Whether the goal asks for something the app shows. Quoted text is what the goal types or names, never its request;
    /// "report" asks only as a verb ("report the total", "…, then report back"), not as a noun ("the quarterly report").
    public static func asksForInformation(_ goal: String) -> Bool {
        let text = goal.replacingOccurrences(of: #""[^"\n]*"|“[^”\n]*”|„[^“\n]*“|‘[^’\n]*’|(?<![\p{L}\d])'[^'\n]*'(?![\p{L}\d])"#, with: " ",
                                             options: .regularExpression)
        let asks = #"\b(tell me|what is|what's|what are|how many|how much|read (out|me)|show me|sag mir|nenne|wie viel|wie viele|was ist|teile mir)\b|\?"#
        let reports = #"(^|[.;:!?]\s*|\b(and|then)\s+)report\b|\breport\s+(back|to me|the|its|their|it|them|how|what|which|whether|who|where|when|why)\b"#
        return [asks, reports].contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }

    /// The texts the focused window shows (labels and values of static texts), compact enough to quote back.
    func shownText(_ app: AppRef) async -> String? {
        guard let snap = try? await desktop.snapshot(app, options: SnapshotOptions(allWindows: false)) else { return nil }
        var seen = Set<String>()
        let texts = snap.elements.filter { ["AXStaticText", "AXTextField", "AXTextArea"].contains($0.role) }
            .compactMap { ($0.value ?? $0.title)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .map { String($0.unicodeScalars.filter { !"\u{200E}\u{200F}".unicodeScalars.contains($0) }) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !texts.isEmpty else { return nil }
        // Where the answer is shown: the window by title and place, and whether it can be seen at all.
        var out = ""
        if let w = snap.windows.first(where: \.isFocused) ?? snap.windows.first {
            let place: String = w.frame.map { " at \($0.compact)" } ?? ""
            var state = ""
            if w.placement == .hidden { state = " (not shown while the app is in the background)" }
            if w.placement == .otherSpace { state = " (on another Space)" }
            out = "in window \"\(w.title)\"\(place)\(state), "
        }
        out += "the app shows: "
        for t in texts.prefix(40) {
            let quoted = "\"" + String(t.prefix(200)) + "\""
            if out.count + quoted.count > 1200 { break }
            out += (out.hasSuffix(": ") ? "" : ", ") + quoted
        }
        return out
    }

    func compact(_ run: Run) -> String? {
        guard let snap = run.snapshot else { return nil }
        var r = renderer
        r.tokenBudget = 1200
        r.menuTokenBudget = 0
        return r.render(snap, language: Self.language)
    }

    func plan(_ run: Run, observation: String, failure: String?, previous: Program?, continuation: String? = nil) async -> Program? {
        guard let planner else { return nil }
        run.progress?(failure != nil ? "replanning" : continuation != nil ? "planning the next steps" : "planning")
        run.timing.planningRounds += 1
        OperationContext.current?.requests.round = run.timing.planningRounds
        defer { OperationContext.current?.requests.round = 0 }
        do {
            let request = PlanRequest(goal: run.request.goal, observation: observation, failure: failure, previous: previous,
                                      sessionId: sessionId, procedures: procedures(for: run.app).filter { !run.failedProcedures.contains($0) }, contract: run.contract,
                                      visualUnavailable: run.visualUnavailable || (grounder == nil && checker == nil),
                                      done: Self.performed(run.records).map(\.description), continuation: continuation,
                                      remainingMs: run.remainingMs,
                                      inputs: run.request.inputs.sorted { $0.key < $1.key }.map { Self.inputPreview($0.key, $0.value) })
            let r = try await run.measure(\.planMs) { try await planner.plan(request) }
            for u in r.usage { run.timing.add(u, planning: true) }
            return r.program
        } catch {
            run.progress?("planner error: \(error)")
            return nil
        }
    }

    /// A named input as the planner sees it: its name first, then the beginning of its first line and its size (never
    /// the whole value).
    static func inputPreview(_ name: String, _ value: String) -> String {
        let lines = value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let first = String(lines.first ?? "")
        let head = first.prefix(80).replacingOccurrences(of: "\t", with: "\\t")
        let more = first.count > 80 || lines.count > 1
        let size = lines.count > 1 ? "\(lines.count) lines" : "\(value.count) characters"
        return "\(name) = \(head)\(more ? "…" : "") (\(size))"
    }

    // MARK: Execution

    /// Waits until the app has handled keyboard/mouse input still queued from earlier steps, so a check of where focus is
    /// sees the state that input produced (a click into a field is focused only once the app processed it).
    /// The longest text waits for a field to take the keyboard after a step that may open one.
    static let textFocusMs = 700.0

    /// A command, Return or Escape may open the field the next text is meant for (a new folder's name, a find bar, a
    /// cell's editor), and apps open it a moment after they report the command's first effect.
    static func mayOpenField(_ step: Step) -> Bool {
        if isCommand(step) { return true }
        guard step.action == .key, let c = step.text.flatMap(KeyCombo.init(parsing:)), c.modifiers.isEmpty else { return false }
        return ["return", "enter", "keypadenter", "escape", "f2"].contains(c.key)
    }

    /// Text without a target, typed right after a step that may open a field, waits until a text input has the
    /// keyboard: sent sooner, its first letters go to whatever had it before (a file list, where they select by name).
    /// Where no field comes within `textFocusMs`, the text is typed as written.
    func awaitTextFocus(_ run: Run) async {
        let start = DispatchTime.now()
        await waits.listen(run.app)
        while Self.cancellationReason() == nil {
            let seen = waits.events(run.app)
            if let focused = await desktop.focusedElement(run.app), Self.isTextInput(focused) { return }
            let left = min(Self.textFocusMs, Double(run.remainingMs)) - ms(start)
            if left <= 0 { return }
            _ = await run.measure(\.waitMs) { await self.waits.wake(run.app, after: seen, withinMs: min(left, 120)) }
        }
    }

    /// The app once it has taken in a file opened through a panel: what the file brings up (an import dialog) shows a
    /// moment after the panel closes.
    func afterOpening(_ run: Run) async -> Snapshot? {
        if let mark = run.lastActionEventMark {
            _ = await run.measure(\.waitMs) { await self.waits.quiet(run.app, since: mark, quietMs: 150, minMs: 150, firstEventMs: 300, maxMs: 700) }
        }
        return try? await freshSnapshot(run)
    }

    func settleInput(_ run: Run) async {
        guard run.pendingInput else { return }
        _ = await run.measure(\.waitMs) { await waits.quiet(run.app, since: run.inputEventMark) }
        run.pendingInput = false
    }

    /// Whether the element now shows `value`, read from a fresh snapshot (nil when the element cannot be found again).
    /// Some toolkits echo a written value back through accessibility without applying it (Qt spin boxes).
    func valueTook(_ fp: Fingerprint?, _ value: String, run: Run, since mark: Int) async throws -> Bool? {
        guard let fp else { return nil }
        _ = await waits.quiet(run.app, since: mark)
        let snap = try await freshSnapshot(run)
        guard let now = Resolver.find(fp, in: snap) else { return nil }
        run.lastShownValue = now.value
        return WaitHub.shows(now.value, value)
    }

    /// Focus moves with input that the run's cached snapshot predates.
    func freshSnapshot(_ run: Run) async throws -> Snapshot {
        run.stale = true
        return try await currentSnapshot(run)
    }

    func currentSnapshot(_ run: Run) async throws -> Snapshot {
        if !run.stale, let s = run.snapshot { return s }
        let mark = waits.events(run.app)
        var s = try await run.measure(\.observeMs) { try await desktop.snapshot(run.app, options: SnapshotOptions()) }
        run.snapshotMark = mark
        run.snapshotFromWait = false
        visibleText.apply(&s)
        run.titlesSeen.formUnion(s.windows.map(\.title))
        if run.initialTitles == nil { run.initialTitles = Set(s.windows.map(\.title)) }
        run.snapshot = s
        run.stale = false
        return s
    }

    /// `keyBase` separates fingerprint keys of handler steps from the main program's step ids.
    /// Acts that reach the app through accessibility, or may: they must not overtake keyboard and pointer events the
    /// app has not handled yet.
    static let overtakesInput: Set<StepAction> = [.press, .menu, .set, .focus, .type, .select, .paste]
    /// Acts that reach the app as events in its queue.
    static let queuedInput: Set<StepAction> = [.key, .keydown, .keyup, .click, .dclick, .rclick, .drag, .draw, .scroll]

    /// The key of a step within its program and pass. Numbers up to 999 are their own key; handler steps take the
    /// thousands above them, so a longer program's steps (1000 and up) are keyed past the handlers.
    static func stepKey(_ id: Int) -> Int { id < 1_000 ? id : 60_000 + id }

    func execute(_ program: Program, source: Program? = nil, run: Run, keyBase: Int = 0) async -> ExecOutcome {
        let keyBase = keyBase + run.pass * 100_000
        func note(_ index: Int, unverified: Bool) {
            guard let source, index < source.steps.count else { return }
            run.performed.append((source.steps[index], keyBase + Self.stepKey(program.steps[index].id), unverified))
        }
        var index = 0
        var handled = Set<Int>()
        while index < program.steps.count {
            let step = program.steps[index]
            if let reason = Self.cancellationReason() { return .cancelled(step: step, reason: reason) }
            if run.remainingMs <= 0 { return .outOfTime(step: step) }
            if run.records.count >= run.request.maxSteps { return .outOfSteps(step: step) }
            // Predicted interruptions that are already on screen run first.
            for (hi, h) in program.handlers.enumerated() where !handled.contains(hi) && h.when.isDeterministic && !WaitHub.needsElements(h.when)
                && Self.handlerApplies(h) {
                if await waits.evaluate(h.when, app: run.app) {
                    handled.insert(hi)
                    let sub = await execute(Program(steps: h.steps), run: run, keyBase: keyBase - run.pass * 100_000 + (hi + 1) * 1000)
                    if case .completed = sub { continue }
                    return sub
                }
            }
            run.progress?("step \(step.id)/\(program.steps.count): \(PlanDSL_describe(step))")
            run.nextStep = index + 1 < program.steps.count ? program.steps[index + 1] : nil
            if step.action == .escalate { return .escalated(step: step, reason: step.text ?? "decision needed") }
            if step.action == .call {
                let sub = await callProcedure(step, run: run)
                guard case .completed = sub else { return sub }
                index += 1
                continue
            }
            // The executor opens a file from an open panel itself: a Return the plan sends to confirm that panel would
            // land in the opened document instead.
            if run.openedThroughPanel {
                run.openedThroughPanel = false
                if Self.confirmsPanel(step), let snap = await afterOpening(run), SystemDialogs.openPanelWindow(in: snap) == nil,
                   Resolver.blockingDialog(snap) == nil,
                   // A press names its button: one that is there (a dialog the opened file brought up) is pressed.
                   step.action == .key || step.target.map({ Resolver.candidates(for: $0, in: snap).isEmpty }) ?? true {
                    // The panel and its field are gone: a check of the typed path waiting for this key has nothing left to read.
                    run.deferredCheck = nil
                    let t0 = DispatchTime.now()
                    // What the step expects of the opened file (its window) is still waited for.
                    var unmet: String?
                    if let e = step.expect {
                        let o = await run.measureWait { await waits.wait(e, app: run.app, timeoutMs: min(step.timeoutMs ?? 3000, max(200, run.remainingMs))) }
                        run.stale = true
                        if !o.satisfied { unmet = o.detail ?? "\(e) not met" }
                    }
                    run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                  outcome: "skipped: the file was already opened from the panel" + (unmet.map { "; \($0)" } ?? ""),
                                                  mode: nil, resolvedVia: nil, ms: ms(t0)))
                    run.progress?("step \(step.id): skipped, the file was already opened from the panel")
                    if let unmet { return .failed(step: step, reason: "the file was opened from the panel, but \(unmet)") }
                    index += 1
                    continue
                }
            }
            // Formatting commands toggle (Bold applied to bold text removes it): one whose own style check already holds
            // is done, and running it again would undo it.
            if [.menu, .press, .click, .key].contains(step.action), let e = step.expect, Self.isStyleCheck(e), await waits.evaluate(e, app: run.app) {
                run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step), outcome: "skipped: already shows \(e)",
                                              mode: nil, resolvedVia: nil, ms: 0))
                run.progress?("step \(step.id): skipped, the text already shows \(e)")
                note(index, unverified: false)
                index += 1
                continue
            }
            let pendingCheck = run.deferredCheck
            run.deferredCheck = nil
            // Every attempt that took effect goes on the timeline, so a file saved before it does not count as holding it.
            func track(_ outcome: StepOutcome, started: Date) {
                switch outcome {
                case .success: run.timeline.append((step, started, run.lastStepInPanel))
                case .failure where run.records.last?.outcome.hasPrefix("unverified") == true: run.timeline.append((step, started, run.lastStepInPanel))
                default: break
                }
            }
            let started = Date()
            var outcome = await perform(step, run: run, preference: run.request.delivery, key: keyBase + Self.stepKey(step.id))
            track(outcome, started: started)
            // The key was sent and taken: a check of the typed text that still misses is no evidence the key did nothing.
            var committedUnchecked = false
            if case .success = outcome, let check = pendingCheck {
                let o = await run.measureWait { await waits.wait(check, app: run.app, timeoutMs: min(2500, max(200, run.remainingMs))) }
                if !o.satisfied {
                    outcome = .failure("after committing the typed text, \(o.detail ?? "\(check) not met")", retryForeground: false)
                    committedUnchecked = true
                }
            }
            // Untargeted typing right after a click on a text field must reach that field (see `perform`), also after keys
            // that move or delete within it and pauses.
            if case .success = outcome {
                if [.click, .focus, .press].contains(step.action) {
                    run.typingTarget = run.lastResolvedTextInput
                } else if !Self.staysInField(step) {
                    run.typingTarget = nil
                }
            }
            switch outcome {
            case .success:
                note(index, unverified: false)
                index += 1
            case .failure(let reason, let retryForeground):
                if retryForeground {
                    run.progress?("step \(step.id): retrying in the foreground")
                    let first = run.stepBackgroundKinds
                    let retried = Date()
                    let retry = await perform(step, run: run, preference: .foreground, key: keyBase + Self.stepKey(step.id))
                    track(retry, started: retried)
                    if case .success = retry {
                        // The same step on the same unchanged screen worked only as real input, and proved it: that kind
                        // of input goes as real input to this app for the rest of the call. A file panel is drawn by
                        // another process, so a drop in it says nothing about the app's own windows.
                        if !run.lastStepInPanel, let kind = Self.droppedKind(background: first, effectShown: run.stepEffectShown, action: step.action, receipt: run.lastReceipt),
                           run.realInputKinds[run.app.pid, default: []].insert(kind).inserted {
                            run.progress?("\(run.app.name) did not take background \(kind) (step \(step.id) worked only as real input); "
                                          + "later \(kind) in this call go as real input")
                        }
                        note(index, unverified: false)
                        index += 1
                        continue
                    }
                    if case .userBusy(let reason) = retry { return .userBusy(step: step, reason: reason) }
                    if case .cancelled(let reason) = retry { return .cancelled(step: step, reason: reason) }
                }
                // Whether the first attempt took effect, read before a handler's own records follow it.
                let applied = committedUnchecked || run.records.last?.outcome.hasPrefix("unverified") == true
                // An interruption may explain the failure: run its handler, then retry the step once unless its first
                // attempt took effect (a repeat would duplicate that effect).
                var recovered = false
                for (hi, h) in program.handlers.enumerated() where !handled.contains(hi) && Self.handlerApplies(h) {
                    if h.when.isDeterministic, await waits.evaluate(h.when, app: run.app) {
                        handled.insert(hi)
                        let sub = await execute(Program(steps: h.steps), run: run, keyBase: keyBase - run.pass * 100_000 + (hi + 1) * 1000)
                        guard case .completed = sub else { return sub }
                        recovered = true
                        break
                    }
                }
                if recovered, applied {
                    var met = false
                    if let check = step.expect ?? pendingCheck {
                        met = await run.measureWait { await waits.wait(check, app: run.app, timeoutMs: min(2500, max(200, run.remainingMs))) }.satisfied
                        run.stale = true
                    }
                    if met {
                        note(index, unverified: false)
                        index += 1
                        continue
                    }
                    // The changed screen may have been the interruption alone: neither repeated nor assumed done, the
                    // step is looked at again from the screen.
                    note(index, unverified: true)
                    return .checkpoint(step: step, reason: reason)
                }
                if recovered { continue }
                if committedUnchecked {
                    note(index, unverified: true)
                    return .checkpoint(step: step, reason: reason)
                }
                // A control the program named by a label it had not seen is not there now that the screen has changed
                // (a dialog opened since it was planned): it guessed, and the rest is planned from the screen shown.
                if Self.guessedLabel(step, reason: reason), await screenChangedSincePlanning(run) {
                    return .checkpoint(step: step, reason: reason)
                }
                if run.records.last?.outcome.hasPrefix("unverified") == true {
                    note(index, unverified: true)
                    // The app reacted, so a wrong expectation is the likelier cause (planners often guess a window title
                    // or a focus change). Going on is safe when the next step can be checked against the live UI. A
                    // program the caller wrote stops here: its expectations are the checks its result reports as held.
                    if !run.explicit, run.unverifiedContinues < Self.maxUnverifiedContinues, await nextStepIsGrounded(program, after: index, run: run) {
                        run.unverifiedContinues += 1
                        run.progress?("step \(step.id): the app reacted but the expectation was not met; the next step's target is there, continuing")
                        index += 1
                        continue
                    }
                    return .checkpoint(step: step, reason: reason)
                }
                return .failed(step: step, reason: reason)
            case .gated(let d):
                return .gated(step: step, decision: d)
            case .userBusy(let reason):
                return .userBusy(step: step, reason: reason)
            case .cancelled(let reason):
                return .cancelled(step: step, reason: reason)
            }
        }
        return .completed
    }

    static let maxUnverifiedContinues = 3

    /// Input after which the keyboard may be somewhere else: a shortcut opens a sheet, Return starts or ends an edit,
    /// Escape closes what is in front, a click gives a field the keyboard.
    static func mayMoveKeyboard(_ step: Step) -> Bool {
        switch step.action {
        case .click, .dclick, .rclick: return true
        case .key, .keydown:
            guard let c = step.text.flatMap(KeyCombo.init(parsing:)) else { return false }
            return c.modifiers.contains(.command) || c.modifiers.contains(.control) || ["return", "enter", "keypadenter", "escape"].contains(c.key)
        // Text that ends with Return ends an edit, or confirms what is in front.
        case .type: return step.text?.last?.isNewline == true
        default: return false
        }
    }

    /// Whether a step's target lies in a document that an observation lists by its title only (neither the window in
    /// use nor the main one, and no dialog or panel): what the step expects is then looked for in every window too.
    static func actedElsewhere(_ resolved: ResolvedTarget?, in snap: Snapshot) -> Bool {
        guard let w = resolved?.element?.windowRef.flatMap({ snap.window($0) }) else { return false }
        return !(w.isFocused || w.isMain || (w.subrole ?? "AXStandardWindow") != "AXStandardWindow")
    }

    /// A step that would confirm a file panel: Return or Enter, or a press or click of a button named by a confirming
    /// word (Open, Save, OK).
    static func confirmsPanel(_ step: Step) -> Bool {
        switch step.action {
        case .key:
            guard let c = step.text.flatMap(KeyCombo.init(parsing:)) else { return false }
            return ["return", "enter", "keypadenter"].contains(c.key) && c.modifiers.isEmpty
        case .press, .click:
            guard let t = step.target, t.ref == nil, t.mark == nil, let label = t.label else { return false }
            return UIWords.confirms(label)
        default:
            return false
        }
    }

    static func guessedLabel(_ step: Step, reason: String) -> Bool {
        guard let t = step.target, t.ref == nil, t.mark == nil, t.label != nil else { return false }
        return reason.hasPrefix("no element matches")
    }

    func screenChangedSincePlanning(_ run: Run) async -> Bool {
        guard let planned = run.planningSnapshot, let now = try? await freshSnapshot(run) else { return false }
        return Self.digest(now) != Self.digest(planned)
    }
    /// Rounds of planning from a new screen in one run (on top of replans after failures); the time budget bounds them too.
    static let maxContinuations = 12

    static let textInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXIncrementor"]

    public static func focusedElement(_ snap: Snapshot) -> UIElement? {
        snap.focusedRef.flatMap { snap.element($0) } ?? snap.elements.first(where: \.focused)
    }

    public static func isTextInput(_ el: UIElement) -> Bool { textInputRoles.contains(el.role) }

    /// The modifier a key name stands for when it is the key itself (`keydown shift`).
    static func modifier(named key: String) -> Modifier? {
        switch key.lowercased() {
        case "cmd", "command": return .command
        case "shift": return .shift
        case "option", "alt", "opt": return .option
        case "ctrl", "control": return .control
        case "fn", "function": return .function
        default: return nil
        }
    }

    /// Whether a text field takes its text only as typing. AppKit's text fields treat a written value as their content;
    /// other toolkits (Qt, web views) show it without their own code seeing an edit, a save panel keeps the name it
    /// had, and a combo box shows the text without choosing it: a colour stays unapplied, a file is saved under the old
    /// name, a font size is displayed and not set.
    static func mustBeTyped(_ el: UIElement, app: AppRef, in snap: Snapshot) -> Bool {
        guard ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(el.role) else { return false }
        return app.toolkit != "appkit" || el.role == "AXComboBox" || SystemDialogs.isSavePanelField(el, in: snap)
    }

    /// Controls that hold a value rather than text: what is typed into them counts once the edit is committed.
    static let appliesOnCommit: Set<String> = ["AXIncrementor", "AXComboBox"]

    /// Whether the element that has the keyboard is the field meant to get the text: the field itself, or the editor
    /// inside it (a combo box and a spin box hold a text field of their own).
    static func sameField(_ focused: UIElement, _ wanted: UIElement) -> Bool {
        if let a = focused.identifier, let b = wanted.identifier, !a.isEmpty, a == b, focused.role == wanted.role { return true }
        guard let f = focused.frame, let w = wanted.frame, !f.isEmpty, !w.isEmpty else { return focused.role == wanted.role && focused.label == wanted.label }
        let overlapW = min(f.x + f.width, w.x + w.width) - max(f.x, w.x)
        let overlapH = min(f.y + f.height, w.y + w.height) - max(f.y, w.y)
        guard overlapW > 0, overlapH > 0 else { return false }
        return overlapW * overlapH >= 0.5 * min(f.width * f.height, w.width * w.height)
    }

    static let takesNoText: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTab",
                                           "AXSlider", "AXLink", "AXDisclosureTriangle", "AXMenuItem", "AXSwitch"]

    /// "640", "-2", "1,5", "1 024": a plain number, as typed into a numeric field.
    /// The Return and Tab keys a typed text ends with.
    static func trailingKeys(_ text: String) -> [KeyCombo] {
        var keys: [KeyCombo] = []
        for c in text.reversed() {
            guard c == "\n" || c == "\t" else { break }
            keys.insert(KeyCombo(key: c == "\n" ? "return" : "tab"), at: 0)
        }
        return keys
    }

    static func isNumber(_ s: String?) -> Bool {
        s?.range(of: #"^\s*[-+]?\d[\d\u00A0\u202F ]*([.,]\d+)?\s*$"#, options: .regularExpression) != nil
    }

    /// Typing `value` into `field` means replacing what it shows: both are numbers (a unit may follow the shown one) in a
    /// single-line input.
    static func replacesNumber(_ value: String, in field: UIElement) -> Bool {
        guard isNumber(value), isTextInput(field), field.role != "AXTextArea", let shown = field.value else { return false }
        return shown.range(of: #"^\s*[-+]?\d[\d.,\u00A0\u202F ]*\s*(%|°|[A-Za-zµ]{1,3})?\s*$"#, options: .regularExpression) != nil
    }

    static func isSearchField(_ el: UIElement) -> Bool {
        if el.subrole == "AXSearchField" || el.role == "AXSearchField" { return true }
        guard isTextInput(el) else { return false }
        let words = ([el.placeholder, el.identifier, el.description, el.title].compactMap { $0 } + el.names).joined(separator: " ")
        return words.range(of: #"(?i)\b(such|search|filter|find|finden|recherche|buscar)"#, options: .regularExpression) != nil
    }

    static func mentionsSearch(_ goal: String) -> Bool {
        // Replacing text goes through a find field too.
        goal.range(of: #"(?i)\b(search|filter|find|look up|such|filtr|replace|ersetz)"#, options: .regularExpression) != nil
    }

    /// Verified procedures a plan for `app` may call: the app's skills that succeeded, most reliable first.
    public func procedures(for app: AppRef) -> [String] {
        guard let memory else { return [] }
        return memory.procedures(for: app)
            .filter { $0.successes > 0 && $0.successes * 2 > $0.uses && ($0.language == nil || $0.language == Self.language) }
            .filter { Self.trustedForReplay($0, contract: GoalContract()) }
            .filter { s in app.version == nil || s.appVersion == nil || s.appVersion == app.version }
            .sorted { $0.successes > $1.successes }
            .prefix(Self.maxProcedures).map(\.template)
    }

    static let maxProcedures = 16
    static let callKeyBase = 50_000_000

    /// Runs the skill a `call` step names: its recorded steps (with their element fingerprints), then its completion check.
    func callProcedure(_ step: Step, run: Run) async -> ExecOutcome {
        guard let memory, let (skill, params) = memory.match(goal: step.text ?? "", app: run.app, language: Self.language) else {
            return .failed(step: step, reason: "no verified procedure matches \"\(step.text ?? "")\"; plan its steps instead")
        }
        if run.failedProcedures.contains(skill.template) {
            return .failed(step: step, reason: "the procedure \"\(skill.template)\" already failed in this run; plan its steps instead")
        }
        // A planned call takes the goal's own values: one that names others (an earlier goal's numbers) does other work.
        if !run.request.explicit {
            let given = ([run.request.goal, run.request.successCriterion].compactMap { $0 } + run.request.inputs.values).joined(separator: "\n")
            let foreign = params.filter { !$0.value.isEmpty && !WaitHub.mentions(given, $0.value) }.map(\.value).sorted()
            if !foreign.isEmpty {
                return .failed(step: step, reason: "the procedure is called with values the goal does not give (\(foreign.map { "\"\($0)\"" }.joined(separator: ", "))); call it with the goal's own values, or plan its steps")
            }
        }
        var program = skill.program
        program.params.merge(params) { _, new in new }
        let sub = program.resolved(with: run.request.inputs)
        let unfit = PlanDSL.stepIssues(sub)
        guard unfit.isEmpty else {
            return .failed(step: step, reason: "the procedure cannot run as written: " + unfit.prefix(3).joined(separator: "; "))
        }
        let base = Self.callKeyBase + step.id * 10_000_000
        for (k, fp) in skill.fingerprints { run.fingerprints[base + run.pass * 100_000 + Self.stepKey(k)] = fp }
        run.progress?("step \(step.id): calling \"\(skill.template)\"")
        let outcome = await execute(sub, source: sub, run: run, keyBase: base)
        guard case .completed = outcome else {
            // Only a step that failed says something about the procedure; an interruption does not.
            if case .failed = outcome { memory.recordGuardFailure(skill.id, app: run.app) }
            run.failedProcedures.insert(skill.template)
            return outcome
        }
        if let done = sub.doneWhen {
            let o = await run.measureWait { await waits.wait(done, app: run.app, timeoutMs: min(3000, max(300, run.remainingMs))) }
            run.stale = true
            if !o.satisfied {
                memory.recordFailedReplay(skill.id, app: run.app)
                run.failedProcedures.insert(skill.template)
                return .failed(step: step, reason: "the procedure \"\(step.text ?? "")\" ran but \(o.detail ?? "its completion check failed")")
            }
        }
        // Only a proven outcome counts as a successful use of the procedure.
        memory.recordUse(skill.id, app: run.app, success: sub.doneWhen.map { Self.provesOutcome($0) } ?? false)
        return .completed
    }

    /// A value that is exactly a template parameter's (typed, set or checked as "25" where the goal said 25) means that
    /// parameter: a replay enters and checks the value of the goal it runs for, not the one the skill was learned with.
    /// "0" and "1" are also the states of a switch, and stay.
    static func namingValues(_ step: Step, params: [String: String], template: String) -> Step {
        var step = step
        if [.type, .set, .paste, .select].contains(step.action), let text = step.text {
            step.text = parameter(for: text, params: params, template: template) ?? namingCells(text, params: params, template: template)
        }
        step.expect = step.expect.map { namingValues($0, params: params, template: template) }
        return step
    }

    static func namingValues(_ c: Condition, params: [String: String], template: String) -> Condition {
        c.mapValues { parameter(for: $0, params: params, template: template) ?? $0 }
    }

    /// Text of several cells (tabs and line breaks between them) names each cell that is a parameter's value.
    static func namingCells(_ text: String, params: [String: String], template: String) -> String {
        guard text.contains(where: { $0 == "\n" || $0 == "\t" }) else { return text }
        var out = "", cell = ""
        func flush() {
            out += parameter(for: cell, params: params, template: template) ?? cell
            cell = ""
        }
        for c in text {
            if c == "\n" || c == "\t" {
                flush()
                out.append(c)
            } else {
                cell.append(c)
            }
        }
        flush()
        return out
    }

    /// The template parameters whose values a procedure still enters as written (typed, set or pasted).
    static func literalParameterValues(_ p: Program, params: [String: String], template: String) -> [String] {
        let entered = (p.steps + p.handlers.flatMap(\.steps)).filter { [.type, .set, .paste].contains($0.action) }
            .compactMap { $0.text?.replacingOccurrences(of: #"\{[^{}]*\}"#, with: " ", options: .regularExpression) }
        return params.filter { name, value in
            template.contains("{\(name)}") && !value.trimmingCharacters(in: .whitespaces).isEmpty
                && entered.contains { WaitHub.mentions($0, value) }
        }.map(\.key).sorted()
    }

    static func parameter(for value: String, params: [String: String], template: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty, v != "0", v != "1", !v.contains("{") else { return nil }
        let names = params.filter { template.contains("{\($0.key)}") && $0.value.trimmingCharacters(in: .whitespacesAndNewlines) == v }.map(\.key)
        return names.count == 1 ? "{\(names[0])}" : nil
    }

    /// The template parameter whose value names the fingerprinted element, if any.
    static func parameterNaming(_ fp: Fingerprint, params: [String: String], template: String) -> String? {
        let names = Set((fp.names + [fp.item].compactMap { $0 }).map { $0.lowercased() })
        if let key = params.first(where: { key, value in template.contains("{\(key)}") && !value.isEmpty && names.contains(value.lowercased()) })?.key {
            return key
        }
        // A file item shows the file's name: the path parameter fills it in as {param:name}.
        guard let item = fp.item?.lowercased() else { return nil }
        return params.first { key, value in template.contains("{\(key)}") && value.contains("/") && (value as NSString).lastPathComponent.lowercased() == item }
            .map { "\($0.key):name" }
    }

    /// Whether the step after `index` can be checked against the live UI before it acts: a menu command (validated when
    /// pressed), or a target found by its role, label or identifier. Keys and untargeted typing land wherever focus is.
    /// After the last step, only a completion check can stand in for the missed expectation.
    func nextStepIsGrounded(_ program: Program, after index: Int, run: Run) async -> Bool {
        guard index + 1 < program.steps.count else { return program.doneWhen != nil || run.request.successCriterion != nil }
        let next = program.steps[index + 1]
        if next.action == .menu { return true }
        // Committing or moving on by key (Return after typing into a cell), or typing on into a focused text input, goes
        // where it is meant to while the same window keeps focus and no dialog has come up.
        if next.target == nil, next.action == .key || next.action == .type {
            let commits = next.text.flatMap(KeyCombo.init(parsing:)).map { ["return", "enter", "tab"].contains($0.key) && $0.modifiers.isEmpty } ?? false
            guard next.action == .type || commits else { return false }
            run.stale = true
            func identity(_ w: WindowInfo?) -> String? { w.map { $0.windowId.map(String.init) ?? $0.title } }
            guard let snap = try? await currentSnapshot(run), Resolver.blockingDialog(snap) == nil,
                  let before = identity(run.planningSnapshot?.windows.first(where: \.isFocused)),
                  identity(snap.windows.first(where: \.isFocused)) == before else { return false }
            return next.action == .key || Self.focusedElement(snap).map(Self.isTextInput) == true
        }
        guard let t = next.target, t.mark == nil, t.point == nil, t.text == nil,
              Self.needsTarget.contains(next.action) || [.type, .select].contains(next.action) else { return false }
        run.stale = true
        guard let snap = try? await currentSnapshot(run) else { return false }
        if t.relative != nil {
            return (try? Resolver.relative(Resolver.rebound(t, in: snap, planning: run.planningSnapshot), in: snap)) != nil
        }
        if let ref = t.ref, t.role == nil, t.label == nil, t.identifier == nil {
            // A bare window ref is grounded while that window is still there.
            if let window = try? Resolver.window(t, in: snap, planning: run.planningSnapshot) { return window.frame != nil }
            guard let planning = run.planningSnapshot, planning.element(ref) != nil, let anchor = Resolver.anchor(ref, in: planning) else { return false }
            return Resolver.locate(anchor, ref: ref, in: snap) != nil
        }
        return Resolver.candidates(for: t, in: snap).first != nil
    }

    enum StepOutcome {
        case success
        /// `retryForeground` only when there is evidence the input had no effect at all, so repeating it cannot duplicate it.
        case failure(String, retryForeground: Bool)
        case gated(SafetyGate.Decision)
        case userBusy(String)
        case cancelled(String)
    }

    static let needsTarget: Set<StepAction> = [.press, .click, .dclick, .rclick, .focus, .hover, .drag, .set, .draw]

    func perform(_ step: Step, run: Run, preference: DeliveryPreference, key: Int) async -> StepOutcome {
        run.stepBackgroundKinds = []
        run.stepEffectShown = false
        let t0 = DispatchTime.now()
        var resolved: ResolvedTarget?
        var destination: ResolvedTarget?
        var snap: Snapshot
        // A step that names no element acts on whatever has focus. While the app has reported nothing since the last
        // look, that look still stands and the tree is not walked again; keys that confirm or delete always look first.
        if Self.actsOnFocus(step), let last = run.snapshot, waits.events(run.app) == run.snapshotMark {
            snap = last
        } else {
            do { snap = try await currentSnapshot(run) } catch { return .failure("observation failed: \(error)", retryForeground: false) }
        }
        let app = run.app
        func record(_ outcome: String, _ mode: DeliveryMode?) {
            run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step), outcome: outcome, mode: mode,
                                          resolvedVia: resolved?.via, ms: ms(t0)))
            run.comparables[run.records.count - 1] = Self.comparable(step, target: actedOn(step.target, resolved), destination: actedOn(step.to, destination))
        }
        /// What a step's target resolved to on the screen it acted on.
        func actedOn(_ t: Target?, _ r: ResolvedTarget?) -> String? {
            guard let t, let r else { return nil }
            if let el = r.element ?? r.handle.flatMap({ snap.element($0.ref) }) { return Self.identity(el, in: snap) }
            return (try? Resolver.window(t, in: snap, planning: run.planningSnapshot)).map(Self.identity)
        }

        // Bind targets late, against the live UI.
        // Selecting text in "the text area" means the one that shows that text (a document's body, not its header fields).
        if step.action == .select, let target = step.target, target.ref == nil, target.label == nil, target.mark == nil,
           let text = step.text, let el = WaitHub.styleSubject(target, text: text, snap),
           Resolver.fold(el.value ?? "").contains(Resolver.fold(text)) {
            resolved = Resolver.resolved(el, snap, via: "text")
        } else if [.press, .click].contains(step.action), let target = step.target, target.ref == nil, target.mark == nil,
                  let label = target.label, UIWords.confirms(label), let ok = SystemDialogs.panelConfirmButton(in: snap) {
            // "Save" in a file panel is its default button, whatever the app labels it ("Exportieren", "Sichern").
            resolved = Resolver.resolved(ok, snap, via: "panel button")
        } else if let target = step.target, Self.needsTarget.contains(step.action) || [.type, .select, .scroll, .paste].contains(step.action) {
            do {
                let ((r, usage), own) = try await run.span {
                    try await resolver.resolve(target, in: snap, planning: run.planningSnapshot, fingerprint: run.fingerprints[key], app: app)
                }
                run.attributeVisual(own, usage, rest: nil)
                resolved = r
                // A point inside an element is remembered by that element (its container).
                if let el = r.element ?? r.handle.flatMap({ snap.element($0.ref) }) { run.fingerprints[key] = Resolver.fingerprint(of: el, in: snap) }
            } catch {
                if run.stale == false, run.snapshot?.id == run.planningSnapshot?.id || run.snapshotFromWait {
                    run.stale = true
                    if let fresh = try? await currentSnapshot(run),
                       let ((r, usage), own) = try? await run.span({ try await resolver.resolve(target, in: fresh, planning: run.planningSnapshot, fingerprint: run.fingerprints[key], app: app) }) {
                        run.attributeVisual(own, usage, rest: nil)
                        resolved = r
                        snap = fresh
                        if let el = r.element ?? r.handle.flatMap({ fresh.element($0.ref) }) { run.fingerprints[key] = Resolver.fingerprint(of: el, in: fresh) }
                    }
                }
                // The snapshot lists the app's other documents without reading them: a target that is in none of the
                // windows it read is looked for in all of them before it counts as missing.
                if resolved == nil, target.mark == nil, (run.snapshot ?? snap).windows.contains(where: { !$0.walked }),
                   var whole = try? await run.measure(\.observeMs, { try await desktop.snapshot(app, options: SnapshotOptions(walkAllWindows: true)) }) {
                    visibleText.apply(&whole)
                    if let ((r, usage), own) = try? await run.span({ try await resolver.resolve(target, in: whole, planning: run.planningSnapshot, fingerprint: run.fingerprints[key], app: app) }) {
                        run.attributeVisual(own, usage, rest: nil)
                        resolved = r
                        snap = whole
                        run.snapshot = whole
                        run.stale = false
                        run.snapshotFromWait = false
                        if let el = r.element ?? r.handle.flatMap({ whole.element($0.ref) }) { run.fingerprints[key] = Resolver.fingerprint(of: el, in: whole) }
                    }
                }
                // The UI may still be changing after the previous step (a dialog closing, a page re-rendering): while the
                // app keeps reporting changes, let it settle and look once more.
                if resolved == nil, target.mark == nil {
                    let mark = waits.events(app)
                    _ = await run.measure(\.waitMs, { await waits.quiet(app, since: mark, quietMs: 120, minMs: 60, firstEventMs: 80, maxMs: 800) })
                    if waits.events(app) > mark, let fresh = try? await freshSnapshot(run),
                       let ((r, usage), own) = try? await run.span({ try await resolver.resolve(target, in: fresh, planning: run.planningSnapshot, fingerprint: run.fingerprints[key], app: app) }) {
                        run.attributeVisual(own, usage, rest: nil)
                        resolved = r
                        snap = fresh
                        if let el = r.element ?? r.handle.flatMap({ fresh.element($0.ref) }) { run.fingerprints[key] = Resolver.fingerprint(of: el, in: fresh) }
                    }
                }
                // A remembered element existed when the procedure was recorded: when the app is still opening it (a
                // panel after the step that opens it, whose wrong expectation was dropped), it gets a moment to appear.
                if resolved == nil, let fp = run.fingerprints[key], let ref = target.ref, target.relative == nil {
                    let appeared = await run.measureWait {
                        await waits.wait(.exists(Target(ref: ref, anchor: .element(fp))), app: app, timeoutMs: min(Self.recordedElementWaitMs, max(200, run.remainingMs)))
                    }
                    if appeared.satisfied, let fresh = try? await freshSnapshot(run),
                       let ((r, usage), own) = try? await run.span({ try await resolver.resolve(target, in: fresh, planning: run.planningSnapshot, fingerprint: fp, app: app) }) {
                        run.attributeVisual(own, usage, rest: nil)
                        resolved = r
                        snap = fresh
                    }
                }
                // A full path for a native open or save panel needs no particular field: it is entered through the panel.
                let panelPath = [.type, .set].contains(step.action) && SystemDialogs.isPath(step.text ?? "")
                    && (SystemDialogs.openPanelWindow(in: snap) != nil || snap.elements.contains { $0.identifier == "saveAsNameTextField" })
                if resolved == nil, !panelPath {
                    record("target not found", nil)
                    return .failure("\(error)", retryForeground: false)
                }
            }
        }
        if let to = step.to {
            // A drag within one container (a selection gesture) finds the container as the start point did.
            let sameContainer = to.relative != nil && step.target.map { $0.container == to.container } == true
            do {
                let ((r, usage), own) = try await run.span {
                    try await resolver.resolve(to, in: snap, planning: run.planningSnapshot, fingerprint: sameContainer ? run.fingerprints[key] : nil, app: app)
                }
                run.attributeVisual(own, usage, rest: nil)
                destination = r
            } catch {
                // The resolver's own words name the candidates of an ambiguous destination.
                record("drag destination not found", nil)
                return .failure("drag destination: \(error)", retryForeground: false)
            }
        }

        run.lastResolvedTextInput = resolved?.element.flatMap { el in Self.isTextInput(el) ? Resolver.fingerprint(of: el, in: snap) : nil }
        run.lastStepInPanel = Self.panelInFront(snap)

        // Safety gate: what the action will operate, whichever transport reaches it.
        var intent = Self.intent(of: step, resolved: resolved, destination: destination, in: snap, app: app, held: run.target?.held ?? [],
                                 planning: run.planningSnapshot)
        // A planned step is judged against what the person asked for (a document they did not name is not the plan's
        // to choose); the steps of a program the caller wrote are the caller's own.
        if !run.request.explicit {
            intent.goal = ([run.request.goal, run.request.successCriterion].compactMap { $0 } + run.request.inputs.values.sorted()).joined(separator: "\n")
        }
        if let el = resolved?.element { intent.targetContainers = SafetyGate.containerNames(of: el, in: snap) }
        // A key may be a menu command's shortcut: the gate judges it by the command it runs.
        if [.key, .keydown, .menu].contains(step.action) { intent.menu = (try? await desktop.menuIndex(app)) ?? [] }
        let documentCommand = Self.isDocumentCommand(step, menu: intent.menu, held: intent.heldModifiers)
        if let d = safety.classify(intent), !d.isLifted(by: run.request.allow),
           !(!d.refused && d.risk == .delete && resolved?.element.map { SafetyGate.isKeypadKey($0, in: snap) } == true),
           !(!d.refused && d.risk == .overwrite && replacesOwnOutput(intent.dialogText, contract: run.contract)) {
            record(d.refused ? "refused: \(d.reason)" : "gated (\(d.risk.rawValue))", nil)
            return .gated(d)
        }
        if [.launch, .activate].contains(step.action), let name = step.text, safety.isDenied(name: name) {
            record("refused: \(name) is on the deny list", nil)
            return .failure("\(name) is on the deny list; drive it through the host's own tools", retryForeground: false)
        }

        // Region watch must start before the action for "changed" expectations, on the window the step acts in.
        var watch: (any RegionWatch)?
        var unwatched: WaitHub.Unwatched?
        if let e = step.expect, Self.containsRegionChanged(e) {
            // The window the input goes to (a point, a mark or a window ref has no element to name one).
            let id = Self.windowId(of: resolved, in: snap, target: step.target, planning: run.planningSnapshot)
            let window = id.flatMap { id in snap.windows.first { $0.windowId == id } } ?? snap.windows.first(where: \.isFocused) ?? snap.windows.first
            if let rect = resolved?.frame ?? window?.frame {
                do { watch = try await desktop.watchRegion(rect, app: app, window: id ?? window?.windowId) }
                catch { unwatched = .failed("\(error)") }
            } else if snap.windows.isEmpty, step.action != .launch {
                unwatched = .noWindow
            }
        }
        defer { if let watch { Task { await watch.stop() } } }

        // Input barrier: accessibility actions must not overtake queued keyboard/mouse events.
        let traceSteps = ProcessInfo.processInfo.environment["RCU_DEBUG_STEPTIME"] != nil
        let tBarrier = DispatchTime.now()
        // A press that follows queued input goes into the same queue, as a click, when its control can take one: the
        // app then handles both in the order they were sent. No wait on what the app reports can promise that, because
        // an app in the background may answer an accessibility request before it has read its event queue.
        // Not while a key is held: the click would be a modified click, which a press is not.
        // Nor in a file panel: it is drawn by another process, which takes no events addressed to the app.
        // A control whose press only toggles it is clicked whatever came before (see `pressOnlyToggles`).
        run.pressThroughQueue = step.action == .press && (run.target?.held ?? []).isEmpty && !Self.panelInFront(snap)
            && Self.takesAClick(resolved, in: snap)
            && (run.pendingInput || resolved?.element.map { Self.pressOnlyToggles($0, app: app, in: snap) } == true)
        if run.pendingInput, Self.overtakesInput.contains(step.action), !run.pressThroughQueue {
            _ = await run.measure(\.waitMs) { await waits.quiet(app, since: run.inputEventMark) }
            run.pendingInput = false
        } else if run.pendingInput, run.keyboardMayMove, [.key, .keydown].contains(step.action) {
            // A key goes to whatever has the keyboard when the app reads it: behind input that opens a sheet or starts
            // an edit, it waits until the app has shown its reaction to that input.
            _ = await run.measure(\.waitMs) { await waits.quiet(app, since: run.inputEventMark) }
            run.pendingInput = false
        } else if run.pendingInput, Self.queuedInput.contains(step.action), run.nextStep.map({ Self.overtakesInput.contains($0.action) }) ?? true {
            // The last queued input before an accessibility action goes out only once the input before it has been
            // handled. What the app reports afterwards is then this input's own doing, and that is what the barrier
            // before the action waits for; otherwise a late report of the earlier input would pass for it.
            _ = await run.measure(\.waitMs) { await waits.quiet(app, since: run.inputEventMark) }
            run.pendingInput = false
        }
        // A dialog is confirmed or closed no sooner than a person could do it. Apps take in what was just entered after a
        // short delay of their own (a field that applies its text on a timer, an update they compress), and a
        // confirmation that beats it closes the dialog on the old value. This is pacing, like the gap between keys.
        if let last = run.lastActionAt, Self.dismisses(step, resolved: resolved, in: snap) {
            let left = Self.confirmPacingMs - WaitHub.ms(since: last)
            if left > 0 { _ = await run.measure(\.waitMs) { await waits.quiet(app, quietMs: left, minMs: left, firstEventMs: left, maxMs: left) } }
        }
        // A command on the document follows the step before it no sooner than a person could issue it (see
        // `commandPacingMs`).
        if let last = run.lastActionAt, documentCommand {
            let left = Self.commandPacingMs - WaitHub.ms(since: last)
            if left > 0 { _ = await run.measure(\.waitMs) { await waits.quiet(app, quietMs: left, minMs: left, firstEventMs: left, maxMs: left) } }
        }
        if traceSteps { Diagnostics.write(String(format: "steptime %d: before acting %.0f ms (resolve+barrier)\n", step.id, ms(t0), ms(tBarrier))) }

        // Act.
        if let reason = Self.cancellationReason() { return .cancelled(reason) }
        let wasRunning = step.action == .launch ? (try? await desktop.resolveApp(step.text)) != nil : true
        var filesBefore: [String: FileStamp] = [:]
        for path in step.expect.map({ Self.filePaths(Program(steps: [], doneWhen: $0)) }) ?? [] { filesBefore[path] = desktop.fileStamp(path) }
        let eventMark = waits.events(app)
        let tAct = DispatchTime.now()
        var mode: DeliveryMode?
        var receipt: DeliveryReceipt?
        do {
            run.lastReceipt = nil
            mode = try await run.measure(\.actionMs) {
                try await act(step, resolved: resolved, destination: destination, app: app,
                              window: Self.windowId(of: resolved, in: snap, target: step.target, planning: run.planningSnapshot),
                              preference: preference, run: run)
            }
            receipt = run.lastReceipt
        } catch DesktopError.userBusy(let reason) {
            record("held back: \(reason)", mode)
            return .userBusy(reason)
        } catch DesktopError.cancelled(let reason) {
            record("cancelled: \(reason)", mode)
            return .cancelled(reason)
        } catch DesktopError.notDelivered(let reason) {
            // Typed or pasted text whose single key left the field as it was is repeated as real input only after the
            // same silence and unchanged look that prove a dropped pointer input.
            run.stale = true
            let silentMs = ms(tAct)
            let reacted = silentMs < Self.dropEvidenceMs
                ? await run.measure(\.waitMs, { await waits.contentReaction(app, since: eventMark, timeoutMs: min(Self.dropEvidenceMs - silentMs, Double(run.remainingMs))) })
                : waits.contentChanged(app, since: eventMark)
            var unchanged = false
            if !reacted, let now = try? await freshSnapshot(run) { unchanged = Self.showsNoChange(snap, now) }
            record(unchanged ? "not delivered: \(reason)" : "action failed: not delivered: \(reason)", .background)
            if let c = Self.cancellationReason() { return .cancelled(c) }
            return .failure(reason, retryForeground: unchanged && preference == .backgroundFirst)
        } catch {
            record("action failed: \(error)", mode)
            if let reason = Self.cancellationReason() { return .cancelled(reason) }
            return .failure("\(error)", retryForeground: false)
        }
        run.stale = true
        run.lastActionAt = .now()
        run.lastActionEventMark = eventMark
        run.fieldMayOpen = Self.mayOpenField(step)
        if let note = run.appliedUnverified {
            run.appliedUnverified = nil
            record("unverified: \(note)", mode)
            return .failure("the action was performed, but \(note)", retryForeground: false)
        }
        if mode == .foreground || mode == .background {
            run.pendingInput = true
            run.inputEventMark = eventMark
            run.keyboardMayMove = Self.mayMoveKeyboard(step)
        }
        if step.action == .launch, safety.isDenied(run.app) {
            record("refused: \(run.app.name) is on the deny list", mode)
            return .failure("\(run.app.name) is on the deny list; no input is sent to it", retryForeground: false)
        }

        // A save panel that asks whether to replace an existing file is answered here, before anything is waited for:
        // what the caller allowed (or a file this run wrote itself) is replaced, and anything else stops the run for
        // confirmation. Left open, the question would only show as a file that never arrives.
        if run.lastStepInPanel, Self.confirmsPanel(step), let look = await afterOpening(run), let button = SystemDialogs.replaceButton(in: look) {
            let answer = Step(id: step.id, action: .press, target: Target(ref: button.ref))
            var asked = Self.intent(of: answer, resolved: Resolver.resolved(button, look, via: "replace question"), destination: nil, in: look, app: app,
                                    held: [], planning: nil)
            if !run.request.explicit {
                asked.goal = ([run.request.goal, run.request.successCriterion].compactMap { $0 } + run.request.inputs.values.sorted()).joined(separator: "\n")
            }
            // A refusal (a document the goal does not name) stands as it is; otherwise the question is an overwrite.
            let found = safety.classify(asked)
            let decision = found?.refused == true ? found! : SafetyGate.Decision(
                risk: .overwrite,
                reason: "the save panel asks whether to replace the file that is there and waits for the answer: press \"\(button.label ?? "Replace")\" in a call that allows it")
            if !decision.isLifted(by: run.request.allow), !(decision.risk == .overwrite && replacesOwnOutput(asked.dialogText, contract: run.contract)) {
                record("the panel asks whether to replace the file: gated (\(decision.risk.rawValue))", mode)
                return .gated(decision)
            }
            do {
                _ = try await desktop.perform(.press(ElementHandle(snapshotId: look.id, ref: button.ref)), on: app, preference: preference, window: nil)
                run.stale = true
                run.lastActionAt = .now()
            } catch {
                record("action failed: the panel asked whether to replace the file, and \(error)", mode)
                return .failure("the panel asked whether to replace the file, and its \"\(button.label ?? "Replace")\" button could not be pressed: \(error)", retryForeground: false)
            }
        }

        // React. Launching an app that already runs changes nothing, and in background delivery it never comes to the
        // front: such an expectation is skipped rather than waited out.
        let launchNoOp = step.action == .launch && wasRunning && run.request.delivery == .backgroundFirst
        // A row whose highlight was confirmed is the selected one, which its toolkit cannot report.
        let rowExpectation: Bool = {
            guard let confirmed = run.confirmedRow, confirmed == resolved?.element?.ref, case .focused(let t)? = step.expect else { return false }
            if t == step.target || t.ref == confirmed { return true }
            // The expectation may name the same row another way (by its label instead of the ref that was clicked).
            guard let row = snap.element(confirmed), let named = Resolver.candidates(for: t, in: snap).first?.element else { return false }
            return Self.sameRow(row, named)
        }()
        run.confirmedRow = nil
        var unobservedNote: String?
        var expectationMet = false
        if let e = step.expect, !(launchNoOp && Self.onlyFrontmost(e)), !rowExpectation {
            // Typed text often shows only once the edit is committed: with a commit key next, a check that does not hold
            // after a short look waits for that key. The look comes first because the key may empty, close or rewrite
            // the field, after which the check can no longer hold.
            let deferrable = step.action == .type && run.nextStep.map(Self.isCommitKey) == true
            let timeout = deferrable ? min(400, max(200, run.remainingMs))
                : min(step.timeoutMs ?? (step.action == .launch && !wasRunning ? 20_000 : 3000), max(200, run.remainingMs))
            // A real launch may stay silent for a long time; launching an app that already runs settles like any step.
            // Heavy dialogs can open well after the app's first reaction: an expected window gets the whole timeout.
            let tWait = DispatchTime.now()
            // An explicit `within` is the caller's own bound: the wait is not cut short when the app settles before it.
            let o = await run.measureWait {
                await waits.wait(e, app: run.app, timeoutMs: timeout, regionWatch: watch, unwatched: unwatched,
                                 settleMs: step.action == .launch && !wasRunning || Self.awaitsWindow(e) || step.timeoutMs != nil ? nil : 1200,
                                 since: eventMark, from: step.action == .launch ? nil : snap,
                                 otherWindowSettleMs: step.timeoutMs == nil ? Self.otherWindowSettleMs : nil,
                                 everyWindow: Self.actedElsewhere(resolved, in: snap))
            }
            if o.judgeUnavailable { run.visualUnavailable = true }
            if o.satisfied, o.unobserved { unobservedNote = o.detail }
            expectationMet = o.satisfied && !o.unobserved
            if expectationMet,
               Self.showsEffect(e, step: step, before: snap, filesBefore: filesBefore, stamp: desktop.fileStamp, focusCounts: false) {
                run.stepEffectShown = true
            }
            // The snapshot the expectation was found to hold on is the screen the next step starts from.
            if o.satisfied, let reached = o.snapshot {
                run.snapshot = reached
                run.stale = false
                run.snapshotFromWait = true
                run.titlesSeen.formUnion(reached.windows.map(\.title))
            }
            if traceSteps { Diagnostics.write(String(format: "steptime %d: act done at %.0f ms, expectation %.0f ms (%@)\n", step.id, ms(t0) - ms(tWait), ms(tWait), o.satisfied ? "met" : "not met")) }
            if let reason = Self.cancellationReason() {
                record("cancelled while waiting: \(reason)", mode)
                return .cancelled(reason)
            }
            // The expectation holds after the app reacted to this step's input, and holds by that input's effect: the input
            // has been handled, so the next accessibility action cannot overtake it and needs no barrier.
            if o.satisfied, run.pendingInput, waits.events(app) > eventMark,
               Self.showsInputHandled(e, step: step, before: snap, filesBefore: filesBefore, stamp: desktop.fileStamp) {
                run.pendingInput = false
            }
            if !o.satisfied, deferrable {
                run.deferredCheck = e
                record("ok (checked after the next key: \(e))", mode)
                return .success
            }
            if !o.satisfied {
                let detail = o.detail ?? "\(e) not met"
                // The app reacted, so the action took effect and the expectation itself may be wrong: replanning must
                // continue from here instead of redoing the step.
                if resolved?.via == "mark-cache" { resolver.forgetMarks(app: app) }
                // What could not be observed is evidence of nothing: neither that the input was dropped (no repeat)
                // nor that the screen lacks the result.
                if o.unobserved {
                    record("unverified: \(detail)", mode)
                    return .failure("the action was performed, but its expectation could not be observed: \(detail)", retryForeground: false)
                }
                if waits.contentChanged(app, since: eventMark) || receipt == .applied {
                    record("unverified: the UI changed but \(detail)", mode)
                    return .failure("the action was performed and the UI changed, but \(detail); the expectation may be wrong"
                                    + (step.action == .drag && mode == .background ? Self.dropHint : ""), retryForeground: false)
                }
                // Silence is no proof the input was dropped (it may still be on its way): it is repeated with real input
                // only after the app stayed silent for a while and looks exactly as before, so a repeat cannot duplicate
                // an effect.
                let silentMs = ms(tAct)
                if silentMs < Self.dropEvidenceMs,
                   await run.measure(\.waitMs, { await waits.contentReaction(app, since: eventMark, timeoutMs: min(Self.dropEvidenceMs - silentMs, Double(run.remainingMs))) }) {
                    record("unverified: the app reacted late and \(detail)", mode)
                    return .failure("the action was performed and the app reacted late, but \(detail); the expectation may be wrong", retryForeground: false)
                }
                let fresh = try? await freshSnapshot(run)
                let unchanged = fresh.map { Self.showsNoChange(snap, $0) } ?? false
                let incomplete = fresh.map { snap.truncated || $0.truncated } ?? true
                let repeatable = unchanged && (mode == .background || mode == .accessibility && [.press, .click].contains(step.action))
                record(unchanged ? "expectation not met: \(detail); the app shows no change"
                       : "unverified: \(detail)" + (incomplete ? " (the app's accessibility tree was not read completely, so no change could be ruled out)" : ""),
                       mode)
                return .failure(detail, retryForeground: repeatable)
            }
        }
        // A background double or right click that shows nothing may never have reached the app (Qt opens no in-place
        // editor for it): after the same silence and unchanged look that prove a drop, it goes again as real input. A
        // caller's step without an expectation is sent as written, once.
        if !run.explicit, step.expect == nil, receipt == .uncertain, mode == .background, [.dclick, .rclick].contains(step.action) {
            let silentMs = ms(tAct)
            let reacted = silentMs < Self.dropEvidenceMs
                ? await run.measure(\.waitMs, { await waits.contentReaction(app, since: eventMark, timeoutMs: min(Self.dropEvidenceMs - silentMs, Double(run.remainingMs))) })
                : waits.contentChanged(app, since: eventMark)
            if !reacted, let now = try? await freshSnapshot(run), Self.showsNoChange(snap, now) {
                record("no effect: the app shows no change", mode)
                return .failure("the background \(step.action.rawValue) had no visible effect", retryForeground: true)
            }
        }
        // A step whose own check held is not one that showed nothing.
        record(unobservedNote.map { "ok (not observable: \($0))" } ?? (receipt == .uncertain && !expectationMet ? "ok (no effect seen yet)" : "ok"), mode)
        return .success
    }

    /// Steps without a target whose meaning does not depend on what the screen shows right now.
    static func actsOnFocus(_ step: Step) -> Bool {
        guard step.target == nil, step.to == nil else { return false }
        switch step.action {
        case .wait, .keydown, .keyup: return true
        case .key:
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)) else { return false }
            // What Return, Escape, Space or a delete key does depends on the dialog or selection in front.
            return !["return", "enter", "escape", "space", "backspace", "forward_delete"].contains(combo.key.lowercased())
        default: return false
        }
    }

    /// How long an app must stay silent after an action before its input counts as dropped.
    static let dropEvidenceMs = 2000.0

    /// Two snapshots show no change only when both are complete: one the app did not finish answering, or one cut at a
    /// limit, proves nothing absent, and so nothing unchanged either.
    static func showsNoChange(_ before: Snapshot, _ after: Snapshot) -> Bool {
        !before.truncated && !after.truncated && digest(before) == digest(after)
    }

    /// The kind of input a step's real-input repeat proved the app does not take in the background: the first attempt
    /// sent that one kind alone in the background, and the repeat met an expectation only its effect makes true, or
    /// typed text that read back.
    static func droppedKind(background kinds: Set<InputKind>, effectShown: Bool, action: StepAction, receipt: DeliveryReceipt?) -> InputKind? {
        guard kinds.count == 1, let kind = kinds.first else { return nil }
        return effectShown || (kind == .keys && action == .type && receipt == .applied) ? kind : nil
    }

    /// What the result says about delivery: the kinds of input the call switched to real input, and for a caller's
    /// program that did not succeed, the steps that showed no effect in the background and were not sent again.
    static func deliveryNote(app: String, realInput: Set<InputKind>, records: [StepRecord], explicit: Bool, status: GoalStatus) -> String? {
        var clauses: [String] = []
        if !realInput.isEmpty {
            let kinds = realInput.map(\.description).sorted().joined(separator: " and ")
            clauses.append("\(app) did not take background \(kinds); later ones in this call went as real input (the app came to the front), "
                           + "and foreground: true sends real input from the start")
        }
        if explicit, status != .succeeded {
            var ids: [Int] = []
            for r in records where r.mode == .background && r.outcome == "ok (no effect seen yet)" && !ids.contains(r.id) { ids.append(r.id) }
            if !ids.isEmpty {
                clauses.append("step(s) \(ids.map(String.init).joined(separator: ", ")) showed no effect in the background and were not sent again: "
                               + "a step whose expectation fails while \(app) shows no change is sent once more as real input, "
                               + "and foreground: true sends pointer and key input as real input from the start")
            }
        }
        return clauses.isEmpty ? nil : clauses.joined(separator: "; ")
    }

    /// The window input must reach: the resolved element's window, or the window under a visual or point target.
    static func windowId(of resolved: ResolvedTarget?, in snap: Snapshot, target: Target? = nil, planning: Snapshot? = nil) -> UInt32? {
        if let w = resolved?.element?.windowRef { return snap.window(w)?.windowId }
        if let id = targetWindow(target, resolved: resolved, in: snap, planning: planning)?.windowId { return id }
        guard let p = resolved?.point else { return nil }
        // A hidden window can share the frame of the one shown (an app's template chooser behind its document).
        let containing = snap.windows.filter { $0.frame?.contains(p) == true }
        return (containing.first(where: \.isFocused) ?? containing.first(where: \.isMain) ?? containing.first)?.windowId
    }

    /// The window a target resolved without an element names: a bare window ref, or the container of a relative point
    /// (a window, or the element the point was placed in), found in `snap` the way the resolver found it.
    static func targetWindow(_ t: Target?, resolved: ResolvedTarget?, in snap: Snapshot, planning: Snapshot?) -> WindowInfo? {
        guard resolved?.element == nil, let t else { return nil }
        if t.relative == nil { return try? Resolver.window(t, in: snap, planning: planning) }
        if let base = (try? Resolver.rebound(t, in: snap, planning: planning))?.container, let ref = base.ref, base.role == nil, base.label == nil,
           let w = snap.window(ref) {
            return w
        }
        return (containerElement(resolved, in: snap)?.windowRef ?? resolved?.containerWindow).flatMap { snap.window($0) }
    }

    /// The element a relative point was placed in, when the resolver found one in `snap`.
    static func containerElement(_ resolved: ResolvedTarget?, in snap: Snapshot) -> UIElement? {
        guard resolved?.element == nil, let h = resolved?.handle, h.snapshotId == snap.id else { return nil }
        return snap.element(h.ref)
    }

    /// The frame a relative point's fractions were taken of: its container window or element, or what the resolver
    /// found by looking (drawn text, a visual mark).
    static func containerFrame(_ t: Target, resolved: ResolvedTarget?, in snap: Snapshot, planning: Snapshot?) -> ScreenRect? {
        if let base = (try? Resolver.rebound(t, in: snap, planning: planning))?.container, let ref = base.ref, base.role == nil, base.label == nil,
           let w = snap.window(ref) {
            return w.frame
        }
        return containerElement(resolved, in: snap)?.frame ?? resolved?.containerFrame
    }

    /// The smallest interactive element under a point, in the front-most window that contains it: what a click there operates.
    static func control(at p: ScreenPoint, in snap: Snapshot) -> UIElement? {
        func area(_ e: UIElement) -> Double { (e.frame?.width ?? 0) * (e.frame?.height ?? 0) }
        let hits = snap.elements.filter { $0.isInteractive && $0.frame?.contains(p) == true && area($0) > 0 }
        let window = snap.windows.first { $0.frame?.contains(p) == true }?.ref
        let inWindow = hits.filter { $0.windowRef == window }
        return (inWindow.isEmpty ? hits : inWindow).min { area($0) < area($1) }
    }

    /// What an action operates, independent of transport: the resolved element, or the control under a mark, OCR hit or
    /// point; for Return, the dialog it would confirm.
    /// The strokes of a `draw` step on screen, and how they are to be delivered. They fill the target itself (for a
    /// point inside a container, that container), and every point stays inside it: a stroke never reaches a
    /// neighbouring control.
    static func drawing(_ step: Step, resolved: ResolvedTarget?, in snap: Snapshot?, planning: Snapshot? = nil) throws -> (strokes: [Stroke], options: StrokeGeometry.Options) {
        var area = resolved?.frame ?? resolved?.element?.frame
        if let t = step.target, t.relative != nil {
            // The resolver's frame for a point is the small area sampled around it, not the container.
            area = snap.flatMap { containerFrame(t, resolved: resolved, in: $0, planning: planning) }
            guard area != nil else { throw DesktopError.failed("draw at a point needs a container the executor can read (an element or a window)") }
        }
        guard let frame = area, !frame.isEmpty else {
            throw DesktopError.failed("draw needs a target with a frame (an element or a window)")
        }
        let options: StrokeGeometry.Options
        let strokes: [Stroke]
        do {
            options = try StrokeGeometry.options(step.options ?? [:])
            strokes = try StrokeGeometry.strokes(step.text ?? "", in: frame, options: options)
        } catch {
            throw DesktopError.failed("draw: \(error)")
        }
        guard strokes.contains(where: { !$0.points.isEmpty }) else { throw DesktopError.failed("the path data holds no stroke") }
        let inside = frame.insetBy(min(1, min(frame.width, frame.height) / 4))
        let clamped = strokes.filter { !$0.points.isEmpty }.map { s -> Stroke in
            var s = s
            s.points = s.points.map { ScreenPoint(x: min(max($0.x, inside.minX), inside.maxX), y: min(max($0.y, inside.minY), inside.maxY)) }
            return s
        }
        return (clamped, options)
    }

    static func intent(of step: Step, resolved: ResolvedTarget?, destination: ResolvedTarget?, in snap: Snapshot, app: AppRef,
                       held: [KeyCombo] = [], planning: Snapshot? = nil) -> SafetyGate.ActionIntent {
        var names = resolved?.element?.names ?? []
        var descriptions: [String] = []
        var element = resolved?.element
        if element == nil, let p = resolved?.point {
            element = control(at: p, in: snap)
            names += element?.names ?? []
            if let t = step.target { descriptions += [t.mark, t.text, t.label].compactMap { $0 } }
        }
        if step.action == .drag {
            names += destination?.element?.names ?? destination.flatMap { control(at: $0.point, in: snap) }?.names ?? []
            if let t = step.to { descriptions += [t.mark, t.text, t.label].compactMap { $0 } }
        }
        // A stroke that starts on a control presses it: what lies under each stroke's first point is what the drawing
        // may act on (a canvas has nothing there).
        if step.action == .draw, let strokes = try? drawing(step, resolved: resolved, in: snap, planning: planning).strokes {
            for start in strokes.prefix(64).compactMap(\.points.first) {
                if let under = control(at: start, in: snap), under.ref != resolved?.element?.ref { names += under.names }
            }
        }
        // A key goes to the window in front; so does a line break in typed text, which is Return there.
        let keyLike = [.key, .keydown].contains(step.action) || step.action == .type && step.text?.contains(where: \.isNewline) == true
        // Text without a target goes to the field that has the keyboard: its window is the one the step acts in.
        let textLike = [.type, .paste, .set].contains(step.action)
        let windowRef = element?.windowRef ?? (keyLike || textLike ? (focusedElement(snap)?.windowRef ?? snap.windows.first(where: \.isFocused)?.ref) : nil)
        let dialog = windowRef.flatMap { dialogContext($0, in: snap) }
        let focused = focusedElement(snap)
        let besideSearch = windowRef.map { w in snap.elements.contains { $0.windowRef == w && isSearchField($0) } } ?? false
        // A modifier held by an earlier `keydown` is part of whatever key this step presses.
        var heldModifiers: [Modifier] = []
        for combo in held {
            for m in combo.modifiers + [Self.modifier(named: combo.key)].compactMap({ $0 }) where !heldModifiers.contains(m) { heldModifiers.append(m) }
        }
        return SafetyGate.ActionIntent(step: step, app: app, targetNames: names, targetDescriptions: descriptions,
                                       dialogText: dialog?.text, dialogButtons: dialog?.buttons ?? [], inDialog: dialog != nil,
                                       returnInsertsText: focused?.role == "AXTextArea", besideSearchField: besideSearch,
                                       heldModifiers: heldModifiers, targetRole: element?.role)
    }

    /// The text and buttons of `window` when it is a dialog or carries a sheet.
    static func dialogContext(_ window: String, in snap: Snapshot) -> (text: String, buttons: [String])? {
        guard let w = snap.window(window), w.subrole == "AXDialog" || w.subrole == "AXSystemDialog" || w.role == "AXSheet"
                || snap.elements.contains(where: { $0.windowRef == window && $0.role == "AXSheet" }) || Resolver.blockingDialog(snap) == window
        else { return nil }
        // A window carrying a sheet: the sheet is the dialog, not the panels behind it (a list's Remove button).
        let behind = Resolver.blockedBySheet(snap)
        let inside = snap.elements.filter { $0.windowRef == window && !behind.contains($0.ref) }
        let text = inside.filter { $0.role == "AXStaticText" }.compactMap { $0.value ?? $0.title }.joined(separator: " ")
        return (text, inside.filter { $0.role == "AXButton" }.compactMap(\.label))
    }

    /// How long a remembered procedure's element may take to appear before its step fails.
    static let recordedElementWaitMs = 2500

    /// A step that names a path parameter's file by its name alone (a Recent Documents item "notes.txt", a window titled
    /// after it) keeps it as `{param:name}`: replayed for another file, the step names that file, never the old one.
    static func namingFiles(_ step: Step, params: [String: String], template: String) -> Step {
        var s = step
        for (k, v) in params where template.contains("{\(k)}") && v.contains("/") {
            let base = (v as NSString).lastPathComponent
            guard base.count >= 3 else { continue }
            let placeholder = "{\(k):name}"
            func swap(_ t: String) -> String {
                t.contains(v) ? t : t.replacingOccurrences(of: NSRegularExpression.escapedPattern(for: base), with: placeholder)
                    .replacingOccurrences(of: base, with: placeholder)
            }
            s.menu = s.menu?.map(swap)
            if let t = s.text { s.text = swap(t) }
            s.expect = s.expect.map { c -> Condition in
                switch c {
                case .windowAppears(let w): return .windowAppears(swap(w))
                case .windowGone(let w): return .windowGone(swap(w))
                default: return c
                }
            }
        }
        return s
    }

    /// Text the goal itself gives (a quoted string, or a URL or path written out): typing it into a search or address
    /// field is what the goal asks for.
    /// A word inside a search field's sentence ("filter by name") does not name it: an item's name would filter a list.
    static func misnamedSearchField(_ step: Step, _ resolved: ResolvedTarget?, goal: String) -> String? {
        guard let el = resolved?.element, isSearchField(el), step.target?.ref == nil, let label = step.target?.label,
              (Resolver.labelScore(pattern: label, names: el.names) ?? 0) < 4, !mentionsSearch(goal) else { return nil }
        // An address the goal writes out belongs in a browser's combined address and search field.
        if let text = step.text, isAddress(text), statedInGoal(text, goal) { return nil }
        return "the only field matching \"\(label)\" is a search or filter field (\(el.names.first ?? el.role)), which the goal does not ask to use"
    }

    /// Text a "change X to Y" goal quotes, typed into a find field to reach it (not a new name for something).
    static func findsTextToChange(_ value: String, _ goal: String) -> Bool {
        PlanScore.goalQuotes(goal).contains(value.trimmingCharacters(in: .whitespacesAndNewlines))
            && goal.range(of: #"(?i)\b(change|modify|correct|fix|update|ändere|ändern)\b"#, options: .regularExpression) != nil
    }

    /// A web address or file path (what an address field takes, unlike a search term or a name).
    static func isAddress(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.contains("://") || t.hasPrefix("/") || t.hasPrefix("~/")
            || t.range(of: #"^[\w-]+(\.[\w-]+)+(/\S*)?$"#, options: .regularExpression) != nil
    }

    static func statedInGoal(_ text: String, _ goal: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return PlanScore.goalQuotes(goal).contains(t) || (t.count >= 6 && goal.contains(t))
    }

    /// Whether typing `text` would repeat a word the goal quotes without asking to write it.
    static func duplicatesNamedText(_ text: String, goal: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, PlanScore.goalQuotes(goal).contains(t) else { return false }
        return goal.range(of: #"(?i)\b(type|write|insert|add|enter|append|paste|tipp\w*|schreib\w*|füg\w*|einfüg\w*|gib\w*)\b"#, options: .regularExpression) == nil
    }

    /// Why untargeted text would miss the field the previous click or focus step aimed it at (another text input kept
    /// the keyboard); nil when it would not.
    /// A dialog that blocks the window behind it also disables the app's menu commands: that, not a missing selection, is
    /// why a command is unavailable then.
    static func blockedMenuReason(_ path: [String], in snap: Snapshot?) -> String? {
        guard let snap, let ref = Resolver.blockingDialog(snap), let dialog = snap.window(ref) else { return nil }
        let name = dialog.title.isEmpty ? "a dialog" : "the dialog \"\(dialog.title)\""
        return "menu command \(path.joined(separator: " › ")) is unavailable while \(name) is open: it blocks the window behind it "
            + "and the app's menus, so finish or close it first"
    }

    static func focusMissedAimedField(_ intended: Fingerprint?, in snap: Snapshot) -> String? {
        guard let intended, let now = focusedElement(snap), let aimed = Resolver.find(intended, in: snap), aimed.ref != now.ref else { return nil }
        if isTextInput(now) { return "keyboard focus stayed in \(now.label ?? now.role) instead of moving to \(aimed.label ?? aimed.role)" }
        // Focus on a window itself means no control has the keyboard: letters typed now reach the app's shortcuts. A key
        // pressed since the click can be such a shortcut and take the keyboard away from the field.
        guard now.role == "AXWindow" else { return nil }
        return "no control has keyboard focus any more (it is on the window \"\(now.label ?? now.title ?? "")\" itself), so \(aimed.label ?? aimed.role) "
            + "would not get the text and its letters would reach the app's shortcuts; click the field again before typing"
    }

    /// Keys that move or delete within a text field, and pauses, leave it the target of the typing that follows.
    static func staysInField(_ step: Step) -> Bool {
        if step.action == .wait { return true }
        guard step.action == .key, step.target == nil, let combo = step.text.flatMap(KeyCombo.init(parsing:)), !combo.modifiers.contains(.command) else { return false }
        return ["end", "home", "left", "right", "up", "down", "backspace", "forward_delete", "delete", "pageup", "pagedown"].contains(combo.key.lowercased())
    }

    /// A text as failure and refusal messages quote it: its beginning when it is long.
    static func quoted(_ text: String) -> String {
        text.count > 80 ? text.prefix(80) + "… (\(text.count) characters)" : text
    }

    static func isStyleCheck(_ c: Condition) -> Bool {
        switch c {
        case .styled: return true
        case .all(let cs): return !cs.isEmpty && cs.allSatisfy(isStyleCheck)
        default: return false
        }
    }

    /// A failure of the visual judge itself (a rejected key, an outage, a timeout), not of what the screen shows.
    static func visualFailure(_ text: String) -> Bool {
        ["visual check unavailable", "no visual choice", "OpenRouter rejected the API key", "OPENROUTER_API_KEY not found",
         "model unavailable:", "model call timed out: judge", "model call timed out: decisions"].contains { text.contains($0) }
    }

    /// An escalating handler is for a dialog that asks about an irreversible step (a window appearing, a sheet, a
    /// "Replace" or "Delete" button); one that escalates on ordinary content ("the word was found") stops nothing real.
    static func handlerApplies(_ h: Handler) -> Bool {
        guard h.steps.contains(where: { $0.action == .escalate }) else { return true }
        func dialogLike(_ c: Condition) -> Bool {
            switch c {
            case .windowAppears: return true
            case .exists(let t):
                return ["AXSheet", "AXDialog", "AXWindow"].contains(t.role ?? "") || [t.label, t.text].compactMap { $0 }.contains { SafetyGate.match($0) != nil }
            case .all(let cs): return cs.contains(where: dialogLike)
            default: return false
            }
        }
        return dialogLike(h.when)
    }

    static func picksGoalColour(_ r: ResolvedTarget?, _ run: Run) -> Bool {
        r?.element?.role == "AXColorWell" && goalColour(run.request.goal) != nil
    }

    /// The one exact colour a goal names ("#FF0000"); nil for none or several.
    static func goalColour(_ goal: String) -> (r: Int, g: Int, b: Int)? {
        let hexes = Set(PlanScore.colours(goal).map { $0.uppercased() })
        return hexes.count == 1 ? ColourSample.parse(hexes.first!) : nil
    }

    /// Whether an element lies inside a web page (an AXWebArea among its ancestors).
    static func inWebArea(_ el: UIElement, _ s: Snapshot) -> Bool {
        var seen = Set<String>()
        var parent = el.parentRef
        while let ref = parent, seen.insert(ref).inserted, let p = s.element(ref) {
            if p.role == "AXWebArea" { return true }
            parent = p.parentRef
        }
        return false
    }

    static func windowIdentity(_ w: WindowInfo) -> String { w.windowId.map(String.init) ?? w.title }

    /// How long the app must stay silent before a window it opened that is not the expected one ends the wait for it.
    static let otherWindowSettleMs = 1200.0
    /// How long the app must stay silent before an unmet completion check is given up.
    static let completionSettleMs = 1500.0

    /// The shortest time between an action and the one that confirms or closes the dialog it was made in.
    static let confirmPacingMs = 250.0

    /// Said of a background drag that did not do what its step expected.
    static let dropHint = " (a drag that drops an item onto another, such as a file onto a folder, needs the real pointer: foreground: true)"

    /// The least time between a step and a command on the document after it (`isDocumentCommand`: Save, Close, Print
    /// and their like). An app takes an edit into its document at the end of the event that made it, partly on
    /// another thread, and a save that starts before that is over waits on the main thread for the document while the
    /// document waits for the main thread: the app hangs for good. The desktop has an edit made through accessibility
    /// taken in when it is made (an event that changes nothing follows the action); this is the margin for what the
    /// app does after that, which no notification reports. A person never saves this soon after a keystroke: it is
    /// pacing, like the gap between keys. By itself, without that event, it left 3 hangs in 100 runs of "new
    /// document, type, Cmd+S" in TextEdit.
    static let commandPacingMs = 250.0

    /// A command of the menus that hold an app's commands on its documents and on itself: by the platform's
    /// convention the application's own menu and the one after it (File), whatever they are called in the app's
    /// language. A shortcut no menu lists, a menu the index does not know, and any command while the menus could not
    /// be read count too: each may act on the document.
    static func isDocumentCommand(_ step: Step, menu: [MenuCommand], held: [Modifier] = []) -> Bool {
        guard isCommand(step) else { return false }
        var first: [String] = []
        for command in menu {
            guard let top = command.path.first.map(Resolver.fold), !first.contains(top) else { continue }
            first.append(top)
            if first.count == 2 { break }
        }
        guard first.count == 2 else { return true }
        switch step.action {
        case .menu:
            guard let top = step.menu?.first.map(Resolver.fold), menu.contains(where: { $0.path.first.map(Resolver.fold) == top }) else { return true }
            return first.contains(top)
        default:
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)).map({ SafetyGate.canonical($0, held: held) }) else { return true }
            let commands = menu.filter { $0.shortcut.flatMap(KeyCombo.init(parsing:)).map { SafetyGate.canonical($0) } == combo }
            return commands.isEmpty || commands.contains { $0.path.first.map(Resolver.fold).map(first.contains) == true }
        }
    }

    /// A menu command or the shortcut of one.
    static func isCommand(_ step: Step) -> Bool {
        switch step.action {
        case .menu: return true
        case .key, .keydown: return step.text.flatMap(KeyCombo.init(parsing:))?.modifiers.contains(.command) == true
        default: return false
        }
    }

    /// Whether a step ends a dialog: it expects a window to go, presses or clicks a button in a dialog or sheet, or
    /// sends Return, Enter or Escape while one is in front.
    static func dismisses(_ step: Step, resolved: ResolvedTarget?, in snap: Snapshot) -> Bool {
        if step.expect?.parts.contains(where: { if case .windowGone = $0 { return true }; return false }) == true { return true }
        switch step.action {
        case .press, .click:
            guard let el = resolved?.element, ["AXButton", "AXMenuButton"].contains(el.role), let window = el.windowRef else { return false }
            return dialogContext(window, in: snap) != nil
        case .key:
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)), combo.modifiers.isEmpty,
                  ["return", "enter", "escape"].contains(combo.key.lowercased()),
                  let front = snap.windows.first(where: \.isFocused)?.ref else { return false }
            return dialogContext(front, in: snap) != nil
        default:
            return false
        }
    }

    /// Return, Enter or Tab sent to whatever has focus: the keys that commit an edit.
    static func isCommitKey(_ s: Step) -> Bool {
        guard s.action == .key, s.target == nil, let c = s.text.flatMap(KeyCombo.init(parsing:)) else { return false }
        return ["return", "enter", "tab"].contains(c.key) && c.modifiers.isEmpty
    }

    /// Replans beyond `maxReplans` allowed while each one starts from a new state.
    static let progressReplans = 3

    /// How often the last step was done, when that is a click or press done three times or more in the run: the goal is
    /// not getting closer, whatever else changed on screen (a highlight, a focus ring, a clock). Nil otherwise.
    static func circling(_ done: [String]) -> Int? {
        guard let last = done.last, let act = last.split(separator: " ").first, ["click", "press", "dclick", "rclick"].contains(String(act)) else { return nil }
        let n = done.filter { $0 == last }.count
        return n >= 3 ? n : nil
    }

    /// A content digest of what accessibility shows (windows and elements, their values, states and frames): equal digests
    /// before and after an action mean the action had no visible effect.
    static func digest(_ snap: Snapshot) -> Int {
        var h = Hasher()
        for w in snap.windows { h.combine(w.ref); h.combine(w.title); h.combine(w.isFocused); h.combine(w.frame.map { Int($0.width) }) }
        for e in snap.elements {
            h.combine(e.role); h.combine(e.title); h.combine(e.value); h.combine(e.enabled); h.combine(e.selected); h.combine(e.focused)
            if let f = e.frame { h.combine(Int(f.x.rounded())); h.combine(Int(f.y.rounded())); h.combine(Int(f.width.rounded())); h.combine(Int(f.height.rounded())) }
        }
        h.combine(snap.elements.count)
        return h.finalize()
    }

    /// Two elements on the same row of the same list (a row and one of its cells, or two cells).
    static func sameRow(_ a: UIElement, _ b: UIElement) -> Bool {
        guard a.windowRef == b.windowRef, let fa = a.frame, let fb = b.frame else { return false }
        return abs(fa.center.y - fb.center.y) < min(fa.height, fb.height) / 2 && fa.intersection(fb) != nil
    }

    static func awaitsWindow(_ c: Condition) -> Bool {
        if case .windowAppears = c { return true }
        if case .all(let cs) = c { return cs.contains(where: awaitsWindow) }
        return false
    }

    static func containsRegionChanged(_ c: Condition) -> Bool {
        if case .regionChanged = c { return true }
        if case .all(let cs) = c { return cs.contains(where: containsRegionChanged) }
        return false
    }

    static func isPointerOrKeys(_ s: Step) -> Bool { [.click, .dclick, .rclick, .key, .type, .drag, .scroll].contains(s.action) }

    /// Controls a real click operates the same way an accessibility press would.
    static let clickableRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXGroup", "AXRow", "AXCell", "AXStaticText",
                                              "AXImage", "AXLink", "AXTab", "AXSwitch", "AXDisclosureTriangle"]

    /// Whether a click at the resolved point presses exactly the resolved control: it is of a kind that takes clicks,
    /// lies inside its window, and nothing the snapshot knows covers the point.
    static func takesAClick(_ resolved: ResolvedTarget?, in snap: Snapshot) -> Bool {
        guard let r = resolved, let el = r.element, clickableRoles.contains(el.role), let frame = el.frame, frame.width >= 4, frame.height >= 4,
              frame.contains(r.point), let window = el.windowRef.flatMap({ snap.window($0) })?.frame, window.contains(r.point) else { return false }
        return control(at: r.point, in: snap)?.ref == el.ref
    }

    /// Qt's accessibility press of a checkable button (a toolbox tool, a check box) is its toggle action: the button shows
    /// the other state, but it is not clicked, so what the app does on a click never happens (the tool is not chosen).
    /// Such a control is clicked as a person clicks it.
    /// A tab (a radio button by role) is selected by its press; the controls of a file panel are drawn by another process,
    /// whose accessibility press is a click.
    static func pressOnlyToggles(_ el: UIElement, app: AppRef, in snap: Snapshot?) -> Bool {
        app.toolkit == "qt" && ["AXCheckBox", "AXRadioButton"].contains(el.role) && el.subrole != "AXTabButton"
            && !(snap.map(panelInFront) ?? false)
    }

    /// Where a click operates `r`: its centre, except on a Qt check box or radio button stretched across a row, which
    /// takes a click only on its box and label, at the leading end (the right one for a label in a right-to-left
    /// script), when nothing else lies there.
    static func clickPoint(_ r: ResolvedTarget, app: AppRef, in snap: Snapshot?) -> ScreenPoint {
        guard let el = r.element, pressOnlyToggles(el, app: app, in: snap), let f = el.frame, f.width > 3 * f.height,
              f.contains(r.point) else { return r.point }
        let rightToLeft = el.label.flatMap { $0.unicodeScalars.first { $0.properties.isAlphabetic } }
            .map { (0x0590...0x08FF).contains($0.value) || (0xFB1D...0xFDFF).contains($0.value) || (0xFE70...0xFEFF).contains($0.value) } ?? false
        let p = ScreenPoint(x: rightToLeft ? f.x + f.width - f.height / 2 : f.x + f.height / 2, y: f.y + f.height / 2)
        if let snap, control(at: p, in: snap)?.ref != el.ref { return r.point }
        return p
    }

    static let pressRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton",
                                          "AXDisclosureTriangle", "AXTab", "AXLink", "AXSwitch"]
    /// Roles a snapshot lists no actions for (they come by the hundred): a press is sent, and the desktop asks the
    /// element itself whether it offers one, clicking it otherwise.
    static let unlistedPressRoles: Set<String> = ["AXCell", "AXRow"]

    /// A click on a list row whose toolkit hides selection must move the highlight onto that row (Qt reports no
    /// selection, and a later command would act on the previous row). One more click, then the step fails.
    private func confirmRow(_ r: ResolvedTarget?, run: Run, click: () async throws -> Void) async throws {
        guard let el = r?.element, let snap = run.snapshot, snap.id == r?.handle?.snapshotId else { return }
        switch try await VerifiedOps.confirmRowSelected(el, in: snap, app: run.app, desktop: desktop, reclick: click) {
        case .confirmed: run.confirmedRow = el.ref
        case .unreadable: return
        case .notSelected: throw DesktopError.failed("\(el.title ?? "the row") did not become the selected row")
        }
    }

    /// Maps a plan step to native actions (accessibility first, then background, then foreground input).
    func act(_ step: Step, resolved: ResolvedTarget?, destination: ResolvedTarget?, app: AppRef, window: UInt32? = nil,
             preference: DeliveryPreference, run: Run) async throws -> DeliveryMode? {
        // An expectation that proves the step's effect is its evidence: the desktop need not look for another.
        let ownEvidence = step.expect.map(Self.provesEffect) ?? false
        func perform(_ a: PrimitiveAction, _ pref: DeliveryPreference = preference) async throws -> ActionOutcome {
            try OperationContext.checkLive()
            let kind = a.inputKind
            // Input of a kind this run proved the app does not take in the background goes as real input.
            let sent: DeliveryPreference = pref == .backgroundFirst && kind.map { run.realInputKinds[app.pid]?.contains($0) == true } == true ? .foreground : pref
            do {
                let o = try await DeliveryHints.$effectEvidence.withValue(!ownEvidence) {
                    try await desktop.perform(a, on: app, preference: sent, window: window)
                }
                if o.mode == .background, let kind { run.stepBackgroundKinds.insert(kind) }
                if o.receipt != nil { run.lastReceipt = o.receipt }
                return o
            } catch DesktopError.notDelivered(let r) {
                if let kind { run.stepBackgroundKinds.insert(kind) }
                throw DesktopError.notDelivered(r)
            }
        }
        func point() throws -> ScreenPoint {
            guard let r = resolved else { throw DesktopError.failed("no target") }
            if r.outsideWindow, let el = r.element {
                throw DesktopError.failed("\(el.ref) \(el.role) lies outside the visible part of its window (scrolled out of view), so the pointer would miss it: scroll it into view first")
            }
            return r.point
        }
        /// Gives the target the keyboard for typed or pasted text. `focused` holds only when the field verifiably has
        /// it; `selectedCell` when a table cell is selected instead (its table keeps the keyboard and edits that cell).
        func takeKeyboard(_ r: ResolvedTarget, fingerprint: Fingerprint?) async throws -> (focused: Bool, selectedCell: Bool) {
            var focused = false
            // A page's focus write can report success while its keystrokes still go to the field the page focused
            // (WebKit in a background window): a page field is clicked, and focus counts only where it landed.
            let web = r.element.flatMap { el in run.snapshot.map { Self.inWebArea(el, $0) } } ?? false
            if !web, let h = r.handle { focused = try await perform(.focus(h)).honored == true }
            if !focused {
                // The click is input the app handles later: an accessibility read or write that follows waits for it.
                if !run.pendingInput { run.inputEventMark = waits.events(app) }
                _ = try await perform(.click(r.point))
                run.pendingInput = true
                if !web { if let h = r.handle { focused = try await perform(.focus(h)).honored == true } else { focused = true } }
                // Some toolkits (Electron) refuse the focus write although the click focused the field: read where focus is.
                if !focused, let fingerprint, let el = r.element, !["AXCell", "AXRow"].contains(el.role) {
                    let landed = await waits.wait(.focused(Target(ref: el.ref, anchor: .element(fingerprint))), app: app, timeoutMs: min(800, max(200, run.remainingMs)))
                    if landed.satisfied { focused = true; run.stale = true }
                }
            }
            // A spreadsheet cell never takes keyboard focus: its table keeps it and edits the selected cell.
            if !focused, let el = r.element, ["AXCell", "AXRow"].contains(el.role), let fingerprint {
                let selected = await waits.wait(.focused(Target(ref: el.ref, anchor: .element(fingerprint))), app: app, timeoutMs: min(1000, max(200, run.remainingMs)))
                if selected.satisfied {
                    run.stale = true
                    return (true, true)
                }
            }
            return (focused, false)
        }
        // Mouse input lands on whatever window is on top at that point, so the target's own window (a dialog that
        // may have reopened behind the main window) is raised first.
        if [.click, .dclick, .rclick, .drag, .hover].contains(step.action) || step.action == .press && resolved?.handle == nil,
           let w = resolved?.element?.windowRef, let sid = resolved?.handle?.snapshotId {
            _ = try? await perform(.raise(ElementHandle(snapshotId: sid, ref: w)), .backgroundFirst)
        } else if [.click, .dclick, .rclick, .drag, .hover, .draw].contains(step.action), resolved?.element == nil, let snap = run.snapshot,
                  let w = Self.targetWindow(step.target, resolved: resolved, in: snap, planning: run.planningSnapshot) {
            _ = try? await perform(.raise(ElementHandle(snapshotId: snap.id, ref: w.ref)), .backgroundFirst)
        }
        switch step.action {
        case .press where Self.picksGoalColour(resolved, run), .click where Self.picksGoalColour(resolved, run):
            // Opening a colour well to pick the one colour the goal names: the executor sets it exactly instead.
            return try await ColourPanel.set(well: resolved!.element!, to: Self.goalColour(run.request.goal)!, engine: self, run: run)
        case .press:
            if run.pressThroughQueue, let r = resolved {
                let mode = try await perform(.click(Self.clickPoint(r, app: app, in: run.snapshot))).mode
                try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
                return mode
            }
            // A press that would only toggle the control is a click also where the queue asked for none (a key held, real
            // input); out of view it is refused, as a click is.
            if let r = resolved, let el = r.element, Self.pressOnlyToggles(el, app: app, in: run.snapshot) {
                _ = try point()
                return try await perform(.click(Self.clickPoint(r, app: app, in: run.snapshot))).mode
            }
            if preference == .foreground, run.request.delivery != .foreground, let r = resolved, r.element?.frame != nil,
               let role = r.element?.role, Self.clickableRoles.contains(role) {
                let mode = try await perform(.click(r.point)).mode
                try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
                return mode
            }
            if let r = resolved, let h = r.handle, let el = r.element,
               el.actions.contains("AXPress") || Self.pressRoles.contains(el.role) || Self.unlistedPressRoles.contains(el.role) {
                let mode = try await perform(.press(h)).mode
                try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
                return mode
            }
            let mode = try await perform(.click(try point())).mode
            try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
            return mode
        case .click where !(step.modifiers ?? []).isEmpty:
            // A click with modifiers held (extend a selection, add to it) is that gesture, never a plain press.
            return try await perform(.click(try point(), modifiers: step.modifiers ?? [])).mode
        case .click where resolved?.outsideWindow == true && resolved?.handle != nil && resolved?.element?.actions.contains("AXPress") == true:
            // Scrolled out of view, a control that takes a press is pressed where the pointer cannot reach it, once the
            // input before it has been handled. A press that would only toggle it is no click.
            if let el = resolved?.element, Self.pressOnlyToggles(el, app: app, in: run.snapshot) {
                throw DesktopError.failed("\(el.role) \"\(el.label ?? el.ref)\" is out of view, and pressing it through accessibility would only toggle it: scroll it into view first")
            }
            await settleInput(run)
            return try await perform(.press(resolved!.handle!)).mode
        case .click:
            // A click on a value control sets it where it lands (a slider spin box); to type into it, it is focused instead.
            if let el = resolved?.element, ["AXIncrementor", "AXSlider"].contains(el.role), let h = resolved?.handle,
               run.nextStep.map({ [.type, .key].contains($0.action) }) == true {
                await settleInput(run)
                if try await perform(.focus(h)).honored == true { return .accessibility }
            }
            // In the background a button is pressed through accessibility, which reaches a window that is not key; with
            // real input (`foreground`) a click is a click.
            if preference != .foreground, let r = resolved, let h = r.handle, let el = r.element, Self.pressRoles.contains(el.role),
               el.actions.contains("AXPress"), !Self.pressOnlyToggles(el, app: app, in: run.snapshot) {
                await settleInput(run)
                return try await perform(.press(h)).mode
            }
            if let r = resolved, r.element.map({ Self.pressOnlyToggles($0, app: app, in: run.snapshot) }) == true {
                _ = try point()
                return try await perform(.click(Self.clickPoint(r, app: app, in: run.snapshot))).mode
            }
            let mode = try await perform(.click(try point())).mode
            try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
            // The click gives a text field the keyboard a moment later. Keys that follow at once would still go to
            // whatever had it before (the document, where they are commands), so the field is waited for.
            if let el = resolved?.element, Self.isTextInput(el), let snap = run.snapshot, snap.id == resolved?.handle?.snapshotId,
               run.nextStep.map({ [.type, .key, .paste, .keydown].contains($0.action) && $0.target == nil }) == true {
                let field = Target(ref: el.ref, anchor: .element(Resolver.fingerprint(of: el, in: snap)))
                if await waits.wait(.focused(field), app: app, timeoutMs: min(600, max(150, run.remainingMs))).satisfied { run.stale = true }
            }
            return mode
        case .dclick:
            return try await perform(.click(try point(), count: 2, modifiers: step.modifiers ?? [])).mode
        case .rclick:
            return try await perform(.click(try point(), button: .right, modifiers: step.modifiers ?? [])).mode
        case .hover:
            return try await perform(.hover(try point(), dwellMs: 300), .foreground).mode
        case .focus:
            if !run.explicit, let reason = Self.misnamedSearchField(step, resolved, goal: run.request.goal) { throw DesktopError.refused(reason + ", so it was not focused") }
            if let h = resolved?.handle {
                let o = try await perform(.focus(h))
                if o.honored == true { return o.mode }
            }
            let mode = try await perform(.click(try point())).mode
            // Keys that follow go wherever focus is: a focus step that did not take must stop the program. Some toolkits
            // (WebKit, Electron) refuse the focus write although the click focused the field: where focus is decides.
            if let h = resolved?.handle, try await perform(.focus(h)).honored != true {
                var landed = false
                if let el = resolved?.element, let snap = run.snapshot, snap.id == h.snapshotId {
                    let fp = Resolver.fingerprint(of: el, in: snap)
                    landed = await waits.wait(.focused(Target(ref: el.ref, anchor: .element(fp))), app: app, timeoutMs: min(800, max(200, run.remainingMs))).satisfied
                }
                guard landed else { throw DesktopError.failed("\(step.target?.description ?? "the target") did not take keyboard focus") }
                run.stale = true
            }
            return mode
        case .type, .set:
            var step = step, resolved = resolved
            // A colour well's value cannot be written: it is set through the shared Colors panel.
            if step.action == .set, let el = resolved?.element, el.role == "AXColorWell", let rgb = ColourSample.parse(step.text ?? "") {
                return try await ColourPanel.set(well: el, to: rgb, engine: self, run: run)
            }
            if !run.explicit, let reason = Self.misnamedSearchField(step, resolved, goal: run.request.goal) { throw DesktopError.refused(reason + ", so nothing was written") }
            // Where keyboard focus is now, looked up once for all the checks below.
            var focusLook: Snapshot?
            func focusProbe() async -> Snapshot? {
                if focusLook == nil { focusLook = try? await freshSnapshot(run) }
                return focusLook
            }
            // A new window (another document) took focus after the plan was made: a target in a window that lost focus is
            // the old document, which the plan did not mean once it opened a new one. Replan from what is in front.
            if let el = resolved?.element, let w = el.windowRef, let snap = run.snapshot, let focusedNow = snap.windows.first(where: \.isFocused),
               focusedNow.ref != w, snap.window(w)?.isFocused == false, let planned = run.planningSnapshot?.windows.first(where: \.isFocused),
               Self.windowIdentity(planned) != Self.windowIdentity(focusedNow), !SystemDialogs.isPath(step.text ?? "") {
                throw DesktopError.refused("\(step.target?.description ?? "the target") is in a window that lost focus to \"\(focusedNow.title)\" since the plan was made, so nothing was typed")
            }
            // A path a step aims at the Go-to-folder field itself is that field's text, entered as written.
            // So is one typed while that field has the keyboard (the caller opened the sheet itself).
            let pathSnap = SystemDialogs.isPath(step.text ?? "") && !SystemDialogs.isGoToField(resolved?.element) ? try await currentSnapshot(run) : nil
            let pathField = pathSnap.flatMap { snap in resolved ?? snap.elements.first(where: \.focused).map { Resolver.resolved($0, snap, via: "focused") } }
            if let snap = pathSnap, !SystemDialogs.isGoToField(pathField?.element) {
                let field = pathField
                if SystemDialogs.openPanelWindow(in: snap) != nil {
                    let mode = try await SystemDialogs.openPath(step.text ?? "", engine: self, run: run)
                    run.openedThroughPanel = true
                    return mode
                }
                let nameField = field.flatMap { SystemDialogs.isSavePanelField($0.element, in: snap) ? $0 : nil }
                    ?? snap.elements.first { $0.identifier == "saveAsNameTextField" }.map { Resolver.resolved($0, snap, via: "save panel") }
                if let nameField {
                    return try await SystemDialogs.enterPath(step.text ?? "", field: nameField, engine: self, run: run)
                }
            }
            let value = step.text ?? ""
            // Typing a word the goal names into text that already holds it inserts a second copy; a goal that acts on the
            // word (make it bold, colour it) wants it selected.
            if step.action == .type, Self.duplicatesNamedText(value, goal: run.request.goal) {
                var field = resolved?.element
                if field == nil { field = await focusProbe().flatMap(Self.focusedElement) }
                if let field, ["AXTextArea", "AXTextField"].contains(field.role), (field.value ?? "").contains(value), !Self.isSearchField(field),
                   !field.names.contains(where: { n in UIWords.groups.first { $0[0] == "replace" }!.contains { Resolver.fold(n).hasPrefix(Resolver.fold($0)) } }) {
                    throw DesktopError.refused("typing \"\(Self.quoted(value))\" would insert a second copy into text that already holds it; to act on the existing text, select it (select T \"\(Self.quoted(value))\")")
                }
            }
            var selectedCell = false
            if resolved == nil, step.action == .type { await settleInput(run) }
            if resolved == nil, step.action == .type, run.fieldMayOpen, value.contains(where: { !$0.isNewline && $0 != "\t" }) { await awaitTextFocus(run) }
            // The click before this was aimed at a text field: typing must not go into another field that kept focus.
            if resolved == nil, step.action == .type, run.typingTarget != nil, let snap = await focusProbe(),
               let reason = Self.focusMissedAimedField(run.typingTarget, in: snap) {
                throw DesktopError.refused(reason + ", so nothing was typed")
            }
            if resolved == nil, step.action == .type, !run.explicit, let snap = await focusProbe(), let f = Self.focusedElement(snap),
               Self.isSearchField(f), !Self.mentionsSearch(run.request.goal),
               !(Self.isAddress(value) && Self.statedInGoal(value, run.request.goal)), !Self.findsTextToChange(value, run.request.goal) {
                throw DesktopError.refused("keyboard focus is in a search or filter field (\(f.names.first ?? f.role)), which the goal does not ask to use")
            }
            // A focused button takes no text: the letters would reach the app's shortcuts.
            if resolved == nil, step.action == .type, !run.explicit, let snap = await focusProbe() {
                if let f = Self.focusedElement(snap), Self.takesNoText.contains(f.role) {
                    throw DesktopError.refused("keyboard focus is on \(f.label.map { "\"\($0)\"" } ?? "a control") (\(f.role)), which takes no text, so nothing was typed; focus a text field first")
                }
                // A name the goal gives is meant for a text field; on a non-text surface its letters may trigger shortcuts. (Keypads
                // take digits and operators, which stay allowed.)
                if value.contains(where: \.isLetter), Self.statedInGoal(value, run.request.goal), Self.focusIsNonTextSurface(snap) {
                    throw DesktopError.refused("no text field has keyboard focus (it is on a non-text document surface, where letters act as shortcuts), so \"\(Self.quoted(value))\" was not typed; open the field first and check that it appears")
                }
            }
            // A number typed into a field that shows a number (a spin box, a quantity) is its new value: inserted at the
            // caret it joins the old digits ("1500" and "640" make "1500640", an image too large for memory).
            if step.action == .type, Self.isNumber(value) {
                let snap = resolved == nil ? await focusProbe() : run.snapshot
                if let field = resolved?.element ?? snap.flatMap(Self.focusedElement), let snap, Self.replacesNumber(value, in: field) {
                    if resolved == nil { resolved = Resolver.resolved(field, snap, via: "focused") }
                    // A Return or Tab written after the number is the key that follows it, not part of the value.
                    let keys = Self.trailingKeys(value)
                    if !keys.isEmpty {
                        // The key commits what the field holds, and it goes to whatever has the keyboard: the field
                        // takes the keyboard first, as it does for a person who types the number there. Written into
                        // a field without it, the number shows and is never applied, and the key reaches the document
                        // behind (a table moved its selection).
                        if let r = resolved, let el = r.element, !el.focused {
                            let known = run.snapshot.flatMap { $0.id == r.handle?.snapshotId ? Resolver.fingerprint(of: el, in: $0) : nil }
                            guard try await takeKeyboard(r, fingerprint: known).focused else {
                                throw DesktopError.failed("\(step.target?.description ?? "the field") did not take keyboard focus, so nothing was typed")
                            }
                            await settleInput(run)
                        }
                        var number = step
                        number.action = .set
                        number.text = String(value.dropLast(keys.count))
                        let following = run.nextStep
                        run.nextStep = Step(id: step.id, action: .key, text: keys[0].key)
                        defer { run.nextStep = following }
                        var mode = try await act(number, resolved: resolved, destination: destination, app: app, window: window,
                                                 preference: preference, run: run)
                        // The keys are queued input: the step is told as one, so what follows waits for them.
                        for key in keys { mode = try await perform(.key(key)).mode }
                        // The key a check of the number waited for has been sent with it. The number and the key did go
                        // out: a check that still misses leaves the step unverified, not undone.
                        if let check = run.deferredCheck {
                            run.deferredCheck = nil
                            let o = await run.measureWait { await waits.wait(check, app: run.app, timeoutMs: min(2500, max(200, run.remainingMs))) }
                            run.stale = true
                            if !o.satisfied { run.appliedUnverified = "after committing the typed number, \(o.detail ?? "\(check) not met")" }
                        }
                        return mode
                    }
                    step.action = .set
                }
            }
            let fingerprint = resolved?.element.flatMap { el in run.snapshot.flatMap { $0.id == resolved?.handle?.snapshotId ? Resolver.fingerprint(of: el, in: $0) : nil } }
            // Text written through accessibility shows in the field, but only typed text is an edit the app reacts to
            // outside AppKit's own controls: such a field gets the text typed, and written only if it cannot take keys.
            let typedOnly = step.action == .set && resolved?.element.map { el in run.snapshot.map { Self.mustBeTyped(el, app: app, in: $0) } ?? false } == true
            if step.action == .set, !typedOnly, let h = resolved?.handle {
                let mark = waits.events(app)
                let o = try await perform(.setValue(h, value))
                if o.honored == true, try await valueTook(fingerprint, value, run: run, since: mark) != false { return o.mode }
                // Some controls apply a written value a moment later (the read-back right after the write still shows the
                // old one): when the element shows the value once the app has settled, the write took.
                if o.honored != true, try await valueTook(fingerprint, value, run: run, since: mark) == true { return o.mode }
            }
            if let r = resolved, step.action == .set || !(r.element?.focused ?? false) {
                // Focus the field; for `set` the app ignored the value write (common in Qt), so replace the text with real
                // input. Keys go to whatever has keyboard focus, so nothing is typed unless the field verifiably has it.
                let (focused, cell) = try await takeKeyboard(r, fingerprint: fingerprint)
                selectedCell = cell
                await settleInput(run)
                // Pages report keyboard focus unreliably (WebKit while its app is inactive): a page field whose focus cannot be
                // confirmed takes the text as a value write, never as keystrokes sent blind.
                if !focused, let el = r.element, let h = r.handle, let snap = run.snapshot, Self.inWebArea(el, snap) {
                    let mark = waits.events(app)
                    let text = step.action == .type ? (el.value ?? "") + value : value
                    if try await perform(.setValue(h, text)).honored == true, try await valueTook(fingerprint, text, run: run, since: mark) != false {
                        return .accessibility
                    }
                }
                if !focused, typedOnly, let h = r.handle {
                    let mark = waits.events(app)
                    if try await perform(.setValue(h, value)).honored == true, try await valueTook(fingerprint, value, run: run, since: mark) != false {
                        return .accessibility
                    }
                }
                guard focused else {
                    throw DesktopError.failed("\(step.target?.description ?? "the field") did not take keyboard focus, so nothing was typed")
                }
            }
            // A focus write can be accepted without the control taking the keyboard (a slider spin box edits only after a
            // double click): select-all and the text would then reach the document behind it, where they are commands.
            // They are sent only while keyboard focus verifiably sits in a text input.
            if step.action == .set, !selectedCell, resolved?.element != nil {
                var now = await desktop.focusedElement(app)
                if now == nil, let look = try? await freshSnapshot(run) { now = Self.focusedElement(look) }
                guard let now, Self.isTextInput(now) else {
                    throw DesktopError.failed("\(step.target?.description ?? "the field") did not take the keyboard for typing, so nothing was typed")
                }
                // Another field having the keyboard is no better than none: the text would replace what that one holds.
                if let wanted = resolved?.element, !Self.sameField(now, wanted) {
                    throw DesktopError.failed("the keyboard is in \(now.role) \"\((now.label ?? now.value ?? "").prefix(40))\", not in \(step.target?.description ?? "the field"), so nothing was typed")
                }
            }
            // Cmd+A in a spreadsheet selects every cell; typing into a selected cell replaces its content anyway.
            if step.action == .set, !selectedCell { _ = try await perform(.key(KeyCombo(key: "a", modifiers: [.command]))) }
            let replacing = step.action == .type && resolved == nil ? run.replacing : nil
            let editorHandle = replacing == nil ? nil : run.replacingHandle
            run.replacing = nil
            run.replacingHandle = nil
            if let editor = replacing {
                // The editor is read by itself where the desktop can do that; the whole window is walked only otherwise.
                var holdsFocus: Bool?
                if let h = editorHandle, let now = await desktop.refresh(h, app: app) {
                    if now.focused {
                        holdsFocus = true
                    } else if let focused = await desktop.focusedElement(app) {
                        holdsFocus = Self.sameField(focused, now)
                    }
                }
                if holdsFocus == nil {
                    holdsFocus = (try? await freshSnapshot(run)).map { snap in Self.focusedElement(snap).map { Resolver.find(editor, in: snap)?.ref == $0.ref } ?? false } ?? false
                }
                guard holdsFocus == true else {
                    throw DesktopError.refused("the text editor lost keyboard focus before typing, so nothing was typed")
                }
            }
            let typed = waits.events(app)
            let mode: DeliveryMode
            do {
                mode = try await perform(.type(value)).mode
            } catch DesktopError.notDelivered(let reason) where replacing != nil {
                // The select-all before it went the same way: typing it again as real input would add to the text instead
                // of replacing it.
                throw DesktopError.failed(reason)
            }
            if let editor = replacing {
                // Everything was selected, so the editor must now show exactly the typed text (not merely contain it).
                _ = await waits.quiet(app, since: typed)
                var shown: String?
                if let h = editorHandle, let now = await desktop.refresh(h, app: app) {
                    shown = now.value
                    run.stale = true
                } else if let now = Resolver.find(editor, in: try await freshSnapshot(run)) {
                    shown = now.value
                }
                if let shown, Resolver.fold(shown) != Resolver.fold(value) {
                    throw DesktopError.failed("the editor shows \"\(Self.quoted(shown))\" after typing \"\(Self.quoted(value))\"")
                }
            }
            // A cell shows typed text only once the edit is committed (Return), which the plan's next step does; so does a
            // spin box (Qt applies a typed number on Return): its check waits for that key.
            if step.action == .set, !selectedCell, Self.appliesOnCommit.contains(resolved?.element?.role ?? ""), run.nextStep.map(Self.isCommitKey) == true,
               let target = resolved.flatMap({ r in r.element.map { Target(ref: $0.ref, anchor: fingerprint.map { .element($0) }) } }) {
                run.deferredCheck = .valueEquals(target, value)
                return mode
            }
            // Otherwise the control applies what was typed only when the edit ends: a key commits it before the read-back.
            if step.action == .set, !selectedCell, let el = resolved?.element, Self.appliesOnCommit.contains(el.role) {
                // Outside a dialog, Return commits without a default button to press, and Tab may be the app's own
                // command (canvas apps bind it to a view mode).
                let inDialog = run.snapshot.flatMap { snap in el.windowRef.flatMap { Self.dialogContext($0, in: snap) } } != nil
                _ = try await perform(.key(KeyCombo(key: inDialog ? "tab" : "return")))
            }
            if step.action == .set, !selectedCell, let shown = try await valueTook(fingerprint, value, run: run, since: typed).flatMap({ $0 ? nil : run.lastShownValue ?? "" }) {
                throw DesktopError.failed("\(step.target?.description ?? "the field") shows \"\(Self.quoted(shown))\" after setting \"\(Self.quoted(value))\"")
            }
            return mode
        case .select:
            // `select` marks text; a control that offers a choice takes it as its value.
            if let el = resolved?.element, ["AXPopUpButton", "AXComboBox", "AXMenuButton", "AXRadioGroup", "AXSlider"].contains(el.role) {
                throw DesktopError.refused("select marks text inside a text element; to choose \"\(Self.quoted(step.text ?? ""))\" in this \(el.role), use set \(step.target?.description ?? el.ref) \"\(Self.quoted(step.text ?? ""))\"")
            }
            let o = try await perform(.selectText(resolved?.handle, step.text ?? ""))
            if o.honored == false { throw DesktopError.failed(o.note ?? "the selection did not take") }
            return o.mode
        case .key:
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)) else { throw DesktopError.failed("bad key combo \(step.text ?? "")") }
            // A planner that presses Tab to leave a field it never entered would switch the app's view instead (canvases
            // bind Tab and plain letters to tools and view modes). A key the caller wrote, or a letter a plan presses as
            // a tool shortcut, is meant as that key.
            if !run.explicit, combo.modifiers.isEmpty, combo.key.lowercased() == "tab",
               let snap = try? await currentSnapshot(run), Self.focusIsNonTextSurface(snap) {
                throw DesktopError.refused("\(combo) would reach a non-text document surface, where it switches the app's view instead of moving between fields")
            }
            // Select-all before typing means "replace this text"; without a text field in focus it selects the app's
            // content instead and the typing goes wherever focus happens to be.
            if combo.modifiers == [.command], combo.key.lowercased() == "a", run.nextStep?.action == .type, run.nextStep?.target == nil {
                await settleInput(run)
                let snap = try? await freshSnapshot(run)
                guard let snap, let editor = Self.focusedElement(snap), Self.isTextInput(editor) else {
                    // An app that draws its own interface exposes no text field to tell either way: the caller who wrote
                    // the keys, and sees the app's picture, knows where they go. Typing there is not checked either.
                    if run.explicit, let snap, let w = snap.windows.first(where: \.isFocused)?.ref, ObservationRenderer.drawnWindows(snap).contains(w) {
                        return try await perform(.key(combo)).mode
                    }
                    throw DesktopError.refused("cmd+a before typing needs a text field with keyboard focus, and none has it")
                }
                let mode = try await perform(.key(combo)).mode
                // The next typing replaces this editor's text: it must still have focus then, and show exactly the text.
                run.replacing = Resolver.fingerprint(of: editor, in: snap)
                run.replacingHandle = ElementHandle(snapshotId: snap.id, ref: editor.ref)
                return mode
            }
            return try await perform(.key(combo)).mode
        case .menu:
            do {
                let o = try await perform(.menu(step.menu ?? []))
                // A background app's menu items keep the enabled states they had when it was last active: a press that
                // showed nothing while a dialog blocks the app hit a command the dialog disabled.
                if o.receipt == .uncertain, let reason = Self.blockedMenuReason(step.menu ?? [], in: run.snapshot) {
                    throw DesktopError.failed(reason)
                }
                return o.mode
            } catch DesktopError.failed(let reason) where reason.hasPrefix("menu command is disabled") {
                throw DesktopError.failed(Self.blockedMenuReason(step.menu ?? [], in: run.snapshot) ?? reason)
            } catch DesktopError.failed(let reason) where reason.hasPrefix("menu command not found") {
                let commands = (try? await desktop.menuIndex(run.app)) ?? []
                throw DesktopError.failed(MenuHints.notFound(step.menu ?? [], in: commands) ?? reason)
            }
        case .drag:
            guard let a = resolved?.point, let b = destination?.point else { throw DesktopError.failed("drag needs two targets") }
            // Drag and drop as a hand does it: hold after pressing (apps start a drag session only after a pause and a
            // few points of movement), then hover over the destination so it can accept the drop before release.
            guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { throw DesktopError.failed("the drag has no finite end points") }
            let n = min(2_000, max(8, Int(a.distance(to: b) / 6)))
            let nudge = ScreenPoint(x: a.x + (b.x > a.x ? 4 : -4), y: a.y + (b.y > a.y ? 4 : -4))
            let path = Array(repeating: a, count: 12) + Array(repeating: nudge, count: 12) + (0...n).map { i -> ScreenPoint in
                let t = Double(i) / Double(n)
                return ScreenPoint(x: nudge.x + (b.x - nudge.x) * t, y: nudge.y + (b.y - nudge.y) * t)
            } + Array(repeating: b, count: 36)
            return try await perform(.drag(path, modifiers: step.modifiers ?? [])).mode
        case .scroll:
            let snap = try await currentSnapshot(run)
            let p = resolved?.point ?? (snap.windows.first(where: \.isFocused)?.frame?.center ?? ScreenPoint(x: 0, y: 0))
            return try await perform(.scroll(p, dx: (step.amountX ?? 0) * 40, dy: (step.amount ?? 3) * 40, modifiers: step.modifiers ?? [])).mode
        case .wait:
            // A step built in code or read from a stored skill is bounded here as a parsed one is.
            let pause = step.amount.map { $0.isFinite ? min(600_000, max(0, $0)) : 0 } ?? 300
            try? await Task.sleep(nanoseconds: UInt64(pause) * 1_000_000)
            try OperationContext.checkLive()
            return nil
        case .launch:
            try OperationContext.checkLive()
            let launched = try await desktop.launch(step.text ?? app.name)
            if safety.isDenied(launched) { throw DesktopError.refused("\(launched.name) is on the deny list") }
            run.app = launched
            await waits.listen(launched)
            return nil
        case .activate:
            try OperationContext.checkLive()
            try await desktop.activate(app)
            return .foreground
        case .draw:
            let (clamped, options) = try Self.drawing(step, resolved: resolved, in: run.snapshot, planning: run.planningSnapshot)
            return try await perform(.draw(clamped, pacingMicros: Int((options.eventInterval * 1_000_000).rounded()), modifiers: step.modifiers ?? [])).mode
        case .paste:
            let text = step.text ?? ""
            guard !text.isEmpty else { throw DesktopError.failed("paste needs a text") }
            // Pasted text reaches wherever the keyboard is, as typed text does: it goes only to the field meant for it.
            if let r = resolved, !(r.element?.focused ?? false) {
                let fingerprint = r.element.flatMap { el in run.snapshot.flatMap { $0.id == r.handle?.snapshotId ? Resolver.fingerprint(of: el, in: $0) : nil } }
                let (focused, _) = try await takeKeyboard(r, fingerprint: fingerprint)
                run.stale = true
                // The paste reads the field's text before it pastes, as the baseline that shows the text arrived.
                await settleInput(run)
                // A page field whose focus cannot be confirmed takes the text as a value write, as typing does.
                if !focused, let el = r.element, let h = r.handle, let snap = run.snapshot, Self.inWebArea(el, snap) {
                    let mark = waits.events(app)
                    let value = (el.value ?? "") + text
                    if try await perform(.setValue(h, value)).honored == true, try await valueTook(fingerprint, value, run: run, since: mark) != false {
                        return .accessibility
                    }
                }
                guard focused else {
                    throw DesktopError.failed("\(step.target?.description ?? "the field") did not take keyboard focus, so nothing was pasted")
                }
            }
            if resolved == nil {
                await settleInput(run)
                if run.typingTarget != nil, let snap = try? await freshSnapshot(run), let reason = Self.focusMissedAimedField(run.typingTarget, in: snap) {
                    throw DesktopError.refused(reason + ", so nothing was pasted")
                }
            }
            return try await perform(.paste(text)).mode
        case .keydown, .keyup:
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)) else { throw DesktopError.failed("bad key \(step.text ?? "")") }
            let mode = try await perform(step.action == .keydown ? .keyDown(combo) : .keyUp(combo)).mode
            if step.action == .keydown { run.target?.hold(combo) } else { run.target?.release(combo) }
            return mode
        case .escalate, .call:
            return nil
        }
    }
}

/// One-line description of a step (shared by results and replanning prompts).
public func PlanDSL_describe(_ s: Step) -> String {
    var parts = [s.action.rawValue]
    switch s.action {
    case .menu: parts.append("\"" + (s.menu ?? []).joined(separator: " › ") + "\"")
    case .key: parts.append(s.text ?? "")
    case .type, .set, .select:
        // A named input's whole value would reach progress, results and replan prompts; the cut stays well above the
        // length of the values admission looks for among the steps already done.
        if let t = s.target { parts.append(t.description) }
        let text = s.text ?? ""
        parts.append(text.count > 200 ? "\"\(text.prefix(200))…\" (\(text.count) characters)" : "\"\(text)\"")
    case .wait: parts.append("\(Int(s.amount.map { $0.isFinite ? min(600_000, max(0, $0)) : 0 } ?? 0)) ms")
    // Path data, pasted tables, held keys and gestures with modifiers are written as the plan language writes them, cut
    // where they are long.
    case .draw, .paste, .keydown, .keyup: return PlanDSL.brief(s)
    case _ where !(s.modifiers ?? []).isEmpty || s.amountX != nil: return PlanDSL.brief(s)
    case .launch, .escalate, .call: parts.append("\"\(s.text ?? "")\"")
    default:
        if let t = s.target { parts.append(t.description) }
        if let t = s.to { parts.append("→ \(t.description)") }
    }
    return parts.joined(separator: " ")
}
