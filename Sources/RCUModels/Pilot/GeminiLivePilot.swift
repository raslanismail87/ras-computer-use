import Foundation
import RCUCore

/// Configuration for the primary Gemini 4 Live (`v1beta` `BidiGenerateContent`) stateful visual pilot adapter.
/// Follows the Gemini Live API contract: `v1beta` routing, `models/gemini-4-live`, `AUDIO` response modality +
/// `outputAudioTranscription` + `NON_BLOCKING` function declarations, `MINIMAL` (fast) or `LOW`/`MEDIUM`/`HIGH`
/// background reasoning (no `thinkingBudget`, no `XHIGH`, no `proactiveAudio: false`, no `enableAffectiveDialog`).
public struct GeminiLiveConfig: Equatable, Sendable {
    public enum ThinkingLevel: String, Equatable, Hashable, Codable, Sendable, CaseIterable {
        case minimal = "MINIMAL"
        case low = "LOW"
        case medium = "MEDIUM"
        case high = "HIGH"

        public var isBackgroundReasoning: Bool { self != .minimal }

        public static func parse(_ raw: String) -> ThinkingLevel? {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "minimal", "fast", "default": return .minimal
            case "low": return .low
            case "medium", "med": return .medium
            case "high": return .high
            default: return nil
            }
        }
    }

    public static let defaultModel = "gemini-4-live"
    public static let apiVersion = "v1beta"
    public static let defaultHost = "generativelanguage.googleapis.com"
    /// Gemini Live closes idle sockets at 120 s (WS 1008, no GoAway; Ping/Pong does not reset the timer).
    /// Reconnect proactively at 110 s.
    public static let defaultInactivityTimeoutSeconds: TimeInterval = 110

    public var model: String
    public var thinkingLevel: ThinkingLevel
    public var enableContextCompression: Bool
    public var enableSessionResumption: Bool
    public var enableProactiveVideo: Bool
    public var inactivityTimeoutSeconds: TimeInterval
    public var responseTimeoutSeconds: TimeInterval
    public var baseHost: String
    public var useEphemeralToken: Bool
    public var allowRemoteImages: Bool

    public init(model: String = Self.defaultModel,
                thinkingLevel: ThinkingLevel = .minimal,
                enableContextCompression: Bool = true,
                enableSessionResumption: Bool = true,
                enableProactiveVideo: Bool = false,
                inactivityTimeoutSeconds: TimeInterval = Self.defaultInactivityTimeoutSeconds,
                responseTimeoutSeconds: TimeInterval = 15,
                baseHost: String = Self.defaultHost,
                useEphemeralToken: Bool = false,
                allowRemoteImages: Bool = true) {
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.defaultModel : model
        self.thinkingLevel = thinkingLevel
        self.enableContextCompression = enableContextCompression
        self.enableSessionResumption = enableSessionResumption
        self.enableProactiveVideo = enableProactiveVideo
        self.inactivityTimeoutSeconds = max(5, min(118, inactivityTimeoutSeconds))
        self.responseTimeoutSeconds = max(0.05, responseTimeoutSeconds)
        self.baseHost = baseHost
        self.useEphemeralToken = useEphemeralToken
        self.allowRemoteImages = allowRemoteImages
    }

    /// Wire model resource name (`models/gemini-4-live`).
    public var resourceModelName: String {
        model.hasPrefix("models/") ? model : "models/\(model)"
    }

    /// Builds the `v1beta` `BidiGenerateContent` WebSocket URL. Never log or print the returned URL.
    public func endpointURL(credential: String) throws -> URL {
        let method = useEphemeralToken ? "BidiGenerateContentConstrained" : "BidiGenerateContent"
        let queryKey = useEphemeralToken ? "access_token" : "key"
        var comps = URLComponents()
        comps.scheme = "wss"
        comps.host = baseHost
        comps.path = "/ws/google.ai.generativelanguage.\(Self.apiVersion).GenerativeService.\(method)"
        comps.queryItems = [URLQueryItem(name: queryKey, value: credential)]
        guard let url = comps.url else {
            throw ModelError.unavailable("failed to construct Gemini Live WebSocket URL")
        }
        return url
    }
}

/// Primary `VisualPilotAdapter` backed by Gemini 4 Live over `v1beta` WebSockets.
public final class GeminiLivePilotAdapter: VisualPilotAdapter, @unchecked Sendable {
    public let provider: PilotProviderID = .gemini4Live
    public let capabilities: PilotCapabilities = .gemini4Live
    public let config: GeminiLiveConfig
    private let apiKey: String
    private let ceiling: PrivacyPolicy
    private let connector: any WebSocketConnector
    private let now: @Sendable () -> Date

    public init(apiKey: String, config: GeminiLiveConfig = GeminiLiveConfig(),
                ceiling: PrivacyPolicy = .full,
                connector: any WebSocketConnector = URLSessionWebSocketConnector(),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.apiKey = apiKey
        self.config = config
        self.ceiling = ceiling
        self.connector = connector
        self.now = now
    }

    public func isEligible(privacy: PrivacyPolicy) -> Bool {
        ceiling.mostRestrictive(with: privacy).allowsRemoteInference
    }

    public func openSession(goal: String, systemInstruction: String,
                            privacy: PrivacyPolicy, attention: AttentionPolicy) async throws -> any PilotSession {
        let effective = ceiling.mostRestrictive(with: privacy)
        guard effective.allowsRemoteInference else {
            throw ModelError.unavailable("Gemini 4 Live disabled by privacy policy (\(effective.inference.rawValue))")
        }
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelError.unavailable("GEMINI_API_KEY is empty")
        }
        let session = GeminiLivePilotSession(
            apiKey: apiKey,
            config: config,
            systemInstruction: systemInstruction,
            privacy: effective,
            connector: connector,
            now: now
        )
        try await session.connectAndSetup()
        return session
    }
}

/// Stateful `BidiGenerateContent` WebSocket session for Gemini 4 Live.
public actor GeminiLivePilotSession: PilotSession {
    public nonisolated let provider: PilotProviderID = .gemini4Live
    public nonisolated let capabilities: PilotCapabilities = .gemini4Live

    private let apiKey: String
    private let config: GeminiLiveConfig
    private var systemInstruction: String
    private let privacy: PrivacyPolicy
    private let connector: any WebSocketConnector
    private let now: @Sendable () -> Date

    private struct FrameBox: @unchecked Sendable {
        let dict: [String: Any]
        /// `nil` denotes a setup / pre-observation frame (so real `obsSeq == 0` is never a wildcard — R8-06).
        let obsSeq: UInt64?
        let intentRevision: UInt64?
        let turnGen: UInt64
    }

    /// Event-driven counter of frames already returned by `conn.receive()` and awaiting actor ingestion into
    /// `enqueueFrame`, so `step()` waits deterministically without polling or fixed sleeps (R4-19).
    private final class DeliveryBarrier: @unchecked Sendable {
        private final class Waiter: @unchecked Sendable {
            var cont: CheckedContinuation<Bool, Never>?
            var cancelled = false
        }

        private let lock = NSLock()
        private var inFlight = 0
        private var waiters: [Waiter] = []

        func begin() {
            lock.withLock { inFlight += 1 }
        }

        func end() {
            let ready: [CheckedContinuation<Bool, Never>] = lock.withLock {
                inFlight = max(0, inFlight - 1)
                guard inFlight == 0 else { return [] }
                let drained = waiters
                waiters.removeAll()
                return drained.compactMap { w in
                    defer { w.cont = nil }
                    return w.cont
                }
            }
            for w in ready { w.resume(returning: true) }
        }

        private func waitIdleCancellable() async throws {
            let waiter = Waiter()
            let ok = await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                    let immediate: Bool? = lock.withLock {
                        if inFlight == 0 { return true }
                        if waiter.cancelled { return false }
                        waiter.cont = c
                        waiters.append(waiter)
                        return nil
                    }
                    if let immediate { c.resume(returning: immediate) }
                }
            } onCancel: {
                let c: CheckedContinuation<Bool, Never>? = lock.withLock {
                    waiter.cancelled = true
                    defer { waiter.cont = nil }
                    return waiter.cont
                }
                c?.resume(returning: false)
            }
            if !ok { throw CancellationError() }
        }

        func waitIdle(deadline: Date) async throws {
            try Task.checkCancellation()
            let rem = deadline.timeIntervalSinceNow
            guard rem > 0 else { throw ModelError.unavailable("Gemini Live response timed out") }
            if lock.withLock({ inFlight == 0 }) { return }
            let ns = Deadline.clampedNanoseconds(ms: max(10, Int((rem * 1000.0).rounded(.up))), maxMs: 600_000)
            try await Deadline.raceThrowing(
                nanoseconds: ns,
                timeoutError: ModelError.unavailable("Gemini Live response timed out")
            ) {
                try await self.waitIdleCancellable()
            }
        }

        func reset() {
            let ready: [CheckedContinuation<Bool, Never>] = lock.withLock {
                inFlight = 0
                let drained = waiters
                waiters.removeAll()
                return drained.compactMap { w in
                    defer { w.cont = nil }
                    return w.cont
                }
            }
            for w in ready { w.resume(returning: true) }
        }
    }

    private final class TurnWaiter: @unchecked Sendable {
        let lock = NSLock()
        var cont: CheckedContinuation<Bool, Never>?
        var cancelled = false
    }

    private static let maxInboxFrames = 256
    private static let structuralAckStatuses: Set<String> = [
        "ok", "succeeded", "completed", "failed", "error", "cancelled", "rejected", "timeout", "needs_help", "needs_confirmation",
    ]
    private static let structuralErrorCodes: Set<String> = [
        "timeout", "cancelled", "refused", "not_found", "permission_denied", "invalid_argument",
        "ambiguous", "not_delivered", "unverified", "policy_blocked", "unavailable", "internal_error",
    ]
    private static let structuralUintRegex = try! NSRegularExpression(pattern: #"^\d{1,12}$"#)

    private var connection: (any WebSocketConnection)?
    private var receiveTask: Task<Void, Never>?
    private var receiveGeneration: UInt64 = 0
    private let deliveryBarrier = DeliveryBarrier()
    private var inbox: [Result<FrameBox, any Error>] = []
    private var inboxWaiter: (id: UInt64, cont: CheckedContinuation<Result<FrameBox, any Error>, Never>)?
    private var nextWaiterId: UInt64 = 0
    private static let maxRetiredStructuralIds = 1_024
    private var activeObsSeq: UInt64?
    private var activeIntentRevision: UInt64?
    private var activeTurnGen: UInt64 = 0
    private var serverTurnComplete = true
    private var toolCallDisclosures: [String: (connGen: UInt64, disclosure: DisclosurePolicy)] = [:]
    /// Structural call IDs whose connection closed before acknowledgement; retained across reconnects so
    /// provider ID reuse on a later full-disclosure socket can never downgrade an ambiguous ack (R7-08).
    private var retiredStructuralCallIds: Set<String> = []
    private var retiredStructuralOverflow = false
    private var stepInFlight = false
    private var stepWaiters: [TurnWaiter] = []
    private var lastDisclosure: DisclosurePolicy
    private var cancelledToolCallIds: Set<String> = []
    private var closed = false
    private var lastClientMessageAt: Date?
    private(set) public var resumptionHandle: String?
    private(set) public var goAwayTimeLeft: String?
    private var reconnectBeforeNextTurn = false
    private var queuedResponses: [(obsSeq: UInt64, intentRevision: UInt64, response: PilotResponse)] = []

    init(apiKey: String, config: GeminiLiveConfig, systemInstruction: String,
         privacy: PrivacyPolicy, connector: any WebSocketConnector,
         now: @escaping @Sendable () -> Date) {
        self.apiKey = apiKey
        self.config = config
        self.systemInstruction = systemInstruction
        self.privacy = privacy
        self.lastDisclosure = privacy.disclosure
        self.connector = connector
        self.now = now
    }

    public var isConnected: Bool { connection != nil && !closed }

    func connectAndSetup(deadline overrideDeadline: Date? = nil) async throws {
        guard !closed else { throw ModelError.unavailable("Gemini Live session is closed") }
        let setupDeadline = overrideDeadline ?? Date().addingTimeInterval(config.responseTimeoutSeconds)
        let url = try config.endpointURL(credential: apiKey)
        let conn: any WebSocketConnection
        do {
            let rem = setupDeadline.timeIntervalSinceNow
            guard rem > 0 else { throw ModelError.unavailable("Gemini Live connect timed out") }
            let connectNs = Deadline.clampedNanoseconds(ms: max(10, Int((rem * 1000.0).rounded(.up))), maxMs: 600_000)
            let connectorRef = self.connector
            conn = try await Deadline.raceThrowing(
                nanoseconds: connectNs,
                timeoutError: ModelError.unavailable("Gemini Live connect timed out")
            ) {
                try await connectorRef.connect(url: url)
            }
        } catch let err as ModelError {
            throw err
        } catch {
            throw ModelError.unavailable("Gemini Live connect failed: \(redact("\(error)"))")
        }
        self.connection = conn
        self.reconnectBeforeNextTurn = false
        self.goAwayTimeLeft = nil
        startReceiveLoop(for: conn)

        let setup = Self.buildSetupPayload(config: config, systemInstruction: systemInstruction, resumptionHandle: resumptionHandle)
        do {
            try await sendJSON(setup, over: conn, deadline: setupDeadline)
            // Wait for `setupComplete` before sending post-setup turns, bounded by `responseTimeoutSeconds`.
            while true {
                let remaining = setupDeadline.timeIntervalSinceNow
                guard remaining > 0 else {
                    throw ModelError.unavailable("Gemini Live setup timed out")
                }
                let msg = try await receiveJSON(over: conn, timeoutSeconds: remaining).dict
                if msg["setupComplete"] != nil {
                    lastClientMessageAt = now()
                    return
                }
                if let err = msg["error"] as? [String: Any] {
                    let text = err["message"] as? String ?? "setup rejected"
                    throw ModelError.unavailable("Gemini Live setup error: \(redact(text))")
                }
            }
        } catch let err as ModelError {
            await dropConnection()
            throw err
        } catch {
            await dropConnection()
            throw ModelError.unavailable("Gemini Live setup failed: \(redact("\(error)"))")
        }
    }

    private func waitForTurnSlot() async throws {
        guard stepInFlight else { return }
        let waiter = TurnWaiter()
        let ok = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                if !self.stepInFlight || self.closed {
                    c.resume(returning: true)
                    return
                }
                let alreadyCancelled: Bool = waiter.lock.withLock {
                    if waiter.cancelled { return true }
                    waiter.cont = c
                    return false
                }
                if alreadyCancelled {
                    c.resume(returning: false)
                } else {
                    self.stepWaiters.append(waiter)
                }
            }
        } onCancel: {
            let c: CheckedContinuation<Bool, Never>? = waiter.lock.withLock {
                waiter.cancelled = true
                defer { waiter.cont = nil }
                return waiter.cont
            }
            c?.resume(returning: false)
        }
        if !ok { throw CancellationError() }
    }

    private func acquireTurn(deadline: Date) async throws {
        try Task.checkCancellation()
        guard deadline.timeIntervalSinceNow > 0 else { throw ModelError.unavailable("Gemini Live response timed out") }
        var acquired = false
        var waited = false
        defer {
            // If an awakened waiter cancels or expires before claiming `stepInFlight`, pass the wakeup
            // to the next queued caller so it is never stranded while the turn is free (R7-10).
            if !acquired && waited && !stepInFlight && !closed {
                wakeNextTurnWaiter()
            }
        }
        while stepInFlight {
            if closed { throw ModelError.unavailable("Gemini Live session is closed") }
            try Task.checkCancellation()
            let rem = deadline.timeIntervalSinceNow
            guard rem > 0 else { throw ModelError.unavailable("Gemini Live response timed out") }
            let ns = Deadline.clampedNanoseconds(ms: max(10, Int((rem * 1000.0).rounded(.up))), maxMs: 600_000)
            waited = true
            try await Deadline.raceThrowing(
                nanoseconds: ns,
                timeoutError: ModelError.unavailable("Gemini Live response timed out")
            ) {
                try await self.waitForTurnSlot()
            }
        }
        try Task.checkCancellation()
        guard deadline.timeIntervalSinceNow > 0 else { throw ModelError.unavailable("Gemini Live response timed out") }
        if closed { throw ModelError.unavailable("Gemini Live session is closed") }
        stepInFlight = true
        acquired = true
    }

    private func wakeNextTurnWaiter() {
        while !stepWaiters.isEmpty {
            let waiter = stepWaiters.removeFirst()
            let c: CheckedContinuation<Bool, Never>? = waiter.lock.withLock {
                defer { waiter.cont = nil }
                return waiter.cont
            }
            if let c {
                c.resume(returning: true)
                return
            }
        }
    }

    private func releaseTurn() {
        stepInFlight = false
        wakeNextTurnWaiter()
    }

    public func step(bundle: ObservationBundle) async throws -> PilotResponse {
        let started = now()
        let budgetSeconds = Double(max(50, bundle.remainingMs)) / 1000.0
        // Single absolute deadline covering turn acquisition, barrier flush, setup, sends, and receive loop (R2-34, R5-16).
        let turnDeadline = Date().addingTimeInterval(min(config.responseTimeoutSeconds, budgetSeconds))
        // Serialize turns so concurrent callers cannot interleave frames across observations (R4-19).
        try await acquireTurn(deadline: turnDeadline)
        defer { releaseTurn() }
        guard !closed else { throw ModelError.unavailable("Gemini Live session is closed") }
        let initialPrivacy = privacy.mostRestrictive(with: bundle.privacy)
        guard initialPrivacy.allowsRemoteInference else {
            throw ModelError.unavailable("Gemini 4 Live blocked by local_only privacy policy")
        }
        lastDisclosure = initialPrivacy.disclosure
        // Flush any frame already delivered by `conn.receive()` before inspecting queued same-observation calls (R4-19).
        if !queuedResponses.isEmpty {
            await Task.yield()
            try await deliveryBarrier.waitIdle(deadline: turnDeadline)
        }
        // Drop queued tool calls from an earlier observation sequence or cancelled IDs (R2-35, R3-25).
        queuedResponses.removeAll { item in
            guard let cid = Self.toolCallId(of: item.response) else { return false }
            return cancelledToolCallIds.contains(cid)
        }
        // Check cancellation and deadline unconditionally before dequeuing a cached response (R6-14).
        try Task.checkCancellation()
        guard turnDeadline.timeIntervalSinceNow > 0 else {
            throw ModelError.unavailable("Gemini Live response timed out")
        }
        if let first = queuedResponses.first {
            if first.obsSeq == bundle.obsSeq && first.intentRevision == bundle.intentRevision {
                return queuedResponses.removeFirst().response
            }
            queuedResponses.removeAll(keepingCapacity: false)
        }

        // Discard leftover buffered data frames from a completed/superseded earlier observation or intent revision
        // before starting a new turn (R5-17, R7-11).
        try await deliveryBarrier.waitIdle(deadline: turnDeadline)
        let contextChanged = activeObsSeq != nil
            && (bundle.obsSeq != activeObsSeq || bundle.intentRevision != activeIntentRevision)
        if contextChanged {
            let priorGen = activeTurnGen
            var sawPriorTurnComplete = serverTurnComplete
            inbox.removeAll { item in
                guard case .success(let box) = item else { return false }
                let matchesPrior = (box.obsSeq == nil || (box.obsSeq == activeObsSeq && box.intentRevision == activeIntentRevision))
                    && box.turnGen == priorGen
                if matchesPrior {
                    if let sc = box.dict["serverContent"] as? [String: Any], self.isServerTurnIdle(sc) {
                        sawPriorTurnComplete = true
                    } else if box.dict["toolCall"] != nil {
                        sawPriorTurnComplete = false
                    }
                }
                let stale = box.obsSeq == nil
                    || box.obsSeq != bundle.obsSeq
                    || box.intentRevision != bundle.intentRevision
                    || box.turnGen != priorGen
                if stale, let resumption = box.dict["sessionResumptionUpdate"] as? [String: Any],
                   resumption["resumable"] as? Bool == true,
                   let handle = resumption["newHandle"] as? String, !handle.isEmpty {
                    self.resumptionHandle = handle
                }
                if stale, let goAway = box.dict["goAway"] as? [String: Any] {
                    self.goAwayTimeLeft = goAway["timeLeft"] as? String
                    self.reconnectBeforeNextTurn = true
                }
                return stale
            }
            serverTurnComplete = sawPriorTurnComplete
            queuedResponses.removeAll(keepingCapacity: false)
            activeTurnGen &+= 1
            // `BidiGenerateContent` carries no client `(obsSeq, intentRevision)` correlation on server `toolCall`
            // frames: if the prior server turn did not finish (`turnComplete`/`IDLE`), reconnect before sending
            // a new observation or intent revision so late prior-turn replies cannot be misattributed (R6-15, R7-11).
            if !serverTurnComplete {
                reconnectBeforeNextTurn = true
            }
        }
        activeObsSeq = bundle.obsSeq
        activeIntentRevision = bundle.intentRevision

        // Proactively close & reconnect on GoAway or before the server's 120 s inactivity timeout (WS 1008).
        if let last = lastClientMessageAt, now().timeIntervalSince(last) >= config.inactivityTimeoutSeconds {
            reconnectBeforeNextTurn = true
        }
        if connection == nil || reconnectBeforeNextTurn {
            await dropConnection()
            try await connectAndSetup(deadline: turnDeadline)
            // Restore active observation and intent identity after reconnect (`dropConnection` resets them to 0 — R5-17, R7-11).
            activeObsSeq = bundle.obsSeq
            activeIntentRevision = bundle.intentRevision
        }
        let myObsSeq = bundle.obsSeq
        let myIntentRev = bundle.intentRevision
        var myTurnGen = activeTurnGen
        guard let conn = connection else {
            throw ModelError.unavailable("Gemini Live connection unavailable")
        }

        let effectivePrivacy = privacy.mostRestrictive(with: bundle.privacy)
        lastDisclosure = effectivePrivacy.disclosure
        var scopedBundle = bundle
        scopedBundle.privacy = effectivePrivacy
        let allowImages = config.allowRemoteImages && effectivePrivacy.disclosure == .full
        let safeBundle = scopedBundle.redactedForOutbound(allowImages: allowImages)

        // Stream keyframes/crops via `realtimeInput.video` (never the deprecated `media` key).
        for image in safeBundle.images {
            let framePayload: [String: Any] = [
                "realtimeInput": [
                    "video": [
                        "data": image.data.base64EncodedString(),
                        "mimeType": image.mimeType,
                    ],
                ],
            ]
            try await sendJSON(framePayload, over: conn, deadline: turnDeadline)
        }

        // Send the sequence-stamped observation prompt as an explicit `user` clientContent turn.
        let turnPayload: [String: Any] = [
            "clientContent": [
                "turns": [[
                    "role": "user",
                    "parts": [["text": safeBundle.formattedPrompt()]],
                ]],
                "turnComplete": true,
            ],
        ]
        try await sendJSON(turnPayload, over: conn, deadline: turnDeadline)
        serverTurnComplete = false

        var textParts: [String] = []
        var transcriptParts: [String] = []
        var latestUsage = PilotUsage(model: config.model, latencyMs: 0)

        while true {
            let remaining = turnDeadline.timeIntervalSinceNow
            guard remaining > 0 else {
                await dropConnection()
                throw ModelError.unavailable("Gemini Live response timed out")
            }
            let box: FrameBox
            do {
                box = try await receiveJSON(over: conn, timeoutSeconds: remaining)
            } catch {
                await dropConnection()
                throw ModelError.unavailable("Gemini Live receive failed: \(redact("\(error)"))")
            }
            let msg = box.dict
            let isInterrupted = (msg["serverContent"] as? [String: Any])?["interrupted"] as? Bool == true
            // Validate frame identity at consumption so stale frames from earlier observations, intent revisions,
            // or turns are dropped (`nil` is strictly setup/pre-observation, never `obsSeq == 0` — R5-17, R7-11, R8-06).
            let sameContext = (box.obsSeq == nil) || (box.obsSeq == myObsSeq && box.intentRevision == myIntentRev)
            let matchesTurn = (sameContext && box.turnGen == myTurnGen)
                || (isInterrupted && sameContext && box.turnGen >= myTurnGen)
            if !matchesTurn {
                if let resumption = msg["sessionResumptionUpdate"] as? [String: Any],
                   resumption["resumable"] as? Bool == true,
                   let handle = resumption["newHandle"] as? String, !handle.isEmpty {
                    self.resumptionHandle = handle
                }
                if let goAway = msg["goAway"] as? [String: Any] {
                    self.goAwayTimeLeft = goAway["timeLeft"] as? String
                    self.reconnectBeforeNextTurn = true
                }
                continue
            }
            if isInterrupted {
                myTurnGen = max(myTurnGen, box.turnGen)
            }

            if let usage = msg["usageMetadata"] as? [String: Any] {
                latestUsage = Self.parseUsage(usage, model: config.model, started: started, now: now())
            }
            if let resumption = msg["sessionResumptionUpdate"] as? [String: Any],
               resumption["resumable"] as? Bool == true,
               let handle = resumption["newHandle"] as? String, !handle.isEmpty {
                self.resumptionHandle = handle
            }
            if let goAway = msg["goAway"] as? [String: Any] {
                let left = goAway["timeLeft"] as? String
                self.goAwayTimeLeft = left
                self.reconnectBeforeNextTurn = true
                if left == "0s" && msg["toolCall"] == nil && msg["serverContent"] == nil {
                    await dropConnection()
                    throw ModelError.unavailable("Gemini Live server sent goAway (timeLeft=0s)")
                }
            }
            if let cancel = msg["toolCallCancellation"] as? [String: Any],
               let ids = cancel["ids"] as? [String], !ids.isEmpty {
                let cancelled = Set(ids)
                queuedResponses.removeAll { item in
                    guard let cid = Self.toolCallId(of: item.response) else { return false }
                    return cancelled.contains(cid)
                }
            }
            if let err = msg["error"] as? [String: Any] {
                let text = err["message"] as? String ?? "server error"
                throw ModelError.unavailable("Gemini Live error: \(redact(text))")
            }

            if let toolCall = msg["toolCall"] as? [String: Any],
               let calls = toolCall["functionCalls"] as? [[String: Any]] {
                latestUsage.latencyMs = max(0, now().timeIntervalSince(started) * 1000)
                let mapped = calls
                    .compactMap { Self.parseToolCall($0, bundle: safeBundle, usage: latestUsage) }
                    .filter { resp in
                        guard let cid = Self.toolCallId(of: resp) else { return true }
                        return !cancelledToolCallIds.contains(cid)
                    }
                if let first = mapped.first {
                    let connGen = receiveGeneration
                    for resp in mapped {
                        if let cid = Self.toolCallId(of: resp) {
                            let forceStructural = retiredStructuralOverflow
                                || retiredStructuralCallIds.contains(cid)
                                || toolCallDisclosures[cid]?.disclosure == .structural
                            let bound: DisclosurePolicy = forceStructural ? .structural : effectivePrivacy.disclosure
                            toolCallDisclosures[cid] = (connGen, bound)
                        }
                    }
                    if mapped.count > 1 {
                        queuedResponses.append(contentsOf: mapped.dropFirst().map { (bundle.obsSeq, bundle.intentRevision, $0) })
                    }
                    return first
                }
            }

            if let sc = msg["serverContent"] as? [String: Any] {
                if sc["interrupted"] as? Bool == true {
                    textParts.removeAll()
                    transcriptParts.removeAll()
                    queuedResponses.removeAll()
                    continue
                }
                if let modelTurn = sc["modelTurn"] as? [String: Any],
                   let parts = modelTurn["parts"] as? [[String: Any]] {
                    for part in parts {
                        if let t = part["text"] as? String, !t.isEmpty {
                            textParts.append(t)
                        }
                    }
                }
                if let outTx = sc["outputTranscription"] as? [String: Any],
                   let t = outTx["text"] as? String, !t.isEmpty {
                    transcriptParts.append(t)
                }

                let isIdle = isServerTurnIdle(sc)
                if isIdle { serverTurnComplete = true }

                if isIdle {
                    latestUsage.latencyMs = max(0, now().timeIntervalSince(started) * 1000)
                    let combined = (!textParts.isEmpty ? textParts : transcriptParts)
                        .joined(separator: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !combined.isEmpty else {
                        throw ModelError.invalidResponse("Gemini Live returned an empty turn with no tool call")
                    }
                    let hasNext = combined.components(separatedBy: "\n")
                        .contains { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("next:") }
                    return .planChunk(dsl: combined, obsSeq: safeBundle.obsSeq,
                                      intentRevision: safeBundle.intentRevision,
                                      isComplete: true, hasNextBoundary: hasNext,
                                      toolCallId: nil, usage: latestUsage)
                }
            }
        }
    }

    public func ackToolCall(id: String, name: String, outcome: [String: String]) async throws {
        guard let conn = connection, !closed else { return }
        // Bind disclosure strictly to `(receiveGeneration, toolCallId)` and retain the entry until `sendJSON`
        // succeeds (retiring structural IDs on failure or disconnect so retries can never weaken disclosure — R6-12, R7-08, R8-05).
        let entry = toolCallDisclosures[id]
        let sentGen = receiveGeneration
        let callDisclosure: DisclosurePolicy
        if retiredStructuralOverflow || retiredStructuralCallIds.contains(id) {
            callDisclosure = .structural
        } else if let entry, entry.connGen == sentGen {
            callDisclosure = entry.disclosure
        } else {
            callDisclosure = .structural
        }
        let isStructural = privacy.disclosure == .structural || callDisclosure == .structural
        let sanitizedOutcome: [String: String]
        if isStructural {
            var filtered: [String: String] = [:]
            var looksFailed = false
            for (k, v) in outcome {
                let kl = k.lowercased()
                let single = v.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let vl = single.lowercased()
                if (!single.isEmpty && (kl == "error" || kl == "error_code" || kl == "err" || kl == "failure"))
                    || (kl == "ok" && vl == "false")
                    || vl.contains("fail") || vl.contains("error") || vl.contains("cancel")
                    || vl.contains("reject") || vl.contains("timeout") || vl.contains("denied") {
                    looksFailed = true
                }
                switch kl {
                case "status", "outcome":
                    if Self.structuralAckStatuses.contains(vl) { filtered[kl] = vl }
                case "ok":
                    if vl == "true" || vl == "false" { filtered[kl] = vl }
                case "error_code":
                    if Self.structuralErrorCodes.contains(vl) {
                        filtered[kl] = vl
                    }
                case "step_count", "obs_seq", "duration_ms":
                    if Self.structuralUintRegex.firstMatch(in: single, range: NSRange(single.startIndex..., in: single)) != nil {
                        filtered[kl] = single
                    }
                default:
                    break
                }
            }
            if filtered.isEmpty {
                sanitizedOutcome = ["status": looksFailed ? "failed" : "redacted"]
            } else {
                if looksFailed && filtered["status"] == nil && filtered["outcome"] == nil && filtered["ok"] != "false" {
                    filtered["status"] = "failed"
                }
                sanitizedOutcome = filtered
            }
        } else {
            sanitizedOutcome = outcome
        }
        // Omit `scheduling` so acknowledgements remain valid across MINIMAL and LOW/MEDIUM/HIGH thinking modes.
        let payload: [String: Any] = [
            "toolResponse": [
                "functionResponses": [[
                    "id": id,
                    "name": name,
                    "response": sanitizedOutcome,
                ]],
            ],
        ]
        do {
            try await sendJSON(payload, over: conn)
            if toolCallDisclosures[id]?.connGen == entry?.connGen, entry != nil {
                toolCallDisclosures.removeValue(forKey: id)
            }
        } catch {
            if isStructural {
                retireStructuralCallId(id)
            }
            if let entry, toolCallDisclosures[id]?.connGen == entry.connGen {
                toolCallDisclosures.removeValue(forKey: id)
            }
            throw error
        }
    }

    public func updateContext(systemInstruction: String) async throws {
        self.systemInstruction = systemInstruction
        guard let conn = connection, !closed else { return }
        // Wire message `contextUpdate` (`BidiGenerateContentContextUpdate`); invalidates implicit prefix cache.
        let payload: [String: Any] = [
            "contextUpdate": [
                "systemInstruction": [
                    "parts": [["text": systemInstruction]],
                ],
            ],
        ]
        try await sendJSON(payload, over: conn)
    }

    public func close() async {
        closed = true
        await dropConnection()
        let pending = stepWaiters
        stepWaiters.removeAll()
        for waiter in pending {
            let c: CheckedContinuation<Bool, Never>? = waiter.lock.withLock {
                defer { waiter.cont = nil }
                return waiter.cont
            }
            c?.resume(returning: true)
        }
    }

    private func isServerTurnIdle(_ sc: [String: Any]) -> Bool {
        let turnComplete = sc["turnComplete"] as? Bool == true
        let interactionStatus = (sc["interactionStatus"] as? String)?.uppercased()
        if config.thinkingLevel.isBackgroundReasoning {
            // Per Gemini 4 Live migration guide: in LOW/MEDIUM/HIGH mode, wait for `interactionStatus == IDLE`,
            // not `turnComplete: true` alone.
            return interactionStatus == "IDLE"
        }
        return turnComplete || interactionStatus == "IDLE"
    }

    private func retireStructuralCallId(_ cid: String) {
        if retiredStructuralCallIds.count < Self.maxRetiredStructuralIds {
            retiredStructuralCallIds.insert(cid)
        } else {
            retiredStructuralOverflow = true
        }
    }

    private func dropConnection() async {
        for (cid, entry) in toolCallDisclosures where entry.disclosure == .structural {
            retireStructuralCallId(cid)
        }
        toolCallDisclosures.removeAll(keepingCapacity: false)
        receiveGeneration &+= 1
        activeObsSeq = nil
        activeIntentRevision = nil
        activeTurnGen &+= 1
        serverTurnComplete = true
        receiveTask?.cancel()
        receiveTask = nil
        deliveryBarrier.reset()
        inbox.removeAll(keepingCapacity: false)
        cancelledToolCallIds.removeAll(keepingCapacity: false)
        if let waiter = inboxWaiter {
            inboxWaiter = nil
            waiter.cont.resume(returning: .failure(CancellationError()))
        }
        queuedResponses.removeAll()
        if let conn = connection {
            connection = nil
            await conn.close(code: 1000, reason: "client closed")
        }
    }

    /// Runs one reader task per socket connection so `toolCallCancellation` and `serverContent.interrupted` are
    /// applied to `queuedResponses` immediately on arrival, tracked by `deliveryBarrier` (R3-25, R4-19).
    private func startReceiveLoop(for conn: any WebSocketConnection) {
        receiveGeneration &+= 1
        let gen = receiveGeneration
        let barrier = deliveryBarrier
        receiveTask?.cancel()
        inbox.removeAll(keepingCapacity: false)
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                var began = false
                do {
                    let frame = try await conn.receive()
                    barrier.begin()
                    began = true
                    guard let self else { barrier.end(); return }
                    let data: Data
                    switch frame {
                    case .text(let s): data = Data(s.utf8)
                    case .data(let d): data = d
                    }
                    guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        await self.enqueueRaw(.failure(ModelError.invalidResponse("Gemini Live returned non-object JSON frame")), gen: gen)
                        return
                    }
                    await self.enqueueRaw(.success(FrameBox(dict: obj, obsSeq: nil, intentRevision: nil, turnGen: 0)), gen: gen)
                } catch {
                    if !began { barrier.begin() }
                    if let self {
                        await self.enqueueRaw(.failure(error), gen: gen)
                    } else {
                        barrier.end()
                    }
                    return
                }
            }
        }
    }

    private func enqueueRaw(_ raw: Result<FrameBox, any Error>, gen: UInt64) {
        defer { deliveryBarrier.end() }
        guard gen == receiveGeneration, !closed else { return }
        let item: Result<FrameBox, any Error>
        switch raw {
        case .failure:
            item = raw
        case .success(let rawBox):
            let msg = rawBox.dict
            if let resumption = msg["sessionResumptionUpdate"] as? [String: Any],
               resumption["resumable"] as? Bool == true,
               let handle = resumption["newHandle"] as? String, !handle.isEmpty {
                self.resumptionHandle = handle
            }
            // Note: `goAway` is processed when `step()` consumes (or discards as stale) the frame so an
            // already-queued reply before the disconnect is still delivered first.
            if let cancel = msg["toolCallCancellation"] as? [String: Any],
               let ids = cancel["ids"] as? [String], !ids.isEmpty {
                let cancelled = Set(ids)
                cancelledToolCallIds.formUnion(cancelled)
                queuedResponses.removeAll { entry in
                    guard let cid = Self.toolCallId(of: entry.response) else { return false }
                    return cancelled.contains(cid)
                }
            }
            if let sc = msg["serverContent"] as? [String: Any], sc["interrupted"] as? Bool == true {
                queuedResponses.removeAll(keepingCapacity: false)
                activeTurnGen &+= 1
                let currentGen = activeTurnGen
                inbox.removeAll { entry in
                    guard case .success(let b) = entry else { return false }
                    return b.turnGen < currentGen && (b.dict["toolCall"] != nil || b.dict["serverContent"] != nil)
                }
            }
            item = .success(FrameBox(dict: msg, obsSeq: activeObsSeq, intentRevision: activeIntentRevision, turnGen: activeTurnGen))
        }
        if let waiter = inboxWaiter {
            inboxWaiter = nil
            waiter.cont.resume(returning: item)
        } else {
            while inbox.count >= Self.maxInboxFrames {
                inbox.removeFirst()
            }
            inbox.append(item)
        }
    }

    private func cancelInboxWaiter(id: UInt64) {
        guard let waiter = inboxWaiter, waiter.id == id else { return }
        inboxWaiter = nil
        waiter.cont.resume(returning: .failure(CancellationError()))
    }

    private func nextInboxItem(gen: UInt64) async throws -> FrameBox {
        if !inbox.isEmpty {
            return try inbox.removeFirst().get()
        }
        guard gen == receiveGeneration, !closed else { throw CancellationError() }
        nextWaiterId &+= 1
        let wid = nextWaiterId
        let result: Result<FrameBox, any Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                if !self.inbox.isEmpty {
                    c.resume(returning: self.inbox.removeFirst())
                    return
                }
                guard gen == self.receiveGeneration, !self.closed, !Task.isCancelled else {
                    c.resume(returning: .failure(CancellationError()))
                    return
                }
                if let prior = self.inboxWaiter {
                    prior.cont.resume(returning: .failure(CancellationError()))
                }
                self.inboxWaiter = (wid, c)
            }
        } onCancel: {
            Task { await self.cancelInboxWaiter(id: wid) }
        }
        return try result.get()
    }

    private func sendJSON(_ object: [String: Any], over conn: any WebSocketConnection, deadline: Date? = nil) async throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        guard let text = String(data: data, encoding: .utf8) else {
            throw ModelError.invalidResponse("failed to encode Gemini Live JSON payload")
        }
        let rem = deadline.map { $0.timeIntervalSinceNow } ?? config.responseTimeoutSeconds
        guard rem > 0 else {
            await dropConnection()
            throw ModelError.unavailable("Gemini Live send timed out")
        }
        let ns = Deadline.clampedNanoseconds(ms: max(10, Int((rem * 1000.0).rounded(.up))), maxMs: 600_000)
        do {
            try await Deadline.raceThrowing(
                nanoseconds: ns,
                timeoutError: ModelError.unavailable("Gemini Live send timed out"),
                onTimeout: { Task { await conn.close(code: 1001, reason: "send timeout") } }
            ) {
                try await conn.send(.text(text))
            }
            lastClientMessageAt = now()
        } catch let err as ModelError {
            throw err
        } catch {
            throw ModelError.unavailable("Gemini Live send failed: \(redact("\(error)"))")
        }
    }

    private func receiveJSON(over conn: any WebSocketConnection, timeoutSeconds: TimeInterval) async throws -> FrameBox {
        if !inbox.isEmpty {
            return try inbox.removeFirst().get()
        }
        let gen = receiveGeneration
        let ms = max(10, Int((max(0.01, timeoutSeconds) * 1000.0).rounded(.up)))
        let ns = Deadline.clampedNanoseconds(ms: ms, maxMs: 600_000)
        return try await Deadline.raceThrowing(
            nanoseconds: ns,
            timeoutError: ModelError.unavailable("Gemini Live receive timed out"),
            onTimeout: { Task { await conn.close(code: 1001, reason: "receive timeout") } }
        ) {
            try await self.nextInboxItem(gen: gen)
        }
    }

    private func redact(_ text: String) -> String {
        var out = text
        if !apiKey.isEmpty {
            out = out.replacingOccurrences(of: apiKey, with: "[REDACTED]")
            if let encoded = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed), encoded != apiKey {
                out = out.replacingOccurrences(of: encoded, with: "[REDACTED]")
            }
        }
        out = out.replacingOccurrences(of: #"([?&](?:key|access_token)=)[^&\s"'<>]+"#, with: "$1[REDACTED]", options: .regularExpression)
        return out
    }

    private static func toolCallId(of response: PilotResponse) -> String? {
        switch response {
        case .planChunk(_, _, _, _, _, let id, _): return id
        case .requestCrop(_, _, _, _, _, let id): return id
        case .escalate(_, _, _, let id): return id
        case .done(_, _, _, let id, _): return id
        }
    }

    // MARK: Wire builders & parsers (internal/static for testing)

    static func buildSetupPayload(config: GeminiLiveConfig, systemInstruction: String,
                                  resumptionHandle: String?) -> [String: Any] {
        let genConfig: [String: Any] = [
            "responseModalities": ["AUDIO"],
            "thinkingConfig": [
                "thinkingLevel": config.thinkingLevel.rawValue,
            ],
        ]
        var setup: [String: Any] = [
            "model": config.resourceModelName,
            "generationConfig": genConfig,
            "outputAudioTranscription": [:] as [String: Any],
            "systemInstruction": [
                "parts": [["text": systemInstruction]],
            ],
            "tools": [[
                "functionDeclarations": pilotToolDeclarations(),
            ]],
        ]
        if config.enableContextCompression {
            setup["contextWindowCompression"] = ["slidingWindow": [:] as [String: Any]]
        }
        if config.enableSessionResumption {
            if let handle = resumptionHandle, !handle.isEmpty {
                setup["sessionResumption"] = ["handle": handle]
            } else {
                setup["sessionResumption"] = [:] as [String: Any]
            }
        }
        if config.enableProactiveVideo {
            // Never set `proactiveAudio: false` — proactive audio is permanently enabled on Gemini 4 Live.
            setup["proactivity"] = ["proactiveVideo": true]
        }
        return ["setup": setup]
    }

    private static func pilotToolDeclarations() -> [[String: Any]] {
        [
            [
                "name": "emit_plan",
                "description": "Emit a complete, bounded PlanDSL chunk (<= 15 expanded steps) for deterministic execution.",
                "behavior": "NON_BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "dsl": ["type": "STRING", "description": "Compact PlanDSL lines."],
                        "has_next": ["type": "BOOLEAN", "description": "True if the chunk ends at an explicit next: boundary."],
                    ],
                    "required": ["dsl"],
                ],
            ],
            [
                "name": "request_crop",
                "description": "Request a read-only high-resolution crop of a normalized window region (x,y,w,h in 0..1).",
                "behavior": "NON_BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "region": ["type": "STRING", "description": "Normalized x,y,w,h in 0..1."],
                        "reason": ["type": "STRING"],
                        "window_id": ["type": "INTEGER"],
                    ],
                    "required": ["region"],
                ],
            ],
            [
                "name": "escalate",
                "description": "Escalate back to the Tier-1 strategist or human when blocked, ambiguous, or awaiting attention.",
                "behavior": "NON_BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "reason": ["type": "STRING"],
                    ],
                    "required": ["reason"],
                ],
            ],
            [
                "name": "finish_task",
                "description": "Report that the goal appears complete so the deterministic verifier can check it.",
                "behavior": "NON_BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "summary": ["type": "STRING"],
                    ],
                    "required": ["summary"],
                ],
            ],
        ]
    }

    private static func parseToolCall(_ call: [String: Any], bundle: ObservationBundle, usage: PilotUsage) -> PilotResponse? {
        guard let name = call["name"] as? String else { return nil }
        let id = call["id"] as? String
        let args = call["args"] as? [String: Any] ?? [:]
        switch name {
        case "emit_plan":
            guard let dsl = args["dsl"] as? String else { return nil }
            let hasNext = (args["has_next"] as? Bool == true) || dsl.components(separatedBy: "\n")
                .contains { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("next:") }
            return .planChunk(dsl: dsl, obsSeq: bundle.obsSeq, intentRevision: bundle.intentRevision,
                              isComplete: true, hasNextBoundary: hasNext, toolCallId: id, usage: usage)
        case "request_crop":
            guard let raw = args["region"] as? String, let rect = parseNormalizedRect(raw) else { return nil }
            let reason = args["reason"] as? String ?? "inspect region"
            let wid: UInt32? = (args["window_id"] as? Int).flatMap { UInt32(exactly: $0) }
            return .requestCrop(windowId: wid, normalizedRect: rect, reason: reason,
                                obsSeq: bundle.obsSeq, intentRevision: bundle.intentRevision, toolCallId: id)
        case "escalate":
            let reason = args["reason"] as? String ?? "pilot escalated"
            return .escalate(reason: reason, obsSeq: bundle.obsSeq, intentRevision: bundle.intentRevision, toolCallId: id)
        case "finish_task":
            let summary = args["summary"] as? String ?? "completed"
            return .done(summary: summary, obsSeq: bundle.obsSeq, intentRevision: bundle.intentRevision, toolCallId: id, usage: usage)
        default:
            return nil
        }
    }

    private static func parseNormalizedRect(_ raw: String) -> ScreenRect? {
        let nums = raw.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count == 4, nums.allSatisfy(\.isFinite),
              nums[0] >= 0, nums[1] >= 0, nums[2] > 0, nums[3] > 0,
              nums[0] + nums[2] <= 1.0001, nums[1] + nums[3] <= 1.0001 else { return nil }
        return ScreenRect(x: nums[0], y: nums[1], width: min(1.0 - nums[0], nums[2]), height: min(1.0 - nums[1], nums[3]))
    }

    private static func parseUsage(_ raw: [String: Any], model: String, started: Date, now: Date) -> PilotUsage {
        let input = raw["promptTokenCount"] as? Int ?? 0
        let output = (raw["responseTokenCount"] as? Int) ?? (raw["candidatesTokenCount"] as? Int) ?? 0
        let cached = raw["cachedContentTokenCount"] as? Int
        return PilotUsage(model: model, latencyMs: max(0, now.timeIntervalSince(started) * 1000),
                          inputTokens: input, outputTokens: output,
                          cachedContentTokenCount: cached, cost: 0, costReported: false)
    }
}
