import Accelerate
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RCUCore
@preconcurrency import Vision

extension VisionPerception {
    /// Estimates median luma (`0...255`) by sampling an 8×8 grid of pixels (<0.1 ms, zero full-frame copy).
    /// Guides primary contour polarity (`detectsDarkOnLight = medianLuma >= 128`) so light UIs do not hit Vision's
    /// O(N²) inverted-polygon autotrace cliff.
    static func estimateMedianLuma(_ cg: CGImage) -> UInt8 {
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return 128 }
        var samples: [UInt8] = []
        samples.reserveCapacity(64)
        if cg.bitsPerPixel == 32, cg.bitsPerComponent == 8, let data = cg.dataProvider?.data {
            let bpr = cg.bytesPerRow
            let little = cg.bitmapInfo.contains(.byteOrder32Little)
            let alpha = cg.alphaInfo
            let alphaFirst = alpha == .premultipliedFirst || alpha == .first || alpha == .noneSkipFirst
            let rOff: Int, gOff: Int, bOff: Int
            switch (little, alphaFirst) {
            case (true, true): (rOff, gOff, bOff) = (2, 1, 0)    // BGRA
            case (false, true): (rOff, gOff, bOff) = (1, 2, 3)   // ARGB
            case (true, false): (rOff, gOff, bOff) = (3, 2, 1)   // ABGR
            case (false, false): (rOff, gOff, bOff) = (0, 1, 2)  // RGBA
            }
            let len = CFDataGetLength(data)
            withExtendedLifetime(data) {
                guard let ptr = CFDataGetBytePtr(data) else { return }
                for gy in 0..<8 {
                    let y = min(h - 1, (gy * 2 + 1) * h / 16)
                    for gx in 0..<8 {
                        let x = min(w - 1, (gx * 2 + 1) * w / 16)
                        let idx = y * bpr + x * 4
                        guard idx >= 0, idx + 3 < len else { continue }
                        let l = 0.299 * Double(ptr[idx + rOff]) + 0.587 * Double(ptr[idx + gOff]) + 0.114 * Double(ptr[idx + bOff])
                        samples.append(UInt8(min(255, max(0, Int(l.rounded())))))
                    }
                }
            }
        }
        if samples.isEmpty {
            var buf = [UInt8](repeating: 128, count: 8 * 8 * 4)
            buf.withUnsafeMutableBytes { raw in
                if let ctx = CGContext(data: raw.baseAddress, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
                    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
                }
            }
            for i in stride(from: 0, to: buf.count, by: 4) {
                let l = 0.299 * Double(buf[i]) + 0.587 * Double(buf[i + 1]) + 0.114 * Double(buf[i + 2])
                samples.append(UInt8(min(255, max(0, Int(l.rounded())))))
            }
        }
        samples.sort()
        return samples[samples.count / 2]
    }

    /// Builds a lightweight 1×-scale RGBA8 proxy for 16×16 luma patch sampling (avoiding a 28 MB Retina copy).
    static func patchProxyImage(from cg: CGImage, origin: ScreenPoint, scale: Double) -> CapturedImage {
        if scale <= 1.25 || max(cg.width, cg.height) <= 1280 {
            return Capture.pixels(from: cg, origin: origin, scale: scale)
        }
        let targetScale = 1.0
        let f = targetScale / scale
        let w = max(1, Int((Double(cg.width) * f).rounded()))
        let h = max(1, Int((Double(cg.height) * f).rounded()))
        var buf = [UInt8](repeating: 255, count: w * h * 4)
        buf.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) {
                ctx.interpolationQuality = .low
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        buf.withUnsafeMutableBufferPointer { bBuf in
            let ptr = bBuf.baseAddress!
            let cnt = bBuf.count
            var i = 3
            while i < cnt {
                ptr[i] = 255
                i &+= 4
            }
        }
        return CapturedImage(width: w, height: h, pixels: buf, origin: origin, scale: Double(w) / (Double(cg.width) / scale))
    }

    static func downsampleRGBA(_ cg: CGImage, width w: Int, height h: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 255, count: w * h * 4)
        buf.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) {
                ctx.interpolationQuality = .low
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        return buf
    }

    static func dominantBackgroundRGB(_ rgba: [UInt8], width w: Int, height h: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        // 5-bit per channel quantized histogram (32^3 = 32768 buckets stored sparsely).
        var buckets: [Int: (count: Int, sumR: Int, sumG: Int, sumB: Int)] = [:]
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
                var e = buckets[key] ?? (0, 0, 0, 0)
                e.count += 1
                e.sumR += r; e.sumG += g; e.sumB += b
                buckets[key] = e
            }
        }
        guard let top = buckets.values.max(by: { $0.count < $1.count }), top.count > 0 else {
            return (255, 255, 255)
        }
        return (UInt8(top.sumR / top.count), UInt8(top.sumG / top.count), UInt8(top.sumB / top.count))
    }

    static func sampleRGB(_ rgba: [UInt8], width w: Int, height h: Int, normPoint p: ScreenPoint) -> (r: UInt8, g: UInt8, b: UInt8) {
        let cx = max(0, min(w - 1, Int((p.x * Double(w)).rounded())))
        let cy = max(0, min(h - 1, Int((p.y * Double(h)).rounded())))
        var sr = 0, sg = 0, sb = 0, n = 0
        for dy in -1...1 {
            let y = cy + dy
            guard y >= 0 && y < h else { continue }
            for dx in -1...1 {
                let x = cx + dx
                guard x >= 0 && x < w else { continue }
                let i = (y * w + x) * 4
                sr += Int(rgba[i]); sg += Int(rgba[i + 1]); sb += Int(rgba[i + 2])
                n += 1
            }
        }
        guard n > 0 else { return (128, 128, 128) }
        return (UInt8(sr / n), UInt8(sg / n), UInt8(sb / n))
    }

    static func hexRGB(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> String {
        String(format: "#%02x%02x%02x", r, g, b)
    }

    static func resampleRGBA8(_ cg: CGImage, width: Int, height: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 255, count: width * height * 4)
        buf.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        return buf
    }

    static func dominantBackgroundRGBSampled(_ rgba: [UInt8], width w: Int, height h: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let step = max(1, min(w, h) / 128)
        var buckets: [Int: (count: Int, sumR: Int, sumG: Int, sumB: Int)] = [:]
        var y = 0
        while y < h {
            let row = y * w
            var x = 0
            while x < w {
                let i = (row + x) * 4
                let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3)
                var e = buckets[key] ?? (0, 0, 0, 0)
                e.count += 1; e.sumR += r; e.sumG += g; e.sumB += b
                buckets[key] = e
                x += step
            }
            y += step
        }
        guard let top = buckets.values.max(by: { $0.count < $1.count }), top.count > 0 else {
            return (255, 255, 255)
        }
        return (UInt8(top.sumR / top.count), UInt8(top.sumG / top.count), UInt8(top.sumB / top.count))
    }
}
