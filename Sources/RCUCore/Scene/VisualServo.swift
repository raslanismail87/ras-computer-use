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

    public let tracker: ColorTargetTracker
    public private(set) var filter: AlphaBetaFilter2D
    public private(set) var missedFrames: Int = 0
    public private(set) var lastRadius: Double?
    public let maxMissedFrames: Int
    public let minObservationsForVelocity: Int

    public init(tracker: ColorTargetTracker, alpha: Double = 0.75, beta: Double = 0.5,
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
    }

    /// Processes one live frame, searching a tight ROI around the predicted position first and falling back to full frame.
    @discardableResult
    public mutating func observe(image: CapturedImage, at timeSec: Double,
                                 roiRadiusPt: Double = 72.0, fullFrameStride: Int = 2) -> Observation? {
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
            if let coarse = tracker.detect(in: image, roi: nil, stride: fullFrameStride) {
                // Refine centroid at stride 1 inside the coarse bounding box for sub-pixel accuracy.
                let pad = max(4.0, coarse.estimatedRadius)
                let refineROI = ScreenRect(x: coarse.boundingBox.minX - pad, y: coarse.boundingBox.minY - pad,
                                           width: coarse.boundingBox.width + pad * 2, height: coarse.boundingBox.height + pad * 2)
                detection = tracker.detect(in: image, roi: refineROI, stride: 1) ?? coarse
            }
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
        filter.update(position: det.center, at: timeSec)
        return Observation(
            detection: det,
            filteredPosition: filter.position ?? det.center,
            estimatedVelocity: filter.velocity,
            timeSec: timeSec,
            usedROI: usedROI
        )
    }

    /// Predicts where the target will be `leadTimeSec` seconds after the latest observation,
    /// accounting for exact elastic wall reflections inside `bounds` inset by `radius`.
    public func predictIntercept(leadTimeSec: Double, bounds: ScreenRect? = nil, radius: Double? = nil) -> ScreenPoint? {
        guard let pos = filter.position, leadTimeSec.isFinite else { return nil }
        let dt = max(0.0, leadTimeSec)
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
