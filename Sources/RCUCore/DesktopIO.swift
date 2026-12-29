import Foundation

public enum MouseButton: String, Codable, Sendable {
    case left, right, middle
}

public enum Modifier: String, Codable, Sendable, CaseIterable {
    case command, shift, option, control, function
}

/// A key combination such as `cmd+shift+a`, `shift+backspace`, `return` or `f2`.
public struct KeyCombo: Codable, Hashable, Sendable, CustomStringConvertible {
    public var key: String
    public var modifiers: [Modifier]

    public init(key: String, modifiers: [Modifier] = []) {
        self.key = key
        self.modifiers = modifiers
    }

    public init?(parsing text: String) {
        let parts = text.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let last = parts.last else { return nil }
        var mods: [Modifier] = []
        for p in parts.dropLast() {
            switch p {
            case "cmd", "command", "⌘", "meta", "super": mods.append(.command)
            case "shift", "⇧": mods.append(.shift)
            case "alt", "opt", "option", "⌥": mods.append(.option)
            case "ctrl", "control", "⌃": mods.append(.control)
            case "fn", "function": mods.append(.function)
            default: return nil
            }
        }
        key = KeyCombo.canonicalKey(String(last))
        modifiers = mods
    }

    public static func canonicalKey(_ k: String) -> String {
        switch k {
        case "enter": return "return"
        case "esc": return "escape"
        case "del", "delete", "bksp": return "backspace"
        case "forwarddelete", "forward_delete", "fwddelete": return "forward_delete"
        case "spacebar": return "space"
        case "pgup": return "pageup"
        case "pgdown", "pgdn": return "pagedown"
        case "plus": return "+"
        default: return k
        }
    }

    public var description: String {
        let names: [Modifier: String] = [.command: "cmd", .shift: "shift", .option: "option", .control: "ctrl", .function: "fn"]
        // The plus key is written by name: "+" separates the parts.
        return (modifiers.compactMap { names[$0] } + [key == "+" ? "plus" : key]).joined(separator: "+")
    }
}
public enum DesktopError: Error, CustomStringConvertible, Sendable {
    case permissionMissing(String)
    case appNotFound(String)
    case appNotReady(String)
    case elementGone(String)
    case unsupported(String)
    case refused(String)
    case timeout(String)
    case failed(String)
    /// The person at the Mac is using the mouse or keyboard, so foreground input was held back or stopped.
    case userBusy(String)
    /// The operation lost its permission to act (cancelled or out of time); nothing more was sent.
    case cancelled(String)
    /// The app or window that was observed is no longer the one input would reach; nothing was sent.
    case destinationChanged(String)

    public var description: String {
        switch self {
        case .cancelled(let s): return "cancelled: \(s)"
        case .destinationChanged(let s): return "destination changed: \(s)"
        case .permissionMissing(let s): return "permission missing: \(s)"
        case .userBusy(let s): return "user busy: \(s)"
        case .appNotFound(let s): return "app not found: \(s)"
        case .appNotReady(let s): return "app not ready: \(s)"
        case .elementGone(let s): return "element no longer available: \(s)"
        case .unsupported(let s): return "unsupported: \(s)"
        case .refused(let s): return "refused: \(s)"
        case .timeout(let s): return "timed out: \(s)"
        case .failed(let s): return "failed: \(s)"
        }
    }
}

public enum RiskClass: String, Codable, Sendable, CaseIterable {
    case delete, overwrite, send, purchase, discard, quit, system, settings
}

public struct AppRef: Codable, Hashable, Sendable {
    public var name: String
    public var bundleId: String?
    public var pid: Int32

    public init(name: String, bundleId: String?, pid: Int32) {
        self.name = name
        self.bundleId = bundleId
        self.pid = pid
    }
}
public struct MenuCommand: Codable, Hashable, Sendable {
    public var path: [String]
    public var enabled: Bool
    public var shortcut: String?
    public var checked: Bool
    /// An Option-key alternate (hidden until a modifier is held); pressing it through accessibility usually does nothing.
    public var alternate: Bool

    public init(path: [String], enabled: Bool = true, shortcut: String? = nil, checked: Bool = false, alternate: Bool = false) {
        self.path = path
        self.enabled = enabled
        self.shortcut = shortcut
        self.checked = checked
        self.alternate = alternate
    }

}
