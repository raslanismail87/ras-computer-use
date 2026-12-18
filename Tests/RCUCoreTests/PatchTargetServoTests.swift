import Testing
import RCUCore

@Suite struct PatchTargetServoTests {
    func image(x: Int, duplicate: Bool = false) -> CapturedImage {
        var pixels = [UInt8](repeating: 0, count: 64 * 32 * 4)
        for cx in [x, 50] {
            for y in -3...3 {
                for dx in -3...3 {
                    let i = ((16 + y) * 64 + cx + dx) * 4
                    let v = UInt8(((dx + 4) * 37 + (y + 4) * 71) % 253)
                    pixels[i] = cx == x || duplicate ? v : 100
                }
            }
        }
        return CapturedImage(width: 64, height: 32, pixels: pixels, origin: ScreenPoint(x: 0, y: 0), scale: 1)
    }

    @Test func patchTargetRejectsRepeatedLandmarks() throws {
        let tracker = try #require(PatchTargetTracker.capture(from: image(x: 12), center: ScreenPoint(x: 12, y: 16), radiusPx: 3))
        #expect(tracker.minPeakMargin == 0.08)
        #expect(tracker.detect(in: image(x: 12, duplicate: true)) == nil)
        #expect(tracker.detect(in: image(x: 12))?.center == ScreenPoint(x: 12.5, y: 16.5))
    }

    @Test func visualServoUsesPatchAndFrameAge() throws {
        let tracker = try #require(PatchTargetTracker.capture(from: image(x: 12), center: ScreenPoint(x: 12, y: 16), radiusPx: 3))
        var servo = VisualServoController(tracker: tracker)
        #expect(servo.observe(image: image(x: 12), at: 1) != nil)
        #expect(servo.observe(image: image(x: 22), at: 1.1, frameAgeSec: 0.03) != nil)
        let prediction = try #require(servo.interceptPoint(leadTimeSec: 0.02))
        #expect(abs(prediction.x - 27.5) < 0.001)
        servo.reset()
        #expect(servo.frameAgeSec == 0)
    }
}
