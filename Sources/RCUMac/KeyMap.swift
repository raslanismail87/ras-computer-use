import Carbon.HIToolbox
import CoreGraphics
import Foundation
import RCUCore

/// Maps key names and characters to virtual key codes for the *current* keyboard layout (e.g. "z" is key 16 on German).
final class KeyMap: @unchecked Sendable {
    struct Stroke: Hashable {
        var keyCode: CGKeyCode
        var modifiers: Set<Modifier>
    }

    static let named: [String: CGKeyCode] = [
        "return": CGKeyCode(kVK_Return), "tab": CGKeyCode(kVK_Tab), "space": CGKeyCode(kVK_Space),
        "backspace": CGKeyCode(kVK_Delete), "escape": CGKeyCode(kVK_Escape), "forward_delete": CGKeyCode(kVK_ForwardDelete),
        "home": CGKeyCode(kVK_Home), "end": CGKeyCode(kVK_End), "pageup": CGKeyCode(kVK_PageUp), "pagedown": CGKeyCode(kVK_PageDown),
        "left": CGKeyCode(kVK_LeftArrow), "right": CGKeyCode(kVK_RightArrow), "down": CGKeyCode(kVK_DownArrow), "up": CGKeyCode(kVK_UpArrow),
        "f1": CGKeyCode(kVK_F1), "f2": CGKeyCode(kVK_F2), "f3": CGKeyCode(kVK_F3), "f4": CGKeyCode(kVK_F4), "f5": CGKeyCode(kVK_F5),
        "f6": CGKeyCode(kVK_F6), "f7": CGKeyCode(kVK_F7), "f8": CGKeyCode(kVK_F8), "f9": CGKeyCode(kVK_F9), "f10": CGKeyCode(kVK_F10),
        "f11": CGKeyCode(kVK_F11), "f12": CGKeyCode(kVK_F12), "help": CGKeyCode(kVK_Help), "enter": CGKeyCode(kVK_ANSI_KeypadEnter),
        "capslock": CGKeyCode(kVK_CapsLock),
    ]

    static let modifierKeys: [Modifier: CGKeyCode] = [
        .command: CGKeyCode(kVK_Command), .shift: CGKeyCode(kVK_Shift), .option: CGKeyCode(kVK_Option),
        .control: CGKeyCode(kVK_Control), .function: CGKeyCode(kVK_Function),
    ]

    static func flags(_ mods: Set<Modifier>) -> CGEventFlags {
        var f = CGEventFlags()
        if mods.contains(.command) { f.insert(.maskCommand) }
        if mods.contains(.shift) { f.insert(.maskShift) }
        if mods.contains(.option) { f.insert(.maskAlternate) }
        if mods.contains(.control) { f.insert(.maskControl) }
        if mods.contains(.function) { f.insert(.maskSecondaryFn) }
        return f
    }

    private var characters: [Character: Stroke] = [:]
    private var layoutId: String = ""
    private let lock = NSLock()

    static let shared = KeyMap()

    /// The stroke that produces `combo`, or nil when the key cannot be found on this layout.
    func stroke(for combo: KeyCombo) -> Stroke? {
        var mods = Set(combo.modifiers)
        if let code = Self.named[combo.key] { return Stroke(keyCode: code, modifiers: mods) }
        guard combo.key.count == 1, let ch = combo.key.first else { return nil }
        refreshIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        let lower = Character(String(ch).lowercased())
        if let s = characters[lower] ?? characters[ch] {
            mods.formUnion(s.modifiers)
            return Stroke(keyCode: s.keyCode, modifiers: mods)
        }
        return nil
    }

    func refreshIfNeeded() {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return }
        let id = (TISGetInputSourceProperty(source, kTISPropertyInputSourceID)).map {
            Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String
        } ?? ""
        lock.lock()
        let current = layoutId
        lock.unlock()
        if id == current { return }
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return }
        var map: [Character: Stroke] = [:]
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let states: [(UInt32, Set<Modifier>)] = [(0, []), (UInt32(shiftKey >> 8), [.shift]), (UInt32(optionKey >> 8), [.option]),
                                                 (UInt32((shiftKey | optionKey) >> 8), [.shift, .option])]
        for (modState, mods) in states {
            for code in 0..<128 {
                var dead: UInt32 = 0, length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let err = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), modState, UInt32(LMGetKbdType()),
                                         OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &chars)
                guard err == noErr, length == 1, let scalar = UnicodeScalar(chars[0]), scalar.value >= 0x20 else { continue }
                let c = Character(scalar)
                if map[c] == nil { map[c] = Stroke(keyCode: CGKeyCode(code), modifiers: mods) }
            }
        }
        lock.lock()
        characters = map
        layoutId = id
        lock.unlock()
    }
}
