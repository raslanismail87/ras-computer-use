import Foundation
import Testing
@testable import RCUCore

/// A menu path that names no command is answered with the commands it most likely meant.
@Suite struct MenuHintTests {
    static let menus: [MenuCommand] = [
        MenuCommand(path: ["Ablage", "Neues Fenster"], shortcut: "cmd+n"),
        MenuCommand(path: ["Ablage", "Neuer Ordner"], shortcut: "cmd+shift+n"),
        MenuCommand(path: ["Ablage", "Öffnen"], shortcut: "cmd+o"),
        MenuCommand(path: ["Ablage", "Sichern unter…"], shortcut: "cmd+option+shift+s", alternate: true),
        MenuCommand(path: ["Ablage", "Zurücksetzen auf", "Zuletzt gesichert"]),
        MenuCommand(path: ["Ablage", "Zurücksetzen auf", "Alle Versionen durchsuchen…"]),
        MenuCommand(path: ["Bearbeiten", "Kopieren"], shortcut: "cmd+c"),
        MenuCommand(path: ["Fenster", "Neues Fenster mit Auswahl"]),
    ]

    @Test func theCommandsThatShareItsWordsComeFirst() {
        let near = MenuHints.near(["Ablage", "Neues Finder-Fenster"], in: Self.menus).map(\.displayPath)
        #expect(near.first == "Ablage › Neues Fenster", "\(near)")
        // A command of the menu that was named goes before one of another menu, and a word that only begins alike counts.
        #expect(near == ["Ablage › Neues Fenster", "Fenster › Neues Fenster mit Auswahl", "Ablage › Neuer Ordner"], "\(near)")
    }

    @Test func anAlternateAndASubmenuAreFoundByTheirWords() {
        #expect(MenuHints.near(["Ablage", "Speichern unter…"], in: Self.menus).map(\.displayPath) == ["Ablage › Sichern unter…"])
        let reverted = MenuHints.near(["Ablage", "Zurücksetzen"], in: Self.menus).map(\.displayPath)
        #expect(reverted == ["Ablage › Zurücksetzen auf › Zuletzt gesichert", "Ablage › Zurücksetzen auf › Alle Versionen durchsuchen…"], "\(reverted)")
    }

    @Test func theFailureNamesTheClosestCommandsWithTheirShortcuts() {
        let text = MenuHints.notFound(["Ablage", "Neues Finder-Fenster"], in: Self.menus)
        #expect(text?.hasPrefix("menu command not found: Ablage › Neues Finder-Fenster. Closest in the app's menus: \"Ablage › Neues Fenster\" (cmd+n)") == true, "\(text ?? "")")
    }

    @Test func aMenuWithNothingAlikeIsListed() {
        let text = MenuHints.notFound(["Ablage", "Drucken"], in: Self.menus)
        #expect(text == "menu command not found: Ablage › Drucken. The menu \"Ablage\" has: Neues Fenster, Neuer Ordner, Öffnen, Sichern unter…, Zurücksetzen auf ›", "\(text ?? "")")
    }

    @Test func anUnknownMenuIsAnsweredWithTheMenusThereAre() {
        let text = MenuHints.notFound(["Datei", "Drucken"], in: Self.menus)
        #expect(text == "menu command not found: Datei › Drucken. The app's menus are: Ablage, Bearbeiten, Fenster", "\(text ?? "")")
        // Menus that could not be read say nothing about what the app has.
        #expect(MenuHints.notFound(["Datei", "Drucken"], in: []) == nil)
    }

    @Test func aFailedMenuStepTellsTheCallerWhatItCouldHaveMeant() async {
        let d = FakeDesktop()
        d.strictMenus = true
        d.mutate {
            $0.elements = [el("e1", "AXButton", "One")]
            $0.menu = Self.menus
        }
        let engine = TaskEngine(desktop: d, planner: nil)
        let r = await engine.run(program: Program(steps: [Step(id: 1, action: .menu, menu: ["Ablage", "Neues Finder-Fenster"])]),
                                 request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .needsHelp && r.summary.contains("Closest in the app's menus: \"Ablage › Neues Fenster\" (cmd+n)"), "\(r.summary)")
    }
}
