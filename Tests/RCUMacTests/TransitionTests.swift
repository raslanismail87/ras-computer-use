import CoreGraphics
import Foundation
import RCUCore
import Testing
@testable import RCUMac

@Suite struct TransitionTests {
    private func scene(_ id: UInt32, dialog: Bool = false, menu: Bool = false) -> Scene {
        let bounds = CGRect(x: 0, y: 0, width: 480, height: 300)
        let surface = Surface(pid: 1, owner: 1, id: id, logical: id, bounds: bounds,
                              content: bounds, dialog: dialog, floating: menu)
        return Scene(surface: surface, root: nil, windows: [:], stack: [])
    }

    private func wait(_ condition: WaitCondition = .dialog) throws -> Transition {
        let view = LiveView(bounds: ScreenRect(x: 0, y: 0, width: 480, height: 300), width: 480, height: 300)
        let old = ViewState(scene: scene(1), picture: nil, view: view, catalog: Catalog(), titles: [],
                            commands: [], focus: nil, windowChoices: [], detail: nil)
        return try #require(Transition(ObservationWait(condition, timeoutMs: 200), previous: old, now: 0))
    }

    @Test func lateDialogMustPersistThroughCapture() throws {
        var observation = try wait()
        let dialog = scene(1, dialog: true)
        #expect(observation.probe(scene(1), focus: nil, now: 0.05) == .poll(60))
        guard case .settle(let remaining) = observation.probe(dialog, focus: nil, now: 0.195) else {
            Issue.record("A new sheet must settle")
            return
        }
        #expect((1...6).contains(remaining))
        #expect(observation.probe(dialog, focus: nil, now: 0.215) == .capture)
        #expect(observation.report(dialog, focus: nil).contains("dialog observed"))
        #expect(observation.report(scene(2, dialog: true), focus: nil).contains("not observed"))
        #expect(observation.probe(scene(1), focus: nil, now: 0.22) == .capture)
        #expect(observation.report(dialog, focus: nil).contains("not observed"))
    }

    @Test func notificationAndUnrelatedMenuCannotProveDialog() throws {
        var observation = try wait()
        let menu = scene(2, menu: true)
        #expect(observation.probe(menu, focus: nil, now: 0.1) == .capture)
        #expect(observation.report(menu, focus: nil).contains("not observed"))
        let late = scene(3, dialog: true)
        #expect(observation.probe(late, focus: nil, now: 0.24) == .capture)
        #expect(observation.report(late, focus: nil).contains("not observed"))
    }

    @Test func structuralNotificationsAreScopedToTheAction() {
        let pulse = Pulse()
        let first = pulse.mark
        pulse.send()
        #expect(!pulse.transition(since: first))
        pulse.send(transition: true)
        let next = pulse.mark
        pulse.send()
        #expect(pulse.transition(since: first))
        #expect(!pulse.transition(since: next))
    }

    @Test func tabRequiresEvidenceForTextEditingShortcutsAndMenuCommands() {
        let command = MenuCommand(path: ["Edit", "Paste"], shortcut: "cmd+v")
        #expect(Action.choose(1).requiresTextFocus(commands: [command]))
        #expect(!Action.choose(2).requiresTextFocus(commands: [command]))
        #expect(Action.key(.init(key: "a", modifiers: [.command])).requiresTextFocus(commands: []))
        #expect(Action.type("Text").requiresTextFocus(commands: []))
        #expect(!Action.key(.init(key: "right")).requiresTextFocus(commands: []))
    }
}
