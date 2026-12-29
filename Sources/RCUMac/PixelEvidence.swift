import CoreGraphics
import Foundation
import RCUCore

extension Picture {
    func targetWidth(at point: ScreenPoint) -> Double? {
        let neighborhood = ScreenRect(x: point.x - 42, y: point.y - 42, width: 84, height: 84)
        guard let rect = view.bounds.intersection(neighborhood), let raster = try? Raster(self, in: rect) else { return nil }
        let x = Int((point.x - raster.bounds.x) * Double(raster.width) / raster.bounds.width)
        let y = Int((point.y - raster.bounds.y) * Double(raster.height) / raster.bounds.height)
        guard (0..<raster.width).contains(x), (0..<raster.height).contains(y) else { return nil }
        let center = 4 * (y * raster.width + x)
        func extent(_ dx: Int, _ dy: Int) -> Int? {
            for step in 1...40 {
                let i = x + dx * step
                let j = y + dy * step
                guard (0..<raster.width).contains(i), (0..<raster.height).contains(j) else { return nil }
                if raster.distance(center, raster, 4 * (j * raster.width + i)) > 100 { return step }
            }
            return nil
        }
        let widths = [(1, 0), (0, 1)].compactMap { dx, dy -> Int? in
            guard let a = extent(dx, dy), let b = extent(-dx, -dy) else { return nil }
            return a + b - 1
        }
        return widths.min().map { Double(max(6, $0)) }
    }

    func cropped(to rect: ScreenRect) throws -> Picture {
        guard let box = view.bounds.intersection(rect), box.area >= rect.area - 0.001 else {
            throw DesktopError.destinationChanged("area left the captured view")
        }
        let sx = Double(view.width) / view.bounds.width
        let sy = Double(view.height) / view.bounds.height
        let pixels = CGRect(
            x: (box.x - view.bounds.x) * sx, y: (box.y - view.bounds.y) * sy,
            width: box.width * sx, height: box.height * sy
        ).integral
        guard let crop = image.cropping(to: pixels) else { throw DesktopError.failed("area capture failed") }
        return Picture(
            image: crop,
            bounds: ScreenRect(
                x: view.bounds.x + pixels.minX / sx, y: view.bounds.y + pixels.minY / sy,
                width: Double(crop.width) / sx, height: Double(crop.height) / sy))
    }
}

struct Raster: Sendable {
    let width: Int
    let height: Int
    let bytes: [UInt8]
    let bounds: ScreenRect

    init(_ picture: Picture, in area: ScreenRect, limit: Int = 320) throws {
        let crop = try picture.cropped(to: area)
        let bounds = crop.view.bounds
        let scale = min(1, Double(limit) / max(bounds.width, bounds.height))
        let w = max(1, Int((bounds.width * scale).rounded()))
        let h = max(1, Int((bounds.height * scale).rounded()))
        var data = [UInt8](repeating: 0, count: w * h * 4)
        try data.withUnsafeMutableBytes { raw in
            guard
                let ctx = CGContext(
                    data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else {
                throw DesktopError.failed("cannot inspect target")
            }
            ctx.interpolationQuality = .medium
            ctx.draw(crop.image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        self.width = w
        self.height = h
        self.bounds = bounds
        self.bytes = data
    }

    func changed(from prior: Raster) -> Bool {
        guard bounds == prior.bounds, width == prior.width, height == prior.height else { return false }
        let threshold = max(1, width * height / 250)
        var changed = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            if distance(i, prior, i) > 65 {
                changed += 1
                if changed >= threshold { return true }
            }
        }
        return false
    }

    func distance(_ a: Int, _ other: Raster, _ b: Int) -> Int {
        abs(Int(bytes[a]) - Int(other.bytes[b])) + abs(Int(bytes[a + 1]) - Int(other.bytes[b + 1]))
            + abs(Int(bytes[a + 2]) - Int(other.bytes[b + 2]))
    }

    func displacement(from old: Raster, horizontal: Bool) -> Int? {
        guard old.bounds == bounds, old.width == width, old.height == height else { return nil }
        let n = horizontal ? width : height
        let span = n / 3
        guard span > 3 else { return nil }
        var best = Double.infinity
        var runner = Double.infinity
        var zero = Double.infinity
        var shift = 0
        for delta in -span...span {
            var cost = 0
            let offset = delta * (horizontal ? 4 : width * 4)
            let x0 = horizontal ? span : 0
            let y0 = horizontal ? 0 : span
            for y in stride(from: y0, to: height - y0, by: 3) {
                for x in stride(from: x0, to: width - x0, by: 3) {
                    let i = (y * width + x) * 4
                    cost += distance(i, old, i + offset)
                }
            }
            let score = Double(cost)
            if delta == 0 { zero = score }
            if score < best {
                runner = best
                best = score
                shift = delta
            } else {
                runner = min(score, runner)
            }
        }
        guard best < zero * 0.6, best < runner * 0.92 else { return nil }
        return Int((Double(shift) * (horizontal ? bounds.width : bounds.height) / Double(n)).rounded())
    }
}

struct VisualLock: Sendable {
    private let original: Raster
    private let area: ScreenRect
    private let x: Int
    private let y: Int
    private let offsets: [Int]
    private let origin: ScreenPoint
    private let radius: Int

    init(_ picture: Picture, at point: ScreenPoint) throws {
        guard let box = picture.view.bounds.intersection(.init(x: point.x - 132, y: point.y - 132, width: 264, height: 264))
        else {
            throw DesktopError.refused("no visible feature")
        }
        let raster = try Raster(picture, in: box)
        let px = Int((point.x - raster.bounds.x) * Double(raster.width) / raster.bounds.width)
        let py = Int((point.y - raster.bounds.y) * Double(raster.height) / raster.bounds.height)
        let r = min(13, px, py, raster.width - 1 - px, raster.height - 1 - py)
        guard r >= 6 else { throw DesktopError.refused("too little surrounding detail") }
        var samples = [Int]()
        let center = 4 * (py * raster.width + px)
        var contrast = 0
        for j in stride(from: -r, through: r, by: 2) {
            for i in stride(from: -r, through: r, by: 2) {
                let offset = 4 * (j * raster.width + i)
                samples.append(offset)
                contrast += raster.distance(center, raster, center + offset)
            }
        }
        guard contrast > 35 * samples.count else { throw DesktopError.refused("visual target lacks contrast") }
        area = box
        original = raster
        origin = point
        x = px
        y = py
        radius = r
        offsets = samples.sorted {
            raster.distance(center, raster, center + $0) > raster.distance(center, raster, center + $1)
        }
        _ = try locate(in: raster)
    }

    func locate(in picture: Picture) throws -> ScreenPoint {
        try locate(in: Raster(picture, in: area))
    }

    private func locate(in raster: Raster) throws -> ScreenPoint {
        guard raster.width == original.width, raster.height == original.height,
            raster.bounds == original.bounds
        else { throw DesktopError.destinationChanged("target view changed") }
        let src = 4 * (y * raster.width + x)
        let cap = offsets.count * 38
        var best = cap
        var bx = 0
        var by = 0
        var matches = [(x: Int, y: Int, score: Int)]()
        for row in radius..<(raster.height - radius) {
            if row % 8 == 0 { try OperationContext.checkLive() }
            for col in radius..<(raster.width - radius) {
                let at = 4 * (row * raster.width + col)
                var cost = 0
                for offset in offsets {
                    cost += original.distance(src + offset, raster, at + offset)
                    if cost >= cap { break }
                }
                if cost < cap {
                    matches.append((col, row, cost))
                    if cost < best {
                        best = cost
                        bx = col
                        by = row
                    }
                }
            }
        }
        guard best <= 22 * offsets.count,
            !matches.contains(where: {
                (abs($0.x - bx) > 4 || abs($0.y - by) > 4) && $0.score <= best + offsets.count * 12
            })
        else { throw DesktopError.destinationChanged("visual target lost or ambiguous") }
        return ScreenPoint(
            x: origin.x + Double(bx - x) * raster.bounds.width / Double(raster.width),
            y: origin.y + Double(by - y) * raster.bounds.height / Double(raster.height))
    }
}
