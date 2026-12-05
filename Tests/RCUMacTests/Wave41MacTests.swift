import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

@Suite struct Wave41MacTests {

    private static func makeCGImage(width: Int, height: Int, rgba: [UInt8]) -> CGImage {
        let data = Data(rgba) as CFData
        let provider = CGDataProvider(data: data)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )!
    }

    private static func makeRGBA(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> [UInt8] {
        var px = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: px.count, by: 4) {
            px[i] = r; px[i + 1] = g; px[i + 2] = b; px[i + 3] = 255
        }
        return px
    }

    private static func fillRect(_ px: inout [UInt8], width w: Int, height h: Int,
                                 x0: Int, y0: Int, x1: Int, y1: Int,
                                 r: UInt8, g: UInt8, b: UInt8) {
        let cx0 = max(0, x0), cy0 = max(0, y0)
        let cx1 = min(w, x1), cy1 = min(h, y1)
        guard cx0 < cx1, cy0 < cy1 else { return }
        for y in cy0..<cy1 {
            let row = y * w
            for x in cx0..<cx1 {
                let i = (row + x) * 4
                px[i] = r; px[i + 1] = g; px[i + 2] = b; px[i + 3] = 255
            }
        }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Bool
        init(_ initial: Bool = false) { _value = initial }
        var value: Bool {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    private final class LockedInt: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Int
        init(_ initial: Int = 0) { _value = initial }
        var value: Int {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
        func inc() { lock.withLock { _value += 1 } }
    }

    // MARK: - 1A. Flush-to-Edge Sheet Detection (Fit View Portrait & Landscape)

    @Test func detectCanvasFrameFindsPortraitSheetFlushToTopAndBottom() {
        let w = 640, h = 480
        // Dark gray pasteboard on left and right; white portrait sheet spans full height y=0..<h.
        var px = Self.makeRGBA(width: w, height: h, r: 120, g: 120, b: 120)
        Self.fillRect(&px, width: w, height: h, x0: 170, y0: 0, x1: 470, y1: h, r: 255, g: 255, b: 255)
        let cg = Self.makeCGImage(width: w, height: h, rgba: px)

        let frame = VisionPerception.detectCanvasFrame(
            cgImage: cg,
            windowId: 41,
            windowFrame: ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        )
        #expect(frame.kind == .sheet)
        #expect(frame.borderVisible == true)
        #expect(abs(frame.normalizedRect.x - (170.0 / 640.0)) < 0.04)
        #expect(abs(frame.normalizedRect.width - (300.0 / 640.0)) < 0.04)
        #expect(frame.normalizedRect.height >= 0.94)
    }

    @Test func detectCanvasFrameFindsLandscapeSheetFlushToLeftAndRight() {
        let w = 640, h = 480
        // Dark pasteboard on top and bottom; white landscape sheet spans full width x=0..<w.
        var px = Self.makeRGBA(width: w, height: h, r: 44, g: 46, b: 50)
        Self.fillRect(&px, width: w, height: h, x0: 0, y0: 96, x1: w, y1: 384, r: 252, g: 252, b: 252)
        let cg = Self.makeCGImage(width: w, height: h, rgba: px)

        let frame = VisionPerception.detectCanvasFrame(
            cgImage: cg,
            windowId: 42,
            windowFrame: ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        )
        #expect(frame.kind == .sheet)
        #expect(frame.borderVisible == true)
        #expect(abs(frame.normalizedRect.y - (96.0 / 480.0)) < 0.04)
        #expect(abs(frame.normalizedRect.height - (288.0 / 480.0)) < 0.04)
        #expect(frame.normalizedRect.width >= 0.94)
    }

    @Test func detectCanvasFrameStillFallsBackToViewportOnUniformBorderlessCanvas() {
        let w = 640, h = 480
        let px = Self.makeRGBA(width: w, height: h, r: 245, g: 245, b: 245)
        let cg = Self.makeCGImage(width: w, height: h, rgba: px)

        let frame = VisionPerception.detectCanvasFrame(
            cgImage: cg,
            windowId: 43,
            windowFrame: ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        )
        #expect(frame.kind == .viewport)
        #expect(frame.borderVisible == false)
    }

    @Test func detectCanvasFrameFindsPaintedSheetBetweenTabAndStatusBars() {
        let w = 640, h = 480
        // Mid-gray pasteboard on left and right, dark top tab bar & bottom status bar spanning full width,
        // and a painted sky-blue + meadow-green portrait illustration inside x=170..470, y=28..452.
        var px = Self.makeRGBA(width: w, height: h, r: 128, g: 128, b: 128)
        Self.fillRect(&px, width: w, height: h, x0: 0, y0: 0, x1: w, y1: 28, r: 56, g: 56, b: 56)
        Self.fillRect(&px, width: w, height: h, x0: 0, y0: 452, x1: w, y1: h, r: 56, g: 56, b: 56)
        Self.fillRect(&px, width: w, height: h, x0: 170, y0: 28, x1: 470, y1: 240, r: 112, g: 199, b: 235)
        Self.fillRect(&px, width: w, height: h, x0: 170, y0: 240, x1: 470, y1: 452, r: 111, g: 177, b: 77)
        let cg = Self.makeCGImage(width: w, height: h, rgba: px)

        let frame = VisionPerception.detectCanvasFrame(
            cgImage: cg,
            windowId: 44,
            windowFrame: ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        )
        #expect(frame.kind == .sheet)
        #expect(frame.borderVisible == true)
        #expect(abs(frame.normalizedRect.x - (170.0 / 640.0)) < 0.04)
        #expect(abs(frame.normalizedRect.width - (300.0 / 640.0)) < 0.04)
        #expect(abs(frame.normalizedRect.y - (28.0 / 480.0)) < 0.04)
        #expect(abs(frame.normalizedRect.height - (424.0 / 480.0)) < 0.05)
    }

    // MARK: - 3. DrawFeedback Start-Dot Stamp vs Dropped Drag

    @Test func drawFeedbackFailsFastWhenStartDotStampsAndTitleDirtiesButDragTailIsUnchanged() {
        let downFired = LockedFlag(false)
        let stroke2Fired = LockedFlag(false)
        let poster = EventPoster(sink: { event, _ in
            if event.type == .leftMouseDown {
                if downFired.value {
                    stroke2Fired.value = true
                } else {
                    downFired.value = true
                }
            }
        }, label: "test.wave41.draw.startdot")
        poster.strokeFloorMicros = 1_000
        poster.modifierHeldByPerson = { false }

        let base = [Float](repeating: 250.0, count: 256)
        var tmpStamped = base
        tmpStamped[128] = 40.0 // Visible ink dot stamped at p0 on leftMouseDown!
        let startStamped = tmpStamped

        let fb = EventPoster.DrawFeedback(
            samplePixels: { downFired.value ? startStamped : base },
            sampleDragTailPixels: { base }, // Zero pixel change along dragged tail!
            uiEventCount: { downFired.value ? 15 : 10 }, // AX events fired by start dot!
            windowTitle: { downFired.value ? "Untitled *" : "Untitled" }, // Title dirtied by start dot!
            postStrokeSettleMs: 30,
            midStrokeCheckMs: 0
        )

        let stroke1 = Stroke(points: [ScreenPoint(x: 100, y: 100), ScreenPoint(x: 220, y: 100), ScreenPoint(x: 340, y: 100)])
        let stroke2 = Stroke(points: [ScreenPoint(x: 100, y: 160), ScreenPoint(x: 340, y: 160)])

        var caughtMessage: String?
        do {
            try poster.draw([stroke1, stroke2], pacingMicros: 1_000, modifiers: [], target: .process(42), windowId: 1, feedback: fb)
        } catch {
            caughtMessage = "\(error)"
        }
        #expect(caughtMessage?.contains("dropped drag") == true)
        #expect(stroke2Fired.value == false)
    }

    @Test func drawFeedbackAllowsWhiteOnWhiteWhenStartAndTailAreUnchangedButTitleDirties() throws {
        let downFired = LockedFlag(false)
        let downCount = LockedInt(0)
        let poster = EventPoster(sink: { event, _ in
            if event.type == .leftMouseDown {
                downFired.value = true
                downCount.inc()
            }
        }, label: "test.wave41.draw.whiteonwhite")
        poster.strokeFloorMicros = 1_000
        poster.modifierHeldByPerson = { false }

        let flat = [Float](repeating: 255.0, count: 256)
        let fb = EventPoster.DrawFeedback(
            samplePixels: { flat },          // Start dot invisible (white-on-white)
            sampleDragTailPixels: { flat },  // Tail invisible (white-on-white)
            uiEventCount: { downFired.value ? 11 : 10 },
            windowTitle: { downFired.value ? "Untitled *" : "Untitled" },
            postStrokeSettleMs: 30,
            midStrokeCheckMs: 0
        )

        let stroke1 = Stroke(points: [ScreenPoint(x: 100, y: 100), ScreenPoint(x: 240, y: 100)])
        let stroke2 = Stroke(points: [ScreenPoint(x: 100, y: 160), ScreenPoint(x: 240, y: 160)])
        try poster.draw([stroke1, stroke2], pacingMicros: 1_000, modifiers: [], target: .process(42), windowId: 1, feedback: fb)
        #expect(downCount.value == 2)
    }

    // MARK: - 4A. ReferenceDecomposer lineart wide dark fill hollowing

    @Test func lineartModeTracesPerimeterOfWideDarkFilledCircleInsteadOfCollapsingToCenter() throws {
        let w = 320, h = 320
        var px = Self.makeRGBA(width: w, height: h, r: 255, g: 255, b: 255)
        let cx = 160.0, cy = 160.0, radius = 60.0
        for y in 0..<h {
            for x in 0..<w {
                let d = hypot(Double(x) - cx, Double(y) - cy)
                if d <= radius {
                    let i = (y * w + x) * 4
                    px[i] = 35; px[i + 1] = 22; px[i + 2] = 15; px[i + 3] = 255
                }
            }
        }
        let cg = Self.makeCGImage(width: w, height: h, rgba: px)
        let (ref, _) = try ReferenceDecomposer.decompose(cgImage: cg, mode: .lineart, maxColors: 4, maxStrokes: 40)

        #expect(!ref.inkStrokes.isEmpty)
        let allPts = ref.inkStrokes.flatMap(\.points)
        let radialDists = allPts.map { pt in
            hypot(pt.x * Double(w) - cx, pt.y * Double(h) - cy)
        }
        let meanR = radialDists.reduce(0, +) / Double(max(1, radialDists.count))
        // Perimeter ring should sit close to radius=60 (not collapsed near r≈0 center stick).
        #expect(meanR > 48.0 && meanR < 64.0)
    }
}
