import Foundation

/// Oriented marching squares on samples at integer grid positions; the region with values ≥ level lies on the
/// right of every traced contour (clockwise on screen around high values, y down).
enum MarchingSquares {
    struct Contour {
        var points: [Point]
        var isClosed: Bool
    }

    private enum Edge: Int { case top, right, bottom, left }

    private static let table: [[(Edge, Edge)]] = [
        [], [(.top, .left)], [(.right, .top)], [(.right, .left)],
        [(.bottom, .right)], [], [(.bottom, .top)], [(.bottom, .left)],
        [(.left, .bottom)], [(.top, .bottom)], [], [(.right, .bottom)],
        [(.left, .right)], [(.top, .right)], [(.left, .top)], [],
    ]

    /// Traces contours at `level` over the given cells (cell index = j * width + i for the square with corners
    /// (i, j) … (i + 1, j + 1)); pass nil to process every cell. Open contours end where the cell set ends.
    static func contours(values: [Float], width: Int, height: Int, level: Float, cells: [Int]?) -> [Contour] {
        var next: [Int: Int] = [:]
        var hasPrevious = Set<Int>()
        var positions: [Int: Point] = [:]

        func edgeID(_ i: Int, _ j: Int, _ edge: Edge) -> Int {
            switch edge {
            case .top: 2 * (j * width + i)
            case .bottom: 2 * ((j + 1) * width + i)
            case .left: 2 * (j * width + i) + 1
            case .right: 2 * (j * width + i + 1) + 1
            }
        }
        func position(_ i: Int, _ j: Int, _ edge: Edge) -> Point {
            let (ax, ay, bx, by): (Int, Int, Int, Int)
            switch edge {
            case .top: (ax, ay, bx, by) = (i, j, i + 1, j)
            case .bottom: (ax, ay, bx, by) = (i, j + 1, i + 1, j + 1)
            case .left: (ax, ay, bx, by) = (i, j, i, j + 1)
            case .right: (ax, ay, bx, by) = (i + 1, j, i + 1, j + 1)
            }
            let a = values[ay * width + ax], b = values[by * width + bx]
            let t = Double(max(0, min(1, (level - a) / (b - a))))
            return Point(Double(ax) + t * Double(bx - ax), Double(ay) + t * Double(by - ay))
        }
        func process(_ i: Int, _ j: Int) {
            let tl = values[j * width + i], tr = values[j * width + i + 1]
            let br = values[(j + 1) * width + i + 1], bl = values[(j + 1) * width + i]
            let index = (tl >= level ? 1 : 0) | (tr >= level ? 2 : 0) | (br >= level ? 4 : 0) | (bl >= level ? 8 : 0)
            var segments = table[index]
            if index == 5 || index == 10 {
                let centerInside = (tl + tr + br + bl) / 4 >= level
                if index == 5 {
                    segments = centerInside ? [(.top, .right), (.bottom, .left)] : [(.top, .left), (.bottom, .right)]
                } else {
                    segments = centerInside ? [(.left, .top), (.right, .bottom)] : [(.right, .top), (.left, .bottom)]
                }
            }
            for (from, to) in segments {
                let a = edgeID(i, j, from), b = edgeID(i, j, to)
                next[a] = b
                hasPrevious.insert(b)
                if positions[a] == nil { positions[a] = position(i, j, from) }
                if positions[b] == nil { positions[b] = position(i, j, to) }
            }
        }
        if let cells {
            for cell in cells { process(cell % width, cell / width) }
        } else {
            for j in 0..<(height - 1) {
                for i in 0..<(width - 1) { process(i, j) }
            }
        }

        var contours: [Contour] = []
        var visited = Set<Int>()
        func follow(from start: Int) -> Contour {
            var points = [positions[start]!]
            visited.insert(start)
            var current = start
            while let following = next[current] {
                points.append(positions[following]!)
                if following == start { return Contour(points: points, isClosed: true) }
                guard visited.insert(following).inserted else { break }
                current = following
            }
            return Contour(points: points, isClosed: false)
        }
        for start in next.keys.sorted() where !hasPrevious.contains(start) && !visited.contains(start) {
            contours.append(follow(from: start))
        }
        for start in next.keys.sorted() where !visited.contains(start) {
            contours.append(follow(from: start))
        }
        return contours
    }
}
