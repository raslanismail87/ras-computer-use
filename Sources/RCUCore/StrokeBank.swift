import Foundation

/// A single decomposed stroke in normalized `0...1` reference coordinates,
/// optionally carrying per-point pressure derived from distance-transform stroke width.
public struct DecomposedStroke: Codable, Hashable, Sendable {
    /// Polyline sample points in normalized `0...1` image space (top-left origin).
    public var points: [ScreenPoint]
    /// Optional per-point stylus pressure in `0.15...1.0` (1:1 with `points`).
    public var pressures: [Double]?
    /// Compact SVG path string (`M ... C ... [Z]`) in `0...1000 × 0...H` viewBox units.
    public var svgPath: String
    /// Whether the stroke forms a closed loop.
    public var closed: Bool

    public init(
        points: [ScreenPoint],
        pressures: [Double]? = nil,
        svgPath: String = "",
        closed: Bool = false
    ) {
        self.points = points
        self.pressures = pressures
        self.svgPath = svgPath
        self.closed = closed
    }
}

/// One quantized perceptual color layer from a decomposed reference image,
/// ordered back-to-front by area so flood-fills / base coats can paint cleanly.
public struct DecomposedColorLayer: Codable, Hashable, Sendable {
    /// 1-based layer index (`layer_1`, `layer_2`, ...).
    public var index: Int
    /// Uppercase sRGB hex string (`#RRGGBB`).
    public var hex: String
    /// Fraction of total image pixels belonging to this color layer (`0...1`).
    public var areaFraction: Double
    /// Deepest interior flood-fill seed points in normalized `0...1` image space
    /// (from Felzenszwalb-Huttenlocher Euclidean Distance Transform).
    public var seeds: [ScreenPoint]
    /// Maximum interior clearance radius in pixels at the working decomposition resolution.
    public var clearancePx: Double
    /// Boundary strokes outlining the regions of this color layer.
    public var strokes: [DecomposedStroke]

    public init(
        index: Int,
        hex: String,
        areaFraction: Double,
        seeds: [ScreenPoint],
        clearancePx: Double,
        strokes: [DecomposedStroke]
    ) {
        self.index = index
        self.hex = hex
        self.areaFraction = areaFraction
        self.seeds = seeds
        self.clearancePx = clearancePx
        self.strokes = strokes
    }
}

/// Complete decomposed representation of a reference image stored in `StrokeBank`.
public struct DecomposedReference: Codable, Hashable, Sendable {
    /// Assigned bank identifier (e.g. `"ref1"`).
    public var id: String
    /// Original image pixel width.
    public var width: Int
    /// Original image pixel height.
    public var height: Int
    /// Decomposition mode (`"lineart"` or `"contours"`).
    public var mode: String
    /// Extracted ink/outline strokes in normalized `0...1` space.
    public var inkStrokes: [DecomposedStroke]
    /// Back-to-front perceptual color layers with interior DT fill seeds.
    public var layers: [DecomposedColorLayer]
    /// Compact ~350-token text manifest summarizing strokes, layers, colors, and seeds.
    public var manifest: String

    public init(
        id: String,
        width: Int,
        height: Int,
        mode: String,
        inkStrokes: [DecomposedStroke],
        layers: [DecomposedColorLayer],
        manifest: String = ""
    ) {
        self.id = id
        self.width = width
        self.height = height
        self.mode = mode
        self.inkStrokes = inkStrokes
        self.layers = layers
        self.manifest = manifest.isEmpty
            ? Self.buildManifest(
                id: id,
                width: width,
                height: height,
                mode: mode,
                inkStrokes: inkStrokes,
                layers: layers
            )
            : manifest
    }

    /// Builds a compact manifest (~350 tokens or fewer) summarizing the decomposed reference
    /// without echoing raw SVG/point geometry back through the host model.
    public static func buildManifest(
        id: String,
        width: Int,
        height: Int,
        mode: String,
        inkStrokes: [DecomposedStroke],
        layers: [DecomposedColorLayer]
    ) -> String {
        let tag = id.isEmpty ? "ref0" : id
        var lines: [String] = []
        lines.append("\(tag) (\(width)x\(height), mode=\(mode))")

        if inkStrokes.isEmpty {
            lines.append("ink: $\(tag):ink (0 strokes)")
        } else {
            let sampleEnd = min(inkStrokes.count - 1, 15)
            let closedCount = inkStrokes.filter(\.closed).count
            let pressureTag = inkStrokes.contains { $0.pressures != nil } ? ", pressure=dt" : ""
            lines.append(
                "ink: $\(tag):ink (\(inkStrokes.count) strokes, \(closedCount) closed\(pressureTag); slice $\(tag):ink[0..\(sampleEnd)])"
            )
        }

        if layers.isEmpty {
            lines.append("layers: 0")
        } else {
            lines.append("layers (back-to-front, \(layers.count) colors):")
            for layer in layers.prefix(16) {
                let pct = String(format: "%.1f%%", layer.areaFraction * 100.0)
                let clr = Int(layer.clearancePx.rounded())
                let seedStrs = layer.seeds.prefix(3).map { s in
                    String(format: "canvas@(%.3f,%.3f)", s.x, s.y)
                }
                let moreSeeds = layer.seeds.count > 3 ? "+\(layer.seeds.count - 3)" : ""
                let seedsPart = seedStrs.isEmpty
                    ? "none"
                    : "[\(seedStrs.joined(separator: ", "))]\(moreSeeds)"
                lines.append(
                    "  $\(tag):layer_\(layer.index) \(layer.hex) area=\(pct) clearance=\(clr)px strokes=\(layer.strokes.count) seeds=\(seedsPart) ($\(tag):layer_\(layer.index):fill, $\(tag):layer_\(layer.index):seeds)"
                )
            }
            if layers.count > 16 {
                lines.append("  ... +\(layers.count - 16) more layers")
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// Session-scoped, thread-safe bank of decomposed reference geometry (`$ref1:ink`, `$ref1:layer_2`, ...).
/// Stores purely geometric data (points, pressures, SVG paths, seed coordinates) — never commands or executable text.
public final class StrokeBank: @unchecked Sendable {
    public static let shared = StrokeBank()
    /// Task-local override allowing isolated sessions (e.g. `RCU.app` XPC clients) to expand `foreach` seed tokens
    /// against their own `StrokeBank` rather than the process-wide `shared` instance.
    @TaskLocal public static var current: StrokeBank?
    public static var active: StrokeBank { current ?? shared }

    /// Maximum number of decomposed references retained in RAM before evicting the oldest entry.
    public let maxEntries: Int

    private let lock = NSLock()
    private var nextId: Int = 1
    private var order: [String] = []
    private var entries: [String: DecomposedReference] = [:]

    public init(maxEntries: Int = 8) {
        self.maxEntries = max(1, maxEntries)
    }

    /// Number of currently stored references.
    public var count: Int {
        lock.withLock { entries.count }
    }

    /// Stores `ref`, assigns the next `refN` identifier, updates its manifest with that identifier,
    /// evicts the oldest entry if the bank exceeds `maxEntries`, and returns the assigned id.
    @discardableResult
    public func store(_ ref: DecomposedReference) -> String {
        lock.withLock {
            let assignedId = "ref\(nextId)"
            nextId += 1

            var stored = ref
            stored.id = assignedId
            stored.manifest = DecomposedReference.buildManifest(
                id: assignedId,
                width: stored.width,
                height: stored.height,
                mode: stored.mode,
                inkStrokes: stored.inkStrokes,
                layers: stored.layers
            )

            entries[assignedId] = stored
            order.append(assignedId)

            while order.count > maxEntries {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
            return assignedId
        }
    }

    /// Returns the stored `DecomposedReference` for an id such as `"ref1"` (or `"$ref1"`).
    public func get(_ id: String) -> DecomposedReference? {
        let key = id.hasPrefix("$") ? String(id.dropFirst()) : id
        return lock.withLock { entries[key] }
    }

    /// Clears all stored references and resets the bank.
    public func removeAll() {
        lock.withLock {
            entries.removeAll()
            order.removeAll()
        }
    }

    /// Quick syntactic check for whether a string looks like a `$refN:...` bank token.
    public static func isStrokeToken(_ token: String) -> Bool {
        parseToken(token) != nil
    }

    /// Whether `token` explicitly requests closed-shape area fill (`$refN:layer_k:fill[...]`).
    public static func isLayerFillToken(_ token: String) -> Bool {
        guard let parsed = parseToken(token) else { return false }
        if case .layerFill = parsed.target { return true }
        return false
    }

    /// Resolves a stroke token (`$ref1:ink`, `$ref1:ink[0..15]`, `$ref1:layer_2`, `$ref1:layer_2:fill`, `$ref1:layer_2[0..4]`)
    /// into its purely geometric `[DecomposedStroke]` array. Returns `nil` for invalid syntax,
    /// unknown/evicted refs, `:seeds` tokens, or out-of-range slices.
    public func resolve(_ token: String) -> [DecomposedStroke]? {
        guard let parsed = Self.parseToken(token) else { return nil }
        return lock.withLock {
            guard let ref = entries[parsed.refId] else { return nil }
            let source: [DecomposedStroke]
            switch parsed.target {
            case .ink:
                source = ref.inkStrokes
            case .layer(let layerIndex), .layerFill(let layerIndex):
                guard let layer = ref.layers.first(where: { $0.index == layerIndex }) else {
                    return nil
                }
                source = layer.strokes
            case .layerSeeds:
                return nil
            }

            guard let slice = parsed.slice else {
                return source
            }
            guard !source.isEmpty, slice.start >= 0, slice.start <= slice.end, slice.start < source.count else {
                return nil
            }
            let clampedEnd = min(slice.end, source.count - 1)
            return Array(source[slice.start...clampedEnd])
        }
    }

    /// Resolves a seed token (`$ref1:layer_k:seeds`) into its normalized `0...1` interior seed points.
    /// Returns `nil` for non-seed tokens, invalid syntax, or unknown/evicted refs/layers.
    public func seeds(for token: String) -> [ScreenPoint]? {
        guard let parsed = Self.parseToken(token), parsed.slice == nil else { return nil }
        guard case .layerSeeds(let layerIndex) = parsed.target else { return nil }
        return lock.withLock {
            guard let ref = entries[parsed.refId],
                  let layer = ref.layers.first(where: { $0.index == layerIndex }) else {
                return nil
            }
            return layer.seeds
        }
    }

    // MARK: - Strict Token Parser

    private enum TokenTarget: Equatable {
        case ink
        case layer(Int)
        case layerFill(Int)
        case layerSeeds(Int)
    }

    private struct SliceRange: Equatable {
        let start: Int
        let end: Int
    }

    private struct ParsedToken: Equatable {
        let refId: String
        let target: TokenTarget
        let slice: SliceRange?
    }

    private static func parseToken(_ raw: String) -> ParsedToken? {
        // Strict grammar: no leading/trailing whitespace or arbitrary text.
        //   $ref<digits>:ink
        //   $ref<digits>:ink[<digits>..<digits>]  (also accepts ... or single [<digits>])
        //   $ref<digits>:layer_<digits>
        //   $ref<digits>:layer_<digits>[<digits>..<digits>]
        //   $ref<digits>:layer_<digits>:seeds
        guard raw.hasPrefix("$ref") else { return nil }
        let afterPrefix = raw.dropFirst(4)
        guard let colonIdx = afterPrefix.firstIndex(of: ":") else { return nil }

        let idDigits = afterPrefix[..<colonIdx]
        guard !idDigits.isEmpty, idDigits.allSatisfy(\.isASCII), idDigits.allSatisfy(\.isNumber) else {
            return nil
        }
        let refId = "ref\(idDigits)"
        let rest = afterPrefix[afterPrefix.index(after: colonIdx)...]
        guard !rest.isEmpty else { return nil }

        if rest == "ink" {
            return ParsedToken(refId: refId, target: .ink, slice: nil)
        }
        if rest.hasPrefix("ink[") {
            guard let slice = parseSlice(rest.dropFirst(3)) else { return nil }
            return ParsedToken(refId: refId, target: .ink, slice: slice)
        }

        if rest.hasPrefix("layer_") {
            let afterLayer = rest.dropFirst(6)
            if afterLayer.hasSuffix(":seeds") {
                let numPart = afterLayer.dropLast(6)
                guard let idx = parsePositiveOrZeroInt(numPart) else { return nil }
                return ParsedToken(refId: refId, target: .layerSeeds(idx), slice: nil)
            }
            if let fillRange = afterLayer.range(of: ":fill") {
                let numPart = afterLayer[..<fillRange.lowerBound]
                let suffix = afterLayer[fillRange.upperBound...]
                guard let idx = parsePositiveOrZeroInt(numPart) else { return nil }
                if suffix.isEmpty {
                    return ParsedToken(refId: refId, target: .layerFill(idx), slice: nil)
                }
                if suffix.first == "[", let slice = parseSlice(suffix) {
                    return ParsedToken(refId: refId, target: .layerFill(idx), slice: slice)
                }
                return nil
            }
            if let bracketIdx = afterLayer.firstIndex(of: "[") {
                let numPart = afterLayer[..<bracketIdx]
                guard let idx = parsePositiveOrZeroInt(numPart),
                      let slice = parseSlice(afterLayer[bracketIdx...]) else {
                    return nil
                }
                return ParsedToken(refId: refId, target: .layer(idx), slice: slice)
            }
            guard let idx = parsePositiveOrZeroInt(afterLayer) else { return nil }
            return ParsedToken(refId: refId, target: .layer(idx), slice: nil)
        }

        return nil
    }

    private static func parsePositiveOrZeroInt(_ s: Substring) -> Int? {
        guard !s.isEmpty, s.allSatisfy(\.isASCII), s.allSatisfy(\.isNumber) else { return nil }
        return Int(s)
    }

    private static func parseSlice(_ bracketed: Substring) -> SliceRange? {
        guard bracketed.first == "[", bracketed.last == "]" else { return nil }
        let inner = bracketed.dropFirst().dropLast()
        guard !inner.isEmpty else { return nil }

        // Support `[a..b]`, `[a...b]`, or single index `[k]`.
        if let dots = inner.range(of: "...") {
            let lhs = inner[..<dots.lowerBound]
            let rhs = inner[dots.upperBound...]
            guard let a = parsePositiveOrZeroInt(lhs), let b = parsePositiveOrZeroInt(rhs), a <= b else {
                return nil
            }
            return SliceRange(start: a, end: b)
        }
        if let dots = inner.range(of: "..") {
            let lhs = inner[..<dots.lowerBound]
            let rhs = inner[dots.upperBound...]
            guard let a = parsePositiveOrZeroInt(lhs), let b = parsePositiveOrZeroInt(rhs), a <= b else {
                return nil
            }
            return SliceRange(start: a, end: b)
        }
        guard let k = parsePositiveOrZeroInt(inner) else { return nil }
        return SliceRange(start: k, end: k)
    }
}
