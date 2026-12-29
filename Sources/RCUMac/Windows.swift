import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RCUCore

enum Windows {
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    nonisolated(unsafe) private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    nonisolated(unsafe) private static let appServices = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW)
    private static let getPSN: GetProcessForPIDFn? = dlsym(appServices, "GetProcessForPID").map { unsafeBitCast($0, to: GetProcessForPIDFn.self) }
    private typealias SetFrontProcessFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    private static let setFront: SetFrontProcessFn? = dlsym(skyLight, "_SLPSSetFrontProcessWithOptions").map { unsafeBitCast($0, to: SetFrontProcessFn.self) }

    /// Asks the window server to make the app the front process, as a click on one of its windows would (on `window`,
    /// when it is given: that window comes forward with it).
    static func setFrontProcess(_ pid: pid_t, window: CGWindowID = 0) {
        guard let setFront, var p = psn(pid) else { return }
        // kCPSUserGenerated: the request counts as the person's, which cooperative activation does not decline.
        _ = setFront(&p, window, 0x200)
    }

    private typealias GetFrontProcessFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>) -> CGError
    private typealias GetProcessPIDFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafeMutablePointer<pid_t>) -> OSStatus
    private static let getFront: GetFrontProcessFn? = dlsym(skyLight, "_SLPSGetFrontProcess").map { unsafeBitCast($0, to: GetFrontProcessFn.self) }
    private static let getPID: GetProcessPIDFn? = dlsym(appServices, "GetProcessPID").map { unsafeBitCast($0, to: GetProcessPIDFn.self) }

    /// The window server's front process, the one that gets the keys. An app told it is active in the background, or
    /// marked frontmost through accessibility alone, is not it. Nil when it cannot be read.
    static func frontProcessPid() -> pid_t? {
        guard let getFront, let getPID else { return nil }
        var p = ProcessSerialNumber()
        var pid: pid_t = 0
        guard getFront(&p) == .success, getPID(&p, &pid) == noErr, pid > 0 else { return nil }
        return pid
    }
    private static func psn(_ pid: pid_t) -> ProcessSerialNumber? {
        guard let getPSN else { return nil }
        var p = ProcessSerialNumber()
        return getPSN(pid, &p) == noErr ? p : nil
    }
    static func onScreenWindows(pid: pid_t) -> [WindowRecord] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap(record).filter { $0.pid == pid }
    }

    static func keyboardWindow(_ app: AXUIElement, among windows: [AXUIElement]) -> AXUIElement? {
        let head = AX.read(app, [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute])
        let focusedEl = head?[0].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let focusedWin = head?[1].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        return keyboardWindow(among: windows, focusedElement: focusedEl, focusedWindow: focusedWin)
    }

    /// Variant that reuses already-batched `focusedElement` and `focusedWindow` from the app header.
    static func keyboardWindow(among windows: [AXUIElement], focusedElement: AXUIElement?, focusedWindow: AXUIElement?) -> AXUIElement? {
        // An app-modal window (a save panel, an alert) takes every key while it is open, whatever the app names as
        // focused: Qt keeps reporting its document window and a control in it while a native panel runs, and keys sent
        // there would be commands to the document.
        if let modal = modalWindow(windows) { return modal }
        if let el = focusedElement {
            let listed = elementWindow(el, among: windows)
            if let listed, ["AXDialog", "AXSystemDialog"].contains(AX.string(listed, kAXSubroleAttribute) ?? "") { return listed }
            return focusedWindow ?? listed
        }
        return focusedWindow
    }

    /// The listed window an element sits in. Qt gives its controls no window attribute: the first window among the
    /// parents is theirs.
    static func elementWindow(_ el: AXUIElement, among windows: [AXUIElement]) -> AXUIElement? {
        var window = AX.element(el, kAXWindowAttribute)
        var node: AXUIElement? = el
        for _ in 0..<40 where window == nil {
            guard let current = node else { break }
            if windows.contains(where: { CFEqual($0, current) }) { window = current }
            node = AX.element(current, kAXParentAttribute)
        }
        return window.flatMap { w in windows.first { CFEqual($0, w) } }
    }

    /// The app-modal window on screen (a save panel, an alert), which takes every key while it is open.
    /// Reads `kAXModalAttribute` with explicit messaging timeout (batched across windows when several exist).
    static func modalWindow(_ windows: [AXUIElement]) -> AXUIElement? {
        guard !windows.isEmpty else { return nil }
        let answers = AX.answers(windows, [kAXModalAttribute], workers: min(4, windows.count))
        for (w, ans) in zip(windows, answers) {
            guard case .values(let v) = ans, AX.boolValue(v[0]) == true,
                  AX.windowId(w).flatMap({ window($0)?.onScreen }) == true else { continue }
            return w
        }
        return nil
    }
    struct WindowRecord: Sendable {
        var id: CGWindowID
        var pid: pid_t
        var layer: Int
        var bounds: CGRect
        var onScreen: Bool
    }

    static func record(_ w: [String: Any]) -> WindowRecord? {
        guard let id = w[kCGWindowNumber as String] as? CGWindowID, let pid = w[kCGWindowOwnerPID as String] as? pid_t,
              let b = w[kCGWindowBounds as String] as? [String: Double] else { return nil }
        return WindowRecord(id: id, pid: pid, layer: w[kCGWindowLayer as String] as? Int ?? 0,
                            bounds: CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0),
                            onScreen: (w[kCGWindowIsOnscreen as String] as? Bool) ?? false)
    }

    static func window(_ id: CGWindowID) -> WindowRecord? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]] else { return nil }
        return list.lazy.compactMap(record).first { $0.id == id }
    }
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias IsOrderedIn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Bool>) -> Int32
    private static let mainConnection: MainConnection? = dlsym(skyLight, "SLSMainConnectionID").map { unsafeBitCast($0, to: MainConnection.self) }
    private static let isOrderedIn: IsOrderedIn? = dlsym(skyLight, "SLSWindowIsOrderedIn").map { unsafeBitCast($0, to: IsOrderedIn.self) }
    /// Whether the window is ordered into a Space's window list; nil when SkyLight does not answer.
    static func orderedIn(_ id: CGWindowID) -> Bool? {
        guard let mainConnection, let isOrderedIn else { return nil }
        var ordered = false
        guard isOrderedIn(mainConnection(), id, &ordered) == 0 else { return nil }
        return ordered
    }

    static func known(_ pid: pid_t) -> [WindowRecord] {
        let list = CGWindowListCopyWindowInfo([.optionAll,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] ?? []
        return list.compactMap(record).filter { $0.pid == pid && $0.layer == 0 && $0.bounds.width > 40 && $0.bounds.height > 40 }
    }
}
