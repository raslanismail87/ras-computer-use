import AppKit
import ApplicationServices
import Foundation

/// Sanctioned macOS permission guidance and Settings deep-link helpers.
/// Uses only public Apple APIs (`AXIsProcessTrustedWithOptions`, `CGRequestScreenCaptureAccess`,
/// and `NSWorkspace.shared.open` System Settings deep links); never bypasses TCC or automates Settings.
public extension Permissions {
    struct HostInfo: Sendable, Equatable {
        public var name: String
        public var bundlePath: String?

        public init(name: String, bundlePath: String?) {
            self.name = name
            self.bundlePath = bundlePath
        }
    }

    struct PromptOutcome: Sendable, Equatable {
        public var host: HostInfo
        public var missingAccessibility: Bool
        public var missingScreenRecording: Bool
        public var promptedAccessibility: Bool
        public var promptedScreenRecording: Bool
        public var openedPane: String?
        public var suppressed: Bool

        public init(host: HostInfo, missingAccessibility: Bool, missingScreenRecording: Bool,
                    promptedAccessibility: Bool = false, promptedScreenRecording: Bool = false,
                    openedPane: String? = nil, suppressed: Bool = false) {
            self.host = host
            self.missingAccessibility = missingAccessibility
            self.missingScreenRecording = missingScreenRecording
            self.promptedAccessibility = promptedAccessibility
            self.promptedScreenRecording = promptedScreenRecording
            self.openedPane = openedPane
            self.suppressed = suppressed
        }
    }

    static let accessibilitySettingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    static let screenRecordingSettingsURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"

    /// The nearest ancestor process that is an app bundle (TCC attributes permissions to it), with its bundle path.
    static func hostInfo() -> HostInfo {
        var pid = getppid()
        for _ in 0..<12 {
            if let app = NSRunningApplication(processIdentifier: pid), let url = app.bundleURL {
                let name = app.localizedName ?? app.bundleIdentifier ?? "pid \(pid)"
                return HostInfo(name: name, bundlePath: url.path)
            }
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { break }
            let parent = info.kp_eproc.e_ppid
            if parent <= 1 || parent == pid { break }
            pid = parent
        }
        return HostInfo(name: ProcessInfo.processInfo.processName, bundlePath: nil)
    }

    /// True when prompting or opening System Settings must be suppressed (test harnesses or `RCU_NO_PERMISSION_PROMPT=1`).
    static func promptsDisabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if environment["RCU_NO_PERMISSION_PROMPT"] == "1" { return true }
        if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil { return true }
        if environment["SWIFT_TESTING"] != nil || environment["__XCODE_BUILT_PRODUCTS_DIR_PATHS"] != nil { return true }
        if NSClassFromString("XCTestCase") != nil { return true }
        let proc = ProcessInfo.processInfo.processName.lowercased()
        if proc.contains("xctest") || proc.contains("swiftpm-testing-helper") { return true }
        return false
    }

    /// Triggers sanctioned macOS TCC registration prompts and opens the exact System Settings pane.
    /// Guarded by a per-process once-per-permission flag unless `force` is true (e.g. explicit `rcu doctor --fix`).
    @discardableResult
    static func promptAndOpenSettings(missingAccessibility: Bool, missingScreenRecording: Bool, force: Bool = false) -> PromptOutcome {
        let host = hostInfo()
        guard missingAccessibility || missingScreenRecording else {
            return PromptOutcome(host: host, missingAccessibility: false, missingScreenRecording: false)
        }
        guard !promptsDisabled() else {
            return PromptOutcome(host: host, missingAccessibility: missingAccessibility,
                                 missingScreenRecording: missingScreenRecording, suppressed: true)
        }
        var promptedAX = false
        var promptedSR = false
        if missingAccessibility, PermissionPromptState.shared.claimAccessibility(force: force) {
            // "AXTrustedCheckOptionPrompt" is the CFString value of kAXTrustedCheckOptionPrompt (avoids Swift 6 non-Sendable C global).
            let options: CFDictionary = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            promptedAX = true
        }
        if missingScreenRecording, PermissionPromptState.shared.claimScreenRecording(force: force) {
            _ = CGRequestScreenCaptureAccess()
            promptedSR = true
        }
        var openedPane: String?
        if promptedAX, let url = URL(string: accessibilitySettingsURL), NSWorkspace.shared.open(url) {
            openedPane = "Privacy & Security › Accessibility"
        } else if promptedSR, let url = URL(string: screenRecordingSettingsURL), NSWorkspace.shared.open(url) {
            openedPane = "Privacy & Security › Screen & System Audio Recording"
        }
        return PromptOutcome(host: host, missingAccessibility: missingAccessibility, missingScreenRecording: missingScreenRecording,
                             promptedAccessibility: promptedAX, promptedScreenRecording: promptedSR, openedPane: openedPane)
    }
}

final class PermissionPromptState: @unchecked Sendable {
    static let shared = PermissionPromptState()
    private let lock = NSLock()
    private var promptedAccessibility = false
    private var promptedScreenRecording = false

    func claimAccessibility(force: Bool) -> Bool {
        lock.withLock {
            if !force && promptedAccessibility { return false }
            promptedAccessibility = true
            return true
        }
    }

    func claimScreenRecording(force: Bool) -> Bool {
        lock.withLock {
            if !force && promptedScreenRecording { return false }
            promptedScreenRecording = true
            return true
        }
    }
}
