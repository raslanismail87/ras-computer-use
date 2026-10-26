import CoreGraphics
import Foundation
import Testing
@testable import RCUPaint

/// A capture of a gray canvas, optionally with an anti-aliased filled rectangle (capture pixels).
func capture(width: Int, height: Int, rect: CGRect?, color: SRGB8 = SRGB8(30, 160, 90)) -> RGBAImage {
    var data = [UInt8](repeating: 0, count: width * height * 4)
    data.withUnsafeMutableBytes { buffer in
        let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(Simulator.cgColor(SRGB8(128, 128, 128)))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let rect {
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(Simulator.cgColor(color))
            context.fill(rect)
        }
    }
    return RGBAImage(width: width, height: height, pixels: RGBAImage.unpremultiplied(data))
}

@Suite struct CalibrationTests {
    @Test func changedBoundsHaveSubPixelEdges() throws {
        let rect = CGRect(x: 20.3, y: 15.6, width: 101.5, height: 60.25)
        let before = capture(width: 160, height: 100, rect: nil), after = capture(width: 160, height: 100, rect: rect)
        let bounds = try #require(CalibrationMath.changedBounds(before: before, after: after, pixelsPerPoint: 2,
                                                                captureOrigin: Point(100, 50)))
        #expect(abs(bounds.x - (100 + 20.3 / 2)) < 0.05)
        #expect(abs(bounds.y - (50 + 15.6 / 2)) < 0.05)
        #expect(abs(bounds.width - 101.5 / 2) < 0.08)
        #expect(abs(bounds.height - 60.25 / 2) < 0.08)
        #expect(CalibrationMath.changedBounds(before: before, after: before, pixelsPerPoint: 2) == nil)

        let mapping = CalibrationMath.mapping(changedBounds: bounds, imageWidth: 203, imageHeight: 120)
        #expect(abs(mapping.pointsPerPixel - 0.25) < 0.001)
        #expect(mapping.aspectError < 0.01)
        let p = Point(37.25, 81.5)
        let back = mapping.toImage(mapping.toScreen(p))
        #expect(abs(back.x - p.x) < 1e-9 && abs(back.y - p.y) < 1e-9)
    }

    @Test func centroidAndOrientation() throws {
        let probe = capture(width: 100, height: 80, rect: CGRect(x: 10, y: 20, width: 10, height: 6), color: SRGB8(250, 0, 250))
        let center = try #require(CalibrationMath.centroid(of: SRGB8(250, 0, 250), in: probe, pixelsPerPoint: 2))
        #expect(abs(center.x - 7.5) < 0.01 && abs(center.y - 11.5) < 0.01)
        #expect(CalibrationMath.centroid(of: SRGB8(1, 2, 3), in: probe, pixelsPerPoint: 2) == nil)

        let bounds = Rect(x: 100, y: 50, width: 200, height: 100)
        for orientation in CanvasOrientation.allCases {
            let mapping = CalibrationMath.mapping(changedBounds: bounds, imageWidth: 400, imageHeight: 200,
                                                  orientation: orientation)
            let observed = mapping.toScreen(Point(20, 20))
            #expect(CalibrationMath.orientation(probeImagePoint: Point(20, 20), observedScreenPoint: observed,
                                                bounds: bounds, imageWidth: 400, imageHeight: 200) == orientation)
            let q = Point(123.4, 56.7)
            let back = mapping.toImage(mapping.toScreen(q))
            #expect(abs(back.x - q.x) < 1e-9 && abs(back.y - q.y) < 1e-9)
        }
        let flipped = CanvasMapping(imageWidth: 400, imageHeight: 200, origin: Point(100, 50), pointsPerPixel: 0.5,
                                    orientation: .flippedHorizontally)
        #expect(flipped.toScreen(Point(0, 0)) == Point(300, 50))
        #expect(CanvasMapping(imageWidth: 10, imageHeight: 10, origin: Point(3, 4), pointsPerPixel: 2).screenGrid
                == ScreenGrid(pointsPerPixel: 2, originX: 3, originY: 4))
    }
}

@Suite struct ResidualTests {
    @Test func findsMissingStrokeAndMapsItBack() throws {
        let plan = samplePlan()
        let expected = Simulator.render(plan: plan)
        var damaged = plan
        damaged.layers[1].strokes.removeAll()
        let actual = Simulator.render(plan: damaged)
        let blobs = ResidualAnalysis.errorBlobs(expected: expected, actual: actual, deltaEThreshold: 10, minArea: 12)
        #expect(!blobs.isEmpty)
        let largest = try #require(blobs.first)
        #expect(largest.meanDeltaE > 30)
        #expect(abs(largest.centroid.x - 60) < 3)
        #expect(largest.mask.count == largest.area)
        let repaint = ResidualAnalysis.strokesToRepaint(blobs: blobs, plan: plan)
        #expect(repaint.contains { $0.layer == 1 && $0.stroke == 0 })
        #expect(repaint.max { $0.pixels < $1.pixels }?.layer == 1)
        #expect(ResidualAnalysis.errorBlobs(expected: expected, actual: expected).isEmpty)
        let encoded = try JSONDecoder().decode(ErrorBlob.self, from: JSONEncoder().encode(largest))
        #expect(encoded == largest)
    }
}
