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

    public init(desktop: DesktopIO, planner: Planner?, grounder: VisualGrounder? = nil, checker: ScreenChecker? = nil,
                memory: SkillMemory? = nil, safety: SafetyGate = SafetyGate(), renderer: ObservationRenderer = ObservationRenderer(),
                sessionId: String = "rcu", maxReplans: Int = 2) {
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

    // MARK: Observation

    public func observe(_ app: AppRef, budget: Int? = nil, withMenu: Bool = true) async throws -> (Snapshot, String) {
        var snap = try await desktop.snapshot(app, options: SnapshotOptions())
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
        let start = DispatchTime.now()
        var timing = Timing()
        var records: [StepRecord] = []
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
        /// The text input the last step resolved, and the one the previous click or focus step aimed typing at.
        var lastResolvedTextInput: Fingerprint?
        var typingTarget: Fingerprint?
        /// The visual judge failed for a reason that is not the screen (rejected key, outage, timeouts): replans avoid it.
        var visualUnavailable = false
        /// The element whose row highlight the last click confirmed.
        var confirmedRow: String?
        /// What the desktop reported about the last input it sent.
        var lastReceipt: DeliveryReceipt?
        /// What the goal must achieve (set before planning).
        var contract: GoalContract?
        /// The focused editor whose text the last select-all is about to have replaced by typing.
        var replacing: Fingerprint?
        /// Notification count just before the last keyboard/mouse input, so the barrier can tell whether it was processed.
        var inputEventMark = 0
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
        /// Every step that took effect (handlers and called procedures included) with the time it started.
        var timeline: [(step: Step, started: Date)] = []
        let progress: (@Sendable (String) -> Void)?

        init(_ r: GoalRequest, app: AppRef, progress: (@Sendable (String) -> Void)?) {
            request = r
            self.app = app
            self.progress = progress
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
                await self.runWithinBudget(request, fixedProgram: fixedProgram, progress: tracked)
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

    static let budgetGraceMs = 3_000

    private func runWithinBudget(_ request: GoalRequest, fixedProgram: Program?, progress: (@Sendable (String) -> Void)?) async -> GoalResult {
        let started = DispatchTime.now()
        let timing = Timing()
        func finish(_ r: Run?, _ status: GoalStatus, _ summary: String, observation: String? = nil, pending: String? = nil,
                    skill: SkillUse? = nil) -> GoalResult {
            var t = r?.timing ?? timing
            t.totalMs = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
            if let ledger = OperationContext.current?.requests { t.account(ledger) }
            return GoalResult(status: status, summary: summary, steps: r?.records ?? [], timing: t, observation: observation,
                              pending: pending, skill: skill, app: r?.app.name)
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
        let run = Run(request, app: app, progress: progress)
        let previousFront = await desktop.frontmostApp()
        await waits.listen(app)

        // Observe.
        var observation: String = ""
        do {
            try await run.measure(\.observeMs) {
            if fixedProgram != nil {
                // A given program needs targets, not a planning observation: no OCR, menu index or rendering.
                var snap = try await desktop.snapshot(app, options: SnapshotOptions())
                visibleText.apply(&snap)
                run.snapshot = snap
                run.planningSnapshot = snap
                observation = ""
            } else {
                let (snap, text) = try await observe(app)
                run.snapshot = snap
                run.planningSnapshot = snap
                observation = text
            }
            run.stale = false
            }
        } catch {
            return finish(run, .needsHelp, "could not observe \(app.name): \(error)")
        }

        // What the goal must achieve, fixed before any plan: plans may add checks but cannot replace these.
        var contract = GoalContract.derive(goal: request.goal, criterion: request.successCriterion)
        if let a = contract.activation,
           Resolver.labelScore(pattern: NSRegularExpression.escapedPattern(for: a), names: [app.name, app.bundleId ?? ""]) == nil {
            contract.activation = nil
        }
        run.contract = contract
        let files = OperationContext.current?.files
        for path in contract.outputs { files?.register(path, desktop.fileStamp(path)) }
        func accept(_ p: Program) -> Program {
            // A file a plan checks counts only when written from now on, not because an older copy exists.
            for path in Self.filePaths(p.resolved) { files?.register(path, desktop.fileStamp(path)) }
            return Self.anchored(p, in: run.planningSnapshot)
        }

        // Skill memory or plan.
        var program: Program
        var skill: Skill?
        var skillUse: SkillUse?
        let replanBudget = fixedProgram == nil ? maxReplans : 0
        if let fixedProgram {
            program = accept(fixedProgram)
        } else if let memory, let (s, params) = memory.match(goal: request.goal, app: app, language: Self.language),
                  Self.trustedForReplay(s, contract: contract) {
            skill = s
            program = s.program
            program.params.merge(params) { _, new in new }
            program = accept(program)
            run.fingerprints = s.fingerprints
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
            if let (snap, text) = try? await run.measure(\.observeMs, { try await observe(app) }) {
                run.snapshot = snap
                run.planningSnapshot = snap
                run.stale = false
                observation = text
            }
        }
        func alreadyDone() -> String {
            let done = Self.readable(run.performed, fingerprints: run.fingerprints, params: program.params)
                .enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "; ")
            return done.isEmpty ? "" : " Already done: \(done). Do not redo these."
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
            let fresh = run.planningSnapshot.map { planStates.insert(Self.digest($0)).inserted } ?? false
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
            let fresh = run.planningSnapshot.map { planStates.insert(Self.digest($0)).inserted } ?? false
            if !fresh {
                guard stuck < replanBudget else { return false }
                stuck += 1
            }
            continuations += 1
            run.pass += 1
            return true
        }
        func continueFromScreen(_ note: String, after step: Step?) async -> Bool {
            guard let next = await plan(run, observation: observation, failure: nil, previous: program, continuation: note) else { return false }
            program = continuing(next)
            let completed = Self.performed(run.records).map(\.description)
            let repeated = max(Self.restartedPrefix(program, completed: completed),
                               step == nil ? 0 : Self.repeatedTail(program, completed: completed, failed: ""))
            if repeated > 0 {
                progress?("skipping \(repeated) planned step(s) that repeat work already done")
                program.steps.removeFirst(repeated)
            }
            return true
        }
        var verified = false
        var unresolved: [String] = []
        while true {
            let resolvedProgram = program.resolved
            var outcome = await execute(resolvedProgram, source: program, run: run)
            // A remembered procedure or a given program has no planner to continue with: an unforeseen reaction fails it.
            if case .checkpoint(let step, let reason) = outcome, skill != nil || replanBudget == 0 { outcome = .failed(step: step, reason: reason) }
            if case .cancelled(let step, let reason) = outcome { return cancelled(run, reason, at: step) }
            if case .failed = outcome, let reason = Self.cancellationReason() { return cancelled(run, reason) }
            switch outcome {
            case .cancelled:
                break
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
            case .checkpoint(let step, let reason):
                guard await mayContinue() else {
                    return finish(run, .needsHelp, "step \(step.id) failed: \(reason)", observation: compact(run), skill: skillUse)
                }
                progress?("step \(step.id): the screen is not what the plan foresaw; looking at it again")
                let note = "At step \(step.id) (\(PlanDSL_describe(step))) the screen was not what the program foresaw: \(reason)."
                    + "\(alreadyDone()) Plan the next steps from the CURRENT observation."
                guard await continueFromScreen(note, after: step) else {
                    return finish(run, .needsHelp, "planning from the new screen failed after step \(step.id)", observation: compact(run), skill: skillUse)
                }
                continue
            case .failed(let step, let reason):
                if let s = skill {
                    memory?.invalidate(s.id, app: app)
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
                    let restarted = Self.restartedPrefix(program, completed: Self.performed(run.records).map(\.description))
                    if restarted > 0 { program.steps.removeFirst(restarted) }
                    continue
                }
                if Self.visualFailure(reason) { run.visualUnavailable = true }
                guard await mayReplan() else {
                    return finish(run, .needsHelp, "step \(step.id) failed: \(reason)", observation: compact(run), skill: skillUse)
                }
                progress?("step \(step.id) failed (\(reason)); replanning (\(replans)/\(replanBudget + Self.progressReplans), \(stuck) without progress)")
                let failure = "Step \(step.id) (\(PlanDSL_describe(step))) failed: \(reason).\(alreadyDone())"
                guard let next = await plan(run, observation: observation, failure: failure, previous: program) else {
                    return finish(run, .needsHelp, "replanning failed after: \(reason)", observation: compact(run), skill: skillUse)
                }
                program = continuing(next)
                let completed = Self.performed(run.records).map(\.description)
                let restarted = max(Self.restartedPrefix(program, completed: completed),
                                    Self.repeatedTail(program, completed: completed, failed: PlanDSL_describe(step)))
                if restarted > 0 {
                    progress?("skipping \(restarted) replanned step(s) that repeat work already done")
                    program.steps.removeFirst(restarted)
                }
                continue
            case .completed:
                // A program that stops at a new screen continues there, unless the goal is already proven.
                let proven: Bool = await {
                    guard let c = Self.completion(program.resolved.doneWhen, contract: contract), Self.provesOutcome(c, contract: contract) else { return false }
                    return await waits.evaluate(c, app: run.app)
                }()
                if let remaining = program.resolved.next, !proven {
                    // The last step opened something (a dialog, a menu, a page): it is read once the app has settled.
                    _ = await run.measure(\.waitMs) { await waits.quiet(app, quietMs: 250, minMs: 100, maxMs: min(2500, Double(max(0, run.remainingMs)))) }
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
            let criterion = Self.completion(program.resolved.doneWhen, contract: contract)
            if let criterion {
                var o = await run.measureWait { await waits.wait(criterion, app: run.app, timeoutMs: min(4000, max(500, run.remainingMs))) }
                if let reason = Self.cancellationReason() { return cancelled(run, reason) }
                // A saved file proves the outcome only when nothing changed the document after it was written.
                if o.satisfied, let missing = Self.unopenedInput(contract, titles: run.titlesSeen, initial: run.initialTitles ?? []) {
                    o.satisfied = false
                    o.detail = "no window showed \((missing as NSString).lastPathComponent) during the run, so the document worked on is not the file the goal opens (\(missing)); open that file"
                }
                if o.satisfied, let wrong = Self.wrongImageSize(contract, goal: run.request.goal, size: desktop.imageSize) {
                    o.satisfied = false
                    o.detail = wrong
                }
                if o.satisfied, let stale = Self.changedAfterSave(run.timeline, contract: contract, stamp: desktop.fileStamp) {
                    o.satisfied = false
                    o.detail = ("\(stale.path) was written before step \(stale.step.id) (\(PlanDSL_describe(stale.step))) changed the document, so the file misses that change; save it again after the last change")
                }
                // An information goal whose plan guessed the answer: the element it reads shows the real one.
                if !o.satisfied, let shown = await shownAnswer(criterion, run: run, contract: contract) {
                    var r = finish(run, .succeeded, "the app shows \(shown); that is the answer (read from the screen; the plan had guessed another value)",
                                   observation: compact(run), skill: skillUse)
                    r.verification = .answerShown
                    return r
                }
                if !o.satisfied {
                    if Self.visualFailure(o.detail ?? "") { run.visualUnavailable = true }
                    // A remembered procedure that ran to its end without proving the outcome (one learned when the app
                    // saved by itself) counts as a failed use, and the goal is planned afresh, as when its guard fails.
                    if let s = skill {
                        memory?.recordUse(s.id, app: app, success: false)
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
                        let failure = "All steps ran but the goal is not verified (\(criterion) → \(o.detail ?? "not met")). Plan the remaining work only."
                        if let next = await plan(run, observation: observation, failure: failure, previous: program) {
                            program = continuing(next)
                            continue
                        }
                    }
                    if let s = skill { memory?.recordUse(s.id, app: app, success: false) }
                    return finish(run, .failed, "the goal could not be verified: \(o.detail ?? "\(criterion) not met")", observation: compact(run), skill: skillUse)
                }
            }
            // "Something changed", a closed dialog or a frontmost app prove no outcome (except for an activation goal):
            // such a run is reported unverified and never learned.
            verified = criterion.map { Self.provesOutcome($0, contract: contract) } ?? false
            if !verified {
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
                                                                                                    order: Self.parameterOrder(run.performed.map(\.step) + program.steps)) {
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
                            // An element named after a parameter value ("the layer Sky") is found by that parameter next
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
                var skillRecord = Skill(id: UUID().uuidString.lowercased(), app: app.bundleId ?? app.name, appVersion: app.version,
                                        language: Self.language, template: template, program: generic, fingerprints: run.fingerprints,
                                        uses: 1, successes: 1, created: Date(), lastUsed: Date())
                skillRecord.version = SkillMemory.currentVersion
                memory.save(skillRecord)
                skillUse = SkillUse(template: template, replayed: false, learned: true)
            }
        } else if let memory, let s = skill, !verified {
            memory.recordUse(s.id, app: app, success: false)
        }

        // Restore the user's frontmost app if this goal brought another app forward.
        if request.restoreFocus, contract.activation == nil, Self.cancellationReason() == nil, let prev = previousFront, prev.pid != app.pid,
           let now = await desktop.frontmostApp(), now.pid == app.pid {
            try? await desktop.activate(prev)
        }
        // An answer is read once the app has settled: results and definitions load after the last key.
        var shown: String?
        if Self.asksForInformation(request.goal) {
            _ = await run.measure(\.waitMs, { await waits.quiet(app, quietMs: 250, minMs: 100, maxMs: min(2000, Double(max(0, run.remainingMs)))) })
            shown = await shownText(app)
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
        if Self.asksForInformation(request.goal), contract.isEmpty, !Self.checksAnswer(program.resolved.doneWhen, goal: request.goal) {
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

    /// The check that decides completion: the plan's completion check plus every obligation of the goal's contract.
    static func completion(_ done: Condition?, contract: GoalContract) -> Condition? {
        // A plan's check of a bare file name ("letter.rtf") means the output of that name the goal gives in full.
        var parts = (done?.parts ?? []).map { part -> Condition in
            guard case .fileExists(let p) = part, !p.contains("/"),
                  let full = contract.outputs.first(where: { ($0 as NSString).lastPathComponent == p }) else { return part }
            return .fileExists(full)
        }
        parts += contract.outputs.map { .fileExists($0) }
        for (path, texts) in (contract.contents ?? [:]).sorted(by: { $0.key < $1.key }) { parts += texts.map { .fileContains(path, $0) } }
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

    /// Paths of every file check in a program.
    static func filePaths(_ p: Program) -> [String] {
        func paths(_ c: Condition?) -> [String] {
            guard let c else { return [] }
            return c.parts.compactMap { if case .fileExists(let path) = $0 { return path }; return nil }
        }
        return paths(p.doneWhen) + p.steps.flatMap { paths($0.expect) } + p.handlers.flatMap { paths($0.when) + $0.steps.flatMap { paths($0.expect) } }
    }

    /// A skill saved before outcome contracts is replayed only if its completion check proves an outcome.
    static func trustedForReplay(_ s: Skill, contract: GoalContract) -> Bool {
        let proves = s.program.doneWhen.map { provesOutcome($0, contract: contract) } ?? false
        // A skill learned before the goal's drawing needed a shown proof (its file was enough then) proves nothing now.
        if contract.drawing == true { return proves }
        return s.version != nil || proves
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
    static func performed(_ records: [StepRecord]) -> [StepRecord] {
        records.filter { $0.outcome == "ok" || $0.outcome.hasPrefix("unverified") }
    }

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
            shown.append(text)
        }
        return shown.isEmpty ? nil : shown.joined(separator: "; ")
    }

    /// A check only the input's effect can make true (a value, a window or element appearing or going, a file), as
    /// opposed to one about the screen in general.
    static func provesEffect(_ c: Condition) -> Bool {
        switch c {
        case .valueEquals, .windowAppears, .windowGone, .exists, .gone, .fileExists, .fileContains, .styled, .focused: return true
        case .all(let cs): return cs.contains(where: provesEffect)
        default: return false
        }
    }

    /// The first step that started after a goal output was last written and changed the document (typing, a command, a
    /// drag; not confirming or closing a dialog or window, or saving): the file does not contain its effect.
    static func changedAfterSave(_ timeline: [(step: Step, started: Date)], contract: GoalContract,
                                 stamp: (String) -> FileStamp?) -> (path: String, step: Step)? {
        for path in contract.outputs {
            guard let written = stamp(path)?.modified else { continue }
            if let later = timeline.first(where: { $0.started > written && changesDocument($0.step) }) { return (path, later.step) }
        }
        return nil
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

    /// A raster output whose pixel size is not the one size the goal states ("a new 300 x 200 pixel image … as PNG").
    static func wrongImageSize(_ contract: GoalContract, goal: String, size: (String) -> (width: Int, height: Int)?) -> String? {
        let dims = PlanScore.dimensions(goal)
        guard dims.count == 1, let w = Int(dims[0][0]), let h = Int(dims[0][1]) else { return nil }
        let raster: Set<String> = ["png", "jpg", "jpeg", "tif", "tiff", "gif", "bmp", "webp", "heic"]
        for path in contract.outputs where raster.contains((path as NSString).pathExtension.lowercased()) {
            if let s = size(path), s.width != w || s.height != h {
                return "\(path) is \(s.width)×\(s.height) pixels, not the \(w)×\(h) the goal asks for (a typed size the app never applied?)"
            }
        }
        return nil
    }

    static func changesDocument(_ s: Step) -> Bool {
        let leave = UIWords.groups.filter { ["save", "save as", "export", "done", "close", "cancel", "ok", "don't save"].contains($0[0]) }.flatMap { $0 }
        func leaves(_ name: String?) -> Bool {
            guard let name = name.map(Resolver.fold), !name.isEmpty else { return false }
            return UIWords.confirms(name) || leave.contains { name.hasPrefix(Resolver.fold($0)) }
        }
        switch s.action {
        case .type, .set, .drag, .dclick, .select:
            return true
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
    static func readable(_ performed: [(step: Step, key: Int, unverified: Bool)], fingerprints: [Int: Fingerprint], params: [String: String]) -> [String] {
        performed.map { p in
            var step = p.step.substituting(params)
            if step.target?.ref != nil, let fp = fingerprints[p.key] {
                let name = fp.item ?? fp.names.first { !$0.isEmpty }
                step.target = Target(role: fp.role, label: name)
            }
            return PlanDSL_describe(step)
        }
    }

    /// A replan sometimes resumes by repeating the steps that just succeeded (adding the layer again before renaming it):
    /// those leading steps would duplicate their effects. A repeat of the failed step itself is a retry and is kept.
    static func repeatedTail(_ program: Program, completed: [String], failed: String) -> Int {
        let steps = program.resolved.steps.map(PlanDSL_describe)
        guard let first = steps.first, first != failed else { return 0 }
        for k in stride(from: min(completed.count, steps.count - 1), through: 1, by: -1) where Array(steps[..<k]) == Array(completed.suffix(k)) {
            return k
        }
        return 0
    }

    /// A replan sometimes starts the goal over ("new document", the same typing). The leading steps that repeat, in
    /// order, the steps this run already completed would duplicate their effects, so they are skipped.
    static func restartedPrefix(_ program: Program, completed: [String]) -> Int {
        let steps = program.resolved.steps
        var n = 0
        while n < steps.count, n < completed.count, PlanDSL_describe(steps[n]) == completed[n] { n += 1 }
        return n == steps.count ? 0 : n
    }

    func ms(_ t: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6 }

    /// Keyboard focus on a large surface that is neither a text input nor a control (a canvas, an image view).
    static func focusIsCanvas(_ snap: Snapshot) -> Bool {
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
        // A drawing is proven only by what is shown, or by its text written into a text-format file.
        if contract.drawing == true, !c.parts.contains(where: { part in
            switch part {
            case .check, .colorIs, .fileContains: return true
            default: return false
            }
        }) { return false }
        return proves(c, contract: contract)
    }

    private static func proves(_ c: Condition, contract: GoalContract) -> Bool {
        switch c {
        case .regionChanged, .windowGone: return false
        case .frontmost: return contract.activation != nil
        case .all(let cs): return cs.contains { proves($0, contract: contract) }
        default: return true
        }
    }

    /// Whether a completion check compares an answer: a value the goal itself does not contain (a computed result).
    static func checksAnswer(_ done: Condition?, goal: String) -> Bool {
        let g = Resolver.fold(goal)
        return (done?.parts ?? []).contains { part in
            if case .valueEquals(_, let v) = part { return !Resolver.fold(v).isEmpty && !g.contains(Resolver.fold(v)) }
            return false
        }
    }

    static func asksForInformation(_ goal: String) -> Bool {
        goal.range(of: #"\b(tell me|report|what is|what's|what are|how many|how much|read (out|me)|show me|sag mir|nenne|wie viel|wie viele|was ist|teile mir)\b|\?"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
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
        var out = "the app shows: "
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
                                      done: Self.performed(run.records).map(\.description), continuation: continuation)
            let r = try await run.measure(\.planMs) { try await planner.plan(request) }
            for u in r.usage { run.timing.add(u, planning: true) }
            return r.program
        } catch {
            run.progress?("planner error: \(error)")
            return nil
        }
    }

    // MARK: Execution

    /// Waits until the app has handled keyboard/mouse input still queued from earlier steps, so a check of where focus is
    /// sees the state that input produced (a click into a field is focused only once the app processed it).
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
        var s = try await run.measure(\.observeMs) { try await desktop.snapshot(run.app, options: SnapshotOptions()) }
        visibleText.apply(&s)
        run.titlesSeen.formUnion(s.windows.map(\.title))
        if run.initialTitles == nil { run.initialTitles = Set(s.windows.map(\.title)) }
        run.snapshot = s
        run.stale = false
        return s
    }

    /// `keyBase` separates fingerprint keys of handler steps from the main program's step ids.
    func execute(_ program: Program, source: Program? = nil, run: Run, keyBase: Int = 0) async -> ExecOutcome {
        let keyBase = keyBase + run.pass * 100_000
        func note(_ index: Int, unverified: Bool) {
            guard let source, index < source.steps.count else { return }
            run.performed.append((source.steps[index], keyBase + program.steps[index].id, unverified))
        }
        var index = 0
        var handled = Set<Int>()
        while index < program.steps.count {
            let step = program.steps[index]
            if let reason = Self.cancellationReason() { return .cancelled(step: step, reason: reason) }
            if run.remainingMs <= 0 { return .outOfTime(step: step) }
            if run.records.count >= run.request.maxSteps { return .failed(step: step, reason: "step budget exhausted") }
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
                if step.action == .key, let c = step.text.flatMap(KeyCombo.init(parsing:)), ["return", "enter", "keypadenter"].contains(c.key),
                   c.modifiers.isEmpty, let snap = try? await freshSnapshot(run), SystemDialogs.openPanelWindow(in: snap) == nil,
                   Resolver.blockingDialog(snap) == nil {
                    // The panel and its field are gone: a check of the typed path waiting for this key has nothing left to read.
                    run.deferredCheck = nil
                    run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step), outcome: "skipped: the file was already opened from the panel",
                                                  mode: nil, resolvedVia: nil, ms: 0))
                    run.progress?("step \(step.id): skipped, the file was already opened from the panel")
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
            let started = Date()
            var outcome = await perform(step, run: run, preference: run.request.delivery, key: keyBase + step.id)
            if case .success = outcome { run.timeline.append((step, started)) }
            if case .failure = outcome, run.records.last?.outcome.hasPrefix("unverified") == true { run.timeline.append((step, started)) }
            if case .success = outcome, let check = pendingCheck {
                let o = await run.measureWait { await waits.wait(check, app: run.app, timeoutMs: min(2500, max(200, run.remainingMs))) }
                if !o.satisfied { outcome = .failure("after committing the typed text, \(o.detail ?? "\(check) not met")", retryForeground: false) }
            }
            // Untargeted typing right after a click on a text field must reach that field (see `perform`).
            if case .success = outcome {
                run.typingTarget = [.click, .focus, .press].contains(step.action) ? run.lastResolvedTextInput : nil
            }
            switch outcome {
            case .success:
                note(index, unverified: false)
                index += 1
            case .failure(let reason, let retryForeground):
                if retryForeground {
                    run.progress?("step \(step.id): retrying in the foreground")
                    let retry = await perform(step, run: run, preference: .foreground, key: keyBase + step.id)
                    if case .success = retry {
                        note(index, unverified: false)
                        index += 1
                        continue
                    }
                    if case .userBusy(let reason) = retry { return .userBusy(step: step, reason: reason) }
                    if case .cancelled(let reason) = retry { return .cancelled(step: step, reason: reason) }
                }
                // An interruption may explain the failure: run its handler and retry the step once.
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
                if recovered { continue }
                // A control the program named by a label it had not seen is not there now that the screen has changed
                // (a dialog opened since it was planned): it guessed, and the rest is planned from the screen shown.
                if Self.guessedLabel(step, reason: reason), await screenChangedSincePlanning(run) {
                    return .checkpoint(step: step, reason: reason)
                }
                if run.records.last?.outcome.hasPrefix("unverified") == true {
                    note(index, unverified: true)
                    // The app reacted, so a wrong expectation is the likelier cause (planners often guess a window title
                    // or a focus change). Going on is safe when the next step can be checked against the live UI.
                    if run.unverifiedContinues < Self.maxUnverifiedContinues, await nextStepIsGrounded(program, after: index, run: run) {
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

    static let takesNoText: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTab",
                                           "AXSlider", "AXLink", "AXDisclosureTriangle", "AXMenuItem", "AXSwitch"]

    /// "640", "-2", "1,5", "1 024": a plain number, as typed into a numeric field.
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
        return memory.list(app: app.bundleId ?? app.name)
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
        var program = skill.program
        program.params.merge(params) { _, new in new }
        let sub = program.resolved
        let base = Self.callKeyBase + step.id * 1000
        for (k, fp) in skill.fingerprints { run.fingerprints[base + run.pass * 100_000 + k] = fp }
        run.progress?("step \(step.id): calling \"\(skill.template)\"")
        let outcome = await execute(sub, source: sub, run: run, keyBase: base)
        guard case .completed = outcome else {
            memory.recordUse(skill.id, app: run.app, success: false)
            run.failedProcedures.insert(skill.template)
            return outcome
        }
        if let done = sub.doneWhen {
            let o = await run.measureWait { await waits.wait(done, app: run.app, timeoutMs: min(3000, max(300, run.remainingMs))) }
            run.stale = true
            if !o.satisfied {
                memory.recordUse(skill.id, app: run.app, success: false)
                run.failedProcedures.insert(skill.template)
                return .failed(step: step, reason: "the procedure \"\(step.text ?? "")\" ran but \(o.detail ?? "its completion check failed")")
            }
        }
        // Only a proven outcome counts as a successful use of the procedure.
        memory.recordUse(skill.id, app: run.app, success: sub.doneWhen.map { Self.provesOutcome($0) } ?? false)
        return .completed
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

    static let needsTarget: Set<StepAction> = [.press, .click, .dclick, .rclick, .focus, .hover, .drag, .set]

    func perform(_ step: Step, run: Run, preference: DeliveryPreference, key: Int) async -> StepOutcome {
        let t0 = DispatchTime.now()
        var resolved: ResolvedTarget?
        var destination: ResolvedTarget?
        var snap: Snapshot
        do { snap = try await currentSnapshot(run) } catch { return .failure("observation failed: \(error)", retryForeground: false) }
        let app = run.app
        func record(_ outcome: String, _ mode: DeliveryMode?) {
            run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step), outcome: outcome, mode: mode,
                                          resolvedVia: resolved?.via, ms: ms(t0)))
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
        } else if let target = step.target, Self.needsTarget.contains(step.action) || [.type, .select, .scroll].contains(step.action) {
            do {
                let ((r, usage), own) = try await run.span {
                    try await resolver.resolve(target, in: snap, planning: run.planningSnapshot, fingerprint: run.fingerprints[key], app: app)
                }
                run.attributeVisual(own, usage, rest: nil)
                resolved = r
                // A point inside an element is remembered by that element (its container).
                if let el = r.element ?? r.handle.flatMap({ snap.element($0.ref) }) { run.fingerprints[key] = Resolver.fingerprint(of: el, in: snap) }
            } catch {
                if run.stale == false, run.snapshot?.id == run.planningSnapshot?.id {
                    run.stale = true
                    if let fresh = try? await currentSnapshot(run),
                       let ((r, usage), own) = try? await run.span({ try await resolver.resolve(target, in: fresh, planning: run.planningSnapshot, fingerprint: nil, app: app) }) {
                        run.attributeVisual(own, usage, rest: nil)
                        resolved = r
                        snap = fresh
                        if let el = r.element ?? r.handle.flatMap({ fresh.element($0.ref) }) { run.fingerprints[key] = Resolver.fingerprint(of: el, in: fresh) }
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
            // A drag within one container (a stroke on a canvas) finds the container as the start point did.
            let sameContainer = to.relative != nil && step.target.map { $0.container == to.container } == true
            guard let (r, _) = try? await resolver.resolve(to, in: snap, planning: run.planningSnapshot,
                                                            fingerprint: sameContainer ? run.fingerprints[key] : nil, app: app) else {
                record("drag destination not found", nil)
                return .failure("drag destination \(to) not found", retryForeground: false)
            }
            destination = r
        }

        run.lastResolvedTextInput = resolved?.element.flatMap { el in Self.isTextInput(el) ? Resolver.fingerprint(of: el, in: snap) : nil }

        // Safety gate: what the action will operate, whichever transport reaches it.
        let intent = Self.intent(of: step, resolved: resolved, destination: destination, in: snap, app: app)
        if let d = safety.classify(intent), !run.request.allow.contains(d.risk),
           !(d.risk == .delete && resolved?.element.map { SafetyGate.isKeypadKey($0, in: snap) } == true) {
            record("gated (\(d.risk.rawValue))", nil)
            return .gated(d)
        }
        if [.launch, .activate].contains(step.action), let name = step.text, safety.isDenied(name: name) {
            record("refused: \(name) is on the deny list", nil)
            return .failure("\(name) is on the deny list; drive it through the host's own tools", retryForeground: false)
        }

        // Region watch must start before the action for "changed" expectations.
        var watch: (any RegionWatch)?
        if let e = step.expect, Self.containsRegionChanged(e) {
            let rect = resolved?.frame ?? snap.windows.first(where: \.isFocused)?.frame ?? snap.windows.first?.frame
            if let rect { watch = try? await desktop.watchRegion(rect, app: app) }
        }
        defer { if let watch { Task { await watch.stop() } } }

        // Input barrier: accessibility actions must not overtake queued keyboard/mouse events.
        let traceSteps = ProcessInfo.processInfo.environment["RCU_DEBUG_STEPTIME"] != nil
        let tBarrier = DispatchTime.now()
        if run.pendingInput, [.press, .menu, .set, .focus, .type, .select].contains(step.action) {
            _ = await run.measure(\.waitMs) { await waits.quiet(app, since: run.inputEventMark) }
            run.pendingInput = false
        }
        if traceSteps { FileHandle.standardError.write(Data(String(format: "steptime %d: before acting %.0f ms (resolve+barrier)\n", step.id, ms(t0), ms(tBarrier)).utf8)) }

        // Act.
        if let reason = Self.cancellationReason() { return .cancelled(reason) }
        let wasRunning = step.action == .launch ? (try? await desktop.resolveApp(step.text)) != nil : true
        let before = Self.digest(snap)
        let eventMark = waits.events(app)
        let tAct = DispatchTime.now()
        var mode: DeliveryMode?
        var receipt: DeliveryReceipt?
        do {
            run.lastReceipt = nil
            mode = try await run.measure(\.actionMs) {
                try await act(step, resolved: resolved, destination: destination, app: app, window: Self.windowId(of: resolved, in: snap),
                              preference: preference, run: run)
            }
            receipt = run.lastReceipt
        } catch DesktopError.userBusy(let reason) {
            record("held back: \(reason)", mode)
            return .userBusy(reason)
        } catch DesktopError.cancelled(let reason) {
            record("cancelled: \(reason)", mode)
            return .cancelled(reason)
        } catch {
            record("action failed: \(error)", mode)
            if let reason = Self.cancellationReason() { return .cancelled(reason) }
            return .failure("\(error)", retryForeground: false)
        }
        run.stale = true
        if mode == .foreground || mode == .background {
            run.pendingInput = true
            run.inputEventMark = eventMark
        }
        if step.action == .launch, safety.isDenied(run.app) {
            record("refused: \(run.app.name) is on the deny list", mode)
            return .failure("\(run.app.name) is on the deny list; no input is sent to it", retryForeground: false)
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
        if let e = step.expect, !(launchNoOp && Self.onlyFrontmost(e)), !rowExpectation {
            // Typed text often shows only once the edit is committed: with a commit key next, its check waits for that key.
            let deferrable = step.action == .type && run.nextStep.map(Self.isCommitKey) == true
            let timeout = deferrable ? min(400, max(200, run.remainingMs))
                : min(step.timeoutMs ?? (step.action == .launch && !wasRunning ? 20_000 : 3000), max(200, run.remainingMs))
            // A real launch may stay silent for a long time; launching an app that already runs settles like any step.
            // Heavy dialogs can open well after the app's first reaction: an expected window gets the whole timeout.
            let tWait = DispatchTime.now()
            let o = await run.measureWait {
                await waits.wait(e, app: run.app, timeoutMs: timeout, regionWatch: watch,
                                 settleMs: step.action == .launch && !wasRunning || Self.awaitsWindow(e) ? nil : 1200, since: eventMark)
            }
            if traceSteps { FileHandle.standardError.write(Data(String(format: "steptime %d: act done at %.0f ms, expectation %.0f ms (%@)\n", step.id, ms(t0) - ms(tWait), ms(tWait), o.satisfied ? "met" : "not met").utf8)) }
            if let reason = Self.cancellationReason() {
                record("cancelled while waiting: \(reason)", mode)
                return .cancelled(reason)
            }
            // The expectation holds after the app reacted to this step's input: that input has been handled, so the
            // next accessibility action cannot overtake it and needs no barrier.
            if o.satisfied, run.pendingInput, waits.events(app) > eventMark, o.ms > 0, Self.provesEffect(e) {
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
                if waits.events(app) > eventMark || receipt == .applied {
                    record("unverified: the UI changed but \(detail)", mode)
                    return .failure("the action was performed and the UI changed, but \(detail); the expectation may be wrong",
                                    retryForeground: false)
                }
                // Silence is no proof the input was dropped (it may still be on its way): it is repeated with real input
                // only after the app stayed silent for a while and looks exactly as before, so a repeat cannot duplicate
                // an effect.
                let silentMs = ms(tAct)
                if silentMs < Self.dropEvidenceMs,
                   await run.measure(\.waitMs, { await waits.reaction(app, since: eventMark, timeoutMs: min(Self.dropEvidenceMs - silentMs, Double(run.remainingMs))) }) {
                    record("unverified: the app reacted late and \(detail)", mode)
                    return .failure("the action was performed and the app reacted late, but \(detail); the expectation may be wrong", retryForeground: false)
                }
                let unchanged = (try? await freshSnapshot(run)).map { Self.digest($0) == before } ?? false
                let repeatable = unchanged && (mode == .background || mode == .accessibility && [.press, .click].contains(step.action))
                record(unchanged ? "expectation not met: \(detail); the app shows no change" : "unverified: \(detail)", mode)
                return .failure(detail, retryForeground: repeatable)
            }
        }
        // A background double or right click that shows nothing may never have reached the app (Qt opens no in-place
        // editor for it): after the same silence and unchanged look that prove a drop, it goes again as real input.
        if step.expect == nil, receipt == .uncertain, mode == .background, [.dclick, .rclick].contains(step.action) {
            let silentMs = ms(tAct)
            let reacted = silentMs < Self.dropEvidenceMs
                ? await run.measure(\.waitMs, { await waits.reaction(app, since: eventMark, timeoutMs: min(Self.dropEvidenceMs - silentMs, Double(run.remainingMs))) })
                : waits.events(app) > eventMark
            if !reacted, let now = try? await freshSnapshot(run), Self.digest(now) == before {
                record("no effect: the app shows no change", mode)
                return .failure("the background \(step.action.rawValue) had no visible effect", retryForeground: true)
            }
        }
        record(receipt == .uncertain ? "ok (no effect seen yet)" : "ok", mode)
        return .success
    }

    /// How long an app must stay silent after an action before its input counts as dropped.
    static let dropEvidenceMs = 2000.0

    /// The window input must reach: the resolved element's window, or the window under a visual or point target.
    static func windowId(of resolved: ResolvedTarget?, in snap: Snapshot) -> UInt32? {
        if let w = resolved?.element?.windowRef { return snap.window(w)?.windowId }
        guard let p = resolved?.point else { return nil }
        // A hidden window can share the frame of the one shown (an app's template chooser behind its document).
        let containing = snap.windows.filter { $0.frame?.contains(p) == true }
        return (containing.first(where: \.isFocused) ?? containing.first(where: \.isMain) ?? containing.first)?.windowId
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
    static func intent(of step: Step, resolved: ResolvedTarget?, destination: ResolvedTarget?, in snap: Snapshot, app: AppRef) -> SafetyGate.ActionIntent {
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
        let windowRef = element?.windowRef ?? (step.action == .key ? snap.windows.first(where: \.isFocused)?.ref : nil)
        let dialog = windowRef.flatMap { dialogContext($0, in: snap) }
        let focused = focusedElement(snap)
        let besideSearch = windowRef.map { w in snap.elements.contains { $0.windowRef == w && isSearchField($0) } } ?? false
        return SafetyGate.ActionIntent(step: step, app: app, targetNames: names, targetDescriptions: descriptions,
                                       dialogText: dialog?.text, dialogButtons: dialog?.buttons ?? [], inDialog: dialog != nil,
                                       returnInsertsText: focused?.role == "AXTextArea", besideSearchField: besideSearch)
    }

    /// The text and buttons of `window` when it is a dialog or carries a sheet.
    static func dialogContext(_ window: String, in snap: Snapshot) -> (text: String, buttons: [String])? {
        guard let w = snap.window(window), w.subrole == "AXDialog" || w.subrole == "AXSystemDialog" || w.role == "AXSheet"
                || snap.elements.contains(where: { $0.windowRef == window && $0.role == "AXSheet" }) || Resolver.blockingDialog(snap) == window
        else { return nil }
        // A window carrying a sheet: the sheet is the dialog, not the panels behind it (a layer list's Remove button).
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
    /// A word inside a search field's sentence ("filter by name") does not name it: a layer's name would filter a list.
    static func misnamedSearchField(_ step: Step, _ resolved: ResolvedTarget?, goal: String) -> String? {
        guard let el = resolved?.element, isSearchField(el), step.target?.ref == nil, let label = step.target?.label,
              (Resolver.labelScore(pattern: label, names: el.names) ?? 0) < 4, !mentionsSearch(goal) else { return nil }
        // An address the goal writes out belongs in a browser's combined address and search field.
        if let text = step.text, isAddress(text), statedInGoal(text, goal) { return nil }
        return "the only field matching \"\(label)\" is a search or filter field (\(el.names.first ?? el.role)), which the goal does not ask to use"
    }

    /// Text a "change X to Y" goal quotes, typed into a find field to reach it (not a new name for something).
    static func findsTextToChange(_ value: String, _ goal: String) -> Bool {
        PlanScore.quoted(goal).contains(value.trimmingCharacters(in: .whitespacesAndNewlines))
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
        return PlanScore.quoted(goal).contains(t) || (t.count >= 6 && goal.contains(t))
    }

    /// Whether typing `text` would repeat a word the goal quotes without asking to write it.
    static func duplicatesNamedText(_ text: String, goal: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, PlanScore.quoted(goal).contains(t) else { return false }
        return goal.range(of: #"(?i)\b(type|write|insert|add|enter|append|paste|tipp\w*|schreib\w*|füg\w*|einfüg\w*|gib\w*)\b"#, options: .regularExpression) == nil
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

    /// Return, Enter or Tab sent to whatever has focus: the keys that commit an edit.
    static func isCommitKey(_ s: Step) -> Bool {
        guard s.action == .key, s.target == nil, let c = s.text.flatMap(KeyCombo.init(parsing:)) else { return false }
        return ["return", "enter", "tab"].contains(c.key) && c.modifiers.isEmpty
    }

    /// Replans beyond `maxReplans` allowed while each one starts from a new state.
    static let progressReplans = 3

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

    static let pressRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton",
                                          "AXDisclosureTriangle", "AXTab", "AXLink", "AXSwitch"]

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
        func perform(_ a: PrimitiveAction, _ pref: DeliveryPreference = preference) async throws -> ActionOutcome {
            try OperationContext.checkLive()
            let o = try await desktop.perform(a, on: app, preference: pref, window: window)
            if o.receipt != nil { run.lastReceipt = o.receipt }
            return o
        }
        func point() throws -> ScreenPoint {
            guard let r = resolved else { throw DesktopError.failed("no target") }
            return r.point
        }
        // Mouse input lands on whatever window is on top at that point, so the target's own window (a dialog that
        // may have reopened behind the main window) is raised first.
        if [.click, .dclick, .rclick, .drag, .hover].contains(step.action) || step.action == .press && resolved?.handle == nil,
           let w = resolved?.element?.windowRef, let sid = resolved?.handle?.snapshotId {
            _ = try? await perform(.raise(ElementHandle(snapshotId: sid, ref: w)), .backgroundFirst)
        }
        switch step.action {
        case .press where Self.picksGoalColour(resolved, run), .click where Self.picksGoalColour(resolved, run):
            // Opening a colour well to pick the one colour the goal names: the executor sets it exactly instead.
            return try await ColourPanel.set(well: resolved!.element!, to: Self.goalColour(run.request.goal)!, engine: self, run: run)
        case .press:
            if preference == .foreground, run.request.delivery != .foreground, let r = resolved, r.element?.frame != nil,
               let role = r.element?.role, Self.clickableRoles.contains(role) {
                let mode = try await perform(.click(r.point)).mode
                try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
                return mode
            }
            if let r = resolved, let h = r.handle, let el = r.element, el.actions.contains("AXPress") || Self.pressRoles.contains(el.role) {
                let mode = try await perform(.press(h)).mode
                try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
                return mode
            }
            let mode = try await perform(.click(try point())).mode
            try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
            return mode
        case .click:
            // A click on a value control sets it where it lands (a slider spin box); to type into it, it is focused instead.
            if let el = resolved?.element, ["AXIncrementor", "AXSlider"].contains(el.role), let h = resolved?.handle,
               run.nextStep.map({ [.type, .key].contains($0.action) }) == true, try await perform(.focus(h)).honored == true {
                return .accessibility
            }
            if preference != .foreground || run.request.delivery == .foreground,
               let r = resolved, let h = r.handle, let el = r.element, Self.pressRoles.contains(el.role), el.actions.contains("AXPress") {
                return try await perform(.press(h)).mode
            }
            let mode = try await perform(.click(try point())).mode
            try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
            return mode
        case .dclick:
            return try await perform(.click(try point(), count: 2)).mode
        case .rclick:
            return try await perform(.click(try point(), button: .right)).mode
        case .hover:
            return try await perform(.hover(try point(), dwellMs: 300), .foreground).mode
        case .focus:
            if let reason = Self.misnamedSearchField(step, resolved, goal: run.request.goal) { throw DesktopError.refused(reason + ", so it was not focused") }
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
            if let reason = Self.misnamedSearchField(step, resolved, goal: run.request.goal) { throw DesktopError.refused(reason + ", so nothing was written") }
            // A new window (another document) took focus after the plan was made: a target in a window that lost focus is
            // the old document, which the plan did not mean once it opened a new one. Replan from what is in front.
            if let el = resolved?.element, let w = el.windowRef, let snap = run.snapshot, let focusedNow = snap.windows.first(where: \.isFocused),
               focusedNow.ref != w, snap.window(w)?.isFocused == false, let planned = run.planningSnapshot?.windows.first(where: \.isFocused),
               Self.windowIdentity(planned) != Self.windowIdentity(focusedNow), !SystemDialogs.isPath(step.text ?? "") {
                throw DesktopError.refused("\(step.target?.description ?? "the target") is in a window that lost focus to \"\(focusedNow.title)\" since the plan was made, so nothing was typed")
            }
            if SystemDialogs.isPath(step.text ?? "") {
                let snap = try await currentSnapshot(run)
                let field = resolved ?? snap.elements.first(where: \.focused).map { Resolver.resolved($0, snap, via: "focused") }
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
                if field == nil { field = (try? await freshSnapshot(run)).flatMap(Self.focusedElement) }
                if let field, ["AXTextArea", "AXTextField"].contains(field.role), (field.value ?? "").contains(value), !Self.isSearchField(field),
                   !field.names.contains(where: { n in UIWords.groups.first { $0[0] == "replace" }!.contains { Resolver.fold(n).hasPrefix(Resolver.fold($0)) } }) {
                    throw DesktopError.refused("typing \"\(value)\" would insert a second copy into text that already holds it; to act on the existing text, select it (select T \"\(value)\")")
                }
            }
            var selectedCell = false
            if resolved == nil, step.action == .type { await settleInput(run) }
            // The click before this was aimed at a text field: typing must not go into another field that kept focus.
            if resolved == nil, step.action == .type, let intended = run.typingTarget, let snap = try? await freshSnapshot(run),
               let now = Self.focusedElement(snap), Self.isTextInput(now), let aimed = Resolver.find(intended, in: snap), aimed.ref != now.ref {
                throw DesktopError.refused("keyboard focus stayed in \(now.label ?? now.role) instead of moving to \(aimed.label ?? aimed.role), so nothing was typed")
            }
            if resolved == nil, step.action == .type, let snap = try? await freshSnapshot(run), let f = Self.focusedElement(snap),
               Self.isSearchField(f), !Self.mentionsSearch(run.request.goal),
               !(Self.isAddress(value) && Self.statedInGoal(value, run.request.goal)), !Self.findsTextToChange(value, run.request.goal) {
                throw DesktopError.refused("keyboard focus is in a search or filter field (\(f.names.first ?? f.role)), which the goal does not ask to use")
            }
            // A focused button takes no text: the letters would reach the app's shortcuts (tools in a painting app).
            if resolved == nil, step.action == .type, let snap = try? await freshSnapshot(run) {
                if let f = Self.focusedElement(snap), Self.takesNoText.contains(f.role) {
                    throw DesktopError.refused("keyboard focus is on \(f.label.map { "\"\($0)\"" } ?? "a control") (\(f.role)), which takes no text, so nothing was typed; focus a text field first")
                }
                // A name the goal gives is meant for a text field; on a canvas its letters are tool shortcuts. (Keypads
                // take digits and operators, which stay allowed.)
                if value.contains(where: \.isLetter), Self.statedInGoal(value, run.request.goal), Self.focusIsCanvas(snap) {
                    throw DesktopError.refused("no text field has keyboard focus (it is on a canvas or document surface, where letters act as shortcuts), so \"\(value)\" was not typed; open the field first and check that it appears")
                }
            }
            // A number typed into a field that shows a number (a spin box, a quantity) is its new value: inserted at the
            // caret it joins the old digits ("1500" and "640" make "1500640", an image too large for memory).
            if step.action == .type, Self.isNumber(value) {
                let snap = resolved == nil ? try? await freshSnapshot(run) : run.snapshot
                if let field = resolved?.element ?? snap.flatMap(Self.focusedElement), let snap, Self.replacesNumber(value, in: field) {
                    if resolved == nil { resolved = Resolver.resolved(field, snap, via: "focused") }
                    step.action = .set
                }
            }
            let fingerprint = resolved?.element.flatMap { el in run.snapshot.flatMap { $0.id == resolved?.handle?.snapshotId ? Resolver.fingerprint(of: el, in: $0) : nil } }
            if step.action == .set, let h = resolved?.handle {
                let mark = waits.events(app)
                let o = try await perform(.setValue(h, value))
                if o.honored == true, try await valueTook(fingerprint, value, run: run, since: mark) != false { return o.mode }
            }
            if let r = resolved, step.action == .set || !(r.element?.focused ?? false) {
                // Focus the field; for `set` the app ignored the value write (common in Qt), so replace the text with real
                // input. Keys go to whatever has keyboard focus, so nothing is typed unless the field verifiably has it.
                var focused = false
                // A page's focus write can report success while its keystrokes still go to the field the page focused
                // (WebKit in a background window): a page field is clicked, and focus counts only where it landed.
                let web = r.element.flatMap { el in run.snapshot.map { Self.inWebArea(el, $0) } } ?? false
                if !web, let h = r.handle { focused = try await perform(.focus(h)).honored == true }
                if !focused {
                    _ = try await perform(.click(r.point))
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
                    if selected.satisfied { focused = true; selectedCell = true; run.stale = true }
                }
                // Pages report keyboard focus unreliably (WebKit while its app is inactive): a page field whose focus cannot be
                // confirmed takes the text as a value write, never as keystrokes sent blind.
                if !focused, let el = r.element, let h = r.handle, let snap = run.snapshot, Self.inWebArea(el, snap) {
                    let mark = waits.events(app)
                    let text = step.action == .type ? (el.value ?? "") + value : value
                    if try await perform(.setValue(h, text)).honored == true, try await valueTook(fingerprint, text, run: run, since: mark) != false {
                        return .accessibility
                    }
                }
                guard focused else {
                    throw DesktopError.failed("\(step.target?.description ?? "the field") did not take keyboard focus, so nothing was typed")
                }
            }
            // Cmd+A in a spreadsheet selects every cell; typing into a selected cell replaces its content anyway.
            if step.action == .set, !selectedCell { _ = try await perform(.key(KeyCombo(key: "a", modifiers: [.command]))) }
            let replacing = step.action == .type && resolved == nil ? run.replacing : nil
            run.replacing = nil
            if let editor = replacing {
                guard let snap = try? await freshSnapshot(run), let now = Self.focusedElement(snap), Resolver.find(editor, in: snap)?.ref == now.ref else {
                    throw DesktopError.refused("the text editor lost keyboard focus before typing, so nothing was typed")
                }
            }
            let typed = waits.events(app)
            let mode = try await perform(.type(value)).mode
            if let editor = replacing {
                // Everything was selected, so the editor must now show exactly the typed text (not merely contain it).
                _ = await waits.quiet(app, since: typed)
                if let now = Resolver.find(editor, in: try await freshSnapshot(run)), let shown = now.value,
                   Resolver.fold(shown) != Resolver.fold(value) {
                    throw DesktopError.failed("the editor shows \"\(shown)\" after typing \"\(value)\"")
                }
            }
            // A cell shows typed text only once the edit is committed (Return), which the plan's next step does; so does a
            // spin box (Qt applies a typed number on Return): its check waits for that key.
            if step.action == .set, !selectedCell, resolved?.element?.role == "AXIncrementor", run.nextStep.map(Self.isCommitKey) == true,
               let target = resolved.flatMap({ r in r.element.map { Target(ref: $0.ref, anchor: fingerprint.map { .element($0) }) } }) {
                run.deferredCheck = .valueEquals(target, value)
                return mode
            }
            // Otherwise the spin box applies the typed number only when focus leaves it: Tab commits it before the read-back.
            if step.action == .set, !selectedCell, resolved?.element?.role == "AXIncrementor" {
                _ = try await perform(.key(KeyCombo(key: "tab")))
            }
            if step.action == .set, !selectedCell, let shown = try await valueTook(fingerprint, value, run: run, since: typed).flatMap({ $0 ? nil : run.lastShownValue ?? "" }) {
                throw DesktopError.failed("\(step.target?.description ?? "the field") shows \"\(shown)\" after setting \"\(value)\"")
            }
            return mode
        case .select:
            let o = try await perform(.selectText(resolved?.handle, step.text ?? ""))
            if o.honored == false { throw DesktopError.failed(o.note ?? "the selection did not take") }
            return o.mode
        case .key:
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)) else { throw DesktopError.failed("bad key combo \(step.text ?? "")") }
            if combo.modifiers.isEmpty, combo.key.count == 1 || combo.key.lowercased() == "tab",
               let snap = try? await currentSnapshot(run), Self.focusIsCanvas(snap) {
                throw DesktopError.refused("\(combo) would reach a canvas or document surface, where plain keys are tool and view shortcuts")
            }
            // Select-all before typing means "replace this text"; without a text field in focus it selects the app's
            // content instead (the whole image in a painting app) and the typing goes wherever focus happens to be.
            if combo.modifiers == [.command], combo.key.lowercased() == "a", run.nextStep?.action == .type, run.nextStep?.target == nil {
                await settleInput(run)
                guard let snap = try? await freshSnapshot(run), let editor = Self.focusedElement(snap), Self.isTextInput(editor) else {
                    throw DesktopError.refused("cmd+a before typing needs a text field with keyboard focus, and none has it")
                }
                let mode = try await perform(.key(combo)).mode
                // The next typing replaces this editor's text: it must still have focus then, and show exactly the text.
                run.replacing = Resolver.fingerprint(of: editor, in: snap)
                return mode
            }
            return try await perform(.key(combo)).mode
        case .menu:
            return try await perform(.menu(step.menu ?? [])).mode
        case .drag:
            guard let a = resolved?.point, let b = destination?.point else { throw DesktopError.failed("drag needs two targets") }
            // Drag and drop as a hand does it: hold after pressing (apps start a drag session only after a pause and a
            // few points of movement), then hover over the destination so it can accept the drop before release.
            let n = max(8, Int(a.distance(to: b) / 6))
            let nudge = ScreenPoint(x: a.x + (b.x > a.x ? 4 : -4), y: a.y + (b.y > a.y ? 4 : -4))
            let path = Array(repeating: a, count: 12) + Array(repeating: nudge, count: 12) + (0...n).map { i -> ScreenPoint in
                let t = Double(i) / Double(n)
                return ScreenPoint(x: nudge.x + (b.x - nudge.x) * t, y: nudge.y + (b.y - nudge.y) * t)
            } + Array(repeating: b, count: 36)
            return try await perform(.drag(path)).mode
        case .scroll:
            let snap = try await currentSnapshot(run)
            let p = resolved?.point ?? (snap.windows.first(where: \.isFocused)?.frame?.center ?? ScreenPoint(x: 0, y: 0))
            return try await perform(.scroll(p, dx: 0, dy: (step.amount ?? 3) * 40)).mode
        case .wait:
            try? await Task.sleep(nanoseconds: UInt64(max(0, step.amount ?? 300)) * 1_000_000)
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
        if let t = s.target { parts.append(t.description) }
        parts.append("\"\(s.text ?? "")\"")
    case .wait: parts.append("\(Int(s.amount ?? 0)) ms")
    case .launch, .escalate, .call: parts.append("\"\(s.text ?? "")\"")
    default:
        if let t = s.target { parts.append(t.description) }
        if let t = s.to { parts.append("→ \(t.description)") }
    }
    return parts.joined(separator: " ")
}
