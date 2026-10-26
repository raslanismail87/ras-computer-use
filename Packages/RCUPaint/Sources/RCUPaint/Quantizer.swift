import Foundation

struct Quantization: Sendable {
    var palette: [SRGB8]
    /// Palette index per pixel, -1 for background.
    var labels: [Int32]
    var k: Int
    /// Mean CIEDE2000 of the fitted pixels against their palette colour, per K tried.
    var deltaEByK: [Int: Double]
}

enum Quantizer {
    /// Wu (1991) variance-minimising box cuts on a 32³ RGB histogram. Element k-1 is the palette for k colours
    /// (the cut sequence is greedy, so every prefix is itself a valid Wu partition).
    static func wuPalettes(rgb: [UInt8], maxColors: Int) -> [[SRGB8]] {
        let side = 33, plane = side * side, size = side * plane
        var wt = [Double](repeating: 0, count: size), mr = wt, mg = wt, mb = wt, m2 = wt
        for i in stride(from: 0, to: rgb.count, by: 3) {
            let r = Int(rgb[i]), g = Int(rgb[i + 1]), b = Int(rgb[i + 2])
            let index = ((r >> 3) + 1) * plane + ((g >> 3) + 1) * side + (b >> 3) + 1
            wt[index] += 1
            mr[index] += Double(r)
            mg[index] += Double(g)
            mb[index] += Double(b)
            m2[index] += Double(r * r + g * g + b * b)
        }
        // Cumulative moments.
        for r in 1..<side {
            var area = [[Double]](repeating: [Double](repeating: 0, count: side), count: 5)
            for g in 1..<side {
                var line = [Double](repeating: 0, count: 5)
                for b in 1..<side {
                    let i1 = r * plane + g * side + b
                    let values = [wt[i1], mr[i1], mg[i1], mb[i1], m2[i1]]
                    for m in 0..<5 {
                        line[m] += values[m]
                        area[m][b] += line[m]
                    }
                    let i2 = i1 - plane
                    wt[i1] = wt[i2] + area[0][b]
                    mr[i1] = mr[i2] + area[1][b]
                    mg[i1] = mg[i2] + area[2][b]
                    mb[i1] = mb[i2] + area[3][b]
                    m2[i1] = m2[i2] + area[4][b]
                }
            }
        }
        let moments = [wt, mr, mg, mb]

        struct Box { var r0 = 0, r1 = 32, g0 = 0, g1 = 32, b0 = 0, b1 = 32, volume = 0 }
        func idx(_ r: Int, _ g: Int, _ b: Int) -> Int { r * plane + g * side + b }
        func vol(_ c: Box, _ m: [Double]) -> Double {
            m[idx(c.r1, c.g1, c.b1)] - m[idx(c.r1, c.g1, c.b0)] - m[idx(c.r1, c.g0, c.b1)] + m[idx(c.r1, c.g0, c.b0)]
                - m[idx(c.r0, c.g1, c.b1)] + m[idx(c.r0, c.g1, c.b0)] + m[idx(c.r0, c.g0, c.b1)] - m[idx(c.r0, c.g0, c.b0)]
        }
        func bottom(_ c: Box, _ dir: Int, _ m: [Double]) -> Double {
            switch dir {
            case 0: -m[idx(c.r0, c.g1, c.b1)] + m[idx(c.r0, c.g1, c.b0)] + m[idx(c.r0, c.g0, c.b1)] - m[idx(c.r0, c.g0, c.b0)]
            case 1: -m[idx(c.r1, c.g0, c.b1)] + m[idx(c.r1, c.g0, c.b0)] + m[idx(c.r0, c.g0, c.b1)] - m[idx(c.r0, c.g0, c.b0)]
            default: -m[idx(c.r1, c.g1, c.b0)] + m[idx(c.r1, c.g0, c.b0)] + m[idx(c.r0, c.g1, c.b0)] - m[idx(c.r0, c.g0, c.b0)]
            }
        }
        func top(_ c: Box, _ dir: Int, _ pos: Int, _ m: [Double]) -> Double {
            switch dir {
            case 0: m[idx(pos, c.g1, c.b1)] - m[idx(pos, c.g1, c.b0)] - m[idx(pos, c.g0, c.b1)] + m[idx(pos, c.g0, c.b0)]
            case 1: m[idx(c.r1, pos, c.b1)] - m[idx(c.r1, pos, c.b0)] - m[idx(c.r0, pos, c.b1)] + m[idx(c.r0, pos, c.b0)]
            default: m[idx(c.r1, c.g1, pos)] - m[idx(c.r1, c.g0, pos)] - m[idx(c.r0, c.g1, pos)] + m[idx(c.r0, c.g0, pos)]
            }
        }
        func variance(_ c: Box) -> Double {
            let dr = vol(c, mr), dg = vol(c, mg), db = vol(c, mb), w = vol(c, wt)
            guard w > 0 else { return 0 }
            return vol(c, m2) - (dr * dr + dg * dg + db * db) / w
        }
        func maximize(_ c: Box, _ dir: Int, _ first: Int, _ last: Int, _ whole: [Double]) -> (Double, Int) {
            let base = moments.map { bottom(c, dir, $0) }
            var best = 0.0, cut = -1
            for i in first..<last {
                var half = (0..<4).map { base[$0] + top(c, dir, i, moments[$0]) }
                guard half[0] != 0 else { continue }
                var value = (half[1] * half[1] + half[2] * half[2] + half[3] * half[3]) / half[0]
                half = (0..<4).map { whole[$0] - half[$0] }
                guard half[0] != 0 else { continue }
                value += (half[1] * half[1] + half[2] * half[2] + half[3] * half[3]) / half[0]
                if value > best {
                    best = value
                    cut = i
                }
            }
            return (best, cut)
        }
        func cut(_ set1: inout Box, _ set2: inout Box) -> Bool {
            let whole = moments.map { vol(set1, $0) }
            let (maxR, cutR) = maximize(set1, 0, set1.r0 + 1, set1.r1, whole)
            let (maxG, cutG) = maximize(set1, 1, set1.g0 + 1, set1.g1, whole)
            let (maxB, cutB) = maximize(set1, 2, set1.b0 + 1, set1.b1, whole)
            let dir: Int
            if maxR >= maxG && maxR >= maxB {
                guard cutR >= 0 else { return false }
                dir = 0
            } else {
                dir = maxG >= maxR && maxG >= maxB ? 1 : 2
            }
            set2.r1 = set1.r1; set2.g1 = set1.g1; set2.b1 = set1.b1
            switch dir {
            case 0: set2.r0 = cutR; set1.r1 = cutR; set2.g0 = set1.g0; set2.b0 = set1.b0
            case 1: set2.g0 = cutG; set1.g1 = cutG; set2.r0 = set1.r0; set2.b0 = set1.b0
            default: set2.b0 = cutB; set1.b1 = cutB; set2.r0 = set1.r0; set2.g0 = set1.g0
            }
            set1.volume = (set1.r1 - set1.r0) * (set1.g1 - set1.g0) * (set1.b1 - set1.b0)
            set2.volume = (set2.r1 - set2.r0) * (set2.g1 - set2.g0) * (set2.b1 - set2.b0)
            return true
        }
        func palette(_ boxes: ArraySlice<Box>) -> [SRGB8] {
            boxes.compactMap { box in
                let w = vol(box, wt)
                guard w > 0 else { return nil }
                func channel(_ m: [Double]) -> UInt8 { UInt8(max(0, min(255, (vol(box, m) / w).rounded()))) }
                return SRGB8(channel(mr), channel(mg), channel(mb))
            }
        }

        var boxes = [Box](repeating: Box(), count: maxColors)
        boxes[0].volume = 32 * 32 * 32
        var variances = [Double](repeating: 0, count: maxColors)
        var palettes = [palette(boxes[0..<1])]
        var next = 0
        var count = 1
        while count < maxColors {
            var first = boxes[next], second = boxes[count]
            let didCut = cut(&first, &second)
            boxes[next] = first
            boxes[count] = second
            if didCut {
                variances[next] = boxes[next].volume > 1 ? variance(boxes[next]) : 0
                variances[count] = boxes[count].volume > 1 ? variance(boxes[count]) : 0
                count += 1
                palettes.append(palette(boxes[0..<count]))
            } else {
                variances[next] = 0
            }
            next = 0
            for k in 1..<count where variances[k] > variances[next] { next = k }
            if variances[next] <= 0 { break }
        }
        while palettes.count < maxColors { palettes.append(palettes.last!) }
        return palettes
    }

    struct OkPoints {
        var l: [Float] = []
        var a: [Float] = []
        var b: [Float] = []
        var count: Int { l.count }

        mutating func append(_ p: (Float, Float, Float)) {
            l.append(p.0)
            a.append(p.1)
            b.append(p.2)
        }
    }

    static func nearest(_ l: Float, _ a: Float, _ b: Float, _ centers: OkPoints) -> Int {
        var best = 0
        var bestDistance = Float.infinity
        for k in 0..<centers.count {
            let dl = l - centers.l[k], da = a - centers.a[k], db = b - centers.b[k]
            let d = dl * dl + da * da + db * db
            if d < bestDistance {
                bestDistance = d
                best = k
            }
        }
        return best
    }

    /// Lloyd iterations in Oklab; empty clusters are re-seeded with the worst-fitting sample.
    static func kMeans(_ samples: OkPoints, initial: OkPoints, iterations: Int = 30) -> OkPoints {
        var centers = initial
        let n = samples.count, k = centers.count
        var assignment = [Int](repeating: -1, count: n)
        for _ in 0..<iterations {
            let current = centers
            let newAssignment = Buffer<Int>(count: n, value: 0)
            Parallel.forEachChunk(n, minChunk: 4096) { range in
                for i in range { newAssignment[i] = nearest(samples.l[i], samples.a[i], samples.b[i], current) }
            }
            let updated = newAssignment.array
            let changed = updated != assignment
            assignment = updated
            var sum = [(Double, Double, Double, Int)](repeating: (0, 0, 0, 0), count: k)
            for i in 0..<n {
                let c = assignment[i]
                sum[c].0 += Double(samples.l[i])
                sum[c].1 += Double(samples.a[i])
                sum[c].2 += Double(samples.b[i])
                sum[c].3 += 1
            }
            for c in 0..<k {
                if sum[c].3 > 0 {
                    centers.l[c] = Float(sum[c].0 / Double(sum[c].3))
                    centers.a[c] = Float(sum[c].1 / Double(sum[c].3))
                    centers.b[c] = Float(sum[c].2 / Double(sum[c].3))
                } else {
                    var worst = 0
                    var worstDistance: Float = -1
                    for i in 0..<n {
                        let j = assignment[i]
                        let dl = samples.l[i] - centers.l[j], da = samples.a[i] - centers.a[j], db = samples.b[i] - centers.b[j]
                        let d = dl * dl + da * da + db * db
                        if d > worstDistance {
                            worstDistance = d
                            worst = i
                        }
                    }
                    centers.l[c] = samples.l[worst]
                    centers.a[c] = samples.a[worst]
                    centers.b[c] = samples.b[worst]
                }
            }
            if !changed { break }
        }
        return centers
    }

    static func evenSample(_ indices: [Int], count: Int, phase: Double) -> [Int] {
        guard indices.count > count else { return indices }
        let step = Double(indices.count) / Double(count)
        return (0..<count).map { indices[min(indices.count - 1, Int((Double($0) + phase) * step))] }
    }

    static func meanDeltaE(_ indices: [Int], planes: ColorPlanes, palette: [SRGB8], centers: OkPoints) -> Double {
        let labs = palette.map(ColorMath.lab)
        let sums = Parallel.map(Parallel.workers) { worker -> Double in
            var sum = 0.0
            var i = worker
            while i < indices.count {
                let p = indices[i]
                let k = nearest(planes.okL[p], planes.okA[p], planes.okB[p], centers)
                sum += Double(ColorMath.deltaE2000(planes.labL[p], planes.labA[p], planes.labB[p],
                                                   Float(labs[k].L), Float(labs[k].a), Float(labs[k].b)))
                i += Parallel.workers
            }
            return sum
        }
        return sums.reduce(0, +) / Double(max(1, indices.count))
    }

    /// Chooses the smallest K in `colorRange` whose fitted mean CIEDE2000 ≤ `target` (or forces `fixedK`),
    /// labels the fit pixels and assigns excluded foreground pixels with a neighbour-constrained mode filter.
    static func quantize(planes: ColorPlanes, foreground: [Bool], fit: [Bool], colorRange: ClosedRange<Int>,
                         target: Double, fixedK: Int? = nil, sampleSize: Int = 40_000) -> Quantization {
        let n = planes.width * planes.height
        var fitIndices: [Int] = []
        for i in 0..<n where fit[i] { fitIndices.append(i) }
        if fitIndices.isEmpty {
            for i in 0..<n where foreground[i] { fitIndices.append(i) }
        }
        let fitSample = evenSample(fitIndices, count: sampleSize, phase: 0.25)
        let evalSample = evenSample(fitIndices, count: sampleSize * 3 / 2, phase: 0.75)
        var rgb: [UInt8] = []
        rgb.reserveCapacity(fitSample.count * 3)
        var samples = OkPoints()
        for p in fitSample {
            rgb.append(contentsOf: planes.rgb[(p * 3)..<(p * 3 + 3)])
            samples.append((planes.okL[p], planes.okA[p], planes.okB[p]))
        }
        let maxColors = fixedK ?? colorRange.upperBound
        let wu = wuPalettes(rgb: rgb, maxColors: max(1, maxColors))
        var deltaEByK: [Int: Double] = [:]
        var chosen: (k: Int, palette: [SRGB8], centers: OkPoints)?
        let candidates = fixedK.map { [$0] } ?? Array(colorRange)
        for k in candidates {
            var initial = OkPoints()
            for color in wu[min(k, wu.count) - 1] {
                let ok = ColorMath.oklab(color)
                initial.append((Float(ok.L), Float(ok.a), Float(ok.b)))
            }
            let centers = kMeans(samples, initial: initial)
            let palette = (0..<centers.count).map {
                ColorMath.srgb(Oklab(Double(centers.l[$0]), Double(centers.a[$0]), Double(centers.b[$0])))
            }
            let error = meanDeltaE(evalSample, planes: planes, palette: palette, centers: centers)
            deltaEByK[k] = error
            chosen = (k, palette, centers)
            if error <= target { break }
        }
        let (k, palette, centers) = chosen!

        let labels = Buffer<Int32>(count: n, value: -1)
        Parallel.forEachChunk(n) { range in
            for i in range where fit[i] {
                labels[i] = Int32(nearest(planes.okL[i], planes.okA[i], planes.okB[i], centers))
            }
        }
        var result = labels.array
        modeFill(&result, foreground: foreground, width: planes.width, height: planes.height,
                 planes: planes, centers: centers)
        return Quantization(palette: palette, labels: result, k: k, deltaEByK: deltaEByK)
    }

    /// Labels unlabelled foreground pixels in waves from labelled ones, using the most frequent label among
    /// already-labelled 8-neighbours (ties broken by colour distance). Unreachable pixels get the nearest colour.
    static func modeFill(_ labels: inout [Int32], foreground: [Bool], width: Int, height: Int,
                         planes: ColorPlanes, centers: OkPoints) {
        var frontier: [Int] = []
        var queued = [Bool](repeating: false, count: width * height)
        func enqueueNeighbours(of p: Int, into list: inout [Int]) {
            let x = p % width, y = p / width
            for dy in -1...1 {
                for dx in -1...1 where dx != 0 || dy != 0 {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
                    let q = ny * width + nx
                    if foreground[q], labels[q] < 0, !queued[q] {
                        queued[q] = true
                        list.append(q)
                    }
                }
            }
        }
        for p in 0..<(width * height) where labels[p] >= 0 { enqueueNeighbours(of: p, into: &frontier) }
        var counts = [Int](repeating: 0, count: centers.count)
        while !frontier.isEmpty {
            var assignments: [(Int, Int32)] = []
            assignments.reserveCapacity(frontier.count)
            for p in frontier {
                let x = p % width, y = p / width
                var touched: [Int] = []
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, nx < width, ny >= 0, ny < height else { continue }
                        let l = labels[ny * width + nx]
                        if l >= 0 {
                            if counts[Int(l)] == 0 { touched.append(Int(l)) }
                            counts[Int(l)] += 1
                        }
                    }
                }
                var best = -1
                var bestScore = (-1, Float.infinity)
                for l in touched {
                    let dl = planes.okL[p] - centers.l[l], da = planes.okA[p] - centers.a[l], db = planes.okB[p] - centers.b[l]
                    let distance = dl * dl + da * da + db * db
                    if counts[l] > bestScore.0 || (counts[l] == bestScore.0 && distance < bestScore.1) {
                        bestScore = (counts[l], distance)
                        best = l
                    }
                    counts[l] = 0
                }
                if best >= 0 { assignments.append((p, Int32(best))) }
            }
            var next: [Int] = []
            for (p, label) in assignments { labels[p] = label }
            for (p, _) in assignments { enqueueNeighbours(of: p, into: &next) }
            frontier = next
        }
        for p in 0..<(width * height) where foreground[p] && labels[p] < 0 {
            labels[p] = Int32(nearest(planes.okL[p], planes.okA[p], planes.okB[p], centers))
        }
    }
}
