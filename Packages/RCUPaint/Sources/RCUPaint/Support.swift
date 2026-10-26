import Foundation

/// A point in continuous image space: pixel (i, j) covers [i, i+1) × [j, j+1), origin top-left, y down.
/// Encoded as a two-element JSON array `[x, y]` to keep plans compact.
public struct Point: Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }

    public init(x: Double, y: Double) {
        self.init(x, y)
    }

    public static let zero = Point(0, 0)

    public func distance(to other: Point) -> Double {
        hypot(x - other.x, y - other.y)
    }

    static func + (a: Point, b: Point) -> Point { Point(a.x + b.x, a.y + b.y) }
    static func - (a: Point, b: Point) -> Point { Point(a.x - b.x, a.y - b.y) }
    static func * (a: Point, s: Double) -> Point { Point(a.x * s, a.y * s) }
}

extension Point: Codable {
    public init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        x = try container.decode(Double.self)
        y = try container.decode(Double.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(x)
        try container.encode(y)
    }
}

/// A rectangle in continuous coordinates (image pixels or screen points, depending on context).
public struct Rect: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
}

/// An inclusive rectangle of whole pixels.
public struct PixelRect: Hashable, Codable, Sendable {
    public var minX: Int
    public var minY: Int
    public var maxX: Int
    public var maxY: Int

    public init(minX: Int, minY: Int, maxX: Int, maxY: Int) {
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
    }

    public var width: Int { maxX - minX + 1 }
    public var height: Int { maxY - minY + 1 }
    public var area: Int { width * height }

    public func contains(x: Int, y: Int) -> Bool {
        x >= minX && x <= maxX && y >= minY && y <= maxY
    }

    public func intersects(_ other: PixelRect) -> Bool {
        minX <= other.maxX && other.minX <= maxX && minY <= other.maxY && other.minY <= maxY
    }

    func expanded(by margin: Int, width w: Int, height h: Int) -> PixelRect {
        PixelRect(minX: max(0, minX - margin), minY: max(0, minY - margin),
                  maxX: min(w - 1, maxX + margin), maxY: min(h - 1, maxY + margin))
    }

    mutating func include(x: Int, y: Int) {
        minX = min(minX, x)
        minY = min(minY, y)
        maxX = max(maxX, x)
        maxY = max(maxY, y)
    }

    static let empty = PixelRect(minX: .max, minY: .max, maxX: .min, maxY: .min)
    var isEmpty: Bool { minX > maxX || minY > maxY }
}

/// A binary mask with the same dimensions as an image, row-major.
public struct BitMask: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public var values: [Bool]

    public init(width: Int, height: Int, value: Bool = false) {
        self.width = width
        self.height = height
        values = Array(repeating: value, count: width * height)
    }

    public init(width: Int, height: Int, values: [Bool]) {
        precondition(values.count == width * height, "mask size mismatch")
        self.width = width
        self.height = height
        self.values = values
    }

    public subscript(x: Int, y: Int) -> Bool {
        get { values[y * width + x] }
        set { values[y * width + x] = newValue }
    }

    public var count: Int { values.reduce(0) { $0 + ($1 ? 1 : 0) } }

    public var bounds: PixelRect? {
        var rect = PixelRect.empty
        for y in 0..<height {
            for x in 0..<width where values[y * width + x] {
                rect.include(x: x, y: y)
            }
        }
        return rect.isEmpty ? nil : rect
    }
}

extension BitMask: Codable {
    enum CodingKeys: String, CodingKey { case width, height, bits }

    /// Bits are packed row-major, most significant bit first, and base64-encoded.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        width = try c.decode(Int.self, forKey: .width)
        height = try c.decode(Int.self, forKey: .height)
        let packed = Data(base64Encoded: try c.decode(String.self, forKey: .bits)) ?? Data()
        let bytes = [UInt8](packed)
        var values = [Bool](repeating: false, count: width * height)
        for i in values.indices where i / 8 < bytes.count {
            let mask: UInt8 = 0x80 >> UInt8(i % 8)
            values[i] = bytes[i / 8] & mask != 0
        }
        self.values = values
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        var bytes = [UInt8](repeating: 0, count: (values.count + 7) / 8)
        for (i, value) in values.enumerated() where value {
            let mask: UInt8 = 0x80 >> UInt8(i % 8)
            bytes[i / 8] |= mask
        }
        try c.encode(Data(bytes).base64EncodedString(), forKey: .bits)
    }
}

/// Wraps a non-Sendable value (typically an unsafe pointer into a buffer whose disjoint ranges are written
/// by parallel workers) so it can be captured by concurrent closures.
struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// A fixed-size heap buffer that parallel workers may write through (each worker owns disjoint indices).
final class Buffer<Element>: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<Element>
    let count: Int

    init(count: Int, value: Element) {
        self.count = count
        pointer = .allocate(capacity: max(1, count))
        pointer.initialize(repeating: value, count: count)
    }

    init(_ array: [Element]) {
        count = array.count
        pointer = .allocate(capacity: max(1, count))
        array.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { pointer.initialize(from: base, count: count) }
        }
    }

    deinit {
        pointer.deinitialize(count: count)
        pointer.deallocate()
    }

    subscript(index: Int) -> Element {
        get { pointer[index] }
        set { pointer[index] = newValue }
    }

    var array: [Element] { Array(UnsafeBufferPointer(start: pointer, count: count)) }
}

enum Parallel {
    static let workers = max(1, ProcessInfo.processInfo.activeProcessorCount)

    /// Splits `0..<count` into contiguous chunks and runs them concurrently.
    static func forEachChunk(_ count: Int, minChunk: Int = 2048, _ body: (Range<Int>) -> Void) {
        guard count > 0 else { return }
        let chunks = max(1, min(workers * 3, count / max(1, minChunk)))
        if chunks == 1 {
            body(0..<count)
            return
        }
        withoutActuallyEscaping(body) { escaping in
            let work = UncheckedSendable(escaping)
            DispatchQueue.concurrentPerform(iterations: chunks) { index in
                work.value((count * index / chunks)..<(count * (index + 1) / chunks))
            }
        }
    }

    /// Runs `body` for every index concurrently and collects results in index order.
    static func map<T>(_ count: Int, _ body: (Int) -> T) -> [T] {
        guard count > 0 else { return [] }
        let results = Buffer<T?>(count: count, value: nil)
        withoutActuallyEscaping(body) { escaping in
            let work = UncheckedSendable(escaping)
            DispatchQueue.concurrentPerform(iterations: count) { index in
                results[index] = work.value(index)
            }
        }
        return (0..<count).map { results[$0]! }
    }
}

enum Polyline {
    /// Ramer–Douglas–Peucker simplification of an open polyline; endpoints are kept.
    static func simplify(_ points: [Point], tolerance: Double) -> [Point] {
        guard points.count > 2, tolerance > 0 else { return points }
        var keep = Array(repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]
        while let (first, last) = stack.popLast() {
            guard last > first + 1 else { continue }
            let a = points[first], b = points[last]
            var maxDistance = -1.0
            var index = first
            for i in (first + 1)..<last {
                let d = segmentDistance(points[i], a, b)
                if d > maxDistance {
                    maxDistance = d
                    index = i
                }
            }
            if maxDistance > tolerance {
                keep[index] = true
                stack.append((first, index))
                stack.append((index, last))
            }
        }
        return points.indices.compactMap { keep[$0] ? points[$0] : nil }
    }

    /// Simplifies a closed ring given without a repeated endpoint; the result repeats its first point at the end.
    static func simplifyClosed(_ ring: [Point], tolerance: Double) -> [Point] {
        guard ring.count > 3 else { return ring + (ring.first.map { [$0] } ?? []) }
        let start = ring[0]
        var far = 1
        var farDistance = -1.0
        for i in 1..<ring.count {
            let d = ring[i].distance(to: start)
            if d > farDistance {
                farDistance = d
                far = i
            }
        }
        let first = simplify(Array(ring[0...far]), tolerance: tolerance)
        let second = simplify(Array(ring[far...]) + [start], tolerance: tolerance)
        return first + second.dropFirst()
    }

    static func segmentDistance(_ p: Point, _ a: Point, _ b: Point) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 1e-12 else { return p.distance(to: a) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    static func length(_ points: [Point]) -> Double {
        zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
    }
}
