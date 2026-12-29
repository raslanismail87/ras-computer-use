import Foundation

package struct LiveView: Sendable, Equatable {
    package let bounds: ScreenRect
    package let width: Int
    package let height: Int

    package init(bounds: ScreenRect, width: Int, height: Int) {
        self.bounds = bounds
        self.width = width
        self.height = height
    }

    package func screen(_ pixel: ScreenPoint) throws -> ScreenPoint {
        guard pixel.x >= 0, pixel.x < Double(width), pixel.y >= 0, pixel.y < Double(height) else {
            throw DesktopError.refused("point outside the \(width)×\(height) picture")
        }
        return ScreenPoint(x: bounds.x + pixel.x * bounds.width / Double(width),
                           y: bounds.y + pixel.y * bounds.height / Double(height))
    }

    package func pixel(_ p: ScreenPoint) -> ScreenPoint? {
        guard bounds.contains(p) else { return nil }
        return ScreenPoint(x: (p.x - bounds.x) * Double(width) / bounds.width,
                           y: (p.y - bounds.y) * Double(height) / bounds.height)
    }

    package func screen(_ region: ScreenRect) throws -> ScreenRect {
        guard region.width > 0, region.height > 0, region.maxX <= Double(width), region.maxY <= Double(height) else {
            throw DesktopError.refused("region outside the picture")
        }
        let origin = try screen(ScreenPoint(x: region.x, y: region.y))
        return ScreenRect(x: origin.x, y: origin.y, width: region.width * bounds.width / Double(width),
                          height: region.height * bounds.height / Double(height))
    }

    package func detail(at pixel: ScreenPoint, window: ScreenRect) throws -> ScreenRect {
        let center = try screen(pixel)
        let w = min(480, window.width), h = min(360, window.height)
        return ScreenRect(x: min(max(window.minX, (center.x - w / 2).rounded()), window.maxX - w),
                          y: min(max(window.minY, (center.y - h / 2).rounded()), window.maxY - h), width: w, height: h)
    }

}
