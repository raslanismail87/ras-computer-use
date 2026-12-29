import CoreGraphics
import Foundation
import RCUCore
import Testing

@testable import RCUMac

@Suite struct PixelEvidenceTests {
    private func image(_ locations: [ScreenPoint], scale: Int = 1) throws -> Picture {
        let c = try #require(
            CGContext(
                data: nil, width: 220 * scale, height: 210 * scale, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        c.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        c.setFillColor(gray: 1, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: 220, height: 210))
        for p in locations {
            c.setFillColor(red: 0.1, green: 0.3, blue: 0.9, alpha: 1)
            c.fillEllipse(in: CGRect(x: p.x - 10, y: 210 - p.y - 10, width: 20, height: 20))
            c.setFillColor(gray: 0.1, alpha: 1)
            c.fill(CGRect(x: p.x - 2, y: 210 - p.y - 7, width: 5, height: 8))
        }
        return try Picture(image: #require(c.makeImage()), bounds: .init(x: -220, y: 10, width: 220, height: 210))
    }

    @Test(arguments: [1, 2])
    func uniqueVisualFeatureFollowsTranslationButRefusesTwins(scale: Int) throws {
        let start = ScreenPoint(x: 54, y: 37)
        let end = ScreenPoint(x: 112, y: 94)
        let point = ScreenPoint(x: -166, y: 47)
        let original = try image([start], scale: scale)
        let lock = try VisualLock(original, at: point)
        let result = try lock.locate(in: image([end], scale: scale))
        #expect(result.distance(to: .init(x: -108, y: 104)) < 1)
        #expect(throws: DesktopError.self) { try lock.locate(in: image([start, end], scale: scale)) }
        #expect(throws: DesktopError.self) { try lock.locate(in: image([], scale: scale)) }
        #expect(throws: DesktopError.self) { try VisualLock(image([], scale: scale), at: point) }
    }

    @Test func localChangeRequiresSameAreaInFinalFrame() throws {
        let old = try image([])
        let spot = try image([.init(x: 42, y: 48)])
        let elsewhere = try image([.init(x: 140, y: 140)])
        let bounds = CGRect(x: -220, y: 10, width: 220, height: 210)
        let surface = Surface(
            pid: 8, owner: 8, id: 77, logical: 77, bounds: bounds, content: bounds, dialog: false, floating: false)
        let scene = Scene(surface: surface, root: nil, windows: [:], stack: [])
        let prior = ViewState(
            scene: scene, picture: old, view: old.view, catalog: Catalog(), titles: [], commands: [],
            focus: nil, windowChoices: [], detail: nil)
        let wait = ObservationWait(.regionChange, timeoutMs: 200, region: .init(x: 10, y: 10, width: 80, height: 80))
        var transition = try #require(Transition(wait, previous: prior, now: 0))
        #expect(transition.probe(scene, focus: nil, picture: elsewhere, now: 0.01) == .poll(60))
        #expect(transition.probe(scene, focus: nil, picture: spot, now: 0.12) == .capture)
        #expect(transition.report(scene, focus: nil, picture: spot).contains("region_change observed"))
        #expect(transition.report(scene, focus: nil, picture: elsewhere).contains("not observed"))
        var expired = try #require(Transition(wait, previous: prior, now: 0))
        #expect(expired.probe(scene, focus: nil, picture: spot, now: 0.25) == .capture)
        #expect(expired.report(scene, focus: nil, picture: spot).contains("not observed"))
    }

    @Test func measuresOnlyDistinctShifts() throws {
        let a = try image([.init(x: 110, y: 120)])
        let b = try image([.init(x: 110, y: 97)])
        let blank = try image([])
        let raster = try Raster(a, in: a.view.bounds)
        #expect(try Raster(b, in: b.view.bounds).displacement(from: raster, horizontal: false) == 23)
        #expect(try Raster(blank, in: blank.view.bounds).displacement(from: raster, horizontal: false) == nil)
    }

    @Test(arguments: [1, 2])
    func visibleTargetSizeInPoints(scale: Int) throws {
        let marker = try image([.init(x: 91, y: 120)], scale: scale)
        let size = try #require(marker.targetWidth(at: .init(x: -129, y: 130)))
        #expect(size >= 6 && size <= 22)
        #expect(marker.targetWidth(at: .init(x: -160, y: 50)) == nil)
    }

    @Test func visualCorrectionUsesNewPictureAndOneRelease() async throws {
        let start = ScreenPoint(x: -189, y: 138)
        let oldGoal = ScreenPoint(x: -96, y: 75)
        let scene = try image([.init(x: 124, y: 65)], scale: 2)
        let later = try image([.init(x: 155, y: 99)], scale: 2)
        let feature = try VisualLock(scene, at: oldGoal)
        let log = SyntheticContacts()
        let hand = try Hand(signal: OperationSignal(), authorize: {}, readCursor: { start }, sink: log.add)
        let reply = try await hand.contact(
            .drag([.point(start), .point(oldGoal)], .left, [], 200, tracking: .visual),
            at: [start, oldGoal], landing: {}, duringDrag: {},
            guide: { _, _ in
                try #require(log.events.contains { $0.0 == .leftMouseDragged })
                return try feature.locate(in: later)
            },
            checkPath: { points in
                #expect(points.allSatisfy { scene.view.bounds.contains($0) })
            })
        #expect(reply.contains("corrections 1"))
        #expect(log.events.filter { $0.0 == .leftMouseDown }.count == 1)
        #expect(log.events.filter { $0.0 == .leftMouseUp }.count == 1)
        #expect(log.events.last?.1 == CGPoint(x: -65, y: 109))
    }
}

private final class SyntheticContacts: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = [(CGEventType, CGPoint)]()
    var events: [(CGEventType, CGPoint)] { lock.withLock { buffer } }
    func add(_ e: CGEvent) { lock.withLock { buffer.append((e.type, e.location)) } }
}
