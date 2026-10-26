import Foundation

public struct ScoreThresholds: Codable, Sendable, Equatable {
    public var ssim = 0.97
    public var meanDeltaE = 3.0
    public var iou = 0.99
    public var minNamedLayers = 8

    public init(ssim: Double = 0.97, meanDeltaE: Double = 3.0, iou: Double = 0.99, minNamedLayers: Int = 8) {
        self.ssim = ssim
        self.meanDeltaE = meanDeltaE
        self.iou = iou
        self.minNamedLayers = minNamedLayers
    }
}

public struct MetricCheck: Codable, Sendable, Equatable {
    public var name: String
    public var value: Double
    public var threshold: Double
    /// "≥" or "≤".
    public var comparison: String
    public var passed: Bool
}

public struct LayerReport: Codable, Sendable, Equatable {
    public var name: String
    public var nodeType: String
    public var visible: Bool
    public var named: Bool
    public var nonEmpty: Bool

    public init(name: String, nodeType: String, visible: Bool, named: Bool, nonEmpty: Bool) {
        self.name = name
        self.nodeType = nodeType
        self.visible = visible
        self.named = named
        self.nonEmpty = nonEmpty
    }

    /// Counts toward the layer requirement: a visible, non-empty paint layer with a non-default name.
    public var counts: Bool { nodeType == "paintlayer" && visible && named && nonEmpty }
}

public struct ScoreReport: Codable, Sendable, Equatable {
    public var metrics: QualityMetrics
    public var checks: [MetricCheck]
    public var layers: [LayerReport]
    public var namedNonEmptyPaintLayers: Int
    public var integrityIssues: [IntegrityIssue]
    public var passed: Bool
}

public enum BenchScore {
    /// Scores a saved document: metrics of `mergedimage.png` against the reference, the layer requirement and
    /// integrity checks.
    public static func score(document: KraDocument, reference: RGBAImage, thresholds: ScoreThresholds = .init(),
                             referencePath: String? = nil, recentDocuments: [String] = [],
                             lineMask: BitMask? = nil) throws -> ScoreReport {
        let merged = try document.mergedImage()
        let mask = lineMask ?? LineArt.darkMask(of: reference)
        let metrics = Metrics.compare(result: merged, reference: reference, lineMask: mask)
        let layers = document.layers.map { layer in
            LayerReport(name: layer.name, nodeType: layer.nodeType, visible: layer.visible,
                        named: !isDefaultLayerName(layer.name), nonEmpty: (try? document.isNonEmpty(layer)) ?? false)
        }
        let issues = Integrity.check(document: document, reference: reference, referencePath: referencePath,
                                     recentDocuments: recentDocuments)
        return evaluate(metrics: metrics, layers: layers, integrityIssues: issues, thresholds: thresholds)
    }

    /// Pure pass/fail evaluation (pass means ≥ for SSIM/IoU/layers and ≤ for ΔE; no integrity issues).
    public static func evaluate(metrics: QualityMetrics, layers: [LayerReport], integrityIssues: [IntegrityIssue],
                                thresholds: ScoreThresholds = .init()) -> ScoreReport {
        let count = layers.filter(\.counts).count
        let checks = [
            MetricCheck(name: "ssim", value: metrics.ssim, threshold: thresholds.ssim, comparison: "≥",
                        passed: metrics.ssim >= thresholds.ssim),
            MetricCheck(name: "meanDeltaE", value: metrics.meanDeltaE, threshold: thresholds.meanDeltaE,
                        comparison: "≤", passed: metrics.meanDeltaE <= thresholds.meanDeltaE),
            MetricCheck(name: "iou", value: metrics.iou, threshold: thresholds.iou, comparison: "≥",
                        passed: metrics.iou >= thresholds.iou),
            MetricCheck(name: "namedNonEmptyPaintLayers", value: Double(count),
                        threshold: Double(thresholds.minNamedLayers), comparison: "≥",
                        passed: count >= thresholds.minNamedLayers),
        ]
        return ScoreReport(metrics: metrics, checks: checks, layers: layers, namedNonEmptyPaintLayers: count,
                           integrityIssues: integrityIssues,
                           passed: checks.allSatisfy(\.passed) && integrityIssues.isEmpty)
    }

    /// Krita's automatic names ("Paint Layer 3", "Background", localised variants) do not count as named.
    public static func isDefaultLayerName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return true }
        let pattern = #"^(paint layer|layer|ebene|malebene|calque|calque de peinture|capa|capa de pintura|livello|"# +
            #"livello di disegno|background|hintergrund|arrière-plan|fondo|sfondo)( \d+)?( copy| kopie)?$"#
        return trimmed.lowercased().range(of: pattern, options: .regularExpression) != nil
    }
}
