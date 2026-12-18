import Foundation

/// Fast, pixel-only local target detector for 120 Hz closed-loop visual servoing (no oracle geometry).
/// Scans a narrow ROI around the previous/predicted position when locked, falling back to full-frame acquisition on miss.
public struct ColorTargetTracker: Equatable, Sendable {
    public struct Detection: Equatable, Sendable {
        public var center: ScreenPoint
        public var estimatedRadius: Double
        public var pixelCount: Int
        public var boundingBox: ScreenRect

        public init(center: ScreenPoint, estimatedRadius: Double, pixelCount: Int, boundingBox: ScreenRect) {
            self.center = center
            self.estimatedRadius = estimatedRadius
            self.pixelCount = pixelCount
            self.boundingBox = boundingBox
        }
    }

    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8
    /// Maximum per-channel absolute RGB distance considered a match.
    public var tolerance: Int
    public var minPixels: Int
    public var maxPixels: Int

    public init(red: UInt8, green: UInt8, blue: UInt8, tolerance: Int = 45,
                minPixels: Int = 6, maxPixels: Int = 250_000) {
        self.red = red
        self.green = green
        self.blue = blue
        self.tolerance = max(0, tolerance)
        self.minPixels = max(1, minPixels)
        self.maxPixels = max(self.minPixels, maxPixels)
    }

    /// Detects the centroid of matching pixels inside `roi` (in screen points), or the full image when `roi == nil`.
    public func detect(in image: CapturedImage, roi: ScreenRect? = nil, stride step: Int = 1) -> Detection? {
        let w = image.width
        let h = image.height
        let scale = image.scale > 0 ? image.scale : 1.0
        guard w > 0, h > 0, image.pixels.count >= w * h * 4 else { return nil }
        let strideStep = max(1, step)

        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int
        if let roi {
            minX = max(0, Int(floor((roi.minX - image.origin.x) * scale)))
            maxX = min(w - 1, Int(ceil((roi.maxX - image.origin.x) * scale)))
            minY = max(0, Int(floor((roi.minY - image.origin.y) * scale)))
            maxY = min(h - 1, Int(ceil((roi.maxY - image.origin.y) * scale)))
            guard minX <= maxX, minY <= maxY else { return nil }
        } else {
            minX = 0; maxX = w - 1; minY = 0; maxY = h - 1
        }

        let tr = Int(red), tg = Int(green), tb = Int(blue), tol = tolerance
        var sumX = 0.0
        var sumY = 0.0
        var count = 0
        var bx0 = maxX, by0 = maxY, bx1 = minX, by1 = minY

        image.pixels.withUnsafeBufferPointer { buf in
            var y = minY
            while y <= maxY {
                let rowOff = y * w * 4
                var x = minX
                while x <= maxX {
                    let i = rowOff + x * 4
                    let dr = abs(Int(buf[i]) - tr)
                    if dr <= tol {
                        let dg = abs(Int(buf[i + 1]) - tg)
                        if dg <= tol {
                            let db = abs(Int(buf[i + 2]) - tb)
                            if db <= tol {
                                sumX += Double(x) + 0.5
                                sumY += Double(y) + 0.5
                                count += 1
                                if x < bx0 { bx0 = x }
                                if x > bx1 { bx1 = x }
                                if y < by0 { by0 = y }
                                if y > by1 { by1 = y }
                            }
                        }
                    }
                    x += strideStep
                }
                y += strideStep
            }
        }

        let scaledCount = count * strideStep * strideStep
        guard count > 0, scaledCount >= minPixels, scaledCount <= maxPixels else { return nil }

        let cx = image.origin.x + (sumX / Double(count)) / scale
        let cy = image.origin.y + (sumY / Double(count)) / scale
        let bw = Double(bx1 - bx0 + 1) / scale
        let bh = Double(by1 - by0 + 1) / scale
        let radius = max(bw, bh) * 0.5
        let box = ScreenRect(x: image.origin.x + Double(bx0) / scale,
                             y: image.origin.y + Double(by0) / scale,
                             width: bw, height: bh)
        return Detection(center: ScreenPoint(x: cx, y: cy), estimatedRadius: radius,
                         pixelCount: scaledCount, boundingBox: box)
    }
}

/// 2D constant-velocity alpha-beta filter for low-latency predictive target tracking.
public struct AlphaBetaFilter2D: Equatable, Sendable {
    public var alpha: Double
    public var beta: Double
    public private(set) var position: ScreenPoint?
    public private(set) var velocity: ScreenPoint = ScreenPoint(x: 0, y: 0)
    public private(set) var lastTimeSec: Double?
    public private(set) var observationCount: Int = 0

    public init(alpha: Double = 0.7, beta: Double = 0.45) {
        self.alpha = max(0.05, min(1.0, alpha))
        self.beta = max(0.0, min(1.0, beta))
    }

    public mutating func reset() {
        position = nil
        velocity = ScreenPoint(x: 0, y: 0)
        lastTimeSec = nil
        observationCount = 0
    }

    /// Incorporates a new observed screen position at monotonic timestamp `timeSec`.
    /// On a sudden axis bounce (measured displacement reverses strongly against estimated velocity),
    /// snaps that axis's velocity to the observed displacement instead of dragging through the wall.
    public mutating func update(position measured: ScreenPoint, at timeSec: Double) {
        guard let prevPos = position, let prevTime = lastTimeSec else {
            self.position = measured
            self.velocity = ScreenPoint(x: 0, y: 0)
            self.lastTimeSec = timeSec
            self.observationCount = 1
            return
        }
        let dt = timeSec - prevTime
        guard dt > 1e-6 else { return }
        let rawVx = (measured.x - prevPos.x) / dt
        let rawVy = (measured.y - prevPos.y) / dt

        if observationCount == 1 {
            self.position = measured
            self.velocity = ScreenPoint(x: rawVx, y: rawVy)
            self.lastTimeSec = timeSec
            self.observationCount = 2
            return
        }

        // Bounce detection per axis: strong sign reversal of velocity after wall contact.
        let bounceX = (velocity.x * rawVx < 0) && abs(rawVx) > 20 && abs(velocity.x) > 20
        let bounceY = (velocity.y * rawVy < 0) && abs(rawVy) > 20 && abs(velocity.y) > 20

        let predX = prevPos.x + velocity.x * dt
        let predY = prevPos.y + velocity.y * dt
        let rx = measured.x - predX
        let ry = measured.y - predY

        let nextX = bounceX ? measured.x : (predX + alpha * rx)
        let nextY = bounceY ? measured.y : (predY + alpha * ry)
        let nextVx = bounceX ? rawVx : (velocity.x + (beta * rx) / dt)
        let nextVy = bounceY ? rawVy : (velocity.y + (beta * ry) / dt)

        self.position = ScreenPoint(x: nextX, y: nextY)
        self.velocity = ScreenPoint(x: nextVx, y: nextVy)
        self.lastTimeSec = timeSec
        self.observationCount += 1
    }
}

/// Closed-loop local visual servo controller predicting future intercept coordinates (including elastic wall bounces)
/// solely from live pixel frames — designed for 120 Hz tracking of fast moving targets (e.g., 400 pt/s `chase` L4).
public struct VisualServoController: Sendable {
    public struct Observation: Equatable, Sendable {
        public var detection: ColorTargetTracker.Detection
        public var filteredPosition: ScreenPoint
        public var estimatedVelocity: ScreenPoint
        public var timeSec: Double
        public var usedROI: Bool
    }

    public let tracker: any VisualTargetTracker
    public private(set) var frameAgeSec = 0.0
    public private(set) var filter: AlphaBetaFilter2D
    public private(set) var missedFrames: Int = 0
    public private(set) var lastRadius: Double?
    public let maxMissedFrames: Int
    public let minObservationsForVelocity: Int

    public init(tracker: ColorTargetTracker, alpha: Double = 0.75, beta: Double = 0.5,
                maxMissedFrames: Int = 12, minObservationsForVelocity: Int = 2) {
        self.init(tracker: tracker as any VisualTargetTracker, alpha: alpha, beta: beta,
                  maxMissedFrames: maxMissedFrames, minObservationsForVelocity: minObservationsForVelocity)
    }

    public init(tracker: any VisualTargetTracker, alpha: Double = 0.75, beta: Double = 0.5,
                maxMissedFrames: Int = 12, minObservationsForVelocity: Int = 2) {
        self.tracker = tracker
        self.filter = AlphaBetaFilter2D(alpha: alpha, beta: beta)
        self.maxMissedFrames = max(1, maxMissedFrames)
        self.minObservationsForVelocity = max(1, minObservationsForVelocity)
    }

    public var isLost: Bool { missedFrames >= maxMissedFrames }
    public var hasVelocityLock: Bool { filter.observationCount >= minObservationsForVelocity && !isLost }

    public mutating func reset() {
        filter.reset()
        missedFrames = 0
        lastRadius = nil
        frameAgeSec = 0
    }

    /// Processes one live frame, searching a tight ROI around the predicted position first and falling back to full frame.
    @discardableResult
    public mutating func observe(image: CapturedImage, at timeSec: Double,
                                 roiRadiusPt: Double = 72.0, fullFrameStride: Int = 2, frameAgeSec: Double = 0) -> Observation? {
        var usedROI = false
        var detection: ColorTargetTracker.Detection?

        if let prevPos = filter.position, let prevT = filter.lastTimeSec {
            let dt = max(0.0, timeSec - prevT)
            let guessX = prevPos.x + filter.velocity.x * dt
            let guessY = prevPos.y + filter.velocity.y * dt
            let expand = max(roiRadiusPt, (lastRadius ?? 12.0) * 3.0 + hypot(filter.velocity.x, filter.velocity.y) * dt)
            let roi = ScreenRect(x: guessX - expand, y: guessY - expand, width: expand * 2, height: expand * 2)
            if let hit = tracker.detect(in: image, roi: roi, stride: 1) {
                detection = hit
                usedROI = true
            }
        }

        if detection == nil {
            detection = tracker.acquire(in: image, stride: fullFrameStride)
        }

        guard let det = detection else {
            missedFrames += 1
            if missedFrames >= maxMissedFrames {
                filter.reset()
            }
            return nil
        }

        missedFrames = 0
        lastRadius = det.estimatedRadius
        update(position: det.center, at: timeSec, frameAgeSec: frameAgeSec)
        return Observation(
            detection: det,
            filteredPosition: filter.position ?? det.center,
            estimatedVelocity: filter.velocity,
            timeSec: timeSec,
            usedROI: usedROI
        )
    }

    public mutating func update(position: ScreenPoint, at timeSec: Double, frameAgeSec: Double = 0) {
        guard timeSec.isFinite, filter.lastTimeSec.map({ timeSec - $0 > 1e-6 }) ?? true else { return }
        filter.update(position: position, at: timeSec)
        self.frameAgeSec = frameAgeSec.isFinite ? max(0, frameAgeSec) : 0
        missedFrames = 0
    }

    public func interceptPoint(leadTimeSec: Double, bounds: ScreenRect? = nil, radius: Double? = nil) -> ScreenPoint? {
        predictIntercept(leadTimeSec: leadTimeSec, bounds: bounds, radius: radius)
    }

    /// Predicts where the target will be after the frame age and requested lead time,
    /// accounting for exact elastic wall reflections inside `bounds` inset by `radius`.
    public func predictIntercept(leadTimeSec: Double, bounds: ScreenRect? = nil, radius: Double? = nil) -> ScreenPoint? {
        guard let pos = filter.position, leadTimeSec.isFinite else { return nil }
        let dt = frameAgeSec + max(0.0, leadTimeSec)
        let rawX = pos.x + filter.velocity.x * dt
        let rawY = pos.y + filter.velocity.y * dt
        guard let bounds else { return ScreenPoint(x: rawX, y: rawY) }
        let r = max(0.0, radius ?? lastRadius ?? 0.0)
        let loX = bounds.minX + r
        let hiX = max(loX, bounds.maxX - r)
        let loY = bounds.minY + r
        let hiY = max(loY, bounds.maxY - r)
        return ScreenPoint(x: Self.reflect(rawX, min: loX, max: hiX),
                           y: Self.reflect(rawY, min: loY, max: hiY))
    }

    /// Exact triangle-wave reflection of `value` into `[lo, hi]` (handles multiple bounces in O(1)).
    static func reflect(_ value: Double, min lo: Double, max hi: Double) -> Double {
        let span = hi - lo
        guard span > 1e-9 else { return lo }
        let period = 2.0 * span
        var m = (value - lo).truncatingRemainder(dividingBy: period)
        if m < 0 { m += period }
        return m <= span ? (lo + m) : (hi - (m - span))
    }
}

/// Unified pixel-only local target tracker contract for closed-loop 120 Hz visual servoing.
public protocol VisualTargetTracker: Sendable {
    func detect(in image: CapturedImage, roi: ScreenRect?, stride step: Int) -> ColorTargetTracker.Detection?
    func acquire(in image: CapturedImage, stride: Int) -> ColorTargetTracker.Detection?
}

extension VisualTargetTracker {
    public func acquire(in image: CapturedImage, stride: Int) -> ColorTargetTracker.Detection? {
        detect(in: image, roi: nil, stride: 1)
    }
}

extension ColorTargetTracker: VisualTargetTracker {
    public func acquire(in image: CapturedImage, stride: Int) -> Detection? {
        guard let coarse = detect(in: image, roi: nil, stride: stride) else { return nil }
        let pad = max(4.0, coarse.estimatedRadius)
        return detect(in: image, roi: coarse.boundingBox.insetBy(-pad), stride: 1) ?? coarse
    }
}

/// Illumination-invariant grayscale patch tracker (zero-mean normalized cross-correlation, ZNCC).
/// Tracks arbitrary textured UI landmarks (slider thumbs, Bezier handles, icons, playheads) without knowing a flat color.
public struct PatchTargetTracker: VisualTargetTracker, Equatable, Sendable {
    public let width: Int
    public let height: Int
    /// Zero-mean, unit-norm grayscale template (`width * height` values).
    public let normalizedTemplate: [Double]
    public let minCorrelation: Double
    public var minPeakMargin: Double

    public init?(width: Int, height: Int, luma: [Double], minCorrelation: Double = 0.72, minPeakMargin: Double = 0.08) {
        guard width >= 3, height >= 3, luma.count == width * height else { return nil }
        let n = Double(luma.count)
        let mean = luma.reduce(0, +) / n
        var centered = [Double](repeating: 0, count: luma.count)
        var energy = 0.0
        for i in 0..<luma.count {
            let v = luma[i] - mean
            centered[i] = v
            energy += v * v
        }
        let norm = sqrt(energy)
        guard norm > 1e-3 else { return nil }
        self.width = width
        self.height = height
        self.normalizedTemplate = centered.map { $0 / norm }
        self.minCorrelation = max(-1.0, min(1.0, minCorrelation))
        self.minPeakMargin = max(0, minPeakMargin)
    }

    /// Captures a square `(2*radiusPx + 1)` grayscale template centered on screen point `center`.
    public static func capture(from image: CapturedImage, center: ScreenPoint, radiusPx: Int = 6,
                               minCorrelation: Double = 0.72, minPeakMargin: Double = 0.08) -> PatchTargetTracker? {
        let r = max(2, min(24, radiusPx))
        let side = r * 2 + 1
        let (fx, fy) = image.pixel(of: center)
        let cx = Int(fx.rounded()), cy = Int(fy.rounded())
        guard cx - r >= 0, cy - r >= 0, cx + r < image.width, cy + r < image.height,
              image.pixels.count >= image.width * image.height * 4 else { return nil }
        var luma = [Double](repeating: 0, count: side * side)
        for dy in -r...r {
            let row = (cy + dy) * image.width
            for dx in -r...r {
                let i = (row + (cx + dx)) * 4
                luma[(dy + r) * side + (dx + r)] =
                    0.299 * Double(image.pixels[i]) + 0.587 * Double(image.pixels[i + 1]) + 0.114 * Double(image.pixels[i + 2])
            }
        }
        return PatchTargetTracker(width: side, height: side, luma: luma, minCorrelation: minCorrelation, minPeakMargin: minPeakMargin)
    }

    public func detect(in image: CapturedImage, roi: ScreenRect? = nil, stride step: Int = 1) -> ColorTargetTracker.Detection? {
        let iw = image.width, ih = image.height
        let scale = image.scale > 0 ? image.scale : 1.0
        guard iw >= width, ih >= height, image.pixels.count >= iw * ih * 4 else { return nil }
        let halfW = width / 2, halfH = height / 2
        let strideStep = max(1, step)

        let minCX: Int, maxCX: Int, minCY: Int, maxCY: Int
        if let roi {
            minCX = max(halfW, Int(floor((roi.minX - image.origin.x) * scale)))
            maxCX = min(iw - 1 - halfW, Int(ceil((roi.maxX - image.origin.x) * scale)))
            minCY = max(halfH, Int(floor((roi.minY - image.origin.y) * scale)))
            maxCY = min(ih - 1 - halfH, Int(ceil((roi.maxY - image.origin.y) * scale)))
            guard minCX <= maxCX, minCY <= maxCY else { return nil }
        } else {
            minCX = halfW; maxCX = iw - 1 - halfW
            minCY = halfH; maxCY = ih - 1 - halfH
        }

        let count = Double(width * height)
        var bestScore = minCorrelation
        var bestX = -1, bestY = -1
        let separation = max(3, min(width, height) / 2)
        var candidates: [(x: Int, y: Int, score: Double)] = []

        image.pixels.withUnsafeBufferPointer { buf in
            normalizedTemplate.withUnsafeBufferPointer { tpl in
                guard let px = buf.baseAddress, let tp = tpl.baseAddress else { return }
                var cy = minCY
                while cy <= maxCY {
                    var cx = minCX
                    while cx <= maxCX {
                        var sum = 0.0, sumSq = 0.0, dot = 0.0
                        var ti = 0
                        for dy in 0..<height {
                            let row = (cy - halfH + dy) * iw + (cx - halfW)
                            for dx in 0..<width {
                                let i = (row + dx) * 4
                                let v = 0.299 * Double(px[i]) + 0.587 * Double(px[i + 1]) + 0.114 * Double(px[i + 2])
                                sum += v
                                sumSq += v * v
                                dot += v * tp[ti]
                                ti += 1
                            }
                        }
                        let variance = sumSq - (sum * sum) / count
                        if variance > 1e-4 {
                            // `tp` already has zero mean and unit norm, so dot(v - mean, tp) == dot(v, tp).
                            let score = dot / sqrt(variance)
                            if minPeakMargin > 0, score > bestScore - minPeakMargin {
                                candidates.append((cx, cy, score))
                            }
                            if score >= bestScore {
                                bestScore = score
                                bestX = cx
                                bestY = cy
                            }
                        }
                        cx += strideStep
                    }
                    cy += strideStep
                }
            }
        }

        guard bestX >= 0, bestY >= 0 else { return nil }
        var secondScore = -Double.infinity
        for candidate in candidates {
            let dx = candidate.x - bestX, dy = candidate.y - bestY
            if dx * dx + dy * dy >= separation * separation {
                secondScore = max(secondScore, candidate.score)
            }
        }
        guard secondScore <= bestScore - minPeakMargin else { return nil }
        let center = ScreenPoint(x: image.origin.x + (Double(bestX) + 0.5) / scale,
                                 y: image.origin.y + (Double(bestY) + 0.5) / scale)
        let bw = Double(width) / scale, bh = Double(height) / scale
        let box = ScreenRect(x: center.x - bw * 0.5, y: center.y - bh * 0.5, width: bw, height: bh)
        return ColorTargetTracker.Detection(center: center, estimatedRadius: max(bw, bh) * 0.5,
                                            pixelCount: width * height, boundingBox: box)
    }
}

/// Local pixel-only edge/gradient snap helper: snaps a rough cursor point onto the strongest Sobel edge peak
/// inside a small radius (useful for resize borders, dividers, corners, and joining existing stroke endpoints).
public enum EdgeSnapper {
    public struct SnapResult: Equatable, Sendable {
        public var point: ScreenPoint
        public var gradient: Double
        public var distancePt: Double
    }

    public static func snap(near target: ScreenPoint, in image: CapturedImage, radiusPt: Double = 10.0,
                            minGradient: Double = 36.0) -> SnapResult? {
        let w = image.width, h = image.height
        let scale = image.scale > 0 ? image.scale : 1.0
        guard w >= 3, h >= 3, image.pixels.count >= w * h * 4, radiusPt > 0 else { return nil }
        let (fx, fy) = image.pixel(of: target)
        let cx = Int(fx.rounded()), cy = Int(fy.rounded())
        let rPx = max(1, Int(ceil(radiusPt * scale)))
        let x0 = max(1, cx - rPx), x1 = min(w - 2, cx + rPx)
        let y0 = max(1, cy - rPx), y1 = min(h - 2, cy + rPx)
        guard x0 <= x1, y0 <= y1 else { return nil }

        func luma(_ buf: UnsafePointer<UInt8>, _ x: Int, _ y: Int) -> Double {
            let i = (y * w + x) * 4
            return 0.299 * Double(buf[i]) + 0.587 * Double(buf[i + 1]) + 0.114 * Double(buf[i + 2])
        }

        let stride = x1 - x0 + 1
        var peaks = [Double](repeating: 0, count: stride * (y1 - y0 + 1))
        var normal = (x: 0.0, y: 0.0)
        var bestScore = -1.0
        var bestGrad = 0.0
        var bestX = -1, bestY = -1
        let maxDistPx = max(1.0, Double(rPx))

        image.pixels.withUnsafeBufferPointer { raw in
            guard let buf = raw.baseAddress else { return }
            for y in y0...y1 {
                for x in x0...x1 {
                    let distPx = hypot(Double(x - cx), Double(y - cy))
                    if distPx > maxDistPx + 0.5 { continue }
                    let gx = -luma(buf, x - 1, y - 1) + luma(buf, x + 1, y - 1)
                        - 2 * luma(buf, x - 1, y) + 2 * luma(buf, x + 1, y)
                        - luma(buf, x - 1, y + 1) + luma(buf, x + 1, y + 1)
                    let gy = -luma(buf, x - 1, y - 1) - 2 * luma(buf, x, y - 1) - luma(buf, x + 1, y - 1)
                        + luma(buf, x - 1, y + 1) + 2 * luma(buf, x, y + 1) + luma(buf, x + 1, y + 1)
                    let mag = hypot(gx, gy) * 0.25
                    guard mag > 0, mag >= minGradient else { continue }
                    // Favor strong edges close to the requested point so nearby edges win over distant walls.
                    let proximity = 1.0 - 0.35 * (distPx / (maxDistPx + 1.0))
                    let score = mag * proximity
                    peaks[(y - y0) * stride + x - x0] = mag
                    if score > bestScore {
                        bestScore = score
                        bestGrad = mag
                        normal = (gx / (4 * mag), gy / (4 * mag))
                        bestX = x
                        bestY = y
                    }
                }
            }
        }
        guard bestX >= 0, bestY >= 0 else { return nil }
        // A straight edge has many equally strong samples along its tangent. Compare distinct peaks across it.
        for y in y0...y1 {
            for x in x0...x1 {
                let magnitude = peaks[(y - y0) * stride + x - x0]
                guard magnitude >= bestGrad * 0.90,
                      abs(Double(x - bestX) * normal.x + Double(y - bestY) * normal.y) >= 3 else { continue }
                let localPeak = (max(y0, y - 1)...min(y1, y + 1)).allSatisfy { row in
                    (max(x0, x - 1)...min(x1, x + 1)).allSatisfy { col in
                        peaks[(row - y0) * stride + col - x0] <= magnitude
                    }
                }
                if localPeak { return nil }
            }
        }
        let snapped = ScreenPoint(x: image.origin.x + (Double(bestX) + 0.5) / scale,
                                  y: image.origin.y + (Double(bestY) + 0.5) / scale)
        return SnapResult(point: snapped, gradient: bestGrad, distancePt: target.distance(to: snapped))
    }
}
