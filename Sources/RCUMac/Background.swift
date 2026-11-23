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
    private typealias GetEventRecord = @convention(c) (CGEvent, UnsafeMutableRawPointer, Int) -> CGError

    nonisolated(unsafe) private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    nonisolated(unsafe) private static let appServices = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW)
    private static let postRecord: PostEventRecordTo? = dlsym(skyLight, "SLPSPostEventRecordTo").map { unsafeBitCast($0, to: PostEventRecordTo.self) }
    private static let slPost: EventPostToPid? = dlsym(skyLight, "SLEventPostToPid").map { unsafeBitCast($0, to: EventPostToPid.self) }
    private static let getPSN: GetProcessForPIDFn? = dlsym(appServices, "GetProcessForPID").map { unsafeBitCast($0, to: GetProcessForPIDFn.self) }

    private static let getRecord: GetEventRecord? = (dlsym(skyLight, "SLEventGetEventRecord") ?? dlsym(appServices, "CGEventGetEventRecord"))
        .map { unsafeBitCast($0, to: GetEventRecord.self) }

    static var isAvailable: Bool { postRecord != nil && slPost != nil && getPSN != nil }

    /// Whether pointer events can be addressed to one window of a process (see `post(_:to:window:)`).
    static var canAddressWindows: Bool { postRecord != nil && getPSN != nil && getRecord != nil }

    static func post(_ event: CGEvent, to pid: pid_t) {
        if let slPost { slPost(pid, event) } else { event.postToPid(pid) }
    }

    private static let recordSize = 0xf8
    private static let originLock = NSLock()
    nonisolated(unsafe) private static var origins: [CGWindowID: (origin: CGPoint, read: UInt64)] = [:]

    /// The window's top-left corner on screen, read at most every 100 ms (a stroke posts an event every few ms).
    private static func origin(of id: CGWindowID) -> CGPoint? {
        let now = DispatchTime.now().uptimeNanoseconds
        if let hit = originLock.withLock({ origins[id] }), now - hit.read < 100_000_000 { return hit.origin }
        guard let o = window(id)?.bounds.origin else {
            originLock.withLock { origins[id] = nil }
            return nil
        }
        originLock.withLock {
            if origins.count > 64 { origins.removeAll() }
            origins[id] = (o, now)
        }
        return o
    }

    /// Delivers a pointer event to one window of a process, wherever that window is on screen and without moving the
    /// cursor. An event posted to a process alone arrives without a window, so the app drops its button presses; the
    /// event's window-server record is therefore addressed to the window, with the point in the window's own
    /// coordinates, and posted as that record. False when the record cannot be built (the caller then falls back).
    @discardableResult
    static func post(_ event: CGEvent, to pid: pid_t, window: CGWindowID) -> Bool {
        guard let getRecord, let postRecord, var p = psn(pid), let origin = origin(of: window) else { return false }
        var b = [UInt8](repeating: 0, count: recordSize + 8)
        guard b.withUnsafeMutableBytes({ getRecord(event, $0.baseAddress!, recordSize) }) == .success,
              Int(b[0x04]) == recordSize, UInt32(b[0x08]) == event.type.rawValue else { return false }
        let at = event.location
        withUnsafeBytes(of: Double(at.x - origin.x)) { for (i, v) in $0.enumerated() { b[0x20 + i] = v } }
        withUnsafeBytes(of: Double(at.y - origin.y)) { for (i, v) in $0.enumerated() { b[0x28 + i] = v } }
        withUnsafeBytes(of: window.littleEndian) { for (i, v) in $0.enumerated() { b[0x3c + i] = v } }
        return postRecord(&p, &b) == .success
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

    /// Tells the app alone that it became active with `window` key; the window server's front app does not change.
    static func makeActive(pid: pid_t, window: CGWindowID) {
        send(pid, record(0x0d, windowId: window, byte8a: 0x01))
        makeKey(pid: pid, window: window)
    }

    static func makeKey(pid: pid_t, window: CGWindowID) {
        send(pid, record(0x01, windowId: window, makeKey: true))
        send(pid, record(0x02, windowId: window, makeKey: true))
    }

    static func makeInactive(pid: pid_t, window: CGWindowID) {
        send(pid, record(0x0d, windowId: window, byte8a: 0x02))
    }

    /// The process's windows that are on screen now.
    static func onScreenWindows(pid: pid_t) -> [WindowRecord] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap(record).filter { $0.pid == pid }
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
        // An app-modal window (a save panel, an alert) takes every key while it is open, whatever the app names as
        // focused: Qt keeps reporting its document window and a control in it while a native panel runs, and keys sent
        // there would be commands to the document.
        if let modal = windows.first(where: { w in
            AX.boolValue(AX.attribute(w, kAXModalAttribute)) == true && AX.windowId(w).flatMap { window($0)?.onScreen } == true
        }) { return modal }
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

}

enum NSWorkspaceFront {
    static func pid() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
}
