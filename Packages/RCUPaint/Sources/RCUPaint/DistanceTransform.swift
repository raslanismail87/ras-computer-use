import Foundation

/// Exact Euclidean distance transform (Felzenszwalb & Huttenlocher 2012) on pixel centres.
enum DistanceTransform {
    struct Result {
        /// Squared distance from each pixel centre to the nearest feature pixel centre (`.infinity` if none).
        var squared: [Float]
        /// Index of the nearest feature pixel, or -1 (only when requested).
        var nearest: [Int32]?
    }

    static func compute(features: [Bool], width: Int, height: Int, nearest wantNearest: Bool = false) -> Result {
        let n = width * height
        let columnDistance = Buffer<Float>(count: n, value: .infinity)
        let columnSource = Buffer<Int32>(count: wantNearest ? n : 0, value: -1)
        let featureBuffer = Buffer(features)

        Parallel.forEachChunk(width, minChunk: 16) { columns in
            var f = [Float](repeating: 0, count: height)
            var d = [Float](repeating: 0, count: height)
            var arg = [Int32](repeating: 0, count: height)
            var scratch = Scratch(capacity: height)
            for x in columns {
                for y in 0..<height { f[y] = featureBuffer[y * width + x] ? 0 : .infinity }
                transform1D(f, count: height, output: &d, argmin: &arg, scratch: &scratch)
                for y in 0..<height {
                    columnDistance[y * width + x] = d[y]
                    if wantNearest { columnSource[y * width + x] = arg[y] }
                }
            }
        }

        let squared = Buffer<Float>(count: n, value: .infinity)
        let nearest = Buffer<Int32>(count: wantNearest ? n : 0, value: -1)
        Parallel.forEachChunk(height, minChunk: 16) { rows in
            var f = [Float](repeating: 0, count: width)
            var d = [Float](repeating: 0, count: width)
            var arg = [Int32](repeating: 0, count: width)
            var scratch = Scratch(capacity: width)
            for y in rows {
                for x in 0..<width { f[x] = columnDistance[y * width + x] }
                transform1D(f, count: width, output: &d, argmin: &arg, scratch: &scratch)
                for x in 0..<width {
                    squared[y * width + x] = d[x]
                    if wantNearest, d[x] < .infinity {
                        let sx = Int(arg[x])
                        nearest[y * width + x] = columnSource[y * width + sx] * Int32(width) + Int32(sx)
                    }
                }
            }
        }
        return Result(squared: squared.array, nearest: wantNearest ? nearest.array : nil)
    }

    /// Euclidean distance from every pixel to the nearest pixel where `features` is true.
    static func distances(features: [Bool], width: Int, height: Int) -> [Float] {
        compute(features: features, width: width, height: height).squared.map { $0.squareRoot() }
    }

    struct Scratch {
        var v: [Int]
        var z: [Double]
        init(capacity: Int) {
            v = [Int](repeating: 0, count: capacity)
            z = [Double](repeating: 0, count: capacity + 1)
        }
    }

    /// Lower envelope of parabolas rooted at finite samples of `f`.
    private static func transform1D(_ f: [Float], count n: Int, output d: inout [Float], argmin: inout [Int32],
                                    scratch: inout Scratch) {
        var k = -1
        for q in 0..<n where f[q] < .infinity {
            let fq = Double(f[q]) + Double(q * q)
            while k >= 0 {
                let p = scratch.v[k]
                let s = (fq - (Double(f[p]) + Double(p * p))) / Double(2 * (q - p))
                if s <= scratch.z[k] { k -= 1 } else {
                    k += 1
                    scratch.v[k] = q
                    scratch.z[k] = s
                    break
                }
            }
            if k < 0 {
                k = 0
                scratch.v[0] = q
                scratch.z[0] = -.infinity
            }
        }
        guard k >= 0 else {
            for q in 0..<n {
                d[q] = .infinity
                argmin[q] = -1
            }
            return
        }
        scratch.z[k + 1] = .infinity
        var j = 0
        for q in 0..<n {
            while scratch.z[j + 1] < Double(q) { j += 1 }
            let p = scratch.v[j]
            let dq = Float(q - p)
            d[q] = dq * dq + f[p]
            argmin[q] = Int32(p)
        }
    }
}
