import AppKit
import ApplicationServices
import Foundation
import RCUCore

/// A background app that was told it is active, so that its controls act on something. An inactive AppKit app has no
/// key window: a control whose action travels the responder chain (bold, a font size, most menu commands) changes its
/// own state and does nothing else. Only the app is told so; the window server and the person's own app are left
/// alone, so their keyboard and their window's look stay as they are. The app is told the truth again when the run
/// settles, unless it then shows a menu or a popover, which would close with it.
final class BackgroundFocus: @unchecked Sendable {
    /// What the hold reads and sends; replaced in tests.
    struct Wiring: Sendable {
        var available: @Sendable () -> Bool = { Background.isAvailable }
        var isFrontmost: @Sendable (pid_t) -> Bool = { Apps.isFrontmost($0) }
        var reportsActive: @Sendable (pid_t) -> Bool = { AX.boolValue(AX.attribute(AX.app($0), kAXFrontmostAttribute)) == true }
        var focusedWindow: @Sendable (pid_t) -> CGWindowID? = { AX.element(AX.app($0), kAXFocusedWindowAttribute).flatMap { AX.windowId($0) } }
        var unlistedWindows: @Sendable (pid_t) -> Set<CGWindowID> = { BackgroundFocus.unlistedWindows($0) }
        var activate: @Sendable (pid_t, CGWindowID) -> Void = { Background.makeActive(pid: $0, window: $1) }
        var makeKey: @Sendable (pid_t, CGWindowID) -> Void = { Background.makeKey(pid: $0, window: $1) }
        var deactivate: @Sendable (pid_t, CGWindowID) -> Void = { Background.makeInactive(pid: $0, window: $1) }
        /// An event carrying the modifier keys as rcu holds them (mostly none), queued behind the records.
        var restateModifiers: @Sendable (pid_t) async -> Void = { pid in
            _ = try? await EventPoster.shared.run { try $0.idle(target: .process(pid)) }
        }
    }

    static let shared = BackgroundFocus()
    /// How long the app is given to handle the queued activation before the action goes ahead anyway.
    static let patienceMs = 150

    private let wiring: Wiring
    private let lock = NSLock()
    private var held: [pid_t: (window: CGWindowID, unlisted: Set<CGWindowID>)] = [:]

    init(wiring: Wiring = Wiring()) { self.wiring = wiring }

    var holds: [pid_t] { lock.withLock { Array(held.keys) } }

    /// Makes `window` the key window of an app that is not in front, and returns once the app has taken it in (bounded):
    /// the records are queued events, which an accessibility request would overtake.
    /// With `wait` false nothing is awaited: input posted next is queued behind the records anyway.
    /// Returns whether anything was sent; nothing is when the app is in front or already takes `window` for key.
    ///
    /// The window is made key by a click with Command held, which makes a window key without raising it. A toolkit that
    /// reads the modifier keys from every event it gets keeps Command as held after it, and takes the next key for a
    /// shortcut (Blender opens its New File menu for an N), so the modifiers are stated again right behind the click.
    @discardableResult
    func engage(pid: pid_t, window: CGWindowID, wait: Bool = true) async -> Bool {
        guard wiring.available(), !wiring.isFrontmost(pid) else { return false }
        let known = lock.withLock { held[pid] }
        if wiring.reportsActive(pid) {
            // Active by an earlier engagement (ours, or one that outlived its process): only the window may differ.
            if known?.window == window || wiring.focusedWindow(pid) == window {
                lock.withLock { held[pid] = (window, known?.unlisted ?? []) }
                return false
            }
            wiring.makeKey(pid, window)
            await wiring.restateModifiers(pid)
            lock.withLock { held[pid] = (window, known?.unlisted ?? []) }
            if wait { await until { self.wiring.focusedWindow(pid) == window } }
            return true
        }
        let unlisted = wiring.unlistedWindows(pid)
        wiring.activate(pid, window)
        await wiring.restateModifiers(pid)
        lock.withLock { held[pid] = (window, unlisted) }
        if wait { await until { self.wiring.reportsActive(pid) } }
        return true
    }

    /// The stillness that marks the end of a window's repaint on becoming key, and the most that repaint is waited for.
    static let repaintQuietMs = 60
    static let repaintCeilingMs = 400

    /// Makes `window` key (as `engage`) for input whose effect is judged against `baseline`, and returns that baseline.
    /// A window that becomes key repaints in its key look (title bar, selection colour, focus ring) once the app has taken
    /// the change in, and that repaint is no effect of the input. So when anything was sent, the baseline is taken only
    /// after the app took it in and `quiet` (whether the window showed no change for the given milliseconds) then held
    /// once, both bounded. When nothing was sent the baseline is taken at once.
    func engage<Baseline>(pid: pid_t, window: CGWindowID, baseline: () async -> Baseline,
                          quiet: (_ ms: Int) async -> Bool) async -> Baseline {
        guard await engage(pid: pid, window: window, wait: true) else { return await baseline() }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(Self.repaintCeilingMs) * 1_000_000
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { break }
            if await quiet(min(Self.repaintQuietMs, Int((deadline - now) / 1_000_000) + 1)) { break }
        }
        return await baseline()
    }

    /// Tells the app it is inactive again. Not while it is in front for real (the person or a foreground step put it
    /// there), and not while it shows a window of its own that is none of its listed ones: a menu or a popover.
    /// Returns whether the app was told so (it takes that in a moment later, see `settled`).
    @discardableResult
    func settle(pid: pid_t) -> Bool {
        guard let hold = lock.withLock({ held[pid] }) else { return false }
        if wiring.isFrontmost(pid) || !wiring.reportsActive(pid) {
            lock.withLock { held[pid] = nil }
            return false
        }
        guard wiring.unlistedWindows(pid).subtracting(hold.unlisted).isEmpty else { return false }
        wiring.deactivate(pid, hold.window)
        lock.withLock { held[pid] = nil }
        return true
    }

    /// `settle`, returning once the app has taken it in (bounded): what is read of the app afterwards shows it as it
    /// stays, in its inactive look, and not as the run had it.
    func settled(pid: pid_t) async {
        guard settle(pid: pid) else { return }
        await until { !self.wiring.reportsActive(pid) }
    }

    func settleAll() { for pid in holds { settle(pid: pid) } }

    private func until(_ done: @escaping @Sendable () -> Bool) async {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(Self.patienceMs) * 1_000_000
        while !done(), DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    /// The app's windows on screen that its accessibility window list does not name: menus, popovers, sheets.
    static func unlistedWindows(_ pid: pid_t) -> Set<CGWindowID> {
        let listed = Set(AX.elements(AX.app(pid), kAXWindowsAttribute).compactMap { AX.windowId($0) })
        return Set(Background.onScreenWindows(pid: pid).map(\.id)).subtracting(listed)
    }
}
