import Testing
import ApplicationServices
@testable import RCUMac
@testable import RCUCore

@Test func shortcutStrings() {
    #expect(MenuIndexer.shortcutString(char: "S", virtualKey: nil, modifiers: 1) == "cmd+shift+s")
    #expect(MenuIndexer.shortcutString(char: nil, virtualKey: 51, modifiers: 9) == "shift+backspace")
    #expect(MenuIndexer.shortcutString(char: "N", virtualKey: nil, modifiers: 0) == "cmd+n")
    #expect(MenuIndexer.shortcutString(char: nil, virtualKey: 120, modifiers: 8) == "f2")
    #expect(MenuIndexer.shortcutString(char: nil, virtualKey: nil, modifiers: 0) == nil)
}

@Test func menuTitleNormalization() {
    #expect(MenuIndexer.normalize("Speichern unter …") == "speichern unter")
    #expect(MenuIndexer.normalize("Malebene hinzufügen") == "malebene hinzufugen")
    #expect(MenuIndexer.key(["Datei", "Neu …"]) == MenuIndexer.key(["datei", "Neu..."]))
}

@Test func missingPermissionGuidanceNamesHost() {
    let report = PermissionReport(accessibility: false, screenRecording: false, host: "Codex", backgroundDelivery: true)
    #expect(report.guidance.count == 2)
    #expect(report.guidance.allSatisfy { $0.contains("Codex") })
    #expect(PermissionReport(accessibility: true, screenRecording: true, host: "Claude", backgroundDelivery: true).guidance.isEmpty)
}
