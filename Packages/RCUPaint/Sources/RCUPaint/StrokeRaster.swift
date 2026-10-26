import CoreGraphics
import Foundation

/// CoreGraphics drawing of round-cap, round-join strokes in image coordinates (y down).
enum StrokeRaster {
    static func configure(_ context: CGContext, height: Int, originX: Double = 0, originY: Double = 0,
                          antialias: Bool = true) {
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.translateBy(x: CGFloat(-originX), y: CGFloat(-originY))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setShouldAntialias(antialias)
        context.setAllowsAntialiasing(antialias)
    }

    /// Strokes `points` with the context's current stroke/fill colour; a degenerate path becomes a round dot.
    static func draw(_ points: [Point], width: Double, in context: CGContext) {
        guard let first = points.first else { return }
        if points.allSatisfy({ $0 == first }) {
            let r = width / 2
            context.fillEllipse(in: CGRect(x: first.x - r, y: first.y - r, width: width, height: width))
            return
        }
        context.setLineWidth(CGFloat(width))
        context.beginPath()
        context.move(to: CGPoint(x: first.x, y: first.y))
        for p in points.dropFirst() { context.addLine(to: CGPoint(x: p.x, y: p.y)) }
        context.strokePath()
    }
}

/// An 8-bit coverage raster over a window of the image, accumulated by drawing strokes in white.
final class CoverageCanvas {
    let width: Int
    let height: Int
    let originX: Int
    let originY: Int
    private let context: CGContext

    init(width: Int, height: Int, originX: Int, originY: Int) {
        self.width = width
        self.height = height
        self.originX = originX
        self.originY = originY
        context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        StrokeRaster.configure(context, height: height, originX: Double(originX), originY: Double(originY))
        context.setStrokeColor(gray: 1, alpha: 1)
        context.setFillColor(gray: 1, alpha: 1)
    }

    func draw(_ points: [Point], width strokeWidth: Double) {
        StrokeRaster.draw(points, width: strokeWidth, in: context)
    }

    /// Coverage (0–255) per local pixel, row-major.
    func values() -> [UInt8] {
        let rowBytes = context.bytesPerRow
        let base = context.data!.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width { out[y * width + x] = base[y * rowBytes + x] }
        }
        return out
    }
}
