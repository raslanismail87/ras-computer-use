import Foundation
import Testing
@testable import RCUCore

@Suite struct GoalContractTests {
    @Test func outputPathsAreTheFilesToSave() {
        #expect(GoalContract.outputPaths(in: "Open /a/photo.png in Preview, rotate it, and export it as JPEG to /a/photo-rotated.jpg.") == ["/a/photo-rotated.jpg"])
        #expect(GoalContract.outputPaths(in: "In Krita, reproduce the image /a/target.png on a new document, and save it as /a/circle.kra.") == ["/a/circle.kra"])
        #expect(GoalContract.outputPaths(in: "save the document as /x/out/scene.kra") == ["/x/out/scene.kra"])
        #expect(GoalContract.outputPaths(in: "Speichere das Bild unter ~/Bilder/heidi.kra") == ["~/Bilder/heidi.kra"])
        #expect(GoalContract.outputPaths(in: "In Finder, open the folder /a/g2 and rename draft.txt").isEmpty)
    }

    @Test func activationGoalsAreRecognisedNarrowly() {
        #expect(GoalContract.activationTarget("Open Calculator") == "Calculator")
        #expect(GoalContract.activationTarget("switch to Krita.") == "Krita")
        #expect(GoalContract.activationTarget("Open TextEdit and type hello") == nil)
        #expect(GoalContract.activationTarget("Open /a/photo.png in Preview") == nil)
        #expect(GoalContract.activationTarget("Open a new document") == nil)
        #expect(GoalContract.activationTarget("focus the search field") == nil)
    }

    @Test func replansCannotReplaceAnOutcomeCheckWithAnUnrelatedOne() {
        let file = Condition.fileExists("/a/out.rtf")
        #expect(TaskEngine.mergedDone(file, .frontmost("TextEdit")) == .all([file, .frontmost("TextEdit")]))
        let v1 = Condition.valueEquals(Target(role: "AXStaticText"), "7006471"), v2 = Condition.valueEquals(Target(role: "AXTextField"), "7006471")
        #expect(TaskEngine.mergedDone(v1, v2) == v2)
        #expect(TaskEngine.mergedDone(.windowAppears("Untitled 2"), .exists(Target(role: "AXTextArea"))) == .exists(Target(role: "AXTextArea")))
        #expect(TaskEngine.mergedDone(file, nil) == file)
    }
}

@Suite struct VerifiedOutcomeTests {
    static let path = "/tmp/rcu-outcome/report.rtf"

    /// An app whose Save button writes the file only when `writes` is true.
    static func saveDesktop(writes: Bool, existing: Bool = false) -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate { s in
            s.elements = [el("e1", "AXButton", "Save")]
            if existing { s.write(path) }
        }
        d.react = { action, s in
            guard writes, case .press = action else { return nil }
            s.write(path)
            return .valueChanged
        }
        return d
    }

    @Test func aMissingFileGoalCannotDegradeToFrontmost() async {
        let d = Self.saveDesktop(writes: false)
        let memory = SkillMemory(directory: tempDir())
        let first = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Save"))], doneWhen: .fileExists(Self.path))
        let weaker = Program(steps: [Step(id: 1, action: .activate)], doneWhen: .frontmost("Fake"))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(first), .success(weaker)]), memory: memory)
            .run(GoalRequest(app: "Fake", goal: "Save the report as RTF to \(Self.path)"))
        #expect(r.status != .succeeded, "\(r.compactText)")
        #expect(memory.list().isEmpty)
    }

    @Test func anOlderCopyOfTheFileProvesNothing() async {
        let stale = Self.saveDesktop(writes: false, existing: true)
        let p = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Save"))], doneWhen: .fileExists(Self.path))
        let r = await TaskEngine(desktop: stale, planner: FakePlanner([.success(p)]), maxReplans: 0)
            .run(GoalRequest(app: "Fake", goal: "Save the report to \(Self.path)"))
        #expect(r.status != .succeeded, "\(r.compactText)")
        let fresh = Self.saveDesktop(writes: true, existing: true)
        let ok = await TaskEngine(desktop: fresh, planner: FakePlanner([.success(p)]), maxReplans: 0)
            .run(GoalRequest(app: "Fake", goal: "Save the report to \(Self.path)"))
        #expect(ok.status == .succeeded && ok.verification == .verified, "\(ok.compactText)")
    }

    @Test func aSaveGoalWithoutAPlanCheckIsStillBoundToItsFile() async {
        let d = Self.saveDesktop(writes: true)
        let p = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Save"))])
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(p)])).run(GoalRequest(app: "Fake", goal: "Save it to \(Self.path)"))
        #expect(r.status == .succeeded && r.verification == .verified, "\(r.compactText)")
    }

    @Test func anExactColourCannotDegradeToADialogClosing() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "OK")] }
        let memory = SkillMemory(directory: tempDir())
        let p = Program(steps: [Step(id: 1, action: .press, target: Target(label: "OK"))], doneWhen: .windowGone("Farbe"))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(p)]), memory: memory)
            .run(GoalRequest(app: "Fake", goal: "set the foreground colour to exactly #3A7BD5"))
        #expect(r.status == .needsHelp && r.verification == .unverified, "\(r.compactText)")
        #expect(memory.list().isEmpty)
    }

    @Test func anActivationGoalSucceedsOnVerifiedForegroundState() async {
        let d = FakeDesktop()
        let p = Program(steps: [Step(id: 1, action: .activate)], doneWhen: .frontmost("Fake"))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(p)])).run(GoalRequest(app: "Fake", goal: "Open Fake"))
        #expect(r.status == .succeeded && r.verification == .verified, "\(r.compactText)")
        // The same frontmost check proves nothing for a goal that asks for more.
        let other = await TaskEngine(desktop: d, planner: FakePlanner([.success(p)])).run(GoalRequest(app: "Fake", goal: "Make the title bold"))
        #expect(other.status == .needsHelp && other.verification == .unverified)
    }

    @Test func confirmationBlockedRunsAreNeverLearned() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Delete")] }
        let memory = SkillMemory(directory: tempDir())
        let p = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Delete"))], doneWhen: .gone(Target(label: "Delete")))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(p)]), memory: memory).run(GoalRequest(app: "Fake", goal: "remove it"))
        #expect(r.status == .needsConfirmation)
        #expect(memory.list().isEmpty)
    }

    static func skill(_ template: String, _ program: Program, version: Int?) -> Skill {
        var s = Skill(id: UUID().uuidString, app: "com.example.fake", appVersion: "1.0", language: TaskEngine.language, template: template,
                      program: program, fingerprints: [:], uses: 3, successes: 3, created: Date(), lastUsed: Date())
        s.version = version
        return s
    }

    @Test func aReplayWhoseOutputIsAbsentIsNotRefreshedAsSuccessful() async {
        let d = Self.saveDesktop(writes: false)
        let memory = SkillMemory(directory: tempDir())
        let goal = "Save the report to \(Self.path)"
        memory.save(Self.skill(goal, Program(steps: [Step(id: 1, action: .press, target: Target(label: "Save"))], doneWhen: .fileExists(Self.path)), version: 2))
        let r = await TaskEngine(desktop: d, planner: nil, memory: memory).run(GoalRequest(app: "Fake", goal: goal))
        #expect(r.status != .succeeded)
        #expect(memory.list().first.map { $0.successes == 3 && $0.uses == 4 } == true)
    }

    @Test func aLegacySkillWithAWeakCheckIsNotTrustedForReplay() async {
        let d = Self.saveDesktop(writes: true)
        let memory = SkillMemory(directory: tempDir())
        let goal = "Export the summary"
        memory.save(Self.skill(goal, Program(steps: [Step(id: 1, action: .press, target: Target(label: "Save"))], doneWhen: .frontmost("Fake")), version: nil))
        let planner = FakePlanner([.success(Program(steps: [Step(id: 1, action: .press, target: Target(label: "Save"))], doneWhen: .fileExists(Self.path)))])
        let r = await TaskEngine(desktop: d, planner: planner, memory: memory).run(GoalRequest(app: "Fake", goal: goal))
        #expect(planner.calls == 1)
        #expect(r.skill?.replayed != true)
    }
}

@Suite struct ReplayRecoveryTests {
    @Test func aRecoveryPlanBindsToTheFreshObservation() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Old")] }
        d.react = { action, s in
            guard case .press = action, s.elements.count == 1 else { return nil }
            // The replay changed the UI: the old button is now e9 and e1 is a different control.
            s.elements = [el("e1", "AXButton", "New"), el("e9", "AXButton", "Old")]
            return .layoutChanged
        }
        let memory = SkillMemory(directory: tempDir())
        let goal = "Confirm the change"
        memory.save(VerifiedOutcomeTests.skill(goal, Program(steps: [
            Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Old")),
            Step(id: 2, action: .press, target: Target(role: "AXButton", label: "Missing")),
        ], doneWhen: .exists(Target(label: "Done"))), version: 2))
        let recovery = Program(steps: [Step(id: 1, action: .press, target: Target(ref: "e1"))], doneWhen: .exists(Target(label: "New")))
        _ = await TaskEngine(desktop: d, planner: FakePlanner([.success(recovery)]), memory: memory).run(GoalRequest(app: "Fake", goal: goal))
        let pressed = d.performed.compactMap { a -> String? in if case .press(let h) = a { return h.ref }; return nil }
        #expect(pressed == ["e1", "e1"], "\(pressed)")
    }

    @Test func workDoneBeforeAReplayFailureIsNotRedone() async {
        let d = FakeDesktop()
        d.mutate { s in s.menu = [MenuCommand(path: ["File", "New"], shortcut: "cmd+n")] }
        d.react = { action, s in
            guard case .menu = action else { return nil }
            s.windows.append(WindowInfo(ref: "w\(s.windows.count + 1)", title: "Untitled", role: "AXWindow", isFocused: true))
            s.elements.append(el("e5", "AXTextArea", value: ""))
            return .windowCreated
        }
        let memory = SkillMemory(directory: tempDir())
        let goal = "Write a note"
        memory.save(VerifiedOutcomeTests.skill(goal, Program(steps: [
            Step(id: 1, action: .menu, menu: ["File", "New"], expect: .windowAppears("Untitled")),
            Step(id: 2, action: .press, target: Target(role: "AXButton", label: "Missing")),
        ], doneWhen: .exists(Target(label: "Done"))), version: 2))
        let recovery = Program(steps: [
            Step(id: 1, action: .menu, menu: ["File", "New"], expect: .windowAppears("Untitled")),
            Step(id: 2, action: .type, target: Target(role: "AXTextArea"), text: "hi"),
        ], doneWhen: .exists(Target(role: "AXTextArea")))
        let planner = FakePlanner([.success(recovery)])
        _ = await TaskEngine(desktop: d, planner: planner, memory: memory).run(GoalRequest(app: "Fake", goal: goal))
        #expect(d.performed.filter { if case .menu = $0 { return true }; return false }.count == 1)
        #expect(planner.requests.first?.failure?.contains("Already done") == true)
    }
}
