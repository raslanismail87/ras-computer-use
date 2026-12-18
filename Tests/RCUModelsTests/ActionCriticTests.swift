import Foundation
import RCUCore
@testable import RCUModels
import Synchronization
import Testing

private final class CriticDesktop: DesktopIO {
    let app = AppRef(name: "Editor", bundleId: "test.editor", pid: 42)
    let calls = Mutex<[(PrimitiveAction, UInt32?)]>([])
    let scenario: ActionCriticTests.Scenario
    let frame = ScreenRect(x: 0, y: 0, width: 10, height: 10)

    init(_ scenario: ActionCriticTests.Scenario) { self.scenario = scenario }

    func windowHeaderCheck(_ app: AppRef) async -> WindowHeaderCheck? {
        let id: UInt32 = scenario == .windowChanged ? 88 : 77
        let live = scenario == .moved ? frame.insetBy(-4) : frame
        return WindowHeaderCheck(windows: [.init(windowId: id, frame: live, isFocused: true)],
                                 hasDialogOrSheet: scenario == .sheet, focusedWindowId: id)
    }

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference, window: UInt32?) async throws -> ActionOutcome {
        calls.withLock { $0.append((action, window)) }
        if scenario == .throwsUndo { throw DesktopError.failed("denied") }
        return ActionOutcome(mode: .foreground, durationMs: 1)
    }

    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        try await perform(action, on: app, preference: preference, window: nil)
    }

    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data {
        #expect(maxSide == 640 && quality == 0.8)
        return Data([image.pixels[0]])
    }

    func frontmostApp() async -> AppRef? { app }
    func resolveApp(_ query: String?) async throws -> AppRef { app }
    func launch(_ query: String) async throws -> AppRef { throw DesktopError.unsupported("launch") }
    func activate(_ app: AppRef) async throws { throw DesktopError.unsupported("activate") }
    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot { throw DesktopError.unsupported("snapshot") }
    func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { [] }
    func capture(_ target: CaptureTarget) async throws -> CapturedImage { throw DesktopError.unsupported("capture") }
    func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { [] }
    func events(for app: AppRef) async -> AsyncStream<UIEvent> { AsyncStream { $0.finish() } }
    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { throw DesktopError.unsupported("watch") }
    func fileExists(_ path: String) -> Bool { false }
}

@Suite struct ActionCriticTests {
    enum Scenario: CaseIterable, Sendable {
        case hover, toolbarClick, drag, skippedDraw, multiStroke, mixed, uncertain, uncertainEffect
        case unchanged, noBefore, misaligned, outsideStroke, windowChanged, pidChanged, sheet, moved, interrupted, cancelled
        case verified, throwsUndo, notRestored, noPost, exhausted
    }

    private static func image(_ value: UInt8, shifted: Bool = false) -> CapturedImage {
        CapturedImage(width: 10, height: 10, pixels: [UInt8](repeating: value, count: 400),
                      origin: ScreenPoint(x: shifted ? 1 : 0, y: 0), scale: 1)
    }

    @Test(arguments: Scenario.allCases)
    func rollbackRequiresRuntimeAndPixelEvidence(_ scenario: Scenario) async throws {
        let desktop = CriticDesktop(scenario)
        let judge = RecordingJudge([
            "landed": .yesNo(0.08),
            "next_step": .choice("undo_and_retry", probabilities: ["undo_and_retry": 0.91], confidence: 0.91),
            "quality": .score(0.2, probabilities: ["0": 0.9], confidence: 0.9),
        ])
        var execution = ActionExecution()
        execution.lastDrawWindowId = 77
        execution.lastDrawAppPid = scenario == .pidChanged ? 99 : desktop.app.pid
        execution.lastStrokeBounds = scenario == .outsideStroke ? ScreenRect(x: 40, y: 40, width: 5, height: 5) : desktop.frame
        execution.executedDrawStrokeCount = 1
        switch scenario {
        case .hover, .skippedDraw: execution.executedDrawStrokeCount = 0
        case .toolbarClick, .drag:
            execution.executedDrawStrokeCount = 0
            execution.executedOtherMutatingCount = 1
        case .multiStroke: execution.executedDrawStrokeCount = 2
        case .mixed: execution.executedOtherMutatingCount = 1
        case .uncertain: execution.hasUncertainReceipt = true
        default: break
        }
        let step = StepRecord(id: 1, description: scenario == .skippedDraw ? "if exists e9 : draw w1" : String(describing: scenario),
                              outcome: "ok", ms: 1, effectState: scenario == .uncertainEffect ? .uncertain : .issued)
        var result = GoalResult(status: .completed, summary: "ok", steps: [step], observation: "old state")
        result.execution = execution
        let capture = CriticCapture(app: desktop.app, windowId: 77, windowFrame: desktop.frame,
                                    roi: ScreenRect(x: 0, y: 0, width: 1, height: 1),
                                    before: scenario == .noBefore ? nil : Self.image(10), fresh: {
            if desktop.calls.withLock({ $0.isEmpty }) {
                return Self.image(scenario == .unchanged ? 10 : 200, shifted: scenario == .misaligned)
            }
            if scenario == .noPost { throw DesktopError.failed("capture unavailable") }
            return Self.image(scenario == .notRestored ? 200 : 20)
        }, interrupted: { scenario == .interrupted })
        let context = OperationContext()
        if scenario == .cancelled { context.signal.revoke("cancelled") }
        let outcome = await OperationContext.$current.withValue(context) {
            await ActionCritic.evaluateAfterAct(
                intent: "draw a line", result: result, capture: capture, appName: "Editor",
                delivery: .foreground, privacy: .full, noRemoteImages: false, judge: judge, desktop: desktop,
                safety: SafetyGate(), sessionId: "test", remainingMs: {
                    scenario == .exhausted && !desktop.calls.withLock { $0.isEmpty } ? 0 : 4_000
                })
        }
        let calls = desktop.calls.withLock { $0 }
        let images = judge.asked.withLock { requests in
            requests.flatMap(\.state).compactMap { item -> Data? in
                if case .jpeg(let data) = item { return data }
                return nil
            }
        }
        let verified = scenario == .verified
        #expect(outcome.verifiedUndo == verified)
        #expect(outcome.note.contains("auto-undid") == verified)
        switch scenario {
        case .verified, .throwsUndo, .notRestored, .noPost, .exhausted:
            #expect(images == [Data([10]), Data([200])])
            #expect(outcome.attemptedUndo)
            #expect(calls.count == 1)
            let call = try #require(calls.first)
            #expect(call.0 == .key(KeyCombo(key: "z", modifiers: [.command])))
            #expect(call.1 == 77)
            if verified {
                #expect(outcome.note.contains("auto-undid (verified)"))
                #expect(outcome.replacementImage == Data([20]))
            } else if scenario == .throwsUndo {
                #expect(outcome.note.contains("undo_failed:"))
            } else {
                #expect(outcome.note.contains("undo_unverified"))
                #expect(outcome.replacementImage == (scenario == .notRestored ? Data([200]) : nil))
            }
            let engine = TaskEngine(desktop: desktop, planner: nil)
            engine.noteShown(Snapshot(id: 1, app: desktop.app, windows: [], elements: [], focusedRef: nil,
                                      truncated: false, durationMs: 1), refs: ["w1"])
            var image: Data? = Data([255])
            var diff: VisualDiffSummary? = VisualDiffSummary(changedFraction: 1, changedPixels: 100, meanDeltaE: 20)
            outcome.apply(to: &result, engine: engine, image: &image, diff: &diff)
            #expect(engine.lastShown(desktop.app) == nil && result.observation == nil)
            #expect(image == outcome.replacementImage && diff == outcome.replacementDiff)
        default:
            #expect(!outcome.attemptedUndo && calls.isEmpty)
            #expect(outcome.note.contains(scenario == .cancelled ? "cancelled" : "advisory-only"))
            if scenario == .noBefore { #expect(images == [Data([200])]) }
        }
    }
}
