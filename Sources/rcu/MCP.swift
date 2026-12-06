import ArgumentParser
import Darwin
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

struct MCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "Run as an MCP stdio server (used by Claude Code and Codex).")
    @Flag(name: .customLong("no-structured"), help: "Omit structuredContent when text already carries the result.") var noStructured = false

    func run() async throws {
        PrivateCopy.relaunch()
        Lifecycle.install()
        let env = ProcessInfo.processInfo.environment
        var combinedEnv = Secrets.loadConfig(environment: env)
        for (k, v) in env { combinedEnv[k] = v }
        let mergedEnv = combinedEnv
        let structured = !noStructured && mergedEnv["RCU_STRUCTURED"] != "0"

        let transport = StdioTransport()
        let boot = HotReload.consumeBootHandoff(environment: env)
        let pid = ProcessInfo.processInfo.processIdentifier
        if boot.reloaded {
            let slotLabel = PrivateCopy.currentSlotIndex.map { "slot-\($0)" } ?? "direct"
            serverLog("hot-reloaded (pid \(pid), \(slotLabel), restored \(boot.restoredApps) app(s))")
            if boot.toolsChanged {
                MCPServer.sendToolsListChanged(over: transport)
            }
        } else {
            serverLog("ready (pid \(pid))")
        }

        let server = MCPServer(
            backend: RCUBackend(),
            transport: transport,
            policy: HandOffPolicy(ceilingMs: HandOffPolicy.ceilingMs(environment: mergedEnv), graceMs: TaskEngine.budgetGraceMs),
            structured: structured,
            shutdownMs: Lifecycle.quiesceMs,
            onIdle: {
                await HotReload.attemptIfNeeded(transport: transport, environment: mergedEnv)
            }
        )
        if boot.reloaded {
            await server.warmUp()
        }
        let watcher = PrivateCopy.startSourceWatcher(environment: mergedEnv) {
            Task { await server.checkIdleNow() }
        }
        defer { watcher?.stop() }
        await server.run()
    }
}

/// Coordinates zero-restart live hot-reload across `execv` with `replayd`-safe slot rotation, lossless stdin pause,
/// and `ShownStates` + `RefTable` counter handoff over an unlinked `0600` file descriptor.
private enum HotReload {
    struct BootOutcome: Sendable {
        let reloaded: Bool
        let toolsChanged: Bool
        let restoredApps: Int
    }

    private final class FailedStampTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var stamp: String?

        func matches(_ candidate: String) -> Bool {
            lock.withLock { stamp == candidate }
        }

        func record(_ failed: String) {
            lock.withLock { stamp = failed }
        }
    }

    private static let failedStamps = FailedStampTracker()

    static func consumeBootHandoff(environment: [String: String]) -> BootOutcome {
        let rawFD = environment[PrivateCopy.handoffFDVariable]
        let wasReloaded = environment[PrivateCopy.hotReloadHandoffVariable] == "1" || rawFD != nil
        unsetenv(PrivateCopy.handoffFDVariable)
        unsetenv(PrivateCopy.hotReloadHandoffVariable)

        guard let rawFD, let fd = Int32(rawFD), fd >= 3 else {
            return BootOutcome(reloaded: wasReloaded, toolsChanged: false, restoredApps: 0)
        }
        guard let data = PrivateCopy.readAndCloseHandoffFD(fd) else {
            serverLog("hot-reload boot: failed to read handoff fd \(fd)")
            return BootOutcome(reloaded: true, toolsChanged: false, restoredApps: 0)
        }
        do {
            let payload = try JSONDecoder().decode(TaskEngine.ShownStates.HandoffPayload.self, from: data)
            EngineFactory.shown.restoreHandoff(payload, into: TaskEngine.ShownStates.RefCounterStore.shared)
            let changed = ToolCatalog.hasChanged(since: payload.toolCatalogHash)
            return BootOutcome(reloaded: true, toolsChanged: changed, restoredApps: payload.shown.count)
        } catch {
            serverLog("hot-reload boot: failed to decode handoff payload (\(error.localizedDescription))")
            return BootOutcome(reloaded: true, toolsChanged: false, restoredApps: 0)
        }
    }

    static func attemptIfNeeded(transport: StdioTransport, environment: [String: String]) async {
        guard PrivateCopy.isHotReloadEnabled(environment: environment) else { return }
        guard PrivateCopy.usePool(environment: environment) else { return }
        guard let source = PrivateCopy.currentSourcePath ?? environment[PrivateCopy.sourceVariable],
              let baseline = PrivateCopy.currentSourceStamp ?? environment[PrivateCopy.sourceStampVariable] else { return }
        guard PrivateCopy.sourceChanged(sourcePath: source, baselineStamp: baseline, environment: environment) else { return }
        if let candidateStamp = PrivateCopy.stamp(forPath: source), failedStamps.matches(candidateStamp) { return }

        guard transport.pauseIfEmpty() == .paused else { return }

        func abort(_ reason: String, closeFDs: [Int32] = [], failedStamp: String? = nil) {
            if let failedStamp { failedStamps.record(failedStamp) }
            for fd in closeFDs where fd >= 0 { close(fd) }
            transport.resume()
            serverLog("hot-reload aborted: \(reason)")
        }

        await desktop.settleAll()
        guard OperationRegistry.shared.count == 0 else {
            abort("active desktop operation started before reload")
            return
        }

        let payload = EngineFactory.shown.exportHandoff(
            refCounters: TaskEngine.ShownStates.RefCounterStore.shared.snapshot(),
            toolCatalogHash: ToolCatalog.catalogHash()
        )
        guard let payloadData = try? JSONEncoder().encode(payload),
              let handoffFD = PrivateCopy.writeHandoffFD(payloadData) else {
            abort("failed to serialize handoff payload")
            return
        }

        let currentSlot = PrivateCopy.currentSlotIndex ?? environment[PrivateCopy.slotIndexVariable].flatMap(Int.init)
        guard let slot = PrivateCopy.acquireSlot(source: source, excluding: currentSlot) else {
            abort("no alternate pooled slot available (excluding \(currentSlot.map(String.init) ?? "none"))", closeFDs: [handoffFD])
            return
        }
        guard fcntl(slot.lockFD, F_SETFD, 0) == 0 else {
            abort("failed to clear FD_CLOEXEC on slot-\(slot.index)", closeFDs: [handoffFD, slot.lockFD])
            return
        }

        let envKeys = [
            PrivateCopy.variable,
            PrivateCopy.slotFDVariable,
            PrivateCopy.sourceVariable,
            PrivateCopy.sourceStampVariable,
            PrivateCopy.slotIndexVariable,
            PrivateCopy.hotReloadHandoffVariable,
            PrivateCopy.handoffFDVariable,
        ]
        let savedEnv: [(String, String?)] = envKeys.map { key in
            (key, getenv(key).map { String(cString: $0) })
        }

        setenv(PrivateCopy.variable, slot.binaryPath, 1)
        setenv(PrivateCopy.slotFDVariable, String(slot.lockFD), 1)
        setenv(PrivateCopy.sourceVariable, source, 1)
        setenv(PrivateCopy.sourceStampVariable, slot.sourceStamp, 1)
        setenv(PrivateCopy.slotIndexVariable, String(slot.index), 1)
        setenv(PrivateCopy.hotReloadHandoffVariable, "1", 1)
        setenv(PrivateCopy.handoffFDVariable, String(handoffFD), 1)

        serverLog("hot-reloading from slot-\(currentSlot.map(String.init) ?? "-") to slot-\(slot.index)")
        execv(slot.binaryPath, CommandLine.unsafeArgv)

        // Only reached when execv fails: restore env, release new resources, and keep serving on the old binary.
        let reason = String(cString: strerror(errno))
        for (key, value) in savedEnv {
            if let value { setenv(key, value, 1) } else { unsetenv(key) }
        }
        unlink(slot.binaryPath + ".stamp")
        abort("execv(\(slot.binaryPath)) failed (\(reason))", closeFDs: [handoffFD, slot.lockFD], failedStamp: slot.sourceStamp)
    }
}

final class RCUBackend: ToolBackend, @unchecked Sendable {
    private let engines = CompletableCache<TaskEngine>()
    /// The tools that drive the UI hold the desktop one at a time; a cancelled call never starts and a finished one cannot act.
    private let ui = DesktopLease()

    /// Runs UI-driving work as the one operation that holds the desktop. The operation is registered, so a shutdown
    /// revokes it; the call's time budget counts from the moment it has the desktop.
    private func exclusive<T: Sendable>(_ context: ToolCallContext, _ work: @Sendable () async throws -> T) async throws -> T {
        if await ui.currentHolder != nil { context.progress("waiting for another call to finish with the desktop") }
        let operation = OperationContext()
        return try await OperationRegistry.shared.track(operation) {
            try await ui.run(operation) {
                context.markStarted()
                return try await work()
            }
        }
    }

    /// Created on first use so the server answers the handshake immediately, and once more on the first call after a
    /// model key became available to an engine made without one.
    private var engine: TaskEngine {
        engines.value(isComplete: { $0.planner != nil }, canComplete: { (try? Models.client()) != nil }, make: {
            let client = Models.warmClient()
            let judge = JudgeFactory.makeJudge(remoteClient: client)
            let healer = JudgeFactory.makeHealer()
            let session = client?.sessionId ?? "rcu"
            return TaskEngine(desktop: desktop, planner: client.map { ModelPlanner(client: $0) },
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
            return permissionMissingResult(detail: detail)
        }
    }

    private func permissionMissingResult(detail: String) -> ToolResult {
        let report = Permissions.report()
        let lower = detail.lowercased()
        let missingAX = !report.accessibility || lower.contains("accessibility")
        let missingSR = !report.screenRecording || lower.contains("screen recording")
        let outcome = Permissions.promptAndOpenSettings(
            missingAccessibility: missingAX,
            missingScreenRecording: missingSR
        )
        return GoalPresentation.permissionMissing(
            detail: detail,
            hostName: outcome.host.name,
            hostBundlePath: outcome.host.bundlePath,
            missingAccessibility: missingAX,
            missingScreenRecording: missingSR,
            openedPane: outcome.openedPane
        )
    }

    private func permissionMissingDetail(in result: GoalResult) -> String? {
        guard result.status == .failed || result.status == .needsHelp else { return nil }
        if let range = result.summary.range(of: "permission missing:") {
            return String(result.summary[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        for step in result.steps {
            if let range = step.outcome.range(of: "permission missing:") {
                return String(step.outcome[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private func doGoal(_ a: [String: JSONValue], _ context: ToolCallContext) async -> ToolResult {
        let request: GoalRequest
        do { request = try GoalArguments.goal(a) } catch { return .text("error: invalid arguments: \(error)", isError: true) }
        let engine = self.engine
        Models.keepWarm()
        let result: GoalResult
        do {
            result = try await exclusive(context) { await engine.run(request) { context.progress($0) } }
        } catch let DesktopError.permissionMissing(detail) {
            return permissionMissingResult(detail: detail)
        } catch {
            return GoalPresentation.notStarted(error)
        }
        if let detail = permissionMissingDetail(in: result) { return permissionMissingResult(detail: detail) }
        return await present(result, app: request.app, image: false, context)
    }

    private struct ActOutcome: Sendable {
        var result: GoalResult
        var image: Data?
        var visualDiff: VisualDiffSummary?
    }

    private struct PictureOutcome: Sendable {
        var image: Data?
        var visualDiff: VisualDiffSummary?
    }

    private func act(_ a: [String: JSONValue], _ context: ToolCallContext) async -> ToolResult {
        let atlasMacros = await EngineFactory.atlasMacros(
            forApp: a["app"]?.string,
            programText: a["program"]?.string,
            fromFile: a["program"] == nil && a["program_file"]?.string != nil
        )
        let call: GoalArguments.Act
        do { call = try GoalArguments.act(a, read: Models.readFile, atlasMacros: atlasMacros) } catch { return .text("error: invalid arguments: \(error)", isError: true) }
        let engine = self.engine
        let outcome: ActOutcome
        do {
            outcome = try await exclusive(context) {
                var baseline: VisualDiffBaseline?
                if call.imageMode == .diff,
                   let preTarget = try? await desktop.resolveApp(call.request.app),
                   AppAccess.refusal(preTarget, safety: engine.safety) == nil {
                    do {
                        baseline = try await desktop.captureDiffBaseline(app: preTarget, windowId: nil)
                    } catch let DesktopError.permissionMissing(detail) {
                        throw DesktopError.permissionMissing(detail)
                    } catch {
                        baseline = nil
                    }
                }
                let result = await engine.run(program: call.program, request: call.request) { context.progress($0) }
                if self.permissionMissingDetail(in: result) != nil {
                    return ActOutcome(result: result, image: nil, visualDiff: nil)
                }
                let effectiveMode: ImageMode = call.imageMode != .none ? call.imageMode
                    : (GoalPresentation.wantsScreenshot(result) ? .full : .none)
                guard effectiveMode != .none else {
                    return ActOutcome(result: result, image: nil, visualDiff: nil)
                }
                let allowance = context.allowanceMs(cap: Self.pictureMs)
                guard allowance > 0 else {
                    return ActOutcome(result: result, image: nil, visualDiff: nil)
                }
                let name = GoalPresentation.pictureApp(requested: call.request.app, result: result)
                let pic = await self.captureAfterPicture(appName: name, mode: effectiveMode, roi: call.imageROI,
                                                         baseline: baseline, allowanceMs: allowance, engine: engine)
                return ActOutcome(result: result, image: pic.image, visualDiff: pic.visualDiff)
            }
        } catch let DesktopError.permissionMissing(detail) {
            return permissionMissingResult(detail: detail)
        } catch {
            return GoalPresentation.notStarted(error)
        }
        if let detail = permissionMissingDetail(in: outcome.result) { return permissionMissingResult(detail: detail) }
        return GoalPresentation.toolResult(outcome.result, image: outcome.image, visualDiff: outcome.visualDiff)
    }

    /// The longest a result waits for its picture.
    static let pictureMs = 4_000

    private func captureAfterPicture(appName: String?, mode: ImageMode, roi: ToolCatalog.RegionSpec?,
                                     baseline: VisualDiffBaseline?, allowanceMs: Int, engine: TaskEngine) async -> PictureOutcome {
        let safety = engine.safety
        let outcome: PictureOutcome? = await bounded(ms: allowanceMs) {
            guard let target = try? await desktop.resolveApp(appName),
                  AppAccess.refusal(target, safety: safety) == nil else {
                return PictureOutcome(image: nil, visualDiff: nil)
            }
            let activeCanvas = engine.lastCanvas(target)
            let windowROI: ScreenRect? = roi.map { spec in
                if spec.inCanvas, let canvas = activeCanvas {
                    return Self.clampNormalizedRect(canvas.windowNormalized(fromCanvasRect: spec.rect))
                }
                return spec.rect
            }
            switch mode {
            case .none:
                return PictureOutcome(image: nil, visualDiff: nil)
            case .full:
                let jpeg = try? await self.windowJPEG(target)
                return PictureOutcome(image: jpeg, visualDiff: nil)
            case .diff, .canvas, .roi:
                let afterWindowId = await focusedWindowId(target) ?? baseline?.windowId
                if let diffOut = try? await desktop.captureVisualDiff(
                    baseline: baseline,
                    app: target,
                    windowId: afterWindowId,
                    canvasFrame: activeCanvas,
                    mode: mode,
                    roi: windowROI,
                    quality: 0.8
                ) {
                    let summary: VisualDiffSummary? = (mode == .diff) ? diffOut.summary : nil
                    let jpeg: Data? = (summary?.omittedImage == true) ? nil : diffOut.jpeg
                    return PictureOutcome(image: jpeg, visualDiff: summary)
                }
                return PictureOutcome(image: nil, visualDiff: nil)
            }
        }
        return outcome ?? PictureOutcome(image: nil, visualDiff: nil)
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

    private static func clampNormalizedRect(_ r: ScreenRect) -> ScreenRect {
        let x = max(0.0, min(1.0, r.x))
        let y = max(0.0, min(1.0, r.y))
        let maxW = max(0.0, 1.0 - x)
        let maxH = max(0.0, 1.0 - y)
        let w = max(min(r.width, maxW), min(0.002, maxW))
        let h = max(min(r.height, maxH), min(0.002, maxH))
        return ScreenRect(x: x, y: y, width: w, height: h)
    }

    private static func probeSamplingRect(_ spec: GoalArguments.ProbeSpec, canvas: CanvasFrame?) -> ScreenRect? {
        let baseRect: ScreenRect
        if spec.isPoint {
            let half = 0.002
            let x0 = max(0.0, min(1.0 - 2 * half, spec.rect.x - half))
            let y0 = max(0.0, min(1.0 - 2 * half, spec.rect.y - half))
            baseRect = ScreenRect(x: x0, y: y0, width: 2 * half, height: 2 * half)
        } else {
            baseRect = spec.rect
        }
        switch spec.space {
        case .window:
            return clampNormalizedRect(baseRect)
        case .canvas:
            guard let canvas else { return nil }
            return clampNormalizedRect(canvas.windowNormalized(fromCanvasRect: baseRect))
        }
    }

    private static let canvasChromeRoles: Set<String> = [
        "AXToolbar", "AXTabGroup", "AXTable", "AXOutline",
    ]
    private static let canvasPeripheralContainerRoles: Set<String> = [
        "AXScrollArea", "AXGroup",
    ]

    /// Collects live AX frames on `focusedWindow` that `detectCanvasFrame` should subtract from the
    /// candidate canvas viewport: interactive controls plus non-interactive docked toolbars, sidebars,
    /// timelines, and edge-hugging peripheral containers that do not cover the window center.
    /// Large docked panels are subdivided into compact tiles so `VisionPerception.detectCanvasFrame`'s
    /// compact-AX filter (`<= 0.35w × <= 0.20h`) excludes the full docked panel from `passiveViewport`.
    static func canvasExclusionFrames(in snap: Snapshot, focusedWindow: WindowInfo?) -> [ScreenRect] {
        let focusedRef = focusedWindow?.ref
        let windowFrame: ScreenRect? = {
            guard let wf = focusedWindow?.frame, wf.width > 0, wf.height > 0 else { return nil }
            return wf
        }()
        let center = windowFrame?.center
        let edgeMarginX = windowFrame.map { min(0.12 * $0.width, max(24.0, 0.06 * $0.width)) } ?? 0
        let edgeMarginY = windowFrame.map { min(0.18 * $0.height, max(36.0, 0.08 * $0.height)) } ?? 0
        let maxTileW = windowFrame.map { $0.width * 0.28 } ?? 0
        let maxTileH = windowFrame.map { $0.height * 0.16 } ?? 0

        var seen: Set<ScreenRect> = []
        var out: [ScreenRect] = []
        out.reserveCapacity(snap.elements.count)

        func appendUnique(_ r: ScreenRect) {
            if seen.insert(r).inserted { out.append(r) }
        }

        func appendTiled(_ r: ScreenRect) {
            guard maxTileW > 0, maxTileH > 0, (r.width > maxTileW || r.height > maxTileH) else {
                appendUnique(r)
                return
            }
            let cols = max(1, Int(ceil(r.width / maxTileW)))
            let rows = max(1, Int(ceil(r.height / maxTileH)))
            let tileW = r.width / Double(cols)
            let tileH = r.height / Double(rows)
            for row in 0..<rows {
                for col in 0..<cols {
                    appendUnique(ScreenRect(
                        x: r.x + Double(col) * tileW,
                        y: r.y + Double(row) * tileH,
                        width: tileW,
                        height: tileH
                    ))
                }
            }
        }

        for el in snap.elements {
            guard let f = el.frame, f.width > 0, f.height > 0 else { continue }
            if let focusedRef, let wRef = el.windowRef, wRef != focusedRef { continue }

            if let wf = windowFrame, let center,
               let clipped = f.intersection(wf), !clipped.isEmpty,
               !clipped.contains(center) {
                if canvasChromeRoles.contains(el.role) {
                    appendTiled(clipped)
                    continue
                }
                if canvasPeripheralContainerRoles.contains(el.role) {
                    let hugsLeft = (clipped.minX - wf.minX) <= edgeMarginX && clipped.width <= 0.42 * wf.width
                    let hugsRight = (wf.maxX - clipped.maxX) <= edgeMarginX && clipped.width <= 0.42 * wf.width
                    let hugsTop = (clipped.minY - wf.minY) <= edgeMarginY && clipped.height <= 0.36 * wf.height
                    let hugsBottom = (wf.maxY - clipped.maxY) <= edgeMarginY && clipped.height <= 0.36 * wf.height
                    if hugsLeft || hugsRight || hugsTop || hugsBottom {
                        appendTiled(clipped)
                        continue
                    }
                }
            }

            if el.isInteractive {
                appendUnique(f)
            }
        }
        return out
    }

    private func look(_ a: [String: JSONValue]) async throws -> ToolResult {
        let lookOpts: GoalArguments.LookOptions
        do {
            lookOpts = try GoalArguments.lookOptions(a)
        } catch {
            return .text("error: invalid arguments: \(error)", isError: true)
        }
        let target = try await desktop.resolveApp(a["app"]?.string)
        if let refusal = AppAccess.refusal(target, safety: engine.safety) { return refusal }
        let everyWindow = a["focused_only"]?.bool != true
        let options = SnapshotOptions(allWindows: everyWindow, walkAllWindows: a["all_windows"]?.bool == true)
        var snap = try await desktop.snapshot(target, options: options)
        // An app busy with what it was just asked (a dialog opening) may not answer at once: it is asked once more.
        if snap.unanswered, snap.windows.isEmpty, let again = try? await desktop.snapshot(target, options: options) { snap = again }
        // As a run reads the app, so that what is recorded here compares with what a run reports.
        snap = engine.shownForm(snap)

        let overlay = a["overlay"]?.string.flatMap(VisualOverlay.init(rawValue:))
        let under = a["under"]?.string
        let focusedWindow = snap.windows.first(where: \.isFocused) ?? snap.windows.first
        let focused = focusedWindow?.windowId
        let drawn = ObservationRenderer.drawnWindows(snap)
        let wantMarks = overlay == .marks || overlay == .gridAndMarks

        let explicitCanvasDemand = overlay == .canvas || overlay == .canvasAndGrid || lookOpts.canvasRect != nil || lookOpts.resetCanvasRect || lookOpts.topology != nil
        let needsCanvasCoords = (lookOpts.region?.inCanvas == true)
            || lookOpts.probes.contains(where: { $0.space == .canvas })
            || (lookOpts.topology?.previewFill?.space == .canvas)

        let existingCanvas: CanvasFrame? = engine.lastCanvas(target).flatMap { cached in
            guard let focused, cached.windowId == focused else { return nil }
            return cached
        }

        var activeCanvas: CanvasFrame? = existingCanvas
        var detectedNewCanvas = false
        var preserveExplicitCanvas = false
        if let focusedId = focused,
           lookOpts.canvasRect == nil,
           !lookOpts.resetCanvasRect,
           let existing = existingCanvas,
           existing.kind == .explicit {
            let sizeMatches: Bool = {
                guard let liveFrame = focusedWindow?.frame else { return true }
                return abs(liveFrame.width - existing.windowFrame.width) <= 2.0
                    && abs(liveFrame.height - existing.windowFrame.height) <= 2.0
            }()
            if sizeMatches, await desktop.verifyCanvasBorder(windowId: focusedId, frame: existing) {
                preserveExplicitCanvas = true
            }
        }
        if let focusedId = focused, !preserveExplicitCanvas, explicitCanvasDemand || (needsCanvasCoords && activeCanvas == nil) {
            let axFrames = Self.canvasExclusionFrames(in: snap, focusedWindow: focusedWindow)
            do {
                if let detected = try await desktop.detectCanvasFrame(windowId: focusedId, axFrames: axFrames, explicitRect: lookOpts.canvasRect) {
                    activeCanvas = detected
                    detectedNewCanvas = true
                }
            } catch let DesktopError.permissionMissing(detail) {
                throw DesktopError.permissionMissing(detail)
            } catch {
                // Keep any previously bound canvas frame if detection transiently fails.
            }
        }

        var topologyResult: CanvasTopologyResult?
        var extraNotes: [String] = []
        if let topoReq = lookOpts.topology {
            if let focusedId = focused, let frame = activeCanvas {
                let previewPoint: ScreenPoint? = topoReq.previewFill.map { spec in
                    spec.space == .canvas ? spec.point : frame.canvasNormalized(fromWindowNormalized: spec.point)
                }
                do {
                    if let topo = try await desktop.analyzeCanvasTopology(windowId: focusedId, frame: frame, gapPx: topoReq.gapPx, previewFill: previewPoint) {
                        topologyResult = topo
                        if !topo.regions.isEmpty {
                            activeCanvas?.regions = topo.regions
                            detectedNewCanvas = true
                        }
                    }
                } catch let DesktopError.permissionMissing(detail) {
                    throw DesktopError.permissionMissing(detail)
                } catch {
                    extraNotes.append("(topology unavailable: \(error))")
                }
            } else {
                extraNotes.append("(topology unavailable: no active canvas frame)")
            }
        }

        let windowRegionRect: ScreenRect?
        let canvasRegionRect: ScreenRect?
        if let regionSpec = lookOpts.region {
            if regionSpec.inCanvas {
                guard let canvas = activeCanvas else {
                    return .text("error: no active canvas frame for region \"\(a["region"]?.string ?? "")\"; run look with overlay:\"canvas\" or canvas_rect first", isError: true)
                }
                windowRegionRect = Self.clampNormalizedRect(canvas.windowNormalized(fromCanvasRect: regionSpec.rect))
                canvasRegionRect = regionSpec.rect
            } else {
                windowRegionRect = regionSpec.rect
                canvasRegionRect = nil
            }
        } else {
            windowRegionRect = nil
            canvasRegionRect = nil
        }

        let visualScene: VisualScene?
        if !drawn.isEmpty || wantMarks {
            visualScene = try? await desktop.visualScene(target, windowId: focused, normalizedRect: windowRegionRect)
        } else {
            visualScene = nil
        }
        let canvasScene: CanvasScene?
        if overlay == .canvas && activeCanvas == nil {
            do {
                canvasScene = try await desktop.canvasScene(target, windowId: focused, normalizedRect: windowRegionRect)
            } catch let DesktopError.permissionMissing(detail) {
                throw DesktopError.permissionMissing(detail)
            } catch {
                canvasScene = nil
            }
        } else {
            canvasScene = nil
        }

        var probeLines: [String] = []
        if let comparePath = lookOpts.compare {
            if let focusedId = focused {
                let compareNorm = windowRegionRect ?? activeCanvas?.normalizedRect
                do {
                    let cmp = try await desktop.compareImage(
                        windowId: focusedId,
                        normalizedRect: compareNorm,
                        referencePath: comparePath,
                        keyFiles: Models.keyFiles()
                    )
                    probeLines.append(GoalPresentation.compareLine(cmp))
                } catch let DesktopError.permissionMissing(detail) {
                    throw DesktopError.permissionMissing(detail)
                } catch {
                    extraNotes.append("(compare unavailable: \(error))")
                }
            } else {
                extraNotes.append("(compare unavailable: no visible window)")
            }
        }
        if !lookOpts.probes.isEmpty {
            for spec in lookOpts.probes {
                let probeWindowId: UInt32? = spec.windowRef.flatMap { snap.window($0)?.windowId } ?? focused
                guard let wid = probeWindowId else {
                    probeLines.append("probe: \(spec.raw) (no window)")
                    continue
                }
                guard let normRect = Self.probeSamplingRect(spec, canvas: activeCanvas) else {
                    probeLines.append("probe: \(spec.raw) (no active canvas frame)")
                    continue
                }
                do {
                    if var sample = try await desktop.sampleColor(windowId: wid, normalizedRect: normRect) {
                        sample.location = spec.raw
                        probeLines.append(sample.summaryLine)
                    } else {
                        probeLines.append("probe: \(spec.raw) (unavailable)")
                    }
                } catch let DesktopError.permissionMissing(detail) {
                    throw DesktopError.permissionMissing(detail)
                } catch {
                    probeLines.append("probe: \(spec.raw) (error: \(error))")
                }
            }
        }

        let canvasToPersist: CanvasFrame? = (detectedNewCanvas || explicitCanvasDemand) ? activeCanvas : nil
        let canvasForRender: CanvasFrame? = (explicitCanvasDemand || detectedNewCanvas || topologyResult != nil) ? activeCanvas : nil
        let atlasHint: String? = engine.atlas?.advertise(for: target.bundleId ?? target.name)

        var blocks: [ContentBlock] = []
        var usedFindPath = false
        var shownRefs: Set<String> = []
        if let query = a["query"]?.string, !query.isEmpty {
            do {
                let client = try Models.client()
                Models.keepWarm()
                let full = ObservationRenderer.compact(tokenBudget: 6000).render(
                    snap, menu: try await desktop.menuIndex(target), language: TaskEngine.language,
                    visual: visualScene, canvas: canvasScene, under: under,
                    canvasFrame: canvasForRender, topology: topologyResult, atlasHint: atlasHint)
                let (answer, _) = try await ModelPlanner(client: client).answer(question: query, observation: full, sessionId: client.sessionId)
                blocks.append(.text("app: \(target.name)\nanswer: \(answer)"))
                if let canvasToPersist { engine.setCanvas(canvasToPersist, for: target) }
            } catch ModelError.keyMissing {
                // Zero-key fallback: return the rendered observation so the connected host can answer directly.
                let menu = a["menu"]?.bool == true ? (try? await desktop.menuIndex(target)) ?? [] : []
                let seen = ObservationRenderer.compact(tokenBudget: a["budget"]?.int ?? 3000).rendered(
                    snap, menu: menu, language: TaskEngine.language, visual: visualScene, canvas: canvasScene, under: under,
                    procedures: engine.procedures(for: target), canvasFrame: canvasForRender, topology: topologyResult, atlasHint: atlasHint)
                blocks.append(.text(seen.text + "\n(no model key configured for `query`: \"\(query)\" — answer directly from the observation above)"))
                shownRefs = seen.refs
                engine.noteShown(snap, refs: seen.refs, marks: seen.visualMarks, options: options, canvas: canvasToPersist)
            }
        } else if let needle = a["find"]?.string, !needle.trimmingCharacters(in: .whitespaces).isEmpty {
            // The caller is shown the lines that match: their refs are its to use, and the next `act` reports changes
            // against the app as it is now.
            usedFindPath = true
            let menu = (try? await desktop.menuIndex(target)) ?? []
            let found = ObservationRenderer.compact().rendered(snap, finding: needle, menu: menu, language: TaskEngine.language)
            blocks.append(.text(found.text))
            shownRefs = found.refs
            engine.noteShown(snap, refs: found.refs, options: options, canvas: canvasToPersist)
        } else {
            let menu = a["menu"]?.bool == true ? try await desktop.menuIndex(target) : []
            let seen = ObservationRenderer.compact(tokenBudget: a["budget"]?.int ?? 1500).rendered(
                snap, menu: menu, language: TaskEngine.language, visual: visualScene, canvas: canvasScene, under: under,
                procedures: engine.procedures(for: target), canvasFrame: canvasForRender, topology: topologyResult, atlasHint: atlasHint)
            blocks.append(.text(seen.text))
            shownRefs = seen.refs
            // What the caller sees here is what its refs name and what the next `act` reports changes against.
            engine.noteShown(snap, refs: seen.refs, marks: seen.visualMarks, options: options, canvas: canvasToPersist)
        }

        var supplementary: [String] = []
        if usedFindPath, let topologyResult {
            supplementary.append(contentsOf: GoalPresentation.topologyLines(topologyResult, frame: activeCanvas))
        }
        supplementary.append(contentsOf: probeLines)
        supplementary.append(contentsOf: extraNotes)

        // `overlay: "canvas"`, `probe`, `canvas_rect`, and `topology` stay text-only (0 vision tokens) unless
        // the caller explicitly asks for `image: true`, `region`, `zoom`, or a drawn overlay (`grid`, `marks`, `canvas+grid`).
        let wantImage = a["image"]?.bool ?? (windowRegionRect != nil || lookOpts.zoom != nil || (overlay.map { $0 != .none && $0 != .canvas } ?? false))
        var attachedJPEG: Data?
        if wantImage {
            let effectiveOverlay: VisualOverlay = overlay ?? (!drawn.isEmpty ? .grid : .none)
            do {
                var cap: CapturedImage
                let appliedRegion: ScreenRect?
                if let zoom = lookOpts.zoom {
                    let cropRect = windowRegionRect ?? activeCanvas?.normalizedRect ?? ScreenRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
                    let zoomed = try await desktop.captureRegionZoom(app: target, windowId: focused, normalizedRect: cropRect, zoom: zoom, maxSide: nil)
                    cap = zoomed.image
                    appliedRegion = zoomed.normalizedRect
                    let unzoomedCanvas = canvasRegionRect ?? activeCanvas.map { $0.canvasNormalized(fromWindowNormalizedRect: zoomed.normalizedRect) }
                    supplementary.append(GoalPresentation.zoomRegionHeader(windowRect: zoomed.normalizedRect, canvasRect: unzoomedCanvas, zoom: zoom))
                } else {
                    let captureTarget: CaptureTarget = if let windowRegionRect {
                        .windowRegion(target, windowId: focused, normalizedRect: windowRegionRect)
                    } else {
                        .window(target, windowId: focused)
                    }
                    cap = try await desktop.capture(captureTarget)
                    appliedRegion = windowRegionRect
                    if let windowRegionRect, canvasRegionRect != nil {
                        supplementary.append(GoalPresentation.zoomRegionHeader(windowRect: windowRegionRect, canvasRect: canvasRegionRect, zoom: nil))
                    }
                }
                if effectiveOverlay != .none {
                    let unlabeledForOverlay: [UIElement]
                    if effectiveOverlay == .marks || effectiveOverlay == .gridAndMarks {
                        let capturedWindowRef = focusedWindow?.ref
                        unlabeledForOverlay = snap.elements.filter { el in
                            guard shownRefs.contains(el.ref),
                                  MacDesktop.isCompactUnlabeledControl(el) else { return false }
                            if let capturedWindowRef, let wRef = el.windowRef, wRef != capturedWindowRef { return false }
                            return true
                        }
                    } else {
                        unlabeledForOverlay = []
                    }
                    cap = desktop.renderOverlay(cap, overlay: effectiveOverlay, marks: visualScene?.marks ?? [],
                                                normalizedRegion: appliedRegion, canvasFrame: activeCanvas,
                                                unlabeledElements: unlabeledForOverlay)
                }
                attachedJPEG = try encodeWindowJPEG(cap)
            } catch let DesktopError.permissionMissing(detail) {
                if a["image"]?.bool == true { throw DesktopError.permissionMissing(detail) }
                supplementary.append("(no picture:\n\(permissionMissingResult(detail: detail).text))")
            } catch {
                // What was read is still worth having: an app without a window has nothing to picture.
                supplementary.append("(no picture: \(error))")
            }
        }

        if !supplementary.isEmpty {
            let extra = supplementary.joined(separator: "\n")
            if case .text(let existing) = blocks.first {
                blocks[0] = .text(existing + "\n" + extra)
            } else {
                blocks.append(.text(extra))
            }
        }
        if let attachedJPEG {
            blocks.append(.image(attachedJPEG, mimeType: "image/jpeg"))
        }
        return ToolResult(blocks)
    }

    private func ask(_ a: [String: JSONValue]) async throws -> ToolResult {
        let items = a["questions"]?.array ?? []
        guard !items.isEmpty else { return .text("give at least one question", isError: true) }
        var questions: [Question] = []
        for (i, item) in items.enumerated() {
            guard let q = item["question"]?.string else { return .text("question \(i + 1) has no text", isError: true) }
            let options = (item["options"]?.array ?? []).compactMap(\.string)
            switch item["kind"]?.string ?? "yes_no" {
            case "choice":
                guard options.count >= 2 else { return .text("choice question \(i + 1) needs at least two options", isError: true) }
                questions.append(.choice("q\(i + 1)", q, Dictionary(options.map { ($0, $0) }, uniquingKeysWith: { a, _ in a })))
            case "score":
                guard options.count >= 2 else { return .text("score question \(i + 1) needs at least two ordered levels", isError: true) }
                questions.append(Question(name: "q\(i + 1)", instructions: q, kind: .score(options)))
            default:
                questions.append(.yesNo("q\(i + 1)", q))
            }
        }
        let target = try await desktop.resolveApp(a["app"]?.string)
        if let refusal = AppAccess.refusal(target, safety: engine.safety) { return refusal }
        let client: OpenRouterClient?
        do {
            client = try Models.client()
        } catch ModelError.keyMissing {
            client = nil
        }
        let judge = JudgeFactory.makeJudge(remoteClient: client)
        guard let judge else {
            // Zero-key / local-only fallback: capture the focused window locally and hand the JPEG + formatted questions back to the host.
            let jpeg = try await windowJPEG(target, maxSide: 1024)
            var lines = ["app: \(target.name) (no vision judge configured — returning window image so you can answer directly):"]
            for (i, q) in questions.enumerated() {
                switch q.kind {
                case .yesNo: lines.append("  \(i + 1). [yes/no] \(q.instructions)")
                case .choice(let opts): lines.append("  \(i + 1). [choice: \(opts.keys.sorted().joined(separator: " | "))] \(q.instructions)")
                case .score(let levels): lines.append("  \(i + 1). [score: \(levels.joined(separator: " → "))] \(q.instructions)")
                }
            }
            return ToolResult([.text(lines.joined(separator: "\n")), .image(jpeg, mimeType: "image/jpeg")])
        }
        if DecisionScreenChecker.remoteImagesDisabled && !(judge is LocalFoundationJudge) {
            return .text("error: remote images are disabled by RCU_NO_REMOTE_IMAGES; use `look` to read the app as text", isError: true)
        }
        if client != nil { Models.keepWarm() }
        let jpeg = try await windowJPEG(target, maxSide: 1024)
        let verdict = try await judge.decide(state: [.text("Screenshot of the \(target.name) window."), .jpeg(jpeg)],
                                             questions: questions, sessionId: client?.sessionId ?? "rcu")
        var lines: [String] = []
        for q in questions {
            switch verdict.answers[q.name] {
            case .yesNo(let p): lines.append("\(q.instructions) → \(p >= 0.5 ? "yes" : "no") (p(yes)=\(String(format: "%.2f", p)))")
            case .choice(let c, let probs, _): lines.append("\(q.instructions) → \(c) (p=\(String(format: "%.2f", probs[c] ?? 0)))")
            case .score(let s, _, let conf): lines.append("\(q.instructions) → \(String(format: "%.2f", s)) (confidence \(String(format: "%.2f", conf)))")
            case nil: lines.append("\(q.instructions) → no answer")
            }
        }
        lines.append("(visual answers can be wrong about fine detail; prefer `look` for text, values and formatting)")
        return .text(lines.joined(separator: "\n"))
    }

    private func decomposeImage(_ a: [String: JSONValue]) async throws -> ToolResult {
        guard let path = a["path"]?.string, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .text("error: `path` is required", isError: true)
        }
        let mode: ReferenceDecomposer.Mode
        if let rawMode = a["mode"]?.string {
            guard let parsed = ReferenceDecomposer.Mode(rawValue: rawMode.lowercased()) else {
                return .text("error: `mode` must be lineart or contours", isError: true)
            }
            mode = parsed
        } else {
            mode = .lineart
        }
        let maxColors = a["max_colors"]?.int ?? 10
        let maxStrokes = a["max_strokes"]?.int ?? 120
        let minArea = a["min_area"]?.number ?? 0.002
        let keyFiles = Models.keyFiles()

        do {
            let (raw, preview) = try await Task.detached(priority: .userInitiated) {
                try ReferenceDecomposer.decompose(
                    imagePath: path,
                    mode: mode,
                    maxColors: maxColors,
                    maxStrokes: maxStrokes,
                    minArea: minArea,
                    keyFiles: keyFiles
                )
            }.value
            let id = StrokeBank.shared.store(raw)
            let stored = StrokeBank.shared.get(id) ?? raw
            var blocks: [ContentBlock] = [.text(stored.manifest)]
            if let preview {
                blocks.append(.image(preview, mimeType: "image/jpeg"))
            }
            let structured: JSONValue = [
                "id": .string(stored.id),
                "width": .number(Double(stored.width)),
                "height": .number(Double(stored.height)),
                "mode": .string(stored.mode),
                "ink_strokes": .number(Double(stored.inkStrokes.count)),
                "layers": .number(Double(stored.layers.count)),
                "manifest": .string(stored.manifest),
            ]
            return ToolResult(blocks, isError: false, structured: structured)
        } catch {
            return .text("error: decompose_image failed: \(error)", isError: true)
        }
    }

    /// A JPEG of the app's window (the focused one unless `windowId` names another), at most about 1.2 megapixels.
    private func windowJPEG(_ app: AppRef, windowId: UInt32? = nil, maxSide: Int? = nil) async throws -> Data {
        let id: UInt32?
        if let windowId { id = windowId } else { id = await focusedWindowId(app) }
        let cap = try await desktop.capture(.window(app, windowId: id))
        return try encodeWindowJPEG(cap, maxSide: maxSide)
    }

    private func encodeWindowJPEG(_ cap: CapturedImage, maxSide: Int? = nil) throws -> Data {
        let scale = min(1, (1_200_000 / Double(max(1, cap.width * cap.height))).squareRoot())
        let side = maxSide ?? Int(Double(max(cap.width, cap.height)) * scale)
        return try desktop.encodeJPEG(cap, maxSide: side, quality: 0.8)
    }
}
