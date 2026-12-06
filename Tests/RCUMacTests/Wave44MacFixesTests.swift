import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

/// Runs synchronous image generation + Vision detection off Swift's cooperative thread pool at utility QoS
/// so parallel timer tests never contend for cooperative pool threads.
private func runOffPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
            continuation.resume(returning: work())
        }
    }
}

private func detectFrameOffPool(
    width: Int,
    height: Int,
    background: (r: UInt8, g: UInt8, b: UInt8),
    rects: [(x0: Int, y0: Int, x1: Int, y1: Int, r: UInt8, g: UInt8, b: UInt8)] = [],
    windowId: UInt32,
    windowFrame: ScreenRect
) async -> CanvasFrame {
    await runOffPool {
        let cg = makeW44Image(width: width, height: height, background: background, rects: rects)
        return VisionPerception.detectCanvasFrame(cgImage: cg, windowId: windowId, windowFrame: windowFrame)
    }
}

/// Fast CoreGraphics canvas builder (top-left coordinates) so large `1728×1020` test frames render in < 1 ms in Debug.
private func makeW44Image(
    width: Int,
    height: Int,
    background: (r: UInt8, g: UInt8, b: UInt8),
    rects: [(x0: Int, y0: Int, x1: Int, y1: Int, r: UInt8, g: UInt8, b: UInt8)] = []
) -> CGImage {
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    ctx.setFillColor(red: CGFloat(background.r) / 255, green: CGFloat(background.g) / 255, blue: CGFloat(background.b) / 255, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for rect in rects {
        ctx.setFillColor(red: CGFloat(rect.r) / 255, green: CGFloat(rect.g) / 255, blue: CGFloat(rect.b) / 255, alpha: 1)
        // Flip top-left test coordinates into CoreGraphics bottom-left coordinates.
        let cgY = height - rect.y1
        ctx.fill(CGRect(x: rect.x0, y: cgY, width: rect.x1 - rect.x0, height: rect.y1 - rect.y0))
    }
    return ctx.makeImage()!
}

@Suite(.serialized) struct Wave44MacFixesTests {

    // MARK: - 1. `Apps.running` Live Discovery in CLI Daemon Mode & `CFBundleExecutable`

    @Test func liveApplicationsDiscoversWindowServerAppsWhenNSWorkspaceListIsStale() async {
        struct DiscoveryResult: Sendable {
            var allValid: Bool
            var finderRunning: Bool
            var finderWindowPresent: Bool
            var finderDiscoveredFromEmptyWorkspace: Bool
            var dedupCount: Int?
            var resolvedFinderBundleId: String?
        }

        let res: DiscoveryResult = await runOffPool {
            let discovered = Apps.liveApplications(workspace: [])
            let allValid = discovered.allSatisfy { !$0.isTerminated && $0.activationPolicy != .prohibited }
            let finderApps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder")
                .filter { !$0.isTerminated }
            let finderPids = Set(finderApps.map(\.processIdentifier))
            let windowPids = Set(Apps.windowOwnerPids())
            let finderHasWindow = !finderPids.isDisjoint(with: windowPids)
            let finderDiscovered = discovered.contains { $0.bundleIdentifier == "com.apple.finder" }
            let dedupCount: Int? = discovered.first.map { first in
                let merged = Apps.liveApplications(workspace: [first], windowPids: [first.processIdentifier, first.processIdentifier])
                return merged.filter { $0.processIdentifier == first.processIdentifier }.count
            }
            let resolvedBundle = finderApps.isEmpty ? nil : Apps.running("Finder")?.bundleIdentifier
            return DiscoveryResult(
                allValid: allValid,
                finderRunning: !finderApps.isEmpty,
                finderWindowPresent: finderHasWindow,
                finderDiscoveredFromEmptyWorkspace: finderDiscovered,
                dedupCount: dedupCount,
                resolvedFinderBundleId: resolvedBundle
            )
        }

        #expect(res.allValid)
        if res.finderWindowPresent {
            #expect(res.finderDiscoveredFromEmptyWorkspace,
                    "CGWindowListCopyWindowInfo fallback must discover Finder even when NSWorkspace cache is empty")
        }
        if let dedup = res.dedupCount {
            #expect(dedup == 1)
        }
        if res.finderRunning {
            #expect(res.resolvedFinderBundleId == "com.apple.finder")
        }
    }

    @Test func appNamesIncludesCFBundleExecutableForElectronAndCustomProfileApps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-w44-appnames-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Visual Studio Code.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleDisplayName": "Visual Studio Code",
            "CFBundleName": "Code",
            "CFBundleExecutable": "Electron",
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))

        let names = AppNames.of(app)
        #expect(names.contains("Visual Studio Code"))
        #expect(names.contains("Code"))
        #expect(names.contains("Electron"))
    }

    // MARK: - 2. Cold-Window First-Stroke `leftMouseDown` Settle

    @Test func eventPosterDrawZeroFloorStaysZeroSleepAndRealFloorSettlesFirstStrokeOnly() async throws {
        final class TimedLog: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(type: CGEventType, ns: UInt64)] = []
            func record(_ e: CGEvent) {
                let now = DispatchTime.now().uptimeNanoseconds
                lock.withLock { items.append((e.type, now)) }
            }
            var all: [(type: CGEventType, ns: UInt64)] { lock.withLock { items } }
        }

        let s1 = Stroke(points: [ScreenPoint(x: 100, y: 100), ScreenPoint(x: 120, y: 100), ScreenPoint(x: 140, y: 100)])
        let s2 = Stroke(points: [ScreenPoint(x: 200, y: 200), ScreenPoint(x: 220, y: 200)])

        // Case A: strokeFloorMicros == 0 stays zero-sleep and emits zero extra events.
        let fastLog = TimedLog()
        let fastPoster = EventPoster(sink: { e, _ in fastLog.record(e) }, label: "test.w44.draw.zero")
        fastPoster.strokeFloorMicros = 0
        fastPoster.modifierHeldByPerson = { false }
        try await fastPoster.run {
            try $0.draw([s1, s2], pacingMicros: 0, modifiers: [], target: .process(0))
        }
        let fastEvents = fastLog.all
        let arrival = Array(repeating: CGEventType.mouseMoved, count: EventPoster.arrivalSteps)
        #expect(fastEvents.map(\.type) == arrival + [
            .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp,
            .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp,
        ])
        if let firstNs = fastEvents.first?.ns, let lastNs = fastEvents.last?.ns {
            let fastSpanMs = Double(lastNs - firstNs) / 1e6
            #expect(fastSpanMs < 15.0, "zero-floor draw should not sleep (in-batch span \(fastSpanMs) ms)")
        }

        // Case B: strokeFloorMicros > 0 sleeps 24..36 ms right after stroke 0's leftMouseDown (before first drag),
        // without adding extra events or paying the cold-window settle again on stroke 1.
        let realLog = TimedLog()
        let realPoster = EventPoster(sink: { e, _ in realLog.record(e) }, label: "test.w44.draw.settle")
        realPoster.strokeFloorMicros = 9_000
        realPoster.modifierHeldByPerson = { false }
        try await realPoster.run {
            try $0.draw([s1, s2], pacingMicros: 9_000, modifiers: [], target: .process(0))
        }
        let events = realLog.all
        #expect(events.map(\.type) == fastLog.all.map(\.type))
        let downIndices = events.indices.filter { events[$0].type == .leftMouseDown }
        #expect(downIndices.count == 2)
        if downIndices.count == 2 {
            let gap0Ms = Double(events[downIndices[0] + 1].ns - events[downIndices[0]].ns) / 1e6
            let gap1Ms = Double(events[downIndices[1] + 1].ns - events[downIndices[1]].ns) / 1e6
            // Stroke 0: min(36, max(24, 9*3)) = 27 ms settle + 9 ms pace = ~36 ms.
            #expect(gap0Ms >= 30.0, "expected >= 30 ms cold-window settle + pace on stroke 0, got \(gap0Ms) ms")
            // Stroke 1: normal single pace (~9 ms), well below stroke 0's cold-window settle.
            #expect(gap1Ms < gap0Ms - 15.0, "stroke 1 should not pay cold-window settle (s0=\(gap0Ms) ms, s1=\(gap1Ms) ms)")
        }
    }

    // MARK: - 3A. Same-PID Floating Popup Filtering & Compositing

    @Test func filterFloatingPopupsSelectsCompactSamePIDPopupsBackToFront() {
        let targetFrame = CGRect(x: 100, y: 100, width: 1200, height: 800)
        // Input in WindowServer front-to-back order:
        let candidates: [Capture.FloatingPopupCandidate] = [
            // Frontmost: submenu popup (layer 101 QMenu) overlapping target
            .init(id: 30, pid: 500, layer: 101, alpha: 1.0, bounds: CGRect(x: 900, y: 600, width: 180, height: 120)),
            // Different PID popup (must be ignored)
            .init(id: 31, pid: 999, layer: 101, alpha: 1.0, bounds: CGRect(x: 500, y: 500, width: 200, height: 200)),
            // Oversized second document window of same PID (> 900 px wide, must be ignored)
            .init(id: 32, pid: 500, layer: 0, alpha: 1.0, bounds: CGRect(x: 120, y: 120, width: 1000, height: 700)),
            // Invisible alpha helper (must be ignored)
            .init(id: 33, pid: 500, layer: 3, alpha: 0.0, bounds: CGRect(x: 300, y: 300, width: 100, height: 100)),
            // Tiny 8×8 helper (must be ignored)
            .init(id: 34, pid: 500, layer: 3, alpha: 1.0, bounds: CGRect(x: 300, y: 300, width: 8, height: 8)),
            // Far away (> 40 pt outside targetFrame, must be ignored)
            .init(id: 35, pid: 500, layer: 101, alpha: 1.0, bounds: CGRect(x: 1400, y: 200, width: 200, height: 150)),
            // Near edge (within 40 pt of targetFrame, kept when captureRect is nil)
            .init(id: 36, pid: 500, layer: 3, alpha: 1.0, bounds: CGRect(x: 1320, y: 300, width: 150, height: 100)),
            // Back popup: Krita Animation Settings QMenu overlapping target
            .init(id: 20, pid: 500, layer: 101, alpha: 1.0, bounds: CGRect(x: 820, y: 560, width: 260, height: 220)),
            // Target window itself (must be ignored)
            .init(id: 10, pid: 500, layer: 0, alpha: 1.0, bounds: CGRect(x: 100, y: 100, width: 400, height: 300)),
        ]

        let allNear = Capture.filterFloatingPopups(
            candidates, ownerPid: 500, targetWindowId: 10, targetWindowFrame: targetFrame, captureRect: nil
        )
        // Returned back-to-front: 20 (back) -> 36 (middle) -> 30 (front).
        #expect(allNear.map(\.id) == [20, 36, 30])

        // When restricted to `captureRect == targetFrame`, non-overlapping popup 36 is skipped.
        let overlapping = Capture.filterFloatingPopups(
            candidates, ownerPid: 500, targetWindowId: 10, targetWindowFrame: targetFrame, captureRect: targetFrame
        )
        #expect(overlapping.map(\.id) == [20, 30])
    }

    @Test func compositeOverlaysDrawsPopupsBackToFrontAtRetinaScreenOffset() {
        // Base window: 400×300 pt at screen origin (100, 50), captured at 2× Retina (800×600 px).
        let baseCG = makeW44Image(width: 800, height: 600, background: (40, 40, 40))

        // Back popup (blue) at top-left quadrant: (140, 70, 120, 80) pt -> px x=80..320, y=40..200 (top-down).
        let backCG = makeW44Image(width: 240, height: 160, background: (20, 80, 230))
        // Front popup (red) overlapping back popup: (200, 100, 100, 80) pt -> px x=200..400, y=100..260 (top-down).
        let frontCG = makeW44Image(width: 200, height: 160, background: (225, 35, 45))

        let composited = Capture.compositeOverlays(
            base: baseCG,
            baseOrigin: ScreenPoint(x: 100, y: 50),
            captureSize: CGSize(width: 400, height: 300),
            overlays: [
                (image: backCG, frame: CGRect(x: 140, y: 70, width: 120, height: 80)),
                (image: frontCG, frame: CGRect(x: 200, y: 100, width: 100, height: 80)),
            ]
        )
        let img = Capture.pixels(from: composited, origin: ScreenPoint(x: 100, y: 50), scale: 2.0)
        #expect(img.width == 800 && img.height == 600)

        func rgbAt(_ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
            let i = (y * img.width + x) * 4
            return (img.pixels[i], img.pixels[i + 1], img.pixels[i + 2])
        }

        // Untouched base region (top-left corner and bottom area): dark gray (40, 40, 40).
        #expect(rgbAt(10, 10) == (40, 40, 40))
        #expect(rgbAt(150, 500) == (40, 40, 40), "popup near top must not be Y-flipped to bottom")
        // Back-popup-only pixel (150, 80) pt -> px (100, 60): blue.
        let backPx = rgbAt(100, 60)
        #expect(backPx.2 > 200 && backPx.0 < 40, "expected blue back popup, got \(backPx)")
        // Overlap pixel (220, 120) pt -> px (240, 140): red (front popup wins over back popup).
        let overlapPx = rgbAt(240, 140)
        #expect(overlapPx.0 > 200 && overlapPx.2 < 60, "expected red front popup on top, got \(overlapPx)")
    }

    // MARK: - 3B. Small-Canvas `256×256` (and `0.6%` Area) Detection Inside `1728×1020` Gray Viewport

    @Test func detectCanvasFrameBinds256x256PaperInside1728x1020GrayViewport() async {
        let w = 1728, h = 1020
        let winFrame = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        // Centered 256×256 white animation canvas (~3.7% of window area): x 736..992, y 382..638.
        let (frame, initialOK, drawnOK, pannedOK): (CanvasFrame, Bool, Bool, Bool) = await runOffPool {
            let cg = makeW44Image(width: w, height: h, background: (88, 88, 88), rects: [
                (736, 382, 992, 638, 252, 252, 252),
            ])
            let frame = VisionPerception.detectCanvasFrame(cgImage: cg, windowId: 4401, windowFrame: winFrame)
            let initOK = VisionPerception.verifyCanvasBorder(cgImage: cg, frame: frame)
            // Painting an animation ball inside the 256×256 sheet keeps the border valid.
            let drawnCG = makeW44Image(width: w, height: h, background: (88, 88, 88), rects: [
                (736, 382, 992, 638, 252, 252, 252),
                (820, 460, 900, 540, 220, 40, 40),
            ])
            let dOK = VisionPerception.verifyCanvasBorder(cgImage: drawnCG, frame: frame)
            // Panning the 256×256 sheet by 40 px invalidates the live border guard.
            let pannedCG = makeW44Image(width: w, height: h, background: (88, 88, 88), rects: [
                (776, 422, 1032, 678, 252, 252, 252),
            ])
            let pOK = VisionPerception.verifyCanvasBorder(cgImage: pannedCG, frame: frame)
            return (frame, initOK, dOK, pOK)
        }
        #expect(frame.kind == .sheet)
        #expect(frame.borderVisible == true)
        #expect(abs(frame.normalizedRect.x - (736.0 / Double(w))) < 0.015, "x=\(frame.normalizedRect.x)")
        #expect(abs(frame.normalizedRect.y - (382.0 / Double(h))) < 0.015, "y=\(frame.normalizedRect.y)")
        #expect(abs(frame.normalizedRect.width - (256.0 / Double(w))) < 0.015, "w=\(frame.normalizedRect.width)")
        #expect(abs(frame.normalizedRect.height - (256.0 / Double(h))) < 0.015, "h=\(frame.normalizedRect.height)")
        #expect(frame.borderHash.count == 1024 && frame.borderHash.contains { $0 > 0 })
        #expect(initialOK == true)
        #expect(drawnOK == true)
        #expect(pannedOK == false)
    }

    @Test func detectCanvasFrameBindsSmallCanvasDownTo0Point6PercentAndHandlesKritaChrome() async {
        let w = 1728, h = 1020
        let winFrame = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))

        // 1. 104×104 crisp sheet (~0.61% of window area) in uniform gray pasteboard.
        let smallFrame = await detectFrameOffPool(
            width: w, height: h, background: (72, 72, 74),
            rects: [(812, 458, 916, 562, 250, 250, 250)],
            windowId: 4402, windowFrame: winFrame
        )
        #expect(smallFrame.kind == .sheet && smallFrame.borderVisible == true)
        #expect(abs(smallFrame.normalizedRect.width - (104.0 / Double(w))) < 0.015, "w=\(smallFrame.normalizedRect.width)")
        #expect(abs(smallFrame.normalizedRect.height - (104.0 / Double(h))) < 0.015, "h=\(smallFrame.normalizedRect.height)")

        // 2. Krita-style workspace: cluttered dark toolbars/docks/timeline around gray pasteboard + 128×128 pt
        //    (256×256 Retina px at 100% zoom, 0.93% window area) canvas centered inside.
        var kritaRects: [(x0: Int, y0: Int, x1: Int, y1: Int, r: UInt8, g: UInt8, b: UInt8)] = [
            (0, 0, w, 88, 44, 46, 50),
            (0, 88, 68, h, 44, 46, 50),
            (1420, 88, w, h, 44, 46, 50),
            (68, 760, 1420, h, 44, 46, 50),
        ]
        for bx in stride(from: 20, to: 1680, by: 48) {
            kritaRects.append((bx, 44, bx + 24, 72, 150, 155, 165))
        }
        for tx in stride(from: 100, to: 1380, by: 36) {
            kritaRects.append((tx, 780, tx + 18, 810, 120, 135, 155))
        }
        // 128×128 pt white animation canvas in the central gray pasteboard: x 680..808, y 360..488.
        kritaRects.append((680, 360, 808, 488, 255, 255, 255))
        let kritaFrame = await detectFrameOffPool(
            width: w, height: h, background: (80, 80, 82),
            rects: kritaRects,
            windowId: 4403, windowFrame: winFrame
        )
        #expect(kritaFrame.kind == .sheet && kritaFrame.borderVisible == true)
        #expect(abs(kritaFrame.normalizedRect.x - (680.0 / Double(w))) < 0.015, "x=\(kritaFrame.normalizedRect.x)")
        #expect(abs(kritaFrame.normalizedRect.y - (360.0 / Double(h))) < 0.015, "y=\(kritaFrame.normalizedRect.y)")
        #expect(abs(kritaFrame.normalizedRect.width - (128.0 / Double(w))) < 0.015, "w=\(kritaFrame.normalizedRect.width)")
        #expect(abs(kritaFrame.normalizedRect.height - (128.0 / Double(h))) < 0.015, "h=\(kritaFrame.normalizedRect.height)")

        // 3. Negative guard: tiny < 0.5% speck (20×20 = 0.17% area) must NOT bind as a sheet.
        let negW = 600, negH = 400
        let negFrame = ScreenRect(x: 0, y: 0, width: Double(negW), height: Double(negH))
        let speckFrame = await detectFrameOffPool(
            width: negW, height: negH, background: (80, 80, 80),
            rects: [(290, 190, 310, 210, 255, 255, 255)],
            windowId: 4404, windowFrame: negFrame
        )
        #expect(speckFrame.kind == .viewport && speckFrame.borderVisible == false)

        // 4. Negative guard: small dark shape drawn on a pure-white borderless canvas must NOT bind as a sheet.
        let drawnFrame = await detectFrameOffPool(
            width: negW, height: negH, background: (255, 255, 255),
            rects: [(270, 170, 330, 230, 25, 25, 25)],
            windowId: 4405, windowFrame: negFrame
        )
        #expect(drawnFrame.kind == .viewport && drawnFrame.borderVisible == false)
    }

    // MARK: - 3C. Viewport-Fallback Border Stability

    @Test func viewportFallbackBorderSurvivesToolbarSpinboxEditsAndFailsOnlyOnWindowResize() async {
        let w = 1200, h = 800
        let winFrame = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))

        // Detected viewport fallback has `kind == .viewport`, `borderVisible == false`, empty `borderHash`.
        let detected = await detectFrameOffPool(
            width: w, height: h, background: (245, 245, 245),
            windowId: 4410, windowFrame: winFrame
        )
        #expect(detected.kind == .viewport && detected.borderVisible == false && detected.borderHash.isEmpty)

        // Also test a viewport fallback carrying a non-empty corner hash (e.g. from toolbar/timeline edges)
        // AND an explicit/sheet frame whose borderHash is all-zeros.
        let vpWithNonEmptyHash = CanvasFrame(
            kind: .viewport, windowId: 4410, windowFrame: winFrame,
            normalizedRect: ScreenRect(x: 0.05, y: 0.10, width: 0.80, height: 0.70),
            borderHash: [UInt8](repeating: 180, count: 1024),
            borderVisible: false
        )
        let zeroHashFrame = CanvasFrame(
            kind: .sheet, windowId: 4410, windowFrame: winFrame,
            normalizedRect: ScreenRect(x: 0.10, y: 0.10, width: 0.80, height: 0.70),
            borderHash: [UInt8](repeating: 0, count: 1024),
            borderVisible: true
        )

        // Mutate toolbar/timeline spinbox pixels across all 4 corners dramatically.
        let results: [(same: Bool, jitter: Bool, resizedW: Bool, resizedH: Bool)] = await runOffPool {
            let editedCG = makeW44Image(width: w, height: h, background: (245, 245, 245), rects: [
                (0, 0, w, 120, 30, 160, 240),
                (0, 600, w, h, 220, 60, 30),
            ])
            let jittered = ScreenRect(x: 0, y: 0, width: Double(w) + 1.5, height: Double(h) - 1.5)
            let resizedW = ScreenRect(x: 0, y: 0, width: Double(w) + 3.0, height: Double(h))
            let resizedH = ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h) + 3.0)
            return [detected, vpWithNonEmptyHash, zeroHashFrame].map { frame in
                (
                    same: VisionPerception.verifyCanvasBorder(cgImage: editedCG, frame: frame, liveWindowFrame: winFrame),
                    jitter: VisionPerception.verifyCanvasBorder(cgImage: editedCG, frame: frame, liveWindowFrame: jittered),
                    resizedW: VisionPerception.verifyCanvasBorder(cgImage: editedCG, frame: frame, liveWindowFrame: resizedW),
                    resizedH: VisionPerception.verifyCanvasBorder(cgImage: editedCG, frame: frame, liveWindowFrame: resizedH)
                )
            }
        }

        for r in results {
            #expect(r.same == true)
            #expect(r.jitter == true)
            #expect(r.resizedW == false)
            #expect(r.resizedH == false)
        }
    }

    // MARK: - 4. Single-Line AppKit Return Body Extraction (Atomic AX Insert + Return)

    @Test func singleLineReturnBodyExtractsOnlySingleLinePayloadsEndingInOneReturn() {
        #expect(MacDesktop.singleLineReturnBody("http://127.0.0.1:8080/form/cross-transfer\n") == "http://127.0.0.1:8080/form/cross-transfer")
        #expect(MacDesktop.singleLineReturnBody("http://127.0.0.1:8080/form/cross-transfer\r\n") == "http://127.0.0.1:8080/form/cross-transfer")
        #expect(MacDesktop.singleLineReturnBody("hello world\r") == "hello world")

        // Empty or Return-only inputs must not split into an empty insert.
        #expect(MacDesktop.singleLineReturnBody("") == nil)
        #expect(MacDesktop.singleLineReturnBody("\n") == nil)
        #expect(MacDesktop.singleLineReturnBody("\r") == nil)
        #expect(MacDesktop.singleLineReturnBody("\r\n") == nil)

        // Multi-line, double-return, tab-containing, or non-return inputs stay nil.
        #expect(MacDesktop.singleLineReturnBody("a\nb\n") == nil)
        #expect(MacDesktop.singleLineReturnBody("a\rb\n") == nil)
        #expect(MacDesktop.singleLineReturnBody("a\n\n") == nil)
        #expect(MacDesktop.singleLineReturnBody("a\r\n\r\n") == nil)
        #expect(MacDesktop.singleLineReturnBody("a\tb\n") == nil)
        #expect(MacDesktop.singleLineReturnBody("\t\n") == nil)
        #expect(MacDesktop.singleLineReturnBody("plain") == nil)
    }
}
