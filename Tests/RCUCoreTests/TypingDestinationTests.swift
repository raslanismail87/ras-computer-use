import Foundation
import Testing
@testable import RCUCore

/// Where text goes and how: written text is no edit outside AppKit, and typed text must reach the field it is meant for.
@Suite struct TypingDestinationTests {
    static func typing(_ d: FakeDesktop) {
        d.react = { action, state in
            guard case .type(let text) = action, let i = state.elements.firstIndex(where: \.focused) else { return nil }
            state.elements[i].value = text
            return .valueChanged
        }
    }

    static func kinds(_ d: FakeDesktop) -> [String] { d.performed.map(FakeDesktop.name) }

    @Test func aQtTextFieldGetsItsTextTypedBecauseAWrittenValueIsNoEdit() async {
        let d = FakeDesktop()
        d.toolkit = "qt"
        d.mutate { $0.elements = [el("e1", "AXTextField", "Farbname:", value: "#aaaaaa"), el("e2", "AXButton", "OK")] }
        Self.typing(d)
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "#11aa33")], doneWhen: .valueEquals(Target(ref: "e1"), "#11aa33")),
            request: GoalRequest(app: "Fake", goal: "set the colour name to #11aa33"))
        #expect(!Self.kinds(d).contains("setValue"), "\(Self.kinds(d))")
        #expect(d.performed.contains { if case .type(let t) = $0 { return t == "#11aa33" }; return false }, "\(Self.kinds(d))")
        #expect(r.status == .succeeded, "\(r.compactText)")
    }

    @Test func anAppKitTextFieldStillTakesAWrittenValue() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXTextField", "Name", value: "old")] }
        Self.typing(d)
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "new")], doneWhen: .valueEquals(Target(ref: "e1"), "new")),
            request: GoalRequest(app: "Fake", goal: "set the name to new"))
        #expect(Self.kinds(d).contains("setValue") && !Self.kinds(d).contains("type"), "\(Self.kinds(d))")
        #expect(r.status == .succeeded, "\(r.compactText)")
    }

    @Test func aSavePanelsNameIsTypedInEveryApp() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXTextField", "Save As:", value: "old.kra", id: "saveAsNameTextField"), el("e2", "AXButton", "Save", id: "OKButton")] }
        Self.typing(d)
        _ = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "new.png")]),
            request: GoalRequest(app: "Fake", goal: "name the file new.png", explicit: true))
        #expect(!Self.kinds(d).contains("setValue"), "\(Self.kinds(d))")
        #expect(d.performed.contains { if case .type(let t) = $0 { return t == "new.png" }; return false }, "\(Self.kinds(d))")
    }

    @Test func aFieldThatCannotTakeKeysIsWrittenAsTheLastResort() async {
        let d = FakeDesktop()
        d.toolkit = "qt"
        d.focusRefused = ["e1"]
        d.mutate { $0.elements = [el("e1", "AXTextField", "Farbname:", value: "#aaaaaa")] }
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "#11aa33")], doneWhen: .valueEquals(Target(ref: "e1"), "#11aa33")),
            request: GoalRequest(app: "Fake", goal: "set the colour name to #11aa33"))
        #expect(Self.kinds(d).contains("setValue") && !Self.kinds(d).contains("type"), "\(Self.kinds(d)) \(r.compactText)")
    }

    @Test func nothingIsTypedWhileAnotherFieldHasTheKeyboard() async {
        let d = FakeDesktop()
        d.toolkit = "qt"
        // The app accepts the focus write but leaves the keyboard in its filter field.
        var filter = el("e2", "AXTextField", "Filter", value: "", frame: ScreenRect(x: 400, y: 500, width: 160, height: 22))
        filter.focused = true
        d.mutate { $0.elements = [el("e1", "AXTextField", "Farbname:", value: "#aaaaaa", frame: ScreenRect(x: 10, y: 10, width: 120, height: 22)), filter] }
        d.keyboardStaysIn = "e2"
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "#11aa33")]),
            request: GoalRequest(app: "Fake", goal: "set the colour name to #11aa33", explicit: true))
        #expect(!Self.kinds(d).contains("type"), "\(Self.kinds(d))")
        #expect(d.state.elements.first { $0.ref == "e2" }?.value == "", "the other field was left alone")
        #expect(r.status != .succeeded && r.status != .completed, "\(r.compactText)")
    }

    @Test func theEditorInsideAComboBoxCountsAsTheField() {
        let combo = el("e1", "AXComboBox", "Font", frame: ScreenRect(x: 100, y: 100, width: 200, height: 24))
        let inner = el("e9", "AXTextField", nil, frame: ScreenRect(x: 102, y: 102, width: 170, height: 20))
        let elsewhere = el("e5", "AXTextField", "Filter", frame: ScreenRect(x: 500, y: 400, width: 170, height: 20))
        #expect(TaskEngine.sameField(inner, combo))
        #expect(!TaskEngine.sameField(elsewhere, combo))
        #expect(TaskEngine.sameField(el("e7", "AXTextField", "x", id: "saveAsNameTextField"), el("e1", "AXTextField", "y", id: "saveAsNameTextField")))
    }

    @Test func keysAfterAClickIntoATextFieldWaitUntilItHasTheKeyboard() async {
        let d = FakeDesktop()
        d.toolkit = "qt"
        d.reactionDelayMs = 120
        d.mutate { $0.elements = [el("e1", "AXTextField", "Farbname:", value: "#aaaaaa"), el("e2", "AXGroup", "Canvas")] }
        let focusedAtKey = LockedFlag()
        d.react = { action, state in
            if case .click = action {
                for i in state.elements.indices { state.elements[i].focused = state.elements[i].ref == "e1" }
                return .focusedElementChanged
            }
            return nil
        }
        d.onPerform = { action in
            if case .key = action { focusedAtKey.set(d.state.elements.first { $0.ref == "e1" }?.focused == true) }
        }
        _ = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e1")), Step(id: 2, action: .key, text: "cmd+a")]),
            request: GoalRequest(app: "Fake", goal: "select the colour name", explicit: true))
        #expect(focusedAtKey.get(), "the key went out before the clicked field had the keyboard")
    }
}

/// What a style check can ask of a text, and what it refuses to be asked.
@Suite struct TextStyleTraitTests {
    static let heading = TextStyle(bold: true, fontName: "HelveticaNeue-Bold", size: 24, alignment: .center)

    @Test(arguments: [
        (["bold", "centered", "24pt"], true), (["bold,!italic"], false), (["!italic", "zentriert", "size=24"], true),
        (["font=Helvetica Neue"], true), (["font=Times"], false), (["!font=Times"], true), (["18pt"], false), (["!18pt"], true),
        (["left"], false), (["!left"], true), (["justified"], false), (["24.2pt"], true), (["regular"], false),
    ])
    func aStyleIsAskedForItsTraits(_ traits: [String], _ holds: Bool) {
        #expect(Self.heading.matches(traits) == holds, "\(traits)")
    }

    @Test func whatTheAppDoesNotReportIsNotHad() {
        let plain = TextStyle(bold: true)
        #expect(!plain.matches(["24pt"]) && !plain.matches(["centered"]) && !plain.matches(["font=Helvetica"]))
        // Not known is not "not": a negated trait needs the value too.
        #expect(!plain.matches(["!24pt"]) && !plain.matches(["!centered"]))
    }

    @Test func aWordThatNamesNoTraitIsRefusedWhenThePlanIsRead() throws {
        #expect(TextStyle.unknownTraits(["bold", "centered", "24pt", "font=Menlo", "!italic"]).isEmpty)
        #expect(TextStyle.unknownTraits(["bold", "huge", "pt", "font="]) == ["huge", "pt", "font="])
        #expect(throws: (any Error).self) { try PlanDSL.parse("1 press e1\ndone: style e2 \"Title\" bold,huge") }
        let p = try PlanDSL.parse("1 press e1\ndone: style e2 \"Title\" bold,centered,24pt")
        #expect(p.doneWhen == .styled(Target(ref: "e2"), "Title", ["bold", "centered", "24pt"]))
    }
}
