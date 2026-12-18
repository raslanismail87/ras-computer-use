import AppKit
import ApplicationServices
import Foundation
import RCUCore

/// Spaces. An app a person chooses in the Dock comes with the Space its windows are on (Mission Control's setting to
/// switch to a Space with the app's open windows); an app a program activates does not, also when it is the front app
/// already, so its window stays on a Space the person does not see and takes no input.
enum Spaces {
    /// The window to follow to another Space: `window` when the window server has it on another Space, or, without one,
    /// a regular window of the app on another Space while none of its regular windows is on screen. Nil when nothing is
    /// away.
    static func away(window: CGWindowID?, among windows: [WindowServer.Window]) -> CGWindowID? {
        let regular = windows.filter { $0.layer == 0 }
        if let window {
            return regular.first(where: { $0.id == window }).flatMap { $0.placement == .otherSpace ? $0.id : nil }
        }
        guard !regular.contains(where: { $0.placement == .onScreen }) else { return nil }
        return regular.first { $0.placement == .otherSpace }?.id
    }

    /// The most a switch of Space is waited for (its animation takes about half a second).
    static let switchCeilingMs = 2000

    /// Takes the person to the Space of the app's window `window` (of any of its windows when nil) when that is another
    /// one, by choosing the app in the Dock as they would. Throws when the window stays away.
    static func follow(pid: pid_t, window: CGWindowID?, name: String) async throws {
        guard let away = away(window: window, among: WindowServer.windows(pid: pid)) else { return }
        try OperationContext.checkLive()
        try AttentionGate.require(.spaceSwitch, reason: "switch Space for \(name)")
        guard Dock.press(pid: pid) else {
            throw DesktopError.failed("the window of \(name) is on another Space, and the Dock shows no item for \(name) to switch there")
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(switchCeilingMs) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if Background.window(away)?.onScreen == true { return }
            try OperationContext.checkLive()
            do {
                try await Task.sleep(nanoseconds: 10_000_000)
            } catch {
                try OperationContext.checkLive()
                throw error
            }
        }
        throw DesktopError.failed("the window of \(name) stayed on another Space after \(name) was chosen in the Dock; "
                                  + "Mission Control's setting to switch to a Space with the app's open windows may be off")
    }
}

/// The Dock, as a person uses it.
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
                    return AX.perform(item, kAXPressAction) == .success
                }
                if named == nil, let title = AX.string(item, kAXTitleAttribute), title == app.localizedName { named = item }
            }
        }
        return named.map { AX.perform($0, kAXPressAction) == .success } ?? false
    }
}
