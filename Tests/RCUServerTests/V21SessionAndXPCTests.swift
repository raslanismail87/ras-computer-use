import Foundation
import Testing
@testable import RCUCore
@testable import RCUServer

@Suite struct V21SessionAndXPCTests {
    @Test func sessionManagerIsolatesClientsAndCancelsOnlyDisconnectedSubtree() async {
        let registry = OperationRegistry()
        let manager = SessionManager(
            registry: registry,
            ceilingPrivacy: .structural,
            ceilingAttention: .strictBackground
        )

        let sA = manager.session(clientId: "claude", sessionId: "s1", privacy: .full, attention: .foreground)
        let sB = manager.session(clientId: "codex", sessionId: "s1", privacy: .full, attention: .foreground)

        // Isolated ShownStates & StrokeBank instances per session.
        #expect(sA.shown !== sB.shown)
        #expect(sA.strokes !== sB.strokes)
        // Kernel ceilings cannot be loosened.
        #expect(sA.privacy == .structural)
        #expect(sA.attention == .strictBackground)
        #expect(manager.clientCount == 2 && manager.sessionCount == 2)

        let opA = OperationContext(id: "op-claude")
        let opB = OperationContext(id: "op-codex")
        let done = Flag()

        let taskA = Task { await registry.track(opA, scope: sA.scope) { while !done.isSet { await pause(5) } } }
        let taskB = Task { await registry.track(opB, scope: sB.scope) { while !done.isSet { await pause(5) } } }
        await pause(30)

        manager.disconnectClient("claude")
        #expect(opA.signal.isRevoked)
        #expect(!opB.signal.isRevoked, "disconnecting claude must not cancel codex")
        #expect(manager.clientCount == 1 && manager.sessionCount == 1)

        // Registry must remain unpoisoned for new connections.
        let sC = manager.session(clientId: "cli", sessionId: "s2")
        let opC = OperationContext(id: "op-cli")
        let revoked = await registry.track(opC, scope: sC.scope) { opC.signal.isRevoked }
        #expect(!revoked)

        // Pre-cancelled / missing-requirement probe fails closed without leaking continuation.
        let unauthed = await XPCKernelBackend.probe(serviceName: "de.raslan.rcu.nonexistent.\(UUID().uuidString)",
                                                    timeoutMs: 100, codeSigningRequirement: nil)
        #expect(!unauthed)
        #expect(RCUKernelConstants.isCompatiblePingReply("\(RCUKernelConstants.protocolVersion):pid=123"))
        #expect(!RCUKernelConstants.isCompatiblePingReply("2.1.0:pid=123"))
        #expect(!RCUKernelConstants.isCompatiblePingReply("arbitrary"))

        // Closing a session permanently fences its scope and changes incarnation on reopen (P0-08, P1-06).
        let oldScope = sC.scope
        let oldInc = sC.incarnation
        manager.closeSession(clientId: "cli", sessionId: "s2")
        let lateOp = OperationContext(id: "late-after-close")
        let denied = registry.reserve(lateOp, scope: oldScope, callId: "c-late")
        #expect(denied != nil && lateOp.signal.isRevoked)
        let sC2 = manager.session(clientId: "cli", sessionId: "s2")
        #expect(sC2.incarnation != oldInc && sC2.scope != oldScope)
        let freshOp = OperationContext(id: "fresh-after-reopen")
        #expect(registry.reserve(freshOp, scope: sC2.scope, callId: "c-fresh") == nil)
        registry.release(id: freshOp.id)
        done.set()
        await taskA.value
        await taskB.value
    }

    @Test func toolResultWireRoundTripsTextImageAndStructured() throws {
        let orig = ToolResult(
            [.text("hello"), .image(Data([1, 2, 3, 4]), mimeType: "image/jpeg")],
            isError: false,
            outcome: "succeeded",
            structured: ["count": .number(42)]
        )
        let data = try JSONEncoder().encode(ToolResultWire(result: orig))
        let decoded = try JSONDecoder().decode(ToolResultWire.self, from: data).toToolResult()
        #expect(decoded.content.count == 2)
        if case .text(let t) = decoded.content[0] { #expect(t == "hello") } else { Issue.record("expected text") }
        if case .image(let d, let m) = decoded.content[1] {
            #expect(d == Data([1, 2, 3, 4]) && m == "image/jpeg")
        } else {
            Issue.record("expected image")
        }
        #expect(decoded.outcome == "succeeded")
        #expect(!decoded.isError)
    }

    @Test func goalArgumentsParsesAttentionAndOverridesForegroundWhenStrict() throws {
        let req = try GoalArguments.goal([
            "goal": .string("click save"),
            "foreground": .bool(true),
            "attention": .string("strict_background"),
        ])
        #expect(req.attention == .strictBackground)
        #expect(req.delivery == .backgroundFirst)
        // attention=foreground alone selects foreground delivery (P1-03).
        let fg = try GoalArguments.goal([
            "goal": .string("click save"),
            "attention": .string("foreground"),
        ])
        #expect(fg.delivery == .foreground)

        let act = try GoalArguments.act([
            "program": .string("1 key return"),
            "attention": .string("background_first"),
        ])
        #expect(act.request.attention == .backgroundFirst)

        #expect(throws: (any Error).self) {
            _ = try GoalArguments.goal(["goal": .string("x"), "attention": .string("invalid")])
        }
    }

    private final class DummyWatch: RegionWatch {
        func wait(for signal: RegionSignal, quietMs: Int, timeoutMs: Int) async -> Bool { false }
        func stop() async {}
    }

    private final class LookFakeDesktop: DesktopIO, @unchecked Sendable {
        let app = AppRef(name: "Sketch", bundleId: "com.example.sketch", pid: 42)
        let snap: Snapshot
        let lock = NSLock()
        var lastSnapshotOptions: SnapshotOptions?
        var captureError: Error?

        init() {
            let win = WindowInfo(ref: "w1", title: "Artboard", role: "AXWindow",
                                 frame: ScreenRect(x: 0, y: 0, width: 1000, height: 800),
                                 isMain: true, isFocused: true, windowId: 7)
            let btn = UIElement(ref: "e1", role: "AXButton", title: "Brush",
                                frame: ScreenRect(x: 20, y: 20, width: 60, height: 24),
                                actions: ["AXPress"], windowRef: "w1")
            self.snap = Snapshot(id: 1, app: app, windows: [win], elements: [btn], focusedRef: nil, truncated: false, durationMs: 1)
        }

        func frontmostApp() async -> AppRef? { app }
        func resolveApp(_ query: String?) async throws -> AppRef { app }
        func launch(_ query: String) async throws -> AppRef { app }
        func activate(_ app: AppRef) async throws {}
        func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
            lock.withLock { lastSnapshotOptions = options }
            return snap
        }
        func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { [] }
        func comparePreview(windowId: UInt32, normalizedRect: ScreenRect?, referencePath: String, keyFiles: [String],
                            referenceROI: ScreenRect?, grid: Bool, flipHorizontal: Bool) async throws -> (comparison: VisualComparison, jpeg: Data?) {
            #expect(windowId == 7)
            #expect(normalizedRect == ScreenRect(x: 0.5, y: 0.25, width: 0.25, height: 0.25))
            #expect(referenceROI == ScreenRect(x: 0.5, y: 0, width: 0.5, height: 0.5))
            #expect(grid && flipHorizontal)
            return (VisualComparison(score: 1, ssim: 1, edgeF1: 1, meanDeltaE: 0), Data([1, 2, 3]))
        }
        func capture(_ target: CaptureTarget) async throws -> CapturedImage {
            if let err = lock.withLock({ captureError }) { throw err }
            return CapturedImage(width: 10, height: 10, pixels: [], origin: ScreenPoint(x: 0, y: 0), scale: 1.0)
        }
        func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { Data([0xFF, 0xD8]) }
        func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { [] }
        func events(for app: AppRef) async -> AsyncStream<UIEvent> { AsyncStream { $0.finish() } }
        func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { DummyWatch() }
        func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
            ActionOutcome(mode: .accessibility, durationMs: 1)
        }
        func fileExists(_ path: String) -> Bool { false }
    }

    @Test func matchedVisualComparisonReturnsOnlyOneImage() async throws {
        let fake = LookFakeDesktop()
        let shown = TaskEngine.ShownStates()
        let engine = TaskEngine(desktop: fake, planner: nil, shown: shown)
        let canvas = CanvasFrame(kind: .explicit, windowId: 7, windowFrame: try #require(fake.snap.windows.first?.frame),
                                 normalizedRect: ScreenRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        shown.recordShown(fake.snap, refs: [], canvas: canvas)
        let options = SharedLookExecutor.Options(
            allowCompare: true, keyFiles: { [] }, disclosure: .full,
            captureRegionZoom: { _, _, _, _, _ in throw DesktopError.failed("unexpected second capture") },
            permissionMissing: { _, _ in .text("missing", isError: true) }
        )
        let report = try await SharedLookExecutor.run(
            desktop: fake, engine: engine,
            arguments: ["compare": "/tmp/synthetic.png", "region": "canvas:0.5,0,0.5,0.5", "flip_h": true],
            options: options
        )
        #expect(report.text.contains("REF | LIVE"))
        #expect(report.content.count == 2)
        #expect(report.content.last == .image(Data([1, 2, 3]), mimeType: "image/jpeg"))
    }

    @Test func sharedLookExecutorEnforcesCompareExclusionAndDefersNoteShown() async throws {
        let fake = LookFakeDesktop()
        let shown = TaskEngine.ShownStates()
        let engine = TaskEngine(desktop: fake, planner: nil, shown: shown)

        func makeOpts(disclosure: DisclosurePolicy = .full) -> SharedLookExecutor.Options {
            SharedLookExecutor.Options(
                allowCompare: false,
                keyFiles: { [] },
                disclosure: disclosure,
                answerQuery: { _, _ in nil },
                captureRegionZoom: { _, _, rect, _, _ in
                    (CapturedImage(width: 10, height: 10, pixels: [], origin: ScreenPoint(x: 0, y: 0), scale: 1.0),
                     ScreenRect(x: 0, y: 0, width: 1000, height: 800), rect)
                },
                permissionMissing: { detail, _ in .text("missing: \(detail)", isError: true) },
                budgetRange: 200...12_000
            )
        }

        // Host-scoped file exclusion rejects `compare` when `allowCompare == false`.
        let cmpRes = try await SharedLookExecutor.run(
            desktop: fake, engine: engine,
            arguments: ["compare": .string("/tmp/ref.png")],
            options: makeOpts()
        )
        #expect(cmpRes.isError && cmpRes.text.contains("host-scoped file exclusion"))
        #expect(shown.lastRecord(for: fake.app.pid) == nil)

        // Structural disclosure rejects `look(query:)`.
        let structRes = try await SharedLookExecutor.run(
            desktop: fake, engine: engine,
            arguments: ["query": .string("what tool is selected?")],
            options: makeOpts(disclosure: .structural)
        )
        #expect(structRes.isError && structRes.text.contains("structural"))
        #expect(shown.lastRecord(for: fake.app.pid) == nil)

        // P0-06: Explicit `image: true` failing with `permissionMissing` must NOT advance `ShownStates`.
        fake.lock.withLock { fake.captureError = DesktopError.permissionMissing("screen recording") }
        await #expect(throws: DesktopError.self) {
            _ = try await SharedLookExecutor.run(
                desktop: fake, engine: engine,
                arguments: ["image": .bool(true)],
                options: makeOpts()
            )
        }
        #expect(shown.lastRecord(for: fake.app.pid) == nil)

        // Implicit image (`region`) absorbs `permissionMissing` into `(no picture:` and records shown state,
        // while `focused_only: true` propagates `allWindows: false`.
        let regRes = try await SharedLookExecutor.run(
            desktop: fake, engine: engine,
            arguments: ["region": .string("0,0,0.5,0.5"), "focused_only": .bool(true), "find": .string("Brush")],
            options: makeOpts()
        )
        #expect(!regRes.isError)
        #expect(regRes.text.contains("Brush") && regRes.text.contains("(no picture:"))
        #expect(fake.lock.withLock { fake.lastSnapshotOptions }?.allWindows == false)
        let rec = try #require(shown.lastRecord(for: fake.app.pid))
        #expect(rec.refs.contains("e1") && rec.options.allWindows == false)

        // `query` zero-key fallback returns the observation cleanly when `answerQuery` returns `nil`.
        fake.lock.withLock { fake.captureError = nil }
        let qRes = try await SharedLookExecutor.run(
            desktop: fake, engine: engine,
            arguments: ["query": .string("find brush"), "need": .string("controls")],
            options: makeOpts()
        )
        #expect(!qRes.isError && qRes.text.contains("no model key configured"))

        // Cross-window canvas guard: when a dialog window (id != cached canvas.windowId) is focused,
        // `captureAfterPicture` must pass `canvasFrame == nil` and not crop the dialog with the parent canvas rect.
        let parentCanvas = CanvasFrame(kind: .explicit, windowId: 999,
                                       windowFrame: ScreenRect(x: 0, y: 0, width: 1000, height: 800),
                                       normalizedRect: ScreenRect(x: 0.25, y: 0.1, width: 0.4, height: 0.8))
        engine.setCanvas(parentCanvas, for: fake.app)
        final class CaptureBox: @unchecked Sendable {
            let lock = NSLock()
            var receivedCanvas: CanvasFrame?
            var receivedROI: ScreenRect?
        }
        let box = CaptureBox()
        _ = await SharedPictureCapture.captureAfterPicture(
            desktop: fake, appName: nil, mode: .roi,
            roi: ToolCatalog.RegionSpec(rect: ScreenRect(x: 0, y: 0, width: 0.5, height: 0.5), inCanvas: true),
            baselineWindowId: nil, allowanceMs: 1000, engine: engine,
            captureVisualDiff: { _, _, cf, _, roi, _ in
                box.lock.withLock { box.receivedCanvas = cf; box.receivedROI = roi }
                return (VisualDiffSummary(changedFraction: 1, changedPixels: 100, meanDeltaE: 0), Data([0xFF, 0xD8]))
            }
        )
        #expect(box.lock.withLock { box.receivedCanvas } == nil)
        #expect(box.lock.withLock { box.receivedROI } == nil)
    }
}
