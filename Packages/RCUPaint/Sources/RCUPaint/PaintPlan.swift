import Foundation

/// Execution cost model for the GUI executor (seconds).
public struct OperationCostWeights: Codable, Sendable, Equatable {
    /// Move, press and release around each drag.
    public var perStroke: Double = 0.025
    /// Each drag point: macOS coalesces synthetic drags to one per display refresh (120 Hz).
    public var perPoint: Double = 0.0084
    public var sizeChange: Double = 1.0
    public var colorChange: Double = 1.0
    /// Switching between the brush and pen presets.
    public var toolChange: Double = 1.0
    /// Creating, naming and selecting a layer.
    public var layerSetup: Double = 2.0
    /// Panning the viewport to another tile when painting zoomed in.
    public var tileChange: Double = 1.5
    /// Re-selecting an existing layer (tile-major execution revisits layers).
    public var layerSwitch: Double = 0.5

    public init() {}
}

public struct QualityTargets: Codable, Sendable, Equatable {
    public var ssim: Double = 0.975
    public var meanDeltaE: Double = 2.5
    public var iou: Double = 0.995

    public init(ssim: Double = 0.975, meanDeltaE: Double = 2.5, iou: Double = 0.995) {
        self.ssim = ssim
        self.meanDeltaE = meanDeltaE
        self.iou = iou
    }

    public func isMet(by metrics: QualityMetrics) -> Bool {
        metrics.ssim >= ssim && metrics.meanDeltaE <= meanDeltaE && metrics.iou >= iou
    }

    /// Targets tightened by a safety margin.
    public func tightened(by margin: QualityTargets) -> QualityTargets {
        QualityTargets(ssim: ssim + margin.ssim, meanDeltaE: meanDeltaE - margin.meanDeltaE, iou: iou + margin.iou)
    }
}

public struct PaintPlanOptions: Codable, Sendable, Equatable {
    public var minColors = 12
    public var maxColors = 32
    /// Smallest K whose fitted mean CIEDE2000 is at or below this is chosen.
    public var targetMeanDeltaE = 2.0
    /// Forces K (skips the search) when set.
    public var fixedColorCount: Int?
    /// Components smaller than this (px) merge into a neighbour.
    public var minArea = 12
    /// Specks differing from every neighbour by more than this CIEDE2000 are kept (e.g. eye highlights)…
    public var salientDeltaE = 15.0
    /// …when they have at least this many pixels.
    public var salientMinPixels = 4
    public var lineArt = LineArtOptions()
    public var brush = BrushOptions()
    public var minLayers = 8
    /// Labels below this probability (or "other") fall back to colour names.
    public var labelProbabilityThreshold = 0.6
    public var costWeights = OperationCostWeights()
    public var targets = QualityTargets()
    /// Extra headroom the tuner demands on top of `targets` when picking the cheapest candidate.
    public var tuningMargin = QualityTargets(ssim: 0.001, meanDeltaE: 0.1, iou: 0.0005)
    /// When set, stroke points are snapped to this executor lattice and predictions include the rounding.
    public var grid: ScreenGrid?
    /// Sweep colour counts and speck sizes and keep the cheapest plan meeting `targets`.
    public var tune = true
    /// Longest side of the thumbnails handed to the region labeler.
    public var labelerImageMaxSide = 384

    public init() {}

    public var thinHalfWidth: Double {
        get { lineArt.thinHalfWidth }
        set { lineArt.thinHalfWidth = newValue }
    }

    public var strokeSimplifyTolerance: Double {
        get { lineArt.simplifyTolerance }
        set { lineArt.simplifyTolerance = newValue }
    }

    /// Edge-ring RDP tolerance for brush paths.
    public var simplifyTolerance: Double {
        get { brush.edgeTolerance }
        set { brush.edgeTolerance = newValue }
    }

    public var strokeWidthBuckets: ClosedRange<Int> {
        get { lineArt.widthBuckets }
        set { lineArt.widthBuckets = newValue }
    }
}

public enum LayerKind: String, Codable, Sendable {
    /// Flat colour regions painted with the brush.
    case region
    /// Thin line art painted with the pen.
    case line
}

/// One drag: an opaque, hard-edged, round-cap/round-join stroke through image-space points.
public struct PaintStroke: Codable, Sendable, Equatable {
    public var color: Int
    /// Diameter in image pixels.
    public var width: Double
    public var points: [Point]
    public var role: StrokeRole

    public init(color: Int, width: Double, points: [Point], role: StrokeRole) {
        self.color = color
        self.width = width
        self.points = points
        self.role = role
    }

    public var length: Double { Polyline.length(points) }
}

public struct PaintLayer: Codable, Sendable, Equatable {
    public var name: String
    public var kind: LayerKind
    /// Bottom-to-top painting order within the layer.
    public var strokes: [PaintStroke]

    public init(name: String, kind: LayerKind, strokes: [PaintStroke]) {
        self.name = name
        self.kind = kind
        self.strokes = strokes
    }
}

public struct PaletteEntry: Codable, Sendable, Equatable {
    public var color: SRGB8
    public var hex: String
    public var name: String

    public init(color: SRGB8, name: String) {
        self.color = color
        hex = color.hex
        self.name = name
    }
}

public struct PlanStats: Codable, Sendable, Equatable {
    public var layers = 0
    public var strokes = 0
    public var lineStrokes = 0
    public var brushStrokes = 0
    public var points = 0
    public var pathLength = 0.0
    public var sizeChanges = 0
    public var colorChanges = 0
    public var toolChanges = 0
    /// Stroke count per role and per width (keys are the width formatted with up to two decimals).
    public var strokesByRole: [String: Int] = [:]
    public var strokesByWidth: [String: Int] = [:]
    public var estimatedSeconds = 0.0

    public init() {}
}

public struct PaintPlan: Codable, Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var palette: [PaletteEntry]
    /// Bottom to top.
    public var layers: [PaintLayer]
    public var stats: PlanStats

    public init(width: Int, height: Int, palette: [PaletteEntry], layers: [PaintLayer],
                weights: OperationCostWeights = .init()) {
        self.width = width
        self.height = height
        self.palette = palette
        self.layers = layers
        stats = PlanStats()
        stats = computeStats(weights: weights)
    }

    /// Counts strokes, points, path length and state changes in execution order (state carries across layers).
    public func computeStats(weights: OperationCostWeights = .init()) -> PlanStats {
        var stats = PlanStats()
        stats.layers = layers.count
        var color: Int?, width: Double?, tool: LayerKind?
        for layer in layers {
            for stroke in layer.strokes {
                stats.strokes += 1
                if layer.kind == .line { stats.lineStrokes += 1 } else { stats.brushStrokes += 1 }
                stats.points += stroke.points.count
                stats.pathLength += stroke.length
                if color != stroke.color { stats.colorChanges += 1 }
                if width != stroke.width { stats.sizeChanges += 1 }
                if tool != layer.kind { stats.toolChanges += 1 }
                color = stroke.color
                width = stroke.width
                tool = layer.kind
                stats.strokesByRole[stroke.role.rawValue, default: 0] += 1
                stats.strokesByWidth[Self.widthKey(stroke.width), default: 0] += 1
            }
        }
        stats.estimatedSeconds = Double(stats.strokes) * weights.perStroke + Double(stats.points) * weights.perPoint
            + Double(stats.sizeChanges) * weights.sizeChange + Double(stats.colorChanges) * weights.colorChange
            + Double(stats.toolChanges) * weights.toolChange + Double(stats.layers) * weights.layerSetup
        return stats
    }

    static func widthKey(_ width: Double) -> String {
        String(format: "%g", (width * 100).rounded() / 100)
    }

    /// Plan with every stroke point snapped to the executor lattice.
    public func snapped(to grid: ScreenGrid, weights: OperationCostWeights = .init()) -> PaintPlan {
        var copy = self
        for l in copy.layers.indices {
            for s in copy.layers[l].strokes.indices {
                copy.layers[l].strokes[s].points = grid.snap(copy.layers[l].strokes[s].points)
            }
        }
        copy.stats = copy.computeStats(weights: weights)
        return copy
    }

    /// Indices of layers that contain at least one stroke.
    public var nonEmptyLayerIndices: [Int] { layers.indices.filter { !layers[$0].strokes.isEmpty } }
}
