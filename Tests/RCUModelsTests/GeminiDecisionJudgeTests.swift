import Foundation
import os
import RCUCore
@testable import RCUModels
import Testing

@Suite("Gemini Decision 2 judge and ActionCritic")
struct GeminiDecisionJudgeTests {
    @Test func buildsValidMultimodalPayloadAndParsesFullRangeAnswers() throws {
        let body = try GeminiDecisionJudge.body(
            model: GeminiDecisionJudge.defaultModel,
            state: [.text("Check crop"), .jpeg(Data([0xFF, 0xD8, 0xFF]))],
            questions: [
                .yesNo("ok", "Did it land?"),
                .choice("dir", "Which direction?", ["keep": "Good", "left": "Nudge left"]),
                .score("q", "Quality?", ["Bad", "Good"]),
            ],
            imageResolution: .high
        )
        #expect(body["model"] as? String == "gemini-decision-2")
        let input = try #require(body["input"] as? [[String: Any]])
        #expect(input.count == 2)
        #expect(input[0]["type"] as? String == "text")
        #expect(input[1]["type"] as? String == "image")
        #expect(input[1]["mime_type"] as? String == "image/jpeg")
        #expect(input[1]["resolution"] as? String == "high")

        // gemini-decision-2 returns full [0, 1] noul (including 0.002 and 0.998) and 0 output tokens.
        let json: [String: Any] = [
            "answers": [
                "ok": ["type": "noul", "noul": 0.998, "confidence": 0.998],
                "dir": ["type": "choice", "choice": "keep", "probabilities": ["keep": 0.92, "left": 0.08], "confidence": 0.92],
                "q": ["type": "score", "score": 0.85, "probabilities": ["0": 0.15, "1": 0.85], "confidence": 0.85],
            ],
            "usage": ["total_input_tokens": 310, "total_output_tokens": 0, "total_tokens": 310],
        ]
        let parsed = try GeminiDecisionJudge.parse(json, questions: [
            .yesNo("ok", "Did it land?"),
            .choice("dir", "Which direction?", ["keep": "Good", "left": "Nudge left"]),
            .score("q", "Quality?", ["Bad", "Good"]),
        ])
        #expect(parsed.answers["ok"] == .yesNo(0.998))
        #expect(parsed.inputTokens == 310 && parsed.outputTokens == 0)
    }

    @Test func sendsKeyInHeaderOnlyRedactsErrorsAndHonorsRemoteImageFlag() async throws {
        let secret = "test-gemini-fake-key-987654321"
        let seenHeader = OSAllocatedUnfairLock<String?>(initialState: nil)
        let seenURL = OSAllocatedUnfairLock<String?>(initialState: nil)
        let judge = GeminiDecisionJudge(
            apiKey: secret,
            imageResolution: .low,
            remoteImages: true,
            telemetry: nil
        ) { req in
            seenHeader.withLock { $0 = req.value(forHTTPHeaderField: "x-goog-api-key") }
            seenURL.withLock { $0 = req.url?.absoluteString }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = #"{"answers":{"ok":{"type":"noul","noul":0.0,"confidence":1.0}},"usage":{"total_input_tokens":42,"total_output_tokens":0}}"#
            return (Data(payload.utf8), resp)
        }
        let verdict = try await judge.decide(state: [.text("t")], questions: [.yesNo("ok", "x")], sessionId: "s")
        #expect(verdict.answers["ok"] == .yesNo(0.0))
        #expect(verdict.usage.costReported == false && verdict.usage.outputTokens == 0)
        #expect(seenHeader.withLock { $0 } == secret)
        #expect(!(seenURL.withLock { $0 } ?? "").contains(secret))

        // HTTP 500 echoes secret -> must be redacted.
        let failing = GeminiDecisionJudge(apiKey: secret, telemetry: nil) { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data("upstream error for \(secret)".utf8), resp)
        }
        do {
            _ = try await failing.decide(state: [.text("t")], questions: [.yesNo("ok", "x")], sessionId: "s")
            Issue.record("expected error")
        } catch {
            #expect(!String(describing: error).contains(secret))
        }

        // HTTP 401 -> ModelError.unauthorized.
        let unauth = GeminiDecisionJudge(apiKey: secret, telemetry: nil) { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (Data(), resp)
        }
        await #expect(throws: ModelError.self) {
            _ = try await unauth.decide(state: [.text("t")], questions: [.yesNo("ok", "x")], sessionId: "s")
        }

        // remoteImages == false blocks JPEG input.
        let noImg = GeminiDecisionJudge(apiKey: secret, remoteImages: false, telemetry: nil) { _ in
            fatalError("must not send image")
        }
        await #expect(throws: ModelError.self) {
            _ = try await noImg.decide(state: [.jpeg(Data([1, 2]))], questions: [.yesNo("ok", "x")], sessionId: "s")
        }
    }

    @Test func judgeFactoryRoutesGeminiAndOpenRouterExplicitly() {
        let orClient = OpenRouterClient(key: "sk-test")
        let autoGem = JudgeFactory.makeJudge(remoteClient: orClient, preferLocal: false, localAvailable: false, geminiKey: "AIza-test")
        #expect(autoGem is GeminiDecisionJudge)

        let forcedOR = JudgeFactory.makeJudge(remoteClient: orClient, preferLocal: false, localAvailable: false, geminiKey: "AIza-test", provider: "openrouter")
        #expect(forcedOR is DecisionJudge)

        let gemOnly = JudgeFactory.makeJudge(remoteClient: nil, preferLocal: false, localAvailable: false, geminiKey: "AIza-test")
        #expect(gemOnly is GeminiDecisionJudge)
    }

    @Test func actionCriticDecidesKeepAndUndo() async throws {
        struct MockJudge: Judge {
            let answers: [String: Answer]
            func decide(state: [JudgeItem], questions: [Question], sessionId: String) async throws -> Verdict {
                Verdict(answers: answers, usage: ModelUsage(model: "gemini-decision-2", latencyMs: 140, inputTokens: 200, outputTokens: 0, costReported: false))
            }
        }
        let bad = ActionCritic(judge: MockJudge(answers: [
            "landed": .yesNo(0.08),
            "next_step": .choice("undo_and_retry", probabilities: ["undo_and_retry": 0.91], confidence: 0.91),
            "quality": .score(0.2, probabilities: ["0": 0.85, "1": 0.15], confidence: 0.88),
        ]))
        let badCrit = try await bad.evaluate(after: Data([1, 2]), intent: "eyelash", sessionId: "s")
        #expect(badCrit.shouldUndo)

        let good = ActionCritic(judge: MockJudge(answers: [
            "landed": .yesNo(0.96),
            "next_step": .choice("keep", probabilities: ["keep": 0.94], confidence: 0.94),
            "quality": .score(2.8, probabilities: ["2": 0.2, "3": 0.8], confidence: 0.9),
        ]))
        let goodCrit = try await good.evaluate(after: Data([1, 2]), intent: "eyelash", sessionId: "s")
        #expect(!goodCrit.shouldUndo && goodCrit.recommendation == .keep)
    }

    @Test func resolveGeminiFallsBackToPrivateDotEnvAndRejectsInsecureMode() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("rcu-gem-env-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let dotEnv = dir.appendingPathComponent(".env")
        let gemEnv = dir.appendingPathComponent(".env.gemini")

        // 0644 `.env` is refused with a single deduplicated chmod 600 warning.
        try Data("GEMINI_API_KEY=test-gem-from-dotenv\n".utf8).write(to: dotEnv)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dotEnv.path)
        let insecure = Secrets.resolveGemini(environment: [:], home: dir.path, devRoot: dir.path)
        #expect(insecure.key == nil)
        #expect(insecure.warnings.count == 1)
        #expect(insecure.warnings[0].contains("chmod 600"))

        // 0600 `.env` resolves cleanly.
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dotEnv.path)
        let fromDotEnv = Secrets.resolveGemini(environment: [:], home: dir.path, devRoot: dir.path)
        #expect(fromDotEnv.key == "test-gem-from-dotenv")
        #expect(fromDotEnv.source == dotEnv.path)
        #expect(fromDotEnv.warnings.isEmpty)

        // 0600 `.env.gemini` takes precedence over `.env`.
        try Data("GEMINI_API_KEY=test-gem-from-dedicated\n".utf8).write(to: gemEnv)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: gemEnv.path)
        let fromDedicated = Secrets.resolveGemini(environment: [:], home: dir.path, devRoot: dir.path)
        #expect(fromDedicated.key == "test-gem-from-dedicated")
        #expect(fromDedicated.source == gemEnv.path)
    }
}
