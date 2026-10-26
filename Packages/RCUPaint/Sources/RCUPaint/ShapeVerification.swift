import Foundation

extension RGBAImage {
    /// A centred, opaque disc on a transparent background: a pixel is inside when its centre is within `radius`.
    public static func filledDisc(width: Int, height: Int, radius: Double, color: SRGB8) -> RGBAImage {
        var image = RGBAImage(width: width, height: height)
        let cx = Double(width) / 2, cy = Double(height) / 2
        for y in 0..<height { for x in 0..<width {
            let dx = Double(x) + 0.5 - cx, dy = Double(y) + 0.5 - cy
            if dx * dx + dy * dy <= radius * radius { image.set(x: x, y: y, color: color) }
        } }
        return image
    }
}

/// Thresholds for reproducing a single-colour shape on a transparent background. Shape and colour use the
/// foreground mask; transparency and stray paint are judged on their own, so a correct shape cannot hide an
/// opaque background or paint in another colour.
public struct ShapeThresholds: Codable, Sendable, Equatable {
    public var minIoU = 0.95
    /// RGB L1 distance under which an opaque pixel counts as the expected colour.
    public var maskColorDistance = 60
    /// Per-channel tolerance of an exact-colour pixel.
    public var exactChannelTolerance = 12
    /// Share of overlapping pixels that must be the exact colour.
    public var minColorMatch = 0.9
    /// A background pixel is occupied from this alpha on (about 10% opacity).
    public var occupiedAlpha: UInt8 = 26
    /// Pixels this close (Chebyshev distance) to the target shape are its edge, not background.
    public var edgeBand = 2
    /// Share of background pixels that may be occupied.
    public var maxBackgroundOccupancy = 0.02
    /// Opaque pixels in other colours, as a share of the target shape's area.
    public var maxStrayPaint = 0.01

    public init() {}

    public var dictionary: [String: Double] {
        ["minIoU": minIoU, "maskColorDistance": Double(maskColorDistance), "exactChannelTolerance": Double(exactChannelTolerance),
         "minColorMatch": minColorMatch, "occupiedAlpha": Double(occupiedAlpha), "edgeBand": Double(edgeBand),
         "maxBackgroundOccupancy": maxBackgroundOccupancy, "maxStrayPaint": maxStrayPaint]
    }
}

public struct ShapeMetrics: Codable, Sendable, Equatable {
    public var iou: Double
    public var colorMatch: Double
    public var foregroundPixels: Int
    public var backgroundPixels: Int
    public var occupiedBackgroundPixels: Int
    public var backgroundOccupancy: Double
    public var meanBackgroundAlpha: Double
    public var strayPixels: Int
    public var strayShare: Double

    public var dictionary: [String: Double] {
        ["iou": iou, "colorMatch": colorMatch, "foregroundPixels": Double(foregroundPixels), "backgroundPixels": Double(backgroundPixels),
         "occupiedBackgroundPixels": Double(occupiedBackgroundPixels), "backgroundOccupancy": backgroundOccupancy,
         "meanBackgroundAlpha": meanBackgroundAlpha, "strayPixels": Double(strayPixels), "strayShare": strayShare]
    }
}

public struct ShapeReport: Codable, Sendable, Equatable {
    public var metrics: ShapeMetrics?
    public var issues: [String]
    public var passed: Bool { issues.isEmpty }
}

public enum ShapeVerifier {
    /// Judges a flattened result against a target whose opaque pixels are the shape.
    public static func check(result: RGBAImage, target: RGBAImage, color: SRGB8, thresholds: ShapeThresholds = .init()) -> ShapeReport {
        guard result.width == target.width, result.height == target.height else {
            return ShapeReport(metrics: nil, issues: ["document is \(result.width)×\(result.height)"])
        }
        let w = target.width, h = target.height, t = thresholds
        let expected = (Int(color.r), Int(color.g), Int(color.b))
        let shape = (0..<(w * h)).map { target.pixels[$0 * 4 + 3] > 127 }
        let near = dilated(shape, width: w, height: h, radius: t.edgeBand)

        var inter = 0, union = 0, exact = 0, foreground = 0, background = 0, occupied = 0, stray = 0
        var alphaSum = 0
        for i in 0..<(w * h) {
            let p = i * 4
            let alpha = result.pixels[p + 3]
            let d = (abs(Int(result.pixels[p]) - expected.0), abs(Int(result.pixels[p + 1]) - expected.1), abs(Int(result.pixels[p + 2]) - expected.2))
            let opaque = alpha > 127
            let matches = opaque && d.0 + d.1 + d.2 < t.maskColorDistance
            if shape[i] { foreground += 1 }
            if shape[i] && matches { inter += 1 }
            if shape[i] || matches { union += 1 }
            if shape[i], opaque, d.0 < t.exactChannelTolerance, d.1 < t.exactChannelTolerance, d.2 < t.exactChannelTolerance { exact += 1 }
            if opaque && !matches { stray += 1 }
            if !near[i] {
                background += 1
                alphaSum += Int(alpha)
                if alpha >= t.occupiedAlpha { occupied += 1 }
            }
        }
        let m = ShapeMetrics(iou: Double(inter) / Double(max(union, 1)), colorMatch: inter == 0 ? 0 : Double(exact) / Double(inter),
                             foregroundPixels: foreground, backgroundPixels: background, occupiedBackgroundPixels: occupied,
                             backgroundOccupancy: Double(occupied) / Double(max(background, 1)),
                             meanBackgroundAlpha: Double(alphaSum) / Double(max(background, 1)),
                             strayPixels: stray, strayShare: Double(stray) / Double(max(foreground, 1)))
        var issues: [String] = []
        if m.iou < t.minIoU { issues.append(String(format: "shape IoU %.3f < %.2f", m.iou, t.minIoU)) }
        if m.colorMatch < t.minColorMatch { issues.append("the shape's colour is not \(color.hex)") }
        if m.backgroundOccupancy > t.maxBackgroundOccupancy {
            issues.append(String(format: "the background is not transparent: %.1f%% of it is painted (alpha ≥ %d), mean alpha %.0f",
                                 m.backgroundOccupancy * 100, Int(t.occupiedAlpha), m.meanBackgroundAlpha))
        }
        if m.strayShare > t.maxStrayPaint {
            issues.append(String(format: "%d px of paint in other colours (%.1f%% of the shape's area)", m.strayPixels, m.strayShare * 100))
        }
        return ShapeReport(metrics: m, issues: issues)
    }

    /// Judges a saved Krita document: its flattened `mergedimage.png`, its size and its layer types. A missing file is
    /// an issue; an unreadable one throws.
    public static func verifyDocument(at url: URL, target: RGBAImage, color: SRGB8, thresholds: ShapeThresholds = .init()) throws -> ShapeReport {
        guard FileManager.default.fileExists(atPath: url.path) else { return ShapeReport(metrics: nil, issues: ["\(url.path) does not exist"]) }
        let doc = try KraDocument.open(url)
        let merged = try doc.mergedImage()
        var report = check(result: merged, target: target, color: color, thresholds: thresholds)
        guard report.metrics != nil else { return report }
        if doc.layers.contains(where: { $0.nodeType == "filelayer" || $0.nodeType == "clonelayer" }) { report.issues.append("file or clone layer") }
        return report
    }

    private static func dilated(_ mask: [Bool], width: Int, height: Int, radius: Int) -> [Bool] {
        guard radius > 0 else { return mask }
        var rows = mask
        for y in 0..<height { for x in 0..<width where !mask[y * width + x] {
            rows[y * width + x] = (max(0, x - radius)...min(width - 1, x + radius)).contains { mask[y * width + $0] }
        } }
        var out = rows
        for y in 0..<height { for x in 0..<width where !rows[y * width + x] {
            out[y * width + x] = (max(0, y - radius)...min(height - 1, y + radius)).contains { rows[$0 * width + x] }
        } }
        return out
    }
}
