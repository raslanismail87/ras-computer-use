import Foundation

public struct AppRef: Codable, Hashable, Sendable {
    public var name: String
    public var bundleId: String?
    public var pid: Int32
    public var version: String?
    /// "appkit", "qt", "electron" or "other" — a hint for planners (value writes are often ignored outside AppKit).
    public var toolkit: String?

    public init(name: String, bundleId: String?, pid: Int32, version: String? = nil, toolkit: String? = nil) {
        self.name = name
        self.bundleId = bundleId
        self.pid = pid
        self.version = version
        self.toolkit = toolkit
    }
}

public struct UIElement: Codable, Hashable, Sendable {
    public var ref: String
    public var role: String
    public var subrole: String?
    public var title: String?
    public var value: String?
    public var description: String?
    public var identifier: String?
    public var placeholder: String?
    public var frame: ScreenRect?
    public var enabled: Bool
    public var focused: Bool
    public var selected: Bool
    public var actions: [String]
    public var depth: Int
    public var parentRef: String?
    public var windowRef: String?
    public var nearbyLabel: String?
    /// The static text immediately left of the element on the same row (catches mislabeled form fields).
    public var rowLabel: String?
    public var childCount: Int
    /// Rows of a large collection left out because they are scrolled out of view.
    public var hiddenRows: Int?
    /// Text drawn inside the control but not exposed to accessibility (read by OCR), e.g. Qt slider captions.
    public var visibleText: String?
    /// The tooltip, kept only for an element that carries no name of its own.
    public var help: String?
    /// Zero-based row and column of a table cell; a row or column element carries its own index. Where the app states
    /// none, a walk fills them in from the rows it read and the cells' places on screen.
    public var row: Int?
    public var column: Int?
    /// No table has this many rows or columns: a larger number an app states (NSNotFound for a row no longer in its
    /// table) is no index.
    public static let indexLimit = 10_000_000
    /// The range of a slider, stepper or scroll bar, and its direction ("horizontal" or "vertical").
    public var minValue: Double?
    public var maxValue: Double?
    public var orientation: String?

    public init(ref: String, role: String, subrole: String? = nil, title: String? = nil, value: String? = nil,
                description: String? = nil, identifier: String? = nil, placeholder: String? = nil, frame: ScreenRect? = nil,
                enabled: Bool = true, focused: Bool = false, selected: Bool = false, actions: [String] = [],
                depth: Int = 0, parentRef: String? = nil, windowRef: String? = nil, nearbyLabel: String? = nil,
                rowLabel: String? = nil, childCount: Int = 0) {
        self.ref = ref
        self.role = role
        self.subrole = subrole
        self.title = title
        self.value = value
        self.description = description
        self.identifier = identifier
        self.placeholder = placeholder
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.actions = actions
        self.depth = depth
        self.parentRef = parentRef
        self.windowRef = windowRef
        self.nearbyLabel = nearbyLabel
        self.rowLabel = rowLabel
        self.childCount = childCount
    }

    /// The most human-meaningful name of the element, in the app's UI language. The tooltip is the last resort.
    public var label: String? {
        for candidate in [title, description, placeholder, nearbyLabel, help] {
            if let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
        }
        return nil
    }

    /// The name the element states itself (title, description or placeholder), not one found beside it or in its tooltip.
    public var ownName: String? {
        for candidate in [title, description, placeholder] {
            if let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
        }
        return nil
    }

    /// Every name an element may be referred to by (label, title, description, placeholder, nearby and row labels).
    public var names: [String] {
        [title, description, placeholder, nearbyLabel, rowLabel, identifier, visibleText, help].compactMap { $0 }.filter { !$0.isEmpty }
    }

    public var isInteractive: Bool {
        actions.contains { !UIElement.passiveActions.contains($0) } || UIElement.interactiveRoles.contains(role)
    }

    /// Whether this element is a compact interactive unlabeled AX control eligible for an amber `[e#]` overlay badge.
    public var isCompactUnlabeledControl: Bool {
        guard !ref.isEmpty, isInteractive, let f = frame,
              f.width >= 6, f.width <= 260, f.height >= 6, f.height <= 68 else { return false }
        let hasLabel = !(label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasText = !(visibleText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return !hasLabel && !hasText
    }

    /// Actions nearly every element offers (its context menu, scrolling it into view): they make no control of it.
    public static let passiveActions: Set<String> = ["AXShowMenu", "AXScrollToVisible"]

    /// This element with the state a single re-read of it returned. What the walk derived from the element's
    /// surroundings stays: its ref, place in the tree, labels found beside it, actions, OCR text, and the row and
    /// column it worked out for a cell whose app states none.
    public func refreshed(from fresh: UIElement) -> UIElement {
        var out = self
        out.role = fresh.role
        out.subrole = fresh.subrole
        out.title = fresh.title
        out.value = fresh.value
        out.description = fresh.description
        out.identifier = fresh.identifier
        out.placeholder = fresh.placeholder
        out.help = fresh.help
        out.frame = fresh.frame
        out.enabled = fresh.enabled
        out.focused = fresh.focused
        out.selected = fresh.selected
        out.row = fresh.row ?? row
        out.column = fresh.column ?? column
        out.minValue = fresh.minValue
        out.maxValue = fresh.maxValue
        out.orientation = fresh.orientation
        return out
    }

    public static let interactiveRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXTextField",
        "AXTextArea", "AXSlider", "AXIncrementor", "AXLink", "AXMenuItem", "AXTab", "AXDisclosureTriangle",
        "AXSearchField", "AXSecureTextField", "AXCell", "AXRow", "AXSwitch", "AXColorWell", "AXDateField",
    ]
}

public struct WindowInfo: Codable, Hashable, Sendable {
    public var ref: String
    public var title: String
    public var role: String
    public var subrole: String?
    public var frame: ScreenRect?
    public var isMain: Bool
    public var isFocused: Bool
    public var windowId: UInt32?
    /// False when the snapshot lists the window without its elements (another document behind the focused one).
    public var walked: Bool = true
    /// Where the window server has the window when it is not plainly on screen; nil when it is (or nothing is known).
    public var placement: Placement?

    public enum Placement: String, Codable, Hashable, Sendable {
        /// On a Space the person is not on: input needs the app brought to the front.
        case otherSpace
        /// On screen, but the app lists no windows to accessibility (the snapshot took it from the window server).
        case unlisted
        /// Listed by accessibility but not shown: a panel hidden while its app is inactive, or a minimized window.
        case hidden
    }

    public init(ref: String, title: String, role: String, subrole: String? = nil, frame: ScreenRect? = nil,
                isMain: Bool = false, isFocused: Bool = false, windowId: UInt32? = nil) {
        self.ref = ref
        self.title = title
        self.role = role
        self.subrole = subrole
        self.frame = frame
        self.isMain = isMain
        self.isFocused = isFocused
        self.windowId = windowId
    }
}

public struct MenuCommand: Codable, Hashable, Sendable {
    public var path: [String]
    public var enabled: Bool
    public var shortcut: String?
    public var checked: Bool
    /// An Option-key alternate (hidden until a modifier is held); pressing it through accessibility usually does nothing.
    public var alternate: Bool
    /// The enabled state and check mark were read before the app was last used and may have changed since.
    public var stale: Bool = false

    public init(path: [String], enabled: Bool = true, shortcut: String? = nil, checked: Bool = false, alternate: Bool = false) {
        self.path = path
        self.enabled = enabled
        self.shortcut = shortcut
        self.checked = checked
        self.alternate = alternate
    }

    public var displayPath: String { path.joined(separator: " › ") }
}

public struct SnapshotOptions: Sendable, Hashable {
    /// List every window of the app (false: the focused one alone).
    public var allWindows: Bool
    /// How many elements to read; 0 lists the windows without reading any element.
    public var maxElements: Int
    public var maxDepth: Int
    /// Read the elements of every listed window. Otherwise the focused window, the main window, dialogs and panels are
    /// read, and the app's other document windows are listed by their header (`WindowInfo.walked` is false).
    public var walkAllWindows: Bool

    public init(allWindows: Bool = true, maxElements: Int = 1500, maxDepth: Int = 40, walkAllWindows: Bool = false) {
        self.allWindows = allWindows
        self.maxElements = maxElements
        self.maxDepth = maxDepth
        self.walkAllWindows = walkAllWindows
    }
}

public struct Snapshot: Codable, Sendable {
    public var id: UInt64
    public var app: AppRef
    public var windows: [WindowInfo]
    public var elements: [UIElement]
    public var focusedRef: String?
    /// The snapshot does not hold everything the app shows: the walk stopped at the element limit, or part of the app
    /// did not answer in time. What is missing from it is then no proof of absence.
    public var truncated: Bool
    /// Part of the app did not answer in time (it was busy): `truncated` is set too, and an empty window list or a
    /// missing element says nothing about what the app shows. The walk asks such an app nothing more.
    public var unanswered: Bool
    public var durationMs: Double
    public var capturedAt: Date

    public init(id: UInt64, app: AppRef, windows: [WindowInfo], elements: [UIElement], focusedRef: String?,
                truncated: Bool, unanswered: Bool = false, durationMs: Double, capturedAt: Date = Date()) {
        self.id = id
        self.app = app
        self.windows = windows
        self.elements = elements
        self.focusedRef = focusedRef
        self.truncated = truncated || unanswered
        self.unanswered = unanswered
        self.durationMs = durationMs
        self.capturedAt = capturedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, app, windows, elements, focusedRef, truncated, unanswered, durationMs, capturedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let unanswered = try c.decodeIfPresent(Bool.self, forKey: .unanswered) ?? false
        self.init(id: try c.decode(UInt64.self, forKey: .id), app: try c.decode(AppRef.self, forKey: .app),
                  windows: try c.decode([WindowInfo].self, forKey: .windows), elements: try c.decode([UIElement].self, forKey: .elements),
                  focusedRef: try c.decodeIfPresent(String.self, forKey: .focusedRef), truncated: try c.decode(Bool.self, forKey: .truncated),
                  unanswered: unanswered, durationMs: try c.decode(Double.self, forKey: .durationMs),
                  capturedAt: try c.decode(Date.self, forKey: .capturedAt))
    }

    public func element(_ ref: String) -> UIElement? { elements.first { $0.ref == ref } }
    public func window(_ ref: String) -> WindowInfo? { windows.first { $0.ref == ref } }
}

public struct TextBox: Codable, Hashable, Sendable {
    public var text: String
    public var frame: ScreenRect
    public var confidence: Double

    public init(text: String, frame: ScreenRect, confidence: Double) {
        self.text = text
        self.frame = frame
        self.confidence = confidence
    }
}

/// Optional visual annotation rendered onto a captured window or region image.
public enum VisualOverlay: String, Codable, Hashable, Sendable, CaseIterable {
    case none
    case grid
    case marks
    case gridAndMarks = "grid+marks"
    case canvas
    case canvasAndGrid = "canvas+grid"
}

/// Image return policy for `act` tool calls.
public enum ImageMode: String, Codable, Hashable, Sendable, CaseIterable {
    case none
    case full
    case diff
    case canvas
    case roi
    case fovea
}

/// Compact summary of pixel changes between pre-step and post-step window captures (`act(image: "diff")`).
public struct VisualDiffSummary: Codable, Hashable, Sendable {
    public var measured: Bool
    public var changedFraction: Double
    public var changedPixels: Int
    public var meanDeltaE: Double
    public var windowBox: ScreenRect?
    public var canvasBox: ScreenRect?
    public var omittedImage: Bool
    public var cropped: Bool
    /// Optional label distinguishing capture modes (e.g. `"fovea"` for GPU-cropped post-action patches).
    public var label: String?

    public init(changedFraction: Double, changedPixels: Int, meanDeltaE: Double,
                windowBox: ScreenRect? = nil, canvasBox: ScreenRect? = nil,
                omittedImage: Bool = false, cropped: Bool = false, label: String? = nil,
                measured: Bool = true) {
        self.measured = measured
        self.changedFraction = changedFraction
        self.changedPixels = changedPixels
        self.meanDeltaE = meanDeltaE
        self.windowBox = windowBox
        self.canvasBox = canvasBox
        self.omittedImage = omittedImage
        self.cropped = cropped
        self.label = label
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(changedFraction: c.decode(Double.self, forKey: .changedFraction),
                      changedPixels: c.decode(Int.self, forKey: .changedPixels),
                      meanDeltaE: c.decode(Double.self, forKey: .meanDeltaE),
                      windowBox: c.decodeIfPresent(ScreenRect.self, forKey: .windowBox),
                      canvasBox: c.decodeIfPresent(ScreenRect.self, forKey: .canvasBox),
                      omittedImage: c.decode(Bool.self, forKey: .omittedImage),
                      cropped: c.decode(Bool.self, forKey: .cropped),
                      label: c.decodeIfPresent(String.self, forKey: .label),
                      measured: c.decodeIfPresent(Bool.self, forKey: .measured) ?? true)
    }

    /// Concise single-line summary for text observations.
    public var summaryLine: String {
        func rectStr(_ r: ScreenRect) -> String {
            String(format: "(%.2f,%.2f,%.2f,%.2f)", r.x, r.y, r.width, r.height)
        }
        var parts: [String]
        if label == "fovea" {
            parts = ["fovea:"]
        } else if !measured {
            parts = ["visual_diff:"]
        } else {
            let pct = String(format: "%.1f%%", changedFraction * 100.0)
            let de = String(format: "%.1f", meanDeltaE)
            parts = ["visual_diff: \(pct) (\(changedPixels) px, dE=\(de))"]
        }
        if let cb = canvasBox { parts.append("canvas=\(rectStr(cb))") }
        if let wb = windowBox { parts.append("win=\(rectStr(wb))") }
        if !measured { parts.append("[unmeasured]") }
        if omittedImage {
            parts.append("[image omitted]")
        } else if cropped {
            parts.append("[cropped]")
        }
        return parts.joined(separator: " ")
    }
}

/// Result of a GPU-cropped color sample (`sampleColor`, `look(probe: ...)`, or PlanDSL `read color`).
public struct ColorProbeResult: Codable, Hashable, Sendable {
    public var hex: String
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var labL: Double
    public var labA: Double
    public var labB: Double
    public var stddev: Double
    public var palette: [String]
    public var location: String

    public init(hex: String, r: UInt8, g: UInt8, b: UInt8,
                labL: Double, labA: Double, labB: Double,
                stddev: Double = 0, palette: [String] = [], location: String = "") {
        self.hex = hex
        self.r = r
        self.g = g
        self.b = b
        self.labL = labL
        self.labA = labA
        self.labB = labB
        self.stddev = stddev
        self.palette = palette
        self.location = location
    }

    public var rgb: (r: Int, g: Int, b: Int) { (Int(r), Int(g), Int(b)) }

    /// Concise 1-line summary for `look(probe: ...)` text output.
    public var summaryLine: String {
        let loc = location.isEmpty ? "" : "\(location) "
        let lab = String(format: "Lab(%.1f,%.1f,%.1f)", labL, labA, labB)
        let sd = String(format: "sd=%.1f", stddev)
        let pal = palette.isEmpty ? "" : " palette=[\(palette.joined(separator: ","))]"
        return "probe: \(loc)\(hex) \(lab) \(sd)\(pal)"
    }
}

/// Versioned luminance + chrominance visual signature for `VisualMark` verification.
/// Prevents equal-luma flat color swaps (e.g. red vs green swatches) and swapped chromatic halves from falsely matching.
public struct VisualSignature: Codable, Hashable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    /// 16×16 mean/std-normalized grayscale patch (256 bytes; uniform 128 on flat luma).
    public var lumaPatch: [UInt8]
    /// 8×8 subsampled mean RGB patch (192 bytes, interleaved R,G,B in 0...255).
    public var chromaPatch: [UInt8]
    /// Mean RGB across the sampled region (`[r, g, b]` in `0...255`).
    public var meanRGB: [Double]
    /// Standard deviation of RGB across the sampled region (`[r, g, b]`).
    public var stdRGB: [Double]
    /// Raw luminance standard deviation before normalization.
    public var lumaStd: Double

    public struct MatchResult: Equatable, Sendable {
        public var matched: Bool
        public var lumaNCC: Double
        public var colorDistance: Double
        public var reason: String?

        public init(matched: Bool, lumaNCC: Double, colorDistance: Double, reason: String? = nil) {
            self.matched = matched
            self.lumaNCC = lumaNCC
            self.colorDistance = colorDistance
            self.reason = reason
        }
    }

    public init(version: Int = Self.currentVersion, lumaPatch: [UInt8], chromaPatch: [UInt8],
                meanRGB: [Double], stdRGB: [Double], lumaStd: Double) {
        self.version = version
        self.lumaPatch = lumaPatch
        self.chromaPatch = chromaPatch
        self.meanRGB = meanRGB
        self.stdRGB = stdRGB
        self.lumaStd = lumaStd
    }

    public var isLumaFlat: Bool { lumaStd < 1.5 }
    public var isChromaFlat: Bool { (stdRGB.max() ?? 0.0) < 1.5 }

    public static func sample(from image: CapturedImage, rect: ScreenRect, borderPt: Double = 4) -> VisualSignature {
        let flatLuma = [UInt8](repeating: 128, count: 256)
        let emptyChroma = [UInt8](repeating: 0, count: 192)
        guard image.width > 0, image.height > 0, image.scale > 0,
              image.pixels.count >= image.width * image.height * 4 else {
            return VisualSignature(lumaPatch: flatLuma, chromaPatch: emptyChroma,
                                   meanRGB: [0, 0, 0], stdRGB: [0, 0, 0], lumaStd: 0)
        }
        let expanded = ScreenRect(
            x: rect.x - borderPt,
            y: rect.y - borderPt,
            width: rect.width + 2 * borderPt,
            height: rect.height + 2 * borderPt
        )
        guard let clipped = expanded.intersection(image.frame), !clipped.isEmpty else {
            return VisualSignature(lumaPatch: flatLuma, chromaPatch: emptyChroma,
                                   meanRGB: [0, 0, 0], stdRGB: [0, 0, 0], lumaStd: 0)
        }
        let topLeft = image.pixel(of: ScreenPoint(x: clipped.minX, y: clipped.minY))
        let bottomRight = image.pixel(of: ScreenPoint(x: clipped.maxX, y: clipped.maxY))
        let pxMin = max(0.0, min(Double(image.width), topLeft.x))
        let pyMin = max(0.0, min(Double(image.height), topLeft.y))
        let pxMax = max(pxMin, min(Double(image.width), bottomRight.x))
        let pyMax = max(pyMin, min(Double(image.height), bottomRight.y))
        let spanX = pxMax - pxMin
        let spanY = pyMax - pyMin
        guard spanX > 0, spanY > 0 else {
            return VisualSignature(lumaPatch: flatLuma, chromaPatch: emptyChroma,
                                   meanRGB: [0, 0, 0], stdRGB: [0, 0, 0], lumaStd: 0)
        }

        var luma = [Double](repeating: 0, count: 256)
        var cellR = [Double](repeating: 0, count: 256)
        var cellG = [Double](repeating: 0, count: 256)
        var cellB = [Double](repeating: 0, count: 256)
        let w = image.width
        let h = image.height
        let pixels = image.pixels
        for gy in 0..<16 {
            let cy0 = pyMin + (Double(gy) / 16.0) * spanY
            let cy1 = pyMin + (Double(gy + 1) / 16.0) * spanY
            let y0 = max(0, min(h - 1, Int(cy0.rounded(.down))))
            let y1 = max(y0 + 1, min(h, Int(cy1.rounded(.up))))
            let stepY = max(1, (y1 - y0) / 4)
            for gx in 0..<16 {
                let cx0 = pxMin + (Double(gx) / 16.0) * spanX
                let cx1 = pxMin + (Double(gx + 1) / 16.0) * spanX
                let x0 = max(0, min(w - 1, Int(cx0.rounded(.down))))
                let x1 = max(x0 + 1, min(w, Int(cx1.rounded(.up))))
                let stepX = max(1, (x1 - x0) / 4)
                var sr = 0.0, sg = 0.0, sb = 0.0
                var count = 0
                var py = y0
                while py < y1 {
                    let rowBase = py * w
                    var px = x0
                    while px < x1 {
                        let idx = (rowBase + px) * 4
                        sr += Double(pixels[idx])
                        sg += Double(pixels[idx + 1])
                        sb += Double(pixels[idx + 2])
                        count += 1
                        px += stepX
                    }
                    py += stepY
                }
                let inv = count > 0 ? 1.0 / Double(count) : 0.0
                let r = sr * inv, g = sg * inv, b = sb * inv
                let i = gy * 16 + gx
                cellR[i] = r
                cellG[i] = g
                cellB[i] = b
                luma[i] = 0.299 * r + 0.587 * g + 0.114 * b
            }
        }

        let meanL = luma.reduce(0, +) / 256.0
        let meanR = cellR.reduce(0, +) / 256.0
        let meanG = cellG.reduce(0, +) / 256.0
        let meanB = cellB.reduce(0, +) / 256.0
        var varL = 0.0, varR = 0.0, varG = 0.0, varB = 0.0
        for i in 0..<256 {
            let dl = luma[i] - meanL; varL += dl * dl
            let dr = cellR[i] - meanR; varR += dr * dr
            let dg = cellG[i] - meanG; varG += dg * dg
            let db = cellB[i] - meanB; varB += db * db
        }
        let lumaStd = (varL / 256.0).squareRoot()
        let stdRGB = [(varR / 256.0).squareRoot(), (varG / 256.0).squareRoot(), (varB / 256.0).squareRoot()]

        var lumaPatch = flatLuma
        if lumaStd >= 1e-3 {
            for i in 0..<256 {
                let normalized = 128.0 + ((luma[i] - meanL) / lumaStd) * 48.0
                lumaPatch[i] = UInt8(max(0.0, min(255.0, normalized.rounded())))
            }
        }

        var chromaPatch = [UInt8](repeating: 0, count: 192)
        for cy in 0..<8 {
            for cx in 0..<8 {
                let i0 = (cy * 2) * 16 + (cx * 2)
                let i1 = i0 + 1
                let i2 = i0 + 16
                let i3 = i2 + 1
                let outIdx = (cy * 8 + cx) * 3
                chromaPatch[outIdx] = UInt8(max(0, min(255, ((cellR[i0] + cellR[i1] + cellR[i2] + cellR[i3]) * 0.25).rounded())))
                chromaPatch[outIdx + 1] = UInt8(max(0, min(255, ((cellG[i0] + cellG[i1] + cellG[i2] + cellG[i3]) * 0.25).rounded())))
                chromaPatch[outIdx + 2] = UInt8(max(0, min(255, ((cellB[i0] + cellB[i1] + cellB[i2] + cellB[i3]) * 0.25).rounded())))
            }
        }

        return VisualSignature(
            version: Self.currentVersion,
            lumaPatch: lumaPatch,
            chromaPatch: chromaPatch,
            meanRGB: [meanR, meanG, meanB],
            stdRGB: stdRGB,
            lumaStd: lumaStd
        )
    }

    public static func compare(_ a: VisualSignature, _ b: VisualSignature,
                               minNCC: Double = 0.85, maxColorDistance: Double = 18.0) -> MatchResult {
        guard a.version == b.version else {
            return MatchResult(matched: false, lumaNCC: 0, colorDistance: .infinity, reason: "signature version mismatch")
        }
        guard a.meanRGB.count == 3, b.meanRGB.count == 3,
              a.chromaPatch.count == 192, b.chromaPatch.count == 192 else {
            return MatchResult(matched: false, lumaNCC: 0, colorDistance: .infinity, reason: "incomplete signature")
        }
        let dr = a.meanRGB[0] - b.meanRGB[0]
        let dg = a.meanRGB[1] - b.meanRGB[1]
        let db = a.meanRGB[2] - b.meanRGB[2]
        let meanDist = (dr * dr + dg * dg + db * db).squareRoot()

        var sqSum = 0.0
        for i in stride(from: 0, to: 192, by: 3) {
            let cr = Double(a.chromaPatch[i]) - Double(b.chromaPatch[i])
            let cg = Double(a.chromaPatch[i + 1]) - Double(b.chromaPatch[i + 1])
            let cb = Double(a.chromaPatch[i + 2]) - Double(b.chromaPatch[i + 2])
            sqSum += cr * cr + cg * cg + cb * cb
        }
        let rmsDist = (sqSum / 64.0).squareRoot()
        let colorDist = max(meanDist, rmsDist)

        let completelyFlatA = a.isLumaFlat && a.isChromaFlat
        let completelyFlatB = b.isLumaFlat && b.isChromaFlat
        if completelyFlatA != completelyFlatB {
            return MatchResult(matched: false, lumaNCC: 0, colorDistance: colorDist,
                               reason: "patch changed between flat and textured")
        }
        if completelyFlatA && completelyFlatB {
            let limit = min(maxColorDistance, 10.0)
            guard colorDist <= limit else {
                return MatchResult(matched: false, lumaNCC: 0, colorDistance: colorDist,
                                   reason: String(format: "flat patch color changed (ΔRGB %.1f > %.1f)", colorDist, limit))
            }
            return MatchResult(matched: true, lumaNCC: 1.0, colorDistance: colorDist)
        }
        if colorDist > maxColorDistance {
            return MatchResult(matched: false, lumaNCC: VisualMark.ncc(a.lumaPatch, b.lumaPatch),
                               colorDistance: colorDist,
                               reason: String(format: "color changed (ΔRGB %.1f > %.1f)", colorDist, maxColorDistance))
        }
        if a.isLumaFlat && b.isLumaFlat {
            // Equal-luma chromatic pattern: verify spatial RGB correlation on chromaPatch.
            let chromaNCC = VisualMark.ncc(a.chromaPatch, b.chromaPatch)
            guard chromaNCC >= minNCC else {
                return MatchResult(matched: false, lumaNCC: chromaNCC, colorDistance: colorDist,
                                   reason: String(format: "chroma layout changed (NCC %.2f < %.2f)", chromaNCC, minNCC))
            }
            return MatchResult(matched: true, lumaNCC: chromaNCC, colorDistance: colorDist)
        }
        let ncc = VisualMark.ncc(a.lumaPatch, b.lumaPatch)
        guard ncc >= minNCC else {
            return MatchResult(matched: false, lumaNCC: ncc, colorDistance: colorDist,
                               reason: String(format: "visual similarity %.2f < %.2f", ncc, minNCC))
        }
        return MatchResult(matched: true, lumaNCC: ncc, colorDistance: colorDist)
    }
}

/// A perceptually anchored local visual control mark (`m1..mK`) bound to a window, normalized box and luma/chroma signature.
public struct VisualMark: Codable, Hashable, Sendable {
    public var ref: String
    public var windowId: UInt32?
    public var windowFrame: ScreenRect
    public var normalizedRect: ScreenRect
    public var patchHash: [UInt8]
    public var observedHostTime: UInt64
    public var observedEndHostTime: UInt64?
    public var observedEpoch: UInt64?
    public var streamInstanceId: UInt64?
    public var signature: VisualSignature?
    public var ocrText: String?
    public var enclosingPanelText: String?

    public init(ref: String, windowId: UInt32? = nil, windowFrame: ScreenRect, normalizedRect: ScreenRect,
                patchHash: [UInt8] = [], observedHostTime: UInt64 = 0, observedEndHostTime: UInt64? = nil,
                observedEpoch: UInt64? = nil, streamInstanceId: UInt64? = nil,
                signature: VisualSignature? = nil,
                ocrText: String? = nil, enclosingPanelText: String? = nil) {
        self.ref = ref
        self.windowId = windowId
        self.windowFrame = windowFrame
        self.normalizedRect = normalizedRect
        self.patchHash = patchHash
        self.observedHostTime = observedHostTime
        self.observedEndHostTime = observedEndHostTime
        self.observedEpoch = observedEpoch
        self.streamInstanceId = streamInstanceId
        self.signature = signature
        self.ocrText = ocrText
        self.enclosingPanelText = enclosingPanelText
    }

    /// Samples a deterministic 16×16 mean/std-normalized grayscale patch over `rect` expanded by `borderPt`
    /// and clipped to `image.frame`. Returns 256 bytes (uniform 128 on flat or out-of-bounds regions).
    public static func patch16x16(from image: CapturedImage, rect: ScreenRect, borderPt: Double = 4) -> [UInt8] {
        let flat = [UInt8](repeating: 128, count: 256)
        guard image.width > 0, image.height > 0, image.scale > 0,
              image.pixels.count >= image.width * image.height * 4 else { return flat }
        let expanded = ScreenRect(
            x: rect.x - borderPt,
            y: rect.y - borderPt,
            width: rect.width + 2 * borderPt,
            height: rect.height + 2 * borderPt
        )
        guard let clipped = expanded.intersection(image.frame), !clipped.isEmpty else { return flat }

        let topLeft = image.pixel(of: ScreenPoint(x: clipped.minX, y: clipped.minY))
        let bottomRight = image.pixel(of: ScreenPoint(x: clipped.maxX, y: clipped.maxY))
        let pxMin = max(0.0, min(Double(image.width), topLeft.x))
        let pyMin = max(0.0, min(Double(image.height), topLeft.y))
        let pxMax = max(pxMin, min(Double(image.width), bottomRight.x))
        let pyMax = max(pyMin, min(Double(image.height), bottomRight.y))
        let spanX = pxMax - pxMin
        let spanY = pyMax - pyMin
        guard spanX > 0, spanY > 0 else { return flat }

        var luma = [Double](repeating: 0, count: 256)
        let w = image.width
        let h = image.height
        let pixels = image.pixels
        for gy in 0..<16 {
            let cy0 = pyMin + (Double(gy) / 16.0) * spanY
            let cy1 = pyMin + (Double(gy + 1) / 16.0) * spanY
            let y0 = max(0, min(h - 1, Int(cy0.rounded(.down))))
            let y1 = max(y0 + 1, min(h, Int(cy1.rounded(.up))))
            let stepY = max(1, (y1 - y0) / 4)
            for gx in 0..<16 {
                let cx0 = pxMin + (Double(gx) / 16.0) * spanX
                let cx1 = pxMin + (Double(gx + 1) / 16.0) * spanX
                let x0 = max(0, min(w - 1, Int(cx0.rounded(.down))))
                let x1 = max(x0 + 1, min(w, Int(cx1.rounded(.up))))
                let stepX = max(1, (x1 - x0) / 4)

                var sum = 0.0
                var count = 0
                var py = y0
                while py < y1 {
                    let rowBase = py * w
                    var px = x0
                    while px < x1 {
                        let idx = (rowBase + px) * 4
                        sum += 0.299 * Double(pixels[idx]) + 0.587 * Double(pixels[idx + 1]) + 0.114 * Double(pixels[idx + 2])
                        count += 1
                        px += stepX
                    }
                    py += stepY
                }
                luma[gy * 16 + gx] = count > 0 ? sum / Double(count) : 0.0
            }
        }

        let mean = luma.reduce(0, +) / 256.0
        var variance = 0.0
        for v in luma {
            let d = v - mean
            variance += d * d
        }
        let std = (variance / 256.0).squareRoot()
        guard std >= 1e-3 else { return flat }

        var out = [UInt8](repeating: 128, count: 256)
        for i in 0..<256 {
            let normalized = 128.0 + ((luma[i] - mean) / std) * 48.0
            out[i] = UInt8(max(0.0, min(255.0, normalized.rounded())))
        }
        return out
    }

    /// Normalized cross-correlation in `-1.0...1.0`. Returns `1.0` when both patches are constant-luma with
    /// `|meanA - meanB| <= 8`, and `0.0` when lengths mismatch or only one patch is constant.
    public static func ncc(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard !a.isEmpty, a.count == b.count else { return 0.0 }
        let n = Double(a.count)
        var sumA = 0.0
        var sumB = 0.0
        for i in 0..<a.count {
            sumA += Double(a[i])
            sumB += Double(b[i])
        }
        let meanA = sumA / n
        let meanB = sumB / n

        var dot = 0.0
        var normA = 0.0
        var normB = 0.0
        for i in 0..<a.count {
            let da = Double(a[i]) - meanA
            let db = Double(b[i]) - meanB
            dot += da * db
            normA += da * da
            normB += db * db
        }

        let flatA = normA < 1e-6
        let flatB = normB < 1e-6
        if flatA && flatB { return abs(meanA - meanB) <= 8.0 ? 1.0 : 0.0 }
        if flatA || flatB { return 0.0 }
        let r = dot / (normA.squareRoot() * normB.squareRoot())
        return max(-1.0, min(1.0, r))
    }
}

/// Platform-free visual perception result returned by `DesktopIO.visualScene` (OCR labels + anchored `m#` marks).
public struct VisualScene: Codable, Hashable, Sendable {
    public var windowId: UInt32?
    public var windowFrame: ScreenRect?
    public var textBoxes: [TextBox]
    public var marks: [VisualMark]
    public var epoch: UInt64?
    public var streamInstanceId: UInt64?
    public var capturedHostTime: UInt64
    public var capturedEndHostTime: UInt64?

    public init(windowId: UInt32? = nil, windowFrame: ScreenRect? = nil, textBoxes: [TextBox] = [],
                marks: [VisualMark] = [], epoch: UInt64? = nil, streamInstanceId: UInt64? = nil,
                capturedHostTime: UInt64 = 0, capturedEndHostTime: UInt64? = nil) {
        self.windowId = windowId
        self.windowFrame = windowFrame
        self.textBoxes = textBoxes
        self.marks = marks
        self.epoch = epoch
        self.streamInstanceId = streamInstanceId
        self.capturedHostTime = capturedHostTime
        self.capturedEndHostTime = capturedEndHostTime
    }
}

/// One detected closed region inside a canvas, with a guaranteed interior seed point (safe for concave/ring shapes).
/// Coordinates (`normalizedRect`, `interiorSeed`) are canvas-normalized `0..1` when carried by `CanvasFrame` /
/// `CanvasTopologyResult`, and window-normalized `0..1` when carried by legacy `CanvasScene`.
public struct CanvasRegion: Codable, Hashable, Sendable {
    /// Compact stable label within the canvas (`r1`, `r2`, …).
    public var id: String
    /// Region bounding box (`0..1` normalized).
    public var normalizedRect: ScreenRect
    /// Guaranteed interior seed point (`0..1` normalized) for 1-click fill or selection.
    public var interiorSeed: ScreenPoint
    /// Distance-transform clearance radius in pixels at `interiorSeed` (`0` if uncomputed).
    public var clearancePx: Double
    /// Fraction of the canvas/viewport area covered by this region (`0..1`).
    public var areaFraction: Double
    /// Average sRGB color formatted as `"#RRGGBB"` (empty if uncomputed).
    public var avgRGB: String
    /// Simplified polygon vertices (`0..1` normalized), at most 12 points.
    public var vertices: [ScreenPoint]

    /// Legacy alias for `normalizedRect`.
    public var bounds: ScreenRect {
        get { normalizedRect }
        set { normalizedRect = newValue }
    }

    public init(id: String, normalizedRect: ScreenRect, interiorSeed: ScreenPoint,
                clearancePx: Double = 0, areaFraction: Double = 0,
                avgRGB: String = "", vertices: [ScreenPoint] = []) {
        self.id = id
        self.normalizedRect = normalizedRect
        self.interiorSeed = interiorSeed
        self.clearancePx = clearancePx
        self.areaFraction = areaFraction
        self.avgRGB = avgRGB
        self.vertices = vertices
    }

    public init(id: String, bounds: ScreenRect, areaFraction: Double, interiorSeed: ScreenPoint,
                avgRGB: String, vertices: [ScreenPoint] = [], clearancePx: Double = 0) {
        self.id = id
        self.normalizedRect = bounds
        self.interiorSeed = interiorSeed
        self.clearancePx = clearancePx
        self.areaFraction = areaFraction
        self.avgRGB = avgRGB
        self.vertices = vertices
    }

    private enum CodingKeys: String, CodingKey {
        case id, normalizedRect, bounds, interiorSeed, clearancePx, areaFraction, avgRGB, vertices
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        if let rect = try c.decodeIfPresent(ScreenRect.self, forKey: .normalizedRect) {
            self.normalizedRect = rect
        } else {
            self.normalizedRect = try c.decode(ScreenRect.self, forKey: .bounds)
        }
        self.interiorSeed = try c.decode(ScreenPoint.self, forKey: .interiorSeed)
        self.clearancePx = try c.decodeIfPresent(Double.self, forKey: .clearancePx) ?? 0
        self.areaFraction = try c.decodeIfPresent(Double.self, forKey: .areaFraction) ?? 0
        self.avgRGB = try c.decodeIfPresent(String.self, forKey: .avgRGB) ?? ""
        self.vertices = try c.decodeIfPresent([ScreenPoint].self, forKey: .vertices) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(normalizedRect, forKey: .normalizedRect)
        try c.encode(interiorSeed, forKey: .interiorSeed)
        try c.encode(clearancePx, forKey: .clearancePx)
        try c.encode(areaFraction, forKey: .areaFraction)
        if !avgRGB.isEmpty { try c.encode(avgRGB, forKey: .avgRGB) }
        if !vertices.isEmpty { try c.encode(vertices, forKey: .vertices) }
    }
}

/// One detected lineart gap inside a canvas that leaks a region into the exterior or a neighbor.
public struct CanvasGap: Codable, Hashable, Sendable {
    public var id: String
    /// Gap midpoint in canvas-normalized `0..1` coordinates (`canvas@(u,v)`).
    public var point: ScreenPoint
    /// Measured gap opening width in canvas pixels.
    public var widthPx: Double
    /// Advisory repair stroke in canvas units (`0..unitsWidth x 0..unitsHeight`), e.g. `"line x1 y1 x2 y2"`.
    public var repair: String
    /// Region id (or `"exterior"`) that this gap leaks into.
    public var leaksTo: String?

    public init(id: String, point: ScreenPoint, widthPx: Double, repair: String, leaksTo: String? = nil) {
        self.id = id
        self.point = point
        self.widthPx = widthPx
        self.repair = repair
        self.leaksTo = leaksTo
    }
}

/// First-class persistent, live-guarded coordinate frame for a detected paper sheet, artboard, or viewport.
public struct CanvasFrame: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case sheet
        case viewport
        case explicit
    }

    public var kind: Kind
    public var windowId: UInt32
    public var windowFrame: ScreenRect
    /// Normalized `0..1` rectangle of the canvas sheet/viewport inside `windowFrame`.
    public var normalizedRect: ScreenRect
    /// Logical width in aspect-preserving canvas units (default `1000`).
    public var unitsWidth: Int
    /// Logical height in aspect-preserving canvas units (`round(unitsWidth * sheetHeight / sheetWidth)`).
    public var unitsHeight: Int
    /// 4-corner 16×16 luma border fingerprint for live pan/zoom/resize guard.
    public var borderHash: [UInt8]
    /// Detected closed regions inside the canvas (in canvas-normalized `0..1` coordinates).
    public var regions: [CanvasRegion]
    /// False on borderless / zoomed-in infinite viewports where no paper edge was detected.
    public var borderVisible: Bool

    public init(kind: Kind, windowId: UInt32, windowFrame: ScreenRect, normalizedRect: ScreenRect,
                unitsWidth: Int = 1000, unitsHeight: Int? = nil,
                borderHash: [UInt8] = [], regions: [CanvasRegion] = [],
                borderVisible: Bool? = nil) {
        self.kind = kind
        self.windowId = windowId
        self.windowFrame = windowFrame
        self.normalizedRect = normalizedRect
        let wUnits = max(1, unitsWidth)
        self.unitsWidth = wUnits
        if let h = unitsHeight, h > 0 {
            self.unitsHeight = h
        } else {
            let sw = max(1e-6, normalizedRect.width * max(1.0, windowFrame.width))
            let sh = max(1e-6, normalizedRect.height * max(1.0, windowFrame.height))
            self.unitsHeight = max(1, Int((Double(wUnits) * sh / sw).rounded()))
        }
        self.borderHash = borderHash
        self.regions = regions
        self.borderVisible = borderVisible ?? (kind != .viewport)
    }

    /// Screen-point rectangle of this canvas inside `liveWindowFrame` (defaults to recorded `windowFrame`).
    public func screenRect(in liveWindowFrame: ScreenRect? = nil) -> ScreenRect {
        let wf = liveWindowFrame ?? windowFrame
        return ScreenRect(
            x: wf.x + normalizedRect.x * wf.width,
            y: wf.y + normalizedRect.y * wf.height,
            width: normalizedRect.width * wf.width,
            height: normalizedRect.height * wf.height
        )
    }

    /// Screen-point rectangle using the recorded `windowFrame`.
    public var screenRect: ScreenRect { screenRect(in: nil) }

    /// Default `StrokeGeometry` viewBox (`0, 0, unitsWidth, unitsHeight`).
    public var defaultViewBox: ScreenRect {
        ScreenRect(x: 0, y: 0, width: Double(unitsWidth), height: Double(unitsHeight))
    }

    /// Converts canvas-normalized `(u, v)` (`0..1`) to window-normalized `(x, y)` (`0..1`).
    public func windowNormalized(fromCanvas uv: ScreenPoint) -> ScreenPoint {
        ScreenPoint(
            x: normalizedRect.x + uv.x * normalizedRect.width,
            y: normalizedRect.y + uv.y * normalizedRect.height
        )
    }

    /// Converts a canvas-normalized rectangle (`0..1`) to a window-normalized rectangle (`0..1`).
    public func windowNormalized(fromCanvasRect rect: ScreenRect) -> ScreenRect {
        ScreenRect(
            x: normalizedRect.x + rect.x * normalizedRect.width,
            y: normalizedRect.y + rect.y * normalizedRect.height,
            width: rect.width * normalizedRect.width,
            height: rect.height * normalizedRect.height
        )
    }

    /// Converts window-normalized `(x, y)` (`0..1`) to canvas-normalized `(u, v)` (`0..1`).
    public func canvasNormalized(fromWindowNormalized xy: ScreenPoint) -> ScreenPoint {
        let w = max(1e-9, normalizedRect.width)
        let h = max(1e-9, normalizedRect.height)
        return ScreenPoint(
            x: (xy.x - normalizedRect.x) / w,
            y: (xy.y - normalizedRect.y) / h
        )
    }

    /// Converts a window-normalized rectangle (`0..1`) to a canvas-normalized rectangle (`0..1`).
    public func canvasNormalized(fromWindowNormalizedRect rect: ScreenRect) -> ScreenRect {
        let w = max(1e-9, normalizedRect.width)
        let h = max(1e-9, normalizedRect.height)
        return ScreenRect(
            x: (rect.x - normalizedRect.x) / w,
            y: (rect.y - normalizedRect.y) / h,
            width: rect.width / w,
            height: rect.height / h
        )
    }

    /// Converts canvas-normalized `(u, v)` (`0..1`) directly to screen coordinates.
    public func screenPoint(fromCanvas uv: ScreenPoint, in liveWindowFrame: ScreenRect? = nil) -> ScreenPoint {
        let sr = screenRect(in: liveWindowFrame)
        return ScreenPoint(x: sr.x + uv.x * sr.width, y: sr.y + uv.y * sr.height)
    }

    /// Converts a screen-point position back to canvas-normalized `(u, v)` (`0..1`).
    public func canvasNormalized(fromScreen point: ScreenPoint, in liveWindowFrame: ScreenRect? = nil) -> ScreenPoint {
        let sr = screenRect(in: liveWindowFrame)
        let w = max(1e-9, sr.width)
        let h = max(1e-9, sr.height)
        return ScreenPoint(x: (point.x - sr.x) / w, y: (point.y - sr.y) / h)
    }

    /// Converts canvas logical units `(0..unitsWidth, 0..unitsHeight)` to screen coordinates.
    public func screenPoint(fromUnits p: ScreenPoint, in liveWindowFrame: ScreenRect? = nil) -> ScreenPoint {
        let uv = ScreenPoint(x: p.x / Double(max(1, unitsWidth)), y: p.y / Double(max(1, unitsHeight)))
        return screenPoint(fromCanvas: uv, in: liveWindowFrame)
    }

    /// Converts canvas-normalized `(u, v)` (`0..1`) to logical canvas units `(0..unitsWidth, 0..unitsHeight)`.
    public func unitsPoint(fromCanvas uv: ScreenPoint) -> ScreenPoint {
        ScreenPoint(x: uv.x * Double(unitsWidth), y: uv.y * Double(unitsHeight))
    }

    /// Looks up a region by id (e.g. `"r1"`), case-insensitively.
    public func region(_ id: String) -> CanvasRegion? {
        let target = id.lowercased()
        return regions.first { $0.id.lowercased() == target }
    }
}

/// Read-only advisory result of `analyzeCanvasTopology` (distance-transform regions, lineart gap leaks, and optional flood-fill preview).
public struct CanvasTopologyResult: Codable, Hashable, Sendable {
    public var regions: [CanvasRegion]
    public var gaps: [CanvasGap]
    public var previewEnclosed: Bool?
    public var previewLeaksTo: String?
    public var previewAreaFraction: Double?
    public var previewSeed: ScreenPoint?
    public var previewGapIds: [String]

    public init(regions: [CanvasRegion] = [], gaps: [CanvasGap] = [],
                previewEnclosed: Bool? = nil, previewLeaksTo: String? = nil,
                previewAreaFraction: Double? = nil, previewSeed: ScreenPoint? = nil,
                previewGapIds: [String] = []) {
        self.regions = regions
        self.gaps = gaps
        self.previewEnclosed = previewEnclosed
        self.previewLeaksTo = previewLeaksTo
        self.previewAreaFraction = previewAreaFraction
        self.previewSeed = previewSeed
        self.previewGapIds = previewGapIds
    }
}

/// General-purpose native visual geometry summary of a canvas/drawing viewport (normalized to window `0..1`).
public struct CanvasScene: Codable, Hashable, Sendable {
    public var windowId: UInt32?
    public var windowFrame: ScreenRect?
    /// Detected main canvas viewport normalized to the window (`0..1`).
    public var viewport: ScreenRect
    /// Dominant canvas background color formatted as `"#RRGGBB"`.
    public var backgroundRGB: String
    /// Tight bounding box of non-background ink normalized to the window (`0..1`), nil when blank.
    public var inkBounds: ScreenRect?
    /// Largest blank rectangular regions available for placing new artwork (normalized to window `0..1`).
    public var openSpaces: [ScreenRect]
    /// Detected closed regions with interior seed points (`r1..rK`).
    public var regions: [CanvasRegion]
    public var durationMs: Double

    public init(windowId: UInt32? = nil, windowFrame: ScreenRect? = nil, viewport: ScreenRect,
                backgroundRGB: String, inkBounds: ScreenRect? = nil, openSpaces: [ScreenRect] = [],
                regions: [CanvasRegion] = [], durationMs: Double = 0) {
        self.windowId = windowId
        self.windowFrame = windowFrame
        self.viewport = viewport
        self.backgroundRGB = backgroundRGB
        self.inkBounds = inkBounds
        self.openSpaces = openSpaces
        self.regions = regions
        self.durationMs = durationMs
    }
}

public typealias WindowPlacement = WindowInfo.Placement

/// Lightweight live window-state check (~1–2 ms via WindowServer + batched AX app header) used as Fence 1
/// for target-scoped snapshot reuse without running a full `AXSnapshotter.walk`.
public struct WindowHeaderCheck: Sendable, Hashable {
    public struct WindowEntry: Sendable, Hashable {
        public var windowId: UInt32?
        public var frame: ScreenRect?
        public var isFocused: Bool
        public var isMain: Bool
        public var isDialogOrSheet: Bool
        public var placement: WindowPlacement?

        public init(windowId: UInt32? = nil, frame: ScreenRect? = nil, isFocused: Bool = false,
                    isMain: Bool = false, isDialogOrSheet: Bool = false, placement: WindowPlacement? = nil) {
            self.windowId = windowId
            self.frame = frame
            self.isFocused = isFocused
            self.isMain = isMain
            self.isDialogOrSheet = isDialogOrSheet
            self.placement = placement
        }
    }

    public var windows: [WindowEntry]
    /// True if the app currently shows a dialog, attached `AXSheet`, or blocking/unlisted popover window.
    public var hasDialogOrSheet: Bool
    /// Live `windowId` of the focused window (nil if none or unknown).
    public var focusedWindowId: UInt32?
    /// Live `windowId` of the main window (nil if none or unknown).
    public var mainWindowId: UInt32?

    public init(windows: [WindowEntry], hasDialogOrSheet: Bool = false,
                focusedWindowId: UInt32? = nil, mainWindowId: UInt32? = nil) {
        self.windows = windows
        self.hasDialogOrSheet = hasDialogOrSheet
        self.focusedWindowId = focusedWindowId
        self.mainWindowId = mainWindowId
    }
}

/// Zero-API-key structural & perceptual comparison between a live screen crop and a local reference image.
public struct VisualComparison: Codable, Hashable, Sendable {
    public struct RegionError: Codable, Hashable, Sendable {
        public var name: String
        public var deltaE: Double

        public init(name: String, deltaE: Double) {
            self.name = name
            self.deltaE = deltaE
        }
    }

    /// Composite visual fidelity score in `0...1` (`0.45*ssim + 0.35*edgeF1 + 0.20*colorSimilarity`).
    public var score: Double
    /// Block-averaged luminance SSIM in `0...1`.
    public var ssim: Double
    /// Sobel edge-structure F1 overlap in `0...1` (with ±1 px tolerance).
    public var edgeF1: Double
    /// Mean CIELAB ΔE2000 perceptual color error across the `3×3` grid.
    public var meanDeltaE: Double
    /// Top misaligned regions from the `3×3` grid sorted by descending `deltaE`.
    public var worstRegions: [RegionError]

    public init(score: Double, ssim: Double, edgeF1: Double, meanDeltaE: Double, worstRegions: [RegionError] = []) {
        self.score = score
        self.ssim = ssim
        self.edgeF1 = edgeF1
        self.meanDeltaE = meanDeltaE
        self.worstRegions = worstRegions
    }

    public var summaryLine: String {
        let base = String(format: "compare: score=%.2f ssim=%.2f edge_f1=%.2f dE=%.1f", score, ssim, edgeF1, meanDeltaE)
        guard !worstRegions.isEmpty else { return base }
        let worst = worstRegions.prefix(3).map { r in
            String(format: "%@(dE=%.1f)", r.name, r.deltaE)
        }.joined(separator: ", ")
        return "\(base) worst=[\(worst)]"
    }
}
