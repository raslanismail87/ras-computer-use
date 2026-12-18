import Foundation

/// Executes whole goals: observe → (skill | plan) → bind → act → react → verify → learn, with bounded recovery.
public final class TaskEngine: @unchecked Sendable {
    public let desktop: DesktopIO
    public let planner: Planner?
    public let grounder: VisualGrounder?
    public let checker: ScreenChecker?
    public let healer: CandidateHealer?
    public let memory: SkillMemory?
    public let atlas: AppAtlas?
    public let strokes: StrokeBank
    public let safety: SafetyGate
    public let renderer: ObservationRenderer
    public let sessionId: String
    public let maxReplans: Int
    let resolver: Resolver
    let waits: WaitHub
    let visibleText = VisibleTextMemory()
    let shown: ShownStates
    let episodes = EpisodeBuffer()
    private let sessionStateLock = NSLock()
    /// Files whose fresh write (`FileStamp.written(before:now:)`) was proven during an earlier call on this same
    /// `TaskEngine` instance, keyed by standardized expanded path. Consulted ONLY in explicit `act` runs.
    static let maxSessionWrittenFiles = 256
    private var sessionWrittenFiles: [String: FileStamp] = [:]
    private var sessionWrittenOrder: [String] = []
    /// Most recent coordinate/mark click per active explicit `Run` (cleaned up on run exit).
    private var explicitCoordClicks: [ObjectIdentifier: (point: ScreenPoint, windowRef: String?)] = [:]

    /// `shown` outlives an engine that is replaced (a server makes a new one once a model key is there): what the
    /// caller was shown is the caller's, whichever engine showed it.
    public init(desktop: DesktopIO, planner: Planner?, grounder: VisualGrounder? = nil, checker: ScreenChecker? = nil,
                memory: SkillMemory? = nil, safety: SafetyGate = SafetyGate(), renderer: ObservationRenderer = ObservationRenderer(),
                sessionId: String = "rcu", maxReplans: Int = 2, shown: ShownStates = ShownStates(),
                healer: CandidateHealer? = nil, atlas: AppAtlas? = nil, strokes: StrokeBank = .shared) {
        self.shown = shown
        self.desktop = desktop
        self.planner = planner
        self.grounder = grounder
        self.checker = checker
        self.healer = healer
        self.memory = memory
        self.atlas = atlas
        self.strokes = strokes
        self.safety = safety
        self.renderer = renderer
        self.sessionId = sessionId
        self.maxReplans = maxReplans
        resolver = Resolver(desktop: desktop, grounder: grounder)
        waits = WaitHub(desktop: desktop, resolver: resolver, checker: checker)
        let memory = visibleText
        waits.decorate = { memory.apply(&$0) }
        waits.onFileWriteVerified = { [weak self] path, stamp in
            self?.recordSessionWrittenFile(path, stamp: stamp)
        }
        waits.sessionWrittenFile = { [weak self] path in
            self?.sessionWrittenFileStamp(path)
        }
    }

    static func standardizedFilePath(_ path: String) -> String {
        SafeFile.standardize(path)
    }

    func recordSessionWrittenFile(_ path: String, stamp: FileStamp) {
        let key = Self.standardizedFilePath(path)
        sessionStateLock.withLock {
            if sessionWrittenFiles[key] == nil {
                sessionWrittenOrder.append(key)
            }
            sessionWrittenFiles[key] = stamp
            while sessionWrittenFiles.count > Self.maxSessionWrittenFiles, !sessionWrittenOrder.isEmpty {
                let oldest = sessionWrittenOrder.removeFirst()
                sessionWrittenFiles.removeValue(forKey: oldest)
            }
        }
    }

    func removeSessionWrittenFile(_ path: String) {
        let key = Self.standardizedFilePath(path)
        sessionStateLock.withLock {
            sessionWrittenFiles.removeValue(forKey: key)
            sessionWrittenOrder.removeAll { $0 == key }
        }
    }

    func sessionWrittenFileStamp(_ path: String) -> FileStamp? {
        let key = Self.standardizedFilePath(path)
        return sessionStateLock.withLock { sessionWrittenFiles[key] }
    }

    func noteExplicitCoordClick(for run: Run, point: ScreenPoint, windowRef: String?) {
        let id = ObjectIdentifier(run)
        sessionStateLock.withLock { explicitCoordClicks[id] = (point, windowRef) }
    }

    func clearExplicitCoordClick(for run: Run) {
        let id = ObjectIdentifier(run)
        _ = sessionStateLock.withLock { explicitCoordClicks.removeValue(forKey: id) }
    }

    func explicitCoordClick(for run: Run) -> (point: ScreenPoint, windowRef: String?)? {
        let id = ObjectIdentifier(run)
        return sessionStateLock.withLock { explicitCoordClicks[id] }
    }

    public static var language: String? { Locale.preferredLanguages.first.map { String($0.prefix(2)) } }
    public static let budgetGraceMs = 3_000
    static let maxUnverifiedContinues = 3
    /// Rounds of planning from a new screen in one run (on top of replans after failures); the time budget bounds them too.
    static let maxContinuations = 12
    /// Replans beyond `maxReplans` allowed while each one starts from a new state.
    static let progressReplans = 3

    // MARK: Observation

    public func observe(_ app: AppRef, budget: Int? = nil, withMenu: Bool = true) async throws -> (Snapshot, String) {
        var snap = try await desktop.snapshot(app, options: SnapshotOptions())
        // An app that did not answer for its window list is asked once more: a plan made from no windows would look
        // for what to work on somewhere else.
        if snap.unanswered, snap.windows.isEmpty, let again = try? await desktop.snapshot(app, options: SnapshotOptions()) { snap = again }
        // Outside AppKit, or when an AppKit window draws its own UI (canvas/custom views), read visible text once via
        // OCR and attach it to interactive controls.
        let focused = snap.windows.first(where: \.isFocused) ?? snap.windows.first
        let needsOCR = app.toolkit != "appkit" || !ObservationRenderer.drawnWindows(snap).isEmpty
        async let ocrBoxes: [TextBox] = (needsOCR && focused?.frame != nil)
            ? ((try? await desktop.ocr(focused!.frame!, in: app)) ?? []) : []
        let menu = withMenu ? ((try? await desktop.menuIndex(app)) ?? []) : []
        Self.attachVisibleText(await ocrBoxes, to: &snap)
        if needsOCR { visibleText.remember(snap) }
        var r = renderer
        if let budget { r.tokenBudget = budget }
        let current = await desktop.frontmostApp()?.pid == app.pid
        let atlasHint = atlas?.advertise(for: app.bundleId ?? app.name)
        return (snap, r.render(snap, menu: menu, language: Self.language, menuState: current ? .current : .stale, atlasHint: atlasHint))
    }

    /// Focus moves with input that the run's cached snapshot predates.
    func freshSnapshot(_ run: Run) async throws -> Snapshot {
        run.stale = true
        return try await currentSnapshot(run)
    }

    func currentSnapshot(_ run: Run) async throws -> Snapshot {
        if !run.stale, let s = run.snapshot { return s }
        let mark = waits.events(run.app)
        let structural = waits.structuralEvents(run.app)
        let content = waits.contentEvents(run.app)
        let walkAll = run.target?.shownBefore(for: run.app)?.options.walkAllWindows ?? false
        var s = try await run.measure(\.observeMs) { try await desktop.snapshot(run.app, options: SnapshotOptions(walkAllWindows: walkAll)) }
        run.snapshotMark = mark
        run.snapshotStructuralMark = structural
        run.snapshotFullContentMark = content
        run.snapshotIsFullWalk = true
        run.snapshotFromWait = false
        run.targetHandleCache.removeAll(keepingCapacity: true)
        visibleText.apply(&s)
        run.titlesSeen.formUnion(s.windows.map(\.title))
        if run.initialTitles == nil { run.initialTitles = Set(s.windows.map(\.title)) }
        run.snapshot = s
        run.stale = false
        return s
    }

    func compact(_ run: Run) -> String? {
        guard let snap = run.snapshot else { return nil }
        var r = renderer
        r.tokenBudget = 1200
        r.menuTokenBudget = 0
        return r.render(snap, language: Self.language)
    }

    func ms(_ t: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6 }

    // MARK: Goals

    /// Runs a caller-supplied program (the `act` tool): no planning; stops at the first failed guard.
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

    /// Lets go of every key a `keydown` step still holds; a release is allowed after cancellation too.
    /// Keeps any key recorded when its release throws so subsequent cleanup can retry.
    func releaseHeld(_ box: TargetBox, app: AppRef, delivery: DeliveryPreference) async {
        for combo in box.held.reversed() {
            do {
                _ = try await desktop.perform(.keyUp(combo), on: app, preference: delivery)
                box.release(combo)
            } catch {
                continue
            }
        }
    }

    private func runWithinBudget(_ request: GoalRequest, fixedProgram: Program?, progress: (@Sendable (String) -> Void)?,
                                 started: DispatchTime) async -> GoalResult {
        let previousFront = await desktop.frontmostApp()
        let box = TargetBox()
        let opCtx = OperationContext.current
        let opGen = opCtx?.generation ?? StageHub.shared.allocateGeneration()
        let opId = opCtx?.id ?? "op-\(opGen)"
        let appLabel = request.app ?? previousFront?.name ?? "Desktop"
        let hasStage = StageHub.shared.hasSink
        if hasStage {
            StageHub.shared.emit(.operationStarted(opId: opId, opGen: opGen, app: appLabel,
                                                   foreground: request.delivery == .foreground))
        }
        let isStructural = request.privacy.disclosure == .structural || StageHub.shared.disclosure == .structural
        let wrappedProgress: (@Sendable (String) -> Void)? = (hasStage || isStructural) ? { @Sendable message in
            let safe = isStructural ? "Running step" : String(message.prefix(80))
            if hasStage {
                StageHub.shared.emit(.operationStep(opGen: opGen, step: safe))
            }
            progress?(isStructural ? safe : message)
        } : progress

        let gate = AttentionGate.scoped(policy: request.attention, budget: request.attentionBudget)
        var result = await AttentionGate.$current.withValue(gate) {
            await runCore(request, fixedProgram: fixedProgram, progress: wrappedProgress, target: box, started: started)
        }
        if hasStage {
            switch result.status {
            case .succeeded:
                StageHub.shared.emit(.verifiedDone(opGen: opGen, frame: nil))
            case .needsHelp, .needsConfirmation:
                StageHub.shared.emit(.needsAttention(opGen: opGen, frame: nil))
            case .completed, .failed:
                break
            }
            StageHub.shared.emit(.operationEnded(opGen: opGen))
        }
        // A key a `keydown` step pressed is let go however the run ended (a release is allowed after cancellation too),
        // and EVERY app touched during the run (including multi-app `.app` switches) is settled before hand-back.
        if let app = box.app {
            await releaseHeld(box, app: app, delivery: request.delivery)
        }
        let touched = box.touchedApps.isEmpty ? (box.app.map { [$0] } ?? []) : box.touchedApps
        for touchedApp in touched {
            await desktop.settle(touchedApp)
        }
        // However the run ended, the app the person was working in is in front again when the run brought its own
        // forward (a goal that asks for the app to be in front keeps it there).
        let wantsFront = result.status == .succeeded && GoalContract.derive(goal: request.goal, criterion: request.successCriterion).activation != nil
        if request.restoreFocus, !wantsFront, Self.cancellationReason() == nil, let prev = previousFront,
           let now = await desktop.frontmostApp(), touched.contains(where: { $0.pid == now.pid }), prev.pid != now.pid {
            // Restoring the user's own prior frontmost app is guaranteed hand-back cleanup, not a new attention spend.
            await AttentionGate.$current.withValue(AttentionGate(policy: .foreground)) {
                try? await desktop.activate(prev)
            }
        }
        // What the caller is told of the app(s) is read once every app has been handed back and the person's own app is
        // in front again.
        if let app = box.app, request.after != .none, result.cancellation == nil, Self.cancellationReason() == nil {
            await observeAfter(&result, app: app, box: box, request: request, started: started)
        }
        return result
    }

    /// Adds what the app(s) show after a caller's program to the result: the changes since the observation the caller
    /// last had, or the whole observation when it had none, asked for all of it, or the changes are too many to list.
    /// Multi-app runs collect per-app diff blocks for every touched app.
    func observeAfter(_ result: inout GoalResult, app: AppRef, box: TargetBox, request: GoalRequest, started: DispatchTime) async {
        let t0 = DispatchTime.now()
        let left = Double(request.timeBudgetMs + Self.budgetGraceMs) - ms(started) - Self.afterReserveMs
        guard left > 0 else { return }
        var totalWaited = 0.0
        let appsToReport: [AppRef] = box.touchedApps.count > 1 ? box.touchedApps : [app]
        var blocks: [String] = []
        var plain = renderer
        plain.menuTokenBudget = 0

        for targetApp in appsToReport {
            let rem = Double(request.timeBudgetMs + Self.budgetGraceMs) - ms(started) - Self.afterReserveMs
            guard rem > 0 else { break }
            let last = appsToReport.count > 1 ? box.lastAction(for: targetApp) : box.lastAction
            if let mark = last.mark {
                // Guarded adaptive settle (timestamp-aware WaitHub.quiet returns immediately if already quiet):
                // - verified final effect with no pending queued input AND a reaction event already arrived: 15/20 ms;
                // - unverified or not-yet-reacted synchronous AX action: quietMs 20, firstEventMs 100 ms (so async
                //   reactions after a pre-existing `done:` match are never clipped);
                // - queued background/foreground input: quietMs 40, firstEventMs 120 ms, maxMs 400 ms.
                let reacted = waits.events(targetApp) > mark
                let quietMs: Double
                let minMs: Double
                let firstEventMs: Double
                let capMs: Double
                if (last.verified && !last.inputPending && reacted) || last.effectApplied {
                    quietMs = 15; minMs = 0; firstEventMs = 20; capMs = 100
                } else if last.mode == .accessibility && !last.inputPending {
                    quietMs = 20; minMs = 0; firstEventMs = 100; capMs = 150
                } else {
                    quietMs = 40; minMs = 15; firstEventMs = 120; capMs = min(400, Self.afterSettleMaxMs)
                }
                let waited = await waits.quiet(targetApp, since: mark, quietMs: quietMs, minMs: minMs,
                                               firstEventMs: firstEventMs, maxMs: min(capMs, rem / 2))
                totalWaited += waited
            }
            let record: ShownStates.Record? = {
                if appsToReport.count > 1 { return box.shownBefore(for: targetApp) ?? shown.last(targetApp) }
                return box.shownRecord.flatMap { $0.snapshot.app.pid == targetApp.pid ? $0 : nil }
                    ?? (box.shownRecord == nil ? nil : shown.last(targetApp))
            }()
            let options = record?.options ?? SnapshotOptions()
            guard var now = try? await desktop.snapshot(targetApp, options: options) else { continue }
            if now.unanswered, now.windows.isEmpty, let again = try? await desktop.snapshot(targetApp, options: options) { now = again }
            guard Self.cancellationReason() == nil else { return }
            visibleText.apply(&now)
            let refs: Set<String>
            let block: String
            if request.after == .changes, !box.showWhole, let before = record?.snapshot,
               let changes = ObservationDiff.report(from: before, to: now, renderer: plain, language: Self.language) {
                block = "changes since your last observation of \(targetApp.name):\n" + changes.text
                refs = changes.refs
            } else {
                let whole = plain.rendered(now, language: Self.language)
                block = request.after == .changes && record != nil && !box.showWhole
                    ? "\(targetApp.name) as it is now (the changes are too many to list, or the last observation was not complete):\n" + whole.text : whole.text
                refs = whole.refs
            }
            noteShown(now, refs: refs, options: options)
            blocks.append(block)
        }
        guard !blocks.isEmpty else { return }
        result.observation = blocks.joined(separator: "\n\n")
        result.reportsAfter = true
        let spent = ms(t0)
        result.timing.waitMs += totalWaited
        result.timing.observeMs += max(0, spent - totalWaited)
        result.timing.totalMs = ms(started)
    }

    /// `started` is when the run's budget began, the origin of its hard stop.
    private func runCore(_ request: GoalRequest, fixedProgram: Program?, progress: (@Sendable (String) -> Void)?, target: TargetBox,
                         started: DispatchTime) async -> GoalResult {
        let timing = Timing()
        func finish(_ r: Run?, _ status: GoalStatus, _ summary: String, observation: String? = nil, pending: String? = nil,
                    skill: SkillUse? = nil) -> GoalResult {
            if let r {
                target.noteLastAction(mark: r.lastActionEventMark, inputPending: r.pendingInput,
                                      mode: r.lastActionMode, verified: r.lastActionVerified,
                                      effectApplied: r.lastActionEffectApplied, app: r.app)
            }
            var t = r?.timing ?? timing
            t.totalMs = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
            if let ledger = OperationContext.current?.requests { t.account(ledger) }
            let note = r.flatMap { run in
                Self.deliveryNote(app: run.app.name, realInput: run.realInputKinds.values.reduce(into: Set<InputKind>()) { $0.formUnion($1) },
                                  records: run.records, explicit: run.explicit, status: status)
            }
            var out = GoalResult(status: status, summary: note.map { "\(summary); \($0)" } ?? summary, steps: r?.records ?? [], timing: t,
                                 observation: observation, pending: pending, skill: skill, app: r?.app.name)
            out.pointerBounds = r?.pointerBounds
            out.strokeBounds = r?.strokeBounds
            out.execution = r?.execution
            out.lastPointerPoint = r?.lastPointerPoint
            return out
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
        defer { clearExplicitCoordClick(for: run) }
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
        var remembered: (Skill, [String: String], [Int: String])? = nil
        if fixedProgram == nil, let match = memory?.match(goal: request.goal, app: app, language: Self.language) {
            let candidateProg = match.0.program
            // Keep goal-extracted bindings in sealed caller data rather than `program.params` so braces/expressions
            // inside them are never interpreted as templates (R13-01).
            let candidateInputs = match.1.merging(request.inputs) { _, input in input }
            let (resolvedCandidate, _, candIssues) = candidateProg.resolvedValidated(with: candidateInputs)
            if candIssues.isEmpty {
                let (branch, decisions) = await predictBranch(for: resolvedCandidate, skill: match.0, run: run)
                if Self.trustedForReplay(match.0, contract: contract, goal: request.goal, mode: .automatic, branch: branch) {
                    remembered = (match.0, match.1, decisions)
                }
            }
        }

        // Validate bare refs against what the caller was shown for this app BEFORE taking any entry snapshot
        // (for multi-app programs, validate steps before the first `.app`/`.launch` switch upfront and post-switch
        // steps inside `perform` against the switched app). Refusals still populate `observation` in `observeAfter`.
        let record = run.explicit ? shown.last(app) : nil
        target.shownRecord = record
        if let fixedProgram, run.explicit, request.refsNeedObservation {
            let prefixProgram: Program
            if let switchIdx = fixedProgram.steps.firstIndex(where: { $0.action == .app || $0.action == .launch }) {
                prefixProgram = Program(steps: Array(fixedProgram.steps[..<switchIdx]), handlers: fixedProgram.handlers)
            } else {
                prefixProgram = fixedProgram
            }
            let named = Self.bareRefs(prefixProgram)
            if record == nil, let ref = named.first {
                return finish(run, .needsHelp, "the program names \(ref), but \(app.name) has not been looked at in this session: refs come from "
                              + "`look` or from an earlier result and name nothing before that. Look first, or name the target by role and label "
                              + "(@AXButton\"Save\")")
            }
            if let seen = record?.refs, let ref = named.first(where: { !seen.contains($0) }) {
                target.showWhole = true
                return finish(run, .needsHelp, "the program names \(ref), which no observation of \(app.name) in this session has shown you "
                              + "(it may come from before the server restarted, or from another app). Use a ref from `look` or from a result, "
                              + "or name the target by role and label (@AXButton\"Save\")")
            }
        }

        // Observe. Defer the entry walk when an explicit program immediately switches/launches another app.
        let switchesImmediately = fixedProgram != nil && run.explicit
            && (fixedProgram?.steps.first?.action == .launch || fixedProgram?.steps.first?.action == .app)
        var observation: String = ""
        if switchesImmediately {
            run.snapshot = nil
            run.planningSnapshot = record?.snapshot
            run.initialSnapshot = nil
            run.stale = true
        } else {
            do {
                try await run.measure(\.observeMs) {
                    let mark = waits.events(app)
                    let structural = waits.structuralEvents(app)
                    let content = waits.contentEvents(app)
                    if fixedProgram != nil || remembered != nil {
                        // Match the caller's last observation options so `fastRefresh` hits across `look -> act -> observeAfter`;
                        // for CLI/unobserved non-explicit runs (`!run.explicit`), walk all windows as before.
                        let rawEntry = record?.options ?? SnapshotOptions(walkAllWindows: !run.explicit && fixedProgram != nil)
                        let defaults = SnapshotOptions()
                        let entryOptions = SnapshotOptions(
                            allWindows: rawEntry.allWindows,
                            maxElements: rawEntry.maxElements > 0 ? rawEntry.maxElements : defaults.maxElements,
                            maxDepth: rawEntry.maxDepth > 0 ? rawEntry.maxDepth : defaults.maxDepth,
                            walkAllWindows: rawEntry.walkAllWindows
                        )
                        var snap = try await desktop.snapshot(app, options: entryOptions)
                        visibleText.apply(&snap)
                        run.snapshot = snap
                        run.planningSnapshot = record?.snapshot ?? snap
                        observation = ""
                    } else {
                        let (snap, text) = try await observe(app)
                        run.snapshot = snap
                        run.planningSnapshot = snap
                        observation = text
                    }
                    run.snapshotMark = mark
                    run.snapshotStructuralMark = structural
                    run.snapshotFullContentMark = content
                    run.snapshotIsFullWalk = !(run.snapshot?.truncated ?? true)
                    run.initialSnapshot = run.snapshot
                    run.stale = false
                }
            } catch {
                return finish(run, .needsHelp, "could not observe \(app.name): \(error)")
            }
        }
        if contract.unformatted != nil, let first = run.initialSnapshot { run.styleBefore = await styleBefore(first, app: app) }

        let files = OperationContext.current?.files
        for path in contract.outputs { files?.register(path, desktop.fileStamp(path)) }
        var replayBindings: [String: String] = [:]
        var replayBindingConflicted = false
        func effectiveInputs() -> [String: String] {
            replayBindings.isEmpty ? request.inputs : replayBindings.merging(request.inputs) { _, input in input }
        }
        var plannedOn = run.planningSnapshot
        func accept(_ p: Program) -> Program {
            plannedOn = run.planningSnapshot
            let (resolvedForFiles, _, fileIssues) = p.resolvedValidated(with: effectiveInputs())
            if fileIssues.isEmpty {
                for path in Self.filePaths(resolvedForFiles) { files?.register(path, desktop.fileStamp(path)) }
            }
            return Self.anchored(p, in: run.planningSnapshot, marks: shown.last(run.app)?.marks ?? [:])
        }

        // Skill memory or plan.
        var program: Program
        var skill: Skill?
        var skillUse: SkillUse?
        let replanBudget = fixedProgram == nil ? maxReplans : 0
        if let fixedProgram {
            program = accept(fixedProgram)
        } else if let (s, params, expectedDecisions) = remembered {
            skill = s
            replayBindings = params
            program = accept(s.program)
            run.fingerprints = Dictionary(s.fingerprints.map { (Self.stepKey($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
            if !expectedDecisions.isEmpty {
                run.expectedBranchDecisions = (expectedDecisions, s.template)
            }
            skillUse = SkillUse(template: s.template, replayed: true, learned: false)
            progress?("replaying skill \"\(s.template)\"")
        } else {
            guard let planned = await plan(run, observation: observation, failure: nil, previous: nil) else {
                return finish(run, .needsHelp, "the planner is unavailable or returned no valid plan", observation: compact(run))
            }
            program = accept(planned)
        }
        func continuing(_ next: Program) -> Program {
            var earlier = program.doneWhen
            if run.visualUnavailable, let parts = earlier?.parts {
                let kept = parts.filter { if case .check = $0 { return false }; return true }
                earlier = kept.isEmpty ? nil : kept.count == 1 ? kept[0] : .all(kept)
            }
            var stampedNext = next.exportedMacros
            for i in stampedNext.indices where stampedNext[i].pass == nil {
                stampedNext[i].pass = run.pass
            }
            for (k, newVal) in next.params {
                if let prev = replayBindings.removeValue(forKey: k), !run.performed.isEmpty, prev != newVal {
                    replayBindingConflicted = true
                }
            }
            var merged = Program(template: program.template, params: program.params.merging(next.params) { _, n in n },
                                 steps: next.steps, handlers: next.handlers + program.handlers,
                                 doneWhen: Self.mergedDone(earlier, next.doneWhen), next: next.next,
                                 exportedMacros: program.exportedMacros + stampedNext)
            if program.sealedOrigin != nil || next.sealedOrigin != nil {
                var origEarlier = program.sealedOrigin?.doneWhen ?? earlier
                if run.visualUnavailable, let parts = origEarlier?.parts {
                    let kept = parts.filter { if case .check = $0 { return false }; return true }
                    origEarlier = kept.isEmpty ? nil : kept.count == 1 ? kept[0] : .all(kept)
                }
                let reserved = Set(request.inputs.keys).union(replayBindings.keys)
                merged.sealedOrigin = Program.SealedOrigin.merge(
                    previous: program,
                    next: next,
                    earlierDone: origEarlier,
                    extraReserved: reserved,
                    combineDone: Self.mergedDone
                )
            }
            return accept(merged)
        }
        func dropLeadingSteps(_ count: Int) {
            guard count > 0 else { return }
            program.steps.removeFirst(min(count, program.steps.count))
            if var origin = program.sealedOrigin {
                origin.steps.removeFirst(min(count, origin.steps.count))
                program.sealedOrigin = origin
            }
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
            // Render each completed step from its immutable execution-time resolved snapshot so later replans that
            // redefine parameters never rewrite earlier history, and sealed literals are never re-expanded (R14-03, R15-04).
            let executed = run.performed.filter { run.stepBranchOutcomes[$0.key] != "skip" }
                .map { (step: $0.resolved, key: $0.key, unverified: $0.unverified) }
            let done = Self.readable(executed, fingerprints: run.fingerprints, params: [:], now: run.planningSnapshot)
                .enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "; ")
            guard !done.isEmpty else { return "" }
            let circling = Self.circling(run.comparableDone).map { " The last of these was done \($0) times without the goal getting closer: reach it another way." } ?? ""
            return " Already done: \(done). Do not redo these.\(circling)"
        }

        // Execute with bounded recovery.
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
            let repeated = max(Self.restartedPrefix(program, completed: completed, inputs: effectiveInputs(), planning: run.planningSnapshot),
                               step == nil ? 0 : Self.repeatedTail(program, completed: completed, failed: "", inputs: effectiveInputs(), planning: run.planningSnapshot))
            if repeated > 0 {
                progress?("skipping \(repeated) planned step(s) that repeat work already done")
                dropLeadingSteps(repeated)
            }
            return true
        }
        var verified = false
        var finalCriterion: Condition?
        var lastResolvedDoneWhen: Condition?
        var lastResolvedHandlers: [Handler] = []
        var unresolved: [String] = []
        var unconfirmed = false
        var screenUnchecked: String?
        while true {
            for i in program.exportedMacros.indices where program.exportedMacros[i].pass == nil {
                program.exportedMacros[i].pass = run.pass
            }
            if skill == nil {
                run.expectedBranchDecisions = nil
            }
            let (resolvedProgram, resolvedParams, paramIssues) = program.resolvedValidated(with: effectiveInputs())
            run.activeParams = program.sealedOrigin.map { resolvedParams.merging($0.data) { _, sealed in sealed } } ?? resolvedParams
            let sourceForExec: Program
            if let origin = program.sealedOrigin {
                var s = program
                s.params = origin.params
                s.steps = origin.steps
                s.handlers = origin.handlers
                s.doneWhen = origin.doneWhen
                s.next = origin.next ?? program.next
                sourceForExec = s
            } else {
                sourceForExec = program
            }
            lastResolvedDoneWhen = paramIssues.isEmpty ? resolvedProgram.doneWhen : nil
            lastResolvedHandlers = paramIssues.isEmpty ? resolvedProgram.handlers : []
            let activeAttention = AttentionGate.current?.policy ?? request.attention ?? .backgroundFirst
            let unfit: [String]
            if !paramIssues.isEmpty {
                unfit = paramIssues
            } else {
                switch IRAdmitter.admit(resolvedProgram, source: sourceForExec, privacy: request.privacy, attention: activeAttention) {
                case .success: unfit = []
                case .failure(let err): unfit = err.issues
                }
            }
            var outcome = unfit.isEmpty ? await execute(resolvedProgram, source: sourceForExec, run: run)
                : ExecOutcome.failed(step: resolvedProgram.steps.first ?? Step(id: 0, action: .wait), reason: "the program cannot run as written: " + unfit.prefix(3).joined(separator: "; "))
            if !target.held.isEmpty { await releaseHeld(target, app: run.app, delivery: request.delivery) }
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
                // Mark any macro invocation interrupted by a checkpoint as incomplete on its originating pass (R8-02).
                run.failedMainStepIds[run.pass, default: []].insert(run.currentMainStepId ?? step.id)
                run.currentMainStepId = nil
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
                // Record the enclosing main-program step as failed on its originating pass before any replan increments `run.pass` (R7-04).
                let failedStepId = run.currentMainStepId ?? step.id
                run.failedMainStepIds[run.pass, default: []].insert(failedStepId)
                run.currentMainStepId = nil
                if let s = skill {
                    memory?.recordGuardFailure(s.id, app: app, expectedHash: s.computedHash())
                    run.failedProcedures.insert(s.template)
                    skill = nil
                    run.expectedBranchDecisions = nil
                    run.branchDecisions.removeAll()
                    skillUse = SkillUse(template: s.template, replayed: false, learned: false)
                    run.pass += 1
                    progress?("skill guard failed (\(reason)); planning afresh")
                    await refreshObservation()
                    let failure = "A remembered procedure failed at step \(step.id) (\(PlanDSL_describe(step))): \(reason).\(alreadyDone())"
                    guard let fresh = await plan(run, observation: observation, failure: failure, previous: nil) else {
                        return finish(run, .needsHelp, "skill replay failed and planning is unavailable", observation: compact(run))
                    }
                    program = continuing(fresh)
                    let restarted = Self.restartedPrefix(program, completed: run.comparableDone, inputs: effectiveInputs(), planning: run.planningSnapshot)
                    dropLeadingSteps(restarted)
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
                let restarted = max(Self.restartedPrefix(program, completed: completed, inputs: effectiveInputs(), planning: run.planningSnapshot),
                                    Self.repeatedTail(program, completed: completed, failed: run.comparableAttempt(step), inputs: effectiveInputs(),
                                                      planning: run.planningSnapshot))
                if restarted > 0 {
                    progress?("skipping \(restarted) replanned step(s) that repeat work already done")
                    dropLeadingSteps(restarted)
                }
                continue
            case .completed:
                run.currentMainStepId = nil
                let proven: Bool = await {
                    guard resolvedProgram.next != nil else { return false }
                    guard let c = Self.completion(resolvedProgram.doneWhen, contract: contract), Self.provesOutcome(c, contract: contract) else { return false }
                    return await waits.evaluate(c, app: run.app)
                }()
                if let remaining = resolvedProgram.next, !proven {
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
            var done = resolvedProgram.doneWhen
            if let currentDone = done {
                switch validateAndAnchorPostSwitch(currentDone, run: run) {
                case .success(let anchoredDone): done = anchoredDone
                case .failure(let refErr):
                    return finish(run, .needsHelp, refErr, observation: compact(run), skill: skillUse)
                }
            }
            let criterion = Self.completion(done, contract: contract, styledBefore: await styleKept(run, done: done, contract: contract))
            finalCriterion = criterion
            if let criterion {
                var o = await run.measureWait {
                    await waits.wait(criterion, app: run.app, timeoutMs: min(4000, max(500, run.remainingMs)),
                                     settleMs: Self.awaitsWindow(criterion) ? nil : Self.completionSettleMs,
                                     since: run.lastActionEventMark, otherWindowSettleMs: Self.otherWindowSettleMs,
                                     allowSessionWrittenFiles: run.explicit)
                }
                if let reason = Self.cancellationReason() { return cancelled(run, reason) }
                let unopened = Self.unopenedInput(contract, titles: run.titlesSeen, initial: run.initialTitles ?? [])
                if let missing = unopened {
                    let earlier = o.satisfied ? nil : o.detail
                    o.satisfied = false
                    o.unobserved = false
                    o.detail = (earlier.map { $0 + "; " } ?? "") + "no window showed \((missing as NSString).lastPathComponent) during the run, so the document worked on is not the file the goal opens (\(missing)); open that file"
                }
                if o.satisfied, let stale = Self.changedAfterSave(run.timeline, contract: contract, stamp: desktop.fileStamp,
                                                                  resolvedLabels: run.timelineLabels, outputStampsAfter: run.outputStampsAfter) {
                    removeSessionWrittenFile(stale.path)
                    o.satisfied = false
                    o.unobserved = false
                    o.detail = ("\(stale.path) was written before step \(stale.step.id) (\(PlanDSL_describe(stale.step))) changed the document, so the file misses that change; save it again after the last change")
                }
                if o.satisfied, let lines = contract.replacement, let snap = try? await freshSnapshot(run),
                   let shown = await replacementMissing(lines, in: snap, app: run.app) {
                    o.satisfied = false
                    o.unobserved = false
                    o.detail = "\(Self.notExactly); it shows \"\(Self.quoted(String(shown.prefix(160))))\""
                }
                unconfirmed = false
                screenUnchecked = nil
                if o.satisfied, fixedProgram == nil, !Self.asksForInformation(request.goal), Self.provesOutcome(criterion, contract: contract),
                   !Self.decidesOutcome(criterion, contract: contract, goal: request.goal, entered: run.enteredTexts,
                                        inputs: request.inputs, initialSnapshot: run.initialSnapshot) {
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
                if !o.satisfied, unopened == nil, let shown = await shownAnswer(criterion, run: run, contract: contract) {
                    var r = finish(run, .succeeded, "the app shows \(shown); that is the answer (read from the screen; the plan had guessed another value)",
                                   observation: compact(run), skill: skillUse)
                    r.verification = .answerShown
                    return r
                }
                if !o.satisfied {
                    if o.judgeUnavailable || Self.visualFailure(o.detail ?? "") { run.visualUnavailable = true }
                    if let s = skill {
                        memory?.recordFailedReplay(s.id, app: app, expectedHash: s.computedHash())
                        skill = nil
                        run.expectedBranchDecisions = nil
                        run.branchDecisions.removeAll()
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
                    if let s = skill { memory?.recordUse(s.id, app: app, success: false, expectedHash: s.computedHash()) }
                    if unconfirmed {
                        var r = finish(run, .needsHelp, "all \(run.records.count) step(s) ran and their checks held (\(criterion)), but \(o.detail ?? Self.resultNotShown); check what the app shows",
                                       observation: compact(run), skill: skillUse)
                        r.verification = .unverified
                        r.unresolved = [Self.resultShownDescription]
                        return r
                    }
                    if o.unobserved {
                        var r = finish(run, .needsHelp, "the goal could not be verified: \(o.detail ?? "\(criterion) not met"); check what the app shows",
                                       observation: compact(run), skill: skillUse)
                        r.verification = .unverified
                        return r
                    }
                    return finish(run, .failed, "the goal could not be verified: \(o.detail ?? "\(criterion) not met")", observation: compact(run), skill: skillUse)
                }
            }
            verified = (criterion.map { Self.provesOutcome($0, contract: contract) } ?? false) && screenUnchecked == nil
            if verified { run.lastActionVerified = true }
            if let detail = screenUnchecked {
                unresolved = ["\(Self.resultShownDescription) (the checks held show only a step on the way, and the screen could not be checked: \(detail))"]
            } else if !verified {
                unresolved = contract.descriptions.isEmpty ? ["no completion check proves the goal's outcome"] : contract.descriptions
            }
            break
        }

        // Learn (both planned skills and verified-only 4-gate `act` skill promotion).
        let clean: Bool = {
            // Nested unverified continuations (inside `if`/`ensure`/`call`/`on`) disqualify positive skill/replay credit (R10-02).
            guard !run.hasNestedUnverified else { return false }
            guard let first = run.performed.firstIndex(where: { $0.unverified }) else { return true }
            let before = run.performed[...first].map { PlanDSL.serialize(Step(id: 0, action: $0.step.action, target: $0.step.target, to: $0.step.to,
                                                                           text: $0.step.text, menu: $0.step.menu)) }
            return !run.performed[(first + 1)...].contains { p in
                before.contains(PlanDSL.serialize(Step(id: 0, action: p.step.action, target: p.step.target, to: p.step.to, text: p.step.text, menu: p.step.menu)))
            }
        }()
        if let learned = learnSkillIfVerified(program: program, run: run, app: app, contract: contract, criterion: finalCriterion,
                                              verified: verified, clean: clean, fixedProgram: fixedProgram, skill: skill, atlas: atlas,
                                              replayBindings: replayBindings, replayBindingConflicted: replayBindingConflicted,
                                              verifiedDoneWhen: lastResolvedDoneWhen, verifiedHandlers: lastResolvedHandlers) {
            skillUse = learned
        }
        // Never promote `exportedMacros` from a replayed `Skill` — only freshly expanded runs may promote (R5-04).
        if let atlas, verified, clean, skill == nil, !program.exportedMacros.isEmpty {
            let bundleId = app.bundleId ?? app.name
            // Restrict macro verification proof strictly to mutating steps verified in each macro's OWN originating
            // main-program pass (never `on` handlers, called procedures, or unrelated replan passes — R2-20, R4-03).
            let executedMacros = program.exportedMacros.filter { def in
                guard def.invoked, !def.expandedStepIds.isEmpty else { return false }
                let pass = def.pass ?? run.pass
                let passIds = run.verifiedMainStepIds[pass] ?? []
                let completedIds = run.completedMainStepIds[pass] ?? []
                let failedIds = run.failedMainStepIds[pass] ?? []
                // Exclude any macro whose invocation failed, hit a checkpoint, or did not complete every
                // expanded step cleanly on its originating pass (R7-04, R8-02).
                guard !def.expandedStepIds.contains(where: { failedIds.contains($0) }) else { return false }
                guard def.expandedStepIds.allSatisfy({ completedIds.contains($0) }) else { return false }
                return def.expandedStepIds.contains(where: { passIds.contains($0) })
            }
            let branch = ProcedureEligibility.branchSignature(run.branchDecisions)
            if !executedMacros.isEmpty {
                promoteExportedDefs(executedMacros, bundleId: bundleId, verified: verified, atlas: atlas,
                                    appVersion: app.version, toolkit: app.toolkit, branch: branch,
                                    invocationEffectObserved: true)
            }
        }

        target.app = run.app
        var shownTextAfter: String?
        if Self.asksForInformation(request.goal) {
            _ = await run.measure(\.waitMs, { await waits.quiet(run.app, quietMs: 250, minMs: 100, maxMs: min(2000, Double(max(0, run.remainingMs)))) })
            shownTextAfter = await shownText(run.app)
        }
        if !verified, fixedProgram != nil {
            let unobservable = run.records.filter { $0.outcome.hasPrefix("ok (not observable") }.count
            let held = unobservable == 0 ? "their checks held" : "their checks held, except \(unobservable) that could not be observed"
            var r = finish(run, .completed, "all \(run.records.count) step(s) ran and \(held); the program names no outcome that proves a result",
                           observation: shownTextAfter, skill: skillUse)
            r.verification = .unverified
            return r
        }
        if !verified {
            var r = finish(run, .needsHelp, "all \(run.records.count) step(s) ran, but the outcome is unverified: \(unresolved.joined(separator: "; ")); check what the app shows",
                           observation: shownTextAfter ?? compact(run), skill: skillUse)
            r.verification = .unverified
            r.unresolved = unresolved
            return r
        }
        if Self.asksForInformation(request.goal), contract.isEmpty, !Self.checksAnswer(lastResolvedDoneWhen, goal: request.goal) {
            var r = finish(run, .succeeded, "the steps ran and their checks held; the answer is what the app shows (read from the screen, not checked)",
                           observation: shownTextAfter, skill: skillUse)
            r.verification = .answerShown
            return r
        }
        var r = finish(run, .succeeded, "goal completed in \(run.records.count) step(s)", observation: shownTextAfter, skill: skillUse)
        r.verification = .verified
        return r
    }

    // MARK: Planning & Execution Loop

    func plan(_ run: Run, observation: String, failure: String?, previous: Program?, continuation: String? = nil) async -> Program? {
        guard let planner else { return nil }
        guard run.request.privacy.disclosure == .full else {
            run.progress?("planning disabled under structural disclosure")
            return nil
        }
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

    /// Appends an executed step (with resolved target/value and current output file stamps) to `run.timeline`.
    func recordTimelineStep(_ step: Step, started: Date, inPanel: Bool, run: Run) {
        let idx = run.timeline.count
        run.timeline.append((step, started, inPanel))
        if let label = run.lastResolvedLabel { run.timelineLabels[idx] = label }
        if let outputs = run.contract?.outputs, !outputs.isEmpty {
            var stamps: [String: FileStamp?] = [:]
            for path in outputs { stamps[path] = desktop.fileStamp(path) }
            run.outputStampsAfter[idx] = stamps
        }
    }

    /// Validates bare refs against the current app's caller-visible shown state after any `.app`/`.launch` switch (R3-07).
    func validatePostSwitchRefs(_ refs: [String], run: Run) -> String? {
        guard !refs.isEmpty else { return nil }
        guard let appShown = shown.last(run.app) else {
            run.target?.showWhole = true
            return "the step names \(refs[0]), but \(run.app.name) has not been looked at in this session"
        }
        if let unseen = refs.first(where: { !appShown.refs.contains($0) }) {
            run.target?.showWhole = true
            return "the step names \(unseen), which no observation of \(run.app.name) in this session has shown you"
        }
        return nil
    }

    /// Validates bare refs in `condition` against the current app's caller-visible shown state after any `.app`/`.launch`
    /// switch, and re-anchors those refs to the destination's shown snapshot/marks (clearing any anchor carried over from
    /// an earlier app before the switch — R3-07).
    enum PostSwitchCondition {
        case success(Condition)
        case failure(String)
    }

    func validateAndAnchorPostSwitch(_ condition: Condition, run: Run) -> PostSwitchCondition {
        guard run.hasSwitchedApp else { return .success(condition) }
        let refs = Self.bareRefs(Program(steps: [], doneWhen: condition))
        if run.explicit, run.request.refsNeedObservation {
            if let err = validatePostSwitchRefs(refs, run: run) { return .failure(err) }
        }
        guard !refs.isEmpty, let appShown = shown.last(run.app) else { return .success(condition) }
        func strip(_ t: Target) -> Target {
            var t = t
            if t.ref != nil, t.role == nil, t.label == nil, t.identifier == nil { t.anchor = nil }
            if let scope = t.scope {
                switch scope {
                case .inside(let inner): t.scope = .inside(strip(inner))
                case .spatial(let rel, let inner): t.scope = .spatial(rel, strip(inner))
                case .ordinal, .cell: break
                }
            }
            if !t.fallbacks.isEmpty { t.fallbacks = t.fallbacks.map(strip) }
            return t
        }
        let stripped = condition.mapTargets(strip)
        let reanchored = Self.anchored(Program(steps: [], doneWhen: stripped),
                                       in: appShown.snapshot,
                                       marks: appShown.marks).doneWhen ?? stripped
        return .success(reanchored)
    }

    /// Executes `program.steps` in sequence, propagating `following` into recursive handler, procedure and `if`-branch
    /// invocations so the input barrier knows accurately whether an accessibility action follows.
    /// `recordPerformed` is `false` for all recursive invocations so nested branch/handler steps are never flattened
    /// into top-level `run.performed` (R3-01), while `source` still preserves placeholder provenance (R2-28).
    /// `trackBranches` is `false` inside `on` handlers and nested branches so they do not alter the enclosing branch signature.
    func execute(_ program: Program, source: Program? = nil, run: Run, keyBase: Int = 0, following: Step? = nil,
                 inMainProgram: Bool = true, recordPerformed: Bool = true, trackBranches: Bool = true) async -> ExecOutcome {
        let keyBase = keyBase + run.pass * 100_000
        func note(_ index: Int, unverified: Bool) {
            var effectiveUnverified = unverified
            if inMainProgram && index < program.steps.count {
                let sid = program.steps[index].id
                let alreadyFailed = run.failedMainStepIds[run.pass]?.contains(sid) ?? false
                if unverified || alreadyFailed {
                    effectiveUnverified = true
                    run.failedMainStepIds[run.pass, default: []].insert(sid)
                    run.completedMainStepIds[run.pass]?.remove(sid)
                } else {
                    run.completedMainStepIds[run.pass, default: []].insert(sid)
                }
            } else if unverified {
                // Propagate nested unverified continuations (inside `if`, `ensure`, `call`, or `on` handlers)
                // to both the enclosing main-program step (macro promotion) and skill/replay eligibility (R9-01, R10-02).
                run.hasNestedUnverified = true
                if let enclosingId = run.currentMainStepId {
                    run.failedMainStepIds[run.pass, default: []].insert(enclosingId)
                    run.completedMainStepIds[run.pass]?.remove(enclosingId)
                }
            }
            guard recordPerformed, let source, index < source.steps.count else { return }
            let resolvedStep = program.steps[index]
            run.performed.append((source.steps[index], resolvedStep, keyBase + Self.stepKey(resolvedStep.id), effectiveUnverified))
        }
        if inMainProgram { run.currentMainStepId = nil }
        var index = 0
        var handled = Set<Int>()
        var handlerSnapshotIndex: Int?
        while index < program.steps.count {
            let step = program.steps[index]
            if inMainProgram { run.currentMainStepId = step.id }
            let nextInSequence = index + 1 < program.steps.count ? program.steps[index + 1] : following
            if let reason = Self.cancellationReason() { return .cancelled(step: step, reason: reason) }
            if run.remainingMs <= 0 { return .outOfTime(step: step) }
            if run.records.count >= run.request.maxSteps { return .outOfSteps(step: step) }

            // Predicted interruptions that are already on screen run first: window-level handlers AND pre-step
            // `on exists @AXSheet` / `@AXDialog` handlers checked against the current snapshot.
            for (hi, h) in program.handlers.enumerated() where !handled.contains(hi) && h.when.isDeterministic && Self.handlerApplies(h) {
                guard case .success(let whenCond) = validateAndAnchorPostSwitch(h.when, run: run) else { continue }
                let canPreCheck = !WaitHub.needsElements(whenCond) || Self.isSheetOrDialogHandler(whenCond)
                guard canPreCheck else { continue }
                let triggered: Bool
                if !WaitHub.needsElements(whenCond) {
                    triggered = await waits.evaluate(whenCond, app: run.app, allowSessionWrittenFiles: run.explicit)
                } else if let snap = run.snapshot, !run.stale {
                    triggered = WaitHub.evaluateElements(whenCond, snap)
                } else if let snap = try? await currentSnapshot(run) {
                    triggered = WaitHub.evaluateElements(whenCond, snap)
                } else {
                    triggered = false
                }
                if triggered {
                    handled.insert(hi)
                    if recordPerformed { run.recordExecutedHandler(hi, in: program.handlers, snapshotIndex: &handlerSnapshotIndex) }
                    let srcHandler: Program? = source.flatMap { hi < $0.handlers.count ? Program(steps: $0.handlers[hi].steps) : nil }
                    let sub = await execute(Program(steps: h.steps), source: srcHandler, run: run,
                                            keyBase: keyBase - run.pass * 100_000 + (hi + 1) * 1000, following: step,
                                            inMainProgram: false, recordPerformed: false, trackBranches: false)
                    if case .completed = sub { continue }
                    return sub
                }
            }

            run.progress?("step \(step.id)/\(program.steps.count): \(PlanDSL_describe(step))")
            run.nextStep = nextInSequence
            if step.action == .escalate { return .escalated(step: step, reason: step.text ?? "decision needed") }
            if step.action == .call {
                let sub = await callProcedure(step, run: run, following: nextInSequence)
                guard case .completed = sub else { return sub }
                note(index, unverified: false)
                index += 1
                continue
            }

            // Single-pass non-nested conditional step (`if <cond> : <step> [; <step> ...]`).
            if step.action == .conditional {
                guard let guardCond = step.guardCondition, let branch = step.branchSteps, !branch.isEmpty else {
                    return .failed(step: step, reason: "if step is missing its guard condition or branch steps")
                }
                if branch.contains(where: { $0.action == .conditional }) {
                    return .failed(step: step, reason: "nested if steps are not allowed")
                }
                guard guardCond.isDeterministic else {
                    return .failed(step: step, reason: "if guard must be a deterministic condition")
                }
                let anchoredGuard: Condition
                switch validateAndAnchorPostSwitch(guardCond, run: run) {
                case .success(let c): anchoredGuard = c
                case .failure(let refErr): return .failed(step: step, reason: refErr)
                }
                let tCond = DispatchTime.now()
                let verdict = await waits.evaluateVerdict(anchoredGuard, app: run.app, canvas: run.activeCanvas,
                                                          allowSessionWrittenFiles: run.explicit)
                let holds: Bool
                switch verdict {
                case .true:
                    holds = true
                case .false:
                    holds = false
                case .unknown(let why):
                    if trackBranches {
                        run.branchDecisions.append("\(step.id):unknown")
                        run.stepBranchOutcomes[keyBase + Self.stepKey(step.id)] = "unknown"
                    }
                    // Record an unreadable, unentered guard as `.notIssued` so it is never reported to the replanner
                    // as completed work (`tookEffect == false`), while keeping its diagnostic outcome (R7-03).
                    run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                  outcome: "unverified: guard \(guardCond) unreadable (\(why))",
                                                  mode: nil, resolvedVia: nil, ms: ms(tCond), effectState: .notIssued))
                    if let guardInfo = run.expectedBranchDecisions {
                        return .failed(step: step, reason: "the procedure \"\(guardInfo.label)\" could not read its guard condition (\(why))")
                    }
                    return .failed(step: step, reason: "if guard \(guardCond) could not be read reliably (\(why))")
                }
                let decision = "\(step.id):\(holds ? "run" : "skip")"
                if trackBranches, let guardInfo = run.expectedBranchDecisions,
                   let expected = guardInfo.decisions[step.id], expected != decision {
                    return .failed(step: step, reason: "the procedure \"\(guardInfo.label)\" diverged from its verified branch (\(expected) vs \(decision))")
                }
                if trackBranches {
                    run.branchDecisions.append(decision)
                    run.stepBranchOutcomes[keyBase + Self.stepKey(step.id)] = holds ? "run" : "skip"
                }
                let sourceStep: Step? = source.flatMap { index < $0.steps.count ? $0.steps[index] : nil }
                if holds {
                    let srcBranch: Program? = sourceStep?.branchSteps.map { Program(steps: $0) }
                    let recordsBefore = run.records.count
                    let sub = await execute(Program(steps: branch), source: srcBranch, run: run,
                                            keyBase: keyBase - run.pass * 100_000 + (step.id + 1) * 2000,
                                            following: nextInSequence, inMainProgram: false, recordPerformed: false,
                                            trackBranches: false)
                    guard case .completed = sub else { return sub }
                    if inMainProgram,
                       run.records[recordsBefore...].contains(where: { $0.resolvedEffectState.isObservableExecutionProof }) {
                        run.verifiedMainStepIds[run.pass, default: []].insert(step.id)
                    }
                    note(index, unverified: false)
                } else {
                    run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                  outcome: "skipped: guard \(guardCond) did not hold",
                                                  mode: nil, resolvedVia: nil, ms: ms(tCond), effectState: .notIssued))
                    run.progress?("step \(step.id): skipped, guard \(guardCond) did not hold")
                    // Preserve skipped conditional guards in learned programs with their `skip` decision (R5-03).
                    note(index, unverified: false)
                }
                index += 1
                continue
            }

            let sourceStep: Step? = source.flatMap { index < $0.steps.count ? $0.steps[index] : nil }
            // V2.2 declarative compound verbs (`ensure`, `fill`, `scan`, `adjust`).
            if [.ensure, .fill, .scan, .adjust].contains(step.action) {
                // Enforce post-switch bare-ref validation before any compound reads, skips, or mutations (P1-18, R2-19, R3-07).
                if run.explicit, run.request.refsNeedObservation, run.hasSwitchedApp {
                    let stepRefs = Self.bareRefs(Program(steps: [step]))
                    if let refErr = validatePostSwitchRefs(stepRefs, run: run) {
                        return .failed(step: step, reason: refErr)
                    }
                }
                // Drain any deferred expectation before running a compound verb (P1-15).
                let pendingCompoundCheck = run.deferredCheck
                run.deferredCheck = nil
                if let check = pendingCompoundCheck {
                    let o = await run.measureWait { await waits.wait(check, app: run.app, timeoutMs: min(2500, max(200, run.remainingMs))) }
                    if !o.satisfied {
                        return .failed(step: step, reason: "after committing the typed text, \(o.detail ?? "\(check) not met")")
                    }
                }
                let sub: ExecOutcome
                switch step.action {
                case .ensure:
                    sub = await executeEnsure(step, run: run, keyBase: keyBase, following: nextInSequence,
                                              sourceStep: sourceStep, inMainProgram: inMainProgram,
                                              trackBranches: trackBranches)
                case .fill:
                    sub = await executeFill(step, run: run, keyBase: keyBase, following: nextInSequence, sourceStep: sourceStep)
                case .scan:
                    sub = await executeScan(step, run: run)
                case .adjust:
                    sub = await executeAdjust(step, run: run, keyBase: keyBase, following: nextInSequence)
                default:
                    sub = .completed
                }
                guard case .completed = sub else { return sub }
                if step.expect != nil {
                    let resolvedStep: Step
                    do {
                        resolvedStep = try Self.applyingTainted(step, tainted: run.taintedVars, inPanel: run.lastStepInPanel,
                                                                sourceStep: sourceStep, inputs: run.activeParams)
                    } catch {
                        return .failed(step: step, reason: "\(error)")
                    }
                    if let rawExpect = resolvedStep.expect {
                        let expect: Condition
                        switch validateAndAnchorPostSwitch(rawExpect, run: run) {
                        case .success(let c): expect = c
                        case .failure(let refErr): return .failed(step: step, reason: refErr)
                        }
                        let o = await run.measureWait {
                            await waits.wait(expect, app: run.app, timeoutMs: min(step.timeoutMs ?? 3000, max(200, run.remainingMs)),
                                             allowSessionWrittenFiles: run.explicit)
                        }
                        run.stale = true
                        if !o.satisfied || o.unobserved {
                            return .failed(step: step, reason: o.detail ?? "\(expect) not met")
                        }
                    }
                }
                if inMainProgram, step.action != .scan,
                   let lastRec = run.records.last, lastRec.id == step.id, lastRec.resolvedEffectState.isObservableExecutionProof {
                    run.verifiedMainStepIds[run.pass, default: []].insert(step.id)
                }
                note(index, unverified: false)
                index += 1
                continue
            }

            // The executor opens a file from an open panel itself: a Return the plan sends to confirm that panel would
            // land in the opened document instead.
            if run.openedThroughPanel {
                run.openedThroughPanel = false
                if Self.confirmsPanel(step), let snap = await afterOpening(run), SystemDialogs.openPanelWindow(in: snap) == nil,
                   Resolver.blockingDialog(snap) == nil,
                   step.action == .key || step.target.map({ Resolver.candidates(for: $0, in: snap).isEmpty }) ?? true {
                    run.deferredCheck = nil
                    let t0 = DispatchTime.now()
                    var unmet: String?
                    if let rawE = step.expect {
                        let e: Condition
                        switch validateAndAnchorPostSwitch(rawE, run: run) {
                        case .success(let c): e = c
                        case .failure(let refErr): return .failed(step: step, reason: refErr)
                        }
                        let o = await run.measureWait {
                            await waits.wait(e, app: run.app, timeoutMs: min(step.timeoutMs ?? 3000, max(200, run.remainingMs)),
                                             allowSessionWrittenFiles: run.explicit)
                        }
                        run.stale = true
                        if !o.satisfied { unmet = o.detail ?? "\(e) not met" }
                    }
                    run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                  outcome: "skipped: the file was already opened from the panel" + (unmet.map { "; \($0)" } ?? ""),
                                                  mode: nil, resolvedVia: nil, ms: ms(t0), effectState: .notIssued))
                    run.progress?("step \(step.id): skipped, the file was already opened from the panel")
                    if let unmet { return .failed(step: step, reason: "the file was opened from the panel, but \(unmet)") }
                    if inMainProgram { run.completedMainStepIds[run.pass, default: []].insert(step.id) }
                    index += 1
                    continue
                }
            }
            // Formatting commands toggle (Bold applied to bold text removes it): one whose own style check already holds
            // is done, and running it again would undo it.
            if [.menu, .press, .click, .key].contains(step.action), let rawE = step.expect, Self.isStyleCheck(rawE) {
                let e: Condition
                switch validateAndAnchorPostSwitch(rawE, run: run) {
                case .success(let c): e = c
                case .failure(let refErr): return .failed(step: step, reason: refErr)
                }
                if await waits.evaluate(e, app: run.app) {
                    run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step), outcome: "skipped: already shows \(e)",
                                                  mode: nil, resolvedVia: nil, ms: 0, effectState: .notIssued))
                    run.progress?("step \(step.id): skipped, the text already shows \(e)")
                    note(index, unverified: false)
                    index += 1
                    continue
                }
            }
            let pendingCheck = run.deferredCheck
            run.deferredCheck = nil
            // Every attempt that took effect goes on the timeline along with its resolved target label and current
            // output file stamps so `changedAfterSave` never misflags the save step itself.
            func track(_ outcome: StepOutcome, started: Date) {
                let took: Bool
                switch outcome {
                case .success: took = true
                case .failure where run.records.last?.outcome.hasPrefix("unverified") == true: took = true
                default: took = false
                }
                guard took else { return }
                recordTimelineStep(step, started: started, inPanel: run.lastStepInPanel, run: run)
                if inMainProgram,
                   let lastRec = run.records.last, lastRec.id == step.id, lastRec.resolvedEffectState.isObservableExecutionProof {
                    run.verifiedMainStepIds[run.pass, default: []].insert(step.id)
                }
            }
            // Keep the input barrier when no next step exists if completion checks, continuation, or contract
            // obligations still read the app immediately afterwards (`observeAfter` drains queued input after `settle`).
            let hasFollowingBarrier = nextInSequence.map { Self.overtakesInput.contains($0.action) }
                ?? (program.doneWhen != nil || program.next != nil || !(run.contract?.isEmpty ?? true))

            let started = Date()
            var outcome = await perform(step, run: run, preference: run.request.delivery, key: keyBase + Self.stepKey(step.id),
                                        hasFollowingBarrier: hasFollowingBarrier, sourceStep: sourceStep)
            track(outcome, started: started)
            var committedUnchecked = false
            if case .success = outcome, let check = pendingCheck {
                let o = await run.measureWait { await waits.wait(check, app: run.app, timeoutMs: min(2500, max(200, run.remainingMs))) }
                if !o.satisfied {
                    outcome = .failure("after committing the typed text, \(o.detail ?? "\(check) not met")", retryForeground: false)
                    committedUnchecked = true
                }
            }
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
                    let retry = await perform(step, run: run, preference: .foreground, key: keyBase + Self.stepKey(step.id),
                                              hasFollowingBarrier: hasFollowingBarrier, sourceStep: sourceStep)
                    track(retry, started: retried)
                    if case .success = retry {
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
                let applied = committedUnchecked || run.records.last?.outcome.hasPrefix("unverified") == true
                var recovered = false
                for (hi, h) in program.handlers.enumerated() where !handled.contains(hi) && Self.handlerApplies(h) {
                    guard case .success(let whenCond) = validateAndAnchorPostSwitch(h.when, run: run) else { continue }
                    if whenCond.isDeterministic, await waits.evaluate(whenCond, app: run.app, allowSessionWrittenFiles: run.explicit) {
                        handled.insert(hi)
                        if recordPerformed { run.recordExecutedHandler(hi, in: program.handlers, snapshotIndex: &handlerSnapshotIndex) }
                        let srcHandler: Program? = source.flatMap { hi < $0.handlers.count ? Program(steps: $0.handlers[hi].steps) : nil }
                        let sub = await execute(Program(steps: h.steps), source: srcHandler, run: run,
                                                keyBase: keyBase - run.pass * 100_000 + (hi + 1) * 1000, following: step,
                                                inMainProgram: false, recordPerformed: false, trackBranches: false)
                        guard case .completed = sub else { return sub }
                        recovered = true
                        break
                    }
                }
                if recovered, applied {
                    var met = false
                    if let check = step.expect ?? pendingCheck {
                        met = await run.measureWait {
                            await waits.wait(check, app: run.app, timeoutMs: min(2500, max(200, run.remainingMs)),
                                             allowSessionWrittenFiles: run.explicit)
                        }.satisfied
                        run.stale = true
                    }
                    if met {
                        note(index, unverified: false)
                        index += 1
                        continue
                    }
                    note(index, unverified: true)
                    return .checkpoint(step: step, reason: reason)
                }
                if recovered { continue }
                if committedUnchecked {
                    note(index, unverified: true)
                    return .checkpoint(step: step, reason: reason)
                }
                if Self.guessedLabel(step, reason: reason), await screenChangedSincePlanning(run) {
                    return .checkpoint(step: step, reason: reason)
                }
                if run.records.last?.outcome.hasPrefix("unverified") == true {
                    note(index, unverified: true)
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

    func screenChangedSincePlanning(_ run: Run) async -> Bool {
        guard let planned = run.planningSnapshot, let now = try? await freshSnapshot(run) else { return false }
        return Self.digest(now) != Self.digest(planned)
    }

    /// Whether the step after `index` can be checked against the live UI before it acts: a menu command (validated when
    /// pressed), or a target found by its role, label or identifier. Keys and untargeted typing land wherever focus is.
    func nextStepIsGrounded(_ program: Program, after index: Int, run: Run) async -> Bool {
        guard index + 1 < program.steps.count else { return program.doneWhen != nil || run.request.successCriterion != nil }
        let next = program.steps[index + 1]
        if next.action == .menu { return true }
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
        if let ref = t.ref, t.role == nil, t.label == nil, t.identifier == nil, t.scope == nil {
            if let window = try? Resolver.window(t, in: snap, planning: run.planningSnapshot) { return window.frame != nil }
            guard let planning = run.planningSnapshot, planning.element(ref) != nil, let anchor = Resolver.anchor(ref, in: planning) else { return false }
            return Resolver.locate(anchor, ref: ref, in: snap) != nil
        }
        return Resolver.candidates(for: t, in: snap).first != nil
    }
}

/// One-line description of a step (shared by results and replanning prompts).
public func PlanDSL_describe(_ s: Step) -> String {
    var parts = [s.action.rawValue]
    switch s.action {
    case .menu:
        let primary = "\"" + (s.menu ?? []).joined(separator: " › ") + "\""
        if let fbs = s.menuFallbacks, !fbs.isEmpty {
            parts.append(([primary] + fbs.map { "\"" + $0.joined(separator: " › ") + "\"" }).joined(separator: " | "))
        } else {
            parts.append(primary)
        }
    case .key: parts.append(s.text ?? "")
    case .type, .set, .select:
        if let t = s.target { parts.append(t.description) }
        let text = s.text ?? ""
        parts.append(text.count > 200 ? "\"\(text.prefix(200))…\" (\(text.count) characters)" : "\"\(text)\"")
    case .wait: parts.append("\(Int(s.amount.map { $0.isFinite ? min(600_000, max(0, $0)) : 0 } ?? 0)) ms")
    case .draw, .paste, .keydown, .keyup: return PlanDSL.brief(s)
    case _ where !(s.modifiers ?? []).isEmpty || s.amountX != nil: return PlanDSL.brief(s)
    case .launch, .escalate, .call, .app, .openFile: parts.append("\"\(s.text ?? "")\"")
    case .scrollTo:
        if let t = s.target { parts.append(t.description) }
        if let c = s.to { parts.append("in \(c.description)") }
    case .read:
        if let t = s.target { parts.append(t.description) }
        if let v = s.text { parts.append("-> {\(v.trimmingCharacters(in: CharacterSet(charactersIn: "{}")))}") }
    case .conditional:
        if let cond = s.guardCondition { parts.append(cond.description + ":") }
        if let branch = s.branchSteps { parts.append(branch.map(PlanDSL_describe).joined(separator: "; ")) }
    case .ensure, .fill, .scan, .adjust:
        return PlanDSL.brief(s)
    default:
        if let t = s.target { parts.append(t.description) }
        if let t = s.to { parts.append("→ \(t.description)") }
    }
    return parts.joined(separator: " ")
}
