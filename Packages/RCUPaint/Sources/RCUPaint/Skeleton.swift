import Foundation

/// Zhang–Suen thinning and skeleton-graph tracing on a pixel mask.
enum Skeleton {
    struct Chain {
        /// Skeleton pixels in order (global indices, row-major in the source image).
        var pixels: [Int]
        /// Pixel-centre points; junction chains start/end at the junction centroid.
        var points: [Point]
        /// Junction id at each end, or -1 for a free end (endpoint or cycle).
        var startNode: Int
        var endNode: Int
        var isClosed: Bool
    }

    /// Thins `mask` (width × height) to an 8-connected one-pixel skeleton.
    static func thin(_ mask: [Bool], width: Int, height: Int) -> [Bool] {
        let pw = width + 2, ph = height + 2
        var grid = [UInt8](repeating: 0, count: pw * ph)
        var active: [Int] = []
        for y in 0..<height {
            for x in 0..<width where mask[y * width + x] {
                let p = (y + 1) * pw + x + 1
                grid[p] = 1
                active.append(p)
            }
        }
        let offsets = [-pw, -pw + 1, 1, pw + 1, pw, pw - 1, -1, -pw - 1]
        var changed = true
        var deletions: [Int] = []
        while changed {
            changed = false
            for step in 0..<2 {
                deletions.removeAll(keepingCapacity: true)
                for p in active where grid[p] == 1 {
                    var n = [UInt8](repeating: 0, count: 8)
                    var count = 0
                    for k in 0..<8 {
                        n[k] = grid[p + offsets[k]]
                        count += Int(n[k])
                    }
                    guard count >= 2, count <= 6 else { continue }
                    var transitions = 0
                    for k in 0..<8 where n[k] == 0 && n[(k + 1) % 8] == 1 { transitions += 1 }
                    guard transitions == 1 else { continue }
                    if step == 0 {
                        guard n[0] * n[2] * n[4] == 0, n[2] * n[4] * n[6] == 0 else { continue }
                    } else {
                        guard n[0] * n[2] * n[6] == 0, n[0] * n[4] * n[6] == 0 else { continue }
                    }
                    deletions.append(p)
                }
                if !deletions.isEmpty {
                    changed = true
                    for p in deletions { grid[p] = 0 }
                }
            }
            active.removeAll { grid[$0] == 0 }
        }
        // Remove pixels that are not needed for 8-connectivity (staircases ZS leaves two pixels thick).
        var removed = true
        while removed {
            removed = false
            for p in active where grid[p] == 1 {
                var n = [UInt8](repeating: 0, count: 8)
                var count = 0
                for k in 0..<8 {
                    n[k] = grid[p + offsets[k]]
                    count += Int(n[k])
                }
                if count >= 2 && eightComponents(n) == 1 {
                    grid[p] = 0
                    removed = true
                }
            }
            active.removeAll { grid[$0] == 0 }
        }
        var out = [Bool](repeating: false, count: width * height)
        for y in 0..<height {
            for x in 0..<width where grid[(y + 1) * pw + x + 1] == 1 { out[y * width + x] = true }
        }
        return out
    }

    /// Number of 8-connected components among the set neighbours (ring order N, NE, E, SE, S, SW, W, NW).
    static func eightComponents(_ n: [UInt8]) -> Int {
        var parent = Array(0..<8)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { i = parent[i] }
            return i
        }
        func union(_ a: Int, _ b: Int) {
            guard n[a] == 1, n[b] == 1 else { return }
            parent[find(a)] = find(b)
        }
        for k in 0..<8 { union(k, (k + 1) % 8) }
        for k in stride(from: 0, to: 8, by: 2) { union(k, (k + 2) % 8) }
        return (0..<8).filter { n[$0] == 1 && find($0) == $0 }.count
    }

    /// Traces a one-pixel skeleton into chains between endpoints and junctions (plus closed cycles).
    static func trace(_ skeleton: [Bool], width: Int, height: Int) -> [Chain] {
        func neighbours(_ p: Int) -> [Int] {
            let x = p % width, y = p / width
            var result: [Int] = []
            result.reserveCapacity(8)
            for dy in -1...1 {
                let ny = y + dy
                guard ny >= 0, ny < height else { continue }
                for dx in -1...1 where dx != 0 || dy != 0 {
                    let nx = x + dx
                    if nx >= 0, nx < width, skeleton[ny * width + nx] { result.append(ny * width + nx) }
                }
            }
            return result
        }
        func center(_ p: Int) -> Point { Point(Double(p % width) + 0.5, Double(p / width) + 0.5) }

        var pixels: [Int] = []
        for i in 0..<(width * height) where skeleton[i] { pixels.append(i) }
        var degree = [UInt8](repeating: 0, count: width * height)
        for p in pixels { degree[p] = UInt8(neighbours(p).count) }

        // Junction clusters: 8-connected groups of pixels with degree ≥ 3.
        var cluster = [Int32](repeating: -1, count: width * height)
        var clusterCenters: [Point] = []
        for p in pixels where degree[p] >= 3 && cluster[p] < 0 {
            let id = Int32(clusterCenters.count)
            var stack = [p]
            cluster[p] = id
            var sum = Point.zero
            var count = 0.0
            while let q = stack.popLast() {
                sum = sum + center(q)
                count += 1
                for r in neighbours(q) where degree[r] >= 3 && cluster[r] < 0 {
                    cluster[r] = id
                    stack.append(r)
                }
            }
            clusterCenters.append(sum * (1 / count))
        }

        var visited = [Bool](repeating: false, count: width * height)
        var usedLinks = Set<Int64>()
        func linkKey(_ a: Int, _ b: Int) -> Int64 { Int64(min(a, b)) << 32 | Int64(max(a, b)) }
        var chains: [Chain] = []

        func walk(from start: Int, to first: Int) -> Chain? {
            let startNode = Int(cluster[start])
            if degree[first] != 2 || visited[first] {
                // Direct link between two node pixels.
                guard degree[first] != 2 else { return nil }
                if cluster[first] >= 0 && cluster[first] == cluster[start] { return nil }
                guard usedLinks.insert(linkKey(start, first)).inserted else { return nil }
                return makeChain([start, first], startNode: startNode, endNode: Int(cluster[first]))
            }
            var path = [start, first]
            visited[first] = true
            var previous = start, current = first
            while true {
                let next = neighbours(current).filter { $0 != previous && !(degree[$0] == 2 && visited[$0]) }
                guard let candidate = next.first(where: { degree[$0] != 2 }) ?? next.first else { break }
                path.append(candidate)
                if degree[candidate] != 2 { break }
                visited[candidate] = true
                previous = current
                current = candidate
            }
            let end = path.last!
            let endNode = degree[end] != 2 ? Int(cluster[end]) : -1
            return makeChain(path, startNode: startNode, endNode: endNode)
        }

        func makeChain(_ path: [Int], startNode: Int, endNode: Int) -> Chain {
            var points = path.map(center)
            if startNode >= 0 { points[0] = clusterCenters[startNode] }
            if endNode >= 0 { points[points.count - 1] = clusterCenters[endNode] }
            return Chain(pixels: path, points: points, startNode: startNode, endNode: endNode, isClosed: false)
        }

        for p in pixels where degree[p] != 2 {
            if degree[p] == 0 {
                chains.append(Chain(pixels: [p], points: [center(p)], startNode: -1, endNode: -1, isClosed: false))
                continue
            }
            for q in neighbours(p) {
                if cluster[p] >= 0, cluster[q] == cluster[p] { continue }
                if let chain = walk(from: p, to: q) { chains.append(chain) }
            }
        }
        // Remaining degree-2 pixels form cycles.
        for p in pixels where degree[p] == 2 && !visited[p] {
            visited[p] = true
            var path = [p]
            var previous = -1, current = p
            while true {
                guard let next = neighbours(current).first(where: { $0 != previous && !visited[$0] }) else { break }
                visited[next] = true
                path.append(next)
                previous = current
                current = next
            }
            var points = path.map(center)
            let closed = path.count > 2
            if closed { points.append(points[0]) }
            chains.append(Chain(pixels: path, points: points, startNode: -1, endNode: -1, isClosed: closed))
        }
        return chains
    }
}
