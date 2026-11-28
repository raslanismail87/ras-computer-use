import Testing
@testable import RCUCore

/// A planner cannot certify its own work: checks it writes that show only where the run got (a window or field that
/// exists, text the run typed itself) are confirmed by asking the screen about the goal. Modelled on runs that reported
/// "verified" while the result was missing: a search typed instead of the page opened, a settings pane opened without the
/// setting changed.
@Suite struct SelfCertifiedOutcomeTests {
    /// A settings-like app: a search field, and a menu command that shows a pane with a switch.
    func settings() -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate {
            $0.menu = [MenuCommand(path: ["View", "Focus"]), MenuCommand(path: ["Window", "Inspector"])]
            $0.elements = [el("e14", "AXTextField", "Search", value: "")]
            $0.elements[0].focused = true
        }
        d.react = { action, state in
            switch action {
            case .type(let t):
                state.elements[0].value = (state.elements[0].value ?? "") + t
                return .valueChanged
            case .menu(let path) where path.last == "Focus":
                state.elements += [el("e20", "AXStaticText", "Focus"), el("e21", "AXCheckBox", "Do Not Disturb", value: "0")]
                return .layoutChanged
            case .menu:
                state.windows.append(WindowInfo(ref: "w2", title: "Inspector", role: "AXWindow", isMain: false, isFocused: true))
                return .windowCreated
            case .press:
                if let i = state.elements.firstIndex(where: { $0.role == "AXCheckBox" }) { state.elements[i].value = "1" }
                return .valueChanged
            default: return nil
            }
        }
        return d
    }

    @Test func textTheRunTypedItselfDoesNotProveANavigationGoal() async {
        let d = settings()
        let typed = Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e14"), text: "System Report")],
                            doneWhen: .valueEquals(Target(ref: "e14"), "System Report"))
        let checker = FakeChecker([0.1])
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(typed)]), checker: checker)
            .run(GoalRequest(app: "Fake", goal: "Help me navigate to the \"System Report\" page."))
        #expect(r.status == .needsHelp && r.verification == .unverified, "\(r.compactText)")
        #expect(r.summary.contains(TaskEngine.resultNotShown), "\(r.summary)")
        #expect(checker.calls == 1)
    }

    @Test func theScreenConfirmingTheGoalVerifiesIt() async {
        let d = settings()
        let typed = Program(steps: [Step(id: 1, action: .type, target: Target(ref: "e14"), text: "System Report")],
                            doneWhen: .valueEquals(Target(ref: "e14"), "System Report"))
        let checker = FakeChecker([0.95])
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(typed)]), checker: checker)
            .run(GoalRequest(app: "Fake", goal: "Help me navigate to the \"System Report\" page."))
        #expect(r.status == .succeeded && r.verification == .verified, "\(r.compactText)")
    }

    @Test func aPaneThatOpenedIsNotTheSettingTheGoalChanges() async {
        let d = settings()
        let opened = Program(steps: [Step(id: 1, action: .menu, menu: ["View", "Focus"])],
                             doneWhen: .exists(Target(role: "AXStaticText", label: "Focus")))
        let planner = FakePlanner([.success(opened)])
        let checker = FakeChecker([0.1])
        let r = await TaskEngine(desktop: d, planner: planner, checker: checker)
            .run(GoalRequest(app: "Fake", goal: "Please help me configure my computer to block all distractions."))
        #expect(r.status == .needsHelp && r.verification == .unverified, "\(r.compactText)")
        // The replan is told that its checks showed only a step on the way.
        #expect(planner.requests.count == 2 && planner.requests[1].failure?.contains("only a step on the way") == true)
    }

    @Test func aControlsValueTheRunChangedProvesTheGoalWithoutALook() async {
        let d = settings()
        let program = Program(steps: [Step(id: 1, action: .menu, menu: ["View", "Focus"]),
                                      Step(id: 2, action: .press, target: Target(role: "AXCheckBox", label: "Do Not Disturb"))],
                              doneWhen: .valueEquals(Target(role: "AXCheckBox", label: "Do Not Disturb"), "1"))
        let checker = FakeChecker([0.1])
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(program)]), checker: checker)
            .run(GoalRequest(app: "Fake", goal: "Turn on Do Not Disturb."))
        #expect(r.status == .succeeded && r.verification == .verified, "\(r.compactText)")
        #expect(checker.calls == 0)
    }

    @Test func aWindowThatOpenedIsUnverifiedWhenTheScreenCannotBeAsked() async {
        let d = settings()
        let program = Program(steps: [Step(id: 1, action: .menu, menu: ["Window", "Inspector"])], doneWhen: .windowAppears("Inspector"))
        let r = await TaskEngine(desktop: d, planner: FakePlanner([.success(program)]))
            .run(GoalRequest(app: "Fake", goal: "Open the inspector."))
        #expect(r.status == .needsHelp && r.verification == .unverified, "\(r.compactText)")
        #expect(r.unresolved?.first?.contains("could not be checked") == true, "\(r.unresolved ?? [])")
    }

    @Test func aJudgeThatFailsSaysNothingAndIsNotReplannedFor() async {
        let d = settings()
        let program = Program(steps: [Step(id: 1, action: .menu, menu: ["Window", "Inspector"])], doneWhen: .windowAppears("Inspector"))
        let planner = FakePlanner([.success(program)])
        let r = await TaskEngine(desktop: d, planner: planner, checker: FakeChecker([], error: ModelError.unavailable("down")))
            .run(GoalRequest(app: "Fake", goal: "Open the inspector."))
        #expect(r.status == .needsHelp && r.verification == .unverified, "\(r.compactText)")
        #expect(planner.calls == 1)
    }

    @Test func aCallersProgramIsJudgedByItsOwnChecks() async {
        let d = settings()
        let program = Program(steps: [Step(id: 1, action: .menu, menu: ["Window", "Inspector"])], doneWhen: .windowAppears("Inspector"))
        let checker = FakeChecker([0.1])
        let r = await TaskEngine(desktop: d, planner: nil, checker: checker)
            .run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .succeeded, "\(r.compactText)")
        #expect(checker.calls == 0)
    }

    @Test func whichChecksShowTheResultItself() {
        let none = GoalContract()
        func decides(_ c: Condition, _ goal: String, entered: [String] = [], contract: GoalContract = GoalContract()) -> Bool {
            TaskEngine.decidesOutcome(c, contract: contract, goal: goal, entered: entered)
        }
        let field = Target(ref: "e14")
        // Text the run typed itself proves typing only when the goal asks for that text to be entered.
        #expect(!decides(.valueEquals(field, "System Report"), "Navigate to the \"System Report\" page", entered: ["System Report"]))
        #expect(decides(.valueEquals(field, "Hello"), "Type \"Hello\" into the note", entered: ["Hello"]))
        #expect(decides(.valueEquals(field, "Hi"), "new doc with Hi", entered: ["Hi"]))
        #expect(!decides(.valueEquals(field, "github.com/huggingface/diffusers"), "Get me to the Diffusers GitHub page", entered: ["github.com/huggingface/diffusers\n"]))
        // A short computed value is not the typed expression.
        #expect(decides(.valueEquals(Target(role: "AXStaticText"), "2"), "Calculate 20/10", entered: ["20/10="]))
        // A control's value is a result; an element showing its own name is not.
        #expect(decides(.valueEquals(Target(role: "AXCheckBox", label: "Do Not Disturb"), "1"), "Block all distractions"))
        #expect(!decides(.valueEquals(Target(role: "AXStaticText", label: "Focus"), "Focus"), "Block all distractions"))
        // Text proves a result when the goal names it.
        #expect(decides(.contains(Target(ref: "w1"), "Never"), "Set \"show previews\" to never"))
        #expect(!decides(.contains(Target(ref: "w1"), "Focus"), "Block all distractions"))
        // Presence, focus and the planner's own question show where the run got.
        #expect(!decides(.exists(Target(role: "AXWindow", label: "About")), "Open the About window"))
        #expect(!decides(.windowAppears("General"), "Open the settings"))
        #expect(!decides(.focused(field), "Focus the search field"))
        #expect(!decides(.check("Is the settings window open?"), "Open the settings"))
        #expect(!decides(.frontmost("Dictionary"), "Launch Dictionary and open its About window"))
        // Files, formatting, colours and the goal's own obligations decide.
        #expect(decides(.fileExists("/tmp/a.txt"), "Save it to /tmp/a.txt"))
        #expect(decides(.styled(nil, "Title", ["bold"]), "Make Title bold"))
        #expect(decides(.colorIs(field, "#FF0000"), "Make it red"))
        #expect(decides(.check("The dot is red"), "Paint", contract: GoalContract(criterion: "The dot is red")))
        #expect(decides(.frontmost("Calculator"), "Open Calculator", contract: GoalContract(activation: "Calculator")))
        // One deciding part is enough.
        #expect(decides(.all([.windowAppears("General"), .valueEquals(Target(role: "AXPopUpButton"), "Never")]), "Set previews to never", contract: none))
    }
}
