import Foundation

public enum CanvasOrientation: String, Codable, Sendable, CaseIterable {
    case identity
    case flippedHorizontally
    case flippedVertically
    case rotated180
}

/// Maps image pixels to screen points for a canvas shown at a uniform scale.
public struct CanvasMapping: Codable, Sendable, Equatable {
    public var imageWidth: Int
    public var imageHeight: Int
    /// Screen point of the top-left corner of the displayed image rectangle.
    public var origin: Point
    public var pointsPerPixel: Double
    public var orientation: CanvasOrientation
    /// |sx − sy| / mean(sx, sy) of the measured bounds (0 for a perfectly uniform scale).
    public var aspectError: Double

    public init(imageWidth: Int, imageHeight: Int, origin: Point, pointsPerPixel: Double,
                orientation: CanvasOrientation = .identity, aspectError: Double = 0) {
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.origin = origin
        self.pointsPerPixel = pointsPerPixel
        self.orientation = orientation
        self.aspectError = aspectError
    }

    private func oriented(_ p: Point) -> Point {
        let w = Double(imageWidth), h = Double(imageHeight)
        switch orientation {
        case .identity: return p
        case .flippedHorizontally: return Point(w - p.x, p.y)
        case .flippedVertically: return Point(p.x, h - p.y)
        case .rotated180: return Point(w - p.x, h - p.y)
        }
    }

    public func toScreen(_ p: Point) -> Point {
        let q = oriented(p)
        return Point(origin.x + q.x * pointsPerPixel, origin.y + q.y * pointsPerPixel)
    }

    /// Inverse of `toScreen` (every orientation here is an involution).
    public func toImage(_ screen: Point) -> Point {
        oriented(Point((screen.x - origin.x) / pointsPerPixel, (screen.y - origin.y) / pointsPerPixel))
    }

    /// The executor lattice for an unflipped canvas.
    public var screenGrid: ScreenGrid { ScreenGrid(pointsPerPixel: pointsPerPixel, originX: origin.x, originY: origin.y) }
}

public enum CalibrationMath {
    /// Bounding rectangle (screen points) of where two same-size captures differ, with sub-pixel edges estimated
    /// from the partial change of the outermost changed rows and columns.
    /// - Parameters:
    ///   - pixelsPerPoint: capture pixels per screen point (2 on Retina).
    ///   - captureOrigin: screen point of the capture's top-left corner.
    ///   - threshold: minimum per-channel difference counted as changed.
    public static func changedBounds(before: RGBAImage, after: RGBAImage, pixelsPerPoint: Double,
                                     captureOrigin: Point = .zero, threshold: Int = 24) -> Rect? {
        guard before.width == after.width, before.height == after.height else { return nil }
        let w = before.width, h = before.height
        var magnitude = [Float](repeating: 0, count: w * h)
        var rowCounts = [Int](repeating: 0, count: h), columnCounts = [Int](repeating: 0, count: w)
        for i in 0..<(w * h) {
            var m = 0
            for c in 0..<3 { m = max(m, abs(Int(before.pixels[i * 4 + c]) - Int(after.pixels[i * 4 + c]))) }
            magnitude[i] = Float(m)
            if m > threshold {
                rowCounts[i / w] += 1
                columnCounts[i % w] += 1
            }
        }
        // Ignore sparse noise: a row/column must hold a meaningful share of the changed extent.
        let minRow = max(2, (columnCounts.filter { $0 > 0 }.count) / 50)
        let minColumn = max(2, (rowCounts.filter { $0 > 0 }.count) / 50)
        guard let y0 = rowCounts.firstIndex(where: { $0 >= minRow }), let y1 = rowCounts.lastIndex(where: { $0 >= minRow }),
              let x0 = columnCounts.firstIndex(where: { $0 >= minColumn }),
              let x1 = columnCounts.lastIndex(where: { $0 >= minColumn }) else { return nil }
        var interior: [Float] = []
        if x1 - x0 > 4 && y1 - y0 > 4 {
            for y in (y0 + 2)...(y1 - 2) {
                for x in (x0 + 2)...(x1 - 2) { interior.append(magnitude[y * w + x]) }
            }
        }
        interior.sort()
        let full = interior.isEmpty ? Float(255) : max(1, interior[interior.count / 2])
        func coverage(_ samples: [Float]) -> Double {
            guard !samples.isEmpty else { return 1 }
            return samples.reduce(0) { $0 + Double(min(1, $1 / full)) } / Double(samples.count)
        }
        let rows = (y1 - y0 > 4) ? Array((y0 + 2)...(y1 - 2)) : Array(y0...y1)
        let columns = (x1 - x0 > 4) ? Array((x0 + 2)...(x1 - 2)) : Array(x0...x1)
        let left = Double(x0) + 1 - coverage(rows.map { magnitude[$0 * w + x0] })
        let right = Double(x1) + coverage(rows.map { magnitude[$0 * w + x1] })
        let top = Double(y0) + 1 - coverage(columns.map { magnitude[y0 * w + $0] })
        let bottom = Double(y1) + coverage(columns.map { magnitude[y1 * w + $0] })
        return Rect(x: captureOrigin.x + left / pixelsPerPoint, y: captureOrigin.y + top / pixelsPerPoint,
                    width: (right - left) / pixelsPerPoint, height: (bottom - top) / pixelsPerPoint)
    }

    /// Mapping implied by a full-canvas probe whose changed bounds cover the whole image.
    public static func mapping(changedBounds bounds: Rect, imageWidth: Int, imageHeight: Int,
                               orientation: CanvasOrientation = .identity) -> CanvasMapping {
        let sx = bounds.width / Double(imageWidth), sy = bounds.height / Double(imageHeight)
        let scale = (sx + sy) / 2
        return CanvasMapping(imageWidth: imageWidth, imageHeight: imageHeight, origin: Point(bounds.x, bounds.y),
                             pointsPerPixel: scale, orientation: orientation, aspectError: abs(sx - sy) / scale)
    }

    /// Centroid (screen points) of capture pixels matching `color` within `tolerance` per channel.
    public static func centroid(of color: SRGB8, in capture: RGBAImage, pixelsPerPoint: Double,
                                captureOrigin: Point = .zero, tolerance: Int = 12) -> Point? {
        var sx = 0.0, sy = 0.0, count = 0.0
        for y in 0..<capture.height {
            for x in 0..<capture.width {
                let c = capture.color(x: x, y: y)
                if abs(Int(c.r) - Int(color.r)) <= tolerance && abs(Int(c.g) - Int(color.g)) <= tolerance
                    && abs(Int(c.b) - Int(color.b)) <= tolerance {
                    sx += Double(x) + 0.5
                    sy += Double(y) + 0.5
                    count += 1
                }
            }
        }
        guard count > 0 else { return nil }
        return Point(captureOrigin.x + sx / count / pixelsPerPoint, captureOrigin.y + sy / count / pixelsPerPoint)
    }

    /// Picks the orientation under which a probe painted at `probeImagePoint` would appear nearest to where it
    /// was observed on screen.
    public static func orientation(probeImagePoint: Point, observedScreenPoint: Point, bounds: Rect,
                                   imageWidth: Int, imageHeight: Int) -> CanvasOrientation {
        CanvasOrientation.allCases.min { a, b in
            let ma = mapping(changedBounds: bounds, imageWidth: imageWidth, imageHeight: imageHeight, orientation: a)
            let mb = mapping(changedBounds: bounds, imageWidth: imageWidth, imageHeight: imageHeight, orientation: b)
            return ma.toScreen(probeImagePoint).distance(to: observedScreenPoint)
                < mb.toScreen(probeImagePoint).distance(to: observedScreenPoint)
        }!
    }
}
