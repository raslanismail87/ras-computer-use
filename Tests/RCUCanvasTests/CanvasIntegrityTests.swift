import Foundation
import Testing
@testable import RCUCanvas
@testable import RCUCore
import RCUPaint

/// An in-memory painting app: state operations record what they did and cache what they set.
final class FakeCanvas: CanvasCapabilities, @unchecked Sendable {
    let app = AppRef(name: "Paint", bundleId: "com.example.paint", pid: 77)
    private let lock = NSLock()
    private var _calls: [String] = []
    private(set) var color: SRGB8?
    private(set) var size: Double?
    private(set) var layer: String?
    var calls: [String] { lock.withLock { _calls } }
    func clearCalls() { lock.withLock { _calls = [] } }
    private func note(_ s: String) { lock.withLock { _calls.append(s) } }

    func isSelected(_ name: String) -> Bool { layer == name }
    func invalidate() { color = nil; size = nil; layer = nil }
    func forgetVisualTargets() {}
    func selectLayer(_ name: String) async throws { note("layer \(name)"); layer = name }
    func setColor(_ c: SRGB8) async throws { note("color \(c.hex)"); color = c }
    func setBrushSize(_ px: Double) async throws { note("size \(px)"); size = px }
    func selectBrushTool() async throws {}
    func setSmoothingOff() async throws {}
    func deselect() async throws {}
    func fitToView() async throws {}
    func zoomTo100() async throws {}
    func zoomIn() async throws {}
    func pan(by delta: Point, viewport: ScreenRect) async throws {}
    func undo() async throws {}
    func layerNames() async throws -> [String] { [] }
    func allLayerNames() async throws -> [String] { [] }
    func renameLayer(_ old: String, to new: String) async throws {}
    func addLayer(named name: String) async throws {}
    func hideLayer(_ name: String) async throws {}
    func save(to path: String, document: CanvasOps.ExpectedDocument?) async throws {}
    func saveAgain(_ path: String, document: CanvasOps.ExpectedDocument?) async throws {}
}

/// A desktop with a layer panel of three rows whose highlight moves only when `follows` is true.
final class PanelDesktop: DesktopIO, @unchecked Sendable {
    let app = AppRef(name: "Paint", bundleId: "com.example.paint", pid: 77)
    private let lock = NSLock()
    var follows = true
    private var highlighted = 0
    private(set) var clicks = 0
    private(set) var drags: [[ScreenPoint]] = []
    let rows = [ScreenRect(x: 0, y: 100, width: 200, height: 24), ScreenRect(x: 0, y: 124, width: 200, height: 24), ScreenRect(x: 0, y: 148, width: 200, height: 24)]
    let names = ["Sky", "Ground", "Background"]

    func frontmostApp() async -> AppRef? { app }
    func resolveApp(_ query: String?) async throws -> AppRef { app }
    func launch(_ query: String) async throws -> AppRef { app }
    func activate(_ app: AppRef) async throws {}
    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
        let els = rows.enumerated().map { i, f in
            UIElement(ref: "e\(i + 1)", role: "AXGroup", title: names[i], frame: f, actions: ["AXPress"], depth: 3, windowRef: "w1")
        }
        return Snapshot(id: UInt64(Date().timeIntervalSince1970 * 1000), app: app,
                        windows: [WindowInfo(ref: "w1", title: "doc.kra", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 400, height: 300), isMain: true, isFocused: true)],
                        elements: options.maxElements == 0 ? [] : els, focusedRef: nil, truncated: false, durationMs: 0)
    }
    func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { [] }
    func capture(_ target: CaptureTarget) async throws -> CapturedImage {
        var px = [UInt8](repeating: 230, count: 400 * 300 * 4)
        let row = rows[lock.withLock { highlighted }]
        for y in Int(row.minY)..<Int(row.maxY) { for x in 0..<200 { let i = (y * 400 + x) * 4; px[i] = 40; px[i + 1] = 90; px[i + 2] = 200 } }
        return CapturedImage(width: 400, height: 300, pixels: px, origin: ScreenPoint(x: 0, y: 0), scale: 1)
    }
    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { Data() }
    func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { [] }
    func events(for app: AppRef) async -> AsyncStream<UIEvent> { AsyncStream { _ in } }
    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { throw DesktopError.unsupported("no watch") }
    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        if case .drag(let points, _, _, _) = action { lock.withLock { drags.append(points) } }
        if case .click(let p, _, _, _) = action, let i = rows.firstIndex(where: { $0.contains(p) }) {
            lock.withLock {
                clicks += 1
                if follows { highlighted = i }
            }
        }
        return ActionOutcome(mode: .foreground, durationMs: 0)
    }
    func fileExists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
}

func plan(colors: [SRGB8] = [SRGB8(200, 40, 40), SRGB8(40, 40, 200)]) -> PaintPlan {
    PaintPlan(width: 60, height: 40, palette: colors.map { PaletteEntry(color: $0, name: "c") }, layers: [
        PaintLayer(name: "Sky", kind: .region, strokes: [PaintStroke(color: 0, width: 8, points: [Point(5, 10), Point(55, 10)], role: .edge)]),
        PaintLayer(name: "Ground", kind: .region, strokes: [PaintStroke(color: 1, width: 8, points: [Point(5, 30), Point(55, 30)], role: .edge)]),
    ])
}

@Suite struct CanvasStateTests {
    @Test func recoveryReestablishesLayerColourAndSize() async throws {
        let fake = FakeCanvas()
        let session = CanvasSession(ops: fake, desktop: PanelDesktop(), plan: plan(), scale: 1) { _, _ in }
        let tiled = try Tiling.split(plan: plan(), grid: ScreenGrid(pointsPerPixel: 4), viewportWidth: 300, viewportHeight: 200)
        let piece = try #require(tiled.pieces.first { $0.layer == 1 })
        try await session.establish(for: piece)
        #expect(fake.calls.count == 3)
        fake.clearCalls()
        try await session.establish(for: piece)
        #expect(fake.calls.isEmpty, "verified state already in place is not set again")
        // An interruption invalidates everything the person may have changed; the next stroke sets it all again.
        fake.invalidate()
        try await session.establish(for: piece)
        #expect(fake.calls == ["layer Ground", "color \(SRGB8(40, 40, 200).hex)", "size \(session.brushSize(for: 8))"])
    }

    @Test func aLayerClickWithoutASelectionEffectIsNotCached() async throws {
        let d = PanelDesktop()
        d.follows = false
        let ops = CanvasOps(engine: TaskEngine(desktop: d, planner: nil), desktop: d, app: d.app)
        await #expect(throws: CanvasError.self) { try await ops.selectLayer("Ground") }
        #expect(ops.layer == nil && !ops.isSelected("Ground"))
        #expect(d.clicks == 2, "one more click, then the failure")
        d.follows = true
        try await ops.selectLayer("Ground")
        #expect(ops.layer == "Ground")
    }

    @Test func aPageEdgeIsFoundWhenTheViewportStartsOnTheFrame() {
        var px = [UInt8](repeating: 0, count: 200 * 200 * 4)
        for y in 0..<200 {
            for x in 0..<200 {
                let i = (y * 200 + x) * 4
                let v: UInt8 = y < 4 ? 56 : (y >= 50 && x >= 20 && x < 180 ? 255 : 128)
                px[i] = v; px[i + 1] = v; px[i + 2] = v; px[i + 3] = 255
            }
        }
        let cap = CapturedImage(width: 200, height: 200, pixels: px, origin: ScreenPoint(x: 0, y: 0), scale: 1)
        let e = CanvasView.visibleEdges(cap, viewport: ScreenRect(x: 0, y: 0, width: 200, height: 200), border: [128, 128, 128])
        #expect(e.top.map { abs($0 - 50) < 1.5 } == true, "\(e)")
        #expect(e.left.map { abs($0 - 20) < 1.5 } == true, "\(e)")
    }

    @Test func aPanOverAFractionalViewportEndsInWholePoints() async throws {
        let d = PanelDesktop()
        let ops = CanvasOps(engine: TaskEngine(desktop: d, planner: nil), desktop: d, app: d.app)
        try await ops.pan(by: Point(x: 1051, y: 879), viewport: ScreenRect(x: 72, y: 130, width: 1374, height: 653.5))
        #expect(d.drags.count == 2, "\(d.drags.count) drags")
        let moved = d.drags.reduce((0.0, 0.0)) { sum, path in (sum.0 + path.last!.x - path.first!.x, sum.1 + path.last!.y - path.first!.y) }
        #expect(moved.0 == 1051 && moved.1 == 879, "\(moved)")
    }

    @Test func correctionDecidesWhichOrdersAreAllowed() {
        #expect(CanvasSession.allowedStrategies(correctionPasses: 0) == TileOrderStrategy.exactOrder)
        #expect(CanvasSession.allowedStrategies(correctionPasses: 2) == Set(TileOrderStrategy.allCases))
    }
}

@Suite struct CheckpointIdentityTests {
    static func file(_ c: PaintCheckpoint) throws -> String {
        let path = NSTemporaryDirectory() + "rcu-ckpt-\(UUID().uuidString).json"
        try JSONEncoder().encode(c).write(to: URL(fileURLWithPath: path))
        return path
    }

    @Test func onlyACheckpointOfTheSameWorkAndDocumentResumes() throws {
        let p = plan()
        let session = CanvasSession(ops: FakeCanvas(), desktop: PanelDesktop(), plan: p, scale: 1) { _, _ in }
        let digest = CanvasSession.digest(of: p)
        let good = PaintCheckpoint(version: 2, planHash: session.legacyHash(), planDigest: digest, document: "/tmp/doc.kra", layersReady: true, stepsDone: 3)
        #expect(try session.resumable(try Self.file(good), digest: digest)?.stepsDone == 3)
        var legacy = good; legacy.version = nil
        #expect(throws: CanvasError.self) { try session.resumable(try Self.file(legacy), digest: digest) }
        var noDocument = good; noDocument.document = nil
        #expect(throws: CanvasError.self) { try session.resumable(try Self.file(noDocument), digest: digest) }
        #expect(try session.resumable(nil, digest: digest) == nil)
    }

    @Test func samePlanCountsWithDifferentPaintAreDifferentWork() throws {
        let a = plan(), b = plan(colors: [SRGB8(200, 40, 40), SRGB8(40, 200, 40)])
        let sa = CanvasSession(ops: FakeCanvas(), desktop: PanelDesktop(), plan: a, scale: 1) { _, _ in }
        let sb = CanvasSession(ops: FakeCanvas(), desktop: PanelDesktop(), plan: b, scale: 1) { _, _ in }
        #expect(sa.legacyHash() == sb.legacyHash(), "the old identity could not tell them apart")
        #expect(CanvasSession.digest(of: a) != CanvasSession.digest(of: b))
        let checkpoint = PaintCheckpoint(version: 2, planHash: sa.legacyHash(), planDigest: CanvasSession.digest(of: a), document: "/tmp/doc.kra",
                                         layersReady: true, stepsDone: 1)
        #expect(throws: CanvasError.self) { try sb.resumable(try Self.file(checkpoint), digest: CanvasSession.digest(of: b)) }
    }

    @Test func aChangedViewChangesTheExecutionSequence() throws {
        let p = plan()
        let wide = try Tiling.split(plan: p, grid: ScreenGrid(pointsPerPixel: 4), viewportWidth: 300, viewportHeight: 200)
        let narrow = try Tiling.split(plan: p, grid: ScreenGrid(pointsPerPixel: 4), viewportWidth: 140, viewportHeight: 200)
        #expect(CanvasSession.digest(of: wide.steps(.colorMajor), pieces: wide.pieces) != CanvasSession.digest(of: narrow.steps(.colorMajor), pieces: narrow.pieces))
    }
}

@Suite struct SaveAndQualityTests {
    static func kra(_ path: String, plan p: PaintPlan, layers: [String], merged: RGBAImage) throws {
        try KraWriter.write(to: URL(fileURLWithPath: path), width: p.width, height: p.height, layers: layers.map { .init(name: $0, image: RGBAImage(width: p.width, height: p.height)) }, merged: merged)
    }

    @Test func onlyAFreshReadableSaveOfThisDocumentCounts() throws {
        let p = plan()
        let path = NSTemporaryDirectory() + "rcu-save-\(UUID().uuidString).kra"
        let expected = CanvasOps.ExpectedDocument(width: p.width, height: p.height, layers: ["Sky", "Ground"])
        let desktop = PanelDesktop()
        try Self.kra(path, plan: p, layers: ["Sky", "Ground"], merged: Simulator.render(plan: p))
        let before = desktop.fileStamp(path)
        // The older file is still there: a save that failed (or waits at an overwrite question) is not a save.
        #expect(!CanvasOps.saved(path, since: before, desktop: desktop, document: expected))
        // Saving unchanged content again rewrites the file and counts.
        Thread.sleep(forTimeInterval: 0.01)
        try FileManager.default.removeItem(atPath: path)
        try Self.kra(path, plan: p, layers: ["Sky", "Ground"], merged: Simulator.render(plan: p))
        #expect(CanvasOps.saved(path, since: before, desktop: desktop, document: expected))
        // A written file that is another document, or not a document, does not count.
        try FileManager.default.removeItem(atPath: path)
        try Self.kra(path, plan: p, layers: ["Other"], merged: Simulator.render(plan: p))
        #expect(!CanvasOps.saved(path, since: before, desktop: desktop, document: expected))
        try Data("not a kra".utf8).write(to: URL(fileURLWithPath: path))
        #expect(!CanvasOps.saved(path, since: before, desktop: desktop, document: expected))
    }

    @Test func theSavedFilesQualityDecidesCompletion() throws {
        let p = plan()
        let session = CanvasSession(ops: FakeCanvas(), desktop: PanelDesktop(), plan: p, scale: 1) { _, _ in }
        let good = NSTemporaryDirectory() + "rcu-q-\(UUID().uuidString).kra", blank = NSTemporaryDirectory() + "rcu-q-\(UUID().uuidString).kra"
        try Self.kra(good, plan: p, layers: ["Sky", "Ground"], merged: Simulator.render(plan: p))
        try Self.kra(blank, plan: p, layers: ["Sky", "Ground"], merged: RGBAImage(width: p.width, height: p.height))
        #expect(try session.assessQuality(good, PaintJobOptions()).passed)
        let residual = try session.assessQuality(blank, PaintJobOptions())
        #expect(!residual.passed && residual.against == "simulation")
    }
}

/// A canvas that keeps changing for the first captures (a view still settling, a stroke still being drawn).
final class SettlingDesktop: DesktopIO, @unchecked Sendable {
    let app = AppRef(name: "Paint", bundleId: "com.example.paint", pid: 78)
    private let lock = NSLock()
    private var captures = 0
    var unsettledFor = 4
    var settledShade: UInt8 = 50
    func frontmostApp() async -> AppRef? { app }
    func resolveApp(_ query: String?) async throws -> AppRef { app }
    func launch(_ query: String) async throws -> AppRef { app }
    func activate(_ app: AppRef) async throws {}
    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot {
        Snapshot(id: 1, app: app, windows: [], elements: [], focusedRef: nil, truncated: false, durationMs: 0)
    }
    func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { [] }
    var count: Int { lock.withLock { captures } }
    func capture(_ target: CaptureTarget) async throws -> CapturedImage {
        let n = lock.withLock { captures += 1; return captures }
        // Each capture before settling shows a different frame; afterwards the frame stays the same.
        let shade: UInt8 = n <= unsettledFor ? UInt8(200 - n * 30) : settledShade
        return CapturedImage(width: 100, height: 100, pixels: [UInt8](repeating: shade, count: 100 * 100 * 4), origin: ScreenPoint(x: 0, y: 0), scale: 1)
    }
    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { Data() }
    func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { [] }
    func events(for app: AppRef) async -> AsyncStream<UIEvent> { AsyncStream { _ in } }
    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { throw DesktopError.unsupported("no watch") }
    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        ActionOutcome(mode: .foreground, durationMs: 0)
    }
    func fileExists(_ path: String) -> Bool { false }
}

@Suite struct ReadinessTests {
    @Test func aViewIsReadOnlyOnceItStoppedChanging() async throws {
        let d = SettlingDesktop()
        let session = CanvasSession(ops: FakeCanvas(), desktop: d, plan: plan(), scale: 1) { _, _ in }
        let cap = try await session.settledCapture()
        #expect(cap.pixels[0] == d.settledShade)
        #expect(d.count >= d.unsettledFor + 2)
    }

    @Test func aProbeStrokeIsMeasuredOnlyOnceItShowedAndHeldStill() async throws {
        let d = SettlingDesktop()
        d.unsettledFor = 3
        let session = CanvasSession(ops: FakeCanvas(), desktop: d, plan: plan(), scale: 1) { _, _ in }
        let before = RGBAImage(width: 20, height: 20, pixels: [UInt8](repeating: 255, count: 20 * 20 * 4))
        let after = try await session.shownChange(ScreenRect(x: 10, y: 10, width: 20, height: 20), from: before)
        #expect(after.0.pixels.first == d.settledShade)
    }
}
