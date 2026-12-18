import Foundation
import RCUCore
import Synchronization

/// A JSON object crossing concurrency domains (immutable after parsing).
public struct JSONObject: @unchecked Sendable {
    public let dict: [String: Any]
}

/// HTTP client for both model routes (OpenRouter and the direct Inception API), tuned for latency: one warm URLSession
/// (HTTP/2, HTTP/3 allowed), per-call deadlines, at most one jittered retry on transient failures, optional hedging,
/// redacted errors, and a memory of which route answers (`RouteHealth`).
public final class OpenRouterClient: @unchecked Sendable {
    /// Sent to OpenRouter as the app's attribution (`HTTP-Referer`); the published repository's address.
    public static let projectURL = "https://github.com/raslanismail87/ras-computer-use"
    public struct ChatResult: Sendable {
        public var text: String
        public var finishReason: String?
        public var usage: ModelUsage
    }

    static let retryableStatuses: Set<Int> = [429, 502, 503, 524, 529]

    private let key: String
    private let base: URL
    private let inceptionKey: String?
    private let inceptionBase: URL
    private let session: URLSession
    /// A second connection pool for hedge requests: a warm connection can be pinned to a slow backend.
    private let hedgeSession: URLSession
    private let telemetry: Telemetry
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var decisionLatencies: [Double] = []
    private var lastProbe: Task<Void, Never>?
    let health: RouteHealth
    public let sessionId: String
    /// True when talking to a local or custom OpenAI-compatible chat endpoint (`/v1/chat/completions`).
    public let isLocalOpenAI: Bool
    /// When false (e.g. under `PrivacyPolicy.InferencePolicy.localOnly`), `warmUp()` sends no background HTTP probes.
    public let allowWarmUp: Bool
    /// When true, HTTP redirects to non-loopback hosts are rejected (prevents loopback proxies/servers from escaping `local_only`).
    public let restrictRedirectsToLoopback: Bool
    /// Active disclosure ceiling enforced at the provider serialization boundary (blocks images/judges under `.structural`).
    public let disclosure: DisclosurePolicy
    public var hasInceptionFallback: Bool { inceptionKey != nil }

    /// After a route rejects the key (invalid, revoked or out of credits) it is not asked again for this long: a
    /// rejection is persistent, and every further request only adds a round trip. Afterwards exactly one request goes
    /// through, so a key that was fixed is noticed; until that request succeeds the route stays closed.
    static let rejectionHoldSeconds = RouteHealth.keyHoldSeconds
    public var openRouterRejected: Bool { health.standing(.openRouter, model: RouteHealth.wholeRoute) != .usable }
    /// A test request is small and must not outlive the round it was started beside by much.
    static let probeDeadline: TimeInterval = 5
    /// The judge's hedge delay until this process has measured its own (the model log's p95).
    static let seedHedgeDelayMs = 1200.0

    public init(key: String, base: URL = URL(string: "https://openrouter.ai")!, session: URLSession? = nil,
                telemetry: Telemetry = .shared, sessionId: String = "rcu-" + UUID().uuidString.prefix(8).lowercased(),
                inceptionKey: String? = nil, inceptionBase: URL = URL(string: "https://api.inceptionlabs.ai")!,
                localOpenAI: Bool? = nil, allowWarmUp: Bool = true,
                restrictRedirectsToLoopback: Bool? = nil,
                disclosure: DisclosurePolicy = .full,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.key = key
        self.now = now
        self.health = RouteHealth(file: telemetry.directory.map { URL(fileURLWithPath: $0).appendingPathComponent("routes.json") }, now: now)
        self.base = base
        let resolvedLocal = localOpenAI ?? Self.isLoopback(base)
        self.isLocalOpenAI = resolvedLocal
        self.allowWarmUp = allowWarmUp
        let restrict = restrictRedirectsToLoopback ?? (resolvedLocal && !allowWarmUp)
        self.restrictRedirectsToLoopback = restrict
        self.disclosure = disclosure
        self.inceptionKey = inceptionKey.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        self.inceptionBase = inceptionBase
        self.telemetry = telemetry
        self.sessionId = sessionId
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        let delegate: (any URLSessionTaskDelegate)? = restrict ? LoopbackRedirectGuard() : nil
        self.session = session ?? URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        self.hedgeSession = session ?? URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    /// True for loopback hosts (`127.0.0.1`, `localhost`, `::1`), where local OpenAI-compatible servers may run without an API key.
    public static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    /// Optional local/custom OpenAI-compatible base URL from `RCU_LOCAL_BASE_URL` or `RCU_PLANNER_BASE_URL` (env or `config.toml`).
    public static func resolveLocalBaseURL(environment: [String: String] = ProcessInfo.processInfo.environment,
                                           home: String = NSHomeDirectory()) -> URL? {
        let raw = Secrets.setting("RCU_LOCAL_BASE_URL", environment: environment, home: home)
            ?? Secrets.setting("RCU_PLANNER_BASE_URL", environment: environment, home: home)
        guard let raw, let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    public static func fromEnvironment(environment: [String: String] = ProcessInfo.processInfo.environment,
                                       home: String = NSHomeDirectory(),
                                       devRoot: String? = Secrets.devCheckoutRoot,
                                       privacy: PrivacyPolicy? = nil) throws -> OpenRouterClient {
        let effectivePrivacy = (privacy ?? .full).mostRestrictive(with: PrivacyPolicy.fromEnvironment(environment))
        let localURL = resolveLocalBaseURL(environment: environment, home: home)
        if !effectivePrivacy.allowsRemoteInference {
            guard let localURL, isLoopback(localURL) else {
                throw ModelError.unavailable("remote inference disabled by privacy policy (local_only)")
            }
            // Never attach remote Inception fallback or fire unsolicited warmup probes under local_only.
            return OpenRouterClient(key: "", base: localURL, inceptionKey: nil, localOpenAI: true, allowWarmUp: false, restrictRedirectsToLoopback: true, disclosure: effectivePrivacy.disclosure)
        }
        let r = Secrets.resolve(environment: environment, home: home, devRoot: devRoot)
        for w in r.warnings { Diagnostics.write("rcu: \(w)\n") }
        let inception = Secrets.resolveInception(environment: environment, home: home, devRoot: devRoot)
        for w in inception.warnings { Diagnostics.write("rcu: \(w)\n") }
        if let localURL {
            if isLoopback(localURL) {
                return OpenRouterClient(key: r.key ?? "", base: localURL, inceptionKey: inception.key, localOpenAI: true, disclosure: effectivePrivacy.disclosure)
            }
            guard let key = r.key else { throw ModelError.keyMissing(r.searched) }
            return OpenRouterClient(key: key, base: localURL, inceptionKey: inception.key, localOpenAI: true, disclosure: effectivePrivacy.disclosure)
        }
        guard let key = r.key else { throw ModelError.keyMissing(r.searched) }
        return OpenRouterClient(key: key, inceptionKey: inception.key, disclosure: effectivePrivacy.disclosure)
    }

    /// Opens the TLS connection to every configured route ahead of the first real call (fire and forget).
    public func warmUp() {
        guard allowWarmUp else { return }
        let primaryPath = isLocalOpenAI ? (base.path.hasSuffix("/v1") || base.path.hasSuffix("/v1/") ? "models" : "v1/models") : "api/v1/key"
        var targets = [(base.appendingPathComponent(primaryPath), key)]
        if let inceptionKey { targets.append((inceptionBase.appendingPathComponent("v1/models"), inceptionKey)) }
        for (url, credential) in targets {
            var req = URLRequest(url: url)
            if !credential.isEmpty { req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization") }
            req.assumesHTTP3Capable = true
            req.timeoutInterval = 5
            session.dataTask(with: req).resume()
        }
    }

    // MARK: Routes

    /// Whether Inception's own API serves the model: its Mercury models, named with or without the "inception/" prefix.
    public static func isMercury(_ model: String) -> Bool {
        let bare = model.hasPrefix("inception/") ? String(model.dropFirst("inception/".count)) : model
        return !bare.contains("/") && bare.lowercased().hasPrefix("mercury")
    }

    /// The model's name on a route: OpenRouter lists Inception's models under "inception/", the direct API without it.
    public static func routedModel(_ model: String, _ provider: ChatProvider) -> String {
        let bare = model.hasPrefix("inception/") ? String(model.dropFirst("inception/".count)) : model
        switch provider {
        case .inception: return bare
        case .openRouter: return model.contains("/") || !isMercury(model) ? model : "inception/" + bare
        }
    }

    public func standing(_ provider: ChatProvider, model: String) -> RouteStanding {
        health.standing(provider, model: Self.routedModel(model, provider))
    }

    /// The median latency of the route's recent answers for the model, once a few exist.
    public func medianLatencyMs(_ provider: ChatProvider, model: String) -> Double? {
        health.median(provider, model: Self.routedModel(model, provider))
    }

    /// `providers` in the order to try them for the model (see `RouteHealth.ranked`).
    public func ranked(_ providers: [ChatProvider], model: String) -> [ChatProvider] {
        health.ranked(providers) { Self.routedModel(model, $0) }
    }

    /// Tests a route whose hold ran out with one small request in the background. Does nothing while the route is
    /// usable, still held or already being tested, so callers may ask before every round. The returned task ends
    /// with the test.
    @discardableResult
    public func probe(_ provider: ChatProvider, model: String) -> Task<Void, Never>? {
        let routed = (isLocalOpenAI && provider == .openRouter) ? model : Self.routedModel(model, provider)
        guard let claim = health.claimProbe(provider, model: routed) else { return nil }
        guard let body = try? Self.chatBody(model: routed, messages: [["role": "user", "content": "ping"]], maxTokens: 16, temperature: 0.5,
                                            reasoningEffort: "none", provider: provider, sessionId: sessionId + "-probe",
                                            localOpenAI: isLocalOpenAI && provider == .openRouter) else {
            health.probeEnded(claim)
            return nil
        }
        let task = Task.detached { [self] in
            _ = try? await post(path: chatPath(for: provider), body: body, model: routed, purpose: "probe" + (provider == .inception ? ".inception" : ""),
                                deadline: Self.probeDeadline, provider: provider, claim: claim)
        }
        lock.withLock { lastProbe = task }
        return task
    }

    /// Waits for the route test started last, if one is still out.
    func probeSettled() async { await lock.withLock { lastProbe }?.value }

    public enum KeyStatus: Sendable, Equatable {
        /// `remainingCredit` is nil for a key without a credit limit.
        case accepted(remainingCredit: Double?)
        case rejected(status: Int)
        case unreachable(String)
    }

    /// Asks OpenRouter (or the local OpenAI-compatible server) whether it accepts the configuration.
    public func keyStatus(timeout: TimeInterval = 8) async -> KeyStatus {
        let path = isLocalOpenAI ? (base.path.hasSuffix("/v1") || base.path.hasSuffix("/v1/") ? "models" : "v1/models") : "api/v1/key"
        var req = URLRequest(url: base.appendingPathComponent(path))
        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = timeout
        do {
            let (data, response) = try await Self.data(session, req, MetricsCollector(restrictRedirectsToLoopback: restrictRedirectsToLoopback), within: timeout)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if [401, 402, 403].contains(status) { return .rejected(status: status) }
            guard status == 200 else { return .unreachable("HTTP \(status)") }
            if isLocalOpenAI { return .accepted(remainingCredit: nil) }
            let info = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["data"] as? [String: Any]
            return .accepted(remainingCredit: info?["limit_remaining"] as? Double)
        } catch {
            return .unreachable(redactKeys(error.localizedDescription))
        }
    }

    // MARK: Chat completions (Mercury)

    func chatPath(for provider: ChatProvider) -> String {
        if provider == .inception { return "v1/chat/completions" }
        if isLocalOpenAI {
            return (base.path.hasSuffix("/v1") || base.path.hasSuffix("/v1/")) ? "chat/completions" : "v1/chat/completions"
        }
        return "api/v1/chat/completions"
    }

    static func chatBody(model: String, messages: [[String: Any]], maxTokens: Int, temperature: Double, reasoningEffort: String?,
                         provider: ChatProvider, sessionId: String, realtime: Bool = false, localOpenAI: Bool = false) throws -> Data {
        var body: [String: Any] = ["model": model, "messages": messages]
        // Reasoning models take no temperature, and a request that requires its parameters would find no provider.
        if isMercury(model) || localOpenAI { body["temperature"] = temperature }
        if localOpenAI {
            body["max_tokens"] = maxTokens
        } else if provider == .inception {
            body["max_completion_tokens"] = maxTokens
            // The direct API calls "no reasoning" instant. Left out, the field means medium: hundreds of reasoning tokens.
            if let reasoningEffort { body["reasoning_effort"] = reasoningEffort == "none" ? "instant" : reasoningEffort }
            if realtime { body["realtime"] = true }
        } else {
            body["max_tokens"] = maxTokens
            body["session_id"] = sessionId
            body["provider"] = ["require_parameters": true]
            body["usage"] = ["include": true]
            if let reasoningEffort { body["reasoning"] = ["effort": reasoningEffort] }
        }
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// `route` > 0 sends the request as a hedge: its own session id and connection, so it can reach another backend.
    /// `failover` says another route can take the call: a rate limit then fails at once instead of being waited out.
    /// `realtime` asks the direct API to favour the time to the first answer token.
    public func chat(model: String, messages: [[String: Any]], maxTokens: Int, temperature: Double, reasoningEffort: String?,
                     purpose: String, deadline: TimeInterval, route: Int = 0, sessionId: String? = nil, provider: ChatProvider = .openRouter,
                     failover: Bool = false, realtime: Bool = false) async throws -> ChatResult {
        let direct = provider == .inception
        let local = isLocalOpenAI && !direct
        let requestedModel = local ? model : Self.routedModel(model, provider)
        let effectiveSessionId = sessionId.flatMap { $0.isEmpty ? nil : $0 } ?? self.sessionId
        let body = try Self.chatBody(model: requestedModel, messages: messages, maxTokens: maxTokens, temperature: temperature,
                                     reasoningEffort: reasoningEffort, provider: provider,
                                     sessionId: route == 0 ? effectiveSessionId : "\(effectiveSessionId)-h\(route)", realtime: realtime, localOpenAI: local)
        if disclosure == .structural {
            let hasImage = body.range(of: Data("image_url".utf8)) != nil
                || body.range(of: Data("data:image/".utf8)) != nil
            if hasImage {
                throw ModelError.unavailable("image payload blocked by structural disclosure policy")
            }
            // Enforce an explicit allowlist under structural disclosure so observation-bearing purposes such as
            // `plan`, `replan`, `judge`, `ask`, and `answer` are rejected automatically (R3-16).
            let allowedStructuralPurposes: Set<String> = [
                "probe", "probe.inception",
                "pilot", "pilot.local", "pilot.local_loopback", "pilot.openrouter", "pilot.structural",
            ]
            if !allowedStructuralPurposes.contains(purpose.lowercased()) {
                throw ModelError.unavailable("\(purpose) blocked by structural disclosure policy")
            }
        }
        let routedPurpose = (route == 0 ? purpose : purpose + ".hedge") + (direct ? ".inception" : "")
        let (obj, usage) = try await post(path: chatPath(for: provider), body: body, model: requestedModel,
                                          purpose: routedPurpose, deadline: deadline, session: route == 0 ? session : hedgeSession,
                                          provider: provider, validateChat: true, failover: failover)
        let json = obj.dict
        guard let choices = json["choices"] as? [[String: Any]], let first = choices.first,
              let message = first["message"] as? [String: Any] else { throw ModelError.invalidResponse("no choices") }
        guard let text = message["content"] as? String else { throw ModelError.invalidResponse("no content") }
        return ChatResult(text: text, finishReason: first["finish_reason"] as? String, usage: usage)
    }

    // MARK: Decisions

    /// Whether OpenRouter's route holds `model` back for now (no endpoint, a rejected request shape, a rate limit, a
    /// refused key).
    func holds(_ model: String) -> Bool {
        if case .held = health.standing(.openRouter, model: model) { return true }
        return false
    }

    public func decisions(body: [String: Any], model: String, purpose: String, deadline: TimeInterval, hedge: Bool) async throws -> ([String: Any], ModelUsage) {
        if disclosure == .structural {
            throw ModelError.unavailable("decision judge requests are blocked by structural disclosure policy")
        }
        var dict = body
        dict["model"] = model
        dict["session_id"] = sessionId
        let b = try JSONSerialization.data(withJSONObject: dict)
        let started = DispatchTime.now()
        let end = Date().addingTimeInterval(deadline)
        let copySent = Flag()
        // The copy stands in for a stalled request and never joins a rate limit: the request it copies waits it out.
        @Sendable func send(_ purpose: String, copy: Bool = false) async throws -> (JSONObject, ModelUsage) {
            let pause = try rateLimitPause(model, before: end)
            if copy {
                guard pause == 0 else { throw ModelError.unavailable("\(model) is rate limited; the copy is not sent") }
                copySent.set()
            } else if pause > 0 {
                try await Task.sleep(nanoseconds: UInt64(pause * 1e9))
            }
            return try await post(path: "api/alpha/decisions", body: b, model: model, purpose: purpose, deadline: end.timeIntervalSinceNow)
        }
        let result: (JSONObject, ModelUsage)
        let delay = hedgeDelay()
        // The duplicate shares the call's deadline: one that could not answer within it is not sent.
        if hedge, deadline - delay / 1000 > Self.minHedgeSeconds {
            result = try await withThrowingTaskGroup(of: (JSONObject, ModelUsage).self) { group in
                group.addTask { try await send(purpose) }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1e6))
                    do { return try await send(purpose + ".hedge", copy: true) } catch { throw CopyFailure(error: error) }
                }
                var lastError: Error?
                while let next = await group.nextResult() {
                    switch next {
                    case .success(let r): group.cancelAll(); return r
                    case .failure(let failure):
                        let ofCopy = failure is CopyFailure
                        let error = (failure as? CopyFailure)?.error ?? failure
                        // A refused key or a rejected request is refused the same way for its copy, and a copy not
                        // sent yet stays unsent while the model is rate limited: nothing is left to wait for.
                        if Self.refusedForEveryCopy(error)
                            || (!ofCopy && !copySent.isSet && (try? rateLimitPause(model, before: end)).map { $0 > 0 } ?? true) {
                            group.cancelAll()
                            throw error
                        }
                        lastError = error
                    }
                }
                throw lastError ?? ModelError.unavailable("decisions")
            }
        } else {
            result = try await send(purpose)
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
        lock.withLock {
            decisionLatencies.append(ms)
            if decisionLatencies.count > 60 { decisionLatencies.removeFirst() }
        }
        return (result.0.dict, result.1)
    }

    static let minHedgeSeconds: TimeInterval = 0.3

    private struct CopyFailure: Error {
        var error: Error
    }

    private final class Flag: Sendable {
        private let value = Mutex(false)
        func set() { value.withLock { $0 = true } }
        var isSet: Bool { value.withLock { $0 } }
    }

    static func refusedForEveryCopy(_ error: Error) -> Bool {
        switch error as? ModelError {
        case .unauthorized, .invalidResponse: return true
        default: return false
        }
    }

    /// How long a request for `model` must wait before it is sent: the rest of a rate limit the route holds for the
    /// model. A limit that does not end a second before `end` (the margin a rate-limited retry keeps) is not waited
    /// out: nothing is sent, as the answer would be the same limit.
    func rateLimitPause(_ model: String, before end: Date) throws -> TimeInterval {
        guard case .held(429, let until) = health.standing(.openRouter, model: model) else { return 0 }
        let wait = max(0, until.timeIntervalSince(now()))
        guard wait <= end.timeIntervalSinceNow - 1 else {
            throw ModelError.unavailable("\(model) is rate limited for another \(Int(wait * 1000)) ms")
        }
        return wait
    }

    /// When a duplicate decision request goes out, in ms: the rolling 95th-percentile latency, and a seed until this
    /// process has enough samples of its own (a fresh process would otherwise wait out a stalled request in full).
    func hedgeDelay() -> Double {
        let samples = lock.withLock { decisionLatencies }
        guard samples.count >= 10 else { return Self.seedHedgeDelayMs }
        let s = samples.sorted()
        return s[Int(0.95 * Double(s.count - 1))]
    }

    // MARK: Transport

    /// `claim` marks the request as the test of a hold that ran out (see `probe`).
    func post(path: String, body data: Data, model: String, purpose: String, deadline: TimeInterval,
              session: URLSession? = nil, provider: ChatProvider = .openRouter,
              validateChat: Bool = false, failover: Bool = false, claim: RouteHealth.Key? = nil) async throws -> (JSONObject, ModelUsage) {
        let session = session ?? self.session
        let direct = provider == .inception
        let service = direct ? "Inception" : "OpenRouter"
        guard let credential = direct ? inceptionKey : key else {
            throw ModelError.unavailable("Inception API key is not configured")
        }
        let refusedKey: ModelError = direct ? .unavailable("Inception rejected the API key (invalid, missing or out of credits)") : .unauthorized
        // A route that refused the key takes no request while held; once the hold ran out, exactly one request tests it.
        var probe = claim
        defer { if let probe { health.probeEnded(probe) } }
        if probe == nil, health.standing(provider, model: RouteHealth.wholeRoute) != .usable {
            guard let claimed = health.claimProbe(provider, model: RouteHealth.wholeRoute) else { throw refusedKey }
            probe = claimed
        }
        let endpoint = direct ? inceptionBase : base
        let started = Date()
        var attempt = 0
        while true {
            try Task.checkCancellation()
            attempt += 1
            let remaining = deadline - Date().timeIntervalSince(started)
            guard remaining > 0.05 else { throw ModelError.timeout("\(purpose) after \(Int(deadline * 1000)) ms") }
            // One ledger entry per request actually sent; it ends exactly once, whichever way the request finishes
            // (an answer, an error, a timeout, or cancellation of a hedge that lost).
            let ledger = OperationContext.current?.requests
            let requestId = ledger?.begin(purpose: purpose, model: model)
            let sentAt = DispatchTime.now()
            var terminal: (outcome: String, cost: Double?)?
            defer {
                if let requestId {
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - sentAt.uptimeNanoseconds) / 1e6
                    ledger?.end(requestId, outcome: terminal?.outcome ?? "cancelled", latencyMs: ms, cost: terminal?.cost)
                }
            }
            var req = URLRequest(url: endpoint.appendingPathComponent(path))
            req.httpMethod = "POST"
            req.httpBody = data
            req.timeoutInterval = remaining
            req.assumesHTTP3Capable = true
            if !credential.isEmpty { req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization") }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !direct && !isLocalOpenAI {
                req.setValue(Self.projectURL, forHTTPHeaderField: "HTTP-Referer")
                req.setValue("ras-computer-use", forHTTPHeaderField: "X-Title")
            }
            let t0 = DispatchTime.now()
            let metrics = MetricsCollector(restrictRedirectsToLoopback: restrictRedirectsToLoopback)
            do {
                let (respData, response) = try await Self.data(session, req, metrics, within: remaining)
                try Task.checkCancellation()
                let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let json = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any]
                let providerError = json?["error"]
                if status != 200 || (providerError != nil && !(providerError is NSNull)) {
                    let errorCode = (providerError as? [String: Any])?["code"]
                    let effectiveStatus = status == 200 ? Self.numericCode(errorCode) ?? status : status
                    terminal = (status == 200 ? "provider error \(effectiveStatus)" : "http \(status)", Self.reportedCost(json))
                    record(model, purpose, ms, status, terminal!.outcome, metrics.reused, attempt)
                    let diagnostic = diagnostic(json, service: service, status: status, requestBody: data)
                    let retryAfter = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                    health.refused(provider, model: model, status: effectiveStatus, retryAfter: retryAfter, request: data.hashValue)
                    if [401, 402, 403].contains(effectiveStatus) {
                        if direct { throw ModelError.unavailable("Inception rejected the API key (invalid, missing or out of credits); \(diagnostic)") }
                        // OpenRouter's 403 refuses this request (moderation, a guardrail, a key limit), not the key.
                        if effectiveStatus == 403 { throw ModelError.unavailable(diagnostic) }
                        throw ModelError.unauthorized
                    }
                    if Self.retryableStatuses.contains(effectiveStatus), attempt == 1 {
                        // A rate limit lasts longer than a hiccup: wait what the provider asks (or 2 s) if the deadline allows.
                        var pause = Double.random(in: 0.08...0.25)
                        if effectiveStatus == 429 {
                            let asked = retryAfter ?? 2
                            // Another route can answer now, and a wait the deadline cannot fit would only end in the same
                            // limit: fail at once instead.
                            guard !failover, asked <= deadline - Date().timeIntervalSince(started) - 1 else { throw ModelError.unavailable(diagnostic) }
                            pause = asked
                        }
                        try await Task.sleep(nanoseconds: UInt64(pause * 1e9))
                        continue
                    }
                    if Self.retryableStatuses.contains(effectiveStatus) { throw ModelError.unavailable(diagnostic) }
                    throw ModelError.invalidResponse(diagnostic)
                }
                guard let json else {
                    terminal = ("invalid", nil)
                    record(model, purpose, ms, status, "invalid", metrics.reused, attempt)
                    throw ModelError.invalidResponse("\(service) HTTP \(status): not a JSON object")
                }
                // The route answered: whatever the answer is worth, it is alive.
                health.succeeded(provider, model: model, latencyMs: probe == nil ? ms : nil)
                if validateChat, let reason = Self.invalidChatReason(json) {
                    terminal = ("invalid", Self.reportedCost(json))
                    record(model, purpose, ms, status, "invalid", metrics.reused, attempt)
                    throw ModelError.invalidResponse("\(diagnostic(json, service: service, status: status, requestBody: data)); \(reason)")
                }
                var usage = Self.usage(json, model: model, latencyMs: ms)
                usage.requestId = requestId
                terminal = ("ok", usage.costReported ? usage.cost : nil)
                telemetry.record(.init(ts: Date(), model: model, purpose: purpose, latencyMs: ms, inputTokens: usage.inputTokens,
                                       outputTokens: usage.outputTokens, cost: usage.costReported ? usage.cost : nil, outcome: "ok", status: status,
                                       reusedConnection: metrics.reused, attempt: attempt))
                return (JSONObject(dict: json), usage)
            } catch let e as URLError where e.code != .cancelled {
                let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
                terminal = (e.code == .timedOut ? "timeout" : "transport \(e.code.rawValue)", nil)
                record(model, purpose, ms, nil, "transport \(e.code.rawValue)", metrics.reused, attempt)
                health.stumbled(provider, model: model)
                if e.code == .timedOut { throw ModelError.timeout("\(purpose) (\(Int(ms)) ms)") }
                if attempt == 1 {
                    try await Task.sleep(nanoseconds: UInt64.random(in: 50_000_000...200_000_000))
                    continue
                }
                throw ModelError.unavailable("\(model): \(e.code)")
            }
        }
    }

    private static func invalidChatReason(_ json: [String: Any]) -> String? {
        guard let choices = json["choices"] as? [[String: Any]], let first = choices.first else { return "no choices" }
        if let finish = first["finish_reason"] as? String, ["error", "content_filter"].contains(finish) {
            return "finish_reason \(finish)"
        }
        if let error = first["error"], !(error is NSNull) { return "choice contains an error" }
        guard let message = first["message"] as? [String: Any], let content = message["content"] as? String,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "no content" }
        return nil
    }

    private static func numericCode(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private func diagnostic(_ json: [String: Any]?, service: String, status: Int, requestBody: Data) -> String {
        let choices = json?["choices"] as? [[String: Any]]
        let error = json?["error"] as? [String: Any] ?? choices?.first?["error"] as? [String: Any] ?? [:]
        var fields = ["\(service) HTTP \(status)"]
        if let code = error["code"], let safe = Self.identifier(code) { fields.append("code=\(redactKeys(safe))") }
        if let message = error["message"] as? String {
            let request = (try? JSONSerialization.jsonObject(with: requestBody)) as? [String: Any] ?? [:]
            var redacted = redactKeys(message)
            for text in Self.requestText(request) where !text.isEmpty {
                redacted = redacted.replacingOccurrences(of: text, with: "‹request content redacted›")
            }
            redacted = redacted.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            fields.append("message=\(redacted.prefix(300))")
        }
        let metadata = error["metadata"] as? [String: Any] ?? [:]
        if let id = json?["id"] ?? json?["request_id"] ?? metadata["generation_id"] ?? metadata["request_id"],
           let safe = Self.identifier(id) { fields.append("id=\(redactKeys(safe))") }
        return fields.joined(separator: "; ")
    }

    private func redactKeys(_ text: String) -> String {
        Secrets.redact(Secrets.redact(text, key: key), key: inceptionKey)
    }

    private static func identifier(_ value: Any) -> String? {
        let text: String
        if let string = value as? String { text = string }
        else if let number = value as? NSNumber { text = number.stringValue }
        else { return nil }
        return text.range(of: #"^[A-Za-z0-9_.:-]{1,160}$"#, options: .regularExpression) == nil ? nil : text
    }

    private static func requestText(_ request: [String: Any]) -> [String] {
        var texts = (request["state"] as? [String]) ?? []
        for message in request["messages"] as? [[String: Any]] ?? [] {
            if let content = message["content"] as? String { texts.append(content) }
            for part in message["content"] as? [[String: Any]] ?? [] {
                if let text = part["text"] as? String { texts.append(text) }
            }
        }
        return texts.sorted { $0.count > $1.count }
    }

    /// `timeoutInterval` only limits the silence between packets; this bounds the whole request.
    static func data(_ session: URLSession, _ req: URLRequest, _ metrics: MetricsCollector, within seconds: TimeInterval) async throws -> (Data, URLResponse) {
        try await withThrowingTaskGroup(of: (Data, URLResponse)?.self) { group in
            group.addTask { try await session.data(for: req, delegate: metrics) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let r = first else { throw URLError(.timedOut) }
            return r
        }
    }

    private func record(_ model: String, _ purpose: String, _ ms: Double, _ status: Int?, _ outcome: String, _ reused: Bool?, _ attempt: Int) {
        telemetry.record(.init(ts: Date(), model: model, purpose: purpose, latencyMs: ms, inputTokens: 0, outputTokens: 0, cost: nil,
                               outcome: outcome, status: status, reusedConnection: reused, attempt: attempt))
    }

    /// The cost the provider reported for a response, nil when it reported none (unknown, which is not zero).
    static func reportedCost(_ json: [String: Any]?) -> Double? {
        let u = json?["usage"] as? [String: Any] ?? [:]
        return (u["cost"] as? Double) ?? (u["cost"] as? NSNumber)?.doubleValue
    }

    static func usage(_ json: [String: Any], model: String, latencyMs: Double) -> ModelUsage {
        let u = json["usage"] as? [String: Any] ?? [:]
        let input = (u["prompt_tokens"] as? Int) ?? (u["input_tokens"] as? Int) ?? 0
        let output = (u["completion_tokens"] as? Int) ?? (u["output_tokens"] as? Int) ?? 0
        let cost = reportedCost(json)
        return ModelUsage(model: model, latencyMs: latencyMs, inputTokens: input, outputTokens: output, cost: cost ?? 0, costReported: cost != nil)
    }
}

/// Session-level redirect guard rejecting any HTTP redirect away from loopback hosts under `local_only`.
final class LoopbackRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let url = request.url, OpenRouterClient.isLoopback(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

/// Captures URLSessionTaskMetrics to report whether a request reused a warm connection, and enforces loopback-only
/// redirect blocking when attached to a `local_only` client.
final class MetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let restrictRedirectsToLoopback: Bool
    private var _reused: Bool?
    var reused: Bool? { lock.withLock { _reused } }

    init(restrictRedirectsToLoopback: Bool = false) {
        self.restrictRedirectsToLoopback = restrictRedirectsToLoopback
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock { _reused = metrics.transactionMetrics.last?.isReusedConnection }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if restrictRedirectsToLoopback {
            if let url = request.url, OpenRouterClient.isLoopback(url) {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
            return
        }
        completionHandler(request)
    }
}
