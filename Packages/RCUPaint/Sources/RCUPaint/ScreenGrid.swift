import Foundation

/// The executor's input lattice: a stroke point `p` (image px) is delivered at screen point `round(o + p·s)`,
/// which lands back in image space at `(round(o + p·s) − o) / s`.
public struct ScreenGrid: Codable, Sendable, Equatable {
    /// Screen points per image pixel (canvas zoom × display scale).
    public var pointsPerPixel: Double
    /// Screen point (in points) of image coordinate (0, 0).
    public var originX: Double
    public var originY: Double

    public init(pointsPerPixel: Double, originX: Double = 0, originY: Double = 0) {
        precondition(pointsPerPixel > 0, "scale must be positive")
        self.pointsPerPixel = pointsPerPixel
        self.originX = originX
        self.originY = originY
    }

    /// Image-space size of one screen point.
    public var pixelsPerPoint: Double { 1 / pointsPerPixel }

    public func toScreen(_ p: Point) -> Point {
        Point(originX + p.x * pointsPerPixel, originY + p.y * pointsPerPixel)
    }

    public func toImage(_ screen: Point) -> Point {
        Point((screen.x - originX) / pointsPerPixel, (screen.y - originY) / pointsPerPixel)
    }

    /// The whole screen point the executor will actually send for image point `p`.
    public func screenPoint(_ p: Point) -> Point {
        let s = toScreen(p)
        return Point(s.x.rounded(), s.y.rounded())
    }

    /// Image-space position after rounding to whole screen points.
    public func snap(_ p: Point) -> Point { toImage(screenPoint(p)) }

    /// Snaps a path and drops consecutive duplicates (a single point is kept for dots).
    public func snap(_ points: [Point]) -> [Point] {
        var result: [Point] = []
        result.reserveCapacity(points.count)
        for p in points {
            let q = snap(p)
            if result.last != q { result.append(q) }
        }
        return result
    }
}
