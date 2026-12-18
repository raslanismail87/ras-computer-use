import Foundation
import Testing
@testable import RCUCore

@Suite struct EndpointSnapTests {
    @Test func smoothEndpointSnapUsesOriginalArcLengthAndPreservesDwell() {
        var points = [0.0, 0, 0.1, 12, 24, 50, 76, 88, 100].map { ScreenPoint(x: $0, y: 20) }
        StrokeGeometry.applySmoothEndpointSnap(&points, start: .init(x: 0, y: 30), end: .init(x: 100, y: 12))
        #expect(points[0].y == 30 && points[1].y == 30)
        #expect(abs(points[2].y - 30) < 0.001)
        #expect(points[3].y == 25)
        #expect(points[4...6].allSatisfy { $0.y == 20 })
        #expect(points[7].y == 16 && points[8].y == 12)
    }

    @Test func smoothEndpointSnapClipsAndLeavesClosedShortAndUnmovedPathsAlone() {
        let f = ScreenRect(x: 0, y: 0, width: 100, height: 100)
        let a = ScreenPoint(x: 0, y: 5), b = ScreenPoint(x: 99, y: 5)
        for original in [[a, b, a], [a, .init(x: 2, y: 5)], [a], []] {
            var points = original
            StrokeGeometry.applySmoothEndpointSnap(&points, start: b, end: a)
            #expect(points == original)
        }
        var points = [a, ScreenPoint(x: 4, y: -3), b]
        let original = points
        StrokeGeometry.applySmoothEndpointSnap(&points, start: a, end: b, clipFrame: f)
        #expect(points == original)
        StrokeGeometry.applySmoothEndpointSnap(&points, start: .init(x: -4, y: -2), end: nil, clipFrame: f)
        #expect(points[0] == .init(x: 0, y: 0) && points[1].y == 0)
    }

    @Test func edgeSnapRejectsCompetingPeaksButAcceptsSingleEdge() {
        func image(right: UInt8) -> CapturedImage {
            var pixels = [UInt8]()
            for _ in 0..<32 {
                for x in 0..<32 {
                    let v: UInt8 = x < 12 ? 0 : (x < 20 ? 255 : right)
                    pixels.append(contentsOf: [v, v, v, 255])
                }
            }
            return CapturedImage(width: 32, height: 32, pixels: pixels, origin: .init(x: 0, y: 0), scale: 1)
        }
        let p = ScreenPoint(x: 16, y: 16)
        #expect(EdgeSnapper.snap(near: p, in: image(right: 0)) == nil)
        #expect(EdgeSnapper.snap(near: p, in: image(right: 20)) == nil)
        #expect(EdgeSnapper.snap(near: p, in: image(right: 255))?.point.x == 12.5)
        #expect(EdgeSnapper.snap(near: p, in: image(right: 180))?.point.x == 12.5)
    }
}
