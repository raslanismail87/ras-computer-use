import Foundation

/// A connected area where a captured canvas deviates from the expected render.
public struct ErrorBlob: Codable, Sendable, Equatable {
    public var bounds: PixelRect
    public var area: Int
    public var meanDeltaE: Double
    public var centroid: Point
    /// Mask of the blob's pixels, local to `bounds`.
    public var mask: BitMask

    public init(bounds: PixelRect, area: Int, meanDeltaE: Double, centroid: Point, mask: BitMask) {
        self.bounds = bounds
        self.area = area
        self.meanDeltaE = meanDeltaE
        self.centroid = centroid
        self.mask = mask
    }
}

/// A stroke of a plan identified by layer and index within the layer.
public struct StrokeReference: Codable, Sendable, Hashable {
    public var layer: Int
    public var stroke: Int
    /// Number of blob pixels this stroke is the topmost paint for.
    public var pixels: Int
}

public enum ResidualAnalysis {
    /// Per-pixel CIEDE2000 between composites over white, 0 where neither image has alpha ≥ 128.
    public static func deltaEMap(expected: RGBAImage, actual: RGBAImage) -> [Float] {
        precondition(expected.width == actual.width && expected.height == actual.height, "size mismatch")
        let a = ColorPlanes(image: expected, over: .white), b = ColorPlanes(image: actual, over: .white)
        let n = expected.pixelCount
        let out = Buffer<Float>(count: n, value: 0)
        Parallel.forEachChunk(n) { range in
            for i in range where expected.pixels[i * 4 + 3] >= 128 || actual.pixels[i * 4 + 3] >= 128 {
                out[i] = ColorMath.deltaE2000(a.labL[i], a.labA[i], a.labB[i], b.labL[i], b.labA[i], b.labB[i])
            }
        }
        return out.array
    }

    /// 8-connected areas with ΔE above `deltaEThreshold` and at least `minArea` pixels, largest error first.
    public static func errorBlobs(expected: RGBAImage, actual: RGBAImage, deltaEThreshold: Double = 10,
                                  minArea: Int = 12) -> [ErrorBlob] {
        let w = expected.width, h = expected.height
        let map = deltaEMap(expected: expected, actual: actual)
        let threshold = Float(deltaEThreshold)
        var visited = [Bool](repeating: false, count: w * h)
        var blobs: [ErrorBlob] = []
        for start in 0..<(w * h) where !visited[start] && map[start] > threshold {
            var pixels: [Int] = []
            var stack = [start]
            visited[start] = true
            while let p = stack.popLast() {
                pixels.append(p)
                let x = p % w, y = p / w
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, nx < w, ny >= 0, ny < h else { continue }
                        let q = ny * w + nx
                        if !visited[q] && map[q] > threshold {
                            visited[q] = true
                            stack.append(q)
                        }
                    }
                }
            }
            guard pixels.count >= minArea else { continue }
            var bounds = PixelRect.empty
            var sum = 0.0, cx = 0.0, cy = 0.0
            for p in pixels {
                bounds.include(x: p % w, y: p / w)
                sum += Double(map[p])
                cx += Double(p % w) + 0.5
                cy += Double(p / w) + 0.5
            }
            var mask = BitMask(width: bounds.width, height: bounds.height)
            for p in pixels { mask[p % w - bounds.minX, p / w - bounds.minY] = true }
            let n = Double(pixels.count)
            blobs.append(ErrorBlob(bounds: bounds, area: pixels.count, meanDeltaE: sum / n,
                                   centroid: Point(cx / n, cy / n), mask: mask))
        }
        return blobs.sorted { Double($0.area) * $0.meanDeltaE > Double($1.area) * $1.meanDeltaE }
    }

    /// Strokes that are the topmost paint over blob pixels, in painting order: repainting them (in this order)
    /// restores the expected appearance of the blobs.
    public static func strokesToRepaint(blobs: [ErrorBlob], plan: PaintPlan) -> [StrokeReference] {
        let owners = Simulator.ownerMap(plan: plan)
        var index: [(Int, Int)] = []
        for (l, layer) in plan.layers.enumerated() {
            for s in layer.strokes.indices { index.append((l, s)) }
        }
        var counts: [Int: Int] = [:]
        for blob in blobs {
            for y in 0..<blob.bounds.height {
                for x in 0..<blob.bounds.width where blob.mask[x, y] {
                    let owner = owners[(blob.bounds.minY + y) * plan.width + blob.bounds.minX + x]
                    if owner >= 0 { counts[Int(owner), default: 0] += 1 }
                }
            }
        }
        return counts.keys.sorted().map { StrokeReference(layer: index[$0].0, stroke: index[$0].1, pixels: counts[$0]!) }
    }
}
