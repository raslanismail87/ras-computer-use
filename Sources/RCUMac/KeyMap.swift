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
    /// Characters the layout gives only with Command held (the Latin letters of a Cyrillic, Greek, Arabic or Hebrew
    /// layout), then those of the ASCII-capable layout still missing: keys for shortcuts, never for typing.
    private var shortcuts: [Character: Stroke] = [:]
    /// Keys a Command combo takes instead of the typing key, where the layout reads Command combos by another key.
    private var commandKeys: [Character: Stroke] = [:]
    private var layoutId: String = ""
    private var dirty = true
    private var observerInstalled = false
    private var lastCheckedNs: UInt64 = 0
    /// Fallback interval (500 ms) in case CF distributed notifications are not pumped on a headless main run loop.
    private static let recheckIntervalNs: UInt64 = 500_000_000
    private let lock = NSLock()
    /// Text Input Sources abort the process when two threads call them at once; every call here holds this lock.
    private static let inputSources = NSLock()

    static let shared = KeyMap()

    /// The modifier a key name stands for when it is used as the key itself (`keydown shift`).
    static func modifier(named key: String) -> Modifier? {
        switch key.lowercased() {
        case "cmd", "command": return .command
        case "shift": return .shift
        case "option", "alt", "opt": return .option
        case "ctrl", "control": return .control
        case "fn", "function": return .function
        default: return nil
        }
    }

    /// The stroke that produces `combo`, or nil when the key cannot be found on this layout.
    func stroke(for combo: KeyCombo) -> Stroke? {
        if let code = Self.named[combo.key] { return Stroke(keyCode: code, modifiers: Set(combo.modifiers)) }
        guard combo.key.count == 1 else { return nil }
        refreshIfNeeded()
        let (plain, cuts, remapped) = lock.withLock { (characters, shortcuts, commandKeys) }
        return Self.stroke(for: combo, characters: plain, shortcuts: cuts, commandKeys: remapped)
    }

    /// The stroke for a one-character combo. A combo holding Command takes the key the layout reads that character from
    /// under Command, where that differs from the typing key. A shortcut table entry serves only a combo holding Command or
    /// Control: without them that key types the layout's own character, and a plain character is typed as Unicode instead.
    static func stroke(for combo: KeyCombo, characters: [Character: Stroke], shortcuts: [Character: Stroke],
                       commandKeys: [Character: Stroke] = [:]) -> Stroke? {
        guard combo.key.count == 1, let ch = combo.key.first else { return nil }
        var mods = Set(combo.modifiers)
        let lower = Character(String(ch).lowercased())
        let isShortcut = mods.contains(.command) || mods.contains(.control)
        let remapped = mods.contains(.command) ? commandKeys[lower] ?? commandKeys[ch] : nil
        guard let s = remapped ?? characters[lower] ?? characters[ch] ?? (isShortcut ? shortcuts[lower] ?? shortcuts[ch] : nil) else { return nil }
        mods.formUnion(s.modifiers)
        return Stroke(keyCode: s.keyCode, modifiers: mods)
    }

    /// Modifier states (as `UCKeyTranslate` takes them) with the modifiers a stroke must add to reach them.
    static let typingStates: [(UInt32, Set<Modifier>)] = [(0, []), (UInt32(shiftKey >> 8), [.shift]), (UInt32(optionKey >> 8), [.option]),
                                                           (UInt32((shiftKey | optionKey) >> 8), [.shift, .option])]
    /// The Command states: the stroke adds no Command of its own, the combo holds it.
    static let commandStates: [(UInt32, Set<Modifier>)] = [(UInt32(cmdKey >> 8), []), (UInt32((cmdKey | shiftKey) >> 8), [.shift])]

    /// Every character `translate` yields for the 128 key codes in `states`, each with its first key and state.
    static func table(states: [(UInt32, Set<Modifier>)], translate: (UInt16, UInt32) -> Character?) -> [Character: Stroke] {
        var map: [Character: Stroke] = [:]
        for (modState, mods) in states {
            for code in 0..<128 {
                guard let c = translate(UInt16(code), modState), map[c] == nil else { continue }
                map[c] = Stroke(keyCode: CGKeyCode(code), modifiers: mods)
            }
        }
        return map
    }

    /// The shortcut table: the layout's Command states first, then the ASCII-capable layout's characters, each only where
    /// the tables before have no entry.
    static func shortcutTable(characters: [Character: Stroke], command: [Character: Stroke], ascii: [Character: Stroke]) -> [Character: Stroke] {
        var out: [Character: Stroke] = [:]
        for (c, s) in command where characters[c] == nil { out[c] = s }
        for (c, s) in ascii where characters[c] == nil && out[c] == nil { out[c] = s }
        return out
    }

    /// Keys for Command combos where the layout's Command state turns the key that types a character into another one (a
    /// layout like "Dvorak - QWERTY ⌘" types Dvorak letters but reads Command combos by their QWERTY keys): for each such
    /// character, the first key whose Command state gives it. Keys whose Command state agrees, as on ordinary layouts, keep
    /// their typing key.
    static func commandKeys(characters: [Character: Stroke], translate: (UInt16, UInt32) -> Character?) -> [Character: Stroke] {
        let command = commandStates[0].0
        func same(_ a: Character?, _ b: Character) -> Bool { a.map { $0.lowercased() == b.lowercased() } ?? false }
        var out: [Character: Stroke] = [:]
        for (c, s) in characters where s.modifiers.isEmpty {
            guard let under = translate(UInt16(s.keyCode), command), !same(under, c),
                  let code = (0..<128).first(where: { same(translate(UInt16($0), command), c) }) else { continue }
            out[c] = Stroke(keyCode: CGKeyCode(code), modifiers: [])
        }
        return out
    }

    func refreshIfNeeded() {
        let now = DispatchTime.now().uptimeNanoseconds
        let (needsRefresh, shouldInstall) = lock.withLock { () -> (Bool, Bool) in
            let install = !observerInstalled
            if install { observerInstalled = true }
            let fresh = !dirty && !layoutId.isEmpty && now >= lastCheckedNs && (now - lastCheckedNs) < Self.recheckIntervalNs
            return (!fresh, install)
        }
        if shouldInstall {
            AXEventCenter.shared.observeDistributed(name: kTISNotifySelectedKeyboardInputSourceChanged as String) { [weak self] in
                self?.lock.withLock { self?.dirty = true }
            }
        }
        guard needsRefresh else { return }
        Self.inputSources.withLock { refreshHoldingInputSources() }
    }

    private func refreshHoldingInputSources() {
        let now = DispatchTime.now().uptimeNanoseconds
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return }
        let id = Self.id(of: source)
        let same = lock.withLock { () -> Bool in
            lastCheckedNs = now
            dirty = false
            return id == layoutId
        }
        if same { return }
        guard let (map, remapped) = Self.withTranslator(source, { translate in
            let typing = Self.table(states: Self.typingStates, translate: translate)
            return (typing, Self.commandKeys(characters: typing, translate: translate))
        }) else { return }
        let command = Self.withTranslator(source, { Self.table(states: Self.commandStates, translate: $0) }) ?? [:]
        var ascii: [Character: Stroke] = [:]
        if let latin = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(), Self.id(of: latin) != id {
            ascii = Self.withTranslator(latin, { Self.table(states: Array(Self.typingStates.prefix(2)), translate: $0) }) ?? [:]
        }
        let cuts = Self.shortcutTable(characters: map, command: command, ascii: ascii)
        lock.lock()
        characters = map
        shortcuts = cuts
        commandKeys = remapped
        layoutId = id
        lastCheckedNs = DispatchTime.now().uptimeNanoseconds
        dirty = false
        lock.unlock()
    }

    private static func id(of source: TISInputSource) -> String {
        TISGetInputSourceProperty(source, kTISPropertyInputSourceID).map {
            Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String
        } ?? ""
    }

    /// Runs `body` with a translation of key code and modifier state into the character the layout of `source` gives.
    private static func withTranslator<T>(_ source: TISInputSource, _ body: ((UInt16, UInt32) -> Character?) -> T) -> T? {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        return withExtendedLifetime(data) {
            body { code, modState in
                var dead: UInt32 = 0, length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let err = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), modState, UInt32(LMGetKbdType()),
                                         OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &chars)
                guard err == noErr, length == 1, let scalar = UnicodeScalar(chars[0]), scalar.value >= 0x20 else { return nil }
                return Character(scalar)
            }
        }
    }
}
