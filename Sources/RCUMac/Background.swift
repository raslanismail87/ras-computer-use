import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RCUCore

/// Process-targeted event delivery without activating the target app, in the style of yabai / cua-driver:
/// SkyLight event records make the target AppKit-active and key while the user's frontmost app stays frontmost.
/// Every symbol is resolved at runtime; when any is missing, `isAvailable` is false and callers use the foreground.
enum Background {
    private typealias PostEventRecordTo = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError
    private typealias EventPostToPid = @convention(c) (pid_t, CGEvent) -> Void
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus

    nonisolated(unsafe) private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    nonisolated(unsafe) private static let appServices = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW)
    private static let postRecord: PostEventRecordTo? = dlsym(skyLight, "SLPSPostEventRecordTo").map { unsafeBitCast($0, to: PostEventRecordTo.self) }
    private static let slPost: EventPostToPid? = dlsym(skyLight, "SLEventPostToPid").map { unsafeBitCast($0, to: EventPostToPid.self) }
    private static let getPSN: GetProcessForPIDFn? = dlsym(appServices, "GetProcessForPID").map { unsafeBitCast($0, to: GetProcessForPIDFn.self) }

    static var isAvailable: Bool { postRecord != nil && slPost != nil && getPSN != nil }

    static func post(_ event: CGEvent, to pid: pid_t) {
        if let slPost { slPost(pid, event) } else { event.postToPid(pid) }
    }

    private static func psn(_ pid: pid_t) -> ProcessSerialNumber? {
        guard let getPSN else { return nil }
        var p = ProcessSerialNumber()
        return getPSN(pid, &p) == noErr ? p : nil
    }

    private static func record(_ type: UInt8, windowId: CGWindowID, byte8a: UInt8? = nil, makeKey: Bool = false) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 0xf8)
        b[0x04] = 0xf8
        b[0x08] = type
        if let byte8a { b[0x8a] = byte8a }
        if makeKey {
            b[0x3a] = 0x10
            for i in 0x20..<0x30 { b[i] = 0xff }
        }
        withUnsafeBytes(of: windowId.littleEndian) { for (i, v) in $0.enumerated() { b[0x3c + i] = v } }
        return b
    }

    private static func send(_ pid: pid_t, _ bytes: [UInt8]) {
        guard let postRecord, var p = psn(pid) else { return }
        var copy = bytes
        _ = postRecord(&p, &copy)
    }

    /// Makes `target` AppKit-active with `targetWindow` key, deactivating `front` at the AppKit level only.
    static func activate(target: pid_t, targetWindow: CGWindowID, front: pid_t?, frontWindow: CGWindowID?) {
        if let front, let frontWindow {
            send(front, record(0x0d, windowId: frontWindow, byte8a: 0x02))
            usleep(40_000)
        }
        send(target, record(0x0d, windowId: targetWindow, byte8a: 0x01))
        send(target, record(0x01, windowId: targetWindow, makeKey: true))
        send(target, record(0x02, windowId: targetWindow, makeKey: true))
    }

    /// Restores the AppKit-active state of the user's frontmost app after background delivery.
    static func restore(target: pid_t, targetWindow: CGWindowID, front: pid_t?, frontWindow: CGWindowID?) {
        send(target, record(0x0d, windowId: targetWindow, byte8a: 0x02))
        if let front, let frontWindow {
            send(front, record(0x0d, windowId: frontWindow, byte8a: 0x01))
            send(front, record(0x01, windowId: frontWindow, makeKey: true))
            send(front, record(0x02, windowId: frontWindow, makeKey: true))
        }
    }

    /// Restores the user's app only if it is still frontmost: a newer choice of theirs is never overridden.
    static func restoreIfUnchanged(target: pid_t, targetWindow: CGWindowID, front: pid_t?, frontWindow: CGWindowID?) {
        let stillFront = front == nil || NSWorkspaceFront.pid() == front
        restore(target: target, targetWindow: targetWindow, front: stillFront ? front : nil, frontWindow: stillFront ? frontWindow : nil)
    }

    /// The window the app reports as focused (what its own keyboard input would reach), not a guess by size.
    static func focusedWindowId(pid: pid_t) -> CGWindowID? {
        let app = AX.app(pid)
        let windows = AX.elements(app, kAXWindowsAttribute)
        let focused = keyboardWindow(app, among: windows).flatMap { AX.windowId($0) }
        // A panel that hides while its app is inactive (the Colors panel) stays focused off screen: input goes to the main
        // window, or the first window that is on screen.
        if let id = focused, window(id)?.onScreen != true {
            let candidates = [AX.element(app, kAXMainWindowAttribute)].compactMap { $0 } + windows
            if let shown = candidates.lazy.compactMap({ AX.windowId($0) }).first(where: { window($0)?.onScreen == true }) { return shown }
        }
        return focused
    }

    /// The window keyboard focus is in: a dialog holding the focused element (Qt reports its main window as focused
    /// while a dialog's control has focus), else the app's focused window (an open panel, which leaves the focused
    /// element in the main window behind it).
    static func keyboardWindow(_ app: AXUIElement, among windows: [AXUIElement]) -> AXUIElement? {
        if let el = AX.element(app, kAXFocusedUIElementAttribute) {
            // Qt gives its controls no window attribute: the first window among the parents is theirs.
            var window = AX.element(el, kAXWindowAttribute)
            var node: AXUIElement? = el
            for _ in 0..<40 where window == nil {
                guard let current = node else { break }
                if windows.contains(where: { CFEqual($0, current) }) { window = current }
                node = AX.element(current, kAXParentAttribute)
            }
            if let w = window, let listed = windows.first(where: { CFEqual($0, w) }),
               ["AXDialog", "AXSystemDialog"].contains(AX.string(listed, kAXSubroleAttribute) ?? "") { return listed }
        }
        return AX.element(app, kAXFocusedWindowAttribute)
    }

    /// The sheet a window shows (a dialog attached to it, which accessibility lists inside the window while the window
    /// server shows it as a window of its own): it takes the window's keyboard input and the clicks on it.
    static func sheet(of window: CGWindowID, pid: pid_t) -> (id: CGWindowID, frame: ScreenRect?)? {
        for w in AX.elements(AX.app(pid), kAXWindowsAttribute) where AX.windowId(w) == window {
            let sheets = AX.elements(w, kAXChildrenAttribute).filter { AX.string($0, kAXRoleAttribute) == "AXSheet" }
            if let sheet = sheets.last, let id = AX.windowId(sheet), id != window { return (id, AX.frame(sheet)) }
        }
        return nil
    }

    struct WindowRecord {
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

    /// Whether the process shows any ordinary window.
    static func hasWindow(pid: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains { ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
    }

    /// The front-most ordinary window under a screen point (normal, floating, modal-panel and utility levels). System
    /// overlays above them (the Dock's full-screen window, the menu bar, status items, pop-up menus) span areas where
    /// they take no clicks, so their bounds say nothing about who receives input there.
    static func topWindow(at p: CGPoint) -> WindowRecord? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard let r = record(w), (0...19).contains(r.layer), r.bounds.contains(p) else { continue }
            if let alpha = w[kCGWindowAlpha as String] as? Double, alpha < 0.05 { continue }
            return r
        }
        return nil
    }

    /// The largest on-screen layer-0 window of a process (diagnostics only: size is not identity).
    static func largestWindowId(pid: pid_t) -> CGWindowID? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return nil }
        var best: (CGWindowID, Double)?
        for w in list where (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: Double] else { continue }
            let area = (b["Width"] ?? 0) * (b["Height"] ?? 0)
            if best == nil || area > best!.1 { best = (id, area) }
        }
        return best?.0
    }
}

enum NSWorkspaceFront {
    static func pid() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
}
