import CoreGraphics
import Foundation

/// Renders paint plans the way the executor paints them: opaque, anti-aliased, round-cap/round-join strokes on
/// an sRGB 8-bit canvas, layers composited bottom to top with normal blending.
public enum Simulator {
    /// - Parameters:
    ///   - throughLayer: last layer index to include (nil = all), giving the expected canvas after k layers.
    ///   - background: opaque canvas colour, or nil for a transparent canvas.
    ///   - grid: when set, every stroke point is first rounded to whole screen points of this lattice.
    public static func render(plan: PaintPlan, throughLayer: Int? = nil, background: SRGB8? = nil,
                              grid: ScreenGrid? = nil) -> RGBAImage {
        let last = min(plan.layers.count - 1, throughLayer ?? plan.layers.count - 1)
        let layers = last >= 0 ? Array(plan.layers[0...last]) : []
        return render(width: plan.width, height: plan.height, palette: plan.palette.map(\.color),
                      strokes: layers.flatMap(\.strokes), background: background, grid: grid)
    }

    /// Source-over is associative, so painting every stroke in order onto one surface equals compositing each
    /// layer separately.
    static func render(width: Int, height: Int, palette: [SRGB8], strokes: [PaintStroke], background: SRGB8? = nil,
                       grid: ScreenGrid? = nil) -> RGBAImage {
        var data = [UInt8](repeating: 0, count: width * height * 4)
        data.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width * 4, space: sRGBSpace,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            if let background {
                context.setFillColor(cgColor(background))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
            StrokeRaster.configure(context, height: height)
            var current: Int?
            for stroke in strokes {
                if current != stroke.color {
                    let color = cgColor(palette[stroke.color])
                    context.setStrokeColor(color)
                    context.setFillColor(color)
                    current = stroke.color
                }
                StrokeRaster.draw(grid.map { $0.snap(stroke.points) } ?? stroke.points, width: stroke.width, in: context)
            }
        }
        return RGBAImage(width: width, height: height, pixels: RGBAImage.unpremultiplied(data))
    }

    static func cgColor(_ c: SRGB8) -> CGColor {
        CGColor(colorSpace: sRGBSpace, components: [CGFloat(c.r) / 255, CGFloat(c.g) / 255, CGFloat(c.b) / 255, 1])!
    }

    /// Index of the topmost stroke covering each pixel centre (no anti-aliasing), or -1. Strokes are numbered in
    /// painting order across all layers.
    static func ownerMap(plan: PaintPlan) -> [Int32] {
        let width = plan.width, height = plan.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        data.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width * 4, space: space,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            StrokeRaster.configure(context, height: height, antialias: false)
            var index = 0
            for layer in plan.layers {
                for stroke in layer.strokes {
                    index += 1
                    let components = [CGFloat(index & 0xFF) / 255, CGFloat((index >> 8) & 0xFF) / 255,
                                      CGFloat((index >> 16) & 0xFF) / 255, 1]
                    let color = CGColor(colorSpace: space, components: components)!
                    context.setStrokeColor(color)
                    context.setFillColor(color)
                    StrokeRaster.draw(stroke.points, width: stroke.width, in: context)
                }
            }
        }
        var owners = [Int32](repeating: -1, count: width * height)
        for i in 0..<(width * height) {
            let value = Int(data[i * 4]) | Int(data[i * 4 + 1]) << 8 | Int(data[i * 4 + 2]) << 16
            owners[i] = Int32(value) - 1
        }
        return owners
    }
}
