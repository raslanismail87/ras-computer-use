import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

@Suite struct MacCleanupRegressionTests {
    @Test func canvasTopologyHandlesPortraitCanvasGapsDeterministically() async {
        // Portrait canvas (height > width) with a broken dark outline ring leaving multiple gaps.
        let w = 240, h = 420
        let cg = makeTestCanvasCGImage(
            width: w,
            height: h,
            background: (255, 255, 255),
            rects: [
                // Top and bottom bars of a rectangle with intentional gaps near the middle-left and middle-right
                (x0: 40, y0: 40, x1: 200, y1: 48, r: 15, g: 15, b: 15),
                (x0: 40, y0: 360, x1: 200, y1: 368, r: 15, g: 15, b: 15),
                (x0: 40, y0: 40, x1: 48, y1: 185, r: 15, g: 15, b: 15),
                (x0: 40, y0: 215, x1: 48, y1: 368, r: 15, g: 15, b: 15),
                (x0: 192, y0: 40, x1: 200, y1: 185, r: 15, g: 15, b: 15),
                (x0: 192, y0: 215, x1: 200, y1: 368, r: 15, g: 15, b: 15),
            ]
        )

        let frame = VisionPerception.detectCanvasFrame(
            cgImage: cg,
            windowId: 1,
            windowFrame: ScreenRect(x: 0, y: 0, width: Double(w), height: Double(h))
        )
        let topo1 = await runOffPool {
            VisionPerception.analyzeCanvasTopology(cgImage: cg, frame: frame, alreadyCropped: true)
        }
        let topo2 = await runOffPool {
            VisionPerception.analyzeCanvasTopology(cgImage: cg, frame: frame, alreadyCropped: true)
        }

        // Strict weak ordering guarantees identical deterministic ordering across repeated runs,
        // and all gap midpoints stay finite and normalized within [0, 1] on portrait canvases.
        #expect(topo1.gaps.count == topo2.gaps.count)
        for (a, b) in zip(topo1.gaps, topo2.gaps) {
            #expect(abs(a.point.x - b.point.x) < 1e-9 && abs(a.point.y - b.point.y) < 1e-9)
            #expect(a.point.x >= 0 && a.point.x <= 1 && a.point.y >= 0 && a.point.y <= 1)
            #expect(a.widthPx > 0 && a.widthPx.isFinite)
            #expect(!a.repair.isEmpty)
        }
    }

    @Test func referenceDecomposerSkipsTransparentBackgroundAndDetectsLightStrokesOnDarkCanvas() async throws {
        // 1. Color layers must ignore transparent border pixels (alpha == 0) instead of emitting a black phantom layer.
        let w = 160, h = 160
        var rgba = makeTestRGBA(width: w, height: h, r: 0, g: 0, b: 0, a: 0)
        fillTestRect(&rgba, width: w, height: h, x0: 40, y0: 40, x1: 120, y1: 120, r: 220, g: 50, b: 50, a: 255)
        let transparentCG = makeTestCGImage(width: w, height: h, rgba: rgba, alphaInfo: .premultipliedLast)

        let (colorRef, _) = try await runOffPoolThrowing {
            try ReferenceDecomposer.decompose(cgImage: transparentCG, mode: .lineart, maxColors: 4, minArea: 0.01)
        }
        #expect(!colorRef.layers.isEmpty)
        for layer in colorRef.layers {
            #expect(layer.hex.lowercased() != "#000000", "transparent alpha==0 border must not produce a black layer")
        }

        // 2. Contours mode on a dark background with bright light strokes must flip detectsDarkOnLight = false.
        let darkCG = makeTestCanvasCGImage(
            width: 240,
            height: 240,
            background: (18, 18, 22),
            rects: [
                (x0: 40, y0: 40, x1: 200, y1: 52, r: 245, g: 245, b: 245),
                (x0: 40, y0: 188, x1: 200, y1: 200, r: 245, g: 245, b: 245),
                (x0: 40, y0: 40, x1: 52, y1: 200, r: 245, g: 245, b: 245),
                (x0: 188, y0: 40, x1: 200, y1: 200, r: 245, g: 245, b: 245),
            ]
        )
        let (contourRef, _) = try await runOffPoolThrowing {
            try ReferenceDecomposer.decompose(cgImage: darkCG, mode: .contours, maxStrokes: 60)
        }
        #expect(!contourRef.inkStrokes.isEmpty, "bright contours on dark background must be detected")
    }

    @Test func menuIndexerMergePartialEvictsDirtyTopMenuEvenWhenEmptied() {
        let appEl = AXUIElementCreateApplication(999_992)
        let fileCmd = MenuCommand(path: ["File", "New"], enabled: true, shortcut: "cmd+n")
        let editCmd = MenuCommand(path: ["Edit", "Copy"], enabled: true, shortcut: "cmd+c")
        let existing = MenuIndexer.Index(
            commands: [fileCmd, editCmd],
            items: [
                MenuIndexer.key(fileCmd.path): appEl,
                MenuIndexer.key(editCmd.path): appEl,
            ],
            builtAt: Date(),
            complete: true
        )
        let emptyPartial = MenuIndexer.Index(commands: [], items: [:], builtAt: Date(), complete: true)

        let merged = MenuIndexer.mergePartial(emptyPartial, replacingTops: [MenuIndexer.normalize("File")], into: existing)
        #expect(merged.commands.map(\.path) == [["Edit", "Copy"]])
        #expect(merged.items[MenuIndexer.key(fileCmd.path)] == nil)
        #expect(merged.items[MenuIndexer.key(editCmd.path)] != nil)
    }

    @Test func userPresenceIdleWaitExitsPromptlyOnTaskCancellation() async {
        let start = DispatchTime.now()
        let task = Task {
            await UserPresence.idleWait(minIdle: 10.0, timeout: 10.0, enabled: true, sinceInput: { 0.0 })
        }
        try? await Task.sleep(nanoseconds: 40_000_000)
        task.cancel()
        let result = await task.value
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6

        #expect(result.idle == false)
        #expect(result.waited == true)
        #expect(elapsedMs < 1_000, "cancelled idleWait must exit promptly instead of spinning to 10 s (took \(Int(elapsedMs)) ms)")
    }
}
