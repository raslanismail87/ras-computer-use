import ArgumentParser
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

enum EngineFactory {
    /// What callers of this process were shown: kept across engines (see `TaskEngine.init`).
    static let shown = TaskEngine.ShownStates()
    /// Persistent privacy-safe per-app structural atlas (verified `export def` macros & dialog-envelope skills).
    static let atlas = AppAtlas(directory: AppAtlas.defaultDirectory)

    /// Looks up persisted `AppAtlas` macros for the target app (plus any `app`/`launch` targets named in `programText`)
    /// when `programText` may invoke an external `use <macro>` (or when loading a `program_file`).
    static func atlasMacros(forApp appQuery: String?, programText: String?, fromFile: Bool = false) async -> [AtlasMacro] {
        let shouldLookup = fromFile || programText.map(GoalArguments.mayReferenceExternalMacro) == true
        guard shouldLookup else { return [] }
        let safety = SafetyGate()
        var macros: [AtlasMacro] = []
        var seen: Set<String> = []
        var triedQueries: Set<String> = []
        func collect(from query: String?) async {
            let queryKey = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            guard triedQueries.insert(queryKey).inserted else { return }
            guard let target = try? await desktop.resolveApp(query),
                  AppAccess.refusal(target, safety: safety) == nil else { return }
            let bundleKey = target.bundleId ?? target.name
            for var macro in atlas.macros(for: bundleKey) {
                if macro.bundleId == nil || macro.bundleId?.isEmpty == true { macro.bundleId = bundleKey }
                let scopedKey = "\(bundleKey.lowercased())::\(macro.name.lowercased())"
                if seen.insert(scopedKey).inserted {
                    macros.append(macro)
                }
            }
        }
        await collect(from: appQuery)
        if let programText {
            for targetApp in GoalArguments.referencedApps(in: programText) {
                await collect(from: targetApp)
            }
        }
        return macros
    }

    static func make() -> TaskEngine {
        let ceiling = Models.currentCeiling
        let client = ceiling.allowsRemoteInference ? Models.warmClient() : Models.clientOrNil()
        let allowFull = ceiling.disclosure == .full
        let judge = allowFull ? JudgeFactory.makeConfiguredJudge(remoteClient: client) : nil
        let healer = JudgeFactory.makeHealer()
        let session = client?.sessionId ?? "rcu"
        return TaskEngine(desktop: desktop, planner: allowFull ? client.map { ModelPlanner(client: $0) } : nil,
                          grounder: judge.map { MarkGrounder(desktop: desktop, judge: $0, sessionId: session) },
                          checker: judge.map { DecisionScreenChecker(desktop: desktop, judge: $0, sessionId: session) },
                          memory: SkillMemory(directory: SkillMemory.defaultDirectory), sessionId: session, shown: shown,
                          healer: healer, atlas: atlas)
    }
}

func parseAllow(_ s: String?) throws -> Set<RiskClass> {
    guard let s, !s.isEmpty else { return [] }
    return try Set(s.split(separator: ",").map { part in
        guard let r = RiskClass(rawValue: part.trimmingCharacters(in: .whitespaces)) else {
            throw ValidationError("unknown risk class '\(part)'; use \(RiskClass.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return r
    })
}

/// The options `do` and `act` share.
struct RunOptions: ParsableArguments {
    @Option(help: "App name, bundle id or pid (default: frontmost).") var app: String?
    @Option(help: "Allowed risk classes, comma separated (delete, overwrite, send, purchase, discard, quit, system, settings).") var allow: String?
    @Flag(help: "Send pointer and key input as real input from the start: the app comes to the front and the real pointer and keyboard are used. Accessibility actions are still used where they apply.") var foreground = false
    @Option(help: "Time the run may take, in milliseconds.") var budgetMs = GoalArguments.defaultBudgetMs
    @Option(help: "Most steps the run may execute (default: 40 for do, 200 for act).") var maxSteps: Int?
    @Option(name: .customLong("input"), help: "A named value used as {name}: name=value, or name=@/path/to/file (repeatable).") var inputs: [String] = []
    @Flag var json = false

    func validate() throws {
        guard (1000...GoalArguments.maxBudgetMs).contains(budgetMs) else { throw ValidationError("--budget-ms must be between 1000 and \(GoalArguments.maxBudgetMs)") }
        if let maxSteps, !(1...GoalArguments.maxSteps).contains(maxSteps) { throw ValidationError("--max-steps must be between 1 and \(GoalArguments.maxSteps)") }
    }

    var delivery: DeliveryPreference { foreground ? .foreground : .backgroundFirst }

    func inputValues() throws -> [String: String] {
        do { return try GoalArguments.inputs(commandLine: inputs, read: Models.readFile) } catch { throw ValidationError("\(error)") }
    }

    /// Prints the result; exits with 2 unless the run succeeded or ran a caller's program to its end.
    func finish(_ result: GoalResult) throws {
        if json { printJSON(result) } else { print(GoalPresentation.text(result)) }
        if result.status != .succeeded && result.status != .completed { throw ExitCode(2) }
    }
}

let printProgress: @Sendable (String) -> Void = { diagnosticLine("· \($0)") }

struct Do: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "do", abstract: "Execute a whole goal in an app (planning, acting and verifying internally).")
    @Argument(help: "The goal, e.g. \"Create a new document and type Hello\".") var goal: String
    @Option(help: "Natural-language success criterion, checked visually when needed.") var criterion: String?
    @OptionGroup var options: RunOptions

    func run() async throws {
        let ceiling = Models.currentCeiling
        if ceiling.disclosure == .structural {
            throw ValidationError("do planning is disabled under structural disclosure policy")
        }
        var request = GoalRequest(app: options.app, goal: goal, successCriterion: criterion, timeBudgetMs: options.budgetMs,
                                  maxSteps: options.maxSteps ?? GoalArguments.defaultDoSteps, allow: try parseAllow(options.allow),
                                  delivery: options.delivery, inputs: try options.inputValues())
        request.privacy = ceiling
        let finalRequest = request
        let engine = EngineFactory.make()
        try options.finish(try await Lifecycle.operation { await engine.run(finalRequest, progress: printProgress) })
    }
}

struct Act: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run a program written in the plan language (no planning).")
    @Option(help: "Program text (plan language); use \\n between lines.") var program: String?
    @Option(help: "Read the program from a file.") var file: String?
    @Option(help: "What to print of the app after the run: none, changes or full (one command has no earlier observation to compare with, so changes prints all of it).") var observe = AfterObservation.none.rawValue
    @OptionGroup var options: RunOptions

    func run() async throws {
        // A one-line --program may separate steps with a literal "\n"; with real line breaks, "\n" is a text escape.
        let inline = program.map { $0.contains("\n") ? $0 : $0.replacingOccurrences(of: "\\n", with: "\n") }
        let text: String
        if let file {
            do { text = try Models.readFile(file) } catch { throw ValidationError("\(error)") }
        } else {
            text = inline ?? ""
        }
        let atlasMacros = await EngineFactory.atlasMacros(forApp: options.app, programText: text)
        let targetBundleId = atlasMacros.isEmpty ? nil : (try? await desktop.resolveApp(options.app))?.bundleId
        var call: GoalArguments.Act
        do {
            call = try GoalArguments.act(program: text, app: options.app, timeBudgetMs: options.budgetMs,
                                         maxSteps: options.maxSteps ?? GoalArguments.defaultActSteps, allow: try parseAllow(options.allow),
                                         delivery: options.delivery, inputs: try options.inputValues(),
                                         after: try GoalArguments.after(["observe": .string(observe)]),
                                         atlasMacros: atlasMacros, targetBundleId: targetBundleId)
        } catch let problem as GoalArguments.Problem {
            throw ValidationError(problem.description)
        }
        call.request.privacy = Models.currentCeiling
        let finalCall = call
        let engine = EngineFactory.make()
        try options.finish(try await Lifecycle.operation { await engine.run(program: finalCall.program, request: finalCall.request, progress: printProgress) })
    }
}

struct Steer: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "steer",
        abstract: "Run an opt-in closed-loop visual micro-steering session (requires RCU_PILOT_MODE=explicit)."
    )

    @Argument(help: "Short micro-steering goal, e.g. \"Place the cursor on the target and click\".") var goal: String
    @Option(help: "App name, bundle id, or pid.") var app: String
    @Option(help: "Maximum steering turns (1..32, default 8).") var maxTurns = 8
    @Option(help: "Total budget in milliseconds (2000..180000, default 30000).") var budgetMs = 30_000
    @Flag(help: "Use foreground real pointer and keyboard input.") var foreground = false
    @Option(help: "Bind a canvas rectangle in normalized window coordinates x,y,w,h.") var canvasRect: String?
    @Flag(help: "Disable visual checks and auto-undo. Completion will be unverified.") var noCritic = false
    @Flag var json = false

    func validate() throws {
        if let canvasRect, ToolCatalog.parseNormalizedRegion(canvasRect)?.isEmpty != false {
            throw ValidationError("--canvas-rect must be normalized x,y,w,h with positive size inside the window")
        }
        guard (1...32).contains(maxTurns) else { throw ValidationError("--max-turns must be between 1 and 32") }
        guard (2_000...180_000).contains(budgetMs) else { throw ValidationError("--budget-ms must be between 2000 and 180000") }
    }

    private struct JSONReport: Encodable {
        struct Turn: Encodable {
            var turn: Int
            var obsSeq: UInt64
            var status: String
            var dsl: String?
            var critic: String?
            var undone: Bool
        }
        var reason: String
        var verified: Bool
        var summary: String
        var undoCount: Int
        var turns: [Turn]
    }

    private static let systemInstruction = """
    You are a precision macOS visual micro-steering pilot.
    Emit concise 1-4 step PlanDSL chunks using relative cursor or canvas steps:
      hover cursor+(dx,dy) 0
      click cursor
      frame canvas = w1@(x,y,w,h)  (use the observed window ref and normalized rectangle if unbound)
      draw canvas "M x y L x y" pressure=taper hand=natural
      key cmd+z  (alone, only after a single certain draw in this window)
    Use at most 240 pt per cursor move and 24 waypoints per stroke. Use the reported canvas units.
    Inspect the attached frame (full window on turn 1, fovea crop near the cursor or requested crop afterward).
    When the goal is achieved, stop and finish with a short summary.
    """

    private static func captureObservation(
        engine: TaskEngine, canvasRect: ScreenRect?, target: AppRef, goal: String, obsSeq: UInt64, intentRev: UInt64,
        feedback: String?, crop: ScreenRect?, allowImages: Bool,
        ceiling: PrivacyPolicy, attention: AttentionPolicy, deadlineNs: UInt64
    ) async throws -> ObservationBundle {
        guard deadlineNs > DispatchTime.now().uptimeNanoseconds else { throw CancellationError() }
        let cursor = await desktop.cursorPosition()
        let options = SnapshotOptions(allWindows: false, maxElements: 0, maxDepth: 0)
        let snapshot = try await desktop.snapshot(target, options: options)
        guard let window = snapshot.windows.first(where: \.isFocused) ?? snapshot.windows.first,
              let wid = window.windowId, wid != 0 else {
            throw DesktopError.failed("no focused window for steering")
        }
        var canvas = engine.lastCanvas(target)
        if let previous = canvas, previous.windowId != wid {
            engine.setCanvas(nil, for: target)
            canvas = nil
        }
        if let canvasRect {
            canvas = try await desktop.detectCanvasFrame(windowId: wid, axFrames: [], explicitRect: canvasRect)
            guard canvas?.windowId == wid else { throw DesktopError.failed("could not bind --canvas-rect") }
        }
        var attachments: [ImageAttachment] = []
        var note = "app=\(target.name) windowRef=\(window.ref)"
        if let canvas {
            note += " canvas=\(canvas.normalizedRect) units=\(canvas.unitsWidth)x\(canvas.unitsHeight)"
        } else {
            note += " canvas=unbound"
        }
        if let cursor {
            note += String(format: " cursor=(%.1f,%.1f)", cursor.x, cursor.y)
        }
        if allowImages {
            if let crop {
                let cap = try await desktop.captureRegionZoom(app: target, windowId: wid, normalizedRect: crop, zoom: 2, maxSide: 768)
                let jpeg = try desktop.encodeJPEG(cap.image, maxSide: 768, quality: 0.8)
                attachments.append(ImageAttachment(kind: .crop, data: jpeg, windowId: wid, normalizedRect: cap.normalizedRect, width: cap.image.width, height: cap.image.height))
                note += String(format: " window=(%.0f,%.0f,%.0f,%.0f) crop", cap.windowFrame.x, cap.windowFrame.y, cap.windowFrame.width, cap.windowFrame.height)
            } else if obsSeq > 1, let cursor,
                      let winImg = try? await desktop.capture(.window(target, windowId: wid)) {
                let wf = winImg.frame
                if wf.width > 1, wf.height > 1,
                   cursor.x >= wf.x, cursor.x <= wf.x + wf.width,
                   cursor.y >= wf.y, cursor.y <= wf.y + wf.height,
                   let norm = SharedPictureCapture.foveaNormalizedRect(
                       actionBounds: ScreenRect(x: cursor.x - 160, y: cursor.y - 160, width: 320, height: 320), in: wf
                   ),
                   let cap = try? await desktop.captureRegionZoom(app: target, windowId: wid, normalizedRect: norm, zoom: 1, maxSide: 640) {
                    let jpeg = try desktop.encodeJPEG(cap.image, maxSide: 640, quality: 0.78)
                    attachments.append(ImageAttachment(kind: .crop, data: jpeg, windowId: wid, normalizedRect: cap.normalizedRect, width: cap.image.width, height: cap.image.height))
                    note += String(format: " window=(%.0f,%.0f,%.0f,%.0f) fovea", wf.x, wf.y, wf.width, wf.height)
                } else {
                    let jpeg = try desktop.encodeJPEG(winImg, maxSide: 768, quality: 0.75)
                    attachments.append(ImageAttachment(kind: .keyframe, data: jpeg, windowId: wid, width: winImg.width, height: winImg.height))
                    note += String(format: " window=(%.0f,%.0f,%.0f,%.0f)", wf.x, wf.y, wf.width, wf.height)
                }
            } else {
                let winImg = try await desktop.capture(.window(target, windowId: wid))
                let jpeg = try desktop.encodeJPEG(winImg, maxSide: 1024, quality: 0.78)
                attachments.append(ImageAttachment(kind: .keyframe, data: jpeg, windowId: wid, width: winImg.width, height: winImg.height))
                note += String(format: " window=(%.0f,%.0f,%.0f,%.0f) keyframe", winImg.frame.x, winImg.frame.y, winImg.frame.width, winImg.frame.height)
            }
        }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        guard deadlineNs > nowNs else { throw CancellationError() }
        let remainingMs = Int((deadlineNs - nowNs) / 1_000_000)
        engine.noteShown(snapshot, refs: [window.ref], options: options, canvas: canvas)
        return ObservationBundle(
            obsSeq: obsSeq, baselineGen: obsSeq, intentRevision: intentRev,
            app: target, goal: goal, semanticDiff: note,
            images: attachments, privacy: ceiling, attention: attention,
            remainingMs: remainingMs, lastFeedback: feedback
        )
    }

    func run() async throws {
        guard PilotFactory.routingMode() != .off else {
            throw ValidationError("rcu steer requires RCU_PILOT_MODE=explicit (default is off)")
        }
        let ceiling = Models.currentCeiling
        guard ceiling.disclosure == .full else {
            throw ValidationError("rcu steer is disabled under structural disclosure policy")
        }
        let adapter: any VisualPilotAdapter
        do {
            adapter = try PilotFactory.makeAdapter(privacy: ceiling)
        } catch {
            throw ValidationError("\(error)")
        }
        let target = try await desktop.resolveApp(app)
        if AppAccess.refusal(target, safety: SafetyGate()) != nil {
            throw ValidationError("\(target.name) is on the deny list; drive it through the host's own tools")
        }
        let delivery: DeliveryPreference = foreground ? .foreground : .backgroundFirst
        let attention: AttentionPolicy = foreground ? .foreground : .backgroundFirst
        let allowImages = !DecisionScreenChecker.remoteImagesDisabled
        let engine = EngineFactory.make()
        let judge = noCritic ? nil : ActionCritic.configuredJudge(
            privacy: ceiling, noRemoteImages: !allowImages, remoteClient: Models.clientOrNil()
        )
        let rect = canvasRect.flatMap(ToolCatalog.parseNormalizedRegion)
        let runner = MicroSteerRunner(maxTurns: maxTurns, privacy: ceiling, attention: attention)
        let goalText = goal
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(budgetMs) * 1_000_000

        let remainingMs: @Sendable () -> Int = {
            let now = DispatchTime.now().uptimeNanoseconds
            return now < deadlineNs ? Int((deadlineNs - now) / 1_000_000) : 0
        }
        let observeFn: @Sendable (UInt64, UInt64, String?, ScreenRect?) async throws -> ObservationBundle = { obsSeq, intentRev, feedback, crop in
            try await Self.captureObservation(
                engine: engine, canvasRect: rect, target: target, goal: goalText, obsSeq: obsSeq, intentRev: intentRev,
                feedback: feedback, crop: crop, allowImages: allowImages,
                ceiling: ceiling, attention: attention, deadlineNs: deadlineNs
            )
        }
        let observedWindow: @Sendable () async throws -> WindowInfo = {
            try OperationContext.checkLive()
            guard remainingMs() > 0 else { throw CancellationError() }
            guard let shown = engine.lastShown(target),
                  let window = shown.windows.first(where: \.isFocused) ?? shown.windows.first,
                  let id = window.windowId, await focusedWindowId(target) == id else {
                throw DesktopError.destinationChanged("the observed window changed")
            }
            return window
        }
        let executeFn: @Sendable (Program, Bool) async throws -> MicroSteerRunner.ExecutionResult = { program, allowAutoUndo in
            let window = try await observedWindow()
            let canvas = engine.lastCanvas(target)
            try MicroSteerPlan.validateObservation(program, window: window, canvas: canvas)
            if let canvas, program.steps.contains(where: { $0.target?.canvasTarget != nil }),
               !(await desktop.verifyCanvasBorder(windowId: canvas.windowId, frame: canvas)) {
                engine.setCanvas(nil, for: target)
                throw DesktopError.destinationChanged("canvas changed; bind it again before drawing")
            }
            var request = GoalRequest(
                app: String(target.pid), goal: goalText, timeBudgetMs: remainingMs(), maxSteps: runner.bounds.maxVerbsPerTurn,
                delivery: delivery, explicit: false, refsNeedObservation: true, attention: attention, privacy: ceiling
            )
            let capture = judge != nil && allowAutoUndo ? try await ActCapture(
                desktop: desktop, request: request, safety: engine.safety, allowanceMs: remainingMs()
            ) : nil
            if let baseline = capture?.baseline, baseline.windowId != window.windowId {
                throw DesktopError.destinationChanged("critic baseline belongs to another window")
            }
            request.timeBudgetMs = min(runner.chunkBounds.maxElapsedMs, remainingMs())
            guard request.timeBudgetMs > 0 else { throw CancellationError() }
            try OperationContext.checkLive()
            let deferRestore = capture != nil && judge != nil && allowAutoUndo && delivery == .foreground && request.restoreFocus
            let previousFront = deferRestore ? await desktop.frontmostApp() : nil
            if deferRestore { request.restoreFocus = false }
            let result = await engine.run(program: program, request: request, progress: printProgress)
            var exec = MicroSteerRunner.ExecutionResult(
                succeeded: result.status == .completed || result.status == .succeeded,
                safetyBlocked: result.status == .needsConfirmation, summary: result.summary,
                executedDrawStrokeCount: result.executedDrawStrokeCount,
                executedOtherMutatingCount: result.executedOtherMutatingCount,
                lastDrawWindowId: result.lastDrawWindowId, hasUncertainReceipt: result.hasUncertainReceipt
            )
            if let judge, allowAutoUndo {
                let roi = SharedPictureCapture.criticROI(
                    result: result, picture: .init(), windowFrame: capture?.baseline?.windowFrame
                )
                let evaluation = await ActionCritic.evaluateAfterAct(
                    intent: goalText, result: result, capture: roi.flatMap { capture?.criticCapture(roi: $0) },
                    appName: request.app, delivery: delivery, privacy: ceiling, noRemoteImages: !allowImages,
                    judge: judge, desktop: desktop, safety: engine.safety, sessionId: "rcu.steer", remainingMs: remainingMs
                )
                if evaluation.attemptedUndo { engine.invalidateShown(pid: target.pid) }
                exec.criticNote = evaluation.note
                exec.attemptedUndo = evaluation.attemptedUndo
                exec.verifiedUndo = evaluation.verifiedUndo
            }
            if deferRestore, let prev = previousFront,
               OperationContext.current?.signal.isRevoked != true, !Task.isCancelled,
               let now = await desktop.frontmostApp(), prev.pid != now.pid, now.pid == target.pid {
                await AttentionGate.$current.withValue(AttentionGate(policy: .foreground)) {
                    try? await desktop.activate(prev)
                }
            }
            return exec
        }
        let verifyDone: (@Sendable (String, [MicroSteerRunner.TurnRecord]) async throws -> (verified: Bool, reason: String))? = judge.map { judge in
            { @Sendable _, _ in
                let window = try await observedWindow()
                guard GoalContract.derive(goal: goalText, criterion: nil).descriptions.isEmpty else {
                    return (false, "the goal has obligations a screenshot alone cannot verify")
                }
                return try await Deadline.raceThrowing(nanoseconds: Deadline.clampedNanoseconds(ms: remainingMs()),
                                                       timeoutError: CancellationError()) {
                    let jpeg = try await SharedPictureCapture.windowJPEG(desktop: desktop, app: target, windowId: window.windowId)
                    let verdict = try await judge.decide(
                        state: [.text("Goal: \(goalText)"), .jpeg(jpeg)],
                        questions: [.yesNo("done", "Does this fresh window image clearly demonstrate the complete goal? Answer no if the result is not visible.")],
                        sessionId: "rcu.steer.done"
                    )
                    guard case .yesNo(let p) = verdict.answers["done"], (ReactionPolicy.acceptAbove...1).contains(p) else {
                        return (false, "the judge could not confirm the goal on screen")
                    }
                    return (true, "goal visible")
                }
            }
        }

        let outcome: MicroSteerRunner.Outcome = try await Lifecycle.operation {
            let session = try await adapter.openSession(
                goal: goalText, systemInstruction: Self.systemInstruction,
                privacy: ceiling, attention: attention
            )
            let result = await runner.run(
                goal: goalText, app: target, session: session,
                observe: observeFn, execute: executeFn, verifyDone: verifyDone
            )
            await session.close()
            return result
        }

        if json {
            let report = JSONReport(
                reason: outcome.reason.rawValue,
                verified: outcome.verified,
                summary: outcome.summary,
                undoCount: outcome.undoCount,
                turns: outcome.turns.map {
                    JSONReport.Turn(turn: $0.turn, obsSeq: $0.obsSeq, status: $0.status,
                                    dsl: $0.dsl, critic: $0.criticSummary, undone: $0.undone)
                }
            )
            printJSON(report)
        } else {
            for t in outcome.turns {
                let extra = t.criticSummary.map { " | \($0)" } ?? ""
                print("turn \(t.turn) [\(t.status)]\(t.undone ? " (undone)" : "")\(extra)")
            }
            print("steer \(outcome.reason.rawValue): \(outcome.summary) (\(outcome.turns.count) turn(s), \(outcome.undoCount) undo(s))")
        }
        if outcome.reason != .done || !outcome.verified { throw ExitCode(2) }
    }
}

struct Skills: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List, show or forget learned skills.", subcommands: [SkillsList.self, SkillsShow.self, SkillsForget.self], defaultSubcommand: SkillsList.self)
}

struct SkillsList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list")
    @Option var app: String?

    func run() async throws {
        let skills = SkillMemory(directory: SkillMemory.defaultDirectory).list(app: app)
        if skills.isEmpty { print("no skills yet (\(SkillMemory.defaultDirectory))"); return }
        for s in skills.sorted(by: { $0.lastUsed > $1.lastUsed }) {
            print("\(s.id.prefix(8))  \(s.app)  \"\(s.template)\"  steps \(s.program.steps.count)  used \(s.uses)× (\(s.successes) ok)\(s.demoted ? "  demoted" : "")")
        }
    }
}

struct SkillsShow: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show")
    @Argument var id: String

    func run() async throws {
        guard let s = SkillMemory(directory: SkillMemory.defaultDirectory).list().first(where: { $0.id.hasPrefix(id) || $0.template == id }) else {
            throw ValidationError("no skill \(id)")
        }
        print("template: \(s.template)\napp: \(s.app) \(s.appVersion ?? "") language \(s.language ?? "-")\n" + PlanDSL.serialize(s.program))
    }
}

struct SkillsForget: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "forget")
    @Argument var idOrTemplate: String

    func run() async throws {
        let mem = SkillMemory(directory: SkillMemory.defaultDirectory)
        let full = mem.list().first { $0.id.hasPrefix(idOrTemplate) }?.id ?? idOrTemplate
        print("forgot \(mem.forget(full)) skill(s)")
    }
}
