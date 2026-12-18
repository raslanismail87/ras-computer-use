import Accelerate
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RCUCore
@preconcurrency import Vision

extension VisionPerception {
    // MARK: - Zero-Key Visual Comparison (SSIM + Sobel Edge F1 + 3x3 CIELAB ΔE2000)

    /// Captures `windowId` (cropped to `normalizedRect` when given), safely loads `referencePath`,
    /// and returns structural/perceptual similarity telemetry (`score`, `ssim`, `edgeF1`, `meanDeltaE`, `worstRegions`).
    static func compareImage(windowId: UInt32, normalizedRect: ScreenRect?, referencePath: String, keyFiles: [String]) async throws -> VisualComparison {
        try await compareCapture(windowId: windowId, normalizedRect: normalizedRect, referencePath: referencePath,
                                 keyFiles: keyFiles, referenceROI: nil, preview: false, grid: false, flipHorizontal: false).comparison
    }

    static func compareCapture(windowId: UInt32, normalizedRect: ScreenRect?, referencePath: String, keyFiles: [String],
                               referenceROI: ScreenRect?, preview: Bool, grid: Bool, flipHorizontal: Bool) async throws -> (comparison: VisualComparison, jpeg: Data?) {
        let refData = try ReferenceDecomposer.loadSafeImageData(at: referencePath, keyFiles: keyFiles)
        guard let src = CGImageSourceCreateWithData(refData as CFData, nil),
              let refCG = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw DesktopError.failed("compare: could not decode reference image at \(referencePath)")
        }
        let live = try await Capture.windowCGImage(windowId: windowId, maxSide: 1024, normalizedRect: normalizedRect)
        return try compareMatched(live: live.cgImage, reference: refCG, referenceROI: referenceROI,
                                  preview: preview, grid: grid, flipHorizontal: flipHorizontal)
    }

    static func compareMatched(live: CGImage, reference: CGImage, referenceROI: ScreenRect?,
                               preview: Bool = true, grid: Bool = false, flipHorizontal: Bool = false) throws -> (comparison: VisualComparison, jpeg: Data?) {
        let ref: CGImage
        if let roi = referenceROI {
            let w = Double(reference.width), h = Double(reference.height)
            let rect = CGRect(x: roi.x * w, y: roi.y * h, width: roi.width * w, height: roi.height * h)
            guard let crop = reference.cropping(to: rect.integral) else { throw DesktopError.failed("invalid reference region") }
            ref = crop
        } else {
            ref = reference
        }
        let metrics = compareImages(live: live, reference: ref)
        guard preview else { return (metrics, nil) }
        let factor = min(1.0, 511.0 / Double(live.width), 1024.0 / Double(live.height))
        let w = max(1, Int((Double(live.width) * factor).rounded()))
        let h = max(1, Int((Double(live.height) * factor).rounded()))
        guard let ctx = CGContext(data: nil, width: 2 * w + 2, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw DesktopError.failed("could not create comparison preview") }
        ctx.interpolationQuality = .high
        ctx.setFillColor(gray: 0.5, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: h))
        for (index, image) in [ref, live].enumerated() {
            ctx.saveGState()
            ctx.translateBy(x: CGFloat(index * (w + 2)), y: 0)
            if flipHorizontal {
                ctx.translateBy(x: CGFloat(w), y: 0)
                ctx.scaleBy(x: -1, y: 1)
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            if grid {
                ctx.setFillColor(gray: 0.5, alpha: 0.35)
                for i in 1...2 {
                    ctx.fill(CGRect(x: w * i / 3, y: 0, width: 1, height: h))
                    ctx.fill(CGRect(x: 0, y: h * i / 3, width: w, height: 1))
                }
            }
            ctx.restoreGState()
        }
        guard let strip = ctx.makeImage() else { throw DesktopError.failed("could not render comparison preview") }
        return (metrics, try Capture.jpeg(from: strip, quality: 0.92))
    }

    /// Deterministic pure-CoreGraphics structural and perceptual comparison between two `CGImage`s (`128×128` grid).
    static func compareImages(live: CGImage, reference: CGImage) -> VisualComparison {
        let dim = 128
        let a = resampleRGBA8(live, width: dim, height: dim)
        let b = resampleRGBA8(reference, width: dim, height: dim)
        let count = dim * dim

        var lumaA = [Double](repeating: 0, count: count)
        var lumaB = [Double](repeating: 0, count: count)
        a.withUnsafeBufferPointer { aBuf in
            b.withUnsafeBufferPointer { bBuf in
                lumaA.withUnsafeMutableBufferPointer { laBuf in
                    lumaB.withUnsafeMutableBufferPointer { lbBuf in
                        let ap = aBuf.baseAddress!, bp = bBuf.baseAddress!
                        let la = laBuf.baseAddress!, lb = lbBuf.baseAddress!
                        var i = 0
                        while i < count {
                            let o = i &* 4
                            la[i] = 0.299 * Double(ap[o]) + 0.587 * Double(ap[o &+ 1]) + 0.114 * Double(ap[o &+ 2])
                            lb[i] = 0.299 * Double(bp[o]) + 0.587 * Double(bp[o &+ 1]) + 0.114 * Double(bp[o &+ 2])
                            i &+= 1
                        }
                    }
                }
            }
        }

        // 1. 8x8 block luminance SSIM across the 16x16 block grid.
        let c1 = 6.5025
        let c2 = 58.5225
        var ssimSum = 0.0
        var blockCount = 0
        lumaA.withUnsafeBufferPointer { laBuf in
            lumaB.withUnsafeBufferPointer { lbBuf in
                let la = laBuf.baseAddress!, lb = lbBuf.baseAddress!
                var by = 0
                while by < dim {
                    var bx = 0
                    while bx < dim {
                        var meanA = 0.0, meanB = 0.0
                        var dy = 0
                        while dy < 8 {
                            let row = (by &+ dy) &* dim &+ bx
                            var dx = 0
                            while dx < 8 {
                                meanA += la[row &+ dx]
                                meanB += lb[row &+ dx]
                                dx &+= 1
                            }
                            dy &+= 1
                        }
                        meanA /= 64.0
                        meanB /= 64.0
                        var varA = 0.0, varB = 0.0, cov = 0.0
                        dy = 0
                        while dy < 8 {
                            let row = (by &+ dy) &* dim &+ bx
                            var dx = 0
                            while dx < 8 {
                                let da = la[row &+ dx] - meanA
                                let db = lb[row &+ dx] - meanB
                                varA += da * da
                                varB += db * db
                                cov += da * db
                                dx &+= 1
                            }
                            dy &+= 1
                        }
                        varA /= 64.0
                        varB /= 64.0
                        cov /= 64.0
                        let num = (2.0 * meanA * meanB + c1) * (2.0 * cov + c2)
                        let den = (meanA * meanA + meanB * meanB + c1) * (varA + varB + c2)
                        let s = den > 1e-12 ? (num / den) : 1.0
                        ssimSum += max(0.0, min(1.0, s))
                        blockCount &+= 1
                        bx &+= 8
                    }
                    by &+= 8
                }
            }
        }
        let ssim = blockCount > 0 ? ssimSum / Double(blockCount) : 1.0

        // 2. Sobel edge structure F1 with +/-1 px tolerance dilation.
        func edgeMask(_ luma: [Double]) -> [UInt8] {
            var mag = [Double](repeating: 0, count: count)
            var sum = 0.0
            luma.withUnsafeBufferPointer { lBuf in
                mag.withUnsafeMutableBufferPointer { mBuf in
                    let lp = lBuf.baseAddress!, mp = mBuf.baseAddress!
                    var y = 1
                    while y < dim &- 1 {
                        let upRow = (y &- 1) &* dim
                        let midRow = y &* dim
                        let dnRow = (y &+ 1) &* dim
                        var x = 1
                        while x < dim &- 1 {
                            let tl = lp[upRow &+ x &- 1], tc = lp[upRow &+ x], tr = lp[upRow &+ x &+ 1]
                            let ml = lp[midRow &+ x &- 1], mr = lp[midRow &+ x &+ 1]
                            let bl = lp[dnRow &+ x &- 1], bc = lp[dnRow &+ x], br = lp[dnRow &+ x &+ 1]
                            let gx = -tl + tr - 2.0 * ml + 2.0 * mr - bl + br
                            let gy = -tl - 2.0 * tc - tr + bl + 2.0 * bc + br
                            let m = hypot(gx, gy) * 0.25
                            mp[midRow &+ x] = m
                            sum += m
                            x &+= 1
                        }
                        y &+= 1
                    }
                }
            }
            let mean = sum / Double((dim - 2) * (dim - 2))
            let thresh = max(18.0, mean * 1.35)
            var mask = [UInt8](repeating: 0, count: count)
            mag.withUnsafeBufferPointer { mBuf in
                mask.withUnsafeMutableBufferPointer { mkBuf in
                    let mp = mBuf.baseAddress!, mk = mkBuf.baseAddress!
                    var i = 0
                    while i < count {
                        if mp[i] >= thresh { mk[i] = 1 }
                        i &+= 1
                    }
                }
            }
            return mask
        }
        func dilate1(_ mask: [UInt8]) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: count)
            mask.withUnsafeBufferPointer { mBuf in
                out.withUnsafeMutableBufferPointer { oBuf in
                    let mp = mBuf.baseAddress!, op = oBuf.baseAddress!
                    var y = 1
                    while y < dim &- 1 {
                        let upRow = (y &- 1) &* dim
                        let midRow = y &* dim
                        let dnRow = (y &+ 1) &* dim
                        var x = 1
                        while x < dim &- 1 {
                            if mp[midRow &+ x] == 1 {
                                op[upRow &+ x &- 1] = 1; op[upRow &+ x] = 1; op[upRow &+ x &+ 1] = 1
                                op[midRow &+ x &- 1] = 1; op[midRow &+ x] = 1; op[midRow &+ x &+ 1] = 1
                                op[dnRow &+ x &- 1] = 1; op[dnRow &+ x] = 1; op[dnRow &+ x &+ 1] = 1
                            }
                            x &+= 1
                        }
                        y &+= 1
                    }
                }
            }
            return out
        }
        let edgesA = edgeMask(lumaA)
        let edgesB = edgeMask(lumaB)
        let dilA = dilate1(edgesA)
        let dilB = dilate1(edgesB)
        var countA = 0, countB = 0, hitA = 0, hitB = 0
        edgesA.withUnsafeBufferPointer { eaBuf in
            edgesB.withUnsafeBufferPointer { ebBuf in
                dilA.withUnsafeBufferPointer { daBuf in
                    dilB.withUnsafeBufferPointer { dbBuf in
                        let ea = eaBuf.baseAddress!, eb = ebBuf.baseAddress!
                        let da = daBuf.baseAddress!, db = dbBuf.baseAddress!
                        var i = 0
                        while i < count {
                            if ea[i] == 1 {
                                countA &+= 1
                                if db[i] == 1 { hitA &+= 1 }
                            }
                            if eb[i] == 1 {
                                countB &+= 1
                                if da[i] == 1 { hitB &+= 1 }
                            }
                            i &+= 1
                        }
                    }
                }
            }
        }
        let edgeF1: Double
        if countA == 0 && countB == 0 {
            edgeF1 = 1.0
        } else if countA == 0 || countB == 0 {
            edgeF1 = 0.0
        } else {
            let prec = Double(hitA) / Double(countA)
            let rec = Double(hitB) / Double(countB)
            edgeF1 = (prec + rec) > 1e-9 ? (2.0 * prec * rec / (prec + rec)) : 0.0
        }

        // 3. 3x3 grid regional CIELAB ΔE2000 perceptual color error (per-pixel mean inside each region).
        let regionNames = [
            "top-left", "top", "top-right",
            "left", "center", "right",
            "bottom-left", "bottom", "bottom-right",
        ]
        var regionErrors: [VisualComparison.RegionError] = []
        var totalDE = 0.0
        var totalSamples = 0
        a.withUnsafeBufferPointer { aBuf in
            b.withUnsafeBufferPointer { bBuf in
                let ap = aBuf.baseAddress!, bp = bBuf.baseAddress!
                var gy = 0
                while gy < 3 {
                    let y0 = gy &* dim / 3
                    let y1 = (gy &+ 1) &* dim / 3
                    var gx = 0
                    while gx < 3 {
                        let x0 = gx &* dim / 3
                        let x1 = (gx &+ 1) &* dim / 3
                        var cellDE = 0.0
                        var cellN = 0
                        var y = y0
                        while y < y1 {
                            let row = y &* dim
                            var x = x0
                            while x < x1 {
                                let o = (row &+ x) &* 4
                                let ar = ap[o], ag = ap[o &+ 1], ab = ap[o &+ 2]
                                let br = bp[o], bg = bp[o &+ 1], bb = bp[o &+ 2]
                                if ar != br || ag != bg || ab != bb {
                                    cellDE += ColourSample.deltaE2000(
                                        (r: Int(ar), g: Int(ag), b: Int(ab)),
                                        (r: Int(br), g: Int(bg), b: Int(bb))
                                    )
                                }
                                cellN &+= 1
                                x &+= 2
                            }
                            y &+= 2
                        }
                        let meanCell = cellN > 0 ? cellDE / Double(cellN) : 0.0
                        totalDE += cellDE
                        totalSamples &+= cellN
                        if meanCell >= 3.0 {
                            regionErrors.append(VisualComparison.RegionError(name: regionNames[gy &* 3 &+ gx], deltaE: meanCell))
                        }
                        gx &+= 1
                    }
                    gy &+= 1
                }
            }
        }
        let meanDeltaE = totalSamples > 0 ? totalDE / Double(totalSamples) : 0.0
        regionErrors.sort { $0.deltaE > $1.deltaE }
        let colorSim = max(0.0, 1.0 - meanDeltaE / 35.0)
        let score = max(0.0, min(1.0, 0.45 * ssim + 0.35 * edgeF1 + 0.20 * colorSim))
        return VisualComparison(
            score: score,
            ssim: ssim,
            edgeF1: edgeF1,
            meanDeltaE: meanDeltaE,
            worstRegions: Array(regionErrors.prefix(3))
        )
    }

}
