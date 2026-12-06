import AppKit
@preconcurrency import ApplicationServices
import Foundation
import RCUCore

enum Toolkit: Equatable {
    case appKit, qt, electron, chromium, jvm, other

    nonisolated(unsafe) private static let cache = NSCache<NSNumber, NSString>()

    static func evict(pid: pid_t) {
        cache.removeObject(forKey: NSNumber(value: pid))
    }

    static func of(pid: pid_t) -> Toolkit {
        if let hit = cache.object(forKey: NSNumber(value: pid)) { return from(hit as String) }
        var kind = "appkit"
        let fm = FileManager.default
        if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleURL {
            let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
            if let items = try? fm.contentsOfDirectory(atPath: frameworks.path) {
                if items.contains(where: { $0.hasPrefix("QtCore") || $0.hasPrefix("libQt") || $0.hasPrefix("QtWidgets") || $0.hasPrefix("QtGui") }) {
                    kind = "qt"
                } else if items.contains(where: { $0.hasPrefix("Electron Framework") }) {
                    kind = "electron"
                } else if items.contains(where: { $0.contains("Chromium") || $0.contains("Chrome Framework") || $0.hasPrefix("libcef") }) {
                    kind = "chromium"
                }
            }
            if kind == "appkit" {
                let jbr = bundle.appendingPathComponent("Contents/jbr").path
                let homeJli = bundle.appendingPathComponent("Contents/Home/lib/libjli.dylib").path
                var hasJVM = fm.fileExists(atPath: jbr) || fm.fileExists(atPath: homeJli)
                if !hasJVM {
                    let plugins = bundle.appendingPathComponent("Contents/PlugIns")
                    if let items = try? fm.contentsOfDirectory(atPath: plugins.path) {
                        hasJVM = items.contains { item in
                            let base = plugins.appendingPathComponent(item)
                            return fm.fileExists(atPath: base.appendingPathComponent("Contents/Home/lib/libjli.dylib").path)
                                || fm.fileExists(atPath: base.appendingPathComponent("Contents/Home/jre/lib/libjli.dylib").path)
                        }
                    }
                }
                if !hasJVM, let info = Bundle(url: bundle)?.infoDictionary {
                    hasJVM = info["JVMRuntime"] != nil || info["JVMOptions"] != nil || info["JVMMainClassName"] != nil
                }
                if hasJVM { kind = "jvm" }
            }
        }
        cache.setObject(kind as NSString, forKey: NSNumber(value: pid))
        return from(kind)
    }

    private static func from(_ s: String) -> Toolkit {
        switch s {
        case "qt": return .qt
        case "electron": return .electron
        case "chromium": return .chromium
        case "jvm": return .jvm
        case "appkit": return .appKit
        default: return .other
        }
    }
}

/// macOS implementation of the engine's platform boundary.
