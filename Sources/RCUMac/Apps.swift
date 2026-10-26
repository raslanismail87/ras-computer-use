import AppKit
import ApplicationServices
import Foundation
import RCUCore

enum Apps {
    static func ref(_ app: NSRunningApplication) -> AppRef {
        let version = app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleShortVersionString"] as? String }
        let toolkit: String = {
            switch Toolkit.of(pid: app.processIdentifier) {
            case .appKit: return "appkit"
            case .qt: return "qt"
            case .electron: return "electron"
            case .other: return "other"
            }
        }()
        return AppRef(name: app.localizedName ?? app.bundleIdentifier ?? "pid \(app.processIdentifier)",
                      bundleId: app.bundleIdentifier, pid: app.processIdentifier, version: version, toolkit: toolkit)
    }

    static func frontmost() -> AppRef? { NSWorkspace.shared.frontmostApplication.map(ref) }

    static func running(_ query: String) -> NSRunningApplication? {
        let q = query.lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited }
        if let exact = apps.first(where: { $0.bundleIdentifier?.lowercased() == q || $0.localizedName?.lowercased() == q }) { return exact }
        if let pid = Int32(query), let byPid = apps.first(where: { $0.processIdentifier == pid }) { return byPid }
        if let url = installedURL(query), let byURL = apps.first(where: { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }) {
            return byURL
        }
        return apps.first { ($0.localizedName?.lowercased().contains(q) ?? false) && $0.activationPolicy == .regular }
    }

    static func installedURL(_ query: String) -> URL? {
        if query.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) { return url }
        let q = query.lowercased().replacingOccurrences(of: ".app", with: "")
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                    NSHomeDirectory() + "/Applications"]
        let fm = FileManager.default
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                let path = dir + "/" + item
                let base = String(item.dropLast(4)).lowercased()
                let display = fm.displayName(atPath: path).lowercased().replacingOccurrences(of: ".app", with: "")
                if base == q || display == q { return URL(fileURLWithPath: path) }
            }
        }
        return nil
    }

    static func resolve(_ query: String?) throws -> AppRef {
        guard let query, !query.isEmpty else {
            guard let f = frontmost() else { throw DesktopError.appNotFound("no frontmost app") }
            return f
        }
        guard let app = running(query) else { throw DesktopError.appNotFound("'\(query)' is not running") }
        return ref(app)
    }

    /// Launches without activating (the user keeps their frontmost app) and waits until the app is ready.
    static func launch(_ query: String, timeout: TimeInterval = 30) async throws -> AppRef {
        if let app = running(query) {
            try await waitReady(app.processIdentifier, timeout: timeout, freshlyLaunched: false)
            return ref(app)
        }
        guard let url = installedURL(query) else { throw DesktopError.appNotFound("'\(query)' is not installed") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        try await waitReady(app.processIdentifier, timeout: timeout, freshlyLaunched: true)
        return ref(app)
    }

    /// Ready = finished launching and answering accessibility. A freshly launched app is also given a few seconds
    /// to show its first window (document apps may legitimately have none).
    static func waitReady(_ pid: pid_t, timeout: TimeInterval, freshlyLaunched: Bool) async throws {
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        let el = AX.app(pid, timeout: 1.0)
        var responsiveSince: Date?
        while Date() < deadline {
            let finished = NSRunningApplication(processIdentifier: pid)?.isFinishedLaunching ?? false
            if finished, AX.attribute(el, kAXRoleAttribute) != nil {
                if !AX.elements(el, kAXWindowsAttribute).isEmpty { return }
                if !freshlyLaunched { return }
                if responsiveSince == nil { responsiveSince = Date() }
                if let since = responsiveSince, Date().timeIntervalSince(since) > 4, AX.element(el, kAXMenuBarAttribute) != nil { return }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw DesktopError.appNotReady("pid \(pid) did not become ready within \(Int(timeout)) s")
    }

    static func isFrontmost(_ pid: pid_t) -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }

    static func activate(_ pid: pid_t) async throws {
        if isFrontmost(pid) { return }
        AX.set(AX.app(pid), kAXFrontmostAttribute, kCFBooleanTrue)
        for i in 0..<150 {
            if isFrontmost(pid) { return }
            if i == 50 { NSRunningApplication(processIdentifier: pid)?.activate() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw DesktopError.failed("could not bring pid \(pid) to the front")
    }
}

public struct PermissionReport: Codable, Sendable {
    public var accessibility: Bool
    public var screenRecording: Bool
    public var host: String
    public var backgroundDelivery: Bool

    public var guidance: [String] {
        var g: [String] = []
        if !accessibility { g.append("Grant Accessibility to \(host): System Settings › Privacy & Security › Accessibility.") }
        if !screenRecording { g.append("Grant Screen Recording to \(host): System Settings › Privacy & Security › Screen & System Audio Recording.") }
        return g
    }
}

public enum Permissions {
    public static func report() -> PermissionReport {
        PermissionReport(accessibility: AXIsProcessTrusted(), screenRecording: CGPreflightScreenCaptureAccess(),
                         host: responsibleHost(), backgroundDelivery: Background.isAvailable)
    }

    /// The nearest ancestor process that is an app bundle (TCC attributes permissions to it).
    static func responsibleHost() -> String {
        var pid = getppid()
        for _ in 0..<12 {
            if let app = NSRunningApplication(processIdentifier: pid), app.bundleURL != nil {
                return app.localizedName ?? app.bundleIdentifier ?? "pid \(pid)"
            }
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { break }
            let parent = info.kp_eproc.e_ppid
            if parent <= 1 || parent == pid { break }
            pid = parent
        }
        return ProcessInfo.processInfo.processName
    }
}
