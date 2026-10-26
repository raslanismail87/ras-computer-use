import Foundation

/// 4-connected components of a label map (background label -1 included) with hole containment data.
struct RegionMap: Sendable {
    struct Component: Sendable {
        var label: Int32
        var area: Int
        var bounds: PixelRect
    }

    struct Hole: Sendable {
        var owner: Int
        var ownerLabel: Int32
        var area: Int
        /// Bit k set when palette label k occurs inside the hole.
        var contentLabels: UInt64
        var containsBackground: Bool
    }

    let width: Int
    let height: Int
    var labels: [Int32]
    var componentOf: [Int32]
    var components: [Component]
    var holes: [Hole] = []

    init(labels: [Int32], width: Int, height: Int) {
        self.width = width
        self.height = height
        self.labels = labels
        (componentOf, components) = Self.connectedComponents(labels, width: width, height: height)
    }

    static func connectedComponents(_ labels: [Int32], width: Int, height: Int) -> ([Int32], [Component]) {
        var componentOf = [Int32](repeating: -1, count: width * height)
        var components: [Component] = []
        var stack: [Int] = []
        for start in 0..<(width * height) where componentOf[start] < 0 {
            let label = labels[start]
            let id = Int32(components.count)
            var component = Component(label: label, area: 0, bounds: .empty)
            componentOf[start] = id
            stack.append(start)
            while let p = stack.popLast() {
                let x = p % width, y = p / width
                component.area += 1
                component.bounds.include(x: x, y: y)
                if x > 0, componentOf[p - 1] < 0, labels[p - 1] == label { componentOf[p - 1] = id; stack.append(p - 1) }
                if x + 1 < width, componentOf[p + 1] < 0, labels[p + 1] == label { componentOf[p + 1] = id; stack.append(p + 1) }
                if y > 0, componentOf[p - width] < 0, labels[p - width] == label {
                    componentOf[p - width] = id
                    stack.append(p - width)
                }
                if y + 1 < height, componentOf[p + width] < 0, labels[p + width] == label {
                    componentOf[p + width] = id
                    stack.append(p + width)
                }
            }
            components.append(component)
        }
        return (componentOf, components)
    }

    /// Merges components smaller than `minArea` into the neighbour sharing the longest boundary (ties: nearest
    /// palette colour), except salient specks that differ from all foreground neighbours by more than
    /// `salientDeltaE` and have at least `salientMinPixels` pixels. Returns the merged label map.
    static func mergeSpecks(labels: [Int32], width: Int, height: Int, palette: [SRGB8], minArea: Int,
                            salientDeltaE: Double, salientMinPixels: Int) -> [Int32] {
        guard minArea > 1 else { return labels }
        let (componentOf, components) = connectedComponents(labels, width: width, height: height)
        let count = components.count
        var adjacency = [[Int32: Int]](repeating: [:], count: count)
        func touch(_ a: Int32, _ b: Int32) {
            guard a != b else { return }
            adjacency[Int(a)][b, default: 0] += 1
            adjacency[Int(b)][a, default: 0] += 1
        }
        for y in 0..<height {
            for x in 0..<width {
                let p = y * width + x
                if x + 1 < width { touch(componentOf[p], componentOf[p + 1]) }
                if y + 1 < height { touch(componentOf[p], componentOf[p + width]) }
            }
        }
        let labs = palette.map(ColorMath.lab)
        var parent = Array(0..<count)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        var area = components.map(\.area)
        let order = (0..<count).filter { components[$0].area < minArea }.sorted { (components[$0].area, $0) < (components[$1].area, $1) }
        for c in order where find(c) == c && area[c] < minArea {
            var shared: [Int: Int] = [:]
            for (neighbour, length) in adjacency[c] {
                let root = find(Int(neighbour))
                if root != c { shared[root, default: 0] += length }
            }
            guard !shared.isEmpty else { continue }
            let label = components[c].label
            let foregroundNeighbours = shared.keys.filter { components[$0].label >= 0 }
            if label >= 0, area[c] >= salientMinPixels, !foregroundNeighbours.isEmpty {
                let closest = foregroundNeighbours.map {
                    ColorMath.deltaE2000(labs[Int(label)], labs[Int(components[$0].label)])
                }.min()!
                if closest > salientDeltaE { continue }
            }
            let pool = foregroundNeighbours.isEmpty ? Array(shared.keys) : foregroundNeighbours
            let target = pool.max { a, b in
                if shared[a]! != shared[b]! { return shared[a]! < shared[b]! }
                let da = label >= 0 && components[a].label >= 0
                    ? ColorMath.deltaE2000(labs[Int(label)], labs[Int(components[a].label)]) : 0
                let db = label >= 0 && components[b].label >= 0
                    ? ColorMath.deltaE2000(labs[Int(label)], labs[Int(components[b].label)]) : 0
                return da != db ? da > db : a > b
            }!
            parent[c] = target
            area[target] += area[c]
            if adjacency[c].count > adjacency[target].count { adjacency.swapAt(c, target) }
            for (key, value) in adjacency[c] { adjacency[target][key, default: 0] += value }
            adjacency[c] = [:]
        }
        var merged = labels
        for p in 0..<(width * height) {
            let root = find(Int(componentOf[p]))
            merged[p] = components[root].label
        }
        return merged
    }

    /// Finds holes (8-connected complement pockets not reaching the bounding box) of every component with at
    /// least `minArea` pixels and records which labels they contain.
    mutating func analyzeHoles(minArea: Int = 8) {
        var holes: [Hole] = []
        for (c, component) in components.enumerated() where component.label >= 0 && component.area >= minArea {
            let b = component.bounds
            guard b.width > 2, b.height > 2 else { continue }
            let lw = b.width + 2, lh = b.height + 2
            var state = [Int8](repeating: 0, count: lw * lh)  // 0 unknown, 1 member, 2 outside, 3 hole
            for y in b.minY...b.maxY {
                for x in b.minX...b.maxX where componentOf[y * width + x] == Int32(c) {
                    state[(y - b.minY + 1) * lw + (x - b.minX + 1)] = 1
                }
            }
            var stack = [0]
            state[0] = 2
            while let p = stack.popLast() {
                let x = p % lw, y = p / lw
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, nx < lw, ny >= 0, ny < lh else { continue }
                        let q = ny * lw + nx
                        if state[q] == 0 {
                            state[q] = 2
                            stack.append(q)
                        }
                    }
                }
            }
            for start in 0..<(lw * lh) where state[start] == 0 {
                var hole = Hole(owner: c, ownerLabel: component.label, area: 0, contentLabels: 0, containsBackground: false)
                state[start] = 3
                stack = [start]
                while let p = stack.popLast() {
                    let x = p % lw, y = p / lw
                    let global = (y - 1 + b.minY) * width + (x - 1 + b.minX)
                    hole.area += 1
                    let label = labels[global]
                    if label < 0 { hole.containsBackground = true } else if label < 64 { hole.contentLabels |= 1 << UInt64(label) }
                    for dy in -1...1 {
                        for dx in -1...1 where dx != 0 || dy != 0 {
                            let q = (y + dy) * lw + (x + dx)
                            if state[q] == 0 {
                                state[q] = 3
                                stack.append(q)
                            }
                        }
                    }
                }
                holes.append(hole)
            }
        }
        self.holes = holes
    }
}
