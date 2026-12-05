import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import RCUCore
@testable import RCUMac

private func makeSolidCGImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> CGImage {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for i in stride(from: 0, to: pixels.count, by: 4) {
        pixels[i] = r
        pixels[i + 1] = g
        pixels[i + 2] = b
        pixels[i + 3] = 255
    }
    let data = Data(pixels) as CFData
    let provider = CGDataProvider(data: data)!
    return CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
    )!
}

@Suite struct RCU3MacSpeedTests {
    // MARK: - AXEventCenter dirty-element tracking

    @Test func dirtyElementsTrackDeduplicateAndClearPerPid() {
        let center = AXEventCenter.shared
        // Use a high synthetic PID that never matches a real running process.
        let pid: pid_t = 999_991
        center.clearDirtyElements(pid: pid)
        let el = AXUIElementCreateApplication(pid)

        center.note(kAXValueChangedNotification, pid: pid, element: el)
        center.note(kAXTitleChangedNotification, pid: pid, element: el)
        switch center.takeDirtyElements(pid: pid) {
        case .elements(let list):
            #expect(list.count == 1 && CFEqual(list[0], el))
        default:
            Issue.record("expected deduplicated single dirty element")
        }

        // Second take after drain returns .none.
        if case .none = center.takeDirtyElements(pid: pid) {} else {
            Issue.record("expected .none after drain")
        }

        // Nil element conservatively promotes to .all (forcing full walk fallback).
        center.note(kAXValueChangedNotification, pid: pid, element: nil)
        if case .all = center.takeDirtyElements(pid: pid) {} else {
            Issue.record("expected .all when element is nil")
        }

        // Structural notifications increment structuralCount; layoutChanged does NOT nuke fastRefresh.
        let s0 = center.structuralCount(pid: pid)
        center.note(kAXLayoutChangedNotification, pid: pid, element: el)
        #expect(center.structuralCount(pid: pid) == s0, "layoutChanged must not invalidate structuralCount")
        center.note(kAXWindowCreatedNotification, pid: pid, element: el)
        #expect(center.structuralCount(pid: pid) == s0 + 1)
        center.clearDirtyElements(pid: pid)
    }

    // MARK: - Cycle 2 ProMotion stroke pacing

    @Test func strokePacingFollowsDisplayRefreshWithoutOverPadding() {
        let expected = max(8_500, Int(Double(EventPoster.refreshPacingMicros) * 1.05))
        #expect(EventPoster.strokePacingMicros == expected)
        #expect(EventPoster.strokePacingMicros >= 8_500)
    }

    // MARK: - Cycle 2 Native Canvas Geometry (`VisionPerception.analyzeCanvas`)

    @Test func interiorSeedLandsInsideConcaveLShapeEvenWhenBBoxCenterIsOutside() {
        // Concave L-shape occupying left strip [0.1..0.3, 0.1..0.9] and bottom strip [0.1..0.9, 0.7..0.9].
        // Bounding box center is (0.5, 0.5), which sits strictly OUTSIDE the L-shape.
        let lShape: [ScreenPoint] = [
            ScreenPoint(x: 0.1, y: 0.1),
            ScreenPoint(x: 0.3, y: 0.1),
            ScreenPoint(x: 0.3, y: 0.7),
            ScreenPoint(x: 0.9, y: 0.7),
            ScreenPoint(x: 0.9, y: 0.9),
            ScreenPoint(x: 0.1, y: 0.9),
        ]
        let bounds = ScreenRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        #expect(!VisionPerception.pointInPolygon(bounds.center, lShape), "bbox center must lie outside concave L")
        let seed = VisionPerception.interiorSeed(of: lShape, bounds: bounds)
        #expect(VisionPerception.pointInPolygon(seed, lShape), "interiorSeed \(seed) must lie strictly inside concave L")
    }

    @Test func findOpenSpacesLocatesBlankHalfOfCanvas() {
        let size = 64
        var ink = [Bool](repeating: false, count: size * size)
        // Fill left half with ink; right half [32..<64] is completely blank.
        for y in 0..<size {
            for x in 0..<(size / 2) { ink[y * size + x] = true }
        }
        let spaces = VisionPerception.findOpenSpaces(isInk: ink, width: size, height: size, maxCount: 3)
        #expect(!spaces.isEmpty)
        if let first = spaces.first {
            #expect(first.minX >= 0.49 && first.width >= 0.49 && first.height >= 0.95, "\(first)")
        }
    }

    @Test func analyzeCanvasExtractsBackgroundInkOpenSpacesAndRegionsFromSyntheticCanvas() throws {
        // 512×512 white canvas with a solid blue square (top-left) and solid red concave L-shape (bottom-left);
        // right half stays open white space.
        let w = 512, h = 512
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        func fillRect(x0: Int, y0: Int, x1: Int, y1: Int, r: UInt8, g: UInt8, b: UInt8) {
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let i = (y * w + x) * 4
                    pixels[i] = r; pixels[i + 1] = g; pixels[i + 2] = b; pixels[i + 3] = 255
                }
            }
        }
        // Blue square: x 40..170, y 40..170
        fillRect(x0: 40, y0: 40, x1: 170, y1: 170, r: 0x20, g: 0x60, b: 0xE0)
        // Red concave L-shape: vertical bar x 40..100, y 220..460 + horizontal bar x 40..240, y 400..460
        fillRect(x0: 40, y0: 220, x1: 100, y1: 460, r: 0xD0, g: 0x28, b: 0x28)
        fillRect(x0: 40, y0: 400, x1: 240, y1: 460, r: 0xD0, g: 0x28, b: 0x28)

        let data = Data(pixels) as CFData
        let cg = CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: CGDataProvider(data: data)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )!
        let frame = ScreenRect(x: 0, y: 0, width: 512, height: 512)
        let scene = try VisionPerception.analyzeCanvas(
            cgImage: cg, captureFrame: frame, windowId: 7, windowFrame: frame,
            normalizedRect: ScreenRect(x: 0, y: 0, width: 1, height: 1)
        )
        #expect(scene.backgroundRGB == "#ffffff", "got \(scene.backgroundRGB)")
        #expect(scene.inkBounds != nil)
        #expect(!scene.openSpaces.isEmpty)
        #expect(scene.regions.count >= 2, "expected >= 2 drawn regions, got \(scene.regions.count)")
        for region in scene.regions {
            #expect(region.vertices.count <= 12)
            #expect(region.areaFraction > 0)
            #expect(region.avgRGB.hasPrefix("#") && region.avgRGB.count == 7)
            #expect(region.bounds.contains(region.interiorSeed))
        }
    }

    // MARK: - AXSnapshotter thresholds & inferred actions

    @Test func smallTreeLimitCoversCalculatorAndInferredActionsSkipStaticContainers() {
        #expect(AXSnapshotter.smallTreeLimit == 48)
        #expect(AXSnapshotter.element(AXRecord<Int>(role: "AXTab"), ref: "e1").actions == ["AXPress"])
        #expect(AXSnapshotter.element(AXRecord<Int>(role: "AXSwitch"), ref: "e2").actions == ["AXPress"])
        #expect(AXSnapshotter.element(AXRecord<Int>(role: "AXMenuBarItem"), ref: "e3").actions == ["AXPress"])
        #expect(AXSnapshotter.element(AXRecord<Int>(role: "AXToolbar"), ref: "e4").actions.isEmpty)
        #expect(AXSnapshotter.element(AXRecord<Int>(role: "AXScrollArea"), ref: "e5").actions.isEmpty)
    }

    // MARK: - MenuCache warm hit & top-level title derivation

    @Test func menuCacheCachedReturnsNilWhenColdAndReusesWarmTitles() {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            var value: Int { lock.withLock { n } }
            func inc() { lock.withLock { n += 1 } }
        }
        let now = Date()
        let builds = Counter()
        let sample = MenuIndexer.Index(
            commands: [
                MenuCommand(path: ["App", "About"], enabled: true, shortcut: nil, checked: false),
                MenuCommand(path: ["File", "New"], enabled: true, shortcut: "cmd+n", checked: false),
                MenuCommand(path: ["File", "Save"], enabled: true, shortcut: "cmd+s", checked: false),
                MenuCommand(path: ["Edit", "Copy"], enabled: true, shortcut: "cmd+c", checked: false),
            ],
            items: [:],
            builtAt: now,
            complete: true
        )
        let cache = MenuCache(
            activity: { _ in AXEventCenter.Activity(events: 1, menuEvents: 0, observed: true) },
            build: { _ in builds.inc(); return sample }
        )

        #expect(cache.cached(pid: 42, now: now) == nil, "cold cache must not trigger a full build")
        #expect(builds.value == 0)

        _ = cache.index(pid: 42, refresh: false, now: now)
        #expect(builds.value == 1)
        #expect(cache.cached(pid: 42, now: now)?.commands.count == 4)
        #expect(cache.topLevelTitles(pid: 42) == ["App", "File", "Edit"])
        #expect(builds.value == 1, "topLevelTitles must reuse warm index without rebuilding")
    }

    // MARK: - EffectProbe & BackgroundFocus tuned bounds

    @Test func effectProbeAndBackgroundFocusBoundsAreTunedAndOrdered() {
        #expect(EffectProbe.warmNoEffectMs == 140)
        #expect(EffectProbe.coldNoEffectMs == 350)
        #expect(EffectProbe.warmNoEffectMs < EffectProbe.coldNoEffectMs)
        #expect(BackgroundFocus.repaintQuietMs == 30)
        #expect(BackgroundFocus.repaintCeilingMs == 250)
        #expect(BackgroundFocus.repaintQuietMs < BackgroundFocus.repaintCeilingMs)
    }

    @Test func backgroundFocusIsHoldingTracksWindowAndClearsOnSettle() async {
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            var active = false
            var focused: CGWindowID = 0
            func activate(_ w: CGWindowID) { lock.withLock { active = true; focused = w } }
            func deactivate() { lock.withLock { active = false } }
            func isActive() -> Bool { lock.withLock { active } }
            func focusedWindow() -> CGWindowID? { lock.withLock { focused == 0 ? nil : focused } }
        }
        let state = State()
        let wiring = BackgroundFocus.Wiring(
            available: { true },
            isFrontmost: { _ in false },
            reportsActive: { _ in state.isActive() },
            focusedWindow: { _ in state.focusedWindow() },
            unlistedWindows: { _ in [] },
            activate: { _, w in state.activate(w) },
            makeKey: { _, w in state.activate(w) },
            deactivate: { _, _ in state.deactivate() },
            restateModifiers: { _ in },
            events: { _ in nil }
        )
        let focus = BackgroundFocus(wiring: wiring)
        #expect(!focus.isHolding(pid: 77, window: 100))
        await focus.engage(pid: 77, window: 100)
        #expect(focus.isHolding(pid: 77, window: 100))
        #expect(!focus.isHolding(pid: 77, window: 200))
        await focus.engage(pid: 77, window: 200)
        #expect(focus.isHolding(pid: 77, window: 200))
        #expect(!focus.isHolding(pid: 77, window: 100))
        focus.settle(pid: 77)
        #expect(!focus.isHolding(pid: 77, window: 200))
    }

    // MARK: - VisionPerception polarity luma estimation & direct CGImage JPEG encoding

    @Test func medianLumaDistinguishesDarkAndLightSurfaces() {
        let dark = makeSolidCGImage(width: 128, height: 96, r: 0x1D, g: 0x1D, b: 0x1D)
        let light = makeSolidCGImage(width: 128, height: 96, r: 0xF5, g: 0xF5, b: 0xF5)
        #expect(VisionPerception.estimateMedianLuma(dark) < 64)
        #expect(VisionPerception.estimateMedianLuma(light) >= 200)
    }

    @Test func directCGImageJPEGEncodesAndDownscalesCleanly() throws {
        let cg = makeSolidCGImage(width: 640, height: 320, r: 0x33, g: 0x66, b: 0x99)
        let data = try Capture.jpeg(from: cg, maxSide: 320, quality: 0.8)
        #expect(data.count > 100)
        #expect(data[0] == 0xFF && data[1] == 0xD8, "JPEG SOI marker")
        let source = CGImageSourceCreateWithData(data as CFData, nil)
        let props = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        let pw = props?[kCGImagePropertyPixelWidth] as? Int
        let ph = props?[kCGImagePropertyPixelHeight] as? Int
        #expect(pw == 320 && ph == 160)
    }
}
