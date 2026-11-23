import Foundation
import Testing
@testable import RCUServer
@testable import RCUCore

/// A backend whose results carry outcomes, images and cancellation the way the real one does.
struct OutcomeBackend: ToolBackend {
    var delayMs = 0
    func call(_ tool: String, arguments: [String: JSONValue], context: ToolCallContext) async throws -> ToolResult {
        let goal = arguments["goal"]?.string ?? ""
        if goal == "until cancelled" {
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
            return ToolResult([.text("status: failed\nsummary: cancelled at step 3 (2 step(s) had already taken effect)")], isError: true, outcome: "cancelled")
        }
        if delayMs > 0 { try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000) }
        switch goal {
        case "broken":
            return ToolResult([.text("status: failed\nsummary: the goal could not be verified"), .image(Data([0xFF, 0xD8, 0xFF]), mimeType: "image/jpeg")],
                              isError: true, outcome: "failed")
        case "risky":
            return ToolResult([.text("status: needs_confirmation\npending: step 2 (press Delete)")], outcome: "needs_confirmation")
        default:
            return ToolResult([.text("status: succeeded\nverification: verified")], outcome: "succeeded")
        }
    }
}

func startOutcomes(delayMs: Int, deadlineMs: Int) -> MemoryTransport {
    let t = MemoryTransport()
    let server = MCPServer(backend: OutcomeBackend(delayMs: delayMs), transport: t, policy: HandOffPolicy(ceilingMs: deadlineMs))
    Task { await server.run() }
    return t
}

func call(_ t: MemoryTransport, id: Int, _ args: String, tool: String = "do") async -> JSONValue? {
    t.receive(#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"\#(tool)","arguments":\#(args)}}"#)
    return await t.response(id, timeoutMs: 6000)?["result"]
}

func jobId(_ result: JSONValue?) -> String? {
    guard let text = result?["content"]?.array?.first?["text"]?.string,
          let r = text.range(of: #"job-[0-9]+-[a-z0-9]+"#, options: .regularExpression) else { return nil }
    return String(text[r])
}

@Suite struct JobSemanticsTests {
    @Test(arguments: ["broken", "risky", "fine"])
    func promotionKeepsTheResultsMeaning(_ goal: String) async throws {
        let inline = try #require(await call(startOutcomes(delayMs: 0, deadlineMs: 2000), id: 1, #"{"goal":"\#(goal)"}"#))
        let t = startOutcomes(delayMs: 300, deadlineMs: 50)
        let id = try #require(jobId(await call(t, id: 1, #"{"goal":"\#(goal)"}"#)))
        let job = try #require(await call(t, id: 2, #"{"job_id":"\#(id)","wait_ms":5000}"#, tool: "job"))
        let jobContent = try #require(job["content"]?.array)
        #expect(Array(jobContent.dropFirst()) == inline["content"]?.array, "\(goal)")
        #expect(job["isError"] == inline["isError"], "\(goal)")
        let expectedState = ["broken": "failed", "risky": "needs_confirmation", "fine": "succeeded"][goal]!
        #expect(jobContent.first?["text"]?.string?.contains(": \(expectedState) after") == true, "\(jobContent.first?["text"] ?? nil)")
    }

    @Test func aCancelledJobStaysCancelledAndKeepsItsPartialResult() async throws {
        let t = startOutcomes(delayMs: 0, deadlineMs: 50)
        let id = try #require(jobId(await call(t, id: 1, #"{"goal":"until cancelled"}"#)))
        _ = await call(t, id: 2, #"{"job_id":"\#(id)","action":"cancel"}"#, tool: "job")
        let job = try #require(await call(t, id: 3, #"{"job_id":"\#(id)","wait_ms":3000}"#, tool: "job"))
        let texts = (job["content"]?.array ?? []).compactMap { $0["text"]?.string }
        #expect(texts.first?.contains(": cancelled after") == true, "\(texts)")
        #expect(texts.contains { $0.contains("2 step(s) had already taken effect") })
    }

    @Test func cancellingAFinishedJobKeepsItsOutcome() async throws {
        let t = startOutcomes(delayMs: 100, deadlineMs: 20)
        let id = try #require(jobId(await call(t, id: 1, #"{"goal":"fine"}"#)))
        _ = await call(t, id: 2, #"{"job_id":"\#(id)","wait_ms":3000}"#, tool: "job")
        let after = try #require(await call(t, id: 3, #"{"job_id":"\#(id)","action":"cancel"}"#, tool: "job"))
        #expect(after["content"]?.array?.first?["text"]?.string?.contains(": succeeded after") == true)
    }
}

@Suite struct ArgumentValidationTests {
    @Test(arguments: [#"{"goal":"g","time_budget_ms":1e100}"#, #"{"goal":"g","time_budget_ms":2.5}"#, #"{"goal":"g","time_budget_ms":5}"#,
                      #"{"goal":"g","time_budget_ms":"fast"}"#, #"{"goal":"g","foreground":"yes"}"#])
    func badArgumentsAreOrdinaryErrorsAndTheServerStaysUp(_ args: String) async throws {
        let t = startOutcomes(delayMs: 0, deadlineMs: 2000)
        let r = try #require(await call(t, id: 1, args))
        #expect(r["isError"] == true)
        #expect(r["content"]?.array?.first?["text"]?.string?.contains("invalid arguments") == true)
        t.receive(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        #expect(await t.response(2) != nil)
    }

    @Test func boundaryIntegersAreAccepted() async throws {
        let t = startOutcomes(delayMs: 0, deadlineMs: 2000)
        for (i, v) in [1000, 600_000].enumerated() {
            let r = try #require(await call(t, id: i + 1, #"{"goal":"fine","time_budget_ms":\#(v)}"#))
            #expect(r["isError"] == nil, "\(v)")
        }
        let wait = try #require(await call(t, id: 9, #"{"job_id":"nope","wait_ms":1e100}"#, tool: "job"))
        #expect(wait["content"]?.array?.first?["text"]?.string?.contains("invalid arguments") == true)
    }

    @Test func numbersConvertOnlyWhenExact() {
        #expect(JSONValue.number(1e100).int == nil)
        #expect(JSONValue.number(2.5).int == nil)
        #expect(JSONValue.number(.infinity).int == nil)
        #expect(JSONValue.number(42).int == 42)
    }
}
