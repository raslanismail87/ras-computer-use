import AppKit
@preconcurrency import ApplicationServices
import Foundation
import RCUCore

extension Apps {
    static func acquire(_ query: String?, events: Pulse) async throws -> AppRef {
        let safety = SafetyGate()
        let app: AppRef
        if let query {
            guard !safety.isDenied(name: query), !query.contains("/") else { throw DesktopError.refused("app name refused") }
            if let running = running(query) {
                app = ref(running)
            } else {
                guard let url = installedURL(query), let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
                      !safety.isDenied(name: id), !AppNames.of(url).contains(where: { safety.isDenied(name: $0) }) else {
                    throw DesktopError.refused("app unavailable or denied")
                }
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = false
                cfg.addsToRecentItems = false
                try OperationContext.checkLive()
                app = ref(try await NSWorkspace.shared.openApplication(at: url, configuration: cfg))
            }
        } else {
            guard let front = frontmost() else { throw DesktopError.appNotFound("no active app") }
            app = front
        }
        guard !safety.isDenied(app) else { throw DesktopError.refused("denied app") }
        guard Permissions.isAccessibilityTrusted(bundleId: app.bundleId) else {
            throw DesktopError.permissionMissing("Accessibility for \(app.name)")
        }
        if !isFrontmost(app.pid) {
            guard query != nil else { throw DesktopError.destinationChanged("front app changed") }
            try OperationContext.checkLive()
            let requested = NSRunningApplication(processIdentifier: app.pid)?.activate() == true
            let front = requested ? try await events.until(ms: 90) { isFrontmost(app.pid) ? true : nil } : nil
            if front == nil {
                try OperationContext.checkLive()
                Windows.setFrontProcess(app.pid)
                guard try await events.until(ms: 950, { isFrontmost(app.pid) ? true : nil }) != nil else {
                    throw DesktopError.appNotReady("cannot bring \(app.name) forward")
                }
            }
        }
        if query == nil { return app }
        let known = Windows.known(app.pid)
        if !known.contains(where: { $0.onScreen }),
           let elsewhere = known.first(where: { Windows.orderedIn($0.id) == true }) {
            let visible = try await events.until(ms: 300) { Windows.window(elsewhere.id)?.onScreen == true ? true : nil }
            if visible == nil {
                try OperationContext.checkLive()
                guard Dock.press(pid: app.pid),
                      try await events.until(ms: 1700, { Windows.window(elsewhere.id)?.onScreen == true ? true : nil }) == true else {
                    throw DesktopError.appNotReady("window is on a different Space")
                }
            }
        }
        return app
    }
}

struct Surface: Equatable, Sendable {
    let pid: pid_t
    let owner: pid_t
    let id: CGWindowID
    let logical: CGWindowID
    let bounds: CGRect
    let content: CGRect
    let dialog: Bool
    let floating: Bool

    var rect: ScreenRect { ScreenRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height) }

    static func stack() throws -> [Windows.WindowRecord] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] else {
            throw DesktopError.destinationChanged("window order unavailable")
        }
        return list.compactMap { row in
            guard (row[kCGWindowAlpha as String] as? Double ?? 1) > 0.05, let item = Windows.record(row),
                  item.layer >= 0, !item.bounds.isEmpty else { return nil }
            return item
        }
    }

    static func presentation(of dialog: Windows.WindowRecord, in visible: [Windows.WindowRecord]) -> Windows.WindowRecord? {
        let matches = visible.filter { candidate in
            let pad = (candidate.bounds.width - dialog.bounds.width) / 2
            return candidate.pid == dialog.pid && candidate.onScreen && candidate.layer == dialog.layer &&
                (0...128).contains(pad) && candidate.bounds.insetBy(dx: pad, dy: pad).equalTo(dialog.bounds)
        }
        return matches.count == 1 ? matches.first : nil
    }

    static func top(_ p: ScreenPoint, in stack: [Windows.WindowRecord]) -> CGWindowID? {
        let spot = CGPoint(x: p.x, y: p.y)
        return stack.first { ($0.layer <= 19 || $0.layer == 101) && $0.bounds.contains(spot) }?.id
    }

    func guardPoints(_ points: [ScreenPoint], stack: [Windows.WindowRecord]) throws {
        for p in points {
            let at = CGPoint(x: p.x, y: p.y)
            var hit = UInt32(0)
            guard content.contains(at), CGGetDisplaysWithPoint(at, 0, nil, &hit) == .success, hit > 0,
                  Self.top(p, in: stack) == id else {
                throw DesktopError.destinationChanged("target covered or off screen")
            }
        }
    }

    func check(_ points: [ScreenPoint] = []) throws {
        let scene = try Scene.read(pid)
        guard scene.surface == self else { throw DesktopError.destinationChanged("window or dialog changed") }
        try guardPoints(points, stack: scene.stack)
    }

    func checkContact(_ points: [ScreenPoint]) throws {
        let ordered = try Self.stack()
        guard let index = ordered.firstIndex(where: { $0.id == id && $0.pid == owner && $0.bounds == bounds }),
              !ordered.prefix(index).contains(where: { $0.pid == pid && $0.layer == 101 }),
              points.allSatisfy({ Self.top($0, in: ordered) == id }) else {
            throw DesktopError.destinationChanged("gesture path covered or moved")
        }
    }

    func checkDuringGesture() throws {
        guard let w = Windows.window(id), w.pid == owner, w.onScreen, w.bounds == bounds else {
            throw DesktopError.destinationChanged("surface moved during gesture")
        }
    }
}

struct Scene: @unchecked Sendable {
    let surface: Surface?
    let root: AXUIElement?
    let windows: [CGWindowID:AXUIElement]
    let stack: [Windows.WindowRecord]

    var windowIDs: Set<CGWindowID> { Set(windows.keys) }

    static func read(_ pid: pid_t) throws -> Scene {
        try OperationContext.checkLive()
        guard Apps.frontmostPid() == pid else { throw DesktopError.destinationChanged("front app changed") }
        let root = AX.app(pid)
        guard let listed = AX.listed(root, kAXWindowsAttribute) else {
            throw DesktopError.appNotReady("window list unavailable")
        }
        let stack = try Surface.stack()
        let visible = stack.filter { $0.pid == pid && $0.bounds.width > 20 && $0.bounds.height > 15 }
        let regular = visible.filter { $0.layer == 0 }
        var windows = [CGWindowID:AXUIElement]()
        for w in listed { if let id = AX.windowId(w) { windows[id] = w } }
        if let menu = visible.first(where: { $0.layer == 101 }) {
            let surface = Surface(pid: pid, owner: pid, id: menu.id, logical: menu.id, bounds: menu.bounds,
                                  content: menu.bounds, dialog: false, floating: true)
            return Scene(surface: surface, root: nil, windows: windows, stack: stack)
        }

        var focused = Windows.keyboardWindow(root, among: listed)
        if focused == nil && listed.count == 1 { focused = listed.first }
        var keyID = focused.flatMap(AX.windowId)
        if keyID == nil, regular.count == 1 { keyID = regular.first?.id }
        guard var logical = keyID else {
            guard regular.isEmpty && listed.isEmpty else { throw DesktopError.appNotReady("no unique key window") }
            return Scene(surface: nil, root: nil, windows: windows, stack: stack)
        }
        var dialog = false
        var sheetBounds: ScreenRect?
        if let window = focused {
            guard let v = AX.read(window, [kAXRoleAttribute, kAXSubroleAttribute, kAXModalAttribute, kAXChildrenAttribute]),
                  let role = AX.stringValue(v[0]) else { throw DesktopError.appNotReady("window not answering") }
            dialog = role == "AXSheet" || ["AXDialog","AXSystemDialog"].contains(AX.stringValue(v[1]) ?? "") || AX.boolValue(v[2]) == true
            let children = (v[3] as? [AXUIElement]) ?? []
            if !children.isEmpty {
                let info = AX.answers(children, [kAXRoleAttribute], workers: min(children.count, 4))
                for (child, row) in zip(children, info) {
                    switch row {
                    case .permissionDenied, .stalled: throw DesktopError.appNotReady("cannot rule out a sheet")
                    case .values(let values) where AX.stringValue(values[0]) == "AXSheet":
                        dialog = true
                        focused = child
                        if let id = AX.windowId(child) { logical = id }
                        sheetBounds = AX.frame(child)
                    default: break
                    }
                }
            }
        }
        var record = stack.first { $0.id == logical }
        var content = record?.bounds
        if record == nil, dialog,
           let all = CGWindowListCopyWindowInfo([.optionAll,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]],
           let hidden = all.lazy.compactMap(Windows.record).first(where: { $0.pid == pid && $0.id == logical }) {
            record = Surface.presentation(of: hidden, in: visible)
            content = hidden.bounds
        }
        guard let record, var content, record.pid == pid || dialog else {
            throw DesktopError.destinationChanged("focused window is not on screen")
        }
        if let sheetBounds {
            content = content.intersection(CGRect(x: sheetBounds.x, y: sheetBounds.y, width: sheetBounds.width, height: sheetBounds.height))
        }
        if record.pid != pid {
            guard let owner = NSRunningApplication(processIdentifier: record.pid), !SafetyGate().isDenied(Apps.ref(owner)) else {
                throw DesktopError.refused("unknown or denied dialog owner")
            }
        }
        let surface = Surface(pid: pid, owner: record.pid, id: record.id, logical: logical, bounds: record.bounds,
                              content: content, dialog: dialog, floating: false)
        return Scene(surface: surface, root: focused, windows: windows, stack: stack)
    }

    func raise(_ id: CGWindowID, pid: pid_t) throws {
        guard let window = windows[id], surface?.dialog != true, surface?.floating != true,
              stack.contains(where: { $0.id == id && $0.pid == pid }) else { throw DesktopError.refused("window blocked or unavailable") }
        try OperationContext.checkLive()
        guard AX.perform(window, kAXRaiseAction) == .success else { throw DesktopError.failed("raise uncertain") }
    }
}

enum Dock {
    /// Presses the Dock's item for the app (found by its bundle, else by its name), as a person clicks it. False when the
    /// Dock shows none.
    static func press(pid: pid_t) -> Bool {
        guard let dockPid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier,
              let app = NSRunningApplication(processIdentifier: pid) else { return false }
        let bundle = app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath()
        var named: AXUIElement?
        for list in AX.elements(AX.app(dockPid), kAXChildrenAttribute) where AX.string(list, kAXRoleAttribute) == "AXList" {
            for item in AX.elements(list, kAXChildrenAttribute) where AX.string(item, kAXSubroleAttribute) == "AXApplicationDockItem" {
                if let bundle, let url = AX.attribute(item, kAXURLAttribute) as? URL,
                   url.standardizedFileURL.resolvingSymlinksInPath() == bundle {
                    guard (try? OperationContext.checkLive()) != nil else { return false }
                    return AX.perform(item, kAXPressAction) == .success
                }
                if named == nil, let title = AX.string(item, kAXTitleAttribute), title == app.localizedName { named = item }
            }
        }
        guard (try? OperationContext.checkLive()) != nil else { return false }
        return named.map { AX.perform($0, kAXPressAction) == .success } ?? false
    }
}
