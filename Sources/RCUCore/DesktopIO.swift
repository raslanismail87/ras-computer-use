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

/// A reference to an accessibility element captured in a specific snapshot.
public struct ElementHandle: Codable, Hashable, Sendable {
    public var snapshotId: UInt64
    public var ref: String

    public init(snapshotId: UInt64, ref: String) {
        self.snapshotId = snapshotId
        self.ref = ref
    }
}

/// Fully resolved actions: no selectors, only concrete elements and coordinates.
/// Formatting of a text run (all runs in the range must share a trait for it to be true).
public struct TextStyle: Sendable, Hashable, Codable {
    public var bold: Bool
    public var italic: Bool
    public var underline: Bool
    public var strikethrough: Bool
    /// The font, its size in points and the paragraph alignment, when the whole text shares them (nil otherwise, or
    /// when the app does not report them).
    public var fontName: String?
    public var size: Double?
    public var alignment: Alignment?
    /// The app reports no alignment for the text, and where its lines are drawn does not settle it either: a check of
    /// the alignment can then be neither met nor missed.
    public var alignmentUnreported = false

    public enum Alignment: String, Sendable, Hashable, Codable { case left, right, center, justified }

    public init(bold: Bool = false, italic: Bool = false, underline: Bool = false, strikethrough: Bool = false,
                fontName: String? = nil, size: Double? = nil, alignment: Alignment? = nil) {
        self.bold = bold
        self.italic = italic
        self.underline = underline
        self.strikethrough = strikethrough
        self.fontName = fontName
        self.size = size
        self.alignment = alignment
    }

    /// One thing a style check can ask for.
    enum Trait: Equatable {
        case bold, italic, underline, strikethrough, regular
        case aligned(Alignment)
        case size(Double)
        case font(String)
    }

    /// Reads a trait as written ("bold", "centered", "24pt", "font=Helvetica Neue"; German names accepted), with whether
    /// it is negated ("!italic"). Nil for a word that names no trait.
    static func trait(_ raw: String) -> (trait: Trait, negated: Bool)? {
        var t = raw.trimmingCharacters(in: .whitespaces)
        let negated = t.hasPrefix("!") || t.lowercased().hasPrefix("not ")
        if t.hasPrefix("!") { t.removeFirst() } else if negated { t.removeFirst(4) }
        t = t.trimmingCharacters(in: .whitespaces)
        let word = t.lowercased()
        if word.hasPrefix("font=") {
            let name = String(t.dropFirst(5)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            return name.isEmpty ? nil : (.font(name), negated)
        }
        switch word {
        case "bold", "fett": return (.bold, negated)
        case "italic", "kursiv", "oblique": return (.italic, negated)
        case "underline", "underlined", "unterstrichen": return (.underline, negated)
        case "strikethrough", "strike", "durchgestrichen": return (.strikethrough, negated)
        case "regular", "plain", "normal": return (.regular, negated)
        case "left", "left-aligned", "linksbündig": return (.aligned(.left), negated)
        case "right", "right-aligned", "rechtsbündig": return (.aligned(.right), negated)
        case "center", "centre", "centered", "centred", "zentriert": return (.aligned(.center), negated)
        case "justified", "justify", "blocksatz": return (.aligned(.justified), negated)
        default: break
        }
        // A size: "24pt", "10.5pt", "size=24".
        let number = word.hasPrefix("size=") ? String(word.dropFirst(5)) : word.hasSuffix("pt") ? String(word.dropLast(2)) : ""
        if let size = Double(number.replacingOccurrences(of: ",", with: ".")), size > 0 { return (.size(size), negated) }
        return nil
    }

    /// The words of `traits` that name no trait: a check that asks for one could never hold.
    public static func unknownTraits(_ traits: [String]) -> [String] { traits.filter { trait($0) == nil } }

    public static let traitSyntax = "bold, italic, underline, strikethrough, regular, left, centered, right, justified, <N>pt, font=<name>"

    /// The style in the words of a style check ("bold, centered, 24pt, font=Helvetica-Bold"), for saying what a text
    /// shows when it is not what a check asked for.
    public var summary: String {
        var parts = [bold ? "bold" : nil, italic ? "italic" : nil, underline ? "underline" : nil, strikethrough ? "strikethrough" : nil].compactMap { $0 }
        if parts.isEmpty { parts = ["regular"] }
        if let alignment { parts.append(alignment == .center ? "centered" : alignment.rawValue) }
        if let size { parts.append((size == size.rounded() ? String(Int(size)) : String(size)) + "pt") }
        if let fontName { parts.append("font=\(fontName)") }
        if alignmentUnreported { parts.append("its alignment not reported by the app") }
        return parts.joined(separator: ", ")
    }

    /// Why `traits` can be neither met nor missed: every trait but an alignment is had, and the alignment cannot be read.
    public func unreadable(_ traits: [String]) -> String? {
        guard alignment == nil, alignmentUnreported else { return nil }
        var asksAlignment = false
        for raw in traits {
            guard let (trait, _) = Self.trait(raw) else { return nil }
            if case .aligned = trait { asksAlignment = true } else if !matches([raw]) { return nil }
        }
        return asksAlignment ? "the app does not report the text's alignment, and where its lines are drawn does not settle it (the text is \(summary))" : nil
    }

    /// Whether the style has every trait in `traits`. A trait the app does not report (a size, an alignment) is not had.
    public func matches(_ traits: [String]) -> Bool {
        traits.allSatisfy { raw in
            guard let (trait, negated) = Self.trait(raw) else { return false }
            let value: Bool
            switch trait {
            case .bold: value = bold
            case .italic: value = italic
            case .underline: value = underline
            case .strikethrough: value = strikethrough
            case .regular: value = !bold && !italic && !underline && !strikethrough
            case .aligned(let wanted):
                guard let alignment else { return false }
                value = alignment == wanted
            case .size(let wanted):
                guard let size else { return false }
                value = abs(size - wanted) < 0.26
            case .font(let wanted):
                guard let fontName else { return false }
                func plain(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
                value = plain(fontName).contains(plain(wanted))
            }
            return value != negated
        }
    }
}

/// One continuous pointer stroke: the button goes down at the first point and comes up at the last.
public struct Stroke: Sendable, Hashable, Codable {
    public var points: [ScreenPoint]
    /// Pen pressure at each point (0–1). Nil draws with the plain pointer.
    public var pressures: [Double]?
    /// Optional stylus tilt X at each point (`-1...1`). Nil means unspecified / vertical.
    public var tiltX: [Double]?
    /// Optional stylus tilt Y at each point (`-1...1`). Nil means unspecified / vertical.
    public var tiltY: [Double]?
    /// Optional stylus barrel rotation in degrees (`0..<360`) at each point. Nil means unspecified.
    public var rotation: [Double]?
    /// Extra display-refresh ticks to hold the pen at the final point before pen-up (lets brush stabilizers settle).
    public var dwellEndTicks: Int

    public init(points: [ScreenPoint], pressures: [Double]? = nil,
                tiltX: [Double]? = nil, tiltY: [Double]? = nil,
                rotation: [Double]? = nil, dwellEndTicks: Int = 0) {
        self.points = points
        self.pressures = pressures
        self.tiltX = tiltX
        self.tiltY = tiltY
        self.rotation = rotation
        self.dwellEndTicks = max(0, dwellEndTicks)
    }

    private enum CodingKeys: String, CodingKey {
        case points, pressures, tiltX, tiltY, rotation, dwellEndTicks
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.points = try c.decode([ScreenPoint].self, forKey: .points)
        self.pressures = try c.decodeIfPresent([Double].self, forKey: .pressures)
        self.tiltX = try c.decodeIfPresent([Double].self, forKey: .tiltX)
        self.tiltY = try c.decodeIfPresent([Double].self, forKey: .tiltY)
        self.rotation = try c.decodeIfPresent([Double].self, forKey: .rotation)
        self.dwellEndTicks = max(0, try c.decodeIfPresent(Int.self, forKey: .dwellEndTicks) ?? 0)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(points, forKey: .points)
        try c.encodeIfPresent(pressures, forKey: .pressures)
        try c.encodeIfPresent(tiltX, forKey: .tiltX)
        try c.encodeIfPresent(tiltY, forKey: .tiltY)
        try c.encodeIfPresent(rotation, forKey: .rotation)
        if dwellEndTicks > 0 { try c.encode(dwellEndTicks, forKey: .dwellEndTicks) }
    }
}

/// Three-state result for stream-backed region freshness checks (never collapses "unobserved" into "changed").
public enum RegionFreshness: Equatable, Sendable {
    case observedUnchanged
    case observedChanged
    case unobserved(String)
}

public enum PrimitiveAction: Sendable, Hashable {
    case press(ElementHandle)
    case setValue(ElementHandle, String)
    case focus(ElementHandle)
    case raise(ElementHandle)
    case menu([String])
    case click(ScreenPoint, button: MouseButton = .left, count: Int = 1, modifiers: [Modifier] = [])
    /// `pacingMicros` nil = one point per display refresh (lossless; macOS coalesces faster synthetic drags).
    case drag([ScreenPoint], pacingMicros: Int? = nil, button: MouseButton = .left, modifiers: [Modifier] = [])
    /// Strokes drawn one after another in a single input batch, every point delivered as given (no drag-and-drop
    /// holds). `pacingMicros` nil = the fastest pace at which the app still receives every point.
    case draw([Stroke], pacingMicros: Int? = nil, modifiers: [Modifier] = [])
    case hover(ScreenPoint, dwellMs: Int)
    case scroll(ScreenPoint, dx: Double, dy: Double, modifiers: [Modifier] = [])
    case key(KeyCombo)
    case keyDown(KeyCombo)
    case keyUp(KeyCombo)
    case type(String)
    /// Inserts text with one paste (any size; tab- and newline-separated text fills table cells). The pasteboard's
    /// previous content is put back afterwards.
    case paste(String)
    /// Selects the first occurrence of the text in a text element (nil = the focused element) through accessibility.
    case selectText(ElementHandle?, String)
    /// Scrolls an off-viewport accessibility element into view (`AXScrollToVisible`).
    case scrollToVisible(ElementHandle)
}

/// A kind of event input whose background delivery an app may drop, as opposed to accessibility actions.
public enum InputKind: Hashable, Sendable, CustomStringConvertible {
    /// A click by button and count (a count of three or more is a triple click).
    case click(MouseButton, count: Int)
    case drag, draw, scroll, keys

    public var description: String {
        switch self {
        case .click(let b, let n): return (n >= 3 ? "triple " : n == 2 ? "double " : "") + (b == .left ? "" : "\(b.rawValue) ") + "clicks"
        case .drag: return "drags"
        case .draw: return "strokes"
        case .scroll: return "scrolls"
        case .keys: return "keys"
        }
    }
}

extension PrimitiveAction {
    /// The kind of event input the action sends; nil for accessibility actions, a menu command (which may go by a
    /// press), a hover (always real input) and a key release (it goes wherever its press went).
    public var inputKind: InputKind? {
        switch self {
        case .click(_, let b, let n, _): return .click(b, count: min(max(n, 1), 3))
        case .drag: return .drag
        case .draw: return .draw
        case .scroll: return .scroll
        case .key, .keyDown, .type, .paste: return .keys
        case .hover, .keyUp, .press, .setValue, .focus, .raise, .menu, .selectText, .scrollToVisible: return nil
        }
    }
}

public enum DeliveryMode: String, Codable, Sendable {
    case accessibility
    case background
    case foreground
}

/// What the caller of `DesktopIO.perform` will judge by itself. A step whose expectation proves its effect is waited
/// for by the engine anyway: the desktop then sends its input without first watching for a sign of it, which costs a
/// window capture stream and up to a few hundred milliseconds per action.
public enum DeliveryHints {
    @TaskLocal public static var targetSize: Double?
    @TaskLocal public static var effectEvidence: Bool = true
    @TaskLocal public static var rollbackGuard: (@Sendable () throws -> Void)?
}

/// What is known about an action that was sent. Errors cover input that was not sent.
public enum DeliveryReceipt: String, Codable, Sendable {
    /// An effect of the input was observed (a notification or changed pixels in the target window).
    case applied
    /// The input was sent but no effect was seen yet: it may be on its way, have nothing to show, or have been
    /// dropped. It is never by itself a reason to send input again or to switch to real input.
    case uncertain
}

public struct ActionOutcome: Codable, Sendable {
    public var mode: DeliveryMode
    /// For value writes: whether the app honored the write (read-back matched). Nil when not applicable.
    public var honored: Bool?
    public var durationMs: Double
    public var note: String?
    /// Nil when delivery was not probed (accessibility actions acknowledge synchronously).
    public var receipt: DeliveryReceipt?

    public init(mode: DeliveryMode, honored: Bool? = nil, durationMs: Double, note: String? = nil, receipt: DeliveryReceipt? = nil) {
        self.mode = mode
        self.honored = honored
        self.durationMs = durationMs
        self.note = note
        self.receipt = receipt
    }
}

public enum DeliveryPreference: String, Codable, Sendable {
    /// Accessibility first, then input addressed to the app's window (default). Real input is used only where background
    /// delivery cannot work (a hover, a window on another Space or minimized, no window addressing, keys to a frontmost
    /// app), and by the engine on evidence that a step's background input was not applied.
    case backgroundFirst
    /// Activate the app and use foreground input (apps that reject background input).
    case foreground
}

public enum CaptureTarget: Sendable, Hashable {
    case display
    case rect(ScreenRect)
    case window(AppRef, windowId: UInt32?)
    /// Captures a sub-region of the app's window at native backing scale (`normalizedRect` is `0..1` inside the window).
    case windowRegion(AppRef, windowId: UInt32?, normalizedRect: ScreenRect)
}

/// Captured pixels, RGBA8 straight alpha, with the mapping back to screen points.
public struct CapturedImage: Sendable {
    public var width: Int
    public var height: Int
    public var pixels: [UInt8]
    /// Screen-point position of pixel (0, 0)'s top-left corner.
    public var origin: ScreenPoint
    /// Pixels per screen point.
    public var scale: Double

    public init(width: Int, height: Int, pixels: [UInt8], origin: ScreenPoint, scale: Double) {
        self.width = width
        self.height = height
        self.pixels = pixels
        self.origin = origin
        self.scale = scale
    }

    public func screenPoint(px x: Double, _ y: Double) -> ScreenPoint {
        ScreenPoint(x: origin.x + x / scale, y: origin.y + y / scale)
    }

    public func pixel(of p: ScreenPoint) -> (x: Double, y: Double) {
        ((p.x - origin.x) * scale, (p.y - origin.y) * scale)
    }

    public var frame: ScreenRect {
        ScreenRect(x: origin.x, y: origin.y, width: Double(width) / scale, height: Double(height) / scale)
    }

    /// Returns a horizontally mirrored copy of this RGBA8 buffer (display-only; `origin` and `scale` stay unchanged).
    public func flippedHorizontally() -> CapturedImage {
        guard width > 1, height > 0, pixels.count >= width * height * 4 else { return self }
        var out = [UInt8](repeating: 0, count: pixels.count)
        let rowBytes = width * 4
        pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                guard let sp = src.baseAddress, let dp = dst.baseAddress else { return }
                for y in 0..<height {
                    let sRow = sp + y * rowBytes
                    let dRow = dp + y * rowBytes
                    for x in 0..<width {
                        let so = x * 4
                        let dOff = (width - 1 - x) * 4
                        dRow[dOff] = sRow[so]
                        dRow[dOff + 1] = sRow[so + 1]
                        dRow[dOff + 2] = sRow[so + 2]
                        dRow[dOff + 3] = sRow[so + 3]
                    }
                }
            }
        }
        return CapturedImage(width: width, height: height, pixels: out, origin: origin, scale: scale)
    }

    /// Stamps a subtle high-contrast hollow crosshair at screen point `point` (if inside this image) so callers can see
    /// the exact final pointer tip inside a foveated crop without obscuring the center pixel.
    public func drawingCrosshair(at point: ScreenPoint) -> CapturedImage {
        guard width > 4, height > 4, scale > 0, pixels.count >= width * height * 4 else { return self }
        let (fx, fy) = pixel(of: point)
        let cx = Int(fx.rounded()), cy = Int(fy.rounded())
        guard (0..<width).contains(cx), (0..<height).contains(cy) else { return self }
        var out = pixels
        let arm = max(5, Int((7.0 * scale).rounded()))
        let gap = max(2, Int((2.0 * scale).rounded()))
        func blend(_ x: Int, _ y: Int, r: UInt8, g: UInt8, b: UInt8, a: Double) {
            guard (0..<width).contains(x), (0..<height).contains(y) else { return }
            let i = (y * width + x) * 4
            out[i] = UInt8(max(0, min(255, (Double(out[i]) * (1 - a) + Double(r) * a).rounded())))
            out[i + 1] = UInt8(max(0, min(255, (Double(out[i + 1]) * (1 - a) + Double(g) * a).rounded())))
            out[i + 2] = UInt8(max(0, min(255, (Double(out[i + 2]) * (1 - a) + Double(b) * a).rounded())))
        }
        for d in gap...arm {
            for (x, y) in [(cx + d, cy), (cx - d, cy), (cx, cy + d), (cx, cy - d)] {
                blend(x, y, r: 0, g: 245, b: 255, a: 0.85)
                if x != cx { blend(x, y - 1, r: 0, g: 0, b: 0, a: 0.45); blend(x, y + 1, r: 0, g: 0, b: 0, a: 0.45) }
                if y != cy { blend(x - 1, y, r: 0, g: 0, b: 0, a: 0.45); blend(x + 1, y, r: 0, g: 0, b: 0, a: 0.45) }
            }
        }
        return CapturedImage(width: width, height: height, pixels: out, origin: origin, scale: scale)
    }
}

public enum UIEventKind: String, Codable, Sendable {
    case windowCreated, windowDestroyed, windowMoved, windowResized, focusedWindowChanged, focusedElementChanged
    case valueChanged, titleChanged, sheetCreated, menuOpened, menuClosed, elementDestroyed, layoutChanged, appActivated, selectionChanged
}

public struct UIEvent: Sendable {
    public var kind: UIEventKind
    public var title: String?
    public var role: String?
    public var timestamp: Date

    public init(kind: UIEventKind, title: String? = nil, role: String? = nil, timestamp: Date = Date()) {
        self.kind = kind
        self.title = title
        self.role = role
        self.timestamp = timestamp
    }
}

public enum RegionSignal: Sendable {
    case changed
    case stable
}

public protocol RegionWatch: AnyObject, Sendable {
    /// Waits for the region to differ from the baseline (`changed`) or to stop changing for `quietMs` (`stable`).
    func wait(for signal: RegionSignal, quietMs: Int, timeoutMs: Int) async -> Bool
    func stop() async
}

/// The platform boundary of the engine. The macOS implementation lives in RCUMac; tests use fakes.
public protocol DesktopIO: Sendable {
    func frontmostApp() async -> AppRef?
    func resolveApp(_ query: String?) async throws -> AppRef
    func launch(_ query: String) async throws -> AppRef
    func activate(_ app: AppRef) async throws

    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot
    /// Lightweight ~1–2 ms live window header + dialog/sheet fence (nil if unavailable; caller falls back to snapshot).
    func windowHeaderCheck(_ app: AppRef) async -> WindowHeaderCheck?
    func menuIndex(_ app: AppRef) async throws -> [MenuCommand]
    /// Returns the app's ordered top-level menu bar titles without walking submenus.
    func menuTopLevelTitles(_ app: AppRef) async throws -> [String]
    func capture(_ target: CaptureTarget) async throws -> CapturedImage
    /// Captures `target`, optionally GPU-downscaled so its longest pixel edge is at most `maxSide`.
    func capture(_ target: CaptureTarget, maxSide: Int?) async throws -> CapturedImage
    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data
    /// Recognizes text in `region`; with `app`, the app's own window is captured (works when it is covered or in the background).
    func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox]

    func events(for app: AppRef) async -> AsyncStream<UIEvent>
    /// Starts watching the pixels of a screen region; the baseline is taken immediately.
    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch
    /// Watches the region inside the app's own window, so covering windows neither hide nor fake a change.
    func watchRegion(_ rect: ScreenRect, app: AppRef?) async throws -> any RegionWatch
    /// Watches the region inside the app's window `window` (a window id from a snapshot) when it is given.
    func watchRegion(_ rect: ScreenRect, app: AppRef?, window: UInt32?) async throws -> any RegionWatch

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome
    /// Like `perform`, with the observed window input must reach (`window` is a window id from a snapshot). The input
    /// is withheld (`destinationChanged`) when that window or the app no longer receives it.
    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome
    /// Reads one element of an earlier snapshot again (nil when it is gone or cannot be read alone): a single check
    /// without walking the tree.
    func refresh(_ handle: ElementHandle, app: AppRef) async -> UIElement?
    /// The element that has keyboard focus, read without walking the tree (nil when that is not possible).
    func focusedElement(_ app: AppRef) async -> UIElement?
    func fileExists(_ path: String) -> Bool
    /// When the file was last written (nil when it does not exist).
    func fileStamp(_ path: String) -> FileStamp?
    /// The text of a file (nil when it does not exist or is not text); large files are read in part.
    func fileText(_ path: String) -> String?
    /// Formatting of the first occurrence of `text` in a text element (nil = the focused element).
    func textStyle(_ app: AppRef, element: ElementHandle?, text: String) async throws -> TextStyle
    /// How an sRGB colour reads back in a capture when an app draws its numbers without colour management (a custom
    /// control on a wide-gamut display); nil when that reads the same.
    func uncorrected(_ rgb: (r: Int, g: Int, b: Int)) -> (r: Int, g: Int, b: Int)?
    /// The run on this app is over: whatever state the desktop put the app in to deliver input (a background app told
    /// it is active) is taken back. Like a key release, this is cleanup that follows a cancelled run too.
    func settle(_ app: AppRef) async
    /// Runs local visual perception (OCR + dark-mode-safe control marks) on an app window or normalized sub-region.
    func visualScene(_ app: AppRef, windowId: UInt32?, normalizedRect: ScreenRect?) async throws -> VisualScene
    /// Native canvas geometry analysis (viewport, background/ink bounds, open spaces, closed regions with interior seeds).
    func canvasScene(_ app: AppRef, windowId: UInt32?, normalizedRect: ScreenRect?) async throws -> CanvasScene?
    /// Composites an optional coordinate grid and/or numbered visual marks onto a captured image.
    func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark], normalizedRegion: ScreenRect?) -> CapturedImage
    /// Composites an optional coordinate grid, numbered visual marks, and/or calibrated `CanvasFrame` grid onto a captured image.
    func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark], normalizedRegion: ScreenRect?, canvasFrame: CanvasFrame?) -> CapturedImage
    /// Composites an optional coordinate grid, numbered visual marks, unlabeled AX `[e#]` badges, and/or calibrated `CanvasFrame` grid onto a captured image.
    func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark], normalizedRegion: ScreenRect?, canvasFrame: CanvasFrame?, unlabeledElements: [UIElement]) -> CapturedImage
    /// Fast check whether a continuously watched window region has had zero pixel diffs since `sinceHostTime`.
    func isRegionUnchanged(app: AppRef, windowId: UInt32, normalizedRect: ScreenRect, sinceHostTime: UInt64, epoch: UInt64?) async -> Bool
    /// Three-state region freshness distinguishing unchanged, observed change, and missing/interrupted stream continuity.
    func regionFreshness(app: AppRef, windowId: UInt32, normalizedRect: ScreenRect, sinceHostTime: UInt64,
                         epoch: UInt64?, streamInstanceId: UInt64?) async -> RegionFreshness
    /// Settles all apps currently held in background-active state (used on shutdown/teardown).
    func settleAll() async
    /// Opens a file directly in the target app without driving an interactive file panel.
    func openFile(path: String, inApp app: AppRef) async throws
    /// Fast WindowServer existence check for a window ID (nil if unavailable on this desktop).
    func windowExists(id: UInt32) async -> Bool?
    /// Checks whether a panel's Go-to-folder `PathTextField` has closed for `pid` (nil if unavailable).
    func pathFieldClosed(pid: Int32) async -> Bool?
    /// Starts forwarding accessibility notifications from a transient XPC helper PID (such as Powerbox).
    func observeTransientPID(_ pid: Int32) async
    /// Stops forwarding accessibility notifications from a transient XPC helper PID.
    func unobserveTransientPID(_ pid: Int32) async
    /// GPU-cropped color probe for a normalized `0..1` rectangle inside `windowId` (nil if unsupported).
    func sampleColor(windowId: UInt32, normalizedRect: ScreenRect) async throws -> ColorProbeResult?
    /// Two-stage paper/artboard/viewport detector for `windowId` (`axFrames` are window-normalized or screen interactive frames; `explicitRect` is window-normalized `0..1`).
    func detectCanvasFrame(windowId: UInt32, axFrames: [ScreenRect], explicitRect: ScreenRect?) async throws -> CanvasFrame?
    /// Live border fingerprint guard for an active `CanvasFrame` (returns `false` if panned/zoomed/resized).
    func verifyCanvasBorder(windowId: UInt32, frame: CanvasFrame) async -> Bool
    /// Refreshes a `CanvasFrame`'s live border fingerprint after an intentional canvas mutation.
    func refreshCanvasBorder(windowId: UInt32, frame: CanvasFrame) async -> CanvasFrame
    /// Read-only canvas topology analysis: distance-transform region seeds, lineart gap leaks, and optional flood-fill preview (`previewFill` in canvas-normalized `0..1`).
    func analyzeCanvasTopology(windowId: UInt32, frame: CanvasFrame, gapPx: Int, previewFill: ScreenPoint?) async throws -> CanvasTopologyResult?
    /// Zero-key structural and perceptual comparison of `windowId` (or `normalizedRect`) against a local reference image.
    func compareImage(windowId: UInt32, normalizedRect: ScreenRect?, referencePath: String, keyFiles: [String]) async throws -> VisualComparison
    func comparePreview(windowId: UInt32, normalizedRect: ScreenRect?, referencePath: String, keyFiles: [String],
                        referenceROI: ScreenRect?, grid: Bool, flipHorizontal: Bool) async throws -> (comparison: VisualComparison, jpeg: Data?)
    /// On-device Vision OCR lookup for an item label inside an open popup window (`windowId`), returning its screen-space center.
    func locatePopupItem(windowId: UInt32, text: String) async -> ScreenPoint?
    /// Preferred interval (in seconds) between delivered points of a paced `draw` stroke, aligned to display refresh.
    var preferredStrokeInterval: Double { get }
    /// Current real system pointer position in screen points (`nil` if unavailable on this desktop).
    func cursorPosition() async -> ScreenPoint?
    /// Semantic name of the current system cursor shape (e.g. `"arrow"`, `"iBeam"`, `"resizeLeftRight"`), or `nil`.
    func cursorShape() async -> String?
    /// Pixel-only edge snap near `point` inside `windowId` within `radiusPt` (returns `nil` when no strong edge exists).
    func snapToEdge(app: AppRef, windowId: UInt32?, near point: ScreenPoint, radiusPt: Double) async -> ScreenPoint?
}

extension DesktopIO {
    public func windowHeaderCheck(_ app: AppRef) async -> WindowHeaderCheck? { nil }

    public func canvasScene(_ app: AppRef, windowId: UInt32?, normalizedRect: ScreenRect?) async throws -> CanvasScene? { nil }

    public func menuTopLevelTitles(_ app: AppRef) async throws -> [String] {
        var titles: [String] = []
        for command in try await menuIndex(app) {
            if let first = command.path.first, !titles.contains(first) { titles.append(first) }
        }
        return titles
    }

    public func capture(_ target: CaptureTarget, maxSide: Int?) async throws -> CapturedImage {
        try await capture(target)
    }

    public func settle(_ app: AppRef) async {}

    public func visualScene(_ app: AppRef, windowId: UInt32?, normalizedRect: ScreenRect?) async throws -> VisualScene {
        VisualScene()
    }

    public func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark], normalizedRegion: ScreenRect?) -> CapturedImage {
        image
    }

    public func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark], normalizedRegion: ScreenRect?, canvasFrame: CanvasFrame?) -> CapturedImage {
        renderOverlay(image, overlay: overlay, marks: marks, normalizedRegion: normalizedRegion)
    }

    public func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark], normalizedRegion: ScreenRect?, canvasFrame: CanvasFrame?, unlabeledElements: [UIElement]) -> CapturedImage {
        renderOverlay(image, overlay: overlay, marks: marks, normalizedRegion: normalizedRegion, canvasFrame: canvasFrame)
    }

    public func renderOverlay(_ image: CapturedImage, overlay: VisualOverlay, marks: [VisualMark], normalizedRegion: ScreenRect?, unlabeledElements: [UIElement]) -> CapturedImage {
        renderOverlay(image, overlay: overlay, marks: marks, normalizedRegion: normalizedRegion, canvasFrame: nil, unlabeledElements: unlabeledElements)
    }

    public func isRegionUnchanged(app: AppRef, windowId: UInt32, normalizedRect: ScreenRect, sinceHostTime: UInt64, epoch: UInt64?) async -> Bool {
        false
    }

    public func regionFreshness(app: AppRef, windowId: UInt32, normalizedRect: ScreenRect, sinceHostTime: UInt64,
                                epoch: UInt64?, streamInstanceId: UInt64?) async -> RegionFreshness {
        let unchanged = await isRegionUnchanged(app: app, windowId: windowId, normalizedRect: normalizedRect,
                                                sinceHostTime: sinceHostTime, epoch: epoch)
        return unchanged ? .observedUnchanged : .unobserved("stream continuity unavailable")
    }

    public func settleAll() async {}

    public func openFile(path: String, inApp app: AppRef) async throws {
        throw DesktopError.unsupported("opening files directly is not available on this desktop")
    }

    public func windowExists(id: UInt32) async -> Bool? { nil }

    public func pathFieldClosed(pid: Int32) async -> Bool? { nil }

    public func observeTransientPID(_ pid: Int32) async {}

    public func unobserveTransientPID(_ pid: Int32) async {}

    public func sampleColor(windowId: UInt32, normalizedRect: ScreenRect) async throws -> ColorProbeResult? { nil }

    public func detectCanvasFrame(windowId: UInt32, axFrames: [ScreenRect], explicitRect: ScreenRect?) async throws -> CanvasFrame? { nil }

    public func verifyCanvasBorder(windowId: UInt32, frame: CanvasFrame) async -> Bool { true }

    public func refreshCanvasBorder(windowId: UInt32, frame: CanvasFrame) async -> CanvasFrame { frame }

    public func analyzeCanvasTopology(windowId: UInt32, frame: CanvasFrame, gapPx: Int, previewFill: ScreenPoint?) async throws -> CanvasTopologyResult? { nil }

    public func compareImage(windowId: UInt32, normalizedRect: ScreenRect?, referencePath: String, keyFiles: [String]) async throws -> VisualComparison {
        throw DesktopError.unsupported("visual image comparison is not available on this desktop")
    }

    public func comparePreview(windowId: UInt32, normalizedRect: ScreenRect?, referencePath: String, keyFiles: [String],
                               referenceROI: ScreenRect?, grid: Bool, flipHorizontal: Bool) async throws -> (comparison: VisualComparison, jpeg: Data?) {
        guard referenceROI == nil else { throw DesktopError.unsupported("matched reference crops are unavailable") }
        return (try await compareImage(windowId: windowId, normalizedRect: normalizedRect, referencePath: referencePath, keyFiles: keyFiles), nil)
    }

    public func locatePopupItem(windowId: UInt32, text: String) async -> ScreenPoint? { nil }

    public var preferredStrokeInterval: Double { StrokeGeometry.Options().eventInterval }

    public func cursorPosition() async -> ScreenPoint? { nil }

    public func cursorShape() async -> String? { nil }

    public func snapToEdge(app: AppRef, windowId: UInt32?, near point: ScreenPoint, radiusPt: Double) async -> ScreenPoint? { nil }

    public func textStyle(_ app: AppRef, element: ElementHandle?, text: String) async throws -> TextStyle {
        throw DesktopError.unsupported("text styles are not available on this desktop")
    }


    public func uncorrected(_ rgb: (r: Int, g: Int, b: Int)) -> (r: Int, g: Int, b: Int)? { nil }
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
    /// Text sent in the background whose readable destination still reads as before, while at most one key went out
    /// and nothing else showed. The engine may send it once more as real input after the silence and unchanged look
    /// that prove a drop.
    case notDelivered(String)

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
        case .notDelivered(let s): return "not delivered: \(s)"
        }
    }
}

public extension DesktopIO {
    func refresh(_ handle: ElementHandle, app: AppRef) async -> UIElement? { nil }

    func focusedElement(_ app: AppRef) async -> UIElement? { nil }

    func watchRegion(_ rect: ScreenRect, app: AppRef?) async throws -> any RegionWatch { try await watchRegion(rect) }

    func watchRegion(_ rect: ScreenRect, app: AppRef?, window: UInt32?) async throws -> any RegionWatch { try await watchRegion(rect, app: app) }

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
        try await perform(action, on: app, preference: preference)
    }

    func fileText(_ path: String) -> String? {
        let p = (path as NSString).expandingTildeInPath
        guard let h = FileHandle(forReadingAtPath: p) else { return nil }
        defer { try? h.close() }
        guard let data = try? h.read(upToCount: 8 << 20) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    func fileStamp(_ path: String) -> FileStamp? {
        let p = (path as NSString).expandingTildeInPath
        guard fileExists(p) || fileExists(path),
              let a = try? FileManager.default.attributesOfItem(atPath: p) else { return fileExists(path) ? FileStamp(modified: nil, size: nil) : nil }
        return FileStamp(modified: a[.modificationDate] as? Date, size: (a[.size] as? NSNumber)?.intValue,
                         inode: (a[.systemFileNumber] as? NSNumber)?.uint64Value)
    }
}
