import Foundation
import Testing
@testable import RCUCore

/// A press or click operates a control the way a person does: where a toolkit's accessibility press only toggles a
/// checkable button, the button is clicked.
@Suite struct ToggleControlTests {
    static func run(_ action: StepAction, on element: UIElement, toolkit: String, delivery: DeliveryPreference = .backgroundFirst) async -> FakeDesktop {
        let d = FakeDesktop()
        d.toolkit = toolkit
        d.mutate { $0.elements = [element] }
        let engine = TaskEngine(desktop: d, planner: nil)
        let r = await engine.run(program: Program(steps: [Step(id: 1, action: action, target: Target(ref: element.ref))]),
                                 request: GoalRequest(app: "Fake", goal: "act", delivery: delivery, explicit: true))
        #expect(r.status == .completed, "\(r.summary)")
        return d
    }

    static func clicks(_ d: FakeDesktop) -> [ScreenPoint] {
        d.performed.compactMap { if case .click(let p, _, _, _) = $0 { return p }; return nil }
    }

    static func presses(_ d: FakeDesktop) -> Int {
        d.performed.filter { if case .press = $0 { return true }; return false }.count
    }

    static let tool = el("e1", "AXCheckBox", "Elliptische Auswahl (J)", value: "0", frame: ScreenRect(x: 26, y: 38, width: 26, height: 26))

    @Test func aQtToolButtonIsClickedWhetherPressedOrClicked() async {
        for action in [StepAction.press, .click] {
            let d = await Self.run(action, on: Self.tool, toolkit: "qt")
            #expect(Self.presses(d) == 0, "\(action): Qt's accessibility press would only toggle the button: \(d.performed)")
            #expect(Self.clicks(d) == [ScreenPoint(x: 39, y: 51)], "\(action): \(d.performed)")
        }
    }

    @Test func aStretchedQtCheckBoxIsClickedOnItsBox() async {
        let option = el("e1", "AXCheckBox", "Metadaten speichern", value: "0", frame: ScreenRect(x: 100, y: 40, width: 400, height: 20))
        let d = await Self.run(.press, on: option, toolkit: "qt")
        #expect(Self.clicks(d) == [ScreenPoint(x: 110, y: 50)], "\(d.performed)")
    }

    @Test func aQtTabIsSelectedByItsPressNotClickedWhereItsCloseButtonIs() async {
        var tab = el("e1", "AXRadioButton", "Notes.txt", value: "0", frame: ScreenRect(x: 100, y: 40, width: 150, height: 22))
        tab.subrole = "AXTabButton"
        for action in [StepAction.press, .click] {
            let d = await Self.run(action, on: tab, toolkit: "qt")
            #expect(Self.presses(d) == 1 && Self.clicks(d).isEmpty, "\(action): \(d.performed)")
        }
    }

    @Test func aStretchedRightToLeftCheckBoxIsClickedAtItsRightEnd() async {
        let option = el("e1", "AXCheckBox", "حفظ البيانات الوصفية", value: "0", frame: ScreenRect(x: 100, y: 40, width: 400, height: 20))
        let d = await Self.run(.press, on: option, toolkit: "qt")
        #expect(Self.clicks(d) == [ScreenPoint(x: 490, y: 50)], "\(d.performed)")
    }

    @Test func otherToolkitsKeepTheirAccessibilityPressInTheBackground() async {
        for action in [StepAction.press, .click] {
            let d = await Self.run(action, on: Self.tool, toolkit: "appkit")
            #expect(Self.presses(d) == 1 && Self.clicks(d).isEmpty, "\(action): \(d.performed)")
        }
        let button = el("e1", "AXButton", "OK")
        let d = await Self.run(.press, on: button, toolkit: "qt")
        #expect(Self.presses(d) == 1, "a Qt push button's press is a click: \(d.performed)")
    }

    @Test func withRealInputAClickIsAClick() async {
        let button = el("e1", "AXButton", "OK")
        let d = await Self.run(.click, on: button, toolkit: "appkit", delivery: .foreground)
        #expect(Self.presses(d) == 0 && Self.clicks(d).count == 1, "\(d.performed)")
    }
}
