import Accelerate
import Foundation

public struct QualityMetrics: Codable, Sendable, Equatable {
    /// Luma SSIM of the composites over white and over mid-gray (128), and the worse of the two.
    public var ssimWhite: Double
    public var ssimGray: Double
    public var ssim: Double
    /// CIEDE2000 over pixels where either image has alpha ≥ 128, both composited over white.
    public var meanDeltaE: Double
    public var p95DeltaE: Double
    /// Intersection over union of the alpha ≥ 128 masks.
    public var iou: Double
    /// Dark-line F-score at 1.5 px tolerance; nil when no reference line mask was supplied.
    public var lineFScore: Double?
    public var linePrecision: Double?
    public var lineRecall: Double?
    public var comparedPixels: Int
}

public enum Metrics {
    public static let ssimK1 = 0.01
    public static let ssimK2 = 0.03
    public static let ssimSigma = 1.5
    public static let ssimRadius = 5
    public static let lineTolerance: Float = 1.5

    public static func compare(result: RGBAImage, reference: RGBAImage, lineMask: BitMask? = nil) -> QualityMetrics {
        MetricsContext(reference: reference, lineMask: lineMask).compare(result)
    }

    /// Rec. 601 luma (0–255) of an image composited over `background`.
    public static func luma(_ image: RGBAImage, over background: SRGB8) -> [Float] {
        let composite = image.composited(over: background)
        var out = [Float](repeating: 0, count: image.pixelCount)
        composite.pixels.withUnsafeBufferPointer { p in
            for i in 0..<out.count {
                out[i] = 0.299 * Float(p[i * 4]) + 0.587 * Float(p[i * 4 + 1]) + 0.114 * Float(p[i * 4 + 2])
            }
        }
        return out
    }

    /// Mean SSIM (Wang et al. 2004) of two luma planes with an 11×11 Gaussian window (σ = 1.5), population
    /// covariance, L = 255, averaged over pixels at least 5 px from the border (as scikit-image does).
    public static func ssim(_ x: [Float], _ y: [Float], width: Int, height: Int) -> Double {
        precondition(x.count == width * height && y.count == width * height)
        let r = ssimRadius
        guard width > 2 * r, height > 2 * r else { return x == y ? 1 : 0 }
        let n = width * height
        var xx = [Float](repeating: 0, count: n), yy = xx, xy = xx
        vDSP.multiply(x, x, result: &xx)
        vDSP.multiply(y, y, result: &yy)
        vDSP.multiply(x, y, result: &xy)
        let planes = Parallel.map(5) { index -> [Float] in
            gaussianBlur([x, y, xx, yy, xy][index], width: width, height: height)
        }
        let (mx, my, mxx, myy, mxy) = (planes[0], planes[1], planes[2], planes[3], planes[4])
        let c1 = Float(pow(ssimK1 * 255, 2)), c2 = Float(pow(ssimK2 * 255, 2))
        let rows = Array(r..<(height - r))
        let sums = Parallel.map(rows.count) { k -> Double in
            let row = rows[k]
            var sum = 0.0
            for col in r..<(width - r) {
                let i = row * width + col
                let ux = mx[i], uy = my[i]
                let vx = mxx[i] - ux * ux, vy = myy[i] - uy * uy, vxy = mxy[i] - ux * uy
                let numerator = (2 * ux * uy + c1) * (2 * vxy + c2)
                let denominator = (ux * ux + uy * uy + c1) * (vx + vy + c2)
                sum += Double(numerator / denominator)
            }
            return sum
        }
        return sums.reduce(0, +) / Double((width - 2 * r) * (height - 2 * r))
    }

    static func gaussianKernel(sigma: Double, radius: Int) -> [Float] {
        let weights = (-radius...radius).map { exp(-0.5 * Double($0 * $0) / (sigma * sigma)) }
        let total = weights.reduce(0, +)
        return weights.map { Float($0 / total) }
    }

    /// Separable Gaussian blur with edge extension (edges are cropped from the SSIM mean, so the mode is moot).
    static func gaussianBlur(_ plane: [Float], width: Int, height: Int, sigma: Double = ssimSigma) -> [Float] {
        var source = plane
        var temp = [Float](repeating: 0, count: plane.count)
        var out = [Float](repeating: 0, count: plane.count)
        let kernel = gaussianKernel(sigma: sigma, radius: sigma == ssimSigma ? ssimRadius : Int((3.5 * sigma).rounded()))
        let size = UInt32(kernel.count)
        source.withUnsafeMutableBufferPointer { s in
            temp.withUnsafeMutableBufferPointer { t in
                out.withUnsafeMutableBufferPointer { o in
                    var src = vImage_Buffer(data: s.baseAddress, height: vImagePixelCount(height),
                                            width: vImagePixelCount(width), rowBytes: width * 4)
                    var mid = vImage_Buffer(data: t.baseAddress, height: vImagePixelCount(height),
                                            width: vImagePixelCount(width), rowBytes: width * 4)
                    var dst = vImage_Buffer(data: o.baseAddress, height: vImagePixelCount(height),
                                            width: vImagePixelCount(width), rowBytes: width * 4)
                    kernel.withUnsafeBufferPointer { k in
                        _ = vImageConvolve_PlanarF(&src, &mid, nil, 0, 0, k.baseAddress!, 1, size, 0,
                                                   vImage_Flags(kvImageEdgeExtend))
                        _ = vImageConvolve_PlanarF(&mid, &dst, nil, 0, 0, k.baseAddress!, size, 1, 0,
                                                   vImage_Flags(kvImageEdgeExtend))
                    }
                }
            }
        }
        return out
    }
}

/// Precomputed reference data so a reference can be compared against many candidate renders cheaply.
public struct MetricsContext: Sendable {
    public let reference: RGBAImage
    public let lineMask: BitMask?
    let lumaWhite: [Float]
    let lumaGray: [Float]
    let lab: ColorPlanes
    let alpha: [Bool]
    let lineDistance: [Float]?
    let lineOptions: LineArtOptions

    public init(reference: RGBAImage, lineMask: BitMask? = nil, lineOptions: LineArtOptions = .init()) {
        self.reference = reference
        self.lineMask = lineMask
        self.lineOptions = lineOptions
        lumaWhite = Metrics.luma(reference, over: .white)
        lumaGray = Metrics.luma(reference, over: .midGray)
        lab = ColorPlanes(image: reference, over: .white)
        alpha = reference.alphaMask().values
        lineDistance = lineMask.map {
            DistanceTransform.distances(features: $0.values, width: reference.width, height: reference.height)
        }
    }

    public func compare(_ result: RGBAImage) -> QualityMetrics {
        let w = reference.width, h = reference.height
        let image = result.width == w && result.height == h ? result : result.resized(width: w, height: h)
        let ssimWhite = Metrics.ssim(Metrics.luma(image, over: .white), lumaWhite, width: w, height: h)
        let ssimGray = Metrics.ssim(Metrics.luma(image, over: .midGray), lumaGray, width: w, height: h)
        let other = ColorPlanes(image: image, over: .white)
        let otherAlpha = image.alphaMask().values

        var intersection = 0, union = 0
        var indices: [Int] = []
        indices.reserveCapacity(w * h / 2)
        for i in 0..<(w * h) {
            let a = alpha[i], b = otherAlpha[i]
            if a && b { intersection += 1 }
            if a || b {
                union += 1
                indices.append(i)
            }
        }
        let deltas = Buffer<Float>(count: indices.count, value: 0)
        let reference = lab
        Parallel.forEachChunk(indices.count) { range in
            for k in range {
                let i = indices[k]
                deltas[k] = ColorMath.deltaE2000(reference.labL[i], reference.labA[i], reference.labB[i],
                                                 other.labL[i], other.labA[i], other.labB[i])
            }
        }
        var sorted = deltas.array
        let mean = sorted.isEmpty ? 0 : sorted.reduce(0.0) { $0 + Double($1) } / Double(sorted.count)
        sorted.sort()
        let p95 = sorted.isEmpty ? 0 : Double(sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))])

        var metrics = QualityMetrics(ssimWhite: ssimWhite, ssimGray: ssimGray, ssim: min(ssimWhite, ssimGray),
                                     meanDeltaE: mean, p95DeltaE: p95,
                                     iou: union == 0 ? 1 : Double(intersection) / Double(union),
                                     lineFScore: nil, linePrecision: nil, lineRecall: nil, comparedPixels: union)
        if let lineMask, let lineDistance {
            let resultLines = LineArt.darkMask(planes: other, foreground: otherAlpha, options: lineOptions)
            let resultDistance = DistanceTransform.distances(features: resultLines, width: w, height: h)
            var hitResult = 0, totalResult = 0, hitReference = 0, totalReference = 0
            for i in 0..<(w * h) {
                if resultLines[i] {
                    totalResult += 1
                    if lineDistance[i] <= Metrics.lineTolerance { hitResult += 1 }
                }
                if lineMask.values[i] {
                    totalReference += 1
                    if resultDistance[i] <= Metrics.lineTolerance { hitReference += 1 }
                }
            }
            let precision = totalResult == 0 ? (totalReference == 0 ? 1 : 0) : Double(hitResult) / Double(totalResult)
            let recall = totalReference == 0 ? 1 : Double(hitReference) / Double(totalReference)
            metrics.linePrecision = precision
            metrics.lineRecall = recall
            metrics.lineFScore = precision + recall == 0 ? 0 : 2 * precision * recall / (precision + recall)
        }
        return metrics
    }
}
