import Foundation
import Testing
@testable import RCUServer

final class MemoryTransport: MessageTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [JSONValue] = []
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    init() { (stream, continuation) = AsyncStream<Data>.makeStream() }

    func messages() -> AsyncStream<Data> { stream }
    func send(_ data: Data) {
        let v = try! JSONDecoder().decode(JSONValue.self, from: data)
        #expect(!String(decoding: data, as: UTF8.self).contains("\n"), "one message per line")
        lock.withLock { sent.append(v) }
    }

    func receive(_ json: String) { continuation.yield(Data(json.utf8)) }
    func close() { continuation.finish() }
    var all: [JSONValue] { lock.withLock { sent } }

    func response(_ id: Int, timeoutMs: Int = 3000) async -> JSONValue? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if let r = all.first(where: { $0["id"] == .number(Double(id)) }) { return r }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        return nil
    }
}

struct FakeBackend: ToolBackend {
    var delayMs = 0
    func call(_ tool: String, arguments: [String: JSONValue], context: ToolCallContext) async throws -> ToolResult {
        context.progress("working", fraction: 0.5)
        if delayMs > 0 { try await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000) }
        switch tool {
        case "look" where arguments["image"]?.bool == true:
            return ToolResult([.text("app: Fake"), .image(Data([0xFF, 0xD8, 0xFF]), mimeType: "image/jpeg")])
        case "do":
            return .text("status: succeeded\ngoal: \(arguments["goal"]?.string ?? "")")
        default:
            throw NSError(domain: "fake", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"])
        }
    }
}

func start(_ backend: FakeBackend = FakeBackend(), deadlineMs: Int = 45_000) -> (MCPServer, MemoryTransport) {
    let t = MemoryTransport()
    let server = MCPServer(backend: backend, transport: t, softDeadlineMs: deadlineMs)
    Task { await server.run() }
    return (server, t)
}

@Suite struct LegacyLifecycleTests {
    @Test func initializeNegotiatesAndAnswersFast() async throws {
        let (_, t) = start()
        let t0 = Date()
        t.receive(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"claude-code","version":"2.1"}}}"#)
        let r = try #require(await t.response(1))
        #expect(Date().timeIntervalSince(t0) < 1)
        #expect(r["result"]?["protocolVersion"] == "2025-06-18")
        #expect(r["result"]?["serverInfo"]?["name"] == "ras-computer-use")
        #expect(r["result"]?["capabilities"]?["tools"] != nil)
        t.receive(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        #expect(await t.response(2)?["result"]?["protocolVersion"] == "2025-11-25")
        t.receive(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        t.receive(#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#)
        #expect(await t.response(3)?["result"] == [:])
        #expect(t.all.count == 3)
    }

    @Test func toolsAreListedWithSchemasAndHints() async throws {
        let (_, t) = start()
        t.receive(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        t.receive(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let tools = try #require(await t.response(2)?["result"]?["tools"]?.array)
        #expect(tools.compactMap { $0["name"]?.string } == ["do", "look", "ask", "act", "paint", "job"])
        for tool in tools {
            #expect(tool["inputSchema"]?["type"] == "object")
            #expect((tool["description"]?.string?.count ?? 0) > 40)
        }
        let byName = Dictionary(uniqueKeysWithValues: tools.map { ($0["name"]!.string!, $0) })
        for name in ["do", "look", "ask", "job"] { #expect(byName[name]?["_meta"]?["anthropic/alwaysLoad"] == true) }
        #expect(byName["act"]?["_meta"] == nil)
        #expect(byName["look"]?["annotations"]?["readOnlyHint"] == true)
        #expect(byName["do"]?["annotations"]?["readOnlyHint"] == false)
        #expect(byName["do"]?["inputSchema"]?["required"] == ["goal"])
        #expect(await t.response(2)?["result"]?["resultType"] == nil, "legacy results carry no modern fields")
    }

    @Test func imageResultsHaveNoStructuredContent() async throws {
        let (_, t) = start()
        t.receive(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"look","arguments":{"image":true}}}"#)
        let result = try #require(await t.response(1)?["result"])
        let content = try #require(result["content"]?.array)
        #expect(content.count == 2)
        #expect(content[0]["type"] == "text")
        #expect(content[1]["type"] == "image" && content[1]["mimeType"] == "image/jpeg" && content[1]["data"] == "/9j/")
        #expect(result["structuredContent"] == nil && result["isError"] == nil)
    }

    @Test func errorsAreReportedAtTheRightLevel() async throws {
        let (_, t) = start()
        t.receive("not json")
        t.receive(#"{"jsonrpc":"2.0","id":1,"method":"resources/list"}"#)
        t.receive(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"teleport","arguments":{}}}"#)
        t.receive(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"ask","arguments":{"questions":[]}}}"#)
        #expect(await t.response(1)?["error"]?["code"] == -32601)
        #expect(await t.response(2)?["error"]?["code"] == -32602)
        let toolError = try #require(await t.response(3)?["result"])
        #expect(toolError["isError"] == true)
        #expect(toolError["content"]?.array?.first?["text"]?.string?.contains("boom") == true)
        #expect(t.all.contains { $0["error"]?["code"] == -32700 })
    }

    @Test func slowCallsBecomeJobsAndCanBeAwaited() async throws {
        let (_, t) = start(FakeBackend(delayMs: 400), deadlineMs: 100)
        let t0 = Date()
        t.receive(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"do","arguments":{"goal":"long"},"_meta":{"progressToken":"p1"}}}"#)
        let first = try #require(await t.response(1)?["result"]?["content"]?.array?.first?["text"]?.string)
        #expect(Date().timeIntervalSince(t0) < 0.3, "the call must return at its deadline, not when the work ends")
        #expect(first.contains("running as job"))
        let jobId = try #require(first.range(of: #"job-[0-9]+-[a-z0-9]+"#, options: .regularExpression).map { String(first[$0]) })
        t.receive(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"job","arguments":{"job_id":"\#(jobId)","wait_ms":3000}}}"#)
        let blocks = try #require(await t.response(2, timeoutMs: 5000)?["result"]?["content"]?.array)
        let done = blocks.compactMap { $0["text"]?.string }.joined(separator: "\n")
        #expect(done.contains("succeeded") && done.contains("goal: long"))
        #expect(t.all.contains { $0["method"] == "notifications/progress" && $0["params"]?["progressToken"] == "p1" })
    }

    @Test func cancelledCallsGetNoResponse() async throws {
        let (_, t) = start(FakeBackend(delayMs: 300))
        t.receive(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"do","arguments":{"goal":"x"}}}"#)
        try await Task.sleep(nanoseconds: 50_000_000)
        t.receive(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":7,"reason":"user"}}"#)
        t.receive(#"{"jsonrpc":"2.0","id":8,"method":"ping"}"#)
        #expect(await t.response(8) != nil)
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(await t.response(7, timeoutMs: 10) == nil)
    }
}

@Suite struct ModernLifecycleTests {
    static let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"c","version":"1"},"io.modelcontextprotocol/clientCapabilities":{}}"#

    @Test func discoverAndStatelessRequests() async throws {
        let (_, t) = start()
        t.receive(#"{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{\#(Self.meta)}}"#)
        let d = try #require(await t.response(1)?["result"])
        #expect(d["resultType"] == "complete" && d["supportedVersions"] == ["2026-07-28"])
        #expect(d["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"] == "ras-computer-use" && d["serverInfo"] == nil)
        #expect(d["ttlMs"]?.number != nil && d["cacheScope"] == "public" && d["capabilities"]?["tools"] != nil)
        t.receive(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{\#(Self.meta)}}"#)
        let list = try #require(await t.response(2)?["result"])
        #expect(list["tools"]?.array?.count == 6)
        #expect(list["resultType"] == "complete" && list["ttlMs"]?.number != nil && list["cacheScope"] == "public")
        t.receive(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"do","arguments":{"goal":"g"},\#(Self.meta)}}"#)
        #expect(await t.response(3)?["result"]?["resultType"] == "complete")
    }

    @Test func unsupportedVersionsAreRejectedWithTheSupportedList() async throws {
        let (_, t) = start()
        t.receive(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2030-01-01"}}}"#)
        let e = try #require(await t.response(1)?["error"])
        #expect(e["code"] == -32022)
        #expect(e["data"]?["supported"]?.array?.first == "2026-07-28" && e["data"]?["requested"] == "2030-01-01")
        #expect(e["data"]?["supported"]?.array?.contains("2025-06-18") == true)
        t.receive(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#)
        #expect(await t.response(2)?["error"]?["code"] == -32602)
        t.receive(#"{"jsonrpc":"2.0","id":3,"method":"server/discover","params":{}}"#)
        #expect(await t.response(3)?["error"]?["code"] == -32602)
    }
}
