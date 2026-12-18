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
            case .chromium: return "chromium"
            case .jvm: return "jvm"
            case .other: return "other"
            }
        }()
        return AppRef(name: app.localizedName ?? app.bundleIdentifier ?? "pid \(app.processIdentifier)",
                      bundleId: app.bundleIdentifier, pid: app.processIdentifier, version: version, toolkit: toolkit)
    }

    static func frontmost() -> AppRef? { frontmostPid().flatMap { NSRunningApplication(processIdentifier: $0) }.map(ref) }

    /// The app that gets the keys: the window server's front process. Launch Services and NSWorkspace also name an app
    /// that was only marked active (its `AXFrontmost` set) while keys still go to the app before it, the system-wide
    /// accessibility focus names an app told it is active in the background, and NSWorkspace is not updated at all in a
    /// process that runs no main run loop.
    static func frontmostPid() -> pid_t? {
        Background.frontProcessPid() ?? AX.focusedApplicationPid() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    /// The running app the query names. A name is tried as the app shows it (the running app's localized name), then
    /// as its bundle states it (CFBundleDisplayName, CFBundleName, and CFBundleExecutable, in the user's languages),
    /// then through the installed apps and Launch Services; only then does a name that merely contains the query count.
    static func running(_ query: String) -> NSRunningApplication? {
        // Drain pending LaunchServices notifications on this thread's run loop so NSWorkspace refreshes in CLI daemons.
        CFRunLoopRunInMode(.defaultMode, 0, false)
        if let pid = Int32(query), pid > 0, let byPid = NSRunningApplication(processIdentifier: pid),
           !byPid.isTerminated, byPid.activationPolicy != .prohibited {
            return byPid
        }
        let apps = liveApplications()
        let shown = apps.map { AppIdentity(names: [$0.localizedName].compactMap { $0 }, bundleId: $0.bundleIdentifier) }
        if let i = AppMatch.best(query, in: shown) { return apps[i] }
        let stated = apps.map { app in AppIdentity(names: app.bundleURL.map(AppNames.of) ?? [], bundleId: app.bundleIdentifier) }
        if let i = AppMatch.best(query, in: stated) { return apps[i] }
        if let url = installedURL(query), let byURL = apps.first(where: { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }) {
            return byURL
        }
        let regular = apps.filter { $0.activationPolicy == .regular }
        return AppMatch.best(query, in: regular.map { AppIdentity(names: [$0.localizedName].compactMap { $0 }) }, partial: true).map { regular[$0] }
    }

    /// Live non-prohibited running applications combining `NSWorkspace.shared.runningApplications` with PIDs owned by
    /// active WindowServer windows (`CGWindowListCopyWindowInfo`), so apps launched externally after a headless daemon
    /// (`rcu mcp`) started are still discovered even when no AppKit main run loop is pumping `NSWorkspace`.
    static func liveApplications(
        workspace: [NSRunningApplication] = NSWorkspace.shared.runningApplications,
        windowPids: [pid_t]? = nil
    ) -> [NSRunningApplication] {
        var seenPids = Set<pid_t>()
        seenPids.reserveCapacity(workspace.count)
        var apps: [NSRunningApplication] = []
        apps.reserveCapacity(workspace.count)
        for app in workspace where !app.isTerminated {
            seenPids.insert(app.processIdentifier)
            if app.activationPolicy != .prohibited {
                apps.append(app)
            }
        }
        for pid in (windowPids ?? windowOwnerPids()) where pid > 0 && seenPids.insert(pid).inserted {
            if let app = NSRunningApplication(processIdentifier: pid),
               !app.isTerminated, app.activationPolicy != .prohibited {
                apps.append(app)
            }
        }
        return apps.sorted { $0.activationPolicy == .regular && $1.activationPolicy != .regular }
    }

    static func windowOwnerPids() -> [pid_t] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var seen = Set<pid_t>()
        var pids: [pid_t] = []
        for info in list {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid > 0 else { continue }
            if seen.insert(pid).inserted { pids.append(pid) }
        }
        return pids
    }

    /// Where apps are installed. Folders directly inside the two Applications folders are searched too (suites keep
    /// their apps one level down).
    static func installedApps() -> [URL] {
        let fm = FileManager.default
        let grouped = ["/Applications", NSHomeDirectory() + "/Applications"]
        let flat = ["/System/Applications", "/System/Applications/Utilities", "/System/Cryptexes/App/System/Applications",
                    "/System/Library/CoreServices", "/System/Library/CoreServices/Applications"]
        var out: [URL] = []
        func add(_ dir: String, descend: Bool) {
            for item in ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted() where !item.hasPrefix(".") {
                let path = dir + "/" + item
                if item.hasSuffix(".app") { out.append(URL(fileURLWithPath: path)) } else if descend { add(path, descend: false) }
            }
        }
        for dir in grouped { add(dir, descend: true) }
        for dir in flat { add(dir, descend: false) }
        return out
    }

    static func installedURL(_ query: String) -> URL? {
        if query.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) { return url }
        let apps = installedApps()
        // File names first: they need no bundle to be read.
        if let i = AppMatch.best(query, in: apps.map { AppIdentity(names: [$0.deletingPathExtension().lastPathComponent]) }) { return apps[i] }
        if let i = AppMatch.best(query, in: apps.map { AppIdentity(names: AppNames.of($0)) }) { return apps[i] }
        return registeredURL(query)
    }

    /// The app Launch Services has registered under this name, wherever it is (inside another app's bundle, outside
    /// the Applications folders): what `open -a` finds. Only a name is looked up, never a path. Launch Services
    /// offers no other lookup by name; AppKit's is deprecated without a successor for names, so it is called only
    /// while it exists.
    static func registeredURL(_ query: String) -> URL? {
        let name = AppMatch.shown(query)
        let lookup = NSSelectorFromString("fullPathForApplication:")
        guard !name.isEmpty, !name.contains("/"), NSWorkspace.shared.responds(to: lookup),
              let path = NSWorkspace.shared.perform(lookup, with: name)?.takeUnretainedValue() as? String,
              path.hasSuffix(".app"), FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func resolve(_ query: String?) throws -> AppRef {
        guard let query, !query.isEmpty else {
            guard let f = frontmost() else { throw DesktopError.appNotFound("no frontmost app") }
            return f
        }
        guard let app = running(query) else { throw DesktopError.appNotFound("'\(query)' is not running") }
        return ref(app)
    }

    /// Resolves the candidate bundle identifier and name for `query` without launching it (for pre-launch deny-list checks).
    static func inspectApplication(_ query: String) -> (name: String, bundleId: String?)? {
        if let app = running(query) {
            return (app.localizedName ?? query, app.bundleIdentifier)
        }
        guard let url = installedURL(query) else { return nil }
        let bundle = Bundle(url: url)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        return (name, bundle?.bundleIdentifier)
    }

    /// Resolved launch target so callers can authorize the exact bundle identity before invoking Launch Services (R3-06).
    enum LaunchTarget: @unchecked Sendable {
        case running(NSRunningApplication)
        case installed(url: URL, name: String, bundleId: String?)

        var identity: AppRef {
            switch self {
            case .running(let app): return Apps.ref(app)
            case .installed(_, let name, let bundleId): return AppRef(name: name, bundleId: bundleId, pid: 0)
            }
        }
    }

    static func resolveForLaunch(_ query: String) throws -> LaunchTarget {
        if let app = running(query) { return .running(app) }
        guard let url = installedURL(query) else { throw DesktopError.appNotFound("'\(query)' is not installed") }
        let bundle = Bundle(url: url)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        return .installed(url: url, name: name, bundleId: bundle?.bundleIdentifier)
    }

    /// Launches without activating (the user keeps their frontmost app) and waits until the app is ready.
    static func launch(_ query: String, timeout: TimeInterval = 30) async throws -> AppRef {
        try await launch(try resolveForLaunch(query), timeout: timeout)
    }

    static func launch(_ target: LaunchTarget, timeout: TimeInterval = 30) async throws -> AppRef {
        switch target {
        case .running(let app):
            try await waitReady(app.processIdentifier, timeout: timeout, freshlyLaunched: false)
            return ref(app)
        case .installed(let url, _, _):
            try OperationContext.checkLive()
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.addsToRecentItems = false
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            try await waitReady(app.processIdentifier, timeout: timeout, freshlyLaunched: true)
            return ref(app)
        }
    }

    /// Opens `path` in `app` via the sanctioned `NSWorkspace.shared.open(_:withApplicationAt:configuration:)` API
    /// without activating the target app (zero focus steals, zero TCC prompts).
    static func openFile(path: String, inApp app: AppRef) async throws {
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else {
            throw DesktopError.failed("file not found: \(path)")
        }
        let fileURL = URL(fileURLWithPath: expanded)
        let appURL: URL? = NSRunningApplication(processIdentifier: app.pid)?.bundleURL
            ?? app.bundleId.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            ?? installedURL(app.name)
        guard let appURL else {
            throw DesktopError.appNotFound("could not locate application bundle for '\(app.name)'")
        }
        try OperationContext.checkLive()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        _ = try await NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: config)
    }

    /// Ready = finished launching and answering accessibility. A freshly launched app is also given a few seconds
    /// to show its first window (document apps may legitimately have none).
    static func waitReady(_ pid: pid_t, timeout: TimeInterval, freshlyLaunched: Bool) async throws {
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        let el = AX.app(pid, timeout: 1.0)
        var responsiveSince: Date?
        while Date() < deadline {
            try OperationContext.checkLive()
            let running = NSRunningApplication(processIdentifier: pid)
            let finished = running?.isFinishedLaunching ?? false
            if finished {
                if let bundleId = running?.bundleIdentifier, !Permissions.isAccessibilityTrusted(bundleId: bundleId) {
                    throw DesktopError.permissionMissing("Accessibility permission is required for \(running?.localizedName ?? bundleId) (\(bundleId))")
                }
                switch AX.answer(el, [kAXRoleAttribute]) {
                case .permissionDenied:
                    throw DesktopError.permissionMissing("Accessibility permission denied for \(running?.localizedName ?? "pid \(pid)")")
                case .values(let vals) where vals.first.flatMap({ $0 }) != nil:
                    if !AX.elements(el, kAXWindowsAttribute).isEmpty { return }
                    if !freshlyLaunched { return }
                    if responsiveSince == nil { responsiveSince = Date() }
                    if let since = responsiveSince, Date().timeIntervalSince(since) > 4, AX.element(el, kAXMenuBarAttribute) != nil { return }
                case .values, .gone, .stalled:
                    break
                }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw DesktopError.appNotReady("pid \(pid) did not become ready within \(Int(timeout)) s")
    }

    static func isFrontmost(_ pid: pid_t) -> Bool { frontmostPid() == pid }

    /// Brings the app to the front until it has the keys. Setting `AXFrontmost` comes last: on its own it marks the app
    /// frontmost for Launch Services while the keys stay with the app before it.
    static func activate(_ pid: pid_t, consumeAttention: Bool = true) async throws {
        if isFrontmost(pid) { return }
        try OperationContext.checkLive()
        if consumeAttention {
            try AttentionGate.require(.foregroundActivation, reason: "activate pid \(pid)")
        }
        try OperationContext.checkLive()
        NSRunningApplication(processIdentifier: pid)?.activate()
        for i in 0..<150 {
            if isFrontmost(pid) { return }
            try OperationContext.checkLive()
            if i == 30 { Background.setFrontProcess(pid) }
            if i == 80 { AX.set(AX.app(pid), kAXFrontmostAttribute, kCFBooleanTrue) }
            try await Task.sleep(nanoseconds: 10_000_000)
            try OperationContext.checkLive()
        }
        throw DesktopError.failed("could not bring pid \(pid) to the front: the keys stayed with another app")
    }
}

/// What an app is known by, for finding it from what a person or a plan calls it.
struct AppIdentity: Equatable, Sendable {
    var names: [String]
    var bundleId: String?
}

enum AppMatch {
    /// A name as a person reads and types it: without the characters that do not show (Apple's German app names carry
    /// soft hyphens, as in "System\u{AD}einstellungen"), with every kind of space as a plain one, and without a
    /// trailing ".app".
    static func shown(_ s: String) -> String {
        let visible = s.unicodeScalars.lazy.filter { !$0.properties.isDefaultIgnorableCodePoint }.map { $0.properties.isWhitespace ? " " : $0 }
        var t = String(String.UnicodeScalarView(visible)).trimmingCharacters(in: .whitespaces)
        if t.lowercased().hasSuffix(".app") { t.removeLast(4) }
        return t
    }

    /// App names are compared as shown, without case, accents or width.
    static func fold(_ s: String) -> String {
        shown(s).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// The index of the candidate the query names. A bundle id or a whole name must match (case first, then accents
    /// folded). With `partial`, a name holding the query as whole words also counts, and after that one holding it
    /// anywhere; among those the shortest name is the closest. Equal matches go to the earlier candidate.
    static func best(_ query: String, in candidates: [AppIdentity], partial: Bool = false) -> Int? {
        let plain = shown(query).lowercased()
        let folded = fold(query)
        guard !folded.isEmpty else { return nil }
        var best: (rank: Int, length: Int, index: Int)?
        for (index, candidate) in candidates.enumerated() {
            var found: (rank: Int, length: Int)?
            func consider(_ rank: Int, _ length: Int = 0) {
                if found == nil || (rank, length) < (found!.rank, found!.length) { found = (rank, length) }
            }
            if candidate.bundleId?.lowercased() == plain { consider(0) }
            for name in candidate.names {
                let n = fold(name)
                if shown(name).lowercased() == plain { consider(1) } else if n == folded { consider(2) }
                guard partial, let hit = n.range(of: folded) else { continue }
                let startsWord = hit.lowerBound == n.startIndex || !(n[n.index(before: hit.lowerBound)].isLetter || n[n.index(before: hit.lowerBound)].isNumber)
                let endsWord = hit.upperBound == n.endIndex || !(n[hit.upperBound].isLetter || n[hit.upperBound].isNumber)
                consider(startsWord && endsWord ? 3 : 4, n.count)
            }
            if let found, best == nil || (found.rank, found.length) < (best!.rank, best!.length) { best = (found.rank, found.length, index) }
        }
        return best?.index
    }
}

/// The names an app bundle states for itself.
enum AppNames {
    nonisolated(unsafe) private static let cache = NSCache<NSString, NSArray>()
    static let keys = ["CFBundleDisplayName", "CFBundleName"]
    private static let infoKeys = ["CFBundleDisplayName", "CFBundleName", "CFBundleExecutable"]

    /// The bundle's file name, its CFBundleDisplayName, CFBundleName, and CFBundleExecutable, their forms in the
    /// user's languages, and the name Launch Services shows for it. A command-line process has no localization of its
    /// own, so the system's "display name" of an app comes back in English; the bundle's own tables are read instead.
    static func of(_ url: URL) -> [String] {
        let key = url.path as NSString
        if let hit = cache.object(forKey: key) as? [String] { return hit }
        var names = [url.deletingPathExtension().lastPathComponent]
        let contents = url.appendingPathComponent("Contents")
        if let info = NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist")) as? [String: Any] {
            names += infoKeys.compactMap { info[$0] as? String }
        }
        let resources = contents.appendingPathComponent("Resources")
        if let table = NSDictionary(contentsOf: resources.appendingPathComponent("InfoPlist.loctable")) as? [String: [String: Any]] {
            names += localized(table.mapValues { $0.compactMapValues { $0 as? String } }, languages: Locale.preferredLanguages)
        }
        let folders = ((try? FileManager.default.contentsOfDirectory(atPath: resources.path)) ?? []).filter { $0.hasSuffix(".lproj") }
        for folder in preferred(folders.map { String($0.dropLast(6)) }, languages: Locale.preferredLanguages) {
            guard let data = try? Data(contentsOf: resources.appendingPathComponent("\(folder).lproj/InfoPlist.strings")) else { continue }
            names += keys.compactMap { strings(data)[$0] }
        }
        if let shown = (try? url.resourceValues(forKeys: [.localizedNameKey]))?.localizedName { names.append(shown) }
        var seen = Set<String>()
        let unique = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
        cache.setObject(unique as NSArray, forKey: key)
        return unique
    }

    /// The localizations among `available` that serve the user's languages, each language considered on its own (a
    /// person with two languages may name an app in either).
    static func preferred(_ available: [String], languages: [String]) -> [String] {
        var out: [String] = []
        for language in languages {
            for match in Bundle.preferredLocalizations(from: available, forPreferences: [language]) where !out.contains(match) { out.append(match) }
        }
        return out
    }

    /// The app names a localization table (localization → Info.plist keys) holds for the user's languages.
    static func localized(_ table: [String: [String: String]], languages: [String]) -> [String] {
        preferred(table.keys.sorted(), languages: languages).flatMap { loc in keys.compactMap { table[loc]?[$0] } }
    }

    /// A strings file as a dictionary. The property-list reader takes both forms such a file comes in: a binary or XML
    /// property list, and `"key" = "value";` text in UTF-8 or UTF-16.
    static func strings(_ data: Data) -> [String: String] {
        ((try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: String]) ?? [:]
    }
}

/// Preparation a host process can run ahead of the first call.
public enum AppIndex {
    /// Reads the names of the installed apps, so that the first launch by a localized name does not wait for it.
    public static func prepare() {
        for url in Apps.installedApps() { _ = AppNames.of(url) }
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
    /// Advisory, uncached Accessibility trust check. On macOS 27.3+, when `bundleId` is provided, checks trust
    /// specifically for that target application via `kAXTrustedCheckOptionTargetBundleIdentifier` (since bare
    /// `AXIsProcessTrusted()` returns `true` when even a single app is allowed).
    public static func isAccessibilityTrusted(bundleId: String? = nil) -> Bool {
        if #available(macOS 27.3, *), let bundleId, !bundleId.isEmpty {
            let options = ["AXTrustedCheckOptionTargetBundleIdentifier": bundleId] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    public static func report(forBundleId bundleId: String? = nil) -> PermissionReport {
        PermissionReport(accessibility: isAccessibilityTrusted(bundleId: bundleId),
                         screenRecording: CGPreflightScreenCaptureAccess(),
                         host: responsibleHost(), backgroundDelivery: Background.isAvailable)
    }

    /// The nearest ancestor process that is an app bundle (TCC attributes permissions to it).
    static func responsibleHost() -> String { hostInfo().name }
}
