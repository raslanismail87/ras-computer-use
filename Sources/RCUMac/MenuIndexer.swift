import ApplicationServices
import Foundation
import RCUCore

/// Indexes an app's menu bar as command paths (localized titles) with shortcuts, and presses commands by path.
enum MenuIndexer {
    struct Index {
        var commands: [MenuCommand]
        var items: [String: AXUIElement]
        var builtAt: Date
    }

    static func build(pid: pid_t, maxItems: Int = 2500) -> Index {
        let appEl = AX.app(pid, timeout: 1.0)
        var commands: [MenuCommand] = []
        var items: [String: AXUIElement] = [:]
        guard let bar = AX.element(appEl, kAXMenuBarAttribute) else { return Index(commands: [], items: [:], builtAt: Date()) }
        var first = true
        for top in AX.elements(bar, kAXChildrenAttribute) {
            guard let title = AX.string(top, kAXTitleAttribute), !title.isEmpty, title != "Apple" else { continue }
            for menu in AX.elements(top, kAXChildrenAttribute) {
                walk(menu, path: [title], commands: &commands, items: &items, maxItems: maxItems, skipping: first ? servicesTitles : [])
            }
            first = false
        }
        return Index(commands: commands, items: items, builtAt: Date())
    }

    private static let itemAttributes = [kAXTitleAttribute, kAXEnabledAttribute, "AXMenuItemCmdChar", "AXMenuItemCmdVirtualKey",
                                         "AXMenuItemCmdModifiers", "AXMenuItemMarkChar", kAXChildrenAttribute, "AXMenuItemPrimaryUIElement"]

    /// The application menu's system Services submenu (other apps' services: noise for planning), by localized title.
    static let servicesTitles: Set<String> = ["services", "dienste", "servicios", "servizi", "serviços", "diensten", "tjänster",
                                              "tjenester", "palvelut", "usługi", "služby", "szolgáltatások", "hizmetler", "службы",
                                              "υπηρεσίες", "الخدمات", "שירותים", "サービス", "服务", "服務", "서비스", "บริการ", "dịch vụ"]

    private static func walk(_ menu: AXUIElement, path: [String], commands: inout [MenuCommand],
                             items: inout [String: AXUIElement], maxItems: Int, skipping: Set<String> = []) {
        for item in AX.elements(menu, kAXChildrenAttribute) {
            if commands.count >= maxItems { return }
            let v = AX.batch(item, itemAttributes)
            guard let title = AX.stringValue(v[0])?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { continue }
            let itemPath = path + [title]
            let children = (v[6] as? [AXUIElement]) ?? []
            if let submenu = children.first(where: { AX.string($0, kAXRoleAttribute) == "AXMenu" }) {
                if skipping.contains(title.lowercased()) { continue }
                walk(submenu, path: itemPath, commands: &commands, items: &items, maxItems: maxItems)
                continue
            }
            let shortcut = shortcutString(char: AX.stringValue(v[2]), virtualKey: (v[3] as? NSNumber)?.intValue,
                                          modifiers: (v[4] as? NSNumber)?.intValue ?? 0)
            let mark = AX.stringValue(v[5]) ?? ""
            // An alternate's primary element is the item it replaces while a modifier is held; a primary points to itself.
            // Real alternates share the key character of their primary (menus being tracked can report others).
            var alternate = false
            if v.count > 7, let primary = v[7], CFGetTypeID(primary) == AXUIElementGetTypeID(), !CFEqual(primary, item) {
                let p = primary as! AXUIElement
                alternate = AX.string(p, "AXMenuItemCmdChar")?.lowercased() == AX.stringValue(v[2])?.lowercased()
            }
            commands.append(MenuCommand(path: itemPath, enabled: AX.boolValue(v[1]) ?? true, shortcut: shortcut, checked: !mark.isEmpty,
                                        alternate: alternate))
            items[key(itemPath)] = item
        }
    }

    static func key(_ path: [String]) -> String { path.map(normalize).joined(separator: "\u{1F}") }

    static func normalize(_ title: String) -> String {
        var t = title.lowercased().folding(options: [.diacriticInsensitive], locale: nil)
        // Planners copy the shortcut the observation shows after a command ("Rechts drehen (cmd+r)").
        if let r = t.range(of: #"\s*\((cmd|ctrl|shift|option|alt|fn)[^)]*\)\s*$"#, options: .regularExpression) { t.removeSubrange(r) }
        t = t.trimmingCharacters(in: .whitespaces)
        for suffix in ["…", "...", " …", " ..."] where t.hasSuffix(suffix) { t = String(t.dropLast(suffix.count)) }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Finds the menu item for a (possibly loosely written) path: exact, then normalized, then suffix match.
    static func find(_ path: [String], in index: Index) -> (MenuCommand, AXUIElement)? {
        let wanted = path.map(normalize)
        func matches(_ cmd: MenuCommand) -> Bool { cmd.path.map(normalize) == wanted }
        if let cmd = index.commands.first(where: matches), let el = index.items[key(cmd.path)] { return (cmd, el) }
        let candidates = index.commands.filter { cmd in
            let p = cmd.path.map(normalize)
            return p.count >= wanted.count && Array(p.suffix(wanted.count)) == wanted
        }
        if candidates.count == 1, let el = index.items[key(candidates[0].path)] { return (candidates[0], el) }
        if let last = wanted.last {
            let leaf = index.commands.filter { normalize($0.path.last ?? "") == last }
            if leaf.count == 1, let el = index.items[key(leaf[0].path)] { return (leaf[0], el) }
        }
        return nil
    }

    private static let specialKeys: [Int: String] = [
        36: "return", 48: "tab", 49: "space", 51: "backspace", 53: "escape", 117: "forward_delete", 115: "home",
        119: "end", 116: "pageup", 121: "pagedown", 123: "left", 124: "right", 125: "down", 126: "up",
        122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7", 100: "f8", 101: "f9", 109: "f10",
        103: "f11", 111: "f12", 114: "help",
    ]

    static func shortcutString(char: String?, virtualKey: Int?, modifiers: Int) -> String? {
        var keyName: String?
        if let c = char, !c.isEmpty, let scalar = c.unicodeScalars.first, scalar.value >= 0x20, scalar.value < 0xF700 {
            keyName = c.lowercased()
        } else if let vk = virtualKey, let name = specialKeys[vk] {
            keyName = name
        }
        guard let keyName else { return nil }
        var parts: [String] = []
        if modifiers & 8 == 0 { parts.append("cmd") }
        if modifiers & 1 != 0 { parts.append("shift") }
        if modifiers & 2 != 0 { parts.append("option") }
        if modifiers & 4 != 0 { parts.append("ctrl") }
        parts.append(keyName)
        return parts.joined(separator: "+")
    }
}
