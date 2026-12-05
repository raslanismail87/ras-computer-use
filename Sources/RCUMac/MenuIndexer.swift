@preconcurrency import ApplicationServices
import Foundation
import RCUCore

/// Keeps each app's menu index for as long as nothing says its menus changed. Walking a menu bar costs one read per
/// command, so the index is rebuilt only when a menu of the menu bar opened since it was built (the app then worked
/// out that menu's states anew — rebuilding only the opened top-level menu when known), or when it is older than
/// `maxAge` and the app was used in between. An index kept past a use of the app has its commands marked `stale`:
/// their enabled states and check marks may no longer hold.
final class MenuCache: @unchecked Sendable {
    static let maxAge: TimeInterval = 30

    private struct Entry {
        var index: MenuIndexer.Index
        var activity: AXEventCenter.Activity
        var uses: Int
    }

    private let lock = NSLock()
    private var entries: [pid_t: Entry] = [:]
    private var topTitles: [pid_t: (titles: [String], menuEvents: Int)] = [:]
    private var uses: [pid_t: Int] = [:]
    private let activity: @Sendable (pid_t) -> AXEventCenter.Activity
    private let build: @Sendable (pid_t) -> MenuIndexer.Index
    private let dirtyMenus: (@Sendable (pid_t) -> AXEventCenter.MenuDirty)?
    private let rebuildSubset: (@Sendable (pid_t, Set<String>, MenuIndexer.Index) -> MenuIndexer.Index?)?

    init() {
        self.activity = { AXEventCenter.shared.activity(pid: $0) }
        self.build = { MenuIndexer.build(pid: $0) }
        self.dirtyMenus = { AXEventCenter.shared.takeDirtyMenus(pid: $0) }
        self.rebuildSubset = { MenuIndexer.rebuildTopLevel(pid: $0, titles: $1, mergingInto: $2) }
        AXEventCenter.shared.onProcessExit { [weak self] pid in self?.evict(pid) }
    }

    init(activity: @escaping @Sendable (pid_t) -> AXEventCenter.Activity,
         build: @escaping @Sendable (pid_t) -> MenuIndexer.Index = { MenuIndexer.build(pid: $0) }) {
        self.activity = activity
        self.build = build
        self.dirtyMenus = nil
        self.rebuildSubset = nil
    }

    func evict(_ pid: pid_t) {
        lock.withLock {
            entries.removeValue(forKey: pid)
            topTitles.removeValue(forKey: pid)
            uses.removeValue(forKey: pid)
        }
    }

    /// Returns the cached full menu index only when it is already warm and still valid (0 IPCs).
    func cached(pid: pid_t, now: Date = Date()) -> MenuIndexer.Index? {
        let seen = activity(pid)
        let used = lock.withLock { uses[pid] ?? 0 }
        guard let kept = lock.withLock({ entries[pid] }) else { return nil }
        let usedSince = !seen.observed || seen.events != kept.activity.events || used != kept.uses
        let menusChanged = seen.menuEvents != kept.activity.menuEvents
        let agedOut = usedSince && now.timeIntervalSince(kept.index.builtAt) >= Self.maxAge
        guard !menusChanged, !agedOut else { return nil }
        var index = kept.index
        if usedSince { for i in index.commands.indices { index.commands[i].stale = true } }
        return index
    }

    /// Returns ordered unique top-level menu bar titles in ~0.6 ms without walking submenus.
    func topLevelTitles(pid: pid_t) -> [String] {
        let seen = activity(pid)
        if let kept = lock.withLock({ entries[pid] }), seen.menuEvents == kept.activity.menuEvents {
            var order: [String] = []
            var seenSet = Set<String>()
            for cmd in kept.index.commands {
                if let top = cmd.path.first, seenSet.insert(top).inserted { order.append(top) }
            }
            if !order.isEmpty { return order }
        }
        if let cached = lock.withLock({ topTitles[pid] }), seen.observed, seen.menuEvents == cached.menuEvents {
            return cached.titles
        }
        let titles = MenuIndexer.topLevelTitles(pid: pid)
        if !titles.isEmpty {
            lock.withLock { topTitles[pid] = (titles, seen.menuEvents) }
        }
        return titles
    }

    /// Input was sent to the app. Not every input makes it post a notification (a stroke on a canvas), and any may
    /// change what its menus offer.
    func noteUse(_ pid: pid_t) { lock.withLock { uses[pid, default: 0] += 1 } }

    func index(pid: pid_t, refresh: Bool = false, now: Date = Date()) -> MenuIndexer.Index {
        // Read before building: what the app does while its menus are being read counts as after.
        let seen = activity(pid)
        let dirty = dirtyMenus?(pid) ?? .all
        let used = lock.withLock { uses[pid] ?? 0 }
        if !refresh, let kept = lock.withLock({ entries[pid] }) {
            // An app that cannot be watched may have been used without a trace.
            let usedSince = !seen.observed || seen.events != kept.activity.events || used != kept.uses
            let menusChanged = seen.menuEvents != kept.activity.menuEvents
            let agedOut = usedSince && now.timeIntervalSince(kept.index.builtAt) >= Self.maxAge
            if !menusChanged, !agedOut {
                var index = kept.index
                if usedSince { for i in index.commands.indices { index.commands[i].stale = true } }
                return index
            }
            // Partitioned invalidation: if only specific top-level menu(s) opened and the rest haven't aged out,
            // re-walk only those top-level menus (~10% IPC cost) instead of rebuilding the entire menu bar.
            if menusChanged, !agedOut, case .menus(let titles) = dirty, !titles.isEmpty,
               let rebuildSubset {
                var base = kept.index
                if usedSince { for i in base.commands.indices { base.commands[i].stale = true } }
                if let merged = rebuildSubset(pid, titles, base) {
                    lock.withLock { entries[pid] = merged.complete ? Entry(index: merged, activity: seen, uses: used) : nil }
                    return merged
                }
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
            case .stalled: markStalled(); return nil
            }
        }

        func batch(_ els: [AXUIElement], _ names: [String]) -> [[CFTypeRef?]?] {
            guard !stalled, !els.isEmpty else { return Array(repeating: nil, count: els.count) }
            let answers = AX.answers(els, names, workers: min(MenuIndexer.workers, els.count))
            return answers.map { ans in
                switch ans {
                case .values(let v): return v
                case .gone: return nil
                case .stalled: markStalled(); return nil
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

    /// Outcome of a lazy single-branch menu walk (`resolveDetailed`).
    enum ResolveResult: @unchecked Sendable {
        /// Exact/normalized match found without walking the whole menu bar.
        case found(MenuCommand, AXUIElement)
        /// Top-level menu (and intermediate submenus) were read cleanly without stalling, and the leaf item does not
        /// exist in that branch — callers can skip a full menu-bar rebuild.
        case branchCheckedNotFound
        /// Single-branch walk could not decide (1-segment suffix path, unmatched top-level menu, or AX stall);
        /// callers should fall back to `MenuCache`.
        case inconclusive
    }

    /// Lazy single-branch menu resolution for a full menu path (e.g. `["Format", "Font", "Bold"]`).
    /// Walks ONLY the matching branch at each level (~1–2 ms, 8–15 IPCs) instead of indexing 200–550 menu items.
    /// Returns `nil` for 1-segment suffix paths or when no top-level menu matches so callers fall back to `MenuCache`.
    static func resolve(path: [String], pid: pid_t) -> (MenuCommand, AXUIElement)? {
        if case .found(let cmd, let el) = resolveDetailed(path: path, pid: pid) { return (cmd, el) }
        return nil
    }

    /// Detailed single-branch menu resolution distinguishing a confirmed branch miss (`.branchCheckedNotFound`,
    /// avoiding full menu-bar rebuild thrash on toggle fallbacks) from `.inconclusive` (suffix path or AX stall).
    static func resolveDetailed(path: [String], pid: pid_t) -> ResolveResult {
        guard path.count >= 2 else { return .inconclusive }
        let read = Reader()
        guard let bar = readTopBar(pid: pid, read: read) else { return .inconclusive }
        var menuCache: [AXUIElement: CachedMenuLevel] = [:]
        return resolveBranch(path: path, topBar: bar, menuCache: &menuCache, read: read)
    }

    /// Resolves the first matching path from `paths` sharing a single top-level menu bar read and per-menu cache
    /// (e.g. `menu "View › Hide X" | "View › Show X"` walks `"View"` once in ~1.5 ms with zero full rebuilds).
    static func resolveFirst(paths: [[String]], pid: pid_t) -> (MenuCommand, AXUIElement)? {
        let eligible = paths.filter { $0.count >= 2 }
        guard !eligible.isEmpty else { return nil }
        let read = Reader()
        guard let bar = readTopBar(pid: pid, read: read) else { return nil }
        var menuCache: [AXUIElement: CachedMenuLevel] = [:]
        for path in eligible {
            if read.stalled { return nil }
            if case .found(let cmd, let el) = resolveBranch(path: path, topBar: bar, menuCache: &menuCache, read: read) {
                return (cmd, el)
            }
        }
        return nil
    }

    /// Resolves the first matching path from `paths` against an existing `Index`.
    static func resolveFirst(paths: [[String]], in index: Index) -> (MenuCommand, AXUIElement)? {
        for path in paths {
            if let hit = find(path, in: index) { return hit }
        }
        return nil
    }

    private struct TopBarEntry {
        let title: String
        let normalized: String
        let menus: [AXUIElement]
    }

    private struct CachedMenuLevel {
        let items: [AXUIElement]
        let itemVals: [[CFTypeRef?]?]
        let cmdCharByElement: [AXUIElement: String]
    }

    private static func readTopBar(pid: pid_t, read: Reader) -> [TopBarEntry]? {
        let appEl = AX.app(pid, timeout: 1.0)
        guard let v = read.values(appEl, [kAXMenuBarAttribute]), let raw = v[0], CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return nil
        }
        let bar = raw as! AXUIElement
        let tops = read.children(bar)
        guard !tops.isEmpty, !read.stalled else { return nil }
        let topVals = read.batch(tops, [kAXTitleAttribute, kAXChildrenAttribute])
        guard !read.stalled else { return nil }
        var entries: [TopBarEntry] = []
        entries.reserveCapacity(topVals.count)
        for tv in topVals {
            guard let tv, let title = AX.stringValue(tv[0])?.trimmingCharacters(in: .whitespaces),
                  !title.isEmpty, title != "Apple" else { continue }
            let menus = (tv[1] as? [AXUIElement]) ?? []
            if !menus.isEmpty {
                entries.append(TopBarEntry(title: title, normalized: normalize(title), menus: menus))
            }
        }
        return entries.isEmpty ? nil : entries
    }

    private static func resolveBranch(path: [String], topBar: [TopBarEntry],
                                      menuCache: inout [AXUIElement: CachedMenuLevel],
                                      read: Reader) -> ResolveResult {
        guard path.count >= 2 else { return .inconclusive }
        let wantedTopExact = path[0].trimmingCharacters(in: .whitespaces)
        let wantedTopNorm = normalize(path[0])
        let matchedTop = topBar.first(where: { $0.title == wantedTopExact })
            ?? topBar.first(where: { $0.normalized == wantedTopNorm })
        guard let matchedTop else { return .inconclusive }

        var resolvedPath = [matchedTop.title]
        var currentMenus = matchedTop.menus
        let remaining = Array(path.dropFirst())
        for (stepIdx, rawSegment) in remaining.enumerated() {
            if read.stalled { return .inconclusive }
            let isLast = stepIdx == remaining.count - 1
            let segExact = rawSegment.trimmingCharacters(in: .whitespaces)
            let segNorm = normalize(rawSegment)

            var items: [AXUIElement] = []
            var itemVals: [[CFTypeRef?]?] = []
            var cmdCharByElement: [AXUIElement: String] = [:]

            let uncached = currentMenus.filter { menuCache[$0] == nil }
            if !uncached.isEmpty {
                let menuChildrenBatch = read.batch(uncached, [kAXChildrenAttribute])
                if read.stalled { return .inconclusive }
                for (menu, vals) in zip(uncached, menuChildrenBatch) {
                    let children = (vals?[0] as? [AXUIElement]) ?? []
                    if children.isEmpty {
                        menuCache[menu] = CachedMenuLevel(items: [], itemVals: [], cmdCharByElement: [:])
                        continue
                    }
                    let childVals = read.batch(children, itemAttributes)
                    if read.stalled { return .inconclusive }
                    var cmdMap: [AXUIElement: String] = [:]
                    cmdMap.reserveCapacity(children.count)
                    for (idx, v) in childVals.enumerated() {
                        if let v, let c = AX.stringValue(v[2]), !c.isEmpty { cmdMap[children[idx]] = c }
                    }
                    menuCache[menu] = CachedMenuLevel(items: children, itemVals: childVals, cmdCharByElement: cmdMap)
                }
            }

            for menu in currentMenus {
                guard let cached = menuCache[menu] else { continue }
                items.append(contentsOf: cached.items)
                itemVals.append(contentsOf: cached.itemVals)
                for (k, v) in cached.cmdCharByElement { cmdCharByElement[k] = v }
            }
            guard !items.isEmpty else { return .branchCheckedNotFound }

            var matchedIndices: [Int] = []
            for (idx, vals) in itemVals.enumerated() {
                guard let vals else { continue }
                guard let title = AX.stringValue(vals[0])?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { continue }
                if title == segExact || normalize(title) == segNorm {
                    matchedIndices.append(idx)
                }
            }
            guard !matchedIndices.isEmpty else { return .branchCheckedNotFound }

            // Check submenu roles only for the matched item(s) at this level.
            var submenuCandidates: [(matchIdx: Int, child: AXUIElement)] = []
            for idx in matchedIndices {
                if let vals = itemVals[idx], let children = vals[6] as? [AXUIElement], !children.isEmpty {
                    for ch in children { submenuCandidates.append((idx, ch)) }
                }
            }
            var submenuByMatch: [Int: AXUIElement] = [:]
            if !submenuCandidates.isEmpty {
                let roleVals = read.batch(submenuCandidates.map(\.child), [kAXRoleAttribute])
                if read.stalled { return .inconclusive }
                for (k, rvals) in roleVals.enumerated() {
                    guard let rvals, AX.stringValue(rvals[0]) == "AXMenu" else { continue }
                    let mIdx = submenuCandidates[k].matchIdx
                    if submenuByMatch[mIdx] == nil { submenuByMatch[mIdx] = submenuCandidates[k].child }
                }
            }

            if !isLast {
                let chosen = matchedIndices.first { idx in
                    submenuByMatch[idx] != nil && AX.stringValue(itemVals[idx]?[0])?.trimmingCharacters(in: .whitespaces) == segExact
                } ?? matchedIndices.first { submenuByMatch[$0] != nil }
                guard let chosen, let submenu = submenuByMatch[chosen],
                      let title = AX.stringValue(itemVals[chosen]?[0])?.trimmingCharacters(in: .whitespaces) else {
                    return .branchCheckedNotFound
                }
                resolvedPath.append(title)
                currentMenus = [submenu]
                continue
            }

            // Leaf segment: build candidate commands (skipping submenus) and apply exact -> non-alternate precedence.
            var leafCandidates: [(exact: Bool, cmd: MenuCommand, el: AXUIElement)] = []
            for idx in matchedIndices {
                guard submenuByMatch[idx] == nil, let vals = itemVals[idx],
                      let title = AX.stringValue(vals[0])?.trimmingCharacters(in: .whitespaces) else { continue }
                let cmdChar = AX.stringValue(vals[2])
                let shortcut = shortcutString(char: cmdChar, virtualKey: (vals[3] as? NSNumber)?.intValue,
                                              modifiers: (vals[4] as? NSNumber)?.intValue ?? 0)
                let mark = AX.stringValue(vals[5]) ?? ""
                var alternate = false
                if vals.count > 7, let primary = vals[7], CFGetTypeID(primary) == AXUIElementGetTypeID(), !CFEqual(primary, items[idx]) {
                    let p = primary as! AXUIElement
                    let primaryChar = cmdCharByElement[p] ?? read.string(p, "AXMenuItemCmdChar")
                    alternate = primaryChar?.lowercased() == cmdChar?.lowercased()
                }
                let cmd = MenuCommand(path: resolvedPath + [title], enabled: AX.boolValue(vals[1]) ?? true,
                                      shortcut: shortcut, checked: !mark.isEmpty, alternate: alternate)
                leafCandidates.append((title == segExact, cmd, items[idx]))
            }
            if let hit = leafCandidates.first(where: { $0.exact })
                ?? leafCandidates.first(where: { !$0.cmd.alternate })
                ?? leafCandidates.first {
                return .found(hit.cmd, hit.el)
            }
            return .branchCheckedNotFound
        }
        return .branchCheckedNotFound
    }

    /// Rebuilds only the specified top-level menus and splices them into `existing` in place.
    /// Returns nil if any requested top-level menu could not be found (caller falls back to full rebuild).
    static func rebuildTopLevel(pid: pid_t, titles: Set<String>, mergingInto existing: Index, maxItems: Int = 2500) -> Index? {
        let normalizedTargets = Set(titles.map { normalize($0) })
        guard !normalizedTargets.isEmpty else { return nil }
        let partial = buildMenus(pid: pid, onlyTopTitles: normalizedTargets, maxItems: maxItems)
        guard partial.complete, !partial.commands.isEmpty else { return nil }
        let rebuiltTops = Set(partial.commands.compactMap { $0.path.first.map(normalize) })
        var commands = existing.commands.filter { cmd in
            guard let top = cmd.path.first else { return true }
            return !rebuiltTops.contains(normalize(top))
        }
        var items: [String: AXUIElement] = [:]
        items.reserveCapacity(commands.count + partial.commands.count)
        for cmd in commands {
            let k = key(cmd.path)
            if let el = existing.items[k] { items[k] = el }
        }
        commands.append(contentsOf: partial.commands)
        for (k, el) in partial.items { items[k] = el }
        return Index(commands: commands, items: items, builtAt: Date(), complete: true)
    }

    private static func buildMenus(pid: pid_t, onlyTopTitles: Set<String>?, maxItems: Int) -> Index {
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

    /// What one read tells of a menu element on the way up to what it belongs to.
    enum Step<Node> {
        case element(role: String, parent: Node?)
        case gone
        /// The app did not answer in time.
        case stalled
    }

    /// Whether an opened menu belongs to the menu bar, and if so the title of its top-level `AXMenuBarItem`.
    enum MenuOrigin: Equatable, Sendable {
        case menuBar(topTitle: String?)
        case other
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

    /// Walks up from an opened `AXMenu` element to identify whether it belongs to the app's menu bar and which
    /// top-level menu (`AXMenuBarItem`) owns it, enabling partitioned invalidation.
    static func menuBarOrigin(_ menu: AXUIElement) -> MenuOrigin {
        var node = menu
        var topTitle: String?
        for _ in 0..<12 {
            switch AX.answer(node, [kAXRoleAttribute, kAXParentAttribute, kAXTitleAttribute]) {
            case .stalled: return .stalled
            case .gone: return .other
            case .values(let v):
                guard let role = AX.stringValue(v[0]) else { return .other }
                if role == "AXMenuBar" { return .menuBar(topTitle: topTitle) }
                if role == "AXMenuBarItem", let t = AX.stringValue(v[2]), !t.isEmpty { topTitle = t }
                guard menuRoles.contains(role),
                      let rawParent = v[1], CFGetTypeID(rawParent) == AXUIElementGetTypeID() else { return .other }
                node = (rawParent as! AXUIElement)
            }
        }
        return .other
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
