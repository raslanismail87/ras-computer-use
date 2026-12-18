import Foundation

/// One local, monotonic-timestamped snapshot of what the user's cursor hovered or selected.
public struct DeicticSample: Equatable, Hashable, Codable, Sendable {
    public var timestampSec: Double
    public var cursorPoint: ScreenPoint
    public var hoveredRef: String?
    public var hoveredRole: String?
    public var hoveredLabel: String?
    public var selectedRef: String?
    public var windowId: UInt32?

    public init(timestampSec: Double, cursorPoint: ScreenPoint,
                hoveredRef: String? = nil, hoveredRole: String? = nil, hoveredLabel: String? = nil,
                selectedRef: String? = nil, windowId: UInt32? = nil) {
        self.timestampSec = timestampSec
        self.cursorPoint = cursorPoint
        self.hoveredRef = hoveredRef
        self.hoveredRole = hoveredRole
        self.hoveredLabel = hoveredLabel
        self.selectedRef = selectedRef
        self.windowId = windowId
    }
}

/// One time-aligned word emitted by a speech recognizer (e.g., macOS 26+ `SpeechAnalyzer`).
public struct TimedWord: Equatable, Hashable, Codable, Sendable {
    public var word: String
    public var startSec: Double
    public var endSec: Double

    public init(word: String, startSec: Double, endSec: Double) {
        self.word = word
        self.startSec = startSec
        self.endSec = max(startSec, endSec)
    }

    public var midpointSec: Double { (startSec + endSec) * 0.5 }
}

/// Resolved association between a spoken deictic word ("this", "that", "here") and the pointed-to object.
public struct DeicticBinding: Equatable, Sendable {
    public var word: String
    public var timestampSec: Double
    public var sample: DeicticSample
    public var deltaSec: Double
}

/// Short, bounded, strictly local monotonic-timestamped history of cursor targets and selections
/// for time-aligned deictic grounding (master plan §8.8: "make *this* the same size as *that*").
public final class DeicticHistory: @unchecked Sendable {
    public static let deicticWords: Set<String> = [
        "this", "that", "these", "those", "here", "there", "it",
        "das", "dies", "diese", "dieser", "dieses", "hier", "dort",
    ]

    private let lock = NSLock()
    private var samples: [DeicticSample] = []
    public let maxSamples: Int
    public let retentionSeconds: Double

    public init(maxSamples: Int = 512, retentionSeconds: Double = 15.0) {
        self.maxSamples = max(1, maxSamples)
        self.retentionSeconds = max(0.5, retentionSeconds)
    }

    public func record(_ sample: DeicticSample) {
        lock.withLock {
            samples.append(sample)
            let cutoff = sample.timestampSec - retentionSeconds
            if let firstKeep = samples.firstIndex(where: { $0.timestampSec >= cutoff }), firstKeep > 0 {
                samples.removeFirst(firstKeep)
            }
            if samples.count > maxSamples {
                samples.removeFirst(samples.count - maxSamples)
            }
        }
    }

    public var count: Int { lock.withLock { samples.count } }

    public func clear() { lock.withLock { samples.removeAll() } }

    /// Finds the nearest recorded sample within `maxSkewSec` of `timeSec` (preferring samples at or before `timeSec` on tie).
    public func resolve(at timeSec: Double, maxSkewSec: Double = 0.6) -> (sample: DeicticSample, deltaSec: Double)? {
        lock.withLock {
            var best: (sample: DeicticSample, delta: Double)?
            for s in samples {
                let delta = abs(s.timestampSec - timeSec)
                guard delta <= maxSkewSec else { continue }
                if let current = best {
                    if delta < current.delta || (abs(delta - current.delta) <= 1e-6 && s.timestampSec <= timeSec && current.sample.timestampSec > timeSec) {
                        best = (s, delta)
                    }
                } else {
                    best = (s, delta)
                }
            }
            return best.map { ($0.sample, $0.delta) }
        }
    }

    /// Binds every deictic word in `transcript` to the exact cursor/selection sample recorded when it was spoken.
    public func bind(transcript: [TimedWord], maxSkewSec: Double = 0.6) -> [DeicticBinding] {
        var out: [DeicticBinding] = []
        for tw in transcript {
            let normalized = tw.word.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines)).lowercased()
            guard Self.deicticWords.contains(normalized) else { continue }
            if let match = resolve(at: tw.midpointSec, maxSkewSec: maxSkewSec) {
                out.append(DeicticBinding(word: tw.word, timestampSec: tw.midpointSec,
                                          sample: match.sample, deltaSec: match.deltaSec))
            }
        }
        return out
    }
}
