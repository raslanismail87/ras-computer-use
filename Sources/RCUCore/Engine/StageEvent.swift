import Foundation

/// Controls whether the visible `Stage` cursor overlay and Control Pill render during operations.
public enum StageMode: String, Codable, Sendable, Equatable, CaseIterable {
    case off
    case auto
    case on

    public static let environmentVariable = "RCU_CURSOR"

    public static func parse(_ raw: String) -> StageMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "0", "off", "false", "no", "none": return .off
        case "auto": return .auto
        case "1", "on", "true", "yes": return .on
        default: return nil
        }
    }

    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment,
                                       default defaultMode: StageMode = .auto) -> StageMode {
        if let raw = environment[environmentVariable], let parsed = parse(raw) { return parsed }
        if environment["CI"] != nil || environment["RCU_BENCH"] == "1" { return .off }
        return defaultMode
    }
}

/// Platform-free semantic visual events emitted by `TaskEngine` and `RCUMac` delivery paths for `Stage`.
/// All coordinates are global Quartz logical points (top-left origin). Never carries typed text content.
public enum StageEvent: Sendable, Equatable {
    case operationStarted(opId: String, opGen: UInt64, app: String, foreground: Bool)
    case operationStep(opGen: UInt64, step: String)
    case operationEnded(opGen: UInt64)
    case pointerMove(opGen: UInt64, point: ScreenPoint, background: Bool, windowId: UInt32?)
    case pointerClick(opGen: UInt64, point: ScreenPoint, button: MouseButton, count: Int, background: Bool, windowId: UInt32?)
    case pointerDrag(opGen: UInt64, points: [ScreenPoint], background: Bool, windowId: UInt32?)
    public enum StrokePhase: Sendable { case down, drag, up }
    case pointerDraw(opGen: UInt64, phase: StrokePhase, point: ScreenPoint, pressure: Double?, background: Bool, windowId: UInt32?)
    case pointerScroll(opGen: UInt64, point: ScreenPoint, dx: Double, dy: Double, background: Bool, windowId: UInt32?)
    case axPress(opGen: UInt64, frame: ScreenRect, windowId: UInt32?)
    /// Subtle editor-border highlight for `type`/`paste` — intentionally carries NO text content.
    case textEdit(opGen: UInt64, frame: ScreenRect, windowId: UInt32?)
    /// Transient menu command badge (generic `"Menu action"` under `structural` disclosure).
    case menuAction(opGen: UInt64, label: String, windowId: UInt32?)
    /// Amber outline pulse for `.uncertain` delivery receipts (carries explicit delivery classification and window — R4-18).
    case receiptUncertain(opGen: UInt64, frame: ScreenRect?, background: Bool = true, windowId: UInt32? = nil)
    /// Crisp green check pulse emitted ONLY after independent verification succeeds.
    case verifiedDone(opGen: UInt64, frame: ScreenRect?)
    /// Brief gentle beacon when an operation pauses or requests human attention.
    case needsAttention(opGen: UInt64, frame: ScreenRect?)

    public var opGen: UInt64 {
        switch self {
        case .operationStarted(_, let g, _, _),
             .operationStep(let g, _),
             .operationEnded(let g),
             .pointerMove(let g, _, _, _),
             .pointerClick(let g, _, _, _, _, _),
             .pointerDrag(let g, _, _, _),
             .pointerDraw(let g, _, _, _, _, _),
             .pointerScroll(let g, _, _, _, _, _),
             .axPress(let g, _, _),
             .textEdit(let g, _, _),
             .menuAction(let g, _, _),
             .receiptUncertain(let g, _, _, _),
             .verifiedDone(let g, _),
             .needsAttention(let g, _):
            return g
        }
    }

    public var isReliableLifecycle: Bool {
        switch self {
        case .operationStarted, .operationStep, .operationEnded,
             .receiptUncertain, .verifiedDone, .needsAttention:
            return true
        case .pointerMove, .pointerClick, .pointerDrag, .pointerDraw,
             .pointerScroll, .axPress, .textEdit, .menuAction:
            return false
        }
    }
}

/// Implemented by the in-process `StageController` in `RCUMac` (or a spy in tests).
public protocol StageSink: Sendable {
    func handle(_ event: StageEvent)
    /// Called once per foreground `.hid` gesture so interactive overlays (the Control Pill) relocate or temporarily
    /// disable hit-testing before the gesture begins.
    func prepareForegroundGesture(_ envelope: ScreenRect) async
    /// Restores interactive hit-testing after a foreground gesture completes.
    func finishForegroundGesture()
}

/// Zero-overhead broadcast hub decoupling `RCUCore` and `RCUMac` delivery paths from AppKit overlay rendering.
public final class StageHub: @unchecked Sendable {
    public static let shared = StageHub()

    private let lock = NSLock()
    private var sink: (any StageSink)?
    private var nextGen: UInt64 = 0
    private var _disclosure: DisclosurePolicy = .full

    public init() {}

    public func setSink(_ newSink: (any StageSink)?) {
        lock.withLock { sink = newSink }
    }

    public var hasSink: Bool {
        lock.withLock { sink != nil }
    }

    public func setDisclosure(_ policy: DisclosurePolicy) {
        lock.withLock { _disclosure = policy }
    }

    public var disclosure: DisclosurePolicy {
        lock.withLock { _disclosure }
    }

    /// Allocates a strictly monotonic operation generation ID so late/stale events can never resurrect a retired op.
    public func allocateGeneration() -> UInt64 {
        lock.withLock {
            nextGen &+= 1
            if nextGen == 0 { nextGen = 1 }
            return nextGen
        }
    }

    public func emit(_ event: StageEvent) {
        guard let active = lock.withLock({ sink }) else { return }
        active.handle(event)
    }

    /// Convenience helper for sanitizing menu badges under `DisclosurePolicy.structural`.
    public func emitMenuAction(opGen: UInt64, path: [String], windowId: UInt32?) {
        let (active, disc) = lock.withLock { (sink, _disclosure) }
        guard let active else { return }
        let label = (disc == .structural) ? "Menu action" : path.joined(separator: " › ")
        active.handle(.menuAction(opGen: opGen, label: label, windowId: windowId))
    }

    public func prepareForegroundGesture(_ envelope: ScreenRect) async {
        guard let active = lock.withLock({ sink }) else { return }
        await active.prepareForegroundGesture(envelope)
    }

    public func finishForegroundGesture() {
        guard let active = lock.withLock({ sink }) else { return }
        active.finishForegroundGesture()
    }
}
