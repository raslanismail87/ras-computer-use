import Foundation
import Testing
@testable import RCUCore

/// Background input that shows nothing is not evidence that the app dropped it: it stays in the background and is not
/// sent again. Only a step's own evidence (its expectation failed, the app stayed silent and complete snapshots show no
/// change) sends it once more as real input, and only a repeat that proved its effect switches that kind of input to
/// real input, for the rest of the call alone.
@Suite struct BackgroundDropTests {
    static let canvas = el("e1", "AXGroup", "Canvas", frame: ScreenRect(x: 200, y: 100, width: 400, height: 300), actions: [])

    static func preferences(_ d: FakeDesktop, _ matches: (PrimitiveAction) -> Bool) -> [DeliveryPreference] {
        d.performed.indices.filter { matches(d.performed[$0]) }.map { d.preferences[$0] }
    }

    static func clicks(_ d: FakeDesktop) -> [DeliveryPreference] {
        preferences(d) { if case .click = $0 { return true }; return false }
    }

    static func typing(_ d: FakeDesktop) -> [DeliveryPreference] {
        preferences(d) { if case .type = $0 { return true }; return false }
    }

    static func click(_ id: Int, _ action: StepAction = .click, expect: Condition? = nil, timeoutMs: Int? = nil) -> Step {
        Step(id: id, action: action, target: Target(ref: "e1"), expect: expect, timeoutMs: timeoutMs)
    }

    /// A canvas and a counter that counts the clicks the app received; background clicks never arrive.
    static func counter() -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate { $0.elements = [Self.canvas, el("e2", "AXStaticText", "Count", value: "0")] }
        d.backgroundUncertain = ["click"]
        d.react = { action, state in
            guard case .click = action, let i = state.elements.firstIndex(where: { $0.ref == "e2" }) else { return nil }
            state.elements[i].value = String((Int(state.elements[i].value ?? "0") ?? 0) + 1)
            return .valueChanged
        }
        return d
    }

    /// A focused text field that shows typed text only when it arrives as real input. It shows it at once, so a later
    /// step starts from a screen that already holds it.
    static func field() -> FakeDesktop {
        let d = FakeDesktop()
        var field = el("e1", "AXTextField", "Name", value: "")
        field.focused = true
        d.mutate { $0.elements = [field] }
        d.notDeliveredInBackground = ["type"]
        d.onPerform = { [unowned d] action in
            guard case .type(let t) = action else { return }
            d.mutate { $0.elements[0].value = ($0.elements[0].value ?? "") + t }
            d.emit(.valueChanged)
        }
        return d
    }

    @Test func silentInputWithoutAnExpectationNeverTakesTheForeground() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [Self.canvas] }
        d.backgroundUncertain = ["click"]
        let engine = TaskEngine(desktop: d, planner: nil)
        let program = Program(steps: (1...6).map { Self.click($0) })
        let r = await engine.run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.clicks(d).count == 6, "\(r.compactText)")
        #expect(Self.clicks(d).allSatisfy { $0 == .backgroundFirst }, "\(d.preferences)")
        #expect(r.steps.count == 6 && r.steps.allSatisfy { $0.mode == .background && $0.outcome == "ok (no effect seen yet)" }, "\(r.compactText)")
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(r.summary.contains("were not sent again") && r.summary.contains("foreground: true"), "\(r.summary)")
        // However often it showed nothing, the next call's input goes to the background too.
        _ = await engine.run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.clicks(d).count == 12)
        #expect(Self.clicks(d).allSatisfy { $0 == .backgroundFirst }, "\(d.preferences)")
    }

    @Test func aProvedDropSendsLaterInputOfThatKindAsRealInputForTheRestOfTheCall() async {
        let d = Self.counter()
        let program = Program(steps: [
            Self.click(1, expect: .valueEquals(Target(ref: "e2"), "1"), timeoutMs: 300),
            Self.click(2, expect: .valueEquals(Target(ref: "e2"), "2")),
            Self.click(3),
            Step(id: 4, action: .key, text: "return"),
            Self.click(5, .dclick),
        ])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        // The double click is another kind of input and, written by the caller without an expectation, is not resent.
        #expect(Self.clicks(d) == [.backgroundFirst, .foreground, .foreground, .foreground, .backgroundFirst], "\(r.compactText)")
        #expect(Self.preferences(d) { if case .key = $0 { return true }; return false } == [.backgroundFirst])
        let first = r.steps.filter { $0.id == 1 }
        #expect(first.map(\.mode) == [.background, .foreground], "\(r.compactText)")
        #expect(first.first?.outcome.contains("the app shows no change") == true && first.last?.outcome == "ok", "\(r.compactText)")
        #expect(r.summary.contains("did not take background clicks"), "\(r.summary)")
    }

    @Test func nothingProvedCarriesIntoTheNextCall() async {
        let d = Self.counter()
        let engine = TaskEngine(desktop: d, planner: nil)
        _ = await engine.run(program: Program(steps: [Self.click(1, expect: .valueEquals(Target(ref: "e2"), "1"), timeoutMs: 300), Self.click(2)]),
                             request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.clicks(d) == [.backgroundFirst, .foreground, .foreground])
        d.backgroundUncertain = []
        let before = Self.clicks(d).count
        let r = await engine.run(program: Program(steps: [Self.click(1, expect: .valueEquals(Target(ref: "e2"), "3"))]),
                                 request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Array(Self.clicks(d).dropFirst(before)) == [.backgroundFirst], "\(r.compactText)")
    }

    @Test func aRepeatWithoutAProvedEffectTeachesNothing() async {
        let planned = FakeDesktop()
        planned.mutate { $0.elements = [Self.canvas] }
        planned.backgroundUncertain = ["click"]
        let r = await TaskEngine(desktop: planned, planner: nil).run(
            program: Program(steps: [Self.click(1, .dclick), Self.click(2), Self.click(3, .dclick)]),
            request: GoalRequest(app: "Fake", goal: "edit the shape"))
        #expect(Self.clicks(planned) == [.backgroundFirst, .foreground, .backgroundFirst, .backgroundFirst, .foreground], "\(r.compactText)")

        // A change in the region is no proof of a drop: activation repaints.
        let painted = FakeDesktop()
        painted.mutate { $0.elements = [Self.canvas] }
        painted.backgroundUncertain = ["click"]
        painted.pixelWatch = true
        painted.react = { action, state in
            guard case .click = action else { return nil }
            state.image = CapturedImage(width: 4, height: 4, pixels: [UInt8](repeating: 0, count: 64), origin: ScreenPoint(x: 0, y: 0), scale: 1)
            return nil
        }
        let changed = await TaskEngine(desktop: painted, planner: nil).run(
            program: Program(steps: [Self.click(1, expect: .regionChanged(Target(ref: "e1")), timeoutMs: 300), Self.click(2)]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.clicks(painted) == [.backgroundFirst, .foreground, .backgroundFirst], "\(changed.compactText)")
    }

    @Test func aCallersDoubleClickWithoutAnExpectationIsSentOnce() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [Self.canvas] }
        d.backgroundUncertain = ["click"]
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Self.click(1, .dclick)]),
                                                               request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.clicks(d) == [.backgroundFirst], "\(r.compactText)")
        #expect(r.steps.map(\.outcome) == ["ok (no effect seen yet)"], "\(r.compactText)")
    }

    @Test func anIncompleteSnapshotIsNoEvidenceOfADrop() async {
        for cut in [FakeDesktop.Cut.truncated, .unanswered] {
            let d = FakeDesktop()
            d.mutate { $0.elements = [Self.canvas] }
            d.backgroundUncertain = ["click"]
            d.cutAfterInput = cut
            let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Self.click(1, .dclick)]),
                                                                   request: GoalRequest(app: "Fake", goal: "edit the shape"))
            #expect(Self.clicks(d).count == 1, "\(cut): \(r.compactText)")
        }
        let d = Self.counter()
        d.cutAfterInput = .truncated
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Self.click(1, expect: .valueEquals(Target(ref: "e2"), "1"), timeoutMs: 300)]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.clicks(d).count == 1, "\(r.compactText)")
        let outcome = r.steps.first?.outcome ?? ""
        #expect(outcome.hasPrefix("unverified") && outcome.contains("not read completely"), "\(r.compactText)")
    }

    @Test func typedTextTheFieldNeverShowedIsTypedOnceMoreAsRealInput() async {
        let d = Self.field()
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .type, text: "abc", expect: .valueEquals(Target(ref: "e1"), "abc")),
                                     Step(id: 2, action: .type, text: "d")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.typing(d) == [.backgroundFirst, .foreground, .foreground], "\(r.compactText)")
        let first = r.steps.first { $0.id == 1 }
        #expect(first?.outcome.hasPrefix("not delivered: ") == true && first?.mode == .background, "\(r.compactText)")
        #expect(d.state.elements[0].value == "abcd", "\(r.compactText)")
    }

    @Test func aReadBackProvesAKeyDropButAPlainRepeatDoesNot() async {
        let program = Program(steps: [Step(id: 1, action: .type, text: "abc"), Step(id: 2, action: .type, text: "d")])
        let readBack = Self.field()
        readBack.typeReceipt = .applied
        let proved = await TaskEngine(desktop: readBack, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.typing(readBack) == [.backgroundFirst, .foreground, .foreground], "\(proved.compactText)")
        let unread = Self.field()
        let plain = await TaskEngine(desktop: unread, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.typing(unread) == [.backgroundFirst, .foreground, .backgroundFirst, .foreground], "\(plain.compactText)")
    }

    @Test func typingThatWasToReplaceASelectAllIsNotTypedAgain() async {
        let d = Self.field()
        d.mutate { $0.elements[0].value = "old" }
        d.backgroundUncertain = ["key"]
        d.typeReceipt = .applied
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .key, text: "cmd+a"), Step(id: 2, action: .type, text: "new")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.typing(d) == [.backgroundFirst], "\(r.compactText)")
        #expect(d.state.elements[0].value == "old", "\(r.compactText)")
        #expect(![.completed, .succeeded].contains(r.status), "\(r.compactText)")
    }

    @Test func aDropProvedInAFilePanelSwitchesNothing() async {
        let d = Self.counter()
        d.mutate { $0.elements.append(el("e3", "AXTextField", "Save As", value: "a", id: "saveAsNameTextField")) }
        d.react = { action, state in
            guard case .click = action, let i = state.elements.firstIndex(where: { $0.ref == "e2" }) else { return nil }
            state.elements[i].value = String((Int(state.elements[i].value ?? "0") ?? 0) + 1)
            state.elements.removeAll { $0.ref == "e3" }
            return .valueChanged
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Self.click(1, expect: .valueEquals(Target(ref: "e2"), "1"), timeoutMs: 300), Self.click(2)]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.clicks(d) == [.backgroundFirst, .foreground, .backgroundFirst], "\(r.compactText)")
        #expect(!r.summary.contains("did not take background"), "\(r.summary)")
    }

    @Test func aStepWhoseCheckHeldIsNotNamedAsShowingNoEffect() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [Self.canvas] }
        d.backgroundUncertain = ["click"]
        let r = await TaskEngine(desktop: d, planner: nil).run(
            program: Program(steps: [Self.click(1, expect: .frontmost("Fake")), Self.click(2)]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(Self.clicks(d) == [.backgroundFirst, .backgroundFirst], "\(r.compactText)")
        #expect(r.steps.map(\.outcome) == ["ok", "ok (no effect seen yet)"], "\(r.compactText)")
        #expect(r.summary.contains("step(s) 2 showed no effect"), "\(r.summary)")
    }

    @Test func droppedKindNeedsOneKindAndAProvenEffect() {
        let click = InputKind.click(.left, count: 1)
        #expect(TaskEngine.droppedKind(background: [click], effectShown: true, action: .click, receipt: nil) == click)
        #expect(TaskEngine.droppedKind(background: [click], effectShown: false, action: .click, receipt: .applied) == nil)
        #expect(TaskEngine.droppedKind(background: [.keys], effectShown: false, action: .type, receipt: .applied) == .keys)
        #expect(TaskEngine.droppedKind(background: [.keys], effectShown: false, action: .paste, receipt: .applied) == nil)
        #expect(TaskEngine.droppedKind(background: [click, .keys], effectShown: true, action: .type, receipt: .applied) == nil)
        #expect(TaskEngine.droppedKind(background: [], effectShown: true, action: .click, receipt: nil) == nil)
    }

    @Test func inputKindsTellButtonsAndCountsApart() {
        let p = ScreenPoint(x: 10, y: 10)
        let h = ElementHandle(snapshotId: 1, ref: "e1")
        #expect(PrimitiveAction.click(p).inputKind == .click(.left, count: 1))
        #expect(PrimitiveAction.click(p, count: 2).inputKind == .click(.left, count: 2))
        #expect(PrimitiveAction.click(p, count: 5).inputKind == .click(.left, count: 3))
        #expect(PrimitiveAction.click(p, button: .right).inputKind == .click(.right, count: 1))
        #expect(PrimitiveAction.drag([p, p]).inputKind == .drag)
        #expect(PrimitiveAction.draw([Stroke(points: [p])]).inputKind == .draw)
        #expect(PrimitiveAction.scroll(p, dx: 0, dy: 3).inputKind == .scroll)
        let combo = KeyCombo(key: "a")
        for keys in [PrimitiveAction.key(combo), .keyDown(combo), .type("a"), .paste("a")] { #expect(keys.inputKind == .keys) }
        for none in [PrimitiveAction.keyUp(combo), .hover(p, dwellMs: 0), .press(h), .menu(["File", "New"]), .focus(h), .setValue(h, "1")] {
            #expect(none.inputKind == nil, "\(none)")
        }
        #expect(InputKind.click(.left, count: 1).description == "clicks")
        #expect(InputKind.click(.left, count: 2).description == "double clicks")
        #expect(InputKind.click(.right, count: 1).description == "right clicks")
        #expect(InputKind.draw.description == "strokes")
    }

    static func snapshot(_ elements: [UIElement], truncated: Bool = false, unanswered: Bool = false) -> Snapshot {
        Snapshot(id: 1, app: FakeDesktop().app, windows: [WindowInfo(ref: "w1", title: "Main", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600))],
                 elements: elements, focusedRef: nil, truncated: truncated, unanswered: unanswered, durationMs: 0)
    }

    @Test func showsNoChangeNeedsTwoCompleteSnapshots() {
        let elements = [Self.canvas, el("e2", "AXStaticText", "Count", value: "0")]
        let complete = Self.snapshot(elements)
        #expect(TaskEngine.showsNoChange(complete, Self.snapshot(elements)))
        #expect(!TaskEngine.showsNoChange(Self.snapshot(elements, truncated: true), complete))
        #expect(!TaskEngine.showsNoChange(complete, Self.snapshot(elements, truncated: true)))
        #expect(!TaskEngine.showsNoChange(Self.snapshot(elements, unanswered: true), complete))
        #expect(!TaskEngine.showsNoChange(complete, Self.snapshot(elements, unanswered: true)))
        #expect(!TaskEngine.showsNoChange(complete, Self.snapshot([Self.canvas, el("e2", "AXStaticText", "Count", value: "1")])))
    }

    @Test func showsEffectLeavesFocusOutForDropProof() {
        let before = Self.snapshot([el("e1", "AXTextField", "Name", value: "")])
        let step = Step(id: 1, action: .click, target: Target(ref: "e1"))
        func shows(_ c: Condition, _ focusCounts: Bool) -> Bool {
            TaskEngine.showsEffect(c, step: step, before: before, filesBefore: [:], stamp: { _ in nil }, focusCounts: focusCounts)
        }
        #expect(shows(.focused(Target(ref: "e1")), true))
        #expect(!shows(.focused(Target(ref: "e1")), false))
        #expect(shows(.valueEquals(Target(ref: "e1"), "x"), true) && shows(.valueEquals(Target(ref: "e1"), "x"), false))
        #expect(!shows(.regionChanged(Target(ref: "e1")), true))
    }

    @Test func deliveryNoteNamesSilentStepsOnlyForCallers() {
        let records = [StepRecord(id: 1, description: "click e1", outcome: "ok (no effect seen yet)", mode: .background, ms: 1),
                       StepRecord(id: 2, description: "press e2", outcome: "ok (no effect seen yet)", mode: .accessibility, ms: 1)]
        let note = TaskEngine.deliveryNote(app: "Fake", realInput: [], records: records, explicit: true, status: .completed)
        #expect(note?.contains("step(s) 1 ") == true && note?.contains("2") == false, "\(note ?? "nil")")
        #expect(TaskEngine.deliveryNote(app: "Fake", realInput: [], records: records, explicit: true, status: .succeeded) == nil)
        #expect(TaskEngine.deliveryNote(app: "Fake", realInput: [], records: records, explicit: false, status: .completed) == nil)
        for status in [GoalStatus.succeeded, .completed, .failed, .needsHelp] {
            let switched = TaskEngine.deliveryNote(app: "Fake", realInput: [.click(.left, count: 1)], records: records, explicit: false, status: status)
            #expect(switched?.contains("did not take background clicks") == true, "\(status)")
        }
    }
}
