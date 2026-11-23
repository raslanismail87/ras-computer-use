import ApplicationServices
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

/// Menu items stand in as application elements of made-up process numbers: distinct, and never asked anything.
@Suite struct MenuAlternateTests {
    let primary = AXUIElementCreateApplication(90_001)
    let alternate = AXUIElementCreateApplication(90_002)
    let other = AXUIElementCreateApplication(90_003)

    /// What `MenuIndexer.build` makes of a menu that lists a command and then its Option alternate.
    func index() -> MenuIndexer.Index {
        let commands = [
            MenuCommand(path: ["Finder", "Empty Trash…"], shortcut: "cmd+shift+backspace"),
            MenuCommand(path: ["Finder", "Empty Trash"], shortcut: "cmd+shift+option+backspace", alternate: true),
            MenuCommand(path: ["File", "New Folder"], shortcut: "cmd+shift+n"),
        ]
        let elements = [primary, alternate, other]
        var items: [String: AXUIElement] = [:]
        for (cmd, el) in zip(commands, elements) { items[MenuIndexer.key(cmd.path)] = el }
        return MenuIndexer.Index(commands: commands, items: items, builtAt: Date())
    }

    func found(_ path: [String]) -> (alternate: Bool, element: AXUIElement)? {
        MenuIndexer.find(path, in: index()).map { ($0.0.alternate, $0.1) }
    }

    @Test func aCommandIsPressedThroughItsOwnElementNotItsAlternates() throws {
        let hit = try #require(found(["Finder", "Empty Trash…"]))
        #expect(!hit.alternate && CFEqual(hit.element, primary))
    }

    @Test func theAlternateNamedExactlyIsTheAlternate() throws {
        let hit = try #require(found(["Finder", "Empty Trash"]))
        #expect(hit.alternate && CFEqual(hit.element, alternate), "an alternate goes through its shortcut")
    }

    @Test func aLooselyWrittenPathMeansTheCommandAndItsElement() throws {
        for path in [["finder", "empty trash..."], ["Empty Trash…"], ["Finder", "Empty Trash … (cmd+shift+backspace)"]] {
            let hit = try #require(found(path), "\(path)")
            #expect(!hit.alternate && CFEqual(hit.element, primary), "\(path)")
        }
        let folder = try #require(found(["new folder"]))
        #expect(CFEqual(folder.element, other))
    }
}
