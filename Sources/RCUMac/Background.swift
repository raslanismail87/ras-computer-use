import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RCUCore

/// Process-targeted event delivery without activating the target app, in the style of yabai / cua-driver:
/// SkyLight event records make the target AppKit-active and key while the user's frontmost app stays frontmost.
/// Every symbol is resolved at runtime; when any is missing, or the event record fails rcu's layout self-test,
/// `isAvailable` is false and callers use the foreground.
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
    private typealias SetFrontProcessFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    private static let setFront: SetFrontProcessFn? = dlsym(skyLight, "_SLPSSetFrontProcessWithOptions").map { unsafeBitCast($0, to: SetFrontProcessFn.self) }

    /// Asks the window server to make the app the front process, as a click on one of its windows would (on `window`,
    /// when it is given: that window comes forward with it).
    static func setFrontProcess(_ pid: pid_t, window: CGWindowID = 0) {
        guard AttentionGate.allowsActive(.foregroundActivation) else { return }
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

    private static let getRecord: GetEventRecord? = (dlsym(skyLight, "SLEventGetEventRecord") ?? dlsym(appServices, "CGEventGetEventRecord"))
        .map { unsafeBitCast($0, to: GetEventRecord.self) }

    /// `makeActive` and `makeKey` post records of the layout `recordLayout` checks.
    static var isAvailable: Bool { postRecord != nil && slPost != nil && getPSN != nil && recordLayout != false }

    /// Whether pointer events can be addressed to one window of a process (see `post(_:to:window:)`).
    static var canAddressWindows: Bool { postRecord != nil && getPSN != nil && getRecord != nil && recordLayout == true }

    /// Whether the window server's event record has the layout rcu reads and writes (its size and type where rcu
    /// expects them), checked once on a synthetic button press. Nil when no record can be read. When it fails, an
    /// event addressed to a window would go to the process alone, where apps drop button presses: input goes to the
    /// front instead.
    static let recordLayout: Bool? = {
        guard let getRecord else { return nil }
        // Opens the window-server connection a record is read through.
        _ = CGMainDisplayID()
        var fits = false
        if let e = CGEvent(mouseEventSource: CGEventSource(stateID: .privateState), mouseType: .leftMouseDown,
                           mouseCursorPosition: .zero, mouseButton: .left) {
            var b = [UInt8](repeating: 0, count: recordSize + 8)
            fits = b.withUnsafeMutableBytes { getRecord(e, $0.baseAddress!, recordSize) } == .success && recordFits(b, type: .leftMouseDown)
        }
        if !fits {
            Diagnostics.write("rcu: the window server's event record layout is not the one rcu writes; background input is off and input goes to the front\n")
        }
        return fits
    }()

    /// Whether a record read from the window server has rcu's layout for an event of `type`.
    static func recordFits(_ bytes: [UInt8], type: CGEventType) -> Bool {
        bytes.count > 0x08 && Int(bytes[0x04]) == recordSize && UInt32(bytes[0x08]) == type.rawValue
    }

    private static let unaddressedLock = NSLock()
    nonisolated(unsafe) private static var unaddressed = 0

    /// How many pointer events so far could not be addressed to their window and went to the process alone.
    static var unaddressedPosts: Int { unaddressedLock.withLock { unaddressed } }

    static func noteUnaddressed() { unaddressedLock.withLock { unaddressed += 1 } }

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
              recordFits(b, type: event.type) else { return false }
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
    /// element in the main window behind it). An app that names no focused window has the keyboard in the window of
    /// its focused element (Finder names none while a file's name is being edited in a list).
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

    /// The windows an element sits in, innermost first: a sheet it is in (whatever window its controls name: Qt names
    /// the main window for the controls of a dialog it shows as a sheet), then the listed window.
    static func windowsHolding(_ el: AXUIElement, among windows: [AXUIElement]) -> [CGWindowID] {
        var ids: [CGWindowID] = []
        var node: AXUIElement? = el
        for _ in 0..<40 {
            guard let current = node else { break }
            if windows.contains(where: { CFEqual($0, current) }) {
                if let id = AX.windowId(current) { ids.append(id) }
                return ids
            }
            guard let v = AX.read(current, [kAXRoleAttribute, kAXParentAttribute]) else { break }
            if AX.stringValue(v[0]) == "AXSheet", let id = AX.windowId(current) { ids.append(id) }
            node = v[1].flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        }
        if let w = AX.element(el, kAXWindowAttribute), let id = AX.windowId(w), !ids.contains(id) { ids.append(id) }
        return ids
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

    /// The sheet a window shows (a dialog attached to it, which accessibility lists inside the window while the window
    /// server shows it as a window of its own): it takes the window's keyboard input and the clicks on it.
    static func sheet(of window: CGWindowID, pid: pid_t) -> (id: CGWindowID, frame: ScreenRect?)? {
        for w in AX.elements(AX.app(pid), kAXWindowsAttribute) where AX.windowId(w) == window {
            return sheet(ofWindowElement: w, id: window)
        }
        return nil
    }

    /// Reads any attached sheet directly from an already-resolved window `AXUIElement` (saving a `kAXWindowsAttribute` IPC).
    static func sheet(ofWindowElement w: AXUIElement, id window: CGWindowID) -> (id: CGWindowID, frame: ScreenRect?)? {
        let children = AX.elements(w, kAXChildrenAttribute)
        guard !children.isEmpty else { return nil }
        let roles = AX.answers(children, [kAXRoleAttribute], workers: min(4, children.count))
        var found: AXUIElement?
        for (c, ans) in zip(children, roles) {
            if case .values(let v) = ans, AX.stringValue(v[0]) == "AXSheet" { found = c }
        }
        if let sheet = found, let id = AX.windowId(sheet), id != window { return (id, AX.frame(sheet)) }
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

enum FrontApp {
    static func pid() -> pid_t? { Apps.frontmostPid() }
}
