import CoreGraphics
import Foundation
import RCUCore

/// An app's windows as the window server lists them. Accessibility lists only the windows on the Space the person is
/// on, so this is the list that still holds a window whose Space they left. It also tells a window that is shown apart
/// from one its app closed but kept (Qt keeps closed dialogs) or hid (a tool panel while its app is inactive).
enum WindowServer {
    enum Placement: Equatable, Sendable {
        case onScreen
        /// Shown on a Space other than the current one.
        case otherSpace
        /// Not shown anywhere: closed but kept, hidden, or minimized.
        case notShown
    }

    struct Window: Equatable, Sendable {
        var id: CGWindowID
        var title: String
        var layer: Int
        var bounds: CGRect
        var placement: Placement
    }

    private typealias MainConnection = @convention(c) () -> Int32
    private typealias IsOrderedIn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Bool>) -> Int32
    nonisolated(unsafe) private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    private static let mainConnection: MainConnection? = dlsym(skyLight, "SLSMainConnectionID").map { unsafeBitCast($0, to: MainConnection.self) }
    private static let isOrderedIn: IsOrderedIn? = dlsym(skyLight, "SLSWindowIsOrderedIn").map { unsafeBitCast($0, to: IsOrderedIn.self) }

    /// The process's windows from the normal level up to the modal-panel level (documents, dialogs, floating panels),
    /// front to back. Without SkyLight a window that is not on screen counts as not shown.
    static func windows(pid: pid_t) -> [Window] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info -> Window? in
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid, let r = Background.record(info), (0...19).contains(r.layer),
                  r.bounds.width >= 40, r.bounds.height >= 40 else { return nil }
            let placement: Placement = r.onScreen ? .onScreen : (orderedIn(r.id) == true ? .otherSpace : .notShown)
            return Window(id: r.id, title: info[kCGWindowName as String] as? String ?? "", layer: r.layer, bounds: r.bounds, placement: placement)
        }
    }

    /// Fast (~0.2 ms) WindowServer check whether `id` is currently listed and on screen (zero AX IPC).
    static func windowExists(id: CGWindowID) -> Bool {
        guard id != 0 else { return false }
        return Background.window(id)?.onScreen == true
    }

    /// Fast (~0.2 ms) WindowServer read of a single window's title (`kCGWindowName`), zero AX IPC.
    static func windowTitle(id: CGWindowID) -> String? {
        guard id != 0,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let info = list.first(where: { ($0[kCGWindowNumber as String] as? CGWindowID) == id }) else { return nil }
        return info[kCGWindowName as String] as? String
    }

    /// Whether the window is ordered into a Space's window list; nil when SkyLight does not answer.
    static func orderedIn(_ id: CGWindowID) -> Bool? {
        guard let mainConnection, let isOrderedIn else { return nil }
        var ordered = false
        guard isOrderedIn(mainConnection(), id, &ordered) == 0 else { return nil }
        return ordered
    }

    /// The windows a snapshot lists when accessibility lists none although the app shows some: on another Space (where
    /// accessibility does not reach), or on screen without an accessibility window list. They carry no elements.
    /// Windows accessibility does list are marked where they are not plainly shown (see `mark`).
    /// `ref` names a window by its id where refs are kept from one snapshot to the next.
    static func unlisted(_ shown: [Window], firstRef: Int, ref: ((CGWindowID) -> String)? = nil) -> [WindowInfo] {
        shown.filter { $0.placement == .onScreen || ($0.placement == .otherSpace && $0.layer == 0) }.enumerated().map { i, w in
            var info = WindowInfo(ref: ref?(w.id) ?? "w\(firstRef + i)", title: w.title, role: "AXWindow",
                                  frame: ScreenRect(x: w.bounds.minX, y: w.bounds.minY, width: w.bounds.width, height: w.bounds.height),
                                  windowId: w.id)
            info.walked = false
            info.placement = w.placement == .otherSpace ? .otherSpace : .unlisted
            return info
        }
    }

    /// Marks the windows of an accessibility snapshot that are not plainly on screen: hidden (ordered out) or on another
    /// Space. A window the window server does not know stays unmarked.
    static func mark(_ windows: inout [WindowInfo], shown: [Window]) {
        for i in windows.indices {
            guard let id = windows[i].windowId, let w = shown.first(where: { $0.id == id }) else { continue }
            switch w.placement {
            case .onScreen: windows[i].placement = nil
            case .otherSpace: windows[i].placement = .otherSpace
            case .notShown: windows[i].placement = .hidden
            }
        }
    }
}
