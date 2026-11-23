import ApplicationServices
import Foundation
import RCUCore

/// Keeps each app's menu index for as long as nothing says its menus changed. Walking a menu bar costs one read per
/// command, so the index is rebuilt only when a menu of the menu bar opened since it was built (the app then worked
/// out that menu's states anew), or when it is older than `maxAge` and the app was used in between. An index kept past
/// a use of the app has its commands marked `stale`: their enabled states and check marks may no longer hold.
final class MenuCache: @unchecked Sendable {
    static let maxAge: TimeInterval = 30

    private struct Entry {
        var index: MenuIndexer.Index
        var activity: AXEventCenter.Activity
        var uses: Int
    }

    private let lock = NSLock()
    private var entries: [pid_t: Entry] = [:]
    private var uses: [pid_t: Int] = [:]
    private let activity: @Sendable (pid_t) -> AXEventCenter.Activity
    private let build: @Sendable (pid_t) -> MenuIndexer.Index

    init(activity: @escaping @Sendable (pid_t) -> AXEventCenter.Activity = { AXEventCenter.shared.activity(pid: $0) },
         build: @escaping @Sendable (pid_t) -> MenuIndexer.Index = { MenuIndexer.build(pid: $0) }) {
        self.activity = activity
        self.build = build
    }

    /// Input was sent to the app. Not every input makes it post a notification (a stroke on a canvas), and any may
    /// change what its menus offer.
    func noteUse(_ pid: pid_t) { lock.withLock { uses[pid, default: 0] += 1 } }

    func index(pid: pid_t, refresh: Bool = false, now: Date = Date()) -> MenuIndexer.Index {
        // Read before building: what the app does while its menus are being read counts as after.
        let seen = activity(pid)
        let used = lock.withLock { uses[pid] ?? 0 }
        if !refresh, let kept = lock.withLock({ entries[pid] }) {
            // An app that cannot be watched may have been used without a trace.
            let usedSince = !seen.observed || seen.events != kept.activity.events || used != kept.uses
            let menusChanged = seen.menuEvents != kept.activity.menuEvents
            if !menusChanged, !(usedSince && now.timeIntervalSince(kept.index.builtAt) >= Self.maxAge) {
                var index = kept.index
                if usedSince { for i in index.commands.indices { index.commands[i].stale = true } }
                return index
            }
        }
        let index = build(pid)
        // Part of the menus is no index to keep: the next request reads them again.
        lock.withLock { entries[pid] = index.complete ? Entry(index: index, activity: seen, uses: used) : nil }
        return index
    }
}

/// Indexes an app's menu bar as command paths (localized titles) with shortcuts, and presses commands by path.
enum MenuIndexer {
    struct Index {
        var commands: [MenuCommand]
        var items: [String: AXUIElement]
        var builtAt: Date
        /// False when the app stopped answering while its menus were read: what is listed is only part of them.
        var complete = true
    }

    /// Reads of menu elements, each bounded by the messaging timeout (an element an app hands out would otherwise wait
    /// the system default of about 6 s). Once one read stalls, nothing more is asked.
    final class Reader {
        private(set) var stalled = false

        func children(_ el: AXUIElement) -> [AXUIElement] {
            guard !stalled else { return [] }
            guard let listed = AX.listed(el, kAXChildrenAttribute) else { stalled = true; return [] }
            return listed
        }

        func values(_ el: AXUIElement, _ names: [String]) -> [CFTypeRef?]? {
            guard !stalled else { return nil }
            switch AX.answer(el, names) {
            case .values(let v): return v
            case .gone: return nil
            case .stalled: stalled = true; return nil
            }
        }

        func string(_ el: AXUIElement, _ name: String) -> String? { values(el, [name]).flatMap { AX.stringValue($0[0]) } }
    }

    static func build(pid: pid_t, maxItems: Int = 2500) -> Index {
        let appEl = AX.app(pid, timeout: 1.0)
        var commands: [MenuCommand] = []
        var items: [String: AXUIElement] = [:]
        let read = Reader()
        guard let v = read.values(appEl, [kAXMenuBarAttribute]), let raw = v[0], CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return Index(commands: [], items: [:], builtAt: Date(), complete: !read.stalled)
        }
        let bar = raw as! AXUIElement
        var first = true
        for top in read.children(bar) {
            guard let title = read.string(top, kAXTitleAttribute), !title.isEmpty, title != "Apple" else { continue }
            for menu in read.children(top) {
                walk(menu, path: [title], commands: &commands, items: &items, maxItems: maxItems, skipping: first ? servicesTitles : [], read: read)
            }
            first = false
        }
        return Index(commands: commands, items: items, builtAt: Date(), complete: !read.stalled)
    }

    private static let itemAttributes = [kAXTitleAttribute, kAXEnabledAttribute, "AXMenuItemCmdChar", "AXMenuItemCmdVirtualKey",
                                         "AXMenuItemCmdModifiers", "AXMenuItemMarkChar", kAXChildrenAttribute, "AXMenuItemPrimaryUIElement"]

    /// The application menu's system Services submenu (other apps' services: noise for planning), by localized title.
    static let servicesTitles: Set<String> = ["services", "dienste", "servicios", "servizi", "serviços", "diensten", "tjänster",
                                              "tjenester", "palvelut", "usługi", "služby", "szolgáltatások", "hizmetler", "службы",
                                              "υπηρεσίες", "الخدمات", "שירותים", "サービス", "服务", "服務", "서비스", "บริการ", "dịch vụ"]

    private static func walk(_ menu: AXUIElement, path: [String], commands: inout [MenuCommand],
                             items: inout [String: AXUIElement], maxItems: Int, skipping: Set<String> = [], read: Reader) {
        for item in read.children(menu) {
            if commands.count >= maxItems || read.stalled { return }
            guard let v = read.values(item, itemAttributes),
                  let title = AX.stringValue(v[0])?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { continue }
            let itemPath = path + [title]
            let children = (v[6] as? [AXUIElement]) ?? []
            if let submenu = children.first(where: { read.string($0, kAXRoleAttribute) == "AXMenu" }) {
                if skipping.contains(title.lowercased()) { continue }
                walk(submenu, path: itemPath, commands: &commands, items: &items, maxItems: maxItems, read: read)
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
                alternate = read.string(p, "AXMenuItemCmdChar")?.lowercased() == AX.stringValue(v[2])?.lowercased()
            }
            commands.append(MenuCommand(path: itemPath, enabled: AX.boolValue(v[1]) ?? true, shortcut: shortcut, checked: !mark.isEmpty,
                                        alternate: alternate))
            items[key(itemPath)] = item
        }
    }

    /// What one read tells of a menu element on the way up to what it belongs to.
    enum Step<Node> {
        case element(role: String, parent: Node?)
        case gone
        /// The app did not answer in time.
        case stalled
    }

    private static let menuRoles: Set<String> = ["AXMenu", "AXMenuItem", "AXMenuBarItem"]

    /// Whether a menu belongs to the menu bar: its parents lead there through menus and their items alone. The menu of
    /// a pop-up button or a context menu hangs under a control or a window, and one that closed again is gone. Nil when
    /// the app did not answer.
    static func leadsToMenuBar<Node>(_ menu: Node, read: (Node) -> Step<Node>) -> Bool? {
        var node = menu
        for _ in 0..<12 {
            switch read(node) {
            case .stalled: return nil
            case .gone: return false
            case .element(let role, let parent):
                if role == "AXMenuBar" { return true }
                guard menuRoles.contains(role), let parent else { return false }
                node = parent
            }
        }
        return false
    }

    static func step(_ el: AXUIElement) -> Step<AXUIElement> {
        switch AX.answer(el, [kAXRoleAttribute, kAXParentAttribute]) {
        case .stalled: return .stalled
        case .gone: return .gone
        case .values(let v):
            guard let role = AX.stringValue(v[0]) else { return .gone }
            let parent = v[1].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
            return .element(role: role, parent: parent)
        }
    }

    /// The item's own titles: a command and its Option alternate differ only in what `normalize` drops ("Empty Trash…",
    /// "Empty Trash"), and each keeps its own element.
    static func key(_ path: [String]) -> String { path.joined(separator: "\u{1F}") }

    static func normalize(_ title: String) -> String {
        var t = title.lowercased().folding(options: [.diacriticInsensitive], locale: nil)
        // Planners copy the shortcut the observation shows after a command ("Rechts drehen (cmd+r)").
        if let r = t.range(of: #"\s*\((cmd|ctrl|shift|option|alt|fn)[^)]*\)\s*$"#, options: .regularExpression) { t.removeSubrange(r) }
        t = t.trimmingCharacters(in: .whitespaces)
        for suffix in ["…", "...", " …", " ..."] where t.hasSuffix(suffix) { t = String(t.dropLast(suffix.count)) }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Finds the menu item for a (possibly loosely written) path: exact, then normalized, then suffix match. A loose
    /// path that names a command and its alternate alike means the command.
    static func find(_ path: [String], in index: Index) -> (MenuCommand, AXUIElement)? {
        if let cmd = index.commands.first(where: { $0.path == path }), let el = index.items[key(cmd.path)] { return (cmd, el) }
        let wanted = path.map(normalize)
        func matches(_ cmd: MenuCommand) -> Bool { cmd.path.map(normalize) == wanted }
        if let cmd = index.commands.first(where: { matches($0) && !$0.alternate }) ?? index.commands.first(where: matches),
           let el = index.items[key(cmd.path)] { return (cmd, el) }
        let candidates = commands(index.commands.filter { cmd in
            let p = cmd.path.map(normalize)
            return p.count >= wanted.count && Array(p.suffix(wanted.count)) == wanted
        })
        if candidates.count == 1, let el = index.items[key(candidates[0].path)] { return (candidates[0], el) }
        if let last = wanted.last {
            let leaf = commands(index.commands.filter { normalize($0.path.last ?? "") == last })
            if leaf.count == 1, let el = index.items[key(leaf[0].path)] { return (leaf[0], el) }
        }
        return nil
    }

    /// The matches without the alternates of commands among them.
    private static func commands(_ matches: [MenuCommand]) -> [MenuCommand] {
        matches.filter { c in
            !c.alternate || !matches.contains { !$0.alternate && $0.path.map(normalize) == c.path.map(normalize) }
        }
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
