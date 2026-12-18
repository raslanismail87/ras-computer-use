import AppKit
@preconcurrency import ApplicationServices
import Foundation
import RCUCore

extension MacDesktop {
    public func locatePopupItem(windowId: UInt32, text: String) async -> ScreenPoint? {
        guard (try? ensureScreenRecording()) != nil else { return nil }
        guard let native = try? await Capture.windowCGImage(windowId: windowId, maxSide: 800) else { return nil }
        let boxes = (try? OCR.recognize(cgImage: native.cgImage, frame: native.frame, accurate: true, splitTokens: false)) ?? []
        let want = Resolver.fold(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !want.isEmpty else { return nil }
        if let exact = boxes.first(where: { Resolver.fold($0.text).trimmingCharacters(in: .whitespacesAndNewlines) == want }) {
            return exact.frame.center
        }
        if let pref = boxes.first(where: { Resolver.fold($0.text).trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(want) }) {
            return pref.frame.center
        }
        if let contains = boxes.first(where: { Resolver.fold($0.text).trimmingCharacters(in: .whitespacesAndNewlines).contains(want) }) {
            return contains.frame.center
        }
        return nil
    }

    /// AppKit finishes at the end of an event what the event began: only then is a change taken into the document (its
    /// undo group closed, the document marked as edited, its first edit checked). An accessibility action runs outside
    /// any event, so what it changed waits for the app's next event, however much later that comes, and in a run that
    /// is the command which follows: a Save then starts while the edit before it is still being taken in, waits on the
    /// main thread for the document, and the document waits for the main thread (TextEdit hung for good in 17 of 56
    /// runs of "new document, type, Cmd+S"). An event that changes nothing lets the app finish at once, as it does
    /// after a keystroke. It goes to the app alone, and a call that was cancelled meanwhile sends none.
    static func menuSnapshot(_ menu: AXUIElement?) -> [(String, String)]? {
        guard let menu else { return nil }
        let kids = AX.elements(menu, kAXChildrenAttribute)
        guard !kids.isEmpty else { return nil }
        let vals = AX.answers(kids, [kAXTitleAttribute, "AXMenuItemMarkChar"], workers: min(4, kids.count))
        var out: [(String, String)] = []
        out.reserveCapacity(vals.count)
        for ans in vals {
            guard case .values(let v) = ans else { return nil }
            out.append((AX.stringValue(v[0]) ?? "", AX.stringValue(v[1]) ?? ""))
        }
        return out
    }

    static func needsPopupClick(openers: [() -> AXError], isOpen: () throws -> Bool) throws -> Bool {
        for open in openers {
            guard try !isOpen() else { return false }
            try OperationContext.checkLive()
            let result = open()
            if !surelyNotPerformed(result) { return false }
        }
        return try !isOpen()
    }

    /// Selects an option matching `value` from an `AXPopUpButton` or non-editable `AXComboBox` (handling standard
    /// `AXMenu`→`AXMenuItem` popups, embedded `AXList`/`AXTable` rows, and Qt sibling popup `dialog` windows).
    func choosePopupItem(_ value: String, in el: AXUIElement, app: AppRef, preference: DeliveryPreference,
                                 window: UInt32?, start: DispatchTime) async throws -> ActionOutcome {
        func done(_ mode: DeliveryMode, honored: Bool? = nil, note: String? = nil) -> ActionOutcome {
            ActionOutcome(mode: mode, honored: honored, durationMs: Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6, note: note)
        }
        try live()
        try await holdFocus(for: el, app: app, preference: preference, window: window)
        var deliveryMode: DeliveryMode = .accessibility
        func tryPointerClick(_ point: ScreenPoint, window targetWin: UInt32?) async throws {
            do {
                let outcome = try await pointer(.click(point, button: .left, count: 1, modifiers: []),
                                                app: app, preference: preference, window: targetWin, start: start)
                deliveryMode = outcome.mode
            } catch let err as DesktopError {
                switch err {
                case .cancelled, .userBusy, .destinationChanged: throw err
                default: break
                }
            }
        }
        func tryEscapeKey() async throws {
            do {
                let outcome = try await keyboardBatch(app: app, preference: preference, window: window, start: start, text: false, { poster, target, _ in
                    try poster.key(KeyCombo(key: "escape"), target: target)
                })
                deliveryMode = outcome.mode
            } catch let err as DesktopError {
                switch err {
                case .cancelled, .userBusy, .destinationChanged: throw err
                default: break
                }
            }
        }
        func currentLabel() -> String {
            let rawVal = AX.string(el, kAXValueAttribute)
            let cur = (rawVal?.isEmpty == false ? rawVal : nil) ?? AX.string(el, kAXTitleAttribute) ?? ""
            return Resolver.fold(cur).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let appEl = AX.app(app.pid)
        let existingWindowIds = Set(AX.elements(appEl, kAXWindowsAttribute).compactMap { AX.windowId($0) })
        let comboFrame = AX.frame(el)
        let actions = AX.actions(el)
        func isOpen() throws -> Bool {
            guard let children = AX.listed(el, kAXChildrenAttribute), let windows = AX.listed(appEl, kAXWindowsAttribute) else {
                throw DesktopError.failed("cannot verify whether the popup is open")
            }
            if windows.contains(where: { AX.windowId($0).map { !existingWindowIds.contains($0) } == true }) { return true }
            for answer in AX.answers(children + windows, [kAXRoleAttribute], workers: 4) {
                guard case .values(let values) = answer, let role = AX.stringValue(values[0]) else {
                    throw DesktopError.failed("cannot verify the popup role")
                }
                if role == "AXMenu" || role == "AXPopover" { return true }
            }
            return false
        }
        var openers: [() -> AXError] = []
        if actions.contains(kAXPressAction as String) { openers.append { AX.perform(el, kAXPressAction) } }
        if actions.contains(kAXShowMenuAction as String) { openers.append { AX.perform(el, kAXShowMenuAction) } }
        if let button = AX.elements(el, kAXChildrenAttribute).first(where: { AX.string($0, kAXRoleAttribute) == "AXButton" }) {
            openers.append { AX.perform(button, kAXPressAction) }
        }
        let wasOpen = try isOpen()
        if !wasOpen, try Self.needsPopupClick(openers: openers, isOpen: isOpen) {
            guard let f = comboFrame else { return done(deliveryMode, honored: false, note: "the pop-up did not open") }
            try await tryPointerClick(f.center, window: window)
        }

        let want = Resolver.fold(value).trimmingCharacters(in: .whitespacesAndNewlines)
        let itemRoles: Set<String> = ["AXMenuItem", "AXStaticText", "AXRow", "AXCell"]
        func itemLabel(_ e: AXUIElement) -> String {
            let t = AX.string(e, kAXTitleAttribute)
            let raw = (t?.isEmpty == false ? t : nil) ?? AX.string(e, kAXValueAttribute) ?? ""
            return raw.trimmingCharacters(in: .whitespaces)
        }
        func collectPopupItems(from root: AXUIElement, maxDepth: Int = 5) -> [AXUIElement] {
            var out: [AXUIElement] = []
            func walk(_ node: AXUIElement, depth: Int) {
                guard depth <= maxDepth else { return }
                for child in AX.elements(node, kAXChildrenAttribute) {
                    let role = AX.string(child, kAXRoleAttribute) ?? ""
                    let kids = AX.elements(child, kAXChildrenAttribute)
                    if itemRoles.contains(role) || kids.isEmpty {
                        if !itemLabel(child).isEmpty { out.append(child) }
                    }
                    if !kids.isEmpty && depth < maxDepth {
                        walk(child, depth: depth + 1)
                    }
                }
            }
            walk(root, depth: 1)
            return out
        }
        func findPopupWindows() -> [AXUIElement] {
            AX.elements(appEl, kAXWindowsAttribute).filter { win in
                let wid = AX.windowId(win)
                if let wid, !existingWindowIds.contains(wid) { return true }
                if let wid, let mainWin = window, wid == mainWin { return false }
                guard let f = AX.frame(win), f.width > 0, f.height > 0, f.width <= 600, f.height <= 700 else { return false }
                let role = AX.string(win, kAXRoleAttribute) ?? ""
                let subrole = AX.string(win, kAXSubroleAttribute) ?? ""
                return subrole == "AXDialog" || subrole == "AXUnknown" || role == "AXPopover"
            }
        }
        func matchItem(in items: [AXUIElement]) -> AXUIElement? {
            if let exact = items.first(where: { Resolver.fold(itemLabel($0)) == want }) {
                return exact
            }
            if let pref = items.first(where: { Resolver.fold(itemLabel($0)).hasPrefix(want) }) {
                return pref
            }
            // A file pattern selects the most specific format item instead of an aggregate format list.
            if want.hasPrefix("*.") {
                func title(_ e: AXUIElement) -> String { itemLabel(e).lowercased() }
                return items.filter { title($0).contains(want) }.min { title($0).components(separatedBy: "*.").count < title($1).components(separatedBy: "*.").count }
            }
            return nil
        }

        var item: AXUIElement?
        var fromPopupWindow: AXUIElement?
        var openedPopupWindow = false
        for _ in 0..<20 where item == nil {
            let directItems = collectPopupItems(from: el)
            let popWins = findPopupWindows()
            if !popWins.isEmpty { openedPopupWindow = true }
            if let hit = matchItem(in: directItems) {
                item = hit
                fromPopupWindow = popWins.first
            } else {
                for popWin in popWins {
                    let winItems = collectPopupItems(from: popWin)
                    if let hit = matchItem(in: winItems) {
                        item = hit
                        fromPopupWindow = popWin
                        break
                    }
                }
            }
            if item == nil { await Self.waitForTreePopulation(pid: app.pid, withinMs: 25) }
            // A cancelled operation leaves the pop-up open: closing it would be another action.
            if let reason = OperationContext.current?.signal.revocationReason {
                throw DesktopError.cancelled("\(reason); the pop-up menu was left open")
            }
        }
        guard let item else {
            try live()
            if !wasOpen, openedPopupWindow {
                AX.perform(el, kAXCancelAction)
                for popWin in findPopupWindows() { AX.perform(popWin, kAXCancelAction) }
                try await tryEscapeKey()
            }
            return done(deliveryMode, honored: false, note: "no item \(value) in the pop-up")
        }
        let rawLabel = itemLabel(item)
        let chosen = Resolver.fold(rawLabel)
        let popupWinId = fromPopupWindow.flatMap { AX.windowId($0) }
        func isMatched(_ folded: String) -> Bool {
            guard !folded.isEmpty else { return false }
            return folded == chosen || folded.hasPrefix(want) || (want.hasPrefix("*.") && folded.contains(want))
        }
        func waitPopupClosed(id: UInt32, withinMs: Double) async -> Bool {
            let limit = DispatchTime.now().uptimeNanoseconds + UInt64(withinMs * 1_000_000)
            while DispatchTime.now().uptimeNanoseconds < limit {
                if Task.isCancelled || OperationContext.current?.signal.isRevoked == true { return false }
                if WindowServer.windowExists(id: id) == false { return true }
                if isMatched(currentLabel()) { return true }
                await Self.waitForTreePopulation(pid: app.pid, withinMs: 15)
            }
            return WindowServer.windowExists(id: id) == false
        }
        var clickedItem = false
        let liveItemFrame: ScreenRect? = {
            guard let f = AX.frame(item), !f.isEmpty else { return nil }
            if let popWin = fromPopupWindow, let popFrame = AX.frame(popWin), !popFrame.isEmpty {
                return popFrame.contains(f.center) ? f : nil
            }
            return f
        }()
        if fromPopupWindow != nil, let popId = popupWinId {
            // Qt/custom sibling popup dialogs: prefer exact Vision OCR row hit or live in-bounds frame before AXPress,
            // because AXPress on Qt AXStaticText often succeeds without closing the popup or shifts selection.
            if let f = liveItemFrame {
                try await tryPointerClick(f.center, window: popId)
                clickedItem = true
            } else if let ocrPt = await locatePopupItem(windowId: popId, text: rawLabel.isEmpty ? value : rawLabel) {
                try await tryPointerClick(ocrPt, window: popId)
                clickedItem = true
            }
        }
        if !clickedItem {
            try live()
            let press = AX.perform(item, kAXPressAction)
            if Self.surelyNotPerformed(press) {
                if AX.isSettable(item, kAXSelectedAttribute) {
                    clickedItem = !Self.surelyNotPerformed(AX.set(item, kAXSelectedAttribute, kCFBooleanTrue))
                } else if let f = liveItemFrame ?? AX.frame(item), !f.isEmpty {
                    try await tryPointerClick(f.center, window: popupWinId ?? window)
                    clickedItem = true
                }
            } else {
                clickedItem = true
            }
        }
        // Final fallback when a sibling popup dialog is still open and neither live item frames nor Vision OCR matched:
        // estimate the item's row center inside the inset popup dialog frame using visible sibling order.
        if !clickedItem, let popWin = fromPopupWindow, let popFrame = AX.frame(popWin), !popFrame.isEmpty {
            let stillOpen: Bool
            if let popId = popupWinId {
                stillOpen = !(await waitPopupClosed(id: popId, withinMs: 50))
            } else {
                stillOpen = false
            }
            if stillOpen {
                let winItems = collectPopupItems(from: popWin)
                let allSiblings = !winItems.isEmpty ? winItems : collectPopupItems(from: el)
                let visibleSiblings = allSiblings.filter { AX.frame($0).map { !$0.isEmpty } ?? true }
                let siblings = visibleSiblings.contains(where: { Resolver.fold(itemLabel($0)) == chosen }) ? visibleSiblings : allSiblings
                if !siblings.isEmpty, let idx = siblings.firstIndex(where: { Resolver.fold(itemLabel($0)) == chosen }) {
                    let insetY = min(6.0, popFrame.height * 0.06)
                    let usableH = max(1.0, popFrame.height - 2.0 * insetY)
                    let rowY = popFrame.minY + insetY + usableH * (Double(idx) + 0.5) / Double(siblings.count)
                    try await tryPointerClick(ScreenPoint(x: popFrame.center.x, y: rowY), window: popupWinId ?? window)
                }
            }
        }
        // The pop-up shows the item once the app handled the press (Qt updates it a little later).
        var folded = ""
        let readbackDeadline = DispatchTime.now().uptimeNanoseconds + 600_000_000
        while true {
            folded = currentLabel()
            if isMatched(folded) { break }
            if Task.isCancelled || OperationContext.current?.signal.isRevoked == true { break }
            if DispatchTime.now().uptimeNanoseconds >= readbackDeadline { break }
            await Self.waitForTreePopulation(pid: app.pid, withinMs: 30)
        }
        return done(deliveryMode, honored: isMatched(folded))
    }

    /// Presses a menu command by opening its menus through accessibility, which makes AppKit revalidate the items'
    /// enabled states (they are otherwise only refreshed on menu tracking or key equivalents). Returns false, with the
    /// menus closed again, when the command is still disabled.
    static func pressThroughOpenMenu(_ path: [String], pid: pid_t) async throws -> Bool {
        try await pressThroughOpenMenu(path, driver: AXMenuDriver(pid: pid))
    }

    /// Opens the menus of `path` one by one and presses its last item if it is enabled. On failure the opened menus are
    /// closed again (an open menu would turn the next Return into a menu choice), except after cancellation: then no
    /// item is pressed and no menu closed (that would be new input), and the error reports the menus left open.
    static func pressThroughOpenMenu<D: MenuDriver>(_ path: [String], driver: D) async throws -> Bool {
        guard var container = driver.menuBar() else { throw DesktopError.failed("the app has no menu bar") }
        var openedMenus: [D.Item] = []
        func closeMenus() async {
            if OperationContext.current?.signal.isRevoked == true { return }
            await Self.close(openedMenus, driver: driver)
        }
        func live() throws {
            if let reason = OperationContext.current?.signal.revocationReason {
                throw DesktopError.cancelled(openedMenus.isEmpty ? reason : "\(reason); \(openedMenus.count) open menu(s) were left open")
            }
        }
        for (i, title) in path.enumerated() {
            try live()
            let wanted = MenuIndexer.normalize(title)
            guard let item = driver.children(container).first(where: { MenuIndexer.normalize(driver.title($0) ?? "") == wanted }) else {
                await closeMenus()
                throw DesktopError.failed("menu item not found: \(title)")
            }
            if i == path.count - 1 {
                guard driver.isEnabled(item) else {
                    await closeMenus()
                    return false
                }
                try live()
                driver.press(item)
                return true
            }
            try live()
            driver.press(item)
            var menu: D.Item?
            for _ in 0..<40 {
                menu = driver.openedMenu(of: item)
                if menu != nil { break }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            guard let menu else {
                await closeMenus()
                throw DesktopError.failed("menu \(title) did not open")
            }
            openedMenus.append(menu)
            container = menu
        }
        return false
    }

}

protocol MenuDriver {
    associatedtype Item
    func menuBar() -> Item?
    func children(_ container: Item) -> [Item]
    func title(_ item: Item) -> String?
    func isEnabled(_ item: Item) -> Bool
    func press(_ item: Item)
    /// The item's submenu once it is open and laid out.
    func openedMenu(of item: Item) -> Item?
    /// Asks an open menu to close (the accessibility cancel).
    func cancel(_ menu: Item)
    /// Whether a menu that was opened is still open and laid out.
    func isOpen(_ menu: Item) -> Bool
    /// Presses Escape once for the app; false when the key cannot reach it (it is not frontmost).
    func escape() -> Bool
}

extension MacDesktop {
    /// Closes opened menus, innermost last in `menus`: the accessibility cancel first, then, once the menus had a moment
    /// (bounded) to close, Escape while some stay open. One Escape may end the whole menu tracking session, so each press
    /// is followed by the same bounded look at what is still open: an Escape after the menus closed would reach the key
    /// window instead and dismiss a sheet or discard an edit there.
    static func close<D: MenuDriver>(_ menus: [D.Item], driver: D) async {
        guard !menus.isEmpty else { return }
        for m in menus.reversed() { driver.cancel(m) }
        var open = await stillOpen(menus, driver: driver)
        while !open.isEmpty {
            if OperationContext.current?.signal.isRevoked == true { return }
            if AttentionGate.active?.policy == .strictBackground { return }
            guard driver.escape() else { return }
            let left = await stillOpen(open, driver: driver)
            // An Escape that closed nothing gives no reason to expect the next one to.
            guard left.count < open.count else { return }
            open = left
        }
    }

    /// The menus that still report open after a bounded wait for them to close.
    private static func stillOpen<D: MenuDriver>(_ menus: [D.Item], driver: D) async -> [D.Item] {
        var open = menus.filter(driver.isOpen)
        for _ in 0..<40 where !open.isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
            open = open.filter(driver.isOpen)
        }
        return open
    }
}

struct AXMenuDriver: MenuDriver {
    let pid: pid_t
    func menuBar() -> AXUIElement? { AX.element(AX.app(pid, timeout: 1.0), kAXMenuBarAttribute) }
    func children(_ container: AXUIElement) -> [AXUIElement] { AX.elements(container, kAXChildrenAttribute) }
    func title(_ item: AXUIElement) -> String? { AX.string(item, kAXTitleAttribute) }
    func isEnabled(_ item: AXUIElement) -> Bool { AX.boolValue(AX.attribute(item, kAXEnabledAttribute)) ?? false }
    func press(_ item: AXUIElement) { AX.perform(item, kAXPressAction) }
    func openedMenu(of item: AXUIElement) -> AXUIElement? {
        guard let m = AX.elements(item, kAXChildrenAttribute).first(where: { AX.string($0, kAXRoleAttribute) == "AXMenu" }),
              !AX.elements(m, kAXChildrenAttribute).isEmpty, AX.frame(m).map({ $0.width > 0 }) ?? false else { return nil }
        return m
    }
    func cancel(_ menu: AXUIElement) { AX.perform(menu, kAXCancelAction) }
    func isOpen(_ menu: AXUIElement) -> Bool {
        !AX.elements(menu, kAXChildrenAttribute).isEmpty && (AX.frame(menu).map { $0.width > 0 } ?? false)
    }
    func escape() -> Bool {
        EventPoster.shared.postGuardedHIDEscape(pid: pid)
    }
}
