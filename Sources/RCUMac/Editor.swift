@preconcurrency import ApplicationServices
import Foundation
import RCUCore

struct Editor: Sendable {
    let field: Control
    let surface: Surface

    init(expected: Control?, scene: Scene) throws {
        guard let surface = scene.surface, !surface.floating, let expected, expected.text, expected.enabled,
              expected.belongs(to: scene), expected.same(try Control.focus(surface.pid)), let frame = expected.frame, frame.intersection(surface.rect) != nil else {
            throw DesktopError.refused("intended editor does not have text focus")
        }
        self.field = expected
        self.surface = surface
        try check()
    }

    func check() throws {
        let scene = try Scene.read(surface.pid)
        guard scene.surface == surface, let current = try Control.focus(surface.pid),
              current.text, field.same(current), !current.secure, current.belongs(to: scene),
              let box = current.frame, box.intersection(surface.rect) != nil else {
            throw DesktopError.destinationChanged("keyboard focus changed")
        }
        if let owner = AX.element(current.element, kAXWindowAttribute).flatMap(AX.windowId),
           owner != surface.logical && owner != surface.id && !surface.dialog {
            throw DesktopError.destinationChanged("text belongs to another window")
        }
    }

    private func selection() -> NSRange? {
        guard let v = AX.attribute(field.element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(v as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private func afterInsertion(_ s: String) -> String? {
        guard let original = field.value, let sel = selection() else { return nil }
        let str = original as NSString
        guard sel.location <= str.length, sel.length <= str.length - sel.location else { return nil }
        return str.replacingCharacters(in: sel, with: s)
    }

    func write(_ text: String, replacing: Bool, hand: Hand, events: Pulse) async throws -> String {
        guard field.role == "AXTextArea" || !text.contains(where: \.isNewline) else {
            throw DesktopError.refused("use a separate Return in single-line fields")
        }
        try surface.check()
        if replacing {
            try await hand.key(KeyCombo(key: "a", modifiers: [.command]), check: check)
            guard try await events.until(ms: 350, {
                try check()
                guard let value = field.value else { return nil }
                if value.isEmpty { return true }
                guard let range = selection(), range.location == 0, range.length == value.utf16.count else { return nil }
                return true
            }) == true else { throw DesktopError.refused("selection not confirmed. No text sent.") }
        }
        let expected = replacing ? text : afterInsertion(text)
        if text.isEmpty {
            if field.value != "" { try await hand.key(KeyCombo(key: "backspace"), check: check) }
        } else {
            try await hand.type(text, check: check)
        }
        hand.record(.text)
        guard let expected else { throw DesktopError.failed("readback unavailable. Inspect before continuing.") }
        let read = try await events.until(ms: 350) {
            try check()
            return field.value == expected ? true : nil
        }
        guard read == true else { throw DesktopError.failed("exact readback unavailable. Inspect before continuing.") }
        return "text matched (\(text.count) characters)"
    }
}
