import Foundation
import Testing
@testable import RCUCore

@Suite struct SafetyTargetTests {
    let gate = SafetyGate()
    let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1)

    func classify(_ action: StepAction, role: String?, name: String, text: String? = "x", in app: AppRef? = nil) -> RiskClass? {
        gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: action, target: Target(ref: "e1"), text: text), app: app ?? self.app,
                                              targetNames: [name], targetRole: role))?.risk
    }

    @Test func inputAimedAtAControlThatTakesNoTextIsJudgedAsTheClickThatDeliversIt() {
        for action in [StepAction.focus, .type, .set, .paste] {
            #expect(classify(action, role: "AXButton", name: "Delete") == .delete, "\(action)")
            #expect(classify(action, role: "AXButton", name: "Preferences…") == .settings, "\(action)")
            #expect(classify(action, role: "AXButton", name: "Place order") == .purchase, "\(action)")
            #expect(classify(action, role: "AXButton", name: "Keep") == nil, "\(action)")
            for field in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField", "AXIncrementor"] {
                #expect(classify(action, role: field, name: "Delete reason") == nil, "\(action) into \(field)")
            }
            #expect(classify(action, role: nil, name: "Send message") == nil, "\(action): nothing says the target takes no text")
        }
        #expect(classify(.type, role: "AXButton", name: "Send", text: "hello\n") == .send, "a line break does not hide the click")
        let typed = gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .type, target: Target(role: "AXButton", label: "Send"), text: "x"),
                                                          app: app, targetNames: ["Send"]))
        #expect(typed?.risk == .send, "the plan's own role for the target counts")
    }

    @Test func focusingInSystemSettingsIsExemptOnlyForATextField() {
        let settings = AppRef(name: "System Settings", bundleId: "com.apple.systempreferences", pid: 2)
        #expect(classify(.focus, role: "AXSearchField", name: "Search", in: settings) == nil)
        #expect(classify(.focus, role: "AXCheckBox", name: "Wi-Fi", in: settings) == .system)
        #expect(classify(.wait, role: nil, name: "Wi-Fi", text: nil, in: settings) == nil)
    }

    @Test func typingIntoAButtonNeedsConfirmationBeforeAnythingIsClicked() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Delete"), el("e2", "AXButton", "Keep")] }
        for step in [Step(id: 1, action: .type, target: Target(label: "Delete"), text: "x"), Step(id: 1, action: .focus, target: Target(label: "Delete"))] {
            let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [step]), request: GoalRequest(app: "Fake", goal: "note it"))
            #expect(r.status == .needsConfirmation, "\(step.action): \(r.compactText)")
        }
        #expect(d.performed.isEmpty)
    }

    func key(_ combo: String, held: [Modifier] = [], menu: [MenuCommand]) -> SafetyGate.Decision? {
        gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .key, text: combo), app: app, heldModifiers: held, menu: menu))
    }

    @Test func aShortcutIsJudgedAsTheMenuCommandItTriggers() {
        let menu = [MenuCommand(path: ["Message", "Send"], shortcut: "cmd+shift+d"),
                    MenuCommand(path: ["Edit", "Delete"], shortcut: "backspace"),
                    MenuCommand(path: ["File", "Move to Trash"], enabled: false, shortcut: "cmd+ctrl+t"),
                    MenuCommand(path: ["Edit", "Find and Replace…"], shortcut: "cmd+option+f"),
                    MenuCommand(path: ["App", "Settings…"], shortcut: "cmd+;"),
                    MenuCommand(path: ["Format", "Bold"], shortcut: "cmd+b")]
        #expect(key("cmd+shift+d", menu: menu)?.risk == .send)
        #expect(key("shift+cmd+D", menu: menu)?.risk == .send, "the shortcut in another spelling")
        #expect(key("d", held: [.shift, .command], menu: menu)?.risk == .send, "modifiers held by earlier steps")
        #expect(key("cmd+;", menu: menu)?.risk == .settings)
        #expect(key("cmd+b", menu: menu) == nil)
        #expect(key("cmd+option+f", menu: menu) == nil, "replacing text is an edit")
        #expect(key("backspace", menu: menu) == nil, "a plain key edits text")
        #expect(key("cmd+ctrl+t", menu: menu) == nil, "a disabled command does not run")
        var stale = menu[2]
        stale.stale = true
        #expect(key("cmd+ctrl+t", menu: [stale])?.risk == .delete, "an enabled state read earlier may have changed")
        #expect(key("cmd+shift+d", menu: [])  == nil)
        let down = gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .keydown, text: "cmd+shift+d"), app: app, menu: menu))
        #expect(down?.risk == .send)
    }

    @Test func theUsualOrderButtonsNeedConfirmation() {
        func press(_ name: String) -> RiskClass? {
            gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .press, target: Target(label: name)), app: app, targetNames: [name]))?.risk
        }
        for name in ["Place your order", "Place order", "Place Order", "placeOrderButton", "Complete order", "Confirm order", "Check out",
                     "Check Out", "Bestellung aufgeben", "Bestellung abschließen", "Kauf abschließen", "إتمام الطلب", "تأكيد الطلب"] {
            #expect(press(name) == .purchase, "\(name)")
        }
        for name in ["Order", "Sort order", "Reorder", "Order History", "Checked out items", "Subscribe"] {
            #expect(press(name) == nil, "\(name)")
        }
    }

    @Test func undoingOrRedoingTheLastEditIsNotTheEditItNames() {
        let menu = [MenuCommand(path: ["Edit", "Undo Delete"], shortcut: "cmd+z"), MenuCommand(path: ["Edit", "Redo Move to Trash"], shortcut: "cmd+shift+z")]
        #expect(key("cmd+z", menu: menu) == nil)
        #expect(key("cmd+shift+z", menu: menu) == nil)
        for leaf in ["Undo Delete", "Undo Send", "Redo Delete Rows", "Widerrufen: Löschen", "Löschen widerrufen", "Rückgängig: Senden",
                     "Wiederholen: Löschen", "تراجع عن الحذف"] {
            #expect(gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .menu, menu: ["Edit", leaf]), app: app)) == nil, "\(leaf)")
        }
        #expect(gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .menu, menu: ["Edit", "Delete"]), app: app))?.risk == .delete)
        #expect(gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .menu, menu: ["Mailbox", "Undock and Delete"]), app: app))?.risk == .delete)
        #expect(key("cmd+shift+d", menu: [MenuCommand(path: ["Message", "Send"], shortcut: "cmd+shift+d")])?.risk == .send)
    }

    @Test func valueControlsWrittenThroughAccessibilityAreNotClicked() {
        for role in ["AXDateField", "AXTimeField", "AXWebArea"] {
            for action in [StepAction.focus, .type, .set, .paste] {
                #expect(classify(action, role: role, name: "Send at") == nil, "\(action) into \(role)")
            }
        }
        for role in ["AXSlider", "AXPopUpButton"] {
            #expect(classify(.set, role: role, name: "Remove copy from server") == nil, "set on \(role)")
            #expect(classify(.type, role: role, name: "Remove copy from server") == .delete, "type on \(role)")
        }
    }

    @Test func checkingOutIsAPurchaseOnlyAsAControlsName() {
        let dialog = "Check out what's new in version 5"
        let cont = gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .press, target: Target(label: "Continue")), app: app,
                                                         targetNames: ["Continue"], dialogText: dialog))
        #expect(cont == nil)
        let ret = gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .key, text: "return"), app: app, dialogText: dialog,
                                                        dialogButtons: ["Continue"]))
        #expect(ret == nil)
        let checkout = gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .press, target: Target(label: "OK")), app: app,
                                                             targetNames: ["OK"], dialogText: "Place your order and pay $49?"))
        #expect(checkout?.risk == .purchase)
    }

    @Test func aShortcutForARiskyMenuCommandNeedsConfirmationBeforeAnyKeyIsSent() async {
        let d = FakeDesktop()
        d.mutate { $0.menu = [MenuCommand(path: ["Message", "Send"], shortcut: "cmd+shift+d"), MenuCommand(path: ["Edit", "Undo Delete"], shortcut: "cmd+z")] }
        let send = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .key, text: "cmd+shift+d")]),
                                                                  request: GoalRequest(app: "Fake", goal: "finish the message"))
        #expect(send.status == .needsConfirmation, "\(send.compactText)")
        #expect(d.performed.isEmpty)
        let undo = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .key, text: "cmd+z")]),
                                                                  request: GoalRequest(app: "Fake", goal: "take it back"))
        #expect(undo.status != .needsConfirmation, "\(undo.compactText)")
    }

    @Test(arguments: ["mark", "ocr", "point"])
    func typingAtAButtonReachedWithoutAccessibilityNeedsConfirmation(_ route: String) async {
        let d = SafetyIntentTests.desktop()
        let grounder = FakeGrounder()
        grounder.groundRect = SafetyIntentTests.deleteFrame
        let target: Target
        switch route {
        case "mark": target = Target(mark: "the round icon in the toolbar")
        case "ocr": target = Target(text: "Delete")
        default: target = Target(point: SafetyIntentTests.deleteFrame.center)
        }
        let r = await TaskEngine(desktop: d, planner: nil, grounder: grounder)
            .run(program: Program(steps: [Step(id: 1, action: .type, target: target, text: "x")]), request: GoalRequest(app: "Fake", goal: "note it"))
        #expect(r.status == .needsConfirmation, "\(route): \(r.compactText)")
        #expect(!SafetyIntentTests.sentInput(d), "\(route)")
    }
}
