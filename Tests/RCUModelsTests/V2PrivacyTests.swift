import Foundation
import Testing
@testable import RCUCore
@testable import RCUModels

@Suite(.serialized) struct V2PrivacyTests {
    @Test func localOnlyRejectsRemoteAndNonLoopbackClients() throws {
        let envWithRemoteKey = [
            "OPENROUTER_API_KEY": "sk-or-v1-TESTKEY0123456789abcdef",
            PrivacyPolicy.ceilingVariable: "local_only",
        ]
        #expect(throws: (any Error).self) {
            _ = try OpenRouterClient.fromEnvironment(environment: envWithRemoteKey, home: NSTemporaryDirectory(), devRoot: nil)
        }

        let envWithRemoteBase = [
            "OPENROUTER_API_KEY": "sk-or-v1-TESTKEY0123456789abcdef",
            "RCU_LOCAL_BASE_URL": "https://api.example.com/v1",
            PrivacyPolicy.ceilingVariable: "local_only",
        ]
        #expect(throws: (any Error).self) {
            _ = try OpenRouterClient.fromEnvironment(environment: envWithRemoteBase, home: NSTemporaryDirectory(), devRoot: nil)
        }

        // Unrecognized non-empty ceiling fails closed.
        let envBogus = [
            "OPENROUTER_API_KEY": "sk-or-v1-TESTKEY0123456789abcdef",
            PrivacyPolicy.ceilingVariable: "not-a-valid-preset",
        ]
        #expect(throws: (any Error).self) {
            _ = try OpenRouterClient.fromEnvironment(environment: envBogus, home: NSTemporaryDirectory(), devRoot: nil)
        }
    }

    private final class CountingURLProtocol: URLProtocol, @unchecked Sendable {
        static let lock = NSLock()
        nonisolated(unsafe) static var requestCount = 0
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.lock.withLock { Self.requestCount += 1 }
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
        }
        override func stopLoading() {}
    }

    @Test func localOnlyAllowsLoopbackWithoutInceptionFallbackOrWarmUp() async throws {
        let envLoopback = [
            "OPENROUTER_API_KEY": "sk-or-v1-TESTKEY0123456789abcdef",
            "INCEPTION_API_KEY": "sk_TESTINCEPTION0123456789abcdef",
            "RCU_LOCAL_BASE_URL": "http://127.0.0.1:8080",
            PrivacyPolicy.ceilingVariable: "local_only",
        ]
        let client = try OpenRouterClient.fromEnvironment(environment: envLoopback, home: NSTemporaryDirectory(), devRoot: nil)
        #expect(client.isLocalOpenAI)
        #expect(!client.hasInceptionFallback)
        #expect(!client.allowWarmUp)

        // Verify warmUp() emits zero HTTP requests when allowWarmUp is false (isolated from shared StubProtocol).
        CountingURLProtocol.lock.withLock { CountingURLProtocol.requestCount = 0 }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CountingURLProtocol.self]
        let stubbed = OpenRouterClient(
            key: "k",
            base: URL(string: "https://stub.local")!,
            session: URLSession(configuration: config),
            telemetry: Telemetry(logDirectory: nil),
            inceptionKey: "ik",
            allowWarmUp: false
        )
        stubbed.warmUp()
        try? await Task.sleep(nanoseconds: 25_000_000)
        #expect(CountingURLProtocol.lock.withLock { CountingURLProtocol.requestCount == 0 })
    }
}
