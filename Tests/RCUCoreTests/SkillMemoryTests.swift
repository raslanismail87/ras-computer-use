import Foundation
import Testing
@testable import RCUCore

@Suite struct SkillMemoryTests {
    static func skill(_ template: String, app: String = "com.example.fake", id: String = UUID().uuidString, uses: Int = 3, successes: Int = 3,
                      program: Program = Program(steps: [Step(id: 1, action: .key, text: "x")])) -> Skill {
        var s = Skill(id: id, app: app, appVersion: nil, language: nil, template: template, program: program, fingerprints: [:],
                      uses: uses, successes: successes, created: Date(), lastUsed: Date())
        s.version = SkillMemory.currentVersion
        return s
    }

    let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1)

    @Test func aTrailingPlaceholderDoesNotSwallowFurtherWork() {
        let template = "Create a new document and type {text}"
        func extract(_ rest: String) -> [String: String]? { SkillMemory.extract(template: template, goal: "Create a new document and type " + rest) }
        #expect(extract("Hello") == ["text": "Hello"])
        #expect(extract("salt and pepper") == ["text": "salt and pepper"])
        #expect(extract("Hello, world") == ["text": "Hello, world"])
        #expect(extract("3.5 kg") == ["text": "3.5 kg"])
        for more in ["Hello, then make it bold and save it to /tmp/a.rtf", "Hello and save it as /tmp/a.txt", "Hello and then export it",
                     "Hello, make it bold", "Hello; close the window", "Hello. Save it as /tmp/a.txt", "Hello and also make it italic",
                     "Hello und speichere es unter /tmp/a.txt", "Hallo, dann schließe das Fenster", "Hello, afterwards quit"] {
            #expect(extract(more) == nil, "\(more)")
        }
        // The joint itself tells, whatever verb follows it: no list of verbs can be complete.
        for more in ["Hello and then frobnicate it", "Hello then underline it", "Hello and after that save it", "Hello and afterwards quit",
                     "Hello, underline it", "Hello; bold it", "Hello and bold it", "Hello & save it", "Hello and email it to Bob",
                     "Hello and duplicate the document", "Hello and italicize it", "Hello and highlight it in yellow", "Hello and hit Return",
                     "Hello and then center it and upload it", "Hello, and finally save it", "Hallo und dann unterstreiche es",
                     "Hallo und unterstreiche den Titel", "Hello and proofread this"] {
            #expect(extract(more) == nil, "\(more)")
        }
        let rename = "Rename the current item to {name}"
        for more in ["Archive and bold it", "Archive and then duplicate it", "Archive then tag it red"] {
            #expect(SkillMemory.extract(template: rename, goal: "Rename the current item to " + more) == nil, "\(more)")
        }
        // Values that only hold a conjunction or a comma are still values.
        for value in ["War and Peace", "The Old Man and the Sea", "Now and Then", "Rock, Paper, Scissors", "black & white", "1, 2 and 3",
                      "Peter und der Wolf", "https://example.com/list?a=1&sort=asc"] {
            #expect(SkillMemory.extract(template: rename, goal: "Rename the current item to " + value) == ["name": value], "\(value)")
        }
        // What the goal quotes is the value, whatever it says.
        #expect(extract("\"Hello, then save the world\"") == ["text": "\"Hello, then save the world\""])
        #expect(extract("\"Hello\", then make it bold") == nil)
    }

    @Test func aQuotedPlaceholderEndsAtItsClosingQuote() {
        let template = "Create a new document and type \"{text}\""
        func extract(_ rest: String) -> [String: String]? { SkillMemory.extract(template: template, goal: "Create a new document and type " + rest) }
        #expect(extract("\"Hello, then save the world\"") == ["text": "Hello, then save the world"])
        #expect(extract("“Hello and make it count”.") == ["text": "Hello and make it count"])
        #expect(extract("Hello") == ["text": "Hello"])
        #expect(extract("\"Hello\", then make it bold and save it to /tmp/a.rtf") == nil)
        #expect(extract("\"Hello\" and \"World\"") == nil)
        #expect(extract("Hello and save it") == nil)
    }

    @Test func aPlaceholderInTheMiddleDoesNotSwallowWorkEither() {
        let template = "Type {text} and save it as {path}"
        #expect(SkillMemory.extract(template: template, goal: "Type Hello and save it as /tmp/a.rtf") == ["text": "Hello", "path": "/tmp/a.rtf"])
        #expect(SkillMemory.extract(template: template, goal: "Type Hello and make it bold and save it as /tmp/a.rtf") == nil)
        #expect(SkillMemory.extract(template: template, goal: "Type Hello and save it as /tmp/a.rtf, then close the window") == nil)
    }

    @Test func aLongerGoalIsPlannedNotReplayed() {
        let mem = SkillMemory(directory: tempDir())
        mem.save(Self.skill("Create a new document and type {text}"))
        #expect(mem.match(goal: "Create a new document and type Hello.", app: app, language: nil)?.1 == ["text": "Hello"])
        #expect(mem.match(goal: "Create a new document and type Hello, then make it bold and save it to /tmp/a.rtf", app: app, language: nil) == nil)
        // A template is still learned from a goal whose quoted value reads like an instruction.
        let learned = SkillMemory.learnTemplate(goal: "Type \"Stop and go\" into the note", params: ["text": "Stop and go"])
        #expect(learned?.template == "Type \"{text}\" into the note")
    }

    @Test func proceduresAreOfferedForTheExactAppOnly() {
        let mem = SkillMemory(directory: tempDir())
        mem.save(Self.skill("Open the reading list", app: "com.apple.Safari"))
        mem.save(Self.skill("Open the web inspector", app: "com.apple.SafariTechnologyPreview"))
        mem.save(Self.skill("Clear the history", app: "com.apple.Safari", uses: 9, successes: 9))
        let safari = AppRef(name: "Safari", bundleId: "com.apple.Safari", pid: 1)
        #expect(mem.procedures(for: safari).map(\.template) == ["Clear the history", "Open the reading list"])
        #expect(mem.procedures(for: AppRef(name: "Safari Technology Preview", bundleId: "com.apple.SafariTechnologyPreview", pid: 2)).map(\.template) == ["Open the web inspector"])
        #expect(mem.procedures(for: AppRef(name: "Other", bundleId: "com.apple", pid: 3)).isEmpty)
        #expect(mem.list(app: "safari").count == 3, "the search still finds every app whose key holds the text")
    }

    static let exports = Program(steps: [Step(id: 1, action: .key, text: "cmd+e")], doneWhen: .fileExists("/tmp/rcu-skill-memory/summary.pdf"))

    @Test func aReplayThatFailsVerificationDemotesTheSkill() {
        let dir = tempDir()
        let mem = SkillMemory(directory: dir)
        mem.save(Self.skill("Export the summary", id: "old", program: Self.exports))
        mem.save(Self.skill("Print the summary", id: "other", uses: 1, successes: 1))
        #expect(mem.match(goal: "Export the summary", app: app, language: nil)?.0.id == "old")
        mem.recordFailedReplay("old", app: app)
        #expect(mem.match(goal: "Export the summary", app: app, language: nil) == nil, "not replayed first again")
        #expect(mem.procedures(for: app).map(\.id) == ["other"])
        // It stays stored and listed, so it can be looked at and forgotten by its id.
        let kept = mem.list().first { $0.id == "old" }
        #expect(kept?.demoted == true && kept?.uses == 4 && kept?.successes == 3)
        #expect(mem.list(app: "example").map(\.id).sorted() == ["old", "other"])
        // The store is what counts: another process reads the same verdict.
        #expect(SkillMemory(directory: dir).match(goal: "Export the summary", app: app, language: nil) == nil)
        // A fresh verified run teaches the template again and takes the demoted skill's place.
        mem.save(Self.skill("Export the summary", id: "new", uses: 1, successes: 1))
        #expect(mem.match(goal: "Export the summary", app: app, language: nil)?.0.id == "new")
        #expect(mem.list().map(\.id).sorted() == ["new", "other"])
    }

    @Test func aDemotedSkillCanBeForgottenByItsId() {
        let mem = SkillMemory(directory: tempDir())
        mem.save(Self.skill("Export the summary", id: "abcdef12-0000", program: Self.exports))
        mem.recordFailedReplay("abcdef12-0000", app: app)
        // What `rcu skills forget abcdef12` does: find the full id in the list, then forget it.
        let full = mem.list().first { $0.id.hasPrefix("abcdef12") }?.id
        #expect(full == "abcdef12-0000")
        #expect(mem.forget(full ?? "abcdef12") == 1 && mem.list().isEmpty)
    }

    @Test func aUseWithoutAVerifiedOutcomeOnlyCounts() {
        // A call that stopped for a confirmation, for the person at the Mac or for a cancellation is an unverified
        // use: it says nothing about the skill, whatever the skill's own check could prove.
        let mem = SkillMemory(directory: tempDir())
        let closes = Program(steps: [Step(id: 1, action: .key, text: "escape")], doneWhen: .windowGone("Find"))
        mem.save(Self.skill("Export the summary", id: "proves", program: Self.exports))
        mem.save(Self.skill("Close the find panel", id: "weak", program: closes))
        mem.save(Self.skill("Dismiss the banner", id: "none"))
        for id in ["proves", "weak", "none"] {
            mem.recordUse(id, app: app, success: false)
            mem.recordUse(id, app: app, success: false)
        }
        #expect(mem.procedures(for: app).map(\.id).sorted() == ["none", "proves", "weak"])
        #expect(mem.list().allSatisfy { $0.uses == 5 && $0.successes == 3 && !$0.demoted && $0.failedReplays == nil })
        #expect(mem.match(goal: "Export the summary", app: app, language: nil)?.0.id == "proves")
        // Told outright that its replay failed, a skill is demoted whatever its check proves.
        mem.recordFailedReplay("weak", app: app)
        #expect(mem.match(goal: "Close the find panel", app: app, language: nil) == nil)
        #expect(mem.procedures(for: app).map(\.id).sorted() == ["none", "proves"])
        // A verified use brings a skill back.
        mem.recordUse("weak", app: app, success: true)
        #expect(mem.match(goal: "Close the find panel", app: app, language: nil)?.0.id == "weak")
    }

    @Test func aGuardFailureKeepsTheSkillUntilItRepeats() {
        let mem = SkillMemory(directory: tempDir())
        mem.save(Self.skill("Rename the layer to {name}", id: "a", uses: 5, successes: 5))
        mem.save(Self.skill("Rename the layer to {name} quickly", id: "b", uses: 1, successes: 1))
        // A dialog was in the way once: the skill is still there next time, behind one that has not failed.
        mem.recordGuardFailure("a", app: app)
        #expect(mem.match(goal: "Rename the layer to Sky", app: app, language: nil)?.0.id == "a")
        #expect(mem.procedures(for: app).map(\.id) == ["b", "a"])
        // A verified replay clears the strike; two failures in a row demote.
        mem.recordUse("a", app: app, success: true)
        mem.recordGuardFailure("a", app: app)
        #expect(mem.match(goal: "Rename the layer to Sky", app: app, language: nil)?.0.id == "a")
        mem.recordGuardFailure("a", app: app)
        #expect(mem.match(goal: "Rename the layer to Sky", app: app, language: nil) == nil)
        #expect(mem.list().contains { $0.id == "a" && $0.demoted })
        // Invalidating removes a skill outright, as before.
        mem.invalidate("b", app: app)
        #expect(mem.list().map(\.id) == ["a"] && mem.procedures(for: app).isEmpty)
    }

    @Test func aVerifiedRunReplacesTheFailedSkillThatCoversItsGoal() {
        let mem = SkillMemory(directory: tempDir())
        mem.save(Self.skill("Create document named {name}", id: "general"))
        mem.save(Self.skill("Close the document", id: "unrelated"))
        mem.recordGuardFailure("general", app: app)
        mem.recordGuardFailure("unrelated", app: app)
        // The run that planned afresh learned a narrower template: it stands in for the skill that just failed.
        mem.save(Self.skill("Create document named Max", id: "fresh", uses: 1, successes: 1))
        #expect(mem.list().map(\.id).sorted() == ["fresh", "unrelated"])
        // A skill that has not failed is not replaced by a narrower one.
        mem.save(Self.skill("Rename the layer to {name}", id: "sound"))
        mem.save(Self.skill("Rename the layer to Sky", id: "narrow", uses: 1, successes: 1))
        #expect(mem.list().map(\.id).sorted() == ["fresh", "narrow", "sound", "unrelated"])
    }

    @Test func aSkillStoredBeforeDemotionExistedStillLoads() throws {
        let dir = tempDir()
        let legacy = """
        [{"id":"s1","app":"com.example.fake","template":"Open the inspector","program":{"params":{},"steps":[{"id":1,"action":"key","text":"cmd+i"}],"handlers":[]},
          "fingerprints":{},"uses":2,"successes":2,"created":"2026-01-01T00:00:00Z","lastUsed":"2026-01-02T00:00:00Z","version":2}]
        """
        try legacy.write(toFile: dir + "/com.example.fake.json", atomically: true, encoding: .utf8)
        let mem = SkillMemory(directory: dir)
        #expect(mem.match(goal: "Open the inspector", app: app, language: nil)?.0.demoted == false)
    }

    @Test func aDemotedSkillIsNotReplayedByTheEngine() async {
        let path = "/tmp/rcu-skill-memory/report.rtf"
        let goal = "Save the report to \(path)"
        let memory = SkillMemory(directory: tempDir())
        memory.save(Self.skill(goal, id: "stale", program: Program(steps: [Step(id: 1, action: .press, target: Target(label: "Save"))], doneWhen: .fileExists(path))))
        // Its last replay ran to its end and wrote nothing.
        memory.recordFailedReplay("stale", app: app)
        // The goal is planned, and the verified run takes the old skill's place.
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Save"), el("e2", "AXButton", "Export")] }
        d.react = { action, s in
            guard case .press(let h) = action, h.ref == "e2" else { return nil }
            s.write(path)
            return .valueChanged
        }
        let planner = FakePlanner([.success(Program(steps: [Step(id: 1, action: .press, target: Target(label: "Export"))], doneWhen: .fileExists(path)))])
        let r = await TaskEngine(desktop: d, planner: planner, memory: memory).run(GoalRequest(app: "Fake", goal: goal))
        #expect(r.status == .succeeded && planner.calls == 1, "\(r.compactText)")
        #expect(r.skill?.replayed == false && r.skill?.learned == true)
        #expect(!d.performed.contains { if case .press(let h) = $0 { return h.ref == "e1" }; return false }, "the demoted steps were not tried first")
        #expect(memory.list().count == 1 && memory.list()[0].demoted == false && memory.list()[0].id != "stale")
    }

    @Test func aProcedureCalledWithValuesTheGoalDoesNotGiveIsRefused() async {
        let memory = SkillMemory(directory: tempDir())
        let computes = Program(steps: [Step(id: 1, action: .type, text: "{a}*{b}=")], doneWhen: nil)
        memory.save(Self.skill("What is {a} times {b}?", id: "calc", uses: 5, successes: 5, program: computes))
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXStaticText", nil, value: "0")] }
        let stale = Program(steps: [Step(id: 1, action: .call, text: "What is 12 times 34?")], doneWhen: .valueEquals(Target(ref: "e1"), "408"))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(stale)]), memory: memory)
            .run(GoalRequest(app: "Fake", goal: "Work out 56 times 78 for me"))
        #expect(r.status != .succeeded && r.summary.contains("values the goal does not give"), "\(r.compactText)")
        #expect(!d.performed.contains { if case .type = $0 { return true }; return false }, "nothing of the other calculation was typed")
    }

    @Test func aProcedureCallThatStopsForConfirmationDoesNotDemoteTheProcedure() async {
        let memory = SkillMemory(directory: tempDir())
        let removes = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Delete"))], doneWhen: .gone(Target(label: "Item")))
        memory.save(Self.skill("Remove the selected item", id: "proc", uses: 5, successes: 5, program: removes))
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Delete"), el("e2", "AXStaticText", "Item")] }
        let plan = Program(steps: [Step(id: 1, action: .call, text: "Remove the selected item")], doneWhen: .gone(Target(label: "Item")))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(plan)]), memory: memory).run(GoalRequest(app: "Fake", goal: "Tidy up the list"))
        #expect(r.status == .needsConfirmation && d.performed.isEmpty, "\(r.compactText)")
        // Once the user has approved the deletion, the procedure is still there to be called.
        #expect(memory.match(goal: "Remove the selected item", app: d.app, language: nil)?.0.id == "proc")
        #expect(memory.procedures(for: d.app).map(\.id) == ["proc"] && memory.list()[0].failedReplays == nil)
    }
}
