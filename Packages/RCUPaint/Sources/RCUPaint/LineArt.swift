import Foundation

public struct LineArtOptions: Codable, Sendable, Equatable {
    /// Pixels with L* at or below this are dark regardless of surroundings.
    public var absoluteDarkL: Double = 25
    /// Pixels darker than the local mean by `localContrast` count as dark up to this L*.
    public var maxLineL: Double = 60
    public var localContrast: Double = 10
    /// Window (odd, px) of the local L* mean.
    public var window: Int = 11
    /// Dark parts with half-width ≤ this become pen strokes; thicker parts are painted as regions.
    public var thinHalfWidth: Double = 2.5
    /// Free skeleton branches shorter than this (px) that hang off a junction are pruned.
    public var spurLength: Double = 3
    /// Free ends closer than this (px) are joined into one stroke.
    public var mergeDistance: Double = 1.5
    /// Maximum turn (degrees) when continuing a stroke through a junction or gap.
    public var joinAngle: Double = 60
    /// RDP tolerance (px) for pen strokes.
    public var simplifyTolerance: Double = 0.5
    /// Allowed number of distinct pen widths.
    public var widthBuckets: ClosedRange<Int> = 2...4
    /// Bucketing stops at the smallest count whose length-weighted mean width error is below this (px).
    public var maxBucketError: Double = 0.3
    /// Number of distinct line colours.
    public var lineColors: Int = 6
    /// Strokes whose estimated width is below this are dropped (too faint to matter).
    public var minStrokeWidth: Double = 0.6
    /// Narrowest pen width used.
    public var minPenWidth: Double = 1

    public init() {}
}

struct LineMasks: Sendable {
    var dark: [Bool]
    var thin: [Bool]
    var thick: [Bool]
}

struct PenStroke: Sendable {
    var colorIndex: Int
    var width: Double
    var points: [Point]
}

struct LineArtResult: Sendable {
    var strokes: [PenStroke]
    var palette: [SRGB8]
    var widthBuckets: [Double]
}

public enum LineArt {
    /// The dark-line mask used for line art extraction and for the line F-score.
    public static func darkMask(of image: RGBAImage, options: LineArtOptions = .init()) -> BitMask {
        let planes = ColorPlanes(image: image, over: .white)
        let values = darkMask(planes: planes, foreground: image.alphaMask().values, options: options)
        return BitMask(width: image.width, height: image.height, values: values)
    }

    static func darkMask(planes: ColorPlanes, foreground: [Bool], options: LineArtOptions) -> [Bool] {
        let w = planes.width, h = planes.height
        let iw = w + 1
        var sum = [Double](repeating: 0, count: iw * (h + 1))
        var count = [Int32](repeating: 0, count: iw * (h + 1))
        for y in 0..<h {
            var rowSum = 0.0
            var rowCount: Int32 = 0
            for x in 0..<w {
                let i = y * w + x
                if foreground[i] {
                    rowSum += Double(planes.labL[i])
                    rowCount += 1
                }
                sum[(y + 1) * iw + x + 1] = sum[y * iw + x + 1] + rowSum
                count[(y + 1) * iw + x + 1] = count[y * iw + x + 1] + rowCount
            }
        }
        let r = options.window / 2
        var dark = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let y0 = max(0, y - r), y1 = min(h, y + r + 1)
            for x in 0..<w {
                let i = y * w + x
                guard foreground[i] else { continue }
                let l = Double(planes.labL[i])
                if l <= options.absoluteDarkL {
                    dark[i] = true
                    continue
                }
                guard l <= options.maxLineL else { continue }
                let x0 = max(0, x - r), x1 = min(w, x + r + 1)
                let s = sum[y1 * iw + x1] - sum[y0 * iw + x1] - sum[y1 * iw + x0] + sum[y0 * iw + x0]
                let c = count[y1 * iw + x1] - count[y0 * iw + x1] - count[y1 * iw + x0] + count[y0 * iw + x0]
                if c > 0, l <= s / Double(c) - options.localContrast { dark[i] = true }
            }
        }
        return dark
    }

    /// Splits the dark mask into thin parts (pen strokes) and thick parts (painted as regions).
    static func masks(planes: ColorPlanes, foreground: [Bool], options: LineArtOptions) -> LineMasks {
        let w = planes.width, h = planes.height
        let dark = darkMask(planes: planes, foreground: foreground, options: options)
        let inside = DistanceTransform.distances(features: dark.map { !$0 }, width: w, height: h)
        let coreThreshold = Float(options.thinHalfWidth + 0.5)
        let core = (0..<(w * h)).map { dark[$0] && inside[$0] > coreThreshold }
        let toCore = DistanceTransform.distances(features: core, width: w, height: h)
        let reach = Float(options.thinHalfWidth + 1)
        var thin = dark, thick = [Bool](repeating: false, count: w * h)
        for i in 0..<(w * h) where dark[i] && toCore[i] <= reach {
            thick[i] = true
            thin[i] = false
        }
        return LineMasks(dark: dark, thin: thin, thick: thick)
    }

    /// Traces thin dark parts into pen strokes. `underLuma` is the luma of the region colour that will be painted
    /// beneath each pixel; widths are chosen so each stroke's integrated darkness matches the reference.
    static func extract(planes: ColorPlanes, masks: LineMasks, underLuma: [Float],
                        options: LineArtOptions) -> LineArtResult {
        let w = planes.width, h = planes.height
        let skeleton = Skeleton.thin(masks.thin, width: w, height: h)
        var chains = pruneSpurs(Skeleton.trace(skeleton, width: w, height: h), maxLength: options.spurLength)
        guard !chains.isEmpty else { return LineArtResult(strokes: [], palette: [], widthBuckets: []) }

        // Line colour: median Oklab of the darkest pixel around each skeleton pixel, clustered into a small palette.
        let chainColors = chains.map { chainColor($0, planes: planes, thin: masks.thin) }
        let lengths = chains.map { max(1, Polyline.length($0.points)) }
        let palette = linePalette(chainColors, weights: lengths, count: options.lineColors)
        let paletteLuma = palette.map { Float(ColorMath.luma($0)) }
        let chainPalette = chainColors.map { color in
            palette.indices.min { okDistance(palette[$0], color) < okDistance(palette[$1], color) }!
        }

        // Coverage-weighted width per skeleton pixel (Voronoi attribution to the nearest skeleton pixel).
        var owner = [Int32](repeating: -1, count: w * h)
        for (c, chain) in chains.enumerated() {
            for p in chain.pixels where owner[p] < 0 { owner[p] = Int32(c) }
        }
        let nearest = DistanceTransform.compute(features: skeleton, width: w, height: h, nearest: true)
        var zone = masks.thin
        for y in 0..<h {
            for x in 0..<w where masks.thin[y * w + x] {
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let nx = x + dx, ny = y + dy
                    if nx >= 0, nx < w, ny >= 0, ny < h, !masks.thick[ny * w + nx] { zone[ny * w + nx] = true }
                }
            }
        }
        var coverage = [Float](repeating: 0, count: w * h)
        var offsetX = [Float](repeating: 0, count: w * h), offsetY = offsetX
        let reach = Float((options.thinHalfWidth + 1.5) * (options.thinHalfWidth + 1.5))
        for i in 0..<(w * h) where zone[i] && nearest.squared[i] <= reach {
            let s = Int(nearest.nearest![i])
            guard s >= 0, owner[s] >= 0 else { continue }
            let strokeLuma = paletteLuma[chainPalette[Int(owner[s])]]
            let under = underLuma[i]
            let contrast = under - strokeLuma
            guard contrast > 8 else { continue }
            let c = max(0, min(1, (under - planes.luma[i]) / contrast))
            coverage[s] += c
            offsetX[s] += c * Float(i % w - s % w)
            offsetY[s] += c * Float(i / w - s / w)
        }

        // Sub-pixel centrelines: shift each vertex along the normal to the darkness centroid of its neighbourhood.
        for c in chains.indices {
            let chain = chains[c]
            let n = chain.pixels.count
            guard n >= 3 else { continue }
            var shifted = chain.points
            for k in 0..<n {
                if (k == 0 && chain.startNode >= 0) || (k == n - 1 && chain.endNode >= 0) { continue }
                var sc: Float = 0, sx: Float = 0, sy: Float = 0
                for j in max(0, k - 2)...min(n - 1, k + 2) {
                    let p = chain.pixels[j]
                    sc += coverage[p]
                    sx += offsetX[p] + coverage[p] * Float(p % w - chain.pixels[k] % w)
                    sy += offsetY[p] + coverage[p] * Float(p / w - chain.pixels[k] / w)
                }
                guard sc > 0.5 else { continue }
                let a = chain.points[max(0, k - 2)], b = chain.points[min(n - 1, k + 2)]
                let dx = b.x - a.x, dy = b.y - a.y, length = hypot(dx, dy)
                guard length > 0 else { continue }
                let nx = -dy / length, ny = dx / length
                let offset = max(-1, min(1, Double(sx / sc) * nx + Double(sy / sc) * ny))
                shifted[k] = Point(chain.points[k].x + nx * offset, chain.points[k].y + ny * offset)
            }
            chains[c].points = shifted
        }

        // Per-chain smoothed widths, then global bucketing.
        var vertexWidths: [[Double]] = []
        for chain in chains {
            let n = chain.pixels.count
            var steps = [Double](repeating: 1, count: n)
            for k in 0..<n {
                let a = chain.points[max(0, k - 1)], b = chain.points[min(n - 1, k + 1)]
                steps[k] = n == 1 ? 1 : max(1, a.distance(to: b) / Double(min(n - 1, k + 1) - max(0, k - 1)))
            }
            var widths = [Double](repeating: 0, count: n)
            for k in 0..<n {
                var c = 0.0, l = 0.0
                for j in max(0, k - 3)...min(n - 1, k + 3) {
                    c += Double(coverage[chain.pixels[j]])
                    l += steps[j]
                }
                widths[k] = c / l
            }
            // Free ends collect the coverage of the line's cap; reuse the width found just inside the end.
            if !chain.isClosed && n > 2 {
                let typical = widths.sorted()[n / 2]
                let reach = min(typical / 2 + 4, Polyline.length(chain.points) / 3)
                if chain.startNode < 0, let inner = (0..<n).first(where: { chain.points[$0].distance(to: chain.points[0]) > reach }) {
                    for k in 0..<inner { widths[k] = widths[inner] }
                }
                if chain.endNode < 0,
                   let inner = (0..<n).reversed().first(where: { chain.points[$0].distance(to: chain.points[n - 1]) > reach }) {
                    for k in (inner + 1)..<n { widths[k] = widths[inner] }
                }
            }
            vertexWidths.append(widths)
        }
        var samples: [(Double, Double)] = []
        for (c, widths) in vertexWidths.enumerated() {
            let mean = widths.reduce(0, +) / Double(max(1, widths.count))
            guard mean >= options.minStrokeWidth else { continue }
            for value in widths { samples.append((max(options.minPenWidth, value), lengths[c] / Double(widths.count))) }
        }
        let buckets = widthBuckets(samples, options: options)
        guard !buckets.isEmpty else { return LineArtResult(strokes: [], palette: palette, widthBuckets: []) }

        // Split chains where the bucket changes; drop faint chains.
        var pieces: [Piece] = []
        for (c, chain) in chains.enumerated() {
            let widths = vertexWidths[c]
            let mean = widths.reduce(0, +) / Double(max(1, widths.count))
            guard mean >= options.minStrokeWidth else { continue }
            var labels = widths.map { nearestBucket(max(options.minPenWidth, $0), buckets) }
            labels = smoothRuns(labels, minRun: 10)
            var start = 0
            for k in 1...labels.count where k == labels.count || labels[k] != labels[start] {
                let end = min(k, labels.count - 1)
                var points = Array(chain.points[start...end])
                if points.count == 1 && chain.points.count > 1 && end + 1 < chain.points.count {
                    points.append(chain.points[end + 1])
                }
                pieces.append(Piece(points: points, color: chainPalette[c], bucket: labels[start],
                                    startNode: start == 0 ? chain.startNode : -1,
                                    endNode: k == labels.count ? chain.endNode : -1,
                                    closed: chain.isClosed && start == 0 && k == labels.count))
                start = k
            }
        }
        chains.removeAll()

        let joined = join(pieces, options: options)
        var strokes = joined.map { piece -> PenStroke in
            let simplified = piece.closed && piece.points.count > 3
                ? Polyline.simplifyClosed(Array(piece.points.dropLast()), tolerance: options.simplifyTolerance)
                : Polyline.simplify(piece.points, tolerance: options.simplifyTolerance)
            return PenStroke(colorIndex: piece.color, width: buckets[piece.bucket], points: simplified)
        }
        strokes = orderStrokes(strokes)
        return LineArtResult(strokes: strokes, palette: palette, widthBuckets: buckets)
    }

    // MARK: Helpers

    struct Piece {
        var points: [Point]
        var color: Int
        var bucket: Int
        var startNode: Int
        var endNode: Int
        var closed: Bool
    }

    static func pruneSpurs(_ chains: [Skeleton.Chain], maxLength: Double) -> [Skeleton.Chain] {
        var junctionDegree: [Int: Int] = [:]
        for chain in chains {
            if chain.startNode >= 0 { junctionDegree[chain.startNode, default: 0] += 1 }
            if chain.endNode >= 0 { junctionDegree[chain.endNode, default: 0] += 1 }
        }
        return chains.filter { chain in
            let freeStart = chain.startNode < 0, freeEnd = chain.endNode < 0
            guard freeStart != freeEnd, !chain.isClosed else { return true }
            let node = freeStart ? chain.endNode : chain.startNode
            guard (junctionDegree[node] ?? 0) >= 3 else { return true }
            return Polyline.length(chain.points) > maxLength
        }
    }

    static func chainColor(_ chain: Skeleton.Chain, planes: ColorPlanes, thin: [Bool]) -> SRGB8 {
        let w = planes.width, h = planes.height
        var colors: [(Float, Float, Float, Float)] = []
        for p in chain.pixels {
            let x = p % w, y = p / w
            var best = p
            for dy in -1...1 {
                for dx in -1...1 {
                    let nx = x + dx, ny = y + dy
                    guard nx >= 0, nx < w, ny >= 0, ny < h else { continue }
                    let q = ny * w + nx
                    if thin[q], planes.luma[q] < planes.luma[best] { best = q }
                }
            }
            colors.append((planes.luma[best], planes.okL[best], planes.okA[best], planes.okB[best]))
        }
        colors.sort { $0.0 < $1.0 }
        let median = colors[colors.count / 2]
        return ColorMath.srgb(Oklab(Double(median.1), Double(median.2), Double(median.3)))
    }

    static func okDistance(_ a: SRGB8, _ b: SRGB8) -> Double {
        let x = ColorMath.oklab(a), y = ColorMath.oklab(b)
        return (x.L - y.L) * (x.L - y.L) + (x.a - y.a) * (x.a - y.a) + (x.b - y.b) * (x.b - y.b)
    }

    /// Weighted Lloyd clustering in Oklab with farthest-point initialisation (deterministic).
    static func linePalette(_ colors: [SRGB8], weights: [Double], count: Int) -> [SRGB8] {
        let points = colors.map(ColorMath.oklab)
        guard !points.isEmpty else { return [] }
        func d(_ a: Oklab, _ b: Oklab) -> Double {
            (a.L - b.L) * (a.L - b.L) + (a.a - b.a) * (a.a - b.a) + (a.b - b.b) * (a.b - b.b)
        }
        var heaviest = 0
        for i in points.indices where weights[i] > weights[heaviest] { heaviest = i }
        var centers = [points[heaviest]]
        while centers.count < min(count, points.count) {
            var farthest = 0, farthestDistance = -1.0
            for (i, p) in points.enumerated() {
                let value = centers.map { d($0, p) }.min()! * weights[i]
                if value > farthestDistance {
                    farthestDistance = value
                    farthest = i
                }
            }
            centers.append(points[farthest])
        }
        for _ in 0..<20 {
            var sums = [(Double, Double, Double, Double)](repeating: (0, 0, 0, 0), count: centers.count)
            for (i, p) in points.enumerated() {
                let k = centers.indices.min { d(centers[$0], p) < d(centers[$1], p) }!
                sums[k].0 += p.L * weights[i]
                sums[k].1 += p.a * weights[i]
                sums[k].2 += p.b * weights[i]
                sums[k].3 += weights[i]
            }
            for k in centers.indices where sums[k].3 > 0 {
                centers[k] = Oklab(sums[k].0 / sums[k].3, sums[k].1 / sums[k].3, sums[k].2 / sums[k].3)
            }
        }
        var palette: [SRGB8] = []
        for center in centers.sorted(by: { $0.L < $1.L }) {
            let color = ColorMath.srgb(center)
            if !palette.contains(where: { ColorMath.deltaE2000($0, color) < 4 }) { palette.append(color) }
        }
        return palette
    }

    static func widthBuckets(_ samples: [(Double, Double)], options: LineArtOptions) -> [Double] {
        guard !samples.isEmpty else { return [] }
        let distinct = Set(samples.map { ($0.0 * 4).rounded() })
        var best: [Double] = []
        for k in options.widthBuckets {
            var centers = kMeans1D(samples, k: min(k, max(1, distinct.count)))
            centers = centers.map { max(options.minPenWidth, ($0 * 4).rounded() / 4) }
            centers = Array(Set(centers)).sorted()
            best = centers
            let total = samples.reduce(0) { $0 + $1.1 }
            let error = samples.reduce(0) { sum, s in sum + s.1 * abs(s.0 - centers[nearestBucket(s.0, centers)]) }
            if error / total <= options.maxBucketError { break }
        }
        return best
    }

    static func kMeans1D(_ samples: [(Double, Double)], k: Int) -> [Double] {
        let sorted = samples.sorted { $0.0 < $1.0 }
        let total = sorted.reduce(0) { $0 + $1.1 }
        var centers: [Double] = []
        var cumulative = 0.0, next = 0
        for s in sorted {
            cumulative += s.1
            while next < k && cumulative >= total * (Double(next) + 0.5) / Double(k) {
                centers.append(s.0)
                next += 1
            }
        }
        while centers.count < k { centers.append(sorted.last!.0) }
        for _ in 0..<30 {
            var sums = [(Double, Double)](repeating: (0, 0), count: k)
            for s in sorted {
                let j = nearestBucket(s.0, centers)
                sums[j].0 += s.0 * s.1
                sums[j].1 += s.1
            }
            for j in 0..<k where sums[j].1 > 0 { centers[j] = sums[j].0 / sums[j].1 }
        }
        return centers
    }

    static func nearestBucket(_ value: Double, _ buckets: [Double]) -> Int {
        buckets.indices.min { abs(buckets[$0] - value) < abs(buckets[$1] - value) }!
    }

    /// Replaces runs shorter than `minRun` by the label of the longer neighbouring run.
    static func smoothRuns(_ labels: [Int], minRun: Int) -> [Int] {
        guard labels.count > minRun else {
            let counts = Dictionary(labels.map { ($0, 1) }, uniquingKeysWith: +)
            let majority = counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }!.key
            return labels.map { _ in majority }
        }
        var result = labels
        var changed = true
        while changed {
            changed = false
            var runs: [(start: Int, length: Int, label: Int)] = []
            for (i, label) in result.enumerated() {
                if let last = runs.last, last.label == label { runs[runs.count - 1].length += 1 } else {
                    runs.append((i, 1, label))
                }
            }
            guard runs.count > 1 else { break }
            if let index = runs.indices.filter({ runs[$0].length < minRun }).min(by: { runs[$0].length < runs[$1].length }) {
                let left = index > 0 ? runs[index - 1] : nil, right = index + 1 < runs.count ? runs[index + 1] : nil
                let target = (left?.length ?? -1) >= (right?.length ?? -1) ? left!.label : right!.label
                for i in runs[index].start..<(runs[index].start + runs[index].length) { result[i] = target }
                changed = true
            }
        }
        return result
    }

    /// Joins pieces through shared junctions and across small gaps when colour, width and direction agree.
    static func join(_ pieces: [Piece], options: LineArtOptions) -> [Piece] {
        let n = pieces.count
        guard n > 1 else { return pieces }
        // End e = 2*piece + (0 start | 1 end); link[e] = partner end.
        var link = [Int](repeating: -1, count: 2 * n)
        func endPoint(_ e: Int) -> Point { e % 2 == 0 ? pieces[e / 2].points.first! : pieces[e / 2].points.last! }
        func direction(_ e: Int) -> Point {
            let pts = pieces[e / 2].points
            guard pts.count > 1 else { return .zero }
            let origin = e % 2 == 0 ? pts.first! : pts.last!
            var target = origin
            var travelled = 0.0
            let sequence = e % 2 == 0 ? Array(pts) : pts.reversed()
            for (a, b) in zip(sequence, sequence.dropFirst()) {
                travelled += a.distance(to: b)
                target = b
                if travelled >= 4 { break }
            }
            let d = target - origin, length = hypot(d.x, d.y)
            return length > 0 ? d * (1 / length) : .zero
        }
        let cosLimit = cos(options.joinAngle * .pi / 180)
        func compatible(_ a: Int, _ b: Int) -> Double? {
            let pa = pieces[a / 2], pb = pieces[b / 2]
            guard a / 2 != b / 2, pa.color == pb.color, pa.bucket == pb.bucket, !pa.closed, !pb.closed else { return nil }
            let da = direction(a), db = direction(b)
            let straightness = -(da.x * db.x + da.y * db.y)
            return straightness >= cosLimit ? straightness : nil
        }
        // Junction pairing.
        var byNode: [Int: [Int]] = [:]
        for (i, piece) in pieces.enumerated() {
            if piece.startNode >= 0 { byNode[piece.startNode, default: []].append(2 * i) }
            if piece.endNode >= 0 { byNode[piece.endNode, default: []].append(2 * i + 1) }
        }
        for node in byNode.keys.sorted() {
            let ends = byNode[node]!
            var candidates: [(Double, Int, Int)] = []
            for i in ends.indices {
                for j in ends.indices where j > i {
                    if let score = compatible(ends[i], ends[j]) { candidates.append((score, ends[i], ends[j])) }
                }
            }
            for (_, a, b) in candidates.sorted(by: { $0.0 > $1.0 }) where link[a] < 0 && link[b] < 0 {
                link[a] = b
                link[b] = a
            }
        }
        // Gap merging between remaining free ends.
        let cell = max(1.0, options.mergeDistance)
        var grid: [Int64: [Int]] = [:]
        func key(_ p: Point) -> (Int, Int) { (Int(floor(p.x / cell)), Int(floor(p.y / cell))) }
        for e in 0..<(2 * n) where link[e] < 0 {
            let k = key(endPoint(e))
            grid[Int64(k.0) << 32 | Int64(UInt32(bitPattern: Int32(k.1))), default: []].append(e)
        }
        var gapCandidates: [(Double, Int, Int)] = []
        for e in 0..<(2 * n) where link[e] < 0 {
            let p = endPoint(e), k = key(p)
            for dx in -1...1 {
                for dy in -1...1 {
                    let gk = Int64(k.0 + dx) << 32 | Int64(UInt32(bitPattern: Int32(k.1 + dy)))
                    for f in grid[gk] ?? [] where f > e && link[f] < 0 {
                        let distance = p.distance(to: endPoint(f))
                        guard distance <= options.mergeDistance, let score = compatible(e, f) else { continue }
                        gapCandidates.append((distance - score, e, f))
                    }
                }
            }
        }
        for (_, a, b) in gapCandidates.sorted(by: { $0.0 < $1.0 }) where link[a] < 0 && link[b] < 0 {
            link[a] = b
            link[b] = a
        }
        // Assemble linked pieces.
        var used = [Bool](repeating: false, count: n)
        var result: [Piece] = []
        func assemble(from startEnd: Int) {
            // startEnd is a free end; walk through the chain of links.
            var piece = pieces[startEnd / 2]
            var points = startEnd % 2 == 0 ? piece.points : piece.points.reversed()
            used[startEnd / 2] = true
            var exitEnd = startEnd ^ 1
            var closed = false
            while link[exitEnd] >= 0 {
                let entry = link[exitEnd]
                if used[entry / 2] {
                    closed = entry / 2 == startEnd / 2
                    break
                }
                used[entry / 2] = true
                let next = pieces[entry / 2]
                let nextPoints = entry % 2 == 0 ? next.points : next.points.reversed()
                if let last = points.last, let first = nextPoints.first, last.distance(to: first) < 1e-9 {
                    points.append(contentsOf: nextPoints.dropFirst())
                } else {
                    points.append(contentsOf: nextPoints)
                }
                exitEnd = entry ^ 1
            }
            piece.points = points
            piece.closed = closed
            if closed, let first = points.first, let last = points.last, first.distance(to: last) > 1e-9 {
                piece.points.append(first)
            }
            result.append(piece)
        }
        for e in 0..<(2 * n) where link[e] < 0 && !used[e / 2] { assemble(from: e) }
        for i in 0..<n where !used[i] { assemble(from: 2 * i) }
        return result
    }

    /// Groups by colour, then width, and orders each group by nearest neighbour (reversing strokes as needed).
    static func orderStrokes(_ strokes: [PenStroke]) -> [PenStroke] {
        let groups = Dictionary(grouping: strokes.indices) { "\(strokes[$0].colorIndex)|\(strokes[$0].width)" }
        let keys = groups.keys.sorted { a, b in
            let sa = strokes[groups[a]![0]], sb = strokes[groups[b]![0]]
            return (sa.colorIndex, -sa.width) < (sb.colorIndex, -sb.width)
        }
        var result: [PenStroke] = []
        var cursor = Point.zero
        for key in keys {
            let ordered = nearestNeighbourOrder(groups[key]!.map { strokes[$0] }, from: cursor) {
                ($0.points.first!, $0.points.last!)
            } reverse: { stroke in
                var copy = stroke
                copy.points.reverse()
                return copy
            }
            result.append(contentsOf: ordered)
            cursor = ordered.last?.points.last ?? cursor
        }
        return result
    }
}

/// Greedy nearest-neighbour ordering of path-like items, reversing an item when its end is closer.
func nearestNeighbourOrder<T>(_ items: [T], from start: Point, ends: (T) -> (Point, Point),
                              reverse: (T) -> T) -> [T] {
    guard items.count > 1 else { return items }
    let cell = 32.0
    var buckets: [Int64: [Int]] = [:]
    func key(_ x: Int, _ y: Int) -> Int64 { Int64(x) << 32 | Int64(UInt32(bitPattern: Int32(y))) }
    let itemEnds = items.map(ends)
    for (i, e) in itemEnds.enumerated() {
        buckets[key(Int(floor(e.0.x / cell)), Int(floor(e.0.y / cell))), default: []].append(i)
        if e.0 != e.1 { buckets[key(Int(floor(e.1.x / cell)), Int(floor(e.1.y / cell))), default: []].append(i) }
    }
    var used = [Bool](repeating: false, count: items.count)
    var result: [T] = []
    var cursor = start
    var remaining = items.count
    while remaining > 0 {
        var best = -1, bestReversed = false, bestDistance = Double.infinity
        let cx = Int(floor(cursor.x / cell)), cy = Int(floor(cursor.y / cell))
        var radius = 0
        while best < 0 || Double(radius - 1) * cell < bestDistance {
            for gx in (cx - radius)...(cx + radius) {
                for gy in (cy - radius)...(cy + radius) where max(abs(gx - cx), abs(gy - cy)) == radius {
                    for i in buckets[key(gx, gy)] ?? [] where !used[i] {
                        let d0 = cursor.distance(to: itemEnds[i].0), d1 = cursor.distance(to: itemEnds[i].1)
                        if d0 < bestDistance { best = i; bestDistance = d0; bestReversed = false }
                        if d1 < bestDistance { best = i; bestDistance = d1; bestReversed = true }
                    }
                }
            }
            radius += 1
            if radius > 100_000 { break }
        }
        guard best >= 0 else { break }
        used[best] = true
        remaining -= 1
        let item = bestReversed ? reverse(items[best]) : items[best]
        result.append(item)
        cursor = bestReversed ? itemEnds[best].0 : itemEnds[best].1
    }
    return result
}
