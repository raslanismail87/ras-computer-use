@preconcurrency import ApplicationServices
import Foundation
import RCUCore

/// Indexes an app's menu bar as command paths (localized titles) with shortcuts, and presses commands by path.
enum MenuIndexer {
    static let workers = 4

    struct Index: @unchecked Sendable {
        var commands: [MenuCommand]
        var items: [String: AXUIElement]
        var builtAt: Date
        /// False when the app stopped answering while its menus were read: what is listed is only part of them.
        var complete = true
    }

    /// Reads of menu elements, each bounded by the messaging timeout (an element an app hands out would otherwise wait
    /// the system default of about 6 s). Once one read stalls, nothing more is asked.
    final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private var _stalled = false
        var stalled: Bool { lock.withLock { _stalled } }
        func markStalled() { lock.withLock { _stalled = true } }

        func children(_ el: AXUIElement) -> [AXUIElement] {
            guard !stalled else { return [] }
            guard let listed = AX.listed(el, kAXChildrenAttribute) else { markStalled(); return [] }
            return listed
        }

        func values(_ el: AXUIElement, _ names: [String]) -> [CFTypeRef?]? {
            guard !stalled else { return nil }
            switch AX.answer(el, names) {
            case .values(let v): return v
            case .gone: return nil
            case .stalled, .permissionDenied: markStalled(); return nil
            }
        }

        func batch(_ els: [AXUIElement], _ names: [String]) -> [[CFTypeRef?]?] {
            guard !stalled, !els.isEmpty else { return Array(repeating: nil, count: els.count) }
            let answers = AX.answers(els, names, workers: min(MenuIndexer.workers, els.count))
            return answers.map { ans in
                switch ans {
                case .values(let v): return v
                case .gone: return nil
                case .stalled, .permissionDenied: markStalled(); return nil
                }
            }
        }

        func string(_ el: AXUIElement, _ name: String) -> String? { values(el, [name]).flatMap { AX.stringValue($0[0]) } }
    }

    static func build(pid: pid_t, maxItems: Int = 2500) -> Index {
        buildMenus(pid: pid, onlyTopTitles: nil, maxItems: maxItems)
    }

    /// Reads only the app's top-level menu bar titles (`AXMenuBar` -> `AXMenuBarItem` titles) in 1 batched IPC (~0.6 ms).
    static func topLevelTitles(pid: pid_t) -> [String] {
        let appEl = AX.app(pid, timeout: 1.0)
        let read = Reader()
        guard let v = read.values(appEl, [kAXMenuBarAttribute]), let raw = v[0], CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return []
        }
        let bar = raw as! AXUIElement
        let tops = read.children(bar)
        guard !tops.isEmpty, !read.stalled else { return [] }
        let vals = read.batch(tops, [kAXTitleAttribute])
        var out: [String] = []
        var seen = Set<String>()
        for tv in vals {
            guard let tv, let title = AX.stringValue(tv[0])?.trimmingCharacters(in: .whitespaces),
                  !title.isEmpty, title != "Apple" else { continue }
            if seen.insert(title).inserted { out.append(title) }
        }
        return out
    }
    static func buildMenus(pid: pid_t, onlyTopTitles: Set<String>?, maxItems: Int) -> Index {
        let appEl = AX.app(pid, timeout: 1.0)
        var commands: [MenuCommand] = []
        var items: [String: AXUIElement] = [:]
        let read = Reader()
        guard let v = read.values(appEl, [kAXMenuBarAttribute]), let raw = v[0], CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return Index(commands: [], items: [:], builtAt: Date(), complete: !read.stalled)
        }
        let bar = raw as! AXUIElement
        let tops = read.children(bar)
        guard !tops.isEmpty, !read.stalled else {
            return Index(commands: [], items: [:], builtAt: Date(), complete: !read.stalled)
        }
        // Batch top-level menu bar items (title + children) in parallel.
        let topVals = read.batch(tops, [kAXTitleAttribute, kAXChildrenAttribute])
        var rootMenus: [(menu: AXUIElement, path: [String], skipping: Set<String>)] = []
        var first = true
        for tv in topVals {
            guard let tv, let title = AX.stringValue(tv[0]), !title.isEmpty, title != "Apple" else { continue }
            let isAppMenu = first
            first = false
            if let filter = onlyTopTitles, !filter.contains(normalize(title)) { continue }
            let children = (tv[1] as? [AXUIElement]) ?? []
            for menu in children {
                rootMenus.append((menu, [title], isAppMenu ? servicesTitles : []))
            }
        }
        walkLevelWise(rootMenus, commands: &commands, items: &items, maxItems: maxItems, read: read)
        return Index(commands: commands, items: items, builtAt: Date(), complete: !read.stalled)
    }

    private static let itemAttributes = [kAXTitleAttribute, kAXEnabledAttribute, "AXMenuItemCmdChar", "AXMenuItemCmdVirtualKey",
                                         "AXMenuItemCmdModifiers", "AXMenuItemMarkChar", kAXChildrenAttribute, "AXMenuItemPrimaryUIElement"]

    /// The application menu's system Services submenu (other apps' services: noise for planning), by localized title.
    static let servicesTitles: Set<String> = ["services", "dienste", "servicios", "servizi", "serviços", "diensten", "tjänster",
                                              "tjenester", "palvelut", "usługi", "služby", "szolgáltatások", "hizmetler", "службы",
                                              "υπηρεσίες", "الخدمات", "שירותים", "サービス", "服务", "服務", "서비스", "บริการ", "dịch vụ"]

    /// Walks menu levels in parallel batches (`AX.answers` with `workers: 4`), resolving sibling Option-alternates
    /// with 0 extra IPCs via an in-pass `cmdCharByElement` lookup map.
    private static func walkLevelWise(_ initial: [(menu: AXUIElement, path: [String], skipping: Set<String>)],
                                      commands: inout [MenuCommand], items: inout [String: AXUIElement],
                                      maxItems: Int, read: Reader) {
        var level = initial
        var depth = 0
        while !level.isEmpty && commands.count < maxItems && !read.stalled && depth < 10 {
            depth += 1
            // 1. Batch children of all menus at this level.
            let menuChildrenBatch = read.batch(level.map(\.menu), [kAXChildrenAttribute])
            var flatItems: [(menuIdx: Int, el: AXUIElement)] = []
            for (mi, vals) in menuChildrenBatch.enumerated() {
                guard let vals, let children = vals[0] as? [AXUIElement] else { continue }
                for el in children { flatItems.append((mi, el)) }
            }
            if flatItems.isEmpty || read.stalled { break }

            // 2. Batch all item attributes across the entire level in parallel.
            let itemVals = read.batch(flatItems.map(\.el), itemAttributes)
            if read.stalled { break }

            // 3. Build sibling cmdChar map (0 extra IPCs for Option-alternate checks) and collect child role candidates.
            var cmdCharByElement: [AXUIElement: String] = [:]
            cmdCharByElement.reserveCapacity(flatItems.count)
            var submenuCandidates: [(itemIdx: Int, child: AXUIElement)] = []
            for (idx, vals) in itemVals.enumerated() {
                guard let vals else { continue }
                if let c = AX.stringValue(vals[2]), !c.isEmpty { cmdCharByElement[flatItems[idx].el] = c }
                if let children = vals[6] as? [AXUIElement], !children.isEmpty {
                    for ch in children { submenuCandidates.append((idx, ch)) }
                }
            }

            // 4. Batch role checks for submenu candidate children in parallel.
            var submenuByItem: [Int: AXUIElement] = [:]
            if !submenuCandidates.isEmpty {
                let roleVals = read.batch(submenuCandidates.map(\.child), [kAXRoleAttribute])
                for (k, rvals) in roleVals.enumerated() {
                    guard let rvals, AX.stringValue(rvals[0]) == "AXMenu" else { continue }
                    let itemIdx = submenuCandidates[k].itemIdx
                    if submenuByItem[itemIdx] == nil { submenuByItem[itemIdx] = submenuCandidates[k].child }
                }
            }

            // 5. Emit commands and enqueue next submenu level in deterministic reading order.
            var nextLevel: [(menu: AXUIElement, path: [String], skipping: Set<String>)] = []
            for (idx, entry) in flatItems.enumerated() {
                if commands.count >= maxItems || read.stalled { break }
                guard let v = itemVals[idx],
                      let title = AX.stringValue(v[0])?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { continue }
                let parentInfo = level[entry.menuIdx]
                let itemPath = parentInfo.path + [title]
                if let submenu = submenuByItem[idx] {
                    if parentInfo.skipping.contains(title.lowercased()) { continue }
                    nextLevel.append((submenu, itemPath, []))
                    continue
                }
                let cmdChar = AX.stringValue(v[2])
                let shortcut = shortcutString(char: cmdChar, virtualKey: (v[3] as? NSNumber)?.intValue,
                                              modifiers: (v[4] as? NSNumber)?.intValue ?? 0)
                let mark = AX.stringValue(v[5]) ?? ""
                var alternate = false
                if v.count > 7, let primary = v[7], CFGetTypeID(primary) == AXUIElementGetTypeID(), !CFEqual(primary, entry.el) {
                    let p = primary as! AXUIElement
                    let primaryChar = cmdCharByElement[p] ?? read.string(p, "AXMenuItemCmdChar")
                    alternate = primaryChar?.lowercased() == cmdChar?.lowercased()
                }
                commands.append(MenuCommand(path: itemPath, enabled: AX.boolValue(v[1]) ?? true, shortcut: shortcut,
                                            checked: !mark.isEmpty, alternate: alternate))
                items[key(itemPath)] = entry.el
            }
            level = nextLevel
        }
    }
    static func key(_ path: [String]) -> String { path.joined(separator: "\u{1F}") }

    static func normalize(_ title: String) -> String {
        var t = title.lowercased().folding(options: [.diacriticInsensitive], locale: nil)
        // Planners copy the shortcut the observation shows after a command ("Rechts drehen (cmd+r)").
        if let r = t.range(of: #"\s*\((cmd|ctrl|shift|option|alt|fn)[^)]*\)\s*$"#, options: .regularExpression) { t.removeSubrange(r) }
        t = t.trimmingCharacters(in: .whitespaces)
        for suffix in ["…", "...", " …", " ..."] where t.hasSuffix(suffix) { t = String(t.dropLast(suffix.count)) }
        return t.trimmingCharacters(in: .whitespaces)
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
