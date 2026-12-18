import Foundation
import Testing
@testable import RCUCore

@Suite struct SafetyWordTests {
    let gate = SafetyGate()
    let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1)

    func press(_ name: String, dialog: String? = nil) -> RiskClass? {
        gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .press, target: Target(label: name)), app: app, targetNames: [name], dialogText: dialog))?.risk
    }

    func menu(_ path: String...) -> RiskClass? {
        gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .menu, menu: path), app: app))?.risk
    }

    func key(_ combo: String, action: StepAction = .key, held: [Modifier] = [], in app: AppRef? = nil) -> RiskClass? {
        gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: action, text: combo), app: app ?? self.app, heldModifiers: held))?.risk
    }

    @Test func aRiskyShortcutIsRiskyInWhateverOrderItsModifiersAreWritten() {
        for combo in ["cmd+shift+backspace", "shift+cmd+backspace", "shift+cmd+delete", "⇧+⌘+del", "option+cmd+backspace", "cmd+opt+backspace",
                      "alt+cmd+delete", "option+shift+cmd+backspace", "shift+option+cmd+backspace", "cmd+backspace", "CMD+Backspace"] {
            #expect(key(combo) == .delete, "\(combo)")
        }
        for combo in ["cmd+option+escape", "option+cmd+escape", "alt+cmd+esc", "cmd+q", "Cmd+Q", "command+q"] {
            #expect(key(combo) == .quit, "\(combo)")
        }
        #expect(key("cmd+,") == .settings)
        for combo in ["shift+cmd+right", "cmd+shift+s", "backspace", "shift+backspace", "cmd+z", "option+escape", "q"] {
            #expect(key(combo) == nil, "\(combo)")
        }
        #expect(SafetyGate.canonical(KeyCombo(parsing: "shift+cmd+shift+a")!).description == "cmd+shift+a")
    }

    @Test func heldModifiersArePartOfTheShortcutAndReleasesAreNeverHeldBack() {
        #expect(key("q", held: [.command]) == .quit)
        #expect(key("backspace", held: [.shift, .command]) == .delete)
        #expect(key("backspace", held: [.shift]) == nil)
        #expect(key("cmd+q", action: .keydown) == .quit)
        #expect(key("q", action: .keydown, held: [.command]) == .quit)
        #expect(key("cmd", action: .keydown) == nil)
        #expect(key("shift", action: .keydown, held: [.command]) == nil)
        #expect(key("cmd+q", action: .keyup) == nil)
        let settings = AppRef(name: "System Settings", bundleId: "com.apple.systempreferences", pid: 2)
        #expect(key("shift", action: .keydown, in: settings) == .system)
        #expect(key("shift", action: .keyup, in: settings) == nil, "a held key can always be let go")
    }

    @Test func aRiskWordInsideAnotherWordIsNoRisk() {
        for name in ["Eraser", "Eraser Tool", "eraserTool", "EraserButton", "Shared", "Shared with You", "sharedFolderItem", "Recently Deleted",
                     "Horizontal verteilen", "Verteilen", "Gesendet", "Poster", "Save as PostScript…", "PostScript", "SharePoint", "Payload",
                     "Repayment schedule", "Removable Media", "Trashcan Studio", "Publisher", "Quite Imposing", "Buyer",
                     "Compost", "Outpost", "Undelete", "Einteilen", "Zuteilen", "Vorteilen", "Mitteilungen", "Payment", "Payments", "Postal Code", "PayPal",
                     "Open in SharePoint", "Sent", "Deleted Items", "postScriptName", "Erases", "Sharing…",
                     "Ansicht teilen", "Ansicht nicht teilen"] {
            #expect(press(name) == nil, "\(name)")
        }
        #expect(press("Dokument teilen") == .send)
        #expect(menu("Arrange", "Send to Back") == nil)
        #expect(menu("Arrange", "Send to Back…") == nil)
        #expect(menu("Arrange", "Send Backward") == nil)
        #expect(menu("Object", "Arrange", "Send Backwards") == nil)
        #expect(menu("ترتيب", "إرسال إلى الخلف") == nil)
        #expect(press("sendToBackButton") == nil)
        #expect(press("the Send to Back button in the toolbar") == nil)
        #expect(menu("Anordnen", "Horizontal verteilen") == nil)
    }

    @Test func aCommandThatOnlyBeginsLikeAnArrangingCommandStillSends() {
        for name in ["Send to Backup Server", "Send to Back Office", "Send to Front Desk", "Send to Backlog", "Send to Back and Notify", "Send Backward Compatible Copy"] {
            #expect(press(name) == .send, "\(name)")
            #expect(menu("File", name) == .send, "\(name)")
        }
    }

    @Test func aRiskWordUnderAPrefixOrInsideAnIdentifierIsStillCaught() {
        let expected: [(String, RiskClass)] = [
            ("Unpublish", .send), ("Unpublish Site", .send), ("Unshare", .send), ("Reshare", .send), ("Resubmit", .send), ("Republish", .send),
            ("Repost", .send), ("Crosspost", .send), ("Repurchase", .purchase), ("Autopay", .purchase), ("Enable Autopay", .purchase),
            ("Prepay", .purchase), ("Repay Loan", .purchase), ("Rebuy", .purchase),
            ("Vorbestellen", .purchase), ("Jetzt vorbestellen", .purchase), ("Nachbestellen", .purchase), ("Abbestellen", .purchase),
            ("Verkaufen", .purchase), ("Einkaufen", .purchase), ("Zurücksenden", .send), ("Einsenden", .send), ("Weitersenden", .send),
            ("Zusenden", .send), ("Übersenden", .send), ("Mitteilen", .send), ("Weiterverkaufen", .purchase), ("Weglöschen", .delete),
            ("MoveToTrash", .delete), ("moveToTrash", .delete), ("EmptyTrash", .delete), ("DeleteAll", .delete), ("RemoveAll", .delete),
            ("SendMessage", .send), ("SendNow", .send), ("sendMessage:", .send), ("deleteSelectedItems:", .delete), ("tableView:deleteRow:", .delete),
            ("NSToolbarDeleteItem", .delete), ("com.apple.mail.delete", .delete), ("toolbar.send", .send), ("delete-forever", .delete),
            ("btn-send", .send), ("trash.fill", .delete), ("TrashFull", .delete), ("QuitApp", .quit), ("ApplePay", .purchase), ("DELETE", .delete),
            // Typed with combining marks instead of composed letters.
            ("Lo\u{308}schen", .delete), ("U\u{308}berschreiben", .overwrite), ("Vero\u{308}ffentlichen", .send),
        ]
        for (name, risk) in expected { #expect(press(name) == risk, "\(name)") }
        #expect(press("OK", dialog: "Sind Sie sicher, die Nachricht abzusenden?") == .send, "German puts \"zu\" inside the verb")
        #expect(press("OK", dialog: "The page will be unpublished.") == .send)
    }

    @Test func realRiskWordsAreStillCaughtInEveryLanguageOfTheVocabulary() {
        let expected: [(String, RiskClass)] = [
            ("Delete", .delete), ("Delete…", .delete), ("Delete All", .delete), ("Move to Trash", .delete), ("Erase", .delete),
            ("Erase All Content and Settings…", .delete), ("Remove", .delete), ("Remove Item", .delete), ("Send", .send), ("Send Message", .send),
            ("Resend", .send), ("Send to Printer", .send), ("Share…", .send), ("Post", .send), ("Submit", .send), ("Publish…", .send),
            ("Buy Now", .purchase), ("Pay", .purchase), ("Apple Pay", .purchase), ("Checkout", .purchase), ("Quit TextEdit", .quit),
            ("Don’t Save", .discard), ("Don't Save", .discard), ("Discard Changes", .discard), ("Overwrite", .overwrite), ("Replace", .overwrite),
            ("deleteButton", .delete), ("DeleteButton", .delete), ("DontSaveButton", .discard), ("trash_button", .delete),
            ("sendMessageButton", .send), ("btnRemove2", .delete), ("ShareMenu", .send),
            ("Löschen", .delete), ("Endgültig löschen", .delete), ("Alle löschen …", .delete), ("In den Papierkorb legen", .delete),
            ("Entfernen", .delete), ("Senden", .send), ("Absenden", .send), ("Teilen …", .send), ("Veröffentlichen", .send),
            ("Jetzt kaufen", .purchase), ("Zahlungspflichtig bestellen", .purchase), ("Nicht sichern", .discard), ("Verwerfen", .discard),
            ("Sofort beenden", .quit), ("TextEdit beenden", .quit), ("Überschreiben", .overwrite), ("Ersetzen", .overwrite),
            ("حذف", .delete), ("الحذف", .delete), ("حذف الكل", .delete), ("احذف", .delete), ("حذفها", .delete), ("إزالة", .delete),
            ("إرسال", .send), ("وإرسال", .send), ("نشر", .send), ("شراء", .purchase), ("الدفع", .purchase), ("عدم الحفظ", .discard),
            ("إنهاء", .quit), ("استبدال", .overwrite),
        ]
        for (name, risk) in expected { #expect(press(name) == risk, "\(name)") }
        #expect(menu("File", "Move to Trash") == .delete)
        #expect(menu("Ablage", "In den Papierkorb legen") == .delete)
        #expect(menu("Message", "Send Again") == .send)
    }

    @Test func aDialogsSentenceMayInflectTheWord() {
        #expect(press("OK", dialog: "This item will be deleted immediately. You can’t undo this action.") == .delete)
        #expect(press("OK", dialog: "Your changes will be discarded.") == .discard)
        #expect(press("Continue", dialog: "The message will be published to everyone.") == .send)
        #expect(press("OK", dialog: "Deleting these 3 items cannot be undone.") == .delete)
        #expect(press("OK", dialog: "The form is being submitted.") == .send)
        #expect(press("OK", dialog: "Der Inhalt des Papierkorbs geht verloren.") == .delete)
        #expect(press("OK", dialog: "Choose a size for the new image.") == nil)
        // Only the word's own forms count, not other words that begin with it.
        for text in ["Use the eraser to rub out strokes.", "Your payment method was updated.", "Do you want to postpone the update?",
                     "The postal code is invalid.", "This will take quite a while.", "Buyer protection applies.", "Contact the publisher."] {
            #expect(press("OK", dialog: text) == nil, "\(text)")
            let returns = SafetyGate.ActionIntent(step: Step(id: 1, action: .key, text: "return"), app: app, dialogText: text, dialogButtons: ["OK"])
            #expect(gate.classify(returns) == nil, "\(text)")
        }
        #expect(press("OK", dialog: "Tap Post to continue.") == .send && press("OK", dialog: "You will pay now.") == .purchase)
        let returns = SafetyGate.ActionIntent(step: Step(id: 1, action: .key, text: "return"), app: app, dialogText: "“notes.txt” will be removed.",
                                              dialogButtons: ["OK", "Cancel"])
        #expect(gate.classify(returns)?.risk == .delete)
    }

    @Test func aStrokeOperatesTheControlItIsDrawnOnAndPastedTextIsOrdinaryInput() {
        func intent(_ action: StepAction, on name: String, text: String? = nil, dialogButtons: [String] = [], insertsLine: Bool = false) -> RiskClass? {
            gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: action, target: Target(ref: "e1"), text: text), app: app, targetNames: [name],
                                                  dialogButtons: dialogButtons, inDialog: !dialogButtons.isEmpty, returnInsertsText: insertsLine))?.risk
        }
        #expect(intent(.draw, on: "Canvas", text: "M 10 10 L 90 90") == nil)
        #expect(intent(.draw, on: "Layer 1") == nil)
        #expect(intent(.draw, on: "Delete", text: "M 10 10 L 90 90") == .delete, "a stroke on a button presses it")
        #expect(intent(.draw, on: "Preferences") == .settings)
        // Text put into a field is content, whatever the field is for; so is pasted text with line breaks in it.
        for action in [StepAction.type, .paste] {
            #expect(intent(action, on: "Send message", text: "Delete everything") == nil, "\(action)")
            #expect(intent(action, on: "Message", text: "hello", dialogButtons: ["Delete", "Cancel"]) == nil, "\(action)")
        }
        #expect(intent(.paste, on: "Message", text: "a\tb\nc\td", dialogButtons: ["Delete", "Cancel"]) == nil)
        // A line break in typed text is the Return key, which presses the dialog's default button.
        #expect(intent(.type, on: "Name", text: "draft\n", dialogButtons: ["Delete", "Cancel"]) == .delete)
        #expect(intent(.type, on: "Name", text: "a\tb\nc\td", dialogButtons: ["Replace", "Cancel"]) == .overwrite)
        #expect(intent(.type, on: "Name", text: "draft\n", dialogButtons: ["Create", "Cancel"]) == nil)
        #expect(intent(.type, on: "Notes", text: "one\ntwo", dialogButtons: ["Delete", "Cancel"], insertsLine: true) == nil)
        // The text goes to the element the step names, wherever keyboard focus is before the step.
        func typed(into role: String?, focusInTextArea: Bool, target: Target = Target(ref: "e1")) -> RiskClass? {
            gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .type, target: target, text: "Line one\nLine two"), app: app,
                                                  targetNames: ["Description"], dialogButtons: ["Cancel", "Submit"], inDialog: true,
                                                  returnInsertsText: focusInTextArea, targetRole: role))?.risk
        }
        #expect(typed(into: "AXTextArea", focusInTextArea: false) == nil, "a text area that has no focus yet still takes the lines")
        #expect(typed(into: "AXTextField", focusInTextArea: true) == .send, "a single-line field does not, though focus was in a text area")
        #expect(typed(into: nil, focusInTextArea: false, target: Target(role: "AXTextArea", label: "Description")) == nil, "the plan's own word for the target counts")
        #expect(typed(into: nil, focusInTextArea: false) == .send, "nothing says the lines are inserted")
        #expect(typed(into: nil, focusInTextArea: true) == nil)
        let settings = AppRef(name: "System Settings", bundleId: "com.apple.systempreferences", pid: 2)
        for action in [StepAction.draw, .paste, .type] {
            #expect(gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: action, text: "x"), app: settings))?.risk == .system)
        }
    }

    @Test func aDialogsButtonThatCarriesOutWhatItsSentenceNamesNeedsConfirmation() {
        let sentence = "All website data will be removed. This cannot be undone."
        for name in ["Clear History", "Clear History…", "Clear", "Empty", "Reset", "Reset Safari", "Revert", "Proceed", "Sign Out", "Log Out",
                     "Turn Off", "Disable", "Leeren", "Zurücksetzen", "Abmelden", "Ausschalten", "Deaktivieren"] {
            #expect(press(name, dialog: sentence) == .delete, "\(name)")
        }
        #expect(press("Zurücksetzen", dialog: "Möchten Sie alle Einstellungen und Daten löschen?") == .delete)
        // The dialog's other buttons, and these buttons where the sentence names no risk, are pressed without asking.
        for name in ["Save", "Keep", "Cancel", "Clearance", "Resetting Guide", "Disabled", "Clear History"] {
            #expect(press(name, dialog: name == "Clear History" ? "Choose how far back to clear." : sentence) == nil, "\(name)")
        }
        #expect(press("Save", dialog: "Do you want to keep this new document? You can choose to save your changes, or delete this document immediately.") == nil)
    }

    @Test func theShortcutsThatQuitWithWindowsLogOutOrLockTheScreenNeedConfirmation() {
        for combo in ["cmd+shift+q", "shift+cmd+q", "cmd+shift+option+q", "option+shift+cmd+q", "cmd+option+q", "alt+cmd+q"] {
            #expect(key(combo) == .quit, "\(combo)")
        }
        #expect(key("ctrl+cmd+q") == .system)
        #expect(key("q", held: [.command, .shift]) == .quit)
        #expect(key("shift+q") == nil && key("ctrl+q") == nil)
    }

    @Test func aShortcutWrittenInAnotherOrderStopsTheRun() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "File")] }
        for combo in ["shift+cmd+backspace", "option+cmd+escape"] {
            let r = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: [Step(id: 1, action: .key, text: combo)]),
                                                                    request: GoalRequest(app: "Fake", goal: "empty the trash"))
            #expect(r.status == .needsConfirmation, "\(combo): \(r.compactText)")
        }
        #expect(d.performed.isEmpty)
    }

    @Test func anEraserToolIsPressedWithoutConfirmation() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Eraser"), el("e2", "AXButton", "Shared")] }
        let program = Program(steps: [Step(id: 1, action: .press, target: Target(label: "Eraser")), Step(id: 2, action: .press, target: Target(label: "Shared"))])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "pick the eraser"))
        #expect(r.status != .needsConfirmation, "\(r.compactText)")
        #expect(d.performed.count == 2)
    }
}
