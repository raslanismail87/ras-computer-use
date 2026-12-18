import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import RCUCore
@testable import RCUMac

@Suite struct Wave4VisualComparisonStageTests {
    @Test func strokeResidualUsesAlignedCleanDiffBeforeOverlays() throws {
        let before = makeSolidCapturedImage(width: 120, height: 50, r: 255, g: 255, b: 255)
        var after = makeSolidCapturedImage(width: 240, height: 100, r: 255, g: 255, b: 255, scale: 2)
        fillTestRect(&after.pixels, width: 240, height: 100, x0: 20, y0: 46, x1: 220, y1: 54, r: 0, g: 0, b: 0)
        let measurement = ActCapture.StrokeMeasurement(points: [ScreenPoint(x: 10, y: 25), ScreenPoint(x: 110, y: 25)], multiple: false)
        _ = try VisualDiffEngine.computeVisualDiff(before: before, after: after, windowFrame: before.frame,
                                                   canvasFrame: nil, mode: .diff, measurement: measurement)
        let residual = try #require(measurement.residual)
        #expect(residual.status == .measured && residual.coverage == 1)
        measurement.record(before: before, after: before)
        #expect(measurement.residual == residual)
    }

    @Test func matchedTopRightROIAndMirroredPreview() throws {
        var pixels = makeTestRGBA(width: 128, height: 96, r: 0, g: 0, b: 255)
        fillTestRect(&pixels, width: 128, height: 96, x0: 64, y0: 0, x1: 96, y1: 48, r: 255, g: 0, b: 0)
        fillTestRect(&pixels, width: 128, height: 96, x0: 96, y0: 0, x1: 128, y1: 48, r: 0, g: 255, b: 0)
        fillTestRect(&pixels, width: 128, height: 96, x0: 0, y0: 48, x1: 64, y1: 96, r: 255, g: 255, b: 0)
        fillTestRect(&pixels, width: 128, height: 96, x0: 64, y0: 48, x1: 128, y1: 96, r: 0, g: 0, b: 0)
        let reference = makeTestCGImage(width: 128, height: 96, rgba: pixels)
        var livePixels = makeTestRGBA(width: 64, height: 48, r: 255, g: 0, b: 0)
        fillTestRect(&livePixels, width: 64, height: 48, x0: 32, y0: 0, x1: 64, y1: 48, r: 0, g: 255, b: 0)
        let live = makeTestCGImage(width: 64, height: 48, rgba: livePixels)
        let roi = ScreenRect(x: 0.5, y: 0, width: 0.5, height: 0.5)
        let result = try VisionPerception.compareMatched(live: live, reference: reference, referenceROI: roi,
                                                         grid: true, flipHorizontal: true)
        #expect(result.comparison.ssim > 0.99 && result.comparison.meanDeltaE < 0.1)
        #expect(result.comparison.score > VisionPerception.compareImages(live: live, reference: reference).score)
        let jpeg = try #require(result.jpeg)
        let src = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let strip = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(strip.width == 2 * live.width + 2 && strip.height == live.height)
        let rgba = VisionPerception.resampleRGBA8(strip, width: strip.width, height: strip.height)
        for offset in [0, 66] {
            #expect(rgba[(8 + offset) * 4 + 1] > 220)
            #expect(rgba[(56 + offset) * 4] > 220)
        }
    }

    @Test func stageShowsOnlyPostedDrawSamplesAndFadesFromLift() async throws {
        let points = (0..<10).map { ScreenPoint(x: Double($0 + 1), y: 20) }
        let stroke = Stroke(points: points, pressures: points.map { $0.x / 10 })
        let events = Mutex<[(StageEvent.StrokePhase, ScreenPoint, Double?, CGEventType?)]>([])
        let last = Mutex<CGEventType?>(nil)
        let poster = EventPoster(sink: { event, _ in last.withLock { $0 = event.type } })
        poster.strokeFloorMicros = 0
        try await poster.run { input in
            try input.draw([stroke], pacingMicros: 0, modifiers: [], target: .hid, onStrokeEvent: { phase, point, pressure in
                events.withLock { $0.append((phase, point, pressure, last.withLock { $0 })) }
            })
        }
        let delivered = events.withLock { $0 }
        #expect(delivered.count == 11)
        var trails: [StageController.ActiveTrail] = []
        for (i, event) in delivered.enumerated() {
            let (phase, point, pressure, posted) = event
            #expect(posted == (i == 0 ? .leftMouseDown : i == 10 ? .leftMouseUp : .leftMouseDragged))
            StageController.ActiveTrail.update(&trails, generation: 1, phase: phase, point: CGPoint(x: point.x, y: point.y),
                                               pressure: pressure, background: false, now: Double(i))
            #expect(trails.last?.points.count == min(10, i + 1))
            if i == 2 {
                #expect(trails.last?.pressures == [0.1, 0.2, 0.3])
                #expect(trails.last?.snapshot(at: 3).alpha == 1)
            }
        }
        #expect(trails.last?.snapshot(at: 10.4).alpha ?? 0 > 0)
        #expect(trails.last?.snapshot(at: 10.86).alpha == 0)
    }

    @Test func stageClickFollowsGlideAndPostedDown() async throws {
        let events = Mutex<[CGEventType]>([])
        let poster = EventPoster(sink: { event, _ in events.withLock { $0.append(event.type) } })
        poster.humanGlideEnabled = true
        poster.strokeFloorMicros = 1
        let from = ScreenPoint(x: 5, y: 10), to = ScreenPoint(x: 400, y: 10)
        poster.currentCursor = { from }
        try await poster.run { input in
            try input.click(to, button: .left, count: 1, modifiers: [], target: .hid, targetSize: 8, onDown: {
                events.withLock { $0.append(.null) }
            })
        }
        let logged = events.withLock { $0 }
        #expect(Array(logged.suffix(3)) == [.leftMouseDown, .null, .leftMouseUp])
        #expect(logged.filter { $0 == .mouseMoved }.count == EventPoster.glidePoints(from: from, to: to, seed: 31, targetSize: 8).count)
    }
}
