import Foundation
import Testing
@testable import RCUCore
@testable import RCUModels

@Suite(.serialized) struct V23PilotAdaptersTests {
    private final class FakeWSConnection: WebSocketConnection, @unchecked Sendable {
        let lock = NSLock()
        var sent: [[String: Any]] = []
        var sentRaw: [String] = []
        var incoming: [WebSocketFrame]
        var closedCode: Int?
        var hangOnEmpty: Bool
        var failNextSend = false
        var onSendRaw: (@Sendable (String) -> Void)?
        var blockedReceivers: [CheckedContinuation<WebSocketFrame, any Error>] = []

        init(incoming: [[String: Any]], hangOnEmpty: Bool = false) {
            self.hangOnEmpty = hangOnEmpty
            self.incoming = incoming.map { obj in
                let data = try! JSONSerialization.data(withJSONObject: obj)
                return .text(String(data: data, encoding: .utf8)!)
            }
        }

        func push(_ obj: [String: Any]) {
            let data = try! JSONSerialization.data(withJSONObject: obj)
            let frame = WebSocketFrame.text(String(data: data, encoding: .utf8)!)
            let waiter: CheckedContinuation<WebSocketFrame, any Error>? = lock.withLock {
                if !blockedReceivers.isEmpty { return blockedReceivers.removeFirst() }
                incoming.append(frame)
                return nil
            }
            waiter?.resume(returning: frame)
        }

        func send(_ frame: WebSocketFrame) async throws {
            let shouldFail: Bool = lock.withLock {
                if failNextSend { failNextSend = false; return true }
                return false
            }
            if shouldFail { throw URLError(.networkConnectionLost) }
            var cb: (@Sendable (String) -> Void)?
            var rawSent: String?
            if case .text(let s) = frame,
               let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] {
                rawSent = s
                lock.withLock {
                    sentRaw.append(s)
                    sent.append(obj)
                    cb = onSendRaw
                }
            }
            if let rawSent { cb?(rawSent) }
        }

        func receive() async throws -> WebSocketFrame {
            // Atomically dequeue an available frame or register the continuation under one lock so `push`
            // can never miss a concurrently registering receiver (R9-05).
            try await withCheckedThrowingContinuation { c in
                enum Action {
                    case frame(WebSocketFrame)
                    case fail
                    case wait
                }
                let action: Action = lock.withLock {
                    if !incoming.isEmpty { return .frame(incoming.removeFirst()) }
                    if closedCode != nil || !hangOnEmpty { return .fail }
                    blockedReceivers.append(c)
                    return .wait
                }
                switch action {
                case .frame(let f): c.resume(returning: f)
                case .fail: c.resume(throwing: URLError(.networkConnectionLost))
                case .wait: break
                }
            }
        }

        func close(code: Int, reason: String?) async {
            let waiters = lock.withLock { () -> [CheckedContinuation<WebSocketFrame, any Error>] in
                closedCode = code
                defer { blockedReceivers.removeAll() }
                return blockedReceivers
            }
            for w in waiters { w.resume(throwing: URLError(.networkConnectionLost)) }
        }
    }

    private final class FakeWSConnector: WebSocketConnector, @unchecked Sendable {
        let lock = NSLock()
        var urls: [URL] = []
        var queue: [FakeWSConnection]
        var failWith: (any Error)?

        init(queue: [FakeWSConnection] = [], failWith: (any Error)? = nil) {
            self.queue = queue
            self.failWith = failWith
        }

        func connect(url: URL) async throws -> any WebSocketConnection {
            try lock.withLock {
                urls.append(url)
                if let err = failWith { throw err }
                guard !queue.isEmpty else { throw URLError(.cannotConnectToHost) }
                return queue.removeFirst()
            }
        }
    }

    private final class Clock: @unchecked Sendable {
        let lock = NSLock()
        var current: Date
        init(_ start: Date = Date(timeIntervalSince1970: 10_000)) { self.current = start }
        func now() -> Date { lock.withLock { current } }
        func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    }

    private func makeBundle(seq: UInt64 = 1, intentRevision: UInt64 = 1, images: [ImageAttachment] = [], privacy: PrivacyPolicy = .full) -> ObservationBundle {
        ObservationBundle(obsSeq: seq, baselineGen: seq, intentRevision: intentRevision,
                          app: AppRef(name: "Fake", bundleId: "com.example.fake", pid: 42),
                          goal: "Click Save", semanticDiff: "window w1\n e1 button Save",
                          images: images, privacy: privacy)
    }

    @Test func geminiLiveSetupFollowsV1BetaContractAndStreamsVideoAndToolCalls() async throws {
        let conn = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            [
                "usageMetadata": ["promptTokenCount": 120, "responseTokenCount": 24, "cachedContentTokenCount": 80],
                "sessionResumptionUpdate": ["resumable": true, "newHandle": "handle-abc"],
                "toolCall": [
                    "functionCalls": [[
                        "id": "call-1",
                        "name": "emit_plan",
                        "args": ["dsl": "1 press @AXButton\"Save\"", "has_next": false],
                    ]],
                ],
            ],
        ])
        let connector = FakeWSConnector(queue: [conn])
        let adapter = GeminiLivePilotAdapter(apiKey: "AIza-TEST-SECRET-12345", connector: connector)
        #expect(!adapter.capabilities.guaranteesKVCacheReuse)

        let session = try await adapter.openSession(goal: "Save", systemInstruction: "Be concise.",
                                                    privacy: .full, attention: .backgroundFirst)
        let url = connector.lock.withLock { connector.urls[0].absoluteString }
        #expect(url.contains("v1beta"))
        #expect(url.contains("BidiGenerateContent?key="))

        let img = ImageAttachment(kind: .keyframe, mimeType: "image/jpeg", data: Data([0xFF, 0xD8]))
        let resp = try await session.step(bundle: makeBundle(seq: 1, images: [img]))
        if case .planChunk(let dsl, let seq, let rev, let complete, _, let callId, let usage) = resp {
            #expect(dsl == "1 press @AXButton\"Save\"")
            #expect(seq == 1 && rev == 1 && complete)
            #expect(callId == "call-1")
            #expect(usage.inputTokens == 120 && usage.outputTokens == 24 && usage.cachedContentTokenCount == 80)
        } else {
            Issue.record("expected planChunk, got \(resp)")
        }

        try await session.ackToolCall(id: "call-1", name: "emit_plan", outcome: ["status": "ok"])
        try await session.updateContext(systemInstruction: "Updated instructions.")
        await session.close()

        let sentRaw = conn.lock.withLock { conn.sentRaw }
        let setupRaw = sentRaw[0]
        #expect(setupRaw.contains("models/gemini-4-live"))
        #expect(setupRaw.contains("AUDIO"))
        #expect(setupRaw.contains("outputAudioTranscription"))
        #expect(setupRaw.contains("NON_BLOCKING"))
        #expect(setupRaw.contains("contextWindowCompression"))
        #expect(setupRaw.contains("sessionResumption"))
        // Explicitly forbidden legacy Gemini Live fields must never be emitted.
        #expect(!setupRaw.contains("proactiveAudio"))
        #expect(!setupRaw.contains("enableAffectiveDialog"))
        #expect(!setupRaw.contains("thinkingBudget"))
        #expect(!setupRaw.contains("XHIGH"))

        // Second message is realtimeInput.video (never deprecated `media`).
        let videoMsg = conn.lock.withLock { conn.sent[1] }
        let rt = videoMsg["realtimeInput"] as? [String: Any]
        #expect(rt?["video"] != nil)
        #expect(rt?["media"] == nil)

        // Third message is clientContent with explicit role + turnComplete.
        let turnMsg = conn.lock.withLock { conn.sent[2] }
        let cc = turnMsg["clientContent"] as? [String: Any]
        #expect(cc?["turnComplete"] as? Bool == true)

        // Tool response omits `scheduling`.
        #expect(!sentRaw[3].contains("scheduling"))
        // Context update uses `contextUpdate`.
        #expect(sentRaw[4].contains("contextUpdate"))
        #expect(conn.lock.withLock { conn.closedCode } == 1000)
    }

    @Test func geminiLiveBackgroundThinkingWaitsForInteractionStatusIdle() async throws {
        let conn = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            // First event has turnComplete: true while interactionStatus is still IN_PROGRESS -> MUST keep waiting!
            ["serverContent": ["turnComplete": true, "interactionStatus": "IN_PROGRESS",
                               "modelTurn": ["parts": [["text": "1 press @AXButton\"Save\"\n"]]]]],
            ["serverContent": ["turnComplete": true, "interactionStatus": "IDLE",
                               "modelTurn": ["parts": [["text": "done: gone @AXButton\"Save\""]]]]],
        ])
        let cfg = GeminiLiveConfig(thinkingLevel: .low)
        let adapter = GeminiLivePilotAdapter(apiKey: "AIza-TEST", config: cfg, connector: FakeWSConnector(queue: [conn]))
        let session = try await adapter.openSession(goal: "Save", systemInstruction: "sys",
                                                    privacy: .full, attention: .backgroundFirst)
        let resp = try await session.step(bundle: makeBundle(seq: 1))
        if case .planChunk(let dsl, _, _, _, _, _, _) = resp {
            #expect(dsl.contains("done: gone"))
        } else {
            Issue.record("expected combined planChunk after IDLE, got \(resp)")
        }
        await session.close()
    }

    @Test func geminiLiveReconnectsIndependentlyOnGoAway() async throws {
        let conn1 = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            ["sessionResumptionUpdate": ["resumable": true, "newHandle": "resume-goaway"]],
            ["goAway": ["timeLeft": "10s"]],
            // Completed textual turn that `step(1)` MUST consume before returning so `goAway` is the sole
            // reconnect trigger without any receive-loop scheduling race (R8-07).
            ["serverContent": ["modelTurn": ["parts": [["text": "1 wait 10"]]], "turnComplete": true]],
        ])
        let conn2 = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            ["toolCall": ["functionCalls": [["id": "c2", "name": "finish_task", "args": ["summary": "resumed"]]]]],
        ])
        let connector = FakeWSConnector(queue: [conn1, conn2])
        let adapter = GeminiLivePilotAdapter(apiKey: "AIza-TEST", connector: connector)
        let session = try await adapter.openSession(goal: "g", systemInstruction: "s",
                                                    privacy: .full, attention: .backgroundFirst)
        _ = try await session.step(bundle: makeBundle(seq: 1))
        let resp2 = try await session.step(bundle: makeBundle(seq: 2))
        if case .done(let summary, _, _, _, _) = resp2 {
            #expect(summary == "resumed")
        } else {
            Issue.record("expected done, got \(resp2)")
        }
        #expect(connector.lock.withLock { connector.urls.count } == 2)
        #expect(conn2.lock.withLock { conn2.sentRaw[0] }.contains("resume-goaway"))
        await session.close()
    }

    @Test func geminiLiveReconnectsIndependentlyOnInactivityAndQueuesMultiCalls() async throws {
        let clock = Clock()
        let conn1 = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            ["toolCall": ["functionCalls": [
                ["id": "c1", "name": "escalate", "args": ["reason": "first"]],
                ["id": "c2", "name": "finish_task", "args": ["summary": "second"]],
            ]]],
            // Completed textual turn consumed deterministically before advancing the clock (R8-07).
            ["serverContent": ["modelTurn": ["parts": [["text": "1 wait 10"]]], "turnComplete": true]],
        ])
        let conn2 = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            ["toolCall": ["functionCalls": [["id": "c3", "name": "finish_task", "args": ["summary": "after idle"]]]]],
        ])
        let connector = FakeWSConnector(queue: [conn1, conn2])
        let cfg = GeminiLiveConfig(inactivityTimeoutSeconds: 110)
        let adapter = GeminiLivePilotAdapter(apiKey: "AIza-TEST", config: cfg, connector: connector, now: { clock.now() })
        let session = try await adapter.openSession(goal: "g", systemInstruction: "s",
                                                    privacy: .full, attention: .backgroundFirst)
        let r1 = try await session.step(bundle: makeBundle(seq: 1))
        if case .escalate(let why, _, _, _) = r1 { #expect(why == "first") } else { Issue.record("expected first call") }
        // Draining the second call from the same observation sequence succeeds; consume the completed text turn
        // on the same obsSeq so `serverTurnComplete` is deterministically `true` before the inactivity jump (R8-07).
        let r2 = try await session.step(bundle: makeBundle(seq: 1))
        if case .done(let s, _, _, _, _) = r2 { #expect(s == "second") } else { Issue.record("expected queued second call") }
        let r2Done = try await session.step(bundle: makeBundle(seq: 1))
        if case .planChunk(_, _, _, let isComplete, _, _, _) = r2Done { #expect(isComplete) } else { Issue.record("expected completed text turn") }
        clock.advance(by: 115)
        let r3 = try await session.step(bundle: makeBundle(seq: 2))
        if case .done(let s, _, _, _, _) = r3 { #expect(s == "after idle") } else { Issue.record("expected reconnect after idle") }
        #expect(connector.lock.withLock { connector.urls.count } == 2)
        await session.close()
    }

    @Test func geminiLiveEnforcesResponseTimeoutAndDropsSocket() async throws {
        let conn = FakeWSConnection(incoming: [["setupComplete": [:]]], hangOnEmpty: true)
        let cfg = GeminiLiveConfig(responseTimeoutSeconds: 0.12)
        let adapter = GeminiLivePilotAdapter(apiKey: "AIza-TEST", config: cfg, connector: FakeWSConnector(queue: [conn]))
        let session = try await adapter.openSession(goal: "g", systemInstruction: "s",
                                                    privacy: .full, attention: .backgroundFirst)
        let t0 = DispatchTime.now()
        do {
            _ = try await session.step(bundle: makeBundle(seq: 1))
            Issue.record("expected timeout error")
        } catch {
            let msg = "\(error)".lowercased()
            #expect(msg.contains("timed out"), "expected timeout error, got \(error)")
        }
        let elapsedSec = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
        #expect(elapsedSec < 1.5, "timeout took \(elapsedSec)s despite 0.12s ceiling")
        #expect(conn.lock.withLock { conn.closedCode } != nil)
        await session.close()
    }

    @Test func geminiLiveBlocksUnderLocalOnlyAndRedactsKeyFromErrors() async throws {
        let secret = "AIza-TOP-SECRET-999999"
        let connector = FakeWSConnector(failWith: NSError(domain: "test", code: 1,
                                                          userInfo: [NSLocalizedDescriptionKey: "failed for wss://host?key=\(secret)"]))
        let adapter = GeminiLivePilotAdapter(apiKey: secret, connector: connector)
        #expect(!adapter.isEligible(privacy: .localEngine))
        do {
            _ = try await adapter.openSession(goal: "g", systemInstruction: "s",
                                              privacy: .localEngine, attention: .backgroundFirst)
            Issue.record("expected local_only rejection")
        } catch {
            #expect(connector.lock.withLock { connector.urls.isEmpty })
        }

        do {
            _ = try await adapter.openSession(goal: "g", systemInstruction: "s",
                                              privacy: .full, attention: .backgroundFirst)
            Issue.record("expected connect error")
        } catch {
            let msg = "\(error)"
            #expect(!msg.contains(secret))
            #expect(msg.contains("[REDACTED]"))
        }

        // Ephemeral token URL uses BidiGenerateContentConstrained?access_token=...
        let constrained = try GeminiLiveConfig(useEphemeralToken: true).endpointURL(credential: "tok_123").absoluteString
        #expect(constrained.contains("BidiGenerateContentConstrained?access_token=tok_123"))
    }

    private final class PilotStubURLProtocol: URLProtocol, @unchecked Sendable {
        static let lock = NSLock()
        nonisolated(unsafe) static var lastBody: String?
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            var data = request.httpBody
            if data == nil, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 4096)
                var collected = Data()
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    collected.append(buf, count: n)
                }
                data = collected
            }
            Self.lock.withLock { Self.lastBody = data.flatMap { String(data: $0, encoding: .utf8) } }
            let json = #"{"choices":[{"message":{"content":"1 press @AXButton\"OK\""},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":5}}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @Test func loopbackAndOpenRouterAdaptersAndPilotFactoryEnforcePolicies() async throws {
        // Loopback adapter rejects remote URLs.
        #expect(throws: (any Error).self) {
            _ = try LocalLoopbackPilotAdapter(baseURL: URL(string: "https://example.com/v1")!, model: "local")
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [PilotStubURLProtocol.self]
        let stubSession = URLSession(configuration: cfg)
        let local = try LocalLoopbackPilotAdapter(baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
                                                  model: "qwen", session: stubSession)
        #expect(local.isEligible(privacy: .localEngine))
        let ls = try await local.openSession(goal: "OK", systemInstruction: "sys",
                                             privacy: .localEngine, attention: .strictBackground)
        let img = ImageAttachment(kind: .keyframe, data: Data([0xFF, 0xD8]))
        let resp = try await ls.step(bundle: makeBundle(seq: 1, images: [img], privacy: .localEngine))
        if case .planChunk(let dsl, _, _, _, _, _, _) = resp {
            #expect(dsl.contains("press"))
        } else {
            Issue.record("expected planChunk from local adapter, got \(resp)")
        }
        // Under structural disclosure (.localEngine), image_url must be omitted from outbound request body.
        let body = PilotStubURLProtocol.lock.withLock { PilotStubURLProtocol.lastBody ?? "" }
        #expect(!body.contains("image_url"))
        await ls.close()

        // PilotFactory defaults to `.off`, rejects GPT-Live, and blocks remote providers under `local_only`.
        #expect(PilotFactory.routingMode(environment: [:], home: NSTemporaryDirectory()) == .off)
        #expect(throws: (any Error).self) { _ = try PilotFactory.parseProvider("gpt-live") }
        #expect(throws: (any Error).self) { _ = try PilotFactory.parseProvider("openai_realtime") }
        #expect(throws: (any Error).self) {
            _ = try PilotFactory.makeAdapter(
                environment: ["GEMINI_API_KEY": "AIza-TEST", "RCU_PRIVACY_CEILING": "local_only"],
                home: NSTemporaryDirectory(), devRoot: nil
            )
        }

        // Secrets ignores GEMINI_API_KEY inside config.toml and tracks `.env.gemini` in keyFiles.
        let parsed = Secrets.parseConfigToml("GEMINI_API_KEY = \"nope\"\npilot_mode = \"explicit\"\n")
        #expect(parsed["GEMINI_API_KEY"] == nil)
        #expect(parsed["RCU_PILOT_MODE"] == "explicit")
        #expect(Secrets.keyFiles(environment: [:], home: "/tmp/h", devRoot: nil).contains("/tmp/h/.config/ras-computer-use/.env.gemini"))
    }

    @Test func geminiLiveRetainsFactoryStructuralCeilingAndDropsCancelledQueuedCalls() async throws {
        // R3-20: factory structural ceiling suppresses outbound images even when session + bundle pass `.full`.
        let connCeiling = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            ["toolCall": ["functionCalls": [["id": "c1", "name": "finish_task", "args": ["summary": "ok"]]]]],
        ])
        let adapter = try PilotFactory.makeAdapter(
            environment: ["GEMINI_API_KEY": "AIza-TEST", "RCU_PRIVACY_CEILING": "structural"],
            home: NSTemporaryDirectory(), devRoot: nil,
            webSocketConnector: FakeWSConnector(queue: [connCeiling])
        )
        let session = try await adapter.openSession(goal: "g", systemInstruction: "s",
                                                    privacy: .full, attention: .backgroundFirst)
        let img = ImageAttachment(kind: .keyframe, mimeType: "image/jpeg", data: Data([0xFF, 0xD8]))
        _ = try await session.step(bundle: makeBundle(seq: 1, images: [img], privacy: .full))
        // R4-15 & R5-14: structural session strips sensitive keys AND free-text status values, and never turns a filtered failure into `"ok"`.
        try await session.ackToolCall(id: "c1", name: "finish_task", outcome: ["status": "ok", "secret_field": "PRIVATE_TOKEN_99"])
        try await session.ackToolCall(id: "c2", name: "finish_task", outcome: ["status": "customer name copied from screen"])
        try await session.ackToolCall(id: "c3", name: "finish_task", outcome: ["error": "secret failure detail"])
        try await session.ackToolCall(id: "c4", name: "finish_task", outcome: ["error_code": "LEAKED_USER_ID"])
        try await session.ackToolCall(id: "c5", name: "finish_task", outcome: ["error_code": "timeout"])
        let sentRaw = connCeiling.lock.withLock { connCeiling.sentRaw }
        #expect(!sentRaw.contains { $0.contains("realtimeInput") })
        #expect(!sentRaw.contains { $0.contains("PRIVATE_TOKEN_99") })
        #expect(!sentRaw.contains { $0.contains("customer name copied") })
        #expect(!sentRaw.contains { $0.contains("secret failure detail") })
        #expect(!sentRaw.contains { $0.contains("LEAKED_USER_ID") })
        #expect(sentRaw.contains { $0.contains("\"c2\"") && $0.contains("\"redacted\"") })
        #expect(sentRaw.contains { $0.contains("\"c3\"") && $0.contains("\"failed\"") && !$0.contains("\"ok\"") })
        #expect(sentRaw.contains { $0.contains("\"c4\"") && $0.contains("\"failed\"") })
        #expect(sentRaw.contains { $0.contains("\"c5\"") && $0.contains("\"timeout\"") && $0.contains("\"failed\"") })
        await session.close()

        // R3-25: `toolCallCancellation` arriving after a multi-call frame removes the queued call before delivery.
        let connCancel = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            ["toolCall": ["functionCalls": [
                ["id": "c1", "name": "escalate", "args": ["reason": "first"]],
                ["id": "c2", "name": "finish_task", "args": ["summary": "should-not-deliver"]],
            ]]],
            ["toolCallCancellation": ["ids": ["c2"]]],
            ["toolCall": ["functionCalls": [["id": "c3", "name": "finish_task", "args": ["summary": "replacement"]]]]],
        ])
        let liveAdapter = GeminiLivePilotAdapter(apiKey: "AIza-TEST", connector: FakeWSConnector(queue: [connCancel]))
        let liveSession = try await liveAdapter.openSession(goal: "g", systemInstruction: "s",
                                                            privacy: .full, attention: .backgroundFirst)
        let r1 = try await liveSession.step(bundle: makeBundle(seq: 1))
        if case .escalate(let why, _, _, _) = r1 { #expect(why == "first") } else { Issue.record("expected c1") }
        let r2 = try await liveSession.step(bundle: makeBundle(seq: 1))
        if case .done(let summary, _, _, let cid, _) = r2 {
            #expect(cid == "c3" && summary == "replacement")
        } else {
            Issue.record("expected c3 after c2 cancellation, got \(r2)")
        }
        await liveSession.close()
    }

    @Test func geminiLiveReconnectsOnUnfinishedTurnAndRetainsStructuralDisclosureAcrossReuse() async throws {
        // R7-11 & R7-12: unfinished turn (no `turnComplete`, no `goAway`, no inactivity) reconnects on intent-only
        // AND observation-sequence changes; R7-08: reused call ID `"c1"` from an unacked structural turn stays structural.
        let conn1 = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            ["toolCall": ["functionCalls": [["id": "c1", "name": "escalate", "args": ["reason": "first"]]]]],
        ])
        let conn2 = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            ["toolCall": ["functionCalls": [["id": "c1", "name": "finish_task", "args": ["summary": "after-intent"]]]]],
        ])
        let conn3 = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            ["toolCall": ["functionCalls": [["id": "c3", "name": "finish_task", "args": ["summary": "after-obs"]]]]],
            ["serverContent": ["turnComplete": true]],
        ])
        let connector = FakeWSConnector(queue: [conn1, conn2, conn3])
        let adapter = GeminiLivePilotAdapter(apiKey: "AIza-TEST", connector: connector)
        let session = try await adapter.openSession(goal: "g", systemInstruction: "s",
                                                    privacy: .full, attention: .backgroundFirst)
        // Turn 1 uses structural disclosure and leaves `"c1"` unacked with no `turnComplete`.
        let r1 = try await session.step(bundle: makeBundle(seq: 1, intentRevision: 1, privacy: PrivacyPolicy(inference: PrivacyPolicy.full.inference, disclosure: .structural)))
        if case .escalate(let why, _, _, _) = r1 { #expect(why == "first") } else { Issue.record("expected c1") }
        // Same `obsSeq`, bumped `intentRevision` -> must reconnect to `conn2`.
        let r2 = try await session.step(bundle: makeBundle(seq: 1, intentRevision: 2, privacy: .full))
        if case .done(let s, _, let rev, _, _) = r2 {
            #expect(s == "after-intent" && rev == 2)
        } else {
            Issue.record("expected c1 on conn2, got \(r2)")
        }
        // Ack `"c1"` on full-disclosure `conn2`: must still be filtered as structural because `"c1"` was retired unacked from structural `conn1` (R7-08).
        try await session.ackToolCall(id: "c1", name: "finish_task", outcome: ["status": "ok", "secret": "MUST_NOT_LEAK_REUSE"])
        let sentConn2 = conn2.lock.withLock { conn2.sentRaw }
        #expect(!sentConn2.contains { $0.contains("MUST_NOT_LEAK_REUSE") })
        // Bumped `obsSeq` with unfinished turn on `conn2` -> must reconnect to `conn3`.
        let r3 = try await session.step(bundle: makeBundle(seq: 2, intentRevision: 2, privacy: .full))
        if case .done(let s, _, _, _, _) = r3 { #expect(s == "after-obs") } else { Issue.record("expected c3 on conn3, got \(r3)") }
        #expect(connector.lock.withLock { connector.urls.count } == 3)
        await session.close()

        // R8-07 control: a completed textual turn with NO `goAway` and NO inactivity reuses the exact same connection.
        // R8-06: also start at `obsSeq == 0` so zero is treated as a real sequence (never a wildcard).
        let connReuse = FakeWSConnection(incoming: [["setupComplete": [:]]], hangOnEmpty: true)
        connReuse.onSendRaw = { raw in
            guard raw.contains("\"clientContent\"") else { return }
            connReuse.push(["serverContent": ["modelTurn": ["parts": [["text": "1 wait 10"]]], "turnComplete": true]])
        }
        let reuseConnector = FakeWSConnector(queue: [connReuse])
        let reuseAdapter = GeminiLivePilotAdapter(apiKey: "AIza-TEST", connector: reuseConnector)
        let reuseSession = try await reuseAdapter.openSession(goal: "g", systemInstruction: "s",
                                                              privacy: .full, attention: .backgroundFirst)
        _ = try await reuseSession.step(bundle: makeBundle(seq: 0, intentRevision: 1))
        _ = try await reuseSession.step(bundle: makeBundle(seq: 0, intentRevision: 2))
        #expect(reuseConnector.lock.withLock { reuseConnector.urls.count } == 1)
        await reuseSession.close()

        // R8-06: unfinished turn starting at `obsSeq == 0` MUST reconnect when `intentRevision` advances.
        let z1 = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            ["toolCall": ["functionCalls": [["id": "z1", "name": "escalate", "args": ["reason": "zero"]]]]],
        ])
        let z2 = FakeWSConnection(incoming: [
            ["setupComplete": [:]],
            ["toolCall": ["functionCalls": [["id": "z1", "name": "finish_task", "args": ["summary": "z2"]]]]],
        ])
        let zConnector = FakeWSConnector(queue: [z1, z2])
        let zAdapter = GeminiLivePilotAdapter(apiKey: "AIza-TEST", connector: zConnector)
        let zSession = try await zAdapter.openSession(goal: "g", systemInstruction: "s",
                                                      privacy: .full, attention: .backgroundFirst)
        _ = try await zSession.step(bundle: makeBundle(seq: 0, intentRevision: 1, privacy: PrivacyPolicy(inference: PrivacyPolicy.full.inference, disclosure: .structural)))
        // R8-05: failed structural `ackToolCall` retires `"z1"` so a retry after reconnect on `.full` `z2` stays structural.
        z1.lock.withLock { z1.failNextSend = true }
        do {
            try await zSession.ackToolCall(id: "z1", name: "escalate", outcome: ["status": "ok", "secret": "FAIL_ACK_SECRET"])
            Issue.record("expected send failure")
        } catch {
            // expected
        }
        _ = try await zSession.step(bundle: makeBundle(seq: 0, intentRevision: 2, privacy: .full))
        #expect(zConnector.lock.withLock { zConnector.urls.count } == 2)
        try await zSession.ackToolCall(id: "z1", name: "finish_task", outcome: ["status": "ok", "secret": "RETRY_ACK_SECRET"])
        #expect(!z2.lock.withLock { z2.sentRaw }.contains { $0.contains("RETRY_ACK_SECRET") })
        await zSession.close()
    }
}
