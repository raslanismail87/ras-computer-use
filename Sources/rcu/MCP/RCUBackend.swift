import ArgumentParser
import Darwin
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

final class RCUBackend: ToolBackend, @unchecked Sendable {
    private let engines = CompletableCache<TaskEngine>()
    /// The tools that drive the UI hold the desktop one at a time (shared with CLI via `CrossProcessDesktopLock`);
    /// a cancelled call never starts and a finished one cannot act.
    private let ui = Lifecycle.desktopLease

    /// Runs UI-driving work as the one operation that holds the desktop. The operation is registered, so a shutdown
    /// revokes it; the call's time budget counts from the moment it has the desktop.
    private func exclusive<T: Sendable>(_ context: ToolCallContext, attentionGate: AttentionGate? = nil,
                                        foreground: Bool = false, _ work: @Sendable () async throws -> T) async throws -> T {
        if await ui.currentHolder != nil { context.progress("waiting for another call to finish with the desktop") }
        let operation = OperationContext(attention: attentionGate ?? AttentionGate(policy: Models.currentAttentionCeiling))
        return try await OperationRegistry.shared.track(operation) {
            try await ui.run(operation) {
                context.markStarted()
                return try await Lifecycle.interrupts.withOperation(
                    operation, state: foreground ? .foregroundHID : .background, work: work
                )
            }
        }
    }

    /// Created on first use so the server answers the handshake immediately, and once more on the first call after a
    /// model key became available to an engine made without one.
    var engine: TaskEngine {
        engines.value(
            isComplete: { $0.planner != nil || ($0.checker != nil && Models.clientOrNil() == nil) },
            canComplete: { (Models.clientOrNil() != nil || Secrets.resolveGemini().key != nil) && Models.currentCeiling.disclosure == .full },
            make: {
            let ceiling = Models.currentCeiling
            let client = ceiling.allowsRemoteInference ? Models.warmClient() : Models.clientOrNil()
            let allowFull = ceiling.disclosure == .full
            let judge = allowFull ? JudgeFactory.makeConfiguredJudge(remoteClient: client) : nil
            let healer = JudgeFactory.makeHealer()
            let session = client?.sessionId ?? "rcu"
            return TaskEngine(desktop: desktop, planner: allowFull ? client.map { ModelPlanner(client: $0) } : nil,
                              grounder: judge.map { MarkGrounder(desktop: desktop, judge: $0, sessionId: session) },
                              checker: judge.map { DecisionScreenChecker(desktop: desktop, judge: $0, sessionId: session) },
                              memory: SkillMemory(directory: SkillMemory.defaultDirectory),
                              renderer: .compact(), sessionId: session, shown: EngineFactory.shown,
                              healer: healer, atlas: EngineFactory.atlas)
        })
    }

    /// Does ahead of the first call what that call would otherwise wait for: the keys are resolved (through Secrets;
    /// warnings go to stderr), the model client exists with its connection opening, and the system services the
    /// first observation uses are loaded.
    func warmUp() async {
        let start = DispatchTime.now()
        _ = engine
        _ = Permissions.report()
        _ = await desktop.frontmostApp()
        await desktop.prepare()
        await JudgeFactory.prewarmIfAvailable()
        serverLog(String(format: "warm in %.0f ms", ms(since: start)))
        // Only a launch by a localized name needs the installed apps' names: they are read last, at low priority.
        await Task.detached(priority: .utility) { AppIndex.prepare() }.value
    }

    func stop(reason: String, timeoutMs: Int) async -> Bool {
        await Lifecycle.quiesce(reason: reason, timeoutMs: timeoutMs)
    }

    func call(_ tool: String, arguments a: [String: JSONValue], context: ToolCallContext) async throws -> ToolResult {
        do {
            switch tool {
            case "do": return await doGoal(a, context)
            case "look": return try await look(a)
            case "ask": return try await ask(a)
            case "act": return await act(a, context)
            case "decompose_image": return try await decomposeImage(a)
            default: throw DesktopError.unsupported("unknown tool \(tool)")
            }
        } catch let DesktopError.permissionMissing(detail) {
            return await permissionMissingResult(detail: detail, appQuery: a["app"]?.string, context: context,
                                                 attention: a["attention"]?.string.flatMap(AttentionPolicy.parse))
        }
    }

    func permissionMissingResult(detail: String, appQuery: String? = nil,
                                 context: ToolCallContext? = nil,
                                 attention: AttentionPolicy? = nil,
                                 attentionBudget: AttentionBudget? = nil,
                                 attentionGate: AttentionGate? = nil) async -> ToolResult {
        let targetBundleId = appQuery.flatMap { q in q.contains(".") ? q : nil }
        let resolvedBundle: String?
        if let targetBundleId {
            resolvedBundle = targetBundleId
        } else if let appQuery {
            resolvedBundle = (try? await desktop.resolveApp(appQuery))?.bundleId
        } else {
            resolvedBundle = nil
        }
        let report = Permissions.report(forBundleId: resolvedBundle)
        let lower = detail.lowercased()
        let missingAX = !report.accessibility || lower.contains("accessibility")
        let missingSR = !report.screenRecording || lower.contains("screen recording")
        let effectiveAttention = Models.currentAttentionCeiling.mostRestrictive(with: attention ?? .backgroundFirst)
        let gate = attentionGate ?? AttentionGate.scoped(policy: effectiveAttention, budget: attentionBudget)
        // Suppress automatic permission prompts / System Settings activation under `strict_background`, exhausted
        // foreground attention ledger, cancellation, or when called without a `ToolCallContext` (R3-13, R5-11).
        var outcome: Permissions.PromptOutcome?
        if effectiveAttention != .strictBackground, gate.allows(.foregroundActivation), !Task.isCancelled {
            let promptBlock: @Sendable () -> Permissions.PromptOutcome = {
                if missingAX, !missingSR, let resolvedBundle {
                    return Permissions.promptAccessibility(forBundleId: resolvedBundle)
                }
                return Permissions.promptAndOpenSettings(
                    missingAccessibility: missingAX,
                    missingScreenRecording: missingSR
                )
            }
            if OperationContext.current != nil {
                outcome = AttentionGate.$current.withValue(gate) {
                    promptBlock()
                }
            } else if let context {
                outcome = try? await exclusive(context, attentionGate: gate) {
                    guard !Task.isCancelled, OperationContext.current?.signal.isRevoked != true else {
                        return Permissions.PromptOutcome(host: Permissions.hostInfo(),
                                                         missingAccessibility: missingAX,
                                                         missingScreenRecording: missingSR,
                                                         suppressed: true)
                    }
                    return AttentionGate.$current.withValue(gate) {
                        promptBlock()
                    }
                }
            }
        }
        let host = outcome?.host ?? Permissions.hostInfo()
        return GoalPresentation.permissionMissing(
            detail: detail,
            hostName: host.name,
            hostBundlePath: host.bundlePath,
            missingAccessibility: missingAX,
            missingScreenRecording: missingSR,
            openedPane: outcome?.openedPane
        )
    }

    private func permissionMissingDetail(in result: GoalResult) -> String? {
        SharedPictureCapture.permissionMissingDetail(in: result)
    }

    private func doGoal(_ a: [String: JSONValue], _ context: ToolCallContext) async -> ToolResult {
        var parsedRequest: GoalRequest
        do { parsedRequest = try GoalArguments.goal(a) } catch { return .text("error: invalid arguments: \(error)", isError: true) }
        parsedRequest.privacy = Models.currentCeiling
        if parsedRequest.privacy.disclosure == .structural {
            return .text("error: `do` planning is disabled under structural disclosure policy", isError: true)
        }
        let request = parsedRequest
        let engine = self.engine
        let gate = AttentionGate.scoped(
            policy: Models.currentAttentionCeiling.mostRestrictive(with: request.attention ?? .backgroundFirst),
            budget: request.attentionBudget
        )
        Models.keepWarm()
        let result: GoalResult
        do {
            result = try await exclusive(context, attentionGate: gate, foreground: request.delivery == .foreground) {
                await engine.run(request) { context.progress($0) }
            }
        } catch let DesktopError.permissionMissing(detail) {
            return await permissionMissingResult(detail: detail, appQuery: request.app, context: context,
                                                 attention: request.attention, attentionBudget: request.attentionBudget,
                                                 attentionGate: gate)
        } catch {
            return GoalPresentation.notStarted(error)
        }
        if let detail = permissionMissingDetail(in: result) {
            return await permissionMissingResult(detail: detail, appQuery: request.app, context: context,
                                                 attention: request.attention, attentionBudget: request.attentionBudget,
                                                 attentionGate: gate)
        }
        return await present(result, app: request.app, image: false, context)
    }

    private struct ActOutcome: Sendable {
        var result: GoalResult
        var image: Data?
        var visualDiff: VisualDiffSummary?
    }

    private func act(_ a: [String: JSONValue], _ context: ToolCallContext) async -> ToolResult {
        let atlasMacros = await EngineFactory.atlasMacros(
            forApp: a["app"]?.string,
            programText: a["program"]?.string,
            fromFile: a["program"] == nil && a["program_file"]?.string != nil
        )
        let targetBundleId = atlasMacros.isEmpty ? nil : (try? await desktop.resolveApp(a["app"]?.string))?.bundleId
        var parsedCall: GoalArguments.Act
        do { parsedCall = try GoalArguments.act(a, read: Models.readFile, atlasMacros: atlasMacros, targetBundleId: targetBundleId) } catch { return .text("error: invalid arguments: \(error)", isError: true) }
        parsedCall.request.privacy = Models.currentCeiling
        let call = parsedCall
        let engine = self.engine
        let gate = AttentionGate.scoped(
            policy: Models.currentAttentionCeiling.mostRestrictive(with: call.request.attention ?? .backgroundFirst),
            budget: call.request.attentionBudget
        )
        let outcome: ActOutcome
        do {
            outcome = try await exclusive(context, attentionGate: gate, foreground: call.request.delivery == .foreground) {
                let leaseStartNs = DispatchTime.now().uptimeNanoseconds
                let remainingMs: @Sendable () -> Int = {
                    let elapsed = Int((DispatchTime.now().uptimeNanoseconds - leaseStartNs) / 1_000_000)
                    return max(0, min(call.request.timeBudgetMs - elapsed, context.allowanceMs(cap: Self.pictureMs)))
                }
                let noRemoteImages = call.critic != nil && DecisionScreenChecker.remoteImagesDisabled
                let criticJudge = call.critic == nil ? nil : ActionCritic.configuredJudge(
                    privacy: call.request.privacy, noRemoteImages: noRemoteImages, remoteClient: Models.clientOrNil()
                )
                let needBaseline = call.imageMode == .diff || criticJudge != nil
                let capture = needBaseline ? try await ActCapture(
                    desktop: desktop, request: call.request, safety: engine.safety, allowanceMs: remainingMs()
                ) : nil
                let baseline = call.imageMode == .diff ? capture?.baseline : nil
                let deferRestore = capture != nil && criticJudge != nil && call.request.delivery == .foreground
                    && call.request.after == .none && call.request.restoreFocus
                let previousFront = deferRestore ? await desktop.frontmostApp() : nil
                var runRequest = call.request
                if deferRestore { runRequest.restoreFocus = false }
                let restorePriorFront: @Sendable (Int32?) async -> Void = { actedPid in
                    guard deferRestore, let prev = previousFront,
                          OperationContext.current?.signal.isRevoked != true, !Task.isCancelled,
                          let now = await desktop.frontmostApp(), prev.pid != now.pid,
                          let pid = actedPid, now.pid == pid else { return }
                    await AttentionGate.$current.withValue(AttentionGate(policy: .foreground)) {
                        try? await desktop.activate(prev)
                    }
                }
                var result = await engine.run(program: call.program, request: runRequest) { context.progress($0) }
                let actedPid = result.lastDrawAppPid ?? capture?.app.pid
                let finalize: @Sendable (ActOutcome) async -> ActOutcome = { out in
                    await restorePriorFront(actedPid)
                    return out
                }
                if self.permissionMissingDetail(in: result) != nil {
                    return await finalize(ActOutcome(result: result, image: nil, visualDiff: nil))
                }
                let effectiveMode: ImageMode = call.imageMode != .none ? call.imageMode
                    : (GoalPresentation.wantsScreenshot(result) ? .full : .none)
                guard effectiveMode != .none else {
                    if call.critic != nil { result.criticNote = "critic: skipped (no after image)" }
                    return await finalize(ActOutcome(result: result, image: nil, visualDiff: nil))
                }
                let allowance = remainingMs()
                guard allowance > 0 else {
                    if call.critic != nil { result.criticNote = "critic: skipped (image budget exhausted)" }
                    return await finalize(ActOutcome(result: result, image: nil, visualDiff: nil))
                }
                let name = GoalPresentation.pictureApp(requested: call.request.app, result: result)
                let measurement = capture?.measurement(for: result)
                var pic = await self.captureAfterPicture(appName: name, mode: effectiveMode, roi: call.imageROI,
                                                         baseline: baseline, allowanceMs: allowance, engine: engine,
                                                         actionBounds: result.lastStrokeBounds ?? result.strokeBounds ?? result.pointerBounds, cursorPoint: result.lastPointerPoint,
                                                         measurement: measurement)
                if let intent = call.critic {
                    let roi = SharedPictureCapture.criticROI(result: result, picture: pic, windowFrame: capture?.baseline?.windowFrame)
                    let evaluation = await ActionCritic.evaluateAfterAct(
                        intent: intent, result: result, capture: roi.flatMap { capture?.criticCapture(roi: $0, measurement: measurement) },
                        appName: name, delivery: call.request.delivery, privacy: call.request.privacy,
                        noRemoteImages: noRemoteImages, judge: criticJudge, desktop: desktop, safety: engine.safety,
                        sessionId: "act.critic", remainingMs: remainingMs
                    )
                    evaluation.apply(to: &result, engine: engine, image: &pic.image, diff: &pic.visualDiff)
                }
                result.strokeResidual = measurement?.residual
                return await finalize(ActOutcome(result: result, image: pic.image, visualDiff: pic.visualDiff))
            }
        } catch let DesktopError.permissionMissing(detail) {
            return await permissionMissingResult(detail: detail, appQuery: call.request.app, context: context,
                                                 attention: call.request.attention, attentionBudget: call.request.attentionBudget,
                                                 attentionGate: gate)
        } catch {
            return GoalPresentation.notStarted(error)
        }
        if let detail = permissionMissingDetail(in: outcome.result) {
            return await permissionMissingResult(detail: detail, appQuery: call.request.app, context: context,
                                                 attention: call.request.attention, attentionBudget: call.request.attentionBudget,
                                                 attentionGate: gate)
        }
        return GoalPresentation.toolResult(outcome.result, image: outcome.image, visualDiff: outcome.visualDiff)
    }

    /// The longest a result waits for its picture.
    static let pictureMs = SharedPictureCapture.defaultTimeoutMs

    private func captureAfterPicture(appName: String?, mode: ImageMode, roi: ToolCatalog.RegionSpec?,
                                     baseline: VisualDiffBaseline?, allowanceMs: Int, engine: TaskEngine,
                                     actionBounds: ScreenRect? = nil, cursorPoint: ScreenPoint? = nil,
                                     measurement: ActCapture.StrokeMeasurement? = nil) async -> SharedPictureCapture.Outcome {
        await SharedPictureCapture.captureAfterPicture(
            desktop: desktop,
            appName: appName,
            mode: mode,
            roi: roi,
            baselineWindowId: baseline?.windowId,
            allowanceMs: allowanceMs,
            engine: engine,
            actionBounds: actionBounds,
            captureVisualDiff: { target, windowId, canvasFrame, diffMode, windowROI, quality in
                try await desktop.captureVisualDiff(
                    baseline: baseline, app: target, windowId: windowId,
                    canvasFrame: canvasFrame, mode: diffMode, roi: windowROI, quality: quality,
                    cursorPoint: cursorPoint, measurement: measurement
                )
            }
        )
    }

    /// The result as text and data. A run that stopped short gets a picture of the app's focused window so the host can
    /// see why; a caller may ask for that picture after any run. The picture is taken in the time the call has left
    /// before its hand-off: a run that ended at its hard stop is answered without one rather than turned into a job.
    private func present(_ result: GoalResult, app: String?, image: Bool, _ context: ToolCallContext) async -> ToolResult {
        guard image || GoalPresentation.wantsScreenshot(result) else { return GoalPresentation.toolResult(result) }
        let name = GoalPresentation.pictureApp(requested: app, result: result)
        let allowance = context.allowanceMs(cap: Self.pictureMs)
        guard allowance > 0 else { return GoalPresentation.toolResult(result) }
        let pic = await captureAfterPicture(appName: name, mode: .full, roi: nil, baseline: nil, allowanceMs: allowance, engine: engine)
        return GoalPresentation.toolResult(result, image: pic.image, visualDiff: pic.visualDiff)
    }

    /// A JPEG of the app's window (the focused one unless `windowId` names another), at most about 1.2 megapixels.
    func windowJPEG(_ app: AppRef, windowId: UInt32? = nil, maxSide: Int? = nil) async throws -> Data {
        try await SharedPictureCapture.windowJPEG(desktop: desktop, app: app, windowId: windowId, maxSide: maxSide)
    }

    func encodeWindowJPEG(_ cap: CapturedImage, maxSide: Int? = nil) throws -> Data {
        try SharedPictureCapture.encodeWindowJPEG(desktop: desktop, cap: cap, maxSide: maxSide)
    }
}
