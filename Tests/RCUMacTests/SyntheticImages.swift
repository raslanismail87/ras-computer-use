import CoreGraphics
import Foundation
@testable import RCUCore
@testable import RCUMac

func makeTestRGBA(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) -> [UInt8] {
    var px = [UInt8](repeating: 255, count: width * height * 4)
    for i in stride(from: 0, to: px.count, by: 4) {
        px[i] = r
        px[i + 1] = g
        px[i + 2] = b
        px[i + 3] = a
    }
    return px
}

func makeTestCGImage(
    width: Int,
    height: Int,
    rgba: [UInt8],
    alphaInfo: CGImageAlphaInfo = .noneSkipLast
) -> CGImage {
    let data = Data(rgba) as CFData
    let provider = CGDataProvider(data: data)!
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: alphaInfo.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    )!
}

func makeSolidTestCGImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) -> CGImage {
    makeTestCGImage(
        width: width,
        height: height,
        rgba: makeTestRGBA(width: width, height: height, r: r, g: g, b: b, a: a),
        alphaInfo: a == 255 ? .noneSkipLast : .premultipliedLast
    )
}

func makeSolidCapturedImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, scale: Double = 1) -> CapturedImage {
    CapturedImage(
        width: width,
        height: height,
        pixels: makeTestRGBA(width: width, height: height, r: r, g: g, b: b),
        origin: ScreenPoint(x: 0, y: 0),
        scale: scale
    )
}

func fillTestRect(
    _ px: inout [UInt8],
    width w: Int,
    height h: Int,
    x0: Int,
    y0: Int,
    x1: Int,
    y1: Int,
    r: UInt8,
    g: UInt8,
    b: UInt8,
    a: UInt8 = 255
) {
    let cx0 = max(0, x0), cy0 = max(0, y0)
    let cx1 = min(w, x1), cy1 = min(h, y1)
    guard cx0 < cx1, cy0 < cy1 else { return }
    for y in cy0..<cy1 {
        let row = y * w
        for x in cx0..<cx1 {
            let i = (row + x) * 4
            px[i] = r
            px[i + 1] = g
            px[i + 2] = b
            px[i + 3] = a
        }
    }
}

/// Fast CoreGraphics canvas builder (top-left coordinates) for large synthetic test frames.
func makeTestCanvasCGImage(
    width: Int,
    height: Int,
    background: (r: UInt8, g: UInt8, b: UInt8),
    rects: [(x0: Int, y0: Int, x1: Int, y1: Int, r: UInt8, g: UInt8, b: UInt8)] = []
) -> CGImage {
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    ctx.setFillColor(
        red: CGFloat(background.r) / 255,
        green: CGFloat(background.g) / 255,
        blue: CGFloat(background.b) / 255,
        alpha: 1
    )
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for rect in rects {
        ctx.setFillColor(
            red: CGFloat(rect.r) / 255,
            green: CGFloat(rect.g) / 255,
            blue: CGFloat(rect.b) / 255,
            alpha: 1
        )
        // Flip top-left test coordinates into CoreGraphics bottom-left coordinates.
        let cgY = height - rect.y1
        ctx.fill(CGRect(x: rect.x0, y: cgY, width: rect.x1 - rect.x0, height: rect.y1 - rect.y0))
    }
    return ctx.makeImage()!
}
