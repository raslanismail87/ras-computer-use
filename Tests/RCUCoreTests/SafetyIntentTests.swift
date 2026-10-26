import Foundation
import Testing
@testable import RCUCore

@Suite struct SafetyIntentTests {
    static let deleteFrame = ScreenRect(x: 100, y: 100, width: 80, height: 24)

    static func desktop() -> FakeDesktop {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Delete", frame: deleteFrame), el("e2", "AXButton", "Keep")] }
        d.ocrBoxes = [TextBox(text: "Delete", frame: deleteFrame, confidence: 0.9)]
        return d
    }

    static func sentInput(_ d: FakeDesktop) -> Bool {
        d.performed.contains { a in
            switch a { case .press, .click, .key, .type, .drag: return true; default: return false }
        }
    }

    @Test(arguments: ["ax", "mark", "ocr", "point"])
    func everyRouteToADeleteButtonNeedsConfirmation(_ route: String) async {
        let d = Self.desktop()
        let grounder = FakeGrounder()
        grounder.groundRect = Self.deleteFrame
        let target: Target
        switch route {
        case "ax": target = Target(role: "AXButton", label: "Delete")
        case "mark": target = Target(mark: "the round icon in the toolbar")
        case "ocr": target = Target(text: "Delete")
        default: target = Target(point: Self.deleteFrame.center)
        }
        let program = Program(steps: [Step(id: 1, action: .click, target: target)], doneWhen: .gone(Target(label: "Delete")))
        let r = await TaskEngine(desktop: d, planner: nil, grounder: grounder).run(program: program, request: GoalRequest(app: "Fake", goal: "remove it"))
        #expect(r.status == .needsConfirmation, "\(route): \(r.compactText)")
        #expect(!Self.sentInput(d), "\(route)")
    }

    @Test func allowedDeleteProceedsThroughAnyRoute() async {
        let d = Self.desktop()
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(point: Self.deleteFrame.center))])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "remove it", allow: [.delete]))
        #expect(r.status != .needsConfirmation)
        #expect(d.performed.contains { if case .click = $0 { return true }; return false })
    }

    @Test func returnThatWouldConfirmAnOverwriteNeedsConfirmation() async {
        let d = FakeDesktop()
        d.mutate { s in
            s.windows.append(WindowInfo(ref: "w2", title: "", role: "AXWindow", subrole: "AXDialog",
                                        frame: ScreenRect(x: 200, y: 200, width: 300, height: 120), isFocused: true))
            s.windows[0].isFocused = false
            s.elements = [el("e1", "AXStaticText", value: "“a.txt” already exists. Do you want to replace it?", window: "w2"),
                          el("e2", "AXButton", "Replace", window: "w2"), el("e3", "AXButton", "Cancel", window: "w2")]
        }
        let program = Program(steps: [Step(id: 1, action: .key, text: "return")])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "save"))
        #expect(r.status == .needsConfirmation, "\(r.compactText)")
        #expect(!Self.sentInput(d))
        let allowed = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "save", allow: [.overwrite]))
        #expect(allowed.status != .needsConfirmation)
    }

    @Test func returnInAnOrdinaryDialogIsNotGated() async {
        let d = FakeDesktop()
        d.mutate { s in
            s.windows.append(WindowInfo(ref: "w2", title: "", role: "AXWindow", subrole: "AXDialog", isFocused: true))
            s.windows[0].isFocused = false
            s.elements = [el("e1", "AXStaticText", value: "New image", window: "w2"), el("e2", "AXButton", "Create", window: "w2")]
        }
        let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .key, text: "return")]),
                                                                request: GoalRequest(app: "Fake", goal: "create"))
        #expect(r.status != .needsConfirmation)
    }

    @Test func launchingADeniedAppIsRefusedBeforeItStarts() async {
        let d = FakeDesktop()
        let program = Program(steps: [Step(id: 1, action: .launch, text: "Terminal"), Step(id: 2, action: .type, text: "rm -rf ~")])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "open a shell", allow: Set(RiskClass.allCases)))
        #expect(r.status != .succeeded)
        #expect(d.launches.isEmpty)
        #expect(!Self.sentInput(d))
    }

    @Test func inputCarriesTheObservedWindow() async {
        let d = FakeDesktop()
        d.mutate { s in
            s.windows = [WindowInfo(ref: "w1", title: "Small", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 300, height: 200),
                                    isMain: true, isFocused: true, windowId: 11),
                         WindowInfo(ref: "w2", title: "Large", role: "AXWindow", frame: ScreenRect(x: 400, y: 0, width: 900, height: 700), windowId: 22)]
            s.elements = [el("e1", "AXButton", "Go", window: "w1"), el("e2", "AXButton", "Go", frame: ScreenRect(x: 500, y: 50, width: 60, height: 20), window: "w2")]
        }
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e1")), Step(id: 2, action: .click, target: Target(ref: "e2"))])
        _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "click"))
        #expect(d.windows.contains(11) && d.windows.contains(22))
    }
}
