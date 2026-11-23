import Foundation
import Testing
@testable import RCUServer
@testable import RCUCore

@Suite struct HandOffPolicyTests {
    let policy = HandOffPolicy()

    @Test func aRunThatUsesItsBudgetIsAnsweredInline() {
        // The engine stops a run at budget + grace at the latest: the call is held one second longer than that.
        #expect(policy.dueMs(budgetMs: 45_000, startedMs: 0) == 49_000)
        #expect(policy.dueMs(budgetMs: 10_000, startedMs: 0) == 14_000)
        #expect(policy.firstCheckMs(budgetMs: 45_000) == 49_000)
    }

    @Test func theBudgetCountsFromWhenTheWorkGotTheDesktop() {
        #expect(policy.dueMs(budgetMs: 45_000, startedMs: 4_000) == 53_000)
        #expect(policy.dueMs(budgetMs: 10_000, startedMs: 30_000) == 44_000)
    }

    @Test func nothingIsHeldPastTheCeiling() {
        #expect(policy.dueMs(budgetMs: 600_000, startedMs: 0) == 55_000)
        #expect(policy.dueMs(budgetMs: 45_000, startedMs: 20_000) == 55_000)
        #expect(policy.dueMs(budgetMs: 45_000, startedMs: nil) == 55_000, "still waiting for the desktop")
        #expect(policy.dueMs(budgetMs: nil, startedMs: 0) == 55_000, "a tool without a budget")
        #expect(policy.firstCheckMs(budgetMs: nil) == 55_000 && policy.firstCheckMs(budgetMs: 600_000) == 55_000)
        #expect(HandOffPolicy(ceilingMs: 30_000).dueMs(budgetMs: 45_000, startedMs: 0) == 30_000)
    }

    @Test func theCeilingCanBeSetForTheHost() {
        #expect(HandOffPolicy.ceilingMs(environment: [:]) == 55_000)
        #expect(HandOffPolicy.ceilingMs(environment: ["RCU_HANDOFF_MS": "25000"]) == 25_000)
        #expect(HandOffPolicy.ceilingMs(environment: ["RCU_HANDOFF_MS": "100"]) == 5_000)
        #expect(HandOffPolicy.ceilingMs(environment: ["RCU_HANDOFF_MS": "99999999"]) == 600_000)
        #expect(HandOffPolicy.ceilingMs(environment: ["RCU_HANDOFF_MS": "soon"]) == 55_000)
    }

    @Test func theGraceIsTheEngines() {
        #expect(HandOffPolicy().graceMs == TaskEngine.budgetGraceMs, "a run must have ended by itself before its call is due")
    }

    @Test func aResultsPictureGetsTheTimeLeftBeforeTheHandOff() {
        // After the engine's hard stop a second is left: the picture gets it, less the answer's own time.
        #expect(policy.allowanceMs(cap: 4_000, untilHandOff: 1_000) == 750)
        #expect(policy.allowanceMs(cap: 4_000, untilHandOff: 30_000) == 4_000, "never longer than the cap")
        #expect(policy.allowanceMs(cap: 4_000, untilHandOff: 200) == 0, "about to be handed off: answered without a picture")
        #expect(policy.allowanceMs(cap: 4_000, untilHandOff: 0) == 4_000 && policy.allowanceMs(cap: 4_000, untilHandOff: -900) == 4_000,
                "already a job: nothing waits for the answer")
        #expect(ToolCallContext().allowanceMs(cap: 4_000) == 4_000, "a call nobody hands off")
        let held = ToolCallContext(policy: HandOffPolicy(ceilingMs: 600_000), budgetMs: 120_000)
        #expect(held.handOffDueMs == 600_000 && held.allowanceMs(cap: 4_000) == 4_000)
        held.markStarted()
        #expect((124_000...125_000).contains(held.handOffDueMs ?? 0))
    }

    @Test func lateWorkIsNotWaitedFor() async {
        #expect(await bounded(ms: 2_000) { 7 } == 7)
        let t0 = Date()
        let late: Int? = await bounded(ms: 60) {
            await pause(1_500)
            return 7
        }
        #expect(late == nil && Date().timeIntervalSince(t0) < 1)
    }

    @Test func onlyRunsHaveABudget() {
        #expect(HandOffPolicy.budgetMs(tool: "do", arguments: [:]) == 45_000)
        #expect(HandOffPolicy.budgetMs(tool: "act", arguments: ["time_budget_ms": 120_000]) == 120_000)
        #expect(HandOffPolicy.budgetMs(tool: "look", arguments: [:]) == nil)
        #expect(HandOffPolicy.budgetMs(tool: "ask", arguments: ["time_budget_ms": 5_000]) == nil)
    }
}

@Suite struct HandOffTests {
    /// Budget 1000 ms (the smallest a call may ask for), grace 200 ms, margin 800 ms: a run is due 2000 ms after it began.
    static let policy = HandOffPolicy(ceilingMs: 3_500, graceMs: 200, marginMs: 800)
    static let budgeted = #"{"goal":"g","time_budget_ms":1000}"#

    @Test func aRunEndingAtItsGraceReturnsItsResult() async throws {
        let backend = ScriptedBackend { _, _, context in
            context.markStarted()
            await pause(1_200)
            return ToolResult([.text("status: failed\nsummary: time budget of 1000 ms ran out")], isError: true, outcome: "failed")
        }
        let (_, t) = serve(backend, policy: Self.policy)
        let r = try #require(await call(t, id: 1, Self.budgeted))
        #expect(r["content"]?.array?.first?["text"]?.string?.contains("time budget of 1000 ms ran out") == true, "\(r)")
        #expect(jobId(r) == nil)
    }

    @Test func aRunEndingAtItsHardStopIsAnsweredWithoutWaitingForItsPicture() async throws {
        // Due 3200 ms after the run began; the run ends at 1200 ms and its picture would take 3 s.
        let policy = HandOffPolicy(ceilingMs: 8_000, graceMs: 200, marginMs: 2_000, answerMs: 1_000)
        let backend = ScriptedBackend { _, _, context in
            context.markStarted()
            await pause(1_200)
            let allowance = context.allowanceMs(cap: 4_000)
            let picture: Data? = await bounded(ms: allowance) {
                await pause(3_000)
                return Data([0xFF, 0xD8, 0xFF])
            }
            let text = ContentBlock.text("status: failed\nsummary: time budget of 1000 ms ran out\nallowance: \(allowance)")
            return ToolResult([text] + (picture.map { [.image($0, mimeType: "image/jpeg")] } ?? []), isError: true, outcome: "failed")
        }
        let (_, t) = serve(backend, policy: policy)
        let r = try #require(await call(t, id: 1, Self.budgeted))
        #expect(jobId(r) == nil, "\(r)")
        let content = try #require(r["content"]?.array)
        #expect(content.count == 1 && content[0]["text"]?.string?.contains("time budget of 1000 ms ran out") == true)
        let allowance = try #require(content[0]["text"]?.string?.components(separatedBy: "allowance: ").last.flatMap { Int($0) })
        #expect(allowance > 0 && allowance <= 1_000, "\(allowance)")
    }

    @Test func aRunThatOutlivesItsOwnTimeBecomesAJobBeforeTheCeiling() async throws {
        let backend = ScriptedBackend { _, _, context in
            context.markStarted()
            await pause(3_000)
            return .text("status: succeeded")
        }
        let (_, t) = serve(backend, policy: Self.policy)
        let t0 = Date()
        let r = try #require(await call(t, id: 1, Self.budgeted))
        let took = Date().timeIntervalSince(t0)
        #expect(jobId(r) != nil)
        #expect(took >= 1.9 && took < 2.8, "\(took)")
    }

    @Test func aCallThatWaitedForTheDesktopKeepsItsTime() async throws {
        let backend = ScriptedBackend { _, _, context in
            await pause(900)
            context.markStarted()
            await pause(1_500)
            return .text("status: succeeded")
        }
        let (_, t) = serve(backend, policy: Self.policy)
        let r = try #require(await call(t, id: 1, Self.budgeted))
        #expect(jobId(r) == nil, "2400 ms after arrival, but 1500 ms after the run began: within its 2000 ms")
        #expect(r["content"]?.array?.first?["text"] == "status: succeeded")
    }

    @Test func theHandOffSaysHowFarTheWorkGot() async throws {
        let backend = ScriptedBackend { _, _, context in
            context.progress("step 7/9: press @AXButton\"Save\"")
            await pause(700)
            context.progress("step 8/9: key return", fraction: 0.8)
            await pause(1_500)
            return .text("status: succeeded")
        }
        let (server, t) = serve(backend, policy: HandOffPolicy(ceilingMs: 80))
        let r = try #require(await call(t, id: 1, #"{"goal":"g"}"#))
        let text = try #require(r["content"]?.array?.first?["text"]?.string)
        #expect(text.contains("progress: step 7/9: press @AXButton\"Save\""), "\(text)")
        #expect(r["structuredContent"]?["progress"] == "step 7/9: press @AXButton\"Save\"")
        let id = try #require(jobId(r))
        await pause(1_000)
        let status = try #require(await server.jobs.status(id))
        #expect(status.progress == "step 8/9: key return" && status.fraction == 0.8)
    }

    @Test func noProgressNotificationFollowsTheAnswer() async throws {
        let backend = ScriptedBackend { _, _, context in
            for i in 1...30 {
                context.progress("tick \(i)")
                await pause(15)
            }
            return .text("status: succeeded")
        }
        let (_, t) = serve(backend, policy: HandOffPolicy(ceilingMs: 120))
        t.receive(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"do","arguments":{"goal":"g"},"_meta":{"progressToken":"p9"}}}"#)
        let answered = try #require(await t.response(1))
        #expect(jobId(answered["result"]) != nil)
        await pause(300)
        let all = t.all
        let answerIndex = try #require(all.firstIndex { $0["id"] == 1 })
        #expect(all[..<answerIndex].contains { $0["method"] == "notifications/progress" })
        #expect(!all[(answerIndex + 1)...].contains { $0["method"] == "notifications/progress" })
    }

    @Test func aCancelledRequestGetsNoMoreProgress() async throws {
        let backend = ScriptedBackend { _, _, context in
            for i in 1...40 {
                context.progress("tick \(i)")
                await pause(10)
            }
            return .text("status: succeeded")
        }
        let (_, t) = serve(backend)
        t.receive(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"do","arguments":{"goal":"g"},"_meta":{"progressToken":"p4"}}}"#)
        await pause(60)
        t.receive(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":4}}"#)
        await pause(40)
        let before = t.all.filter { $0["method"] == "notifications/progress" }.count
        await pause(200)
        #expect(before > 0 && t.all.filter { $0["method"] == "notifications/progress" }.count == before)
    }
}

@Suite struct JobFollowUpTests {
    @Test func anUnknownActionIsAnErrorNotAWait() async throws {
        let backend = ScriptedBackend { _, _, _ in
            await pause(1_500)
            return .text("status: succeeded")
        }
        let (server, t) = serve(backend, policy: HandOffPolicy(ceilingMs: 30))
        let id = try #require(jobId(await call(t, id: 1, #"{"goal":"g"}"#)))
        let t0 = Date()
        let r = try #require(await call(t, id: 2, #"{"job_id":"\#(id)","action":"stop"}"#, tool: "job"))
        #expect(Date().timeIntervalSince(t0) < 0.5)
        #expect(r["isError"] == true && r["content"]?.array?.first?["text"]?.string?.contains("must be one of status, wait, cancel") == true)
        #expect((await server.job(["job_id": .string(id), "action": "halt"])).isError, "the handler itself has no default action")
        #expect((await server.job(["action": "cancel"])).text.contains("`job_id` is required"))
        #expect(await server.jobs.status(id)?.state == .running, "the job was not touched")
    }

    @Test func cancelAnswersWithWhereTheWorkEnded() async throws {
        let t = startOutcomes(delayMs: 0, deadlineMs: 50)
        let id = try #require(jobId(await call(t, id: 1, #"{"goal":"until cancelled"}"#)))
        let r = try #require(await call(t, id: 2, #"{"job_id":"\#(id)","action":"cancel"}"#, tool: "job"))
        let texts = (r["content"]?.array ?? []).compactMap { $0["text"]?.string }
        #expect(texts.first?.contains(": cancelled after") == true, "\(texts)")
        #expect(texts.contains { $0.contains("2 step(s) had already taken effect") })
    }

    @Test func aRunningJobReportsItsStateAsData() async throws {
        let backend = ScriptedBackend { _, _, context in
            context.progress("step 2/5: type \"Hello\"")
            await pause(2_000)
            return .text("status: succeeded")
        }
        let (_, t) = serve(backend, policy: HandOffPolicy(ceilingMs: 30))
        let id = try #require(jobId(await call(t, id: 1, #"{"goal":"g"}"#)))
        let r = try #require(await call(t, id: 2, #"{"job_id":"\#(id)","action":"status"}"#, tool: "job"))
        #expect(r["structuredContent"]?["status"] == "running")
        #expect(r["structuredContent"]?["job"]?["progress"] == "step 2/5: type \"Hello\"" && r["structuredContent"]?["job"]?["tool"] == "do")
        #expect(r["content"]?.array?.first?["text"]?.string?.contains("Call `job` again to keep waiting.") == true)
    }

    @Test func aDeliveredResultIsKeptOnlyForAFewLateReaders() async throws {
        let (server, t) = serve(ScriptedBackend { _, a, _ in
            await pause(60)
            return .text("status: succeeded\ngoal: \(a["goal"]?.string ?? "")")
        }, policy: HandOffPolicy(ceilingMs: 15))
        var ids: [String] = []
        for i in 1...6 {
            let id = try #require(jobId(await call(t, id: i, #"{"goal":"g\#(i)"}"#)))
            let done = try #require(await call(t, id: 100 + i, #"{"job_id":"\#(id)","wait_ms":3000}"#, tool: "job"))
            #expect(done["content"]?.array?.last?["text"]?.string?.contains("goal: g\(i)") == true)
            ids.append(id)
        }
        #expect(await server.jobs.list().map(\.id) == Array(ids.suffix(4)))
        let late = try #require(await call(t, id: 200, #"{"job_id":"\#(ids[5])"}"#, tool: "job"))
        #expect(late["content"]?.array?.last?["text"]?.string?.contains("goal: g6") == true, "a late reader still gets the result")
        let gone = try #require(await call(t, id: 201, #"{"job_id":"\#(ids[0])"}"#, tool: "job"))
        #expect(gone["isError"] == true && gone["content"]?.array?.first?["text"]?.string?.contains("unknown job") == true)
    }
}

@Suite struct JobManagerTests {
    @Test func waitingEndsWhenTheJobEnds() async throws {
        let jobs = JobManager()
        let id = await jobs.start("quick") { _ in
            try await Task.sleep(nanoseconds: 60_000_000)
            return "done"
        }
        let t0 = Date()
        let end = try #require(await jobs.wait(id, timeoutMs: 10_000))
        #expect(end.state == .succeeded && end.result == "done")
        #expect(Date().timeIntervalSince(t0) < 2)
        let again = try #require(await jobs.wait(id, timeoutMs: 10_000))
        #expect(again.state == .succeeded)
        await pause(80)
        #expect(try #require(await jobs.status(id)).elapsedMs == end.elapsedMs, "a finished job's time no longer grows")
    }

    @Test func waitingIsBoundedAndSeveralCallersMayWait() async throws {
        let jobs = JobManager()
        let id = await jobs.start("slow") { _ in
            try await Task.sleep(nanoseconds: 1_500_000_000)
            return "done"
        }
        let t0 = Date()
        let early = try #require(await jobs.wait(id, timeoutMs: 50))
        let waited = Date().timeIntervalSince(t0)
        #expect(early.state == .running && waited >= 0.04 && waited < 1.2)
        #expect(await jobs.wait(id, timeoutMs: 0)?.state == .running)
        async let a = jobs.wait(id, timeoutMs: 5_000)
        async let b = jobs.wait(id, timeoutMs: 5_000)
        let (ra, rb) = await (a, b)
        #expect(ra?.state == .succeeded && rb?.state == .succeeded)
        #expect(await jobs.wait("job-0-none", timeoutMs: 50) == nil)
    }

    @Test func aCancelledWaiterStopsWaiting() async {
        let jobs = JobManager()
        let id = await jobs.start("slow") { _ in
            try await Task.sleep(nanoseconds: 3_000_000_000)
            return "done"
        }
        let waiter = Task { await jobs.wait(id, timeoutMs: 30_000) }
        await pause(50)
        let t0 = Date()
        waiter.cancel()
        #expect(await waiter.value?.state == .running)
        #expect(Date().timeIntervalSince(t0) < 1)
        _ = await jobs.cancel(id)
    }

    @Test func finishedJobsAreEvicted() async {
        let jobs = JobManager(keepDelivered: 1, keepUnread: 2)
        var ids: [String] = []
        for i in 1...4 {
            let id = await jobs.start("j\(i)") { _ in "r\(i)" }
            _ = await jobs.wait(id, timeoutMs: 2_000)
            ids.append(id)
        }
        await pause(20)
        #expect(await jobs.list().map(\.id) == Array(ids.suffix(2)), "unread results are bounded")
        await jobs.delivered(ids[2])
        await jobs.delivered(ids[3])
        #expect(await jobs.list().map(\.id) == [ids[3]], "the latest delivered result stays for a late reader")
        #expect(await jobs.status(ids[3])?.result == "r4")
        let running = await jobs.start("long") { _ in
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return "never"
        }
        await jobs.delivered(running)
        #expect(await jobs.status(running)?.state == .running, "a running job is never evicted")
        #expect(await jobs.cancelAll() == 1)
        #expect(await jobs.wait(running, timeoutMs: 2_000)?.state == .cancelled)
    }

    @Test func aJobStartsFromWhereTheWorkAlreadyIs() async {
        let jobs = JobManager()
        let id = await jobs.start("handed", progress: "step 4/6: menu File › Save", fraction: 0.6, outcome: { _ in
            try await Task.sleep(nanoseconds: 200_000_000)
            return JobOutcome(state: .completed, summary: "status: completed")
        })
        let s = await jobs.status(id)
        #expect(s?.progress == "step 4/6: menu File › Save" && s?.fraction == 0.6)
        #expect(await jobs.wait(id, timeoutMs: 2_000)?.state == .completed)
    }
}
