import Foundation

public struct CriticCapture: Sendable {
    public let app: AppRef
    public let windowId: UInt32?
    public let windowFrame: ScreenRect?
    public let roi: ScreenRect
    public let before: CapturedImage?
    public let fresh: @Sendable () async throws -> CapturedImage
    public let interrupted: @Sendable () -> Bool

    public init(app: AppRef, windowId: UInt32?, windowFrame: ScreenRect?, roi: ScreenRect, before: CapturedImage?,
                fresh: @escaping @Sendable () async throws -> CapturedImage,
                interrupted: @escaping @Sendable () -> Bool) {
        self.app = app
        self.windowId = windowId
        self.windowFrame = windowFrame
        self.roi = roi
        self.before = before
        self.fresh = fresh
        self.interrupted = interrupted
    }
}

extension CapturedImage {
    public func rgbDifference(from other: CapturedImage, inside bounds: ScreenRect? = nil) -> (distance: Double, changedPixels: Int)? {
        guard width > 0, height > 0, width == other.width, height == other.height,
              origin == other.origin, scale > 0, scale == other.scale,
              pixels.count == other.pixels.count, pixels.count / 4 / width == height,
              pixels.count == width * height * 4 else { return nil }
        var sum = 0, changed = 0
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let delta = abs(Int(pixels[i]) - Int(other.pixels[i]))
                    + abs(Int(pixels[i + 1]) - Int(other.pixels[i + 1]))
                    + abs(Int(pixels[i + 2]) - Int(other.pixels[i + 2]))
                sum += delta
                if delta > 24, bounds?.contains(screenPoint(px: Double(x) + 0.5, Double(y) + 0.5)) != false {
                    changed += 1
                }
            }
        }
        return (Double(sum) / Double(width * height * 3), changed)
    }
}
