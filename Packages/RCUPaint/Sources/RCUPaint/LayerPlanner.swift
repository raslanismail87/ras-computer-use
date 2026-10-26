import Foundation

/// One palette colour as presented to a region labeler.
public struct ColorGroupInfo: Sendable {
    public var index: Int
    public var color: SRGB8
    public var pixelCount: Int
    public var bounds: PixelRect
    /// PNG of the downscaled reference with this group shown in full colour and everything else dimmed.
    public var highlightPNG: Data

    public init(index: Int, color: SRGB8, pixelCount: Int, bounds: PixelRect, highlightPNG: Data) {
        self.index = index
        self.color = color
        self.pixelCount = pixelCount
        self.bounds = bounds
        self.highlightPNG = highlightPNG
    }
}

public struct RegionLabel: Codable, Sendable, Equatable {
    public var index: Int
    public var label: String
    public var probability: Double

    public init(index: Int, label: String, probability: Double) {
        self.index = index
        self.label = label
        self.probability = probability
    }
}

/// Names colour groups semantically (typically backed by a vision model).
public protocol RegionLabeler: Sendable {
    func label(groups: [ColorGroupInfo], thumbnailPNG: Data, taxonomy: [String]) async throws -> [RegionLabel]
}

public enum PartTaxonomy {
    public static let standard = [
        "hair", "skin", "face", "eyes", "eye whites", "mouth", "cheeks/blush", "shirt/top", "sleeves",
        "dress/skirt", "pants", "shoes", "socks", "gloves", "hat", "collar", "accessory", "bell/metal",
        "animal fur", "animal ears", "hooves/feet", "tail", "plant/grass", "leaves", "flower", "sky", "ground",
        "background", "shadow", "highlight", "line art", "other",
    ]
}

/// Offline labeler: every group is named after its colour family.
public struct ColorNameLabeler: RegionLabeler {
    public init() {}

    public func label(groups: [ColorGroupInfo], thumbnailPNG: Data, taxonomy: [String]) async throws -> [RegionLabel] {
        groups.map { RegionLabel(index: $0.index, label: ColorNamer.name($0.color), probability: 1) }
    }
}

public enum ColorNamer {
    /// A short colour-family name such as "Pink", "Dark Brown" or "Light Gray".
    public static func name(_ color: SRGB8) -> String {
        let lab = ColorMath.lab(color)
        let chroma = hypot(lab.a, lab.b)
        var hue = atan2(lab.b, lab.a) * 180 / .pi
        if hue < 0 { hue += 360 }
        if chroma < 8 {
            switch lab.L {
            case 92...: return "White"
            case 72..<92: return "Light Gray"
            case 45..<72: return "Gray"
            case 22..<45: return "Dark Gray"
            default: return "Black"
            }
        }
        let base: String
        var allowPrefix = true
        switch hue {
        case 22..<42: base = lab.L < 35 ? "Maroon" : "Red"
        case 42..<75:
            if lab.L < 50 { base = "Brown" } else if chroma < 42 { base = "Peach"; allowPrefix = lab.L < 60 } else { base = "Orange" }
        case 75..<105:
            if lab.L < 50 { base = "Brown" } else if chroma < 30 { base = "Beige"; allowPrefix = false } else { base = "Yellow" }
        case 105..<165: base = "Green"
        case 165..<230: base = "Teal"
        case 230..<300: base = "Blue"
        case 300..<335: base = "Purple"
        default: base = lab.L < 40 ? "Crimson" : "Pink"
        }
        guard allowPrefix else { return base }
        if lab.L < 32 { return "Dark " + base }
        if lab.L > 82 { return "Light " + base }
        return base
    }
}

/// Flat layers bottom to top (line art is added on top separately) with groups in painting order.
public struct LayerAssignment: Sendable, Equatable {
    public struct Layer: Sendable, Equatable {
        public var name: String
        public var groups: [Int]
        public var isSemantic: Bool
    }

    public var layers: [Layer]

    /// Layer index per group.
    public var layerOfGroup: [Int: Int] {
        var map: [Int: Int] = [:]
        for (l, layer) in layers.enumerated() {
            for g in layer.groups { map[g] = l }
        }
        return map
    }
}

public enum LayerPlanner {
    /// Containment of colour `content` inside a hole of a component of colour `owner`; weight ≈ hole perimeter.
    public struct HoleRelation: Sendable, Equatable {
        public var owner: Int
        public var contentMask: UInt64
        public var weight: Double

        public init(owner: Int, contentMask: UInt64, weight: Double) {
            self.owner = owner
            self.contentMask = contentMask
            self.weight = weight
        }
    }

    /// Merges groups by label (falling back to colour names), guarantees `minFlatLayers` by splitting large
    /// multi-colour layers by colour family, and orders layers and groups so containers paint before contents.
    public static func plan(colors: [SRGB8], pixelCounts: [Int], labels: [RegionLabel], holes: [HoleRelation],
                            minFlatLayers: Int, probabilityThreshold: Double = 0.6) -> LayerAssignment {
        let byIndex = Dictionary(labels.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        var keys: [String] = []
        var layers: [LayerAssignment.Layer] = []
        for g in colors.indices where pixelCounts[g] > 0 {
            let label = byIndex[g]
            let trimmed = label?.label.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let semantic = (label?.probability ?? 0) >= probabilityThreshold && !trimmed.isEmpty
                && trimmed.lowercased() != "other"
            let key = semantic ? "s:" + trimmed.lowercased() : "c:" + ColorNamer.name(colors[g])
            if let existing = keys.firstIndex(of: key) {
                layers[existing].groups.append(g)
            } else {
                keys.append(key)
                layers.append(.init(name: semantic ? displayName(trimmed) : ColorNamer.name(colors[g]),
                                    groups: [g], isSemantic: semantic))
            }
        }
        disambiguate(&layers)

        while layers.count < minFlatLayers {
            let splittable = layers.indices.filter { layers[$0].groups.count >= 2 }
            guard let index = splittable.max(by: {
                total(layers[$0], pixelCounts) < total(layers[$1], pixelCounts)
            }) else { break }
            let groups = layers[index].groups.sorted { ColorMath.lab(colors[$0]).L < ColorMath.lab(colors[$1]).L }
            var split = 1, gap = -1.0
            for k in 1..<groups.count {
                let d = ColorMath.lab(colors[groups[k]]).L - ColorMath.lab(colors[groups[k - 1]]).L
                if d > gap {
                    gap = d
                    split = k
                }
            }
            let lower = Array(groups[..<split]), upper = Array(groups[split...])
            let (keep, move) = total(lower, pixelCounts) >= total(upper, pixelCounts) ? (lower, upper) : (upper, lower)
            layers[index].groups = keep
            let dominant = move.max { pixelCounts[$0] < pixelCounts[$1] }!
            let familyName = ColorNamer.name(colors[dominant])
            let name = layers[index].isSemantic ? "\(layers[index].name) \(familyName)" : familyName
            layers.insert(.init(name: name, groups: move, isSemantic: layers[index].isSemantic), at: index + 1)
            disambiguate(&layers)
        }

        // Order layers bottom-up, then groups within each layer.
        let masks = layers.map { $0.groups.reduce(UInt64(0)) { $0 | bit($1) } }
        let order = greedyOrder(units: masks, holes: holes) { total(layers[$0], pixelCounts) }
        var ordered = order.map { layers[$0] }
        for l in ordered.indices {
            let groups = ordered[l].groups
            let groupOrder = greedyOrder(units: groups.map(bit), holes: holes) { pixelCounts[groups[$0]] }
            ordered[l].groups = groupOrder.map { groups[$0] }
        }
        return LayerAssignment(layers: ordered)
    }

    static func bit(_ group: Int) -> UInt64 { group < 64 ? 1 << UInt64(group) : 0 }

    static func total(_ layer: LayerAssignment.Layer, _ counts: [Int]) -> Int { total(layer.groups, counts) }
    static func total(_ groups: [Int], _ counts: [Int]) -> Int { groups.reduce(0) { $0 + counts[$1] } }

    static func displayName(_ label: String) -> String {
        label.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    static func disambiguate(_ layers: inout [LayerAssignment.Layer]) {
        var used = Set<String>()
        for i in layers.indices {
            let base = layers[i].name
            var name = base, n = 1
            while used.contains(name.lowercased()) {
                n += 1
                name = "\(base) \(n)"
            }
            used.insert(name.lowercased())
            layers[i].name = name
        }
    }

    /// Greedy bottom-up order: repeatedly place the unit whose colours are least often enclosed by holes of the
    /// remaining units (placing content below its container would force strokes to avoid the hole); ties go to
    /// the larger unit.
    static func greedyOrder(units: [UInt64], holes: [HoleRelation], size: (Int) -> Int) -> [Int] {
        var remaining = Array(units.indices)
        var order: [Int] = []
        let relevant = holes.filter { hole in units.contains { $0 & bit(hole.owner) != 0 } }
        while !remaining.isEmpty {
            var best = remaining[0], bestCost = Double.infinity, bestSize = -1
            for candidate in remaining {
                var cost = 0.0
                for hole in relevant where hole.contentMask & units[candidate] != 0 {
                    let owner = bit(hole.owner)
                    if units[candidate] & owner == 0, remaining.contains(where: { units[$0] & owner != 0 }) {
                        cost += hole.weight
                    }
                }
                let s = size(candidate)
                if cost < bestCost - 1e-9 || (abs(cost - bestCost) <= 1e-9 && s > bestSize) {
                    best = candidate
                    bestCost = cost
                    bestSize = s
                }
            }
            order.append(best)
            remaining.removeAll { $0 == best }
        }
        return order
    }
}
