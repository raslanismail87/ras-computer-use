import Foundation
import Testing
@testable import RCUCore

@Suite struct SafetyWordTests {
    let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1)
    func press(_ name: String, dialog: String? = nil) -> RiskClass? {
        SafetyGate.risks(app: app, names: [name], dialog: dialog).first
    }

    func menu(_ path: String...) -> RiskClass? {
        SafetyGate.risks(app: app, path: path).first
    }

    func key(_ combo: String, held: [Modifier] = []) -> RiskClass? {
        SafetyGate.risks(app: app, key: SafetyGate.canonical(KeyCombo(parsing: combo)!, held: held)).first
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
            #expect(SafetyGate.risks(app: app, key: KeyCombo(key: "return"), dialog: text, buttons: ["OK"]).isEmpty)
        }
        #expect(SafetyGate.risks(app: app, key: KeyCombo(key: "return"), dialog: "Your file will be removed.", buttons: ["OK", "Cancel"]) == [.delete])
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

}
