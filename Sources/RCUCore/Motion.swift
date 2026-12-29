import Foundation

package enum Motion {
    package struct Sample: Sendable {
        package var point: ScreenPoint
        package var time: Double
        package init(point: ScreenPoint, time: Double) {
            self.point = point
            self.time = time
        }
    }

    private static func mix(_ a: ScreenPoint, _ b: ScreenPoint, _ t: Double) -> ScreenPoint {
        ScreenPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }

    package static func length(_ samples: ArraySlice<Sample>) -> Double {
        zip(samples, samples.dropFirst()).reduce(0) { $0 + $1.0.point.distance(to: $1.1.point) }
    }

    package static func approachCheckpoint(_ samples: [Sample], waypoints: [ScreenPoint]) -> Int {
        let last = samples.count - 1
        guard let goal = samples.last?.point, let from = waypoints.last(where: { $0 != goal }) else { return last }
        let halfway = from.distance(to: goal) / 2
        var index = last
        while index > 1, samples[index-1].point.distance(to: goal) < halfway { index -= 1 }
        return index
    }

    package static func approach(from a: ScreenPoint, to b: ScreenPoint, width: Double = 22,
                                 hz: Double = 120, straight: Bool = false) -> [Sample] {
        let distance = a.distance(to: b)
        guard distance >= 2 else { return [Sample(point: b, time: 0)] }
        let duration = min(0.28, 0.036 + 0.026 * log2(1 + distance / max(6, min(80, width))))
        let count = max(3, Int(ceil(duration * hz)))
        let bow = straight ? 0 : min(distance * 0.032, 18) * (b.x < a.x ? -1 : 1)
        return (1...count).map { i in
            let t = Double(i) / Double(count)
            let u = pow(t, 0.84)
            let s = u * u * u * (10 + u * (-15 + 6 * u))
            var p = mix(a, b, s)
            let offset = sin(.pi * s) * bow / distance
            p.x -= offset * (b.y - a.y)
            p.y += offset * (b.x - a.x)
            return Sample(point: i == count ? b : p, time: duration * t)
        }
    }

    package static func drag(_ input: [ScreenPoint], durationMs: Int?, hz: Double) throws -> [Sample] {
        var path = [ScreenPoint]()
        for p in input where p != path.last { path.append(p) }
        guard path.count > 1, (30...240).contains(hz) else { throw DesktopError.refused("drag needs two distinct points") }
        var lengths = [0.0]
        for (a, b) in zip(path, path.dropFirst()) { lengths.append(lengths.last! + a.distance(to: b)) }
        let length = lengths.last!
        guard (0.5...12000).contains(length) else { throw DesktopError.refused("drag length outside limits") }

        // A corner limits speed on both sides. Collinear extra samples must not make a gesture slower.
        var speed = Array(repeating: 1350.0, count: path.count)
        speed[0] = 0
        speed[path.count - 1] = 0
        for i in 1..<(path.count - 1) {
            let a = path[i-1], b = path[i], c = path[i+1]
            let dot = (b.x-a.x)*(c.x-b.x) + (b.y-a.y)*(c.y-b.y)
            let cosine = dot / (a.distance(to: b) * b.distance(to: c))
            let bend = sqrt(max(0, 2 - 2 * min(1, cosine)))
            let radius = (a.distance(to: b) + b.distance(to: c)) / (2 * max(0.0001, bend))
            speed[i] = cosine < 0.4 ? 0 : min(1350, sqrt(4400 * radius))
        }
        // Use the harmonic mean of adjacent slopes so a bend never overshoots either axis.
        func tangent(_ i: Int, _ key: KeyPath<ScreenPoint, Double>, _ fallback: Double) -> Double {
            guard i > 0, i < path.count - 1, speed[i] > 0 else { return fallback }
            let left = (path[i][keyPath: key] - path[i-1][keyPath: key]) / (lengths[i] - lengths[i-1])
            let right = (path[i+1][keyPath: key] - path[i][keyPath: key]) / (lengths[i+1] - lengths[i])
            return left * right > 0 ? 2 * left * right / (left + right) : 0
        }
        func interpolate(_ i: Int, _ t: Double, _ d: Double) -> ScreenPoint {
            func component(_ key: KeyPath<ScreenPoint, Double>) -> Double {
                let a = path[i][keyPath: key], b = path[i+1][keyPath: key]
                let slope = (b-a) / d
                let l = tangent(i, key, slope) - slope, r = slope - tangent(i+1, key, slope)
                return a + t * (b-a) + d * t * (1-t) * ((1-t) * l + t * r)
            }
            return ScreenPoint(x: component(\.x), y: component(\.y))
        }
        let acceleration = 8600.0
        for i in 1..<path.count {
            speed[i] = min(speed[i], sqrt(speed[i-1]*speed[i-1] + 2 * acceleration * (lengths[i]-lengths[i-1])))
        }
        for i in (0..<(path.count - 1)).reversed() {
            speed[i] = min(speed[i], sqrt(speed[i+1]*speed[i+1] + 2 * acceleration * (lengths[i+1]-lengths[i])))
        }
        struct Phase {
            var start: Double
            var end: Double
            var peak: Double
            var rise: Double
            var fall: Double
        }
        var elapsed = 0.0
        var phases = [Phase]()
        for i in 1..<path.count {
            let d = lengths[i] - lengths[i-1], u = speed[i-1], v = speed[i]
            let peak = min(1350, sqrt(acceleration * d + (u*u + v*v) / 2))
            let up = max(0, (peak - u) / acceleration), down = max(0, (peak - v) / acceleration)
            let coast = max(0, (d - (u+peak)*up/2 - (v+peak)*down/2) / peak)
            let end = elapsed + up + coast + down
            phases.append(Phase(start: elapsed, end: end, peak: peak, rise: up, fall: down))
            elapsed = end
        }
        let duration = durationMs.map { Double($0) / 1000 } ?? min(8, max(0.085, elapsed))
        guard (0.05...10).contains(duration) else { throw DesktopError.refused("invalid gesture duration") }
        let ticks = max(4, Int((duration * hz).rounded()))
        var times = (1...ticks).map { Double($0) / Double(ticks) }
        var turns = [Double: ScreenPoint]()
        var previousTurn = 0.0
        for i in 1..<(path.count - 1) {
            let a = path[i-1], b = path[i], c = path[i+1]
            if abs(a.distance(to: c) - (lengths[i+1] - lengths[i-1])) < 1e-8 { continue }
            let t = phases[i-1].end / elapsed
            guard (t - previousTurn) * duration >= 0.0005, (1 - t) * duration >= 0.0005 else {
                throw DesktopError.refused("more time needed to reach each turn")
            }
            previousTurn = t
            turns[t] = b
        }
        let knots = turns.keys.sorted()
        times.removeAll { t in t < 1 && knots.contains { abs(t - $0) * duration < 0.001 } }
        times.append(contentsOf: knots)
        times.sort()
        var samples = [Sample(point: path[0], time: 0)]
        var k = 0
        for t in times {
            let now = t * elapsed
            while k + 1 < phases.count && now > phases[k].end { k += 1 }
            let phase = phases[k]
            let local = now - phase.start, remainder = phase.end - now
            let d = lengths[k+1] - lengths[k]
            let at: Double
            if local <= phase.rise {
                at = local * (speed[k] + acceleration * local / 2)
            } else if remainder <= phase.fall {
                at = d - remainder * (speed[k+1] + acceleration * remainder / 2)
            } else {
                at = phase.peak * local - acceleration * phase.rise * phase.rise / 2
            }
            let next = t == 1 ? path.last! : turns[t] ?? interpolate(k, min(1, max(0, at / d)), d)
            let previous = samples.last!
            let steps = max(1, Int(ceil(previous.point.distance(to: next) / 10 - 1e-9)))
            let span = t * duration - previous.time
            guard span / Double(steps) >= 0.0005 else { throw DesktopError.refused("more time needed for this path") }
            for step in 1...steps {
                let fraction = Double(step) / Double(steps)
                samples.append(Sample(point: step == steps ? next : mix(previous.point, next, fraction),
                                      time: step == steps ? t * duration : previous.time + span * fraction))
            }
        }
        return samples
    }
}

package struct WheelPlan: Sendable {
    package struct Step: Equatable, Sendable {
        package var dx: Int
        package var dy: Int
    }

    package let steps: [Step]

    package init(dx: Int, dy: Int) {
        let magnitude = max(abs(dx), abs(dy))
        let count = max(1, (magnitude + 23) / 24)
        var x = 0, y = 0
        var result = [Step]()
        for index in 1...count {
            let t = Double(index) / Double(count)
            let ratio = t * t * (3 - 2 * t)
            let nx = Int((Double(dx) * ratio).rounded())
            let ny = Int((Double(dy) * ratio).rounded())
            if nx != x || ny != y { result.append(Step(dx: nx - x, dy: ny - y)) }
            x = nx
            y = ny
        }
        steps = result
    }
}
