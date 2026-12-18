import Foundation

/// Encoded image payload attached to an `ObservationBundle` (keyframe or targeted crop).
public struct ImageAttachment: Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Codable, Sendable {
        case keyframe
        case crop
    }

    public var kind: Kind
    public var mimeType: String
    public var data: Data
    public var windowId: UInt32?
    public var normalizedRect: ScreenRect?
    public var width: Int?
    public var height: Int?

    public init(kind: Kind, mimeType: String = "image/jpeg", data: Data,
                windowId: UInt32? = nil, normalizedRect: ScreenRect? = nil,
                width: Int? = nil, height: Int? = nil) {
        self.kind = kind
        self.mimeType = mimeType
        self.data = data
        self.windowId = windowId
        self.normalizedRect = normalizedRect
        self.width = width
        self.height = height
    }
}

/// Structured, sequence-stamped observation delivered to a stateful `VisualPilot` (master plan §7.3).
/// Replaces raw `PlanRequest.observation: String` for the Tier-2 pilot while keeping `PlanRequest` intact for legacy planners.
public struct ObservationBundle: Equatable, Sendable {
    /// Monotonic observation sequence number within the pilot session (guards against stale pilot responses).
    public var obsSeq: UInt64
    /// `SceneGraphStore` generation this observation summarizes.
    public var baselineGen: UInt64
    /// Incremented whenever the user's goal, constraints, or interactive intervention changes.
    public var intentRevision: UInt64
    public var app: AppRef
    public var goal: String
    /// Compact semantic diff (or initial full observation) rendered in text form.
    public var semanticDiff: String
    /// Optional keyframes or requested high-res crops (stripped automatically under `.structural` disclosure).
    public var images: [ImageAttachment]
    /// Normalized dirty rectangles reported since `baselineGen`.
    public var dirtyRects: [ScreenRect]
    public var streamHealth: StreamHealth
    public var conflicts: [SceneConflict]
    public var privacy: PrivacyPolicy
    public var attention: AttentionPolicy
    public var remainingMs: Int
    /// Optional failure/recovery feedback from the immediately preceding chunk.
    public var lastFeedback: String?

    public init(obsSeq: UInt64, baselineGen: UInt64, intentRevision: UInt64,
                app: AppRef, goal: String, semanticDiff: String,
                images: [ImageAttachment] = [], dirtyRects: [ScreenRect] = [],
                streamHealth: StreamHealth = .none, conflicts: [SceneConflict] = [],
                privacy: PrivacyPolicy = .full, attention: AttentionPolicy = .backgroundFirst,
                remainingMs: Int = 30_000, lastFeedback: String? = nil) {
        self.obsSeq = obsSeq
        self.baselineGen = baselineGen
        self.intentRevision = intentRevision
        self.app = app
        self.goal = goal
        self.semanticDiff = semanticDiff
        self.images = images
        self.dirtyRects = dirtyRects
        self.streamHealth = streamHealth
        self.conflicts = conflicts
        self.privacy = privacy
        self.attention = attention
        self.remainingMs = max(0, remainingMs)
        self.lastFeedback = lastFeedback
    }

    /// Returns a copy safe for outbound transmission under `privacy` and `allowImages`:
    /// under `.structural` disclosure, all raw images, screen text diff, and `lastFeedback` are stripped/redacted
    /// so document contents cannot leak to remote providers.
    public func redactedForOutbound(allowImages: Bool = true, maxImages: Int = 2) -> ObservationBundle {
        var copy = self
        if privacy.disclosure == .structural {
            copy.images = []
            copy.semanticDiff = "[structural disclosure: screen text omitted; \(dirtyRects.count) dirty rect(s)]"
            if copy.lastFeedback != nil {
                copy.lastFeedback = "[redacted under structural disclosure]"
            }
        } else if !allowImages {
            copy.images = []
        } else if copy.images.count > maxImages {
            copy.images = Array(copy.images.prefix(max(0, maxImages)))
        }
        return copy
    }

    /// Renders the compact textual header + semantic diff sent alongside any `ImageAttachment`s.
    public func formattedPrompt() -> String {
        var lines: [String] = [
            "obs_seq=\(obsSeq) baseline_gen=\(baselineGen) intent_rev=\(intentRevision) app=\"\(app.name)\" attention=\(attention.rawValue) remaining_ms=\(remainingMs)",
            "stream_health=\(streamHealthLabel)",
            "goal: \(goal)",
        ]
        if let lastFeedback, !lastFeedback.isEmpty {
            lines.append("last_feedback: \(lastFeedback)")
        }
        if !conflicts.isEmpty {
            lines.append("conflicts: " + conflicts.map(\.description).joined(separator: " ; "))
        }
        if !dirtyRects.isEmpty {
            let rects = dirtyRects.prefix(8).map { String(format: "(%.2f,%.2f,%.2f,%.2f)", $0.x, $0.y, $0.width, $0.height) }
            lines.append("dirty_rects: " + rects.joined(separator: " "))
        }
        if privacy.disclosure == .structural {
            lines.append("disclosure: structural (images omitted)")
        }
        lines.append("---")
        lines.append(semanticDiff)
        return lines.joined(separator: "\n")
    }

    private var streamHealthLabel: String {
        switch streamHealth {
        case .none: return "none"
        case .healthy(let id, let epoch): return "healthy(\(id)#\(epoch))"
        case .reconfiguring(let id): return "reconfiguring(\(id))"
        case .degraded(let r): return "degraded(\(r))"
        case .stopped(let r): return "stopped(\(r))"
        }
    }
}
