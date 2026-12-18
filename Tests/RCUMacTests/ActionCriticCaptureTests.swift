import RCUCore
@testable import RCUMac
import Testing

@Suite struct ActionCriticCaptureTests {
    @Test func alignedCropsStayCleanAndRejectWindowChanges() throws {
        let image = CapturedImage(width: 80, height: 60, pixels: [UInt8](repeating: 40, count: 80 * 60 * 4),
                                  origin: ScreenPoint(x: 30, y: 90), scale: 2)
        let roi = ScreenRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let before = VisualDiffEngine.cropNormalized(image, rect: roi)
        let capture = VisualDiffBaseline(windowId: 7, windowFrame: image.frame, image: image)
        let after = try ActCapture.cleanCrop(capture, roi: roi, windowId: 7, frame: image.frame)
        #expect(after.width == 40 && after.height == 30 && after.scale == 2)
        #expect(after.origin == ScreenPoint(x: 40, y: 97.5))
        let annotated = after.drawingCrosshair(at: after.frame.center)
        #expect(annotated.rgbDifference(from: before)?.changedPixels ?? 0 > 0)
        #expect(after.rgbDifference(from: before)?.distance == 0)
        var marked = after
        marked.pixels[0] = 220
        #expect(marked.rgbDifference(from: before)?.changedPixels == 1)
        #expect(marked.rgbDifference(from: before)?.distance == 0.05)
        #expect(throws: DesktopError.self) {
            _ = try ActCapture.cleanCrop(capture, roi: roi, windowId: 8, frame: image.frame)
        }
        #expect(throws: DesktopError.self) {
            _ = try ActCapture.cleanCrop(capture, roi: roi, windowId: 7, frame: image.frame.insetBy(1))
        }
    }
}
