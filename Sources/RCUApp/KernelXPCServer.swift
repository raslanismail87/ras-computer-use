import Darwin
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

/// Isolated per-session tool executor owned by `RCU.app`.
/// Shares hardware/OS services (`MacDesktop`, `DesktopLease`, `AppAtlas`, `SkillMemory`, `InterruptMonitor`, `Stage`)
/// across clients while isolating `ShownStates`, `StrokeBank`, `OperationRegistry` scopes, `PrivacyPolicy`, and
/// `AttentionPolicy` strictly per immutable session incarnation.
final class KernelToolExecutor: @unchecked Sendable {
    let desktop: MacDesktop
    let lease: DesktopLease
    let sessions: SessionManager
    let interruptMonitor: InterruptMonitor
    let atlas: AppAtlas
    let memory: SkillMemory
    let privacyCeiling: PrivacyPolicy
    let onActivityChanged: @Sendable (String?) -> Void

    private struct SessionDrainKey: Hashable, Sendable {
        let owner: String
        let sessionId: String
    }

    enum CloseAction {
        case alreadyIdle
        case awaitTask(Task<Bool, Never>, changed: Bool)
    }

    private let lock = NSLock()
    private var cachedClients: [String: OpenRouterClient] = [:]
    private var engines: [UUID: TaskEngine] = [:]
    /// Server-wide drain and unquiesced-scope state keyed by authenticated peer identity + `sessionId` so a
    /// reconnect after a timed-out `stop()` proves quiescence of the original connection's scopes (R5-08).
    private let drainLock = NSLock()
    private var activeClientIdsByOwner: [String: Set<String>] = [:]
    private var drainingSessions: [SessionDrainKey: Task<Bool, Never>] = [:]
    private var unquiescedScopes: [SessionDrainKey: Set<String>] = [:]

    private static let unsupportedXPCLLookKeys: [String] = [
        "find", "query", "compare", "probe", "topology", "region", "zoom", "canvas_rect", "under", "focused_only",
    ]

    init(desktop: MacDesktop = MacDesktop(protectedKeyFilesProvider: { Secrets.keyFiles() }, allowReferenceImageReads: false),
         sessions: SessionManager,
         interruptMonitor: InterruptMonitor,
         privacyCeiling: PrivacyPolicy,
         onActivityChanged: @escaping @Sendable (String?) -> Void) {
        self.desktop = desktop
        self.lease = DesktopLease(systemLock: CrossProcessDesktopLock.shared)
        self.sessions = sessions
        self.interruptMonitor = interruptMonitor
        self.atlas = AppAtlas(directory: AppAtlas.defaultDirectory)
        self.memory = SkillMemory(directory: SkillMemory.defaultDirectory)
        self.privacyCeiling = privacyCeiling
        self.onActivityChanged = onActivityChanged
        self.sessions.onSessionClosed = { [weak self] session in
            self?.dropEngine(incarnation: session.incarnation)
        }
    }

    func registerClient(owner: String, clientId: String) {
        drainLock.withLock {
            _ = activeClientIdsByOwner[owner, default: []].insert(clientId)
        }
    }

    /// Removes `scope` from `unquiescedScopes` as soon as `OperationRegistry` reports the scope idle.
    /// Must be called strictly OUTSIDE `drainLock` because `onScopeIdle` may invoke synchronously when already idle.
    private func registerIdleCleanup(key: SessionDrainKey, scope: String) {
        OperationRegistry.shared.onScopeIdle(scope) { [weak self] in
            guard let self else { return }
            self.drainLock.withLock {
                self.unquiescedScopes[key]?.remove(scope)
                if self.unquiescedScopes[key]?.isEmpty == true {
                    self.unquiescedScopes.removeValue(forKey: key)
                }
            }
        }
    }

    func disconnectClient(owner: String, clientId: String, reason: String) {
        let newlyTracked: [(SessionDrainKey, String)] = drainLock.withLock {
            let closed = sessions.disconnectClient(clientId, reason: reason)
            activeClientIdsByOwner[owner]?.remove(clientId)
            if activeClientIdsByOwner[owner]?.isEmpty == true {
                activeClientIdsByOwner.removeValue(forKey: owner)
            }
            var tracked: [(SessionDrainKey, String)] = []
            for s in closed {
                let key = SessionDrainKey(owner: owner, sessionId: s.sessionId)
                if unquiescedScopes[key, default: []].insert(s.scope).inserted {
                    tracked.append((key, s.scope))
                }
            }
            return tracked
        }
        // Reclaim disconnected scopes strictly on actual `OperationRegistry` idle notification (R6-08).
        for (key, scope) in newlyTracked {
            registerIdleCleanup(key: key, scope: scope)
        }
    }

    func admitSession(owner: String, clientId: String, sessionId: String, label: String,
                      privacy: PrivacyPolicy, attention: AttentionPolicy,
                      noRemoteImages: Bool) -> SessionManager.Session? {
        let key = SessionDrainKey(owner: owner, sessionId: sessionId)
        return drainLock.withLock {
            if drainingSessions[key] != nil || !(unquiescedScopes[key]?.isEmpty ?? true) {
                return nil
            }
            return sessions.session(
                clientId: clientId,
                sessionId: sessionId,
                label: label,
                privacy: privacy,
                attention: attention,
                noRemoteImages: noRemoteImages
            )
        }
    }

    func closeAndDrainSession(owner: String, clientId: String, sessionId: String, timeoutMs: Int) -> CloseAction {
        let key = SessionDrainKey(owner: owner, sessionId: sessionId)
        let clampedMs = max(50, min(10_000, timeoutMs))
        let (action, newlyTracked): (CloseAction, [String]) = drainLock.withLock {
            var changed = false
            var insertedScopes: [String] = []
            // Close across all live connection IDs owned by the same authenticated process so a reconnect cannot
            // miss a prior connection whose asynchronous `invalidationHandler` has not fired yet (R5-08).
            let candidateClients = (activeClientIdsByOwner[owner] ?? []).union([clientId])
            for cid in candidateClients {
                if let closed = sessions.closeSession(clientId: cid, sessionId: sessionId) {
                    if unquiescedScopes[key, default: []].insert(closed.scope).inserted {
                        insertedScopes.append(closed.scope)
                    }
                    changed = true
                }
            }
            if let existing = drainingSessions[key] {
                return (.awaitTask(existing, changed: changed), insertedScopes)
            }
            guard !(unquiescedScopes[key]?.isEmpty ?? true) else {
                return (.alreadyIdle, insertedScopes)
            }
            let deadline = DispatchTime.now().uptimeNanoseconds &+ UInt64(clampedMs) * 1_000_000
            let task = Task<Bool, Never> { [weak self] in
                guard let self else { return false }
                while true {
                    let scopes = self.drainLock.withLock { Array(self.unquiescedScopes[key] ?? []) }
                    guard !scopes.isEmpty else {
                        _ = self.drainLock.withLock { self.drainingSessions.removeValue(forKey: key) }
                        return true
                    }
                    let nowNs = DispatchTime.now().uptimeNanoseconds
                    let remainingMs = deadline > nowNs ? Int((deadline - nowNs) / 1_000_000) : 0
                    if remainingMs <= 0 {
                        _ = self.drainLock.withLock { self.drainingSessions.removeValue(forKey: key) }
                        return false
                    }
                    var anyPending = false
                    for scope in scopes {
                        let sliceNow = DispatchTime.now().uptimeNanoseconds
                        let sliceMs = deadline > sliceNow ? max(1, Int((deadline - sliceNow) / 1_000_000)) : 1
                        let quiesced = await OperationRegistry.shared.waitForScopeIdle(scope, timeoutMs: sliceMs)
                        if quiesced {
                            self.drainLock.withLock {
                                self.unquiescedScopes[key]?.remove(scope)
                                if self.unquiescedScopes[key]?.isEmpty == true {
                                    self.unquiescedScopes.removeValue(forKey: key)
                                }
                            }
                        } else {
                            anyPending = true
                        }
                    }
                    if anyPending {
                        _ = self.drainLock.withLock { self.drainingSessions.removeValue(forKey: key) }
                        return false
                    }
                }
            }
            drainingSessions[key] = task
            return (.awaitTask(task, changed: changed), insertedScopes)
        }
        // Attach event-driven idle cleanup for every retained scope, including explicit-close timeouts (R6-08).
        for scope in newlyTracked {
            registerIdleCleanup(key: key, scope: scope)
        }
        return action
    }

    private func modelClient(for policy: PrivacyPolicy) -> OpenRouterClient? {
        let effective = privacyCeiling.mostRestrictive(with: policy)
        // Skip constructing model clients when structural disclosure forbids planning/judging (R3-17).
        guard effective.disclosure == .full else { return nil }
        let isLocal = !effective.allowsRemoteInference
        if isLocal {
            guard OpenRouterClient.resolveLocalBaseURL().map(OpenRouterClient.isLoopback) == true else {
                return nil
            }
        }
        let cacheKey = "\(effective.inference.rawValue):\(effective.disclosure.rawValue)"
        func isCompatible(_ client: OpenRouterClient) -> Bool {
            guard client.disclosure == effective.disclosure else { return false }
            if isLocal {
                return client.isLocalOpenAI && !client.hasInceptionFallback
            }
            return true
        }
        if let cached = lock.withLock({ cachedClients[cacheKey] }), isCompatible(cached) {
            return cached
        }
        guard let created = try? OpenRouterClient.fromEnvironment(privacy: effective),
              isCompatible(created) else { return nil }
        return lock.withLock {
            if let existing = cachedClients[cacheKey], isCompatible(existing) { return existing }
            cachedClients[cacheKey] = created
            return created
        }
    }

    func engine(for session: SessionManager.Session) -> TaskEngine {
        if let existing = lock.withLock({ engines[session.incarnation] }) {
            return existing
        }
        let effective = privacyCeiling.mostRestrictive(with: session.privacy)
        // Construct client and TaskEngine outside `lock` so `modelClient` never re-enters `lock` (P0-01).
        let allowFull = effective.disclosure == .full
        let client = allowFull ? modelClient(for: effective) : nil
        let plannerClient = allowFull ? client : nil
        let allowVision = allowFull && (!session.noRemoteImages || client?.isLocalOpenAI == true)
        let judge = allowVision ? JudgeFactory.makeJudge(remoteClient: client) : nil
        let healer = JudgeFactory.makeHealer()
        let eng = TaskEngine(
            desktop: desktop,
            planner: plannerClient.map { ModelPlanner(client: $0) },
            grounder: judge.map { MarkGrounder(desktop: desktop, judge: $0, sessionId: session.sessionId) },
            checker: judge.map { DecisionScreenChecker(desktop: desktop, judge: $0, sessionId: session.sessionId) },
            memory: memory,
            renderer: .compact(),
            sessionId: session.sessionId,
            shown: session.shown,
            healer: healer,
            atlas: atlas,
            strokes: session.strokes
        )
        return lock.withLock {
            if session.isClosed { return eng }
            if let existing = engines[session.incarnation] { return existing }
            engines[session.incarnation] = eng
            return eng
        }
    }

    func dropEngine(incarnation: UUID) {
        _ = lock.withLock { engines.removeValue(forKey: incarnation) }
    }

    func call(session: SessionManager.Session, operation op: OperationContext,
              tool: String, arguments a: [String: JSONValue],
              progress: @escaping @Sendable (String) -> Void) async -> ToolResult {
        guard !session.isClosed, !op.signal.isRevoked else {
            return .text("error: \(op.signal.revocationReason ?? "session closed")", isError: true)
        }
        let eng = engine(for: session)
        let effectivePrivacy = privacyCeiling.mostRestrictive(with: session.privacy)
        StageHub.shared.setDisclosure(effectivePrivacy.disclosure)
        do {
            switch tool {
            case "do":
                var req = try GoalArguments.goal(a)
                req.privacy = effectivePrivacy
                if effectivePrivacy.disclosure == .structural {
                    return .text("error: `do` planning is disabled under structural disclosure policy", isError: true)
                }
                let finalReq = req
                return try await runExclusive(session: session, operation: op,
                                              appLabel: finalReq.app ?? "Desktop",
                                              foreground: finalReq.delivery == .foreground,
                                              attention: finalReq.attention, budget: finalReq.attentionBudget,
                                              onLeaseAcquired: { progress(RCUKernelConstants.leaseAcquiredMarker) }) {
                    let result = await eng.run(finalReq, progress: progress)
                    return GoalPresentation.toolResult(result, image: nil, visualDiff: nil)
                }

            case "act":
                if a["program"] == nil, a["program_file"] != nil && a["program_file"] != .null {
                    return .text("error: `program_file` must be read by the bridge process and forwarded as inline `program` text over XPC", isError: true)
                }
                if GoalArguments.imageMode(a) != .none {
                    return .text("error: `act(image:)` is not supported in RCU_KERNEL=app mode; use RCU_KERNEL=portable", isError: true)
                }
                let appQuery = a["app"]?.string
                let targetBundleId = (try? await desktop.resolveApp(appQuery))?.bundleId
                let macros = targetBundleId.map { atlas.macros(for: $0) } ?? []
                var parsed = try StrokeBank.$current.withValue(session.strokes) {
                    try GoalArguments.act(
                        a,
                        read: { _ in throw DesktopError.refused("file reads are disabled on the XPC kernel; pass inline text from the bridge") },
                        atlasMacros: macros,
                        targetBundleId: targetBundleId
                    )
                }
                parsed.request.privacy = effectivePrivacy
                if Self.containsVisualMatch(parsed.program) {
                    return .text("error: `visual_match` reference-file conditions are not supported in RCU_KERNEL=app mode (host-scoped file exclusion applies); use RCU_KERNEL=portable", isError: true)
                }
                let finalParsed = parsed
                return try await runExclusive(session: session, operation: op,
                                              appLabel: finalParsed.request.app ?? "Desktop",
                                              foreground: finalParsed.request.delivery == .foreground,
                                              attention: finalParsed.request.attention, budget: finalParsed.request.attentionBudget,
                                              onLeaseAcquired: { progress(RCUKernelConstants.leaseAcquiredMarker) }) {
                    let result = await eng.run(program: finalParsed.program, request: finalParsed.request, progress: progress)
                    return GoalPresentation.toolResult(result, image: nil, visualDiff: nil)
                }

            case "look":
                try op.signal.check()
                progress(RCUKernelConstants.leaseAcquiredMarker)
                return try await runLook(session: session, engine: eng, arguments: a)

            case "ask":
                try op.signal.check()
                progress(RCUKernelConstants.leaseAcquiredMarker)
                return .text("error: `ask` is not yet supported in RCU_KERNEL=app mode; use the default RCU_KERNEL=portable backend", isError: true)

            case "decompose_image":
                try op.signal.check()
                progress(RCUKernelConstants.leaseAcquiredMarker)
                return .text("error: `decompose_image` is not supported in RCU_KERNEL=app mode (host-scoped file exclusion applies); use RCU_KERNEL=portable", isError: true)

            default:
                return .text("error: unknown tool \(tool)", isError: true)
            }
        } catch let DesktopError.permissionMissing(detail) {
            let report = Permissions.report()
            return GoalPresentation.permissionMissing(
                detail: detail,
                hostName: report.host,
                hostBundlePath: Permissions.hostInfo().bundlePath,
                missingAccessibility: !report.accessibility || detail.lowercased().contains("accessibility"),
                missingScreenRecording: !report.screenRecording || detail.lowercased().contains("screen recording"),
                openedPane: nil
            )
        } catch {
            return .text("error: \(error)", isError: true)
        }
    }

    private func runExclusive(session: SessionManager.Session, operation op: OperationContext,
                              appLabel: String, foreground: Bool,
                              attention: AttentionPolicy?, budget: AttentionBudget?,
                              onLeaseAcquired: @escaping @Sendable () -> Void,
                              work: @Sendable () async throws -> ToolResult) async throws -> ToolResult {
        try op.signal.check()
        guard !session.isClosed else { throw DesktopError.cancelled("session closed") }
        let scopedGate = AttentionGate.scoped(policy: session.attention.mostRestrictive(with: attention ?? .backgroundFirst),
                                              budget: budget, parent: op.attention)
        return try await lease.run(op) {
            onLeaseAcquired()
            return try await AttentionGate.$current.withValue(scopedGate) {
                interruptMonitor.setState(foreground ? .foregroundHID : .background)
                onActivityChanged(appLabel)
                defer {
                    interruptMonitor.setState(.idle)
                    onActivityChanged(nil)
                }
                return try await work()
            }
        }
    }

    private func runLook(session: SessionManager.Session, engine: TaskEngine, arguments a: [String: JSONValue]) async throws -> ToolResult {
        let unsupported = Self.unsupportedXPCLLookKeys.filter { key in
            guard let val = a[key], val != .null else { return false }
            if key == "focused_only", val == .bool(false) { return false }
            return true
        }
        if !unsupported.isEmpty {
            return .text("error: `look` option(s) \(unsupported.joined(separator: ", ")) are not supported in RCU_KERNEL=app mode; use RCU_KERNEL=portable", isError: true)
        }
        let imgMode = GoalArguments.imageMode(a)
        if imgMode != .none && imgMode != .full {
            return .text("error: `look` image mode `\(imgMode.rawValue)` is not supported in RCU_KERNEL=app mode; use RCU_KERNEL=portable", isError: true)
        }
        if let overlay = a["overlay"]?.string, overlay.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "none" {
            return .text("error: `look(overlay:)` is not supported in RCU_KERNEL=app mode; use RCU_KERNEL=portable", isError: true)
        }
        let need: ObservationRenderer.Projection?
        if let rawNeed = a["need"]?.string {
            guard let parsed = ObservationRenderer.parseNeed(rawNeed) else {
                return .text("error: invalid `need` \"\(rawNeed)\" (use controls, text, windows, menu, all)", isError: true)
            }
            need = parsed
        } else {
            need = nil
        }
        let target = try await desktop.resolveApp(a["app"]?.string)
        if let refusal = AppAccess.refusal(target, safety: engine.safety) { return refusal }
        let allWindows = a["all_windows"]?.bool ?? false
        let budget = max(200, min(12_000, a["budget"]?.int ?? 1_800))
        let skipTree = need != nil && !(need!.contains(.controls) || need!.contains(.text)) && a["overlay"] == nil && imgMode == .none
        // Match portable `LookToolHandler`: enumerate all windows by default, deep-walking all only when requested (R3-18).
        let snapOpts = skipTree
            ? SnapshotOptions(allWindows: true, maxElements: 0, maxDepth: 0, walkAllWindows: false)
            : SnapshotOptions(allWindows: true, walkAllWindows: allWindows)
        let snap = try await desktop.snapshot(target, options: snapOpts)
        let focusedWin = snap.windows.first(where: \.isFocused) ?? snap.windows.first
        let includeMenu = ((a["menu"]?.bool ?? false) || (need != nil && need != .all && need!.contains(.menu)))
            && (need?.contains(.menu) ?? true)
        let menu = includeMenu ? (try? await desktop.menuIndex(target)) ?? [] : []
        let wantMarks = a["overlay"]?.string?.lowercased().contains("mark") == true
        let visual: VisualScene? = wantMarks ? (try? await desktop.visualScene(target, windowId: focusedWin?.windowId, normalizedRect: nil)) : nil
        let renderer = ObservationRenderer.compact(tokenBudget: budget)
        let rendered = renderer.rendered(snap, menu: menu, language: TaskEngine.language, visual: visual, need: need)
        var blocks: [ContentBlock] = [.text(rendered.text)]
        if imgMode != .none {
            let cap = try await desktop.capture(.window(target, windowId: focusedWin?.windowId), maxSide: 1600)
            let jpeg = try desktop.encodeJPEG(cap, maxSide: 1600, quality: 0.85)
            blocks.append(.image(jpeg, mimeType: "image/jpeg"))
        }
        // Record shown refs only after image capture/encoding succeeds, and never persist `maxElements: 0` as the
        // execution snapshot option (P0-06, P1-07).
        let executionOpts = SnapshotOptions(allWindows: true, walkAllWindows: allWindows)
        session.shown.recordShown(snap, refs: rendered.refs, marks: rendered.visualMarks, options: executionOpts)
        return ToolResult(blocks, isError: false)
    }

    private static func containsVisualMatch(_ condition: Condition) -> Bool {
        switch condition {
        case .visualMatch: return true
        case .all(let cs), .any(let cs): return cs.contains(where: containsVisualMatch)
        case .not(let inner): return containsVisualMatch(inner)
        default: return false
        }
    }

    private static func containsVisualMatch(_ program: Program) -> Bool {
        if let done = program.doneWhen, containsVisualMatch(done) { return true }
        for h in program.handlers {
            if containsVisualMatch(h.when) { return true }
            if h.steps.contains(where: { s in
                (s.expect.map(containsVisualMatch) ?? false)
                    || (s.guardCondition.map(containsVisualMatch) ?? false)
                    || (s.branchSteps.map { containsVisualMatch(Program(steps: $0)) } ?? false)
            }) { return true }
        }
        return program.steps.contains { s in
            (s.expect.map(containsVisualMatch) ?? false)
                || (s.guardCondition.map(containsVisualMatch) ?? false)
                || (s.branchSteps.map { containsVisualMatch(Program(steps: $0)) } ?? false)
        }
    }

    private func runDecompose(session: SessionManager.Session, arguments a: [String: JSONValue]) async throws -> ToolResult {
        guard let path = a["path"]?.string, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .text("error: `path` is required", isError: true)
        }
        let mode = a["mode"]?.string.flatMap { ReferenceDecomposer.Mode(rawValue: $0.lowercased()) } ?? .lineart
        let maxColors = a["max_colors"]?.int ?? 10
        let maxStrokes = a["max_strokes"]?.int ?? 120
        let minArea = a["min_area"]?.number ?? 0.002
        let keyFiles = Secrets.keyFiles()
        let (raw, preview) = try await Task.detached(priority: .userInitiated) {
            try ReferenceDecomposer.decompose(imagePath: path, mode: mode, maxColors: maxColors,
                                              maxStrokes: maxStrokes, minArea: minArea, keyFiles: keyFiles)
        }.value
        let id = session.strokes.store(raw)
        let stored = session.strokes.get(id) ?? raw
        var blocks: [ContentBlock] = [.text(stored.manifest)]
        if let preview { blocks.append(.image(preview, mimeType: "image/jpeg")) }
        return ToolResult(blocks, isError: false, structured: [
            "id": .string(stored.id),
            "width": .number(Double(stored.width)),
            "height": .number(Double(stored.height)),
            "mode": .string(stored.mode),
            "ink_strokes": .number(Double(stored.inkStrokes.count)),
            "layers": .number(Double(stored.layers.count)),
            "manifest": .string(stored.manifest),
        ])
    }
}

/// Exported per-connection XPC service handler bound to a single authenticated `clientId` and process `ownerKey`.
final class KernelConnectionProxy: NSObject, RCUKernelXPC, @unchecked Sendable {
    private let ownerKey: String
    private let clientId: String
    private let clientLabel: String
    private weak var connection: NSXPCConnection?
    private let executor: KernelToolExecutor
    private let onSessionsChanged: @Sendable () -> Void

    init(ownerKey: String, clientId: String, clientLabel: String, connection: NSXPCConnection,
         executor: KernelToolExecutor, onSessionsChanged: @escaping @Sendable () -> Void) {
        self.ownerKey = ownerKey
        self.clientId = clientId
        self.clientLabel = clientLabel
        self.connection = connection
        self.executor = executor
        self.onSessionsChanged = onSessionsChanged
    }

    private func sendError(_ message: String, reply: (String) -> Void) {
        let wire = ToolResultWire(transportError: message)
        let text = (try? JSONEncoder().encode(wire)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        reply(text)
    }

    func ping(reply: @escaping (String) -> Void) {
        reply("\(RCUKernelConstants.protocolVersion):pid=\(getpid())")
    }

    func callTool(sessionId: String, callId: String, tool: String, argumentsJSON: String,
                  constraintsJSON: String, budgetMs: Int, reply: @escaping (String) -> Void) {
        guard !sessionId.isEmpty, sessionId.count <= 128, !callId.isEmpty, callId.count <= 128 else {
            sendError("invalid sessionId or callId", reply: reply)
            return
        }
        guard let constraintsData = constraintsJSON.data(using: .utf8),
              let constraints = try? JSONDecoder().decode(XPCConstraints.self, from: constraintsData) else {
            sendError("invalid or missing session constraints", reply: reply)
            return
        }
        let args: [String: JSONValue]
        if let data = argumentsJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
           case .object(let obj) = decoded {
            args = obj
        } else {
            sendError("invalid arguments JSON", reply: reply)
            return
        }
        if let problem = ToolCatalog.invalidArgument(tool, args) {
            sendError(problem, reply: reply)
            return
        }
        guard (100...GoalArguments.maxBudgetMs).contains(budgetMs) else {
            sendError("budgetMs \(budgetMs) out of range (100...\(GoalArguments.maxBudgetMs))", reply: reply)
            return
        }

        let effectivePrivacy = executor.privacyCeiling.mostRestrictive(with: constraints.privacy)
        let effectiveAttention = executor.sessions.ceilingAttention.mostRestrictive(with: constraints.attention)
        // Fence admission while any prior incarnation of `(ownerKey, sessionId)` is still draining or unquiesced (R4-10, R5-08).
        let sessionResult = executor.admitSession(
            owner: ownerKey,
            clientId: clientId,
            sessionId: sessionId,
            label: clientLabel,
            privacy: constraints.privacy,
            attention: constraints.attention,
            noRemoteImages: constraints.noRemoteImages
        )
        guard let session = sessionResult else {
            sendError("session '\(sessionId)' is still draining from a previous close; await closeSession or use a new sessionId", reply: reply)
            return
        }
        guard session.privacy == effectivePrivacy,
              session.attention == effectiveAttention,
              session.noRemoteImages == constraints.noRemoteImages else {
            sendError("session constraints do not match existing session", reply: reply)
            return
        }
        onSessionsChanged()

        // Reserve the operation synchronously at admission before spawning the unstructured task (P0-08, R2-04).
        // Use a server-generated UUID for `op.id` and a length-prefixed composite call key so repeated or crafted
        // caller IDs can never overwrite or collide with a live entry.
        let scopedCallId = OperationRegistry.makeCallKey(clientId: clientId, sessionId: sessionId, callId: callId)
        let op = OperationContext(id: "xpc-\(UUID().uuidString.lowercased())", attention: AttentionGate(policy: session.attention))
        if let denied = OperationRegistry.shared.reserve(op, scope: session.scope, callId: scopedCallId) {
            sendError(denied, reply: reply)
            return
        }

        let proxy = self
        let exec = executor
        nonisolated(unsafe) let safeReply = reply
        Task {
            defer { OperationRegistry.shared.release(op) }
            let result = await exec.call(session: session, operation: op, tool: tool, arguments: args) { msg in
                proxy.sendProgress(msg, callId: callId)
            }
            let wire = ToolResultWire(result: result)
            let text = (try? JSONEncoder().encode(wire)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            safeReply(text)
        }
    }

    private func sendProgress(_ msg: String, callId: String) {
        (connection?.remoteObjectProxy as? RCUKernelClientXPC)?.didEmitProgress(msg, forCallId: callId)
    }

    func cancelCall(sessionId: String, callId: String, reason: String, reply: @escaping (Bool) -> Void) {
        let scopedCallId = OperationRegistry.makeCallKey(clientId: clientId, sessionId: sessionId, callId: callId)
        reply(OperationRegistry.shared.revoke(callId: scopedCallId, reason: reason.isEmpty ? "cancelled" : reason))
    }

    func cancelSession(sessionId: String, reply: @escaping (Bool) -> Void) {
        reply(executor.sessions.cancelSession(clientId: clientId, sessionId: sessionId))
    }

    func closeSession(sessionId: String, timeoutMs: Int, reply: @escaping (Bool) -> Void) {
        let action = executor.closeAndDrainSession(owner: ownerKey, clientId: clientId, sessionId: sessionId, timeoutMs: timeoutMs)
        switch action {
        case .alreadyIdle:
            reply(true)
        case .awaitTask(let task, let changed):
            if changed { onSessionsChanged() }
            nonisolated(unsafe) let safeReply = reply
            Task {
                safeReply(await task.value)
            }
        }
    }
}

/// Authenticated Mach-service XPC listener hosted inside `RCU.app`.
final class KernelXPCServer: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener: NSXPCListener
    private let policy: PeerAuthenticator.Policy
    private let executor: KernelToolExecutor
    private let onSessionsChanged: @Sendable () -> Void

    init(serviceName: String = RCUKernelConstants.machServiceName,
         policy: PeerAuthenticator.Policy = PeerAuthenticator.Policy.matchingSelf(),
         executor: KernelToolExecutor,
         onSessionsChanged: @escaping @Sendable () -> Void) {
        self.listener = NSXPCListener(machServiceName: serviceName)
        self.policy = policy
        self.executor = executor
        self.onSessionsChanged = onSessionsChanged
        super.init()
        self.listener.delegate = self
    }

    func start() {
        listener.resume()
    }

    func stop() {
        listener.invalidate()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        let verdict = PeerAuthenticator.authenticate(newConnection, policy: policy)
        guard case .allowed(let peer) = verdict else {
            if case .denied(let reason) = verdict {
                Diagnostics.write("RCU.app: rejected XPC connection (pid \(newConnection.processIdentifier)): \(reason)\n")
            }
            return false
        }
        guard let ownerKey = Self.peerOwnerKey(peer) else {
            Diagnostics.write("RCU.app: rejected XPC connection (pid \(peer.pid)): unable to establish stable process identity\n")
            return false
        }
        let clientId = "pid\(peer.pid)-\(UUID().uuidString.prefix(6).lowercased())"
        let label = peer.signingIdentifier ?? "pid \(peer.pid)"
        executor.registerClient(owner: ownerKey, clientId: clientId)
        newConnection.exportedInterface = RCUKernelXPCInterfaces.server()
        newConnection.remoteObjectInterface = RCUKernelXPCInterfaces.client()
        newConnection.exportedObject = KernelConnectionProxy(
            ownerKey: ownerKey, clientId: clientId, clientLabel: label, connection: newConnection,
            executor: executor, onSessionsChanged: onSessionsChanged
        )
        let exec = executor
        let notify = onSessionsChanged
        newConnection.invalidationHandler = {
            exec.disconnectClient(owner: ownerKey, clientId: clientId, reason: "XPC peer disconnected")
            notify()
        }
        newConnection.resume()
        onSessionsChanged()
        return true
    }

    private static func peerOwnerKey(_ peer: PeerAuthenticator.VerifiedPeer) -> String? {
        let startMicros = processStartMicros(peer.pid)
        guard startMicros > 0 else {
            // Fail closed when a stable reconnect identity cannot be established (R6-01).
            return nil
        }
        return "uid:\(peer.uid)|asid:\(peer.auditSessionId)|pid:\(peer.pid)|start:\(startMicros)|id:\(peer.cdHash ?? peer.signingIdentifier ?? "")"
    }

    private static func processStartMicros(_ pid: pid_t) -> Int64 {
        guard pid > 0 else { return 0 }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        let tv = info.kp_proc.p_starttime
        return Int64(tv.tv_sec) * 1_000_000 + Int64(tv.tv_usec)
    }
}
