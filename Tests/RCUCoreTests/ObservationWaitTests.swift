import Testing
@testable import RCUCore

@Suite struct ObservationWaitTests {
    private let document = WindowState(id: 1)
    private let sheet = WindowState(id: 1, dialog: true)
    private let menu = WindowState(id: 2, menu: true)

    @Test func newDialogCanShareTheDocumentWindowButMustStillBeVisible() {
        let wait = WaitCondition.dialog
        #expect(wait.matches(previous: document, current: sheet, newTextFocus: false))
        #expect(!wait.matches(previous: sheet, current: sheet, newTextFocus: true))
        #expect(!wait.matches(previous: document, current: document, newTextFocus: true))
        #expect(!wait.matches(previous: sheet, current: document, newTextFocus: true))
        #expect(wait.matches(previous: sheet, current: WindowState(id: 3, dialog: true), newTextFocus: false))
    }

    @Test func menusAndDialogsDoNotCountAsOrdinaryWindowChanges() {
        let wait = WaitCondition.window
        #expect(wait.matches(previous: WindowState(id: nil), current: document, newTextFocus: false))
        #expect(wait.matches(previous: document, current: WindowState(id: 3), newTextFocus: false))
        #expect(!wait.matches(previous: document, current: document, newTextFocus: true))
        #expect(!wait.matches(previous: document, current: menu, newTextFocus: true))
        #expect(!wait.matches(previous: document, current: WindowState(id: 3, dialog: true), newTextFocus: true))
        #expect(WaitCondition.menu.matches(previous: document, current: menu, newTextFocus: false))
        #expect(!WaitCondition.menu.matches(previous: menu, current: menu, newTextFocus: false))
    }

    @Test func focusRequiresANewEditorOnAVisibleSurface() {
        let wait = WaitCondition.textFocus
        #expect(wait.matches(previous: document, current: document, newTextFocus: true))
        #expect(!wait.matches(previous: document, current: sheet, newTextFocus: false))
        #expect(!wait.matches(previous: document, current: menu, newTextFocus: true))
        for condition in WaitCondition.allCases {
            #expect(!condition.matches(previous: document, current: WindowState(id: nil), newTextFocus: true))
        }
    }

    @Test func waitBudgetReservesCaptureTimeWithoutExtendingTheTurn() {
        let wait = ObservationWait(.dialog, timeoutMs: 1250)
        #expect(wait.deadline(from: 10, turnDeadline: nil) == 11.25)
        #expect(wait.deadline(from: 10, turnDeadline: 30) == 11.25)
        let clipped = wait.deadline(from: 10, turnDeadline: 12)
        #expect(clipped > 10 && clipped < 11.25)
        #expect(wait.deadline(from: 11, turnDeadline: 12) <= 11)
        #expect(wait.deadline(from: 13, turnDeadline: 12) <= 12)
    }
}
