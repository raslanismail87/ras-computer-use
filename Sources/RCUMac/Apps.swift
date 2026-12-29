import AppKit
import ApplicationServices
import Foundation
import RCUCore

enum Apps {
    static func ref(_ app: NSRunningApplication) -> AppRef {
        AppRef(name: app.localizedName ?? app.bundleIdentifier ?? "App", bundleId: app.bundleIdentifier, pid: app.processIdentifier)
    }

    static func frontmostPid() -> pid_t? { Windows.frontProcessPid() }
    static func isFrontmost(_ pid: pid_t) -> Bool { frontmostPid() == pid }
    static func frontmost() -> AppRef? { frontmostPid().flatMap { NSRunningApplication(processIdentifier: $0) }.map(ref) }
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
        return nil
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
}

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

}
