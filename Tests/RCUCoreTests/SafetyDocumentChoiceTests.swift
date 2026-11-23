import Foundation
import Testing
@testable import RCUCore

@Suite struct SafetyDocumentChoiceTests {
    let gate = SafetyGate()
    let app = AppRef(name: "Numbers", bundleId: "com.example.sheets", pid: 1)
    static let unnamed = "Replace the table's 20 body rows with the supplied rows, starting at the cell in row 2 of column A"

    func menu(_ path: [String], goal: String?) -> SafetyGate.Decision? {
        gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .menu, menu: path), app: app, goal: goal))
    }

    @Test func openingARecentDocumentTheGoalDoesNotNameIsRefusedInEveryLanguage() {
        let paths: [[String]] = [
            ["File", "Open Recent", "Quarterly-forecast"], ["Ablage", "Benutzte Dokumente", "Quarterly-forecast"],
            ["Datei", "Zuletzt verwendet", "Quarterly-forecast.numbers"], ["Fichier", "Ouvrir l’élément récent", "Quarterly-forecast"],
            ["Fichier", "Documents récents", "Quarterly-forecast"], ["Archivo", "Abrir recientes", "Quarterly-forecast"],
            ["Archivo", "Abrir reciente", "Quarterly-forecast"], ["Archivio", "Apri recenti", "Quarterly-forecast"],
            ["Apple", "Recent Items", "Quarterly-forecast"], ["File", "Open Recent", "Budget — Documents"],
        ]
        for path in paths {
            let d = menu(path, goal: Self.unnamed)
            #expect(d?.refused == true, "\(path)")
            #expect(d.map { !$0.isLifted(by: Set(RiskClass.allCases)) } == true, "allow cannot lift it: \(path)")
            #expect(d?.reason.contains(path.last!) == true, "\(path): \(d?.reason ?? "")")
        }
    }

    @Test func aGoalThatNamesTheRecentDocumentMayOpenIt() {
        let named: [(String, String)] = [
            ("open Budget.numbers from the recent documents", "Budget"), ("open Budget.numbers from the recent documents", "Budget.numbers"),
            ("open budget from the recent documents", "Budget.numbers"), ("Öffne „Übersicht 2026“ und trage 5 ein", "Ubersicht 2026"),
            ("ouvre le document resume et ajoute une ligne", "Résumé"), ("Put 3 into Quarterly-forecast", "Quarterly-forecast — Desktop"),
            ("open \"Q3\" and add a row", "Q3"), ("open Q3.numbers", "Q3"), ("open budget.numbers", "~/Documents/Budget.numbers"),
        ]
        for (goal, leaf) in named {
            #expect(menu(["File", "Open Recent", leaf], goal: goal) == nil, "\(goal) / \(leaf)")
            #expect(menu(["Ablage", "Benutzte Dokumente", leaf], goal: goal) == nil, "\(goal) / \(leaf)")
        }
    }

    @Test func aNameTheGoalOnlyContainsAsPartOfAnotherWordIsNotNamed() {
        #expect(menu(["File", "Open Recent", "A"], goal: Self.unnamed)?.refused == true, "column A does not name a document called A")
        #expect(menu(["File", "Open Recent", "Q3"], goal: "summarise the Q3s")?.refused == true)
        #expect(menu(["File", "Open Recent", "Budget"], goal: "update the budgets sheet")?.refused == true)
    }

    @Test func theRecentDocumentsMenusOwnCommandsAreNotDocuments() {
        for path in [["File", "Open Recent", "Clear Menu"], ["Fichier", "Ouvrir l’élément récent", "Effacer le menu"],
                     ["Archivo", "Abrir recientes", "Borrar menú"], ["File", "Open Recent", "More…"], ["File", "Open Recent"],
                     ["Ablage", "Benutzte Dokumente", "Einträge löschen"]] {
            #expect(menu(path, goal: Self.unnamed)?.refused != true, "\(path)")
        }
        #expect(menu(["Ablage", "Benutzte Dokumente", "Einträge löschen"], goal: Self.unnamed)?.risk == .delete, "it still deletes the list")
        #expect(menu(["File", "Open…"], goal: Self.unnamed) == nil)
        #expect(menu(["Go", "Recents"], goal: Self.unnamed) == nil, "a window of recent files chooses nothing yet")
    }

    @Test func aProgramWithoutAGoalToJudgeByChoosesItsOwnDocument() {
        #expect(menu(["File", "Open Recent", "Quarterly-forecast"], goal: nil) == nil)
    }

    @Test func pressingAnItemOfTheRecentDocumentsMenuIsTheSameChoice() {
        func press(_ name: String, in containers: [String], goal: String = Self.unnamed) -> SafetyGate.Decision? {
            gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .press, target: Target(role: "AXMenuItem", label: name)), app: app,
                                                  targetNames: [name], targetRole: "AXMenuItem", goal: goal, targetContainers: containers))
        }
        #expect(press("Quarterly-forecast", in: ["Open Recent", "File"])?.refused == true)
        #expect(press("Quarterly-forecast", in: ["Benutzte Dokumente", "Ablage"])?.refused == true)
        #expect(press("Clear Menu", in: ["Open Recent", "File"]) == nil)
        #expect(press("Budget", in: ["Open Recent", "File"], goal: "open Budget and add a row") == nil)
        #expect(press("Quarterly-forecast", in: ["File"]) == nil)
    }

    @Test func theNamesAroundAMenuItemAreItsEnclosingMenus() {
        var item = el("e3", "AXMenuItem", "Quarterly-forecast")
        item.parentRef = "e2"
        var submenu = el("e2", "AXMenu", "Open Recent")
        submenu.parentRef = "e1"
        let file = el("e1", "AXMenuBarItem", "File")
        let snap = Snapshot(id: 1, app: app, windows: [], elements: [file, submenu, item], focusedRef: nil, truncated: false, durationMs: 0)
        #expect(SafetyGate.containerNames(of: item, in: snap) == ["Open Recent", "File"])
    }

    @Test func typingTheFileOfAnOpenPanelChoosesThatDocument() {
        func type(_ text: String, goal: String = Self.unnamed, buttons: [String] = ["Open", "Cancel"]) -> SafetyGate.Decision? {
            gate.classify(SafetyGate.ActionIntent(step: Step(id: 1, action: .type, target: Target(ref: "e1"), text: text), app: app,
                                                  targetNames: ["File name"], dialogButtons: buttons, inDialog: true, targetRole: "AXTextField", goal: goal))
        }
        #expect(type("~/Documents/Quarterly-forecast.numbers")?.refused == true)
        #expect(type("~/Documents/Quarterly-forecast.numbers\n")?.refused == true, "with the Return that opens it")
        #expect(type("/Users/someone/Desktop/old.numbers", buttons: ["Öffnen", "Abbrechen"])?.refused == true)
        #expect(type("~/Documents/Budget.numbers", goal: "open ~/Documents/Budget.numbers and add a row") == nil)
        #expect(type("~/Documents/Budget.numbers", goal: "open the Budget document") == nil)
        #expect(type("~/Documents/", goal: "open the Budget document") == nil, "a folder is where to look, not a choice")
        #expect(type("~/Documents/report.numbers", buttons: ["Save", "Cancel"]) == nil, "a save panel names the file it writes")
        #expect(type("budget", buttons: ["Open", "Cancel"]) == nil, "a search word is no path")
    }

    @Test func aRecentDocumentTheGoalDoesNotNameEndsTheRunAskingForHelpWhateverIsAllowed() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "File")] }
        let program = Program(steps: [Step(id: 1, action: .menu, menu: ["File", "Open Recent", "Quarterly-forecast"])])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program,
            request: GoalRequest(app: "Fake", goal: "Replace the table's 20 body rows", allow: Set(RiskClass.allCases)))
        #expect(r.status == .needsHelp, "\(r.compactText)")
        #expect(d.performed.isEmpty)
        _ = await TaskEngine(desktop: d, planner: nil).run(program: program,
            request: GoalRequest(app: "Fake", goal: "open Quarterly-forecast from the recent documents"))
        #expect(d.performed.contains { if case .menu = $0 { return true }; return false })
    }
}
