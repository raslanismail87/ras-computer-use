import Testing
@testable import RCUCore

@Test func keyComboParsing() {
    #expect(KeyCombo(parsing: "cmd+shift+a") == KeyCombo(key: "a", modifiers: [.command, .shift]))
    #expect(KeyCombo(parsing: "Shift+Backspace") == KeyCombo(key: "backspace", modifiers: [.shift]))
    #expect(KeyCombo(parsing: "enter") == KeyCombo(key: "return"))
    #expect(KeyCombo(parsing: "⌘+z") == KeyCombo(key: "z", modifiers: [.command]))
    #expect(KeyCombo(parsing: "hyper+x") == nil)
    #expect(KeyCombo(key: "s", modifiers: [.command, .option]).description == "cmd+option+s")
}
