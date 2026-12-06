import CoreGraphics
import CoreText
import Foundation
import ImageIO
import RCUCore
import UniformTypeIdentifiers

/// Set-of-Mark grounding: the judge cannot output coordinates, so candidate regions are numbered on the screenshot and
/// the judge answers a choice over the numbers.
public enum MarkOverlay {
    public struct Grounding: Sendable {
        public var rect: ScreenRect
        public var mark: Int
        public var probability: Double
        public var candidates: Int
        public var usage: ModelUsage
    }

    /// Candidate control rectangles: unlabeled accessibility frames plus compact edge blobs found in the image.
    public static func candidates(in image: CapturedImage, region: ScreenRect? = nil, axFrames: [ScreenRect] = [], covered: [ScreenRect] = [],
                                  minSide: Double = 6, maxSide: Double = 90, limit: Int = 60) -> [ScreenRect] {
        let area = region ?? image.frame
        var rects = axFrames.filter { $0.intersection(area) != nil && $0.width >= minSide && $0.height >= minSide && $0.width <= maxSide * 3 && $0.height <= maxSide }
        rects.append(contentsOf: edgeBlobs(image, area: area, minSide: minSide, maxSide: maxSide))
        var merged: [ScreenRect] = []
        for r in rects.sorted(by: { $0.area < $1.area }) {
            if merged.contains(where: { m in
                guard let i = m.intersection(r) else { return false }
                return i.area > 0.6 * min(m.area, r.area)
            }) { continue }
            merged.append(r)
        }
        // Unlabeled controls are what marks are for: blobs inside a control accessibility already names, and word-like
        // strips (text), rank behind compact uncovered shapes.
        let controls = covered.filter { $0.width <= 300 && $0.height <= 60 }
        func rank(_ r: ScreenRect) -> Int {
            let inControl = controls.contains { $0.contains(r.center) }
            let wordLike = max(r.width, r.height) / max(1, min(r.width, r.height)) > 2.5 && min(r.width, r.height) < 18
            return (inControl ? 2 : 0) + (wordLike ? 1 : 0)
        }
        return Array(merged.sorted { (rank($0), $0.minY, $0.minX) < (rank($1), $1.minY, $1.minX) }.prefix(limit))
            .sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
    }

    /// Connected components of strong edges on a 1-point grid, returned as screen rects.
    static func edgeBlobs(_ image: CapturedImage, area: ScreenRect, minSide: Double, maxSide: Double) -> [ScreenRect] {
        guard let a = area.intersection(image.frame) else { return [] }
        let step = max(1, Int(image.scale.rounded()))
        let x0 = Int((a.minX - image.origin.x) * image.scale), y0 = Int((a.minY - image.origin.y) * image.scale)
        let w = Int(a.width * image.scale) / step, h = Int(a.height * image.scale) / step
        guard w > 2, h > 2 else { return [] }
        var luma = [Float](repeating: 0, count: w * h)
        image.pixels.withUnsafeBufferPointer { px in
            for y in 0..<h {
                for x in 0..<w {
                    let i = ((y0 + y * step) * image.width + (x0 + x * step)) * 4
                    guard i + 2 < px.count else { continue }
                    luma[y * w + x] = 0.299 * Float(px[i]) + 0.587 * Float(px[i + 1]) + 0.114 * Float(px[i + 2])
                }
            }
        }
        var grad = [Float](repeating: 0, count: w * h)
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let gx = luma[y * w + x + 1] - luma[y * w + x - 1]
                let gy = luma[(y + 1) * w + x] - luma[(y - 1) * w + x]
                grad[y * w + x] = abs(gx) + abs(gy)
            }
        }
        // Tile-adaptive threshold per 64×64 tile: `max(16, p90(grad) * 1.4)` on textured regions, flooring at 16
        // on flat UI surfaces (`p50 <= 2`) so dark-mode `#303030` on `#1d1d1d` controls (Δluma ≈ 19) are detected.
        var edge = [Bool](repeating: false, count: w * h)
        let tile = 64
        var hist = [Int](repeating: 0, count: 512)
        var ty = 1
        while ty < h - 1 {
            let yEnd = min(h - 1, ty + tile)
            var tx = 1
            while tx < w - 1 {
                let xEnd = min(w - 1, tx + tile)
                for k in 0..<hist.count { hist[k] = 0 }
                var total = 0
                for y in ty..<yEnd {
                    let row = y * w
                    for x in tx..<xEnd {
                        let bin = min(511, max(0, Int(grad[row + x].rounded())))
                        hist[bin] += 1
                        total += 1
                    }
                }
                var acc = 0
                var p50: Float = 0
                var p90: Float = 0
                let target50 = max(1, (total * 50 + 99) / 100)
                let target90 = max(1, (total * 90 + 99) / 100)
                var got50 = false
                for b in 0..<hist.count {
                    acc += hist[b]
                    if !got50 && acc >= target50 { p50 = Float(b); got50 = true }
                    if acc >= target90 { p90 = Float(b); break }
                }
                let threshold: Float = p50 <= 2 ? 16.0 : max(16.0, p90 * 1.4)
                for y in ty..<yEnd {
                    let row = y * w
                    for x in tx..<xEnd {
                        edge[row + x] = grad[row + x] > threshold
                    }
                }
                tx = xEnd
            }
            ty = yEnd
        }
        var label = [Int32](repeating: 0, count: w * h)
        var next: Int32 = 0
        var boxes: [(Int, Int, Int, Int, Int)] = []
        var stack: [Int] = []
        for start in 0..<(w * h) where edge[start] && label[start] == 0 {
            next += 1
            label[start] = next
            stack.append(start)
            var minX = w, minY = h, maxX = 0, maxY = 0, count = 0
            while let p = stack.popLast() {
                let px = p % w, py = p / w
                count += 1
                minX = min(minX, px); maxX = max(maxX, px); minY = min(minY, py); maxY = max(maxY, py)
                for dy in -2...2 {
                    for dx in -2...2 {
                        let nx = px + dx, ny = py + dy
                        guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                        let q = ny * w + nx
                        if edge[q] && label[q] == 0 { label[q] = next; stack.append(q) }
                    }
                }
            }
            boxes.append((minX, minY, maxX, maxY, count))
        }
        let ptPerCell = Double(step) / image.scale
        return boxes.compactMap { b in
            let rw = Double(b.2 - b.0 + 1) * ptPerCell, rh = Double(b.3 - b.1 + 1) * ptPerCell
            guard rw >= minSide, rh >= minSide, rw <= maxSide, rh <= maxSide, b.4 >= 8 else { return nil }
            return ScreenRect(x: a.minX + Double(b.0) * ptPerCell - 1, y: a.minY + Double(b.1) * ptPerCell - 1, width: rw + 2, height: rh + 2)
        }
    }

    /// Draws numbered boxes on a copy of the image and returns it as JPEG.
    public static func render(_ image: CapturedImage, marks: [ScreenRect], crop: ScreenRect? = nil, maxSide: Int = 2048) -> Data? {
        var frame = crop.flatMap { $0.intersection(image.frame) } ?? image.frame
        // Give thin strips some vertical context so tags stay legible and the scene is recognizable.
        if frame.height < frame.width / 4 {
            let pad = min(frame.width / 4, 120) - frame.height / 2
            frame = ScreenRect(x: frame.minX, y: frame.minY - pad, width: frame.width, height: frame.height + 2 * pad).intersection(image.frame) ?? frame
        }
        let px0 = Int((frame.minX - image.origin.x) * image.scale), py0 = Int((frame.minY - image.origin.y) * image.scale)
        let pw = Int(frame.width * image.scale), ph = Int(frame.height * image.scale)
        let f = min(1.0, Double(maxSide) / Double(max(pw, ph)))
        let ow = max(1, Int(Double(pw) * f)), oh = max(1, Int(Double(ph) * f))
        guard let provider = CGDataProvider(data: Data(image.pixels) as CFData),
              let full = CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: image.width * 4,
                                 space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let cropped = full.cropping(to: CGRect(x: px0, y: py0, width: pw, height: ph)),
              let ctx = CGContext(data: nil, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: ow, height: oh))
        let s = f * image.scale
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, max(12, 9 * s), nil)
        for (i, r) in marks.enumerated() {
            let x = (r.minX - frame.minX) * s, y = Double(oh) - (r.maxY - frame.minY) * s
            let rect = CGRect(x: x, y: y, width: r.width * s, height: r.height * s)
            ctx.setStrokeColor(CGColor(red: 1, green: 0, blue: 0.2, alpha: 1))
            ctx.setLineWidth(max(1.5, s))
            ctx.stroke(rect)
            let text = "\(i + 1)" as CFString
            let attr = NSAttributedString(string: text as String, attributes: [kCTFontAttributeName as NSAttributedString.Key: font,
                                                                                kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(red: 1, green: 1, blue: 1, alpha: 1)])
            let line = CTLineCreateWithAttributedString(attr)
            let bounds = CTLineGetBoundsWithOptions(line, [])
            let tag = CGRect(x: rect.minX, y: rect.maxY, width: bounds.width + 4, height: bounds.height + 2)
            ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0.2, alpha: 1))
            ctx.fill(tag)
            ctx.textPosition = CGPoint(x: tag.minX + 2, y: tag.minY + 2 - bounds.minY)
            CTLineDraw(line, ctx)
        }
        guard let out = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    /// A JPEG of one candidate with padding, so the judge sees the control itself at a legible size.
    static func tile(_ image: CapturedImage, _ r: ScreenRect, side: Int = 112) -> Data? {
        let pad = max(4, max(r.width, r.height) * 0.25)
        let frame = r.insetBy(-pad)
        guard let provider = CGDataProvider(data: Data(image.pixels) as CFData),
              let full = CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: image.width * 4,
                                 space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let f = frame.intersection(image.frame),
              let cropped = full.cropping(to: CGRect(x: (f.minX - image.origin.x) * image.scale, y: (f.minY - image.origin.y) * image.scale,
                                                     width: f.width * image.scale, height: f.height * image.scale)) else { return nil }
        let k = Double(side) / Double(max(cropped.width, cropped.height))
        let w = max(1, Int(Double(cropped.width) * k)), h = max(1, Int(Double(cropped.height) * k))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    /// Asks the judge which candidate matches `description`: a marked overview for context plus one cropped tile per
    /// candidate, each preceded by its number (more reliable than reading small tags on a full screenshot).
    /// `refine` splits a chosen box that may hold several parts into quarters (see `refine`); a failed refinement
    /// keeps the whole box.
    public static func ground(_ description: String, image: CapturedImage, candidates: [ScreenRect], crop: ScreenRect? = nil,
                              refine: Bool = true, judge: Judge, sessionId: String) async throws -> Grounding? {
        guard !candidates.isEmpty, let marked = render(image, marks: candidates, crop: crop) else { return nil }
        var options: [String: String] = ["none": "none of the candidates"]
        var state: [JudgeItem] = [.text("Overview: the app window with numbered red boxes around candidate controls."), .jpeg(marked),
                                  .text("Close-ups of each candidate follow, each preceded by its number.")]
        for (i, r) in candidates.enumerated() {
            options["\(i + 1)"] = "candidate \(i + 1)"
            if let t = tile(image, r) {
                state.append(.text("Candidate \(i + 1):"))
                state.append(.jpeg(t))
            }
        }
        let q = Question.choice("mark", "Which candidate is: \(description)? Judge mainly from the close-ups.", options)
        let verdict = try await judge.decide(state: state, questions: [q], sessionId: sessionId)
        // "none", an unknown number or a choice without its probability selects nothing.
        guard case .choice(let c, let probs, _) = verdict.answers["mark"], let n = Int(c), n >= 1, n <= candidates.count,
              let p = probs[c], p.isFinite, p > 0, p <= 1 else { return nil }
        var g = Grounding(rect: candidates[n - 1], mark: n, probability: p, candidates: candidates.count, usage: verdict.usage)
        guard refine else { return g }
        let fine: (rect: ScreenRect, usage: ModelUsage)?
        do {
            fine = try await Self.refine(description, image: image, box: g.rect, judge: judge, sessionId: sessionId)
        } catch {
            if error is CancellationError || Task.isCancelled { throw error }
            fine = nil
        }
        if let fine {
            g.rect = fine.rect
            g.usage.latencyMs += fine.usage.latencyMs
            g.usage.inputTokens += fine.usage.inputTokens
            g.usage.outputTokens += fine.usage.outputTokens
            g.usage.cost += fine.usage.cost
            g.usage.costReported = g.usage.costReported && fine.usage.costReported
        }
        return g
    }

    /// Coarse-to-fine: a chosen box large enough to hold several parts (a split button or grouped icons) is split
    /// into quadrants, and the judge picks the one that is the described control, or keeps the whole box.
    static func refine(_ description: String, image: CapturedImage, box: ScreenRect, judge: Judge,
                       sessionId: String) async throws -> (rect: ScreenRect, usage: ModelUsage)? {
        guard box.width >= 20, box.height >= 20, box.width <= 120, box.height <= 120 else { return nil }
        let hw = box.width / 2, hh = box.height / 2
        let quads = [ScreenRect(x: box.x, y: box.y, width: hw, height: hh), ScreenRect(x: box.x + hw, y: box.y, width: hw, height: hh),
                     ScreenRect(x: box.x, y: box.y + hh, width: hw, height: hh), ScreenRect(x: box.x + hw, y: box.y + hh, width: hw, height: hh)]
        guard let marked = render(image, marks: quads, crop: box.insetBy(-max(box.width, box.height)), maxSide: 768) else { return nil }
        let options: [String: String] = ["whole": "the whole box is one control", "1": "top-left quarter", "2": "top-right quarter",
                                         "3": "bottom-left quarter", "4": "bottom-right quarter"]
        let q = Question.choice("part", "The numbered boxes split one control area into quarters. Which quarter is exactly: \(description)? " +
                                "Answer whole if the entire area is that single control.", options)
        let verdict = try await judge.decide(state: [.text("Close-up of a control area split into four numbered quarters."), .jpeg(marked)],
                                             questions: [q], sessionId: sessionId)
        guard case .choice(let c, let probs, _) = verdict.answers["part"], let n = Int(c), (1...4).contains(n),
              (probs[c] ?? 0) >= 0.5 else { return nil }
        return (quads[n - 1], verdict.usage)
    }
}
