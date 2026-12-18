import Foundation

/// Fixed numeric tag for `SemanticTraceEntry` (no arbitrary strings allowed in the trace ring).
public enum TraceEventKind: UInt16, Equatable, Hashable, Codable, Sendable, CaseIterable {
    case opStart = 1
    case opEnd = 2
    case stepStart = 10
    case stepVerified = 11
    case stepUncertain = 12
    case stepDisproven = 13
    case stepSkipped = 14
    case safetyBlock = 20
    case attentionBlock = 21
    case sceneConflict = 22
    case pilotStep = 30
    case pilotEscalate = 31
    case resumeSuspend = 40
    case resumeConsume = 41
    case invariantViolated = 50
    case transferIssued = 60
    case transferClaimed = 61
}

/// Strictly fixed-schema semantic trace record containing zero arbitrary strings, labels, or typed text.
public struct SemanticTraceEntry: Equatable, Hashable, Codable, Sendable {
    public var seq: UInt64
    public var hostTimeNs: UInt64
    public var opGen: UInt64
    public var kind: TraceEventKind
    public var pid: Int32
    public var windowId: UInt32
    public var stepId: Int32
    public var actionCode: UInt16
    public var errorCode: UInt16
    public var durationUs: UInt32

    public init(seq: UInt64, hostTimeNs: UInt64, opGen: UInt64, kind: TraceEventKind,
                pid: Int32 = 0, windowId: UInt32 = 0, stepId: Int32 = 0,
                actionCode: UInt16 = 0, errorCode: UInt16 = 0, durationUs: UInt32 = 0) {
        self.seq = seq
        self.hostTimeNs = hostTimeNs
        self.opGen = opGen
        self.kind = kind
        self.pid = pid
        self.windowId = windowId
        self.stepId = stepId
        self.actionCode = actionCode
        self.errorCode = errorCode
        self.durationUs = durationUs
    }
}

/// Bounded in-memory causal trace ring buffer (fixed schema, content-free, master plan §8.9).
public final class SemanticTraceRing: @unchecked Sendable {
    public static let shared = SemanticTraceRing()

    private let lock = NSLock()
    private var buffer: [SemanticTraceEntry] = []
    private var nextSeq: UInt64 = 1
    public let capacity: Int

    public init(capacity: Int = 2_048) {
        self.capacity = max(1, capacity)
        self.buffer.reserveCapacity(min(self.capacity, 256))
    }

    @discardableResult
    public func record(opGen: UInt64, kind: TraceEventKind, pid: Int32 = 0, windowId: UInt32 = 0,
                       stepId: Int32 = 0, actionCode: UInt16 = 0, errorCode: UInt16 = 0,
                       durationUs: UInt32 = 0, hostTimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> SemanticTraceEntry {
        lock.withLock {
            let entry = SemanticTraceEntry(seq: nextSeq, hostTimeNs: hostTimeNs, opGen: opGen, kind: kind,
                                           pid: pid, windowId: windowId, stepId: stepId,
                                           actionCode: actionCode, errorCode: errorCode, durationUs: durationUs)
            nextSeq &+= 1
            buffer.append(entry)
            if buffer.count > capacity {
                buffer.removeFirst(buffer.count - capacity)
            }
            return entry
        }
    }

    public func snapshot(limit: Int? = nil) -> [SemanticTraceEntry] {
        lock.withLock {
            guard let limit, limit < buffer.count else { return buffer }
            return Array(buffer.suffix(max(0, limit)))
        }
    }

    public func clear() { lock.withLock { buffer.removeAll(keepingCapacity: true) } }
}

/// Pre-encode redaction mask region for opt-in failure video recording (e.g. `AXSecureTextField` frames).
public struct RedactionRegion: Equatable, Hashable, Codable, Sendable {
    public var windowId: UInt32
    public var frame: ScreenRect
    public var reason: String

    public init(windowId: UInt32, frame: ScreenRect, reason: String) {
        self.windowId = windowId
        self.frame = frame
        self.reason = reason
    }
}

/// Opt-in configuration for redacted failure video recording (strictly OFF by default; no automatic pixel DVR).
public struct FailureRecordingConfig: Equatable, Sendable {
    public static let environmentVariable = "RCU_RECORD_FAILURES"

    public var enabled: Bool
    public var maxDurationSeconds: TimeInterval
    public var redactSecureFields: Bool

    public init(enabled: Bool = false, maxDurationSeconds: TimeInterval = 30, redactSecureFields: Bool = true) {
        self.enabled = enabled
        self.maxDurationSeconds = max(1, min(120, maxDurationSeconds))
        self.redactSecureFields = redactSecureFields
    }

    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> FailureRecordingConfig {
        let raw = environment[environmentVariable]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let enabled = ["1", "true", "on", "yes"].contains(raw)
        return FailureRecordingConfig(enabled: enabled)
    }
}

/// Consent- and teardown-gated lifecycle controller for opt-in redacted failure recording.
public final class FailureRecordingController: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case recording(startedAt: Date)
        case stopped
    }

    private let lock = NSLock()
    private var _state: State = .idle
    private var _redactions: [RedactionRegion] = []
    private var _consentGranted = false

    public init() {}

    public var state: State { lock.withLock { _state } }
    public var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }
    public var redactionRegions: [RedactionRegion] { lock.withLock { _redactions } }

    /// Starts failure recording strictly when BOTH `config.enabled` AND explicit `consentGranted` are true.
    @discardableResult
    public func begin(config: FailureRecordingConfig, consentGranted: Bool,
                      initialRedactions: [RedactionRegion] = [], now: Date = Date()) -> Bool {
        lock.withLock {
            guard config.enabled, consentGranted else {
                _state = .idle
                _consentGranted = false
                _redactions.removeAll()
                return false
            }
            _consentGranted = true
            _redactions = initialRedactions
            _state = .recording(startedAt: now)
            return true
        }
    }

    public func updateRedactions(_ regions: [RedactionRegion]) {
        lock.withLock {
            guard case .recording = _state else { return }
            _redactions = regions
        }
    }

    /// Stops recording and clears consent and buffered redaction masks immediately.
    public func teardown() {
        lock.withLock {
            _state = .stopped
            _consentGranted = false
            _redactions.removeAll()
        }
    }
}
