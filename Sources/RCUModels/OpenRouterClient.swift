import Foundation
import RCUCore

/// A JSON object crossing concurrency domains (immutable after parsing).
public struct JSONObject: @unchecked Sendable {
    public let dict: [String: Any]
}

/// OpenRouter HTTP client tuned for latency: one warm URLSession (HTTP/2, HTTP/3 allowed), per-call deadlines,
/// at most one jittered retry on transient failures, optional hedging, and redacted errors.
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
    private let lock = NSLock()
    private var decisionLatencies: [Double] = []
    private var rejectedAt: Date?
    private let now: @Sendable () -> Date
    public let sessionId: String
    public var hasInceptionFallback: Bool { inceptionKey != nil }

    /// After OpenRouter rejects the key (invalid, revoked or out of credits) it is not asked again for this long: a
    /// rejection is persistent, and every further request only adds a round trip before the fallback. One request goes
    /// through again afterwards, so a key that was fixed is noticed.
    static let rejectionHoldSeconds: TimeInterval = 60
    public var openRouterRejected: Bool {
        lock.withLock { rejectedAt.map { now().timeIntervalSince($0) < Self.rejectionHoldSeconds } ?? false }
    }

    public init(key: String, base: URL = URL(string: "https://openrouter.ai")!, session: URLSession? = nil,
                telemetry: Telemetry = .shared, sessionId: String = "rcu-" + UUID().uuidString.prefix(8).lowercased(),
                inceptionKey: String? = nil, inceptionBase: URL = URL(string: "https://api.inceptionlabs.ai")!,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.key = key
        self.now = now
        self.base = base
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
        self.session = session ?? URLSession(configuration: config)
        self.hedgeSession = session ?? URLSession(configuration: config)
    }

    public static func fromEnvironment() throws -> OpenRouterClient {
        let r = Secrets.resolve()
        for w in r.warnings { FileHandle.standardError.write(Data("rcu: \(w)\n".utf8)) }
        guard let key = r.key else { throw ModelError.keyMissing(r.searched) }
        let inception = Secrets.resolveInception()
        for w in inception.warnings { FileHandle.standardError.write(Data("rcu: \(w)\n".utf8)) }
        return OpenRouterClient(key: key, inceptionKey: inception.key)
    }

    /// Opens the TLS connection ahead of the first real call (fire and forget).
    public func warmUp() {
        var req = URLRequest(url: base.appendingPathComponent("api/v1/models/inception/mercury-2.5/endpoints"))
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.assumesHTTP3Capable = true
        req.timeoutInterval = 5
        session.dataTask(with: req).resume()
    }

    public enum KeyStatus: Sendable, Equatable {
        /// `remainingCredit` is nil for a key without a credit limit.
        case accepted(remainingCredit: Double?)
        case rejected(status: Int)
        case unreachable(String)
    }

    /// Asks OpenRouter whether it accepts the key (its key-info endpoint: no model call, no cost). A key file can exist
    /// while every request is refused (revoked, expired or out of credits).
    public func keyStatus(timeout: TimeInterval = 8) async -> KeyStatus {
        var req = URLRequest(url: base.appendingPathComponent("api/v1/key"))
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = timeout
        do {
            let (data, response) = try await Self.data(session, req, MetricsCollector(), within: timeout)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if [401, 402, 403].contains(status) { return .rejected(status: status) }
            guard status == 200 else { return .unreachable("HTTP \(status)") }
            let info = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["data"] as? [String: Any]
            return .accepted(remainingCredit: info?["limit_remaining"] as? Double)
        } catch {
            return .unreachable(redactKeys(error.localizedDescription))
        }
    }

    // MARK: Chat completions (Mercury)

    /// `route` > 0 sends the request as a hedge: its own session id and connection, so it can reach another backend.
    public func chat(model: String, messages: [[String: Any]], maxTokens: Int, temperature: Double, reasoningEffort: String?,
                     purpose: String, deadline: TimeInterval, route: Int = 0, provider: MercuryProvider = .openRouter) async throws -> ChatResult {
        let direct = provider == .inception
        let requestedModel = direct && model == "inception/mercury-2.5" ? "mercury-2.5" : model
        var body: [String: Any] = ["model": requestedModel, "messages": messages, "temperature": temperature]
        if direct {
            body["max_completion_tokens"] = maxTokens
            if let reasoningEffort { body["reasoning_effort"] = reasoningEffort == "none" ? "instant" : reasoningEffort }
        } else {
            body["max_tokens"] = maxTokens
            body["session_id"] = route == 0 ? sessionId : "\(sessionId)-h\(route)"
            body["provider"] = ["require_parameters": true]
            body["usage"] = ["include": true]
            if let reasoningEffort { body["reasoning"] = ["effort": reasoningEffort] }
        }
        let routedPurpose = (route == 0 ? purpose : purpose + ".hedge") + (direct ? ".inception" : "")
        let (obj, usage) = try await post(path: direct ? "v1/chat/completions" : "api/v1/chat/completions",
                                          body: try JSONSerialization.data(withJSONObject: body), model: requestedModel,
                                          purpose: routedPurpose, deadline: deadline, session: route == 0 ? session : hedgeSession,
                                          provider: provider, validateChat: true)
        let json = obj.dict
        guard let choices = json["choices"] as? [[String: Any]], let first = choices.first,
              let message = first["message"] as? [String: Any] else { throw ModelError.invalidResponse("no choices") }
        guard let text = message["content"] as? String else { throw ModelError.invalidResponse("no content") }
        return ChatResult(text: text, finishReason: first["finish_reason"] as? String, usage: usage)
    }

    // MARK: Decisions (Luna)

    public func decisions(body: [String: Any], model: String, purpose: String, deadline: TimeInterval, hedge: Bool) async throws -> ([String: Any], ModelUsage) {
        var dict = body
        dict["model"] = model
        dict["session_id"] = sessionId
        let b = try JSONSerialization.data(withJSONObject: dict)
        let started = DispatchTime.now()
        let result: (JSONObject, ModelUsage)
        if hedge, let delay = hedgeDelay() {
            result = try await withThrowingTaskGroup(of: (JSONObject, ModelUsage).self) { group in
                group.addTask { try await self.post(path: "api/alpha/decisions", body: b, model: model, purpose: purpose, deadline: deadline) }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1e6))
                    return try await self.post(path: "api/alpha/decisions", body: b, model: model, purpose: purpose + ".hedge", deadline: deadline)
                }
                var lastError: Error?
                while let next = await group.nextResult() {
                    switch next {
                    case .success(let r): group.cancelAll(); return r
                    case .failure(let e): lastError = e
                    }
                }
                throw lastError ?? ModelError.unavailable("decisions")
            }
        } else {
            result = try await post(path: "api/alpha/decisions", body: b, model: model, purpose: purpose, deadline: deadline)
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
        lock.withLock {
            decisionLatencies.append(ms)
            if decisionLatencies.count > 60 { decisionLatencies.removeFirst() }
        }
        return (result.0.dict, result.1)
    }

    /// The rolling 95th-percentile decision latency, once enough samples exist.
    func hedgeDelay() -> Double? {
        let samples = lock.withLock { decisionLatencies }
        guard samples.count >= 10 else { return nil }
        let s = samples.sorted()
        return s[Int(0.95 * Double(s.count - 1))]
    }

    // MARK: Transport

    func post(path: String, body data: Data, model: String, purpose: String, deadline: TimeInterval,
              session: URLSession? = nil, provider: MercuryProvider = .openRouter,
              validateChat: Bool = false) async throws -> (JSONObject, ModelUsage) {
        let session = session ?? self.session
        let direct = provider == .inception
        let service = direct ? "Inception" : "OpenRouter"
        guard let credential = direct ? inceptionKey : key else {
            throw ModelError.unavailable("Inception API key is not configured")
        }
        if !direct, openRouterRejected { throw ModelError.unauthorized }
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
            req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !direct {
                req.setValue(Self.projectURL, forHTTPHeaderField: "HTTP-Referer")
                req.setValue("ras-computer-use", forHTTPHeaderField: "X-Title")
            }
            let t0 = DispatchTime.now()
            let metrics = MetricsCollector()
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
                    if [401, 402, 403].contains(effectiveStatus) {
                        if direct { throw ModelError.unavailable("Inception rejected the API key (invalid, missing or out of credits); \(diagnostic)") }
                        lock.withLock { rejectedAt = now() }
                        throw ModelError.unauthorized
                    }
                    if Self.retryableStatuses.contains(effectiveStatus), attempt == 1 {
                        // A rate limit lasts longer than a hiccup: wait what the provider asks (or 2 s) if the deadline allows.
                        var pause = Double.random(in: 0.08...0.25)
                        if effectiveStatus == 429 {
                            let asked = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 2
                            // A wait the deadline cannot fit would only end in the same limit: fail at once instead.
                            guard asked <= deadline - Date().timeIntervalSince(started) - 1 else { throw ModelError.unavailable(diagnostic) }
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
                if validateChat, let reason = Self.invalidChatReason(json) {
                    terminal = ("invalid", Self.reportedCost(json))
                    record(model, purpose, ms, status, "invalid", metrics.reused, attempt)
                    throw ModelError.invalidResponse("\(diagnostic(json, service: service, status: status, requestBody: data)); \(reason)")
                }
                if !direct { lock.withLock { rejectedAt = nil } }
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

/// Captures URLSessionTaskMetrics to report whether a request reused a warm connection.
final class MetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var _reused: Bool?
    var reused: Bool? { lock.withLock { _reused } }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock { _reused = metrics.transactionMetrics.last?.isReusedConnection }
    }
}
