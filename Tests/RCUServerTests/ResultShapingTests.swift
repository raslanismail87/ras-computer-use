import Foundation
import Testing
@testable import RCUServer
@testable import RCUCore

/// A backend whose behaviour each test supplies.
final class ScriptedBackend: ToolBackend, @unchecked Sendable {
    typealias Handler = @Sendable (String, [String: JSONValue], ToolCallContext) async throws -> ToolResult
    private let lock = NSLock()
    private var warmCount = 0
    private var stopReasons: [String] = []
    private let handler: Handler
    private let warm: @Sendable () async -> Void
    private let stopping: @Sendable () async -> Bool

    init(warm: @escaping @Sendable () async -> Void = {}, stopping: @escaping @Sendable () async -> Bool = { true }, _ handler: @escaping Handler) {
        self.handler = handler
        self.warm = warm
        self.stopping = stopping
    }

    var warmUps: Int { lock.withLock { warmCount } }
    var stops: [String] { lock.withLock { stopReasons } }

    func call(_ tool: String, arguments: [String: JSONValue], context: ToolCallContext) async throws -> ToolResult {
        try await handler(tool, arguments, context)
    }

    func warmUp() async {
        lock.withLock { warmCount += 1 }
        await warm()
    }

    func stop(reason: String, timeoutMs: Int) async -> Bool {
        lock.withLock { stopReasons.append(reason) }
        return await stopping()
    }
}

func serve(_ backend: ScriptedBackend, policy: HandOffPolicy = HandOffPolicy(), structured: Bool = true) -> (MCPServer, MemoryTransport) {
    let t = MemoryTransport()
    let server = MCPServer(backend: backend, transport: t, policy: policy, structured: structured, shutdownMs: 500)
    Task { await server.run() }
    return (server, t)
}

func pause(_ ms: Int) async { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }

func sampleResult(_ status: GoalStatus, summary: String = "goal completed in 2 step(s)") -> GoalResult {
    var timing = Timing()
    timing.totalMs = 1234.4
    timing.actionMs = 800
    timing.waitMs = 300
    timing.observeMs = 100
    timing.requests = 3
    timing.requestOutcomes = ["ok": 2, "http 404": 1]
    return GoalResult(status: status, summary: summary,
                      steps: [StepRecord(id: 1, description: "click e31", outcome: "ok", mode: .background, ms: 212.6),
                              StepRecord(id: 2, description: "paste \"Item\\tQty…\"", outcome: "ok", mode: .foreground, resolvedVia: "focus", ms: 90)],
                      timing: timing, app: "Numbers")
}

@Suite struct ResultShapingTests {
    @Test func completedIsASuccessWithANoteAndNoPicture() {
        let r = sampleResult(.completed, summary: "all 2 step(s) ran")
        let lines = GoalPresentation.text(r).components(separatedBy: "\n")
        #expect(lines[0] == "status: completed")
        #expect(lines[1].hasPrefix("note: ") && lines[1].contains("outcome was not checked"))
        #expect(lines[2] == "summary: all 2 step(s) ran")
        #expect(lines.filter { !$0.hasPrefix("note: ") }.joined(separator: "\n") == r.compactText, "the note is the only addition")
        #expect(!GoalPresentation.wantsScreenshot(r))
        let result = GoalPresentation.toolResult(r)
        #expect(!result.isError && result.outcome == "completed" && result.jobState == .completed)
        #expect(result.content.count == 1)
        #expect(result.structured?["status"] == "completed")
        #expect(result.structured?["note"]?.string?.contains("not checked") == true)
    }

    @Test(arguments: [(GoalStatus.succeeded, false), (.completed, false), (.needsConfirmation, false), (.needsHelp, true), (.failed, true)])
    func onlyARunThatStoppedShortGetsAPicture(_ status: GoalStatus, _ expected: Bool) {
        #expect(GoalPresentation.wantsScreenshot(sampleResult(status)) == expected)
        if status != .completed { #expect(GoalPresentation.text(sampleResult(status)) == sampleResult(status).compactText) }
    }

    @Test func structuredContentSaysWhatTheTextSays() throws {
        var r = sampleResult(.needsHelp, summary: "all 2 step(s) ran, but the outcome is unverified")
        r.verification = .unverified
        r.unresolved = ["the file ~/a.rtf is written"]
        r.pending = "step 3"
        r.observation = "window \"Untitled\""
        r.skill = SkillUse(template: "Fill {rows}", replayed: true, learned: false)
        let s = try #require(GoalPresentation.structured(r).object)
        #expect(s["status"] == "needs_help" && s["summary"] == "all 2 step(s) ran, but the outcome is unverified")
        #expect(s["verification"] == "unverified" && s["unresolved"] == ["the file ~/a.rtf is written"])
        #expect(s["pending"] == "step 3" && s["observation"] == "window \"Untitled\"" && s["app"] == "Numbers")
        #expect(s["skill"]?["template"] == "Fill {rows}" && s["skill"]?["replayed"] == true)
        let steps = try #require(s["steps"]?.array)
        #expect(steps.count == 2)
        #expect(steps[0] == ["id": 1, "description": "click e31", "outcome": "ok", "mode": "background", "ms": 213])
        #expect(steps[1]["mode"] == "foreground" && steps[1]["resolved_via"] == "focus")
        #expect(s["timing"]?["total_ms"] == 1234 && s["timing"]?["action_ms"] == 800 && s["timing"]?["requests"] == 3)
        #expect(s["timing"]?["request_failures"] == ["http 404": 1])
        #expect(s["note"] == nil && s["cancelled"] == nil)
    }

    @Test func aNumberThatIsNotFiniteStillGivesAResponse() throws {
        var r = sampleResult(.succeeded)
        r.timing.planMs = .nan
        r.steps[0].ms = .infinity
        let s = GoalPresentation.structured(r)
        #expect(s["timing"]?["plan_ms"] == 0 && s["steps"]?.array?.first?["ms"] == 0)
        #expect((try? JSONEncoder().encode(s)) != nil)
    }

    @Test func aStoppedRunIsReportedAsCancelled() {
        var r = sampleResult(.failed, summary: "cancelled at step 2: the time budget ran out")
        r.cancellation = "the time budget ran out"
        let result = GoalPresentation.toolResult(r)
        #expect(result.isError && result.outcome == "cancelled" && result.jobState == .cancelled)
        #expect(result.structured?["cancelled"] == "the time budget ran out")
    }

    @Test func thePictureShowsTheAppTheCallerNamed() {
        let r = sampleResult(.failed)
        #expect(GoalPresentation.pictureApp(requested: "4711", result: r) == "4711", "a pid tells two apps of one name apart")
        #expect(GoalPresentation.pictureApp(requested: "com.example.numbers.beta", result: r) == "com.example.numbers.beta")
        #expect(GoalPresentation.pictureApp(requested: nil, result: r) == "Numbers", "the frontmost app the run worked in")
        #expect(GoalPresentation.pictureApp(requested: "", result: r) == "Numbers")
    }

    @Test func aResultWithAPictureCarriesNoStructuredContent() {
        let jpeg = Data([0xFF, 0xD8, 0xFF])
        let withPicture = GoalPresentation.toolResult(sampleResult(.failed), image: jpeg)
        #expect(withPicture.content.count == 2 && withPicture.structured == nil)
        #expect(GoalPresentation.toolResult(sampleResult(.failed)).structured != nil)
        #expect(GoalPresentation.notStarted(DesktopError.timeout("the desktop is unavailable")).structured?["status"] == "failed")
    }

    @Test func theServerSendsStructuredContentNextToTheText() async throws {
        let backend = ScriptedBackend { _, a, _ in GoalPresentation.toolResult(sampleResult(a["goal"]?.string == "fixed" ? .completed : .succeeded)) }
        let (_, t) = serve(backend)
        let r = try #require(await call(t, id: 1, #"{"goal":"g"}"#))
        #expect(r["content"]?.array?.first?["text"]?.string == sampleResult(.succeeded).compactText)
        #expect(r["structuredContent"]?["status"] == "succeeded" && r["structuredContent"]?["steps"]?.array?.count == 2)
        #expect(r["isError"] == nil)
        let done = try #require(await call(t, id: 2, #"{"goal":"fixed"}"#))
        #expect(done["structuredContent"]?["status"] == "completed" && done["isError"] == nil)

        let (_, plain) = serve(backend, structured: false)
        let without = try #require(await call(plain, id: 1, #"{"goal":"g"}"#))
        #expect(without["structuredContent"] == nil && without["content"]?.array?.count == 1)
    }

    @Test func aCompletedProgramEndsItsJobAsCompleted() async throws {
        let backend = ScriptedBackend { _, _, _ in
            await pause(200)
            return GoalPresentation.toolResult(sampleResult(.completed, summary: "all 2 step(s) ran"))
        }
        let (_, t) = serve(backend, policy: HandOffPolicy(ceilingMs: 40))
        let handed = try #require(await call(t, id: 1, #"{"program":"1 key cmd+n"}"#, tool: "act"))
        #expect(handed["structuredContent"]?["status"] == "running")
        let id = try #require(handed["structuredContent"]?["job_id"]?.string)
        #expect(id == jobId(handed))
        let job = try #require(await call(t, id: 2, #"{"job_id":"\#(id)","wait_ms":3000}"#, tool: "job"))
        #expect(job["content"]?.array?.first?["text"]?.string?.contains(": completed after") == true)
        #expect(job["isError"] == nil)
        #expect(job["structuredContent"]?["status"] == "completed" && job["structuredContent"]?["job"]?["state"] == "completed")
        #expect(job["structuredContent"]?["job"]?["id"]?.string == id)
    }

    @Test func permissionMissingFormatsActionableNeedsPermissionResult() throws {
        let result = GoalPresentation.permissionMissing(
            detail: "Screen Recording for Terminal",
            hostName: "Terminal",
            hostBundlePath: "/System/Applications/Utilities/Terminal.app",
            missingAccessibility: true,
            missingScreenRecording: true,
            openedPane: "Privacy & Security › Accessibility"
        )
        #expect(result.isError)
        #expect(result.outcome == "needs_permission")
        #expect(result.text.contains("status: needs_permission"))
        #expect(result.text.contains("Accessibility, Screen Recording"))
        #expect(result.text.contains("Terminal (/System/Applications/Utilities/Terminal.app)"))
        #expect(result.text.contains("opened System Settings › Privacy & Security › Accessibility"))
        #expect(result.text.contains("quit and restart Terminal"))
        #expect(result.text.contains("rcu doctor --fix --wait"))
        let s = try #require(result.structured?.object)
        #expect(s["status"] == "needs_permission")
        #expect(s["host"] == "Terminal")
        #expect(s["host_bundle_path"] == "/System/Applications/Utilities/Terminal.app")
        #expect(s["opened_settings_pane"] == "Privacy & Security › Accessibility")
        #expect(s["requires_restart_for_screen_recording"] == true)
    }
}
