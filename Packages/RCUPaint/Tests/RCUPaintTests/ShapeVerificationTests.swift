import Foundation
import Testing
@testable import RCUPaint

private let blue = SRGB8(31, 58, 147)
private let target = RGBAImage.filledDisc(width: 300, height: 300, radius: 110, color: blue)

private func saved(_ merged: RGBAImage, layers: [KraWriter.LayerSpec]? = nil) throws -> URL {
    let url = temporaryURL("shape.kra")
    try KraWriter.write(to: url, width: merged.width, height: merged.height, layers: layers ?? [.init(name: "Circle", image: merged)], merged: merged)
    return url
}

private func painted(_ base: RGBAImage, _ rect: (x: Range<Int>, y: Range<Int>), _ color: SRGB8, alpha: UInt8 = 255,
                     where keep: (Int, Int) -> Bool = { _, _ in true }) -> RGBAImage {
    var image = base
    for y in rect.y { for x in rect.x where keep(x, y) { image.set(x: x, y: y, color: color, alpha: alpha) } }
    return image
}

private func outside(_ x: Int, _ y: Int) -> Bool { target.alpha(x: x, y: y) == 0 }

@Suite struct ShapeVerificationTests {
    @Test func discMatchesThePixelCentreRule() {
        #expect(target.alpha(x: 150, y: 150) == 255 && target.color(x: 150, y: 150) == blue)
        #expect(target.alpha(x: 0, y: 0) == 0)
        #expect(target.alpha(x: 150, y: 40) == 255 && target.alpha(x: 150, y: 39) == 0)
        let count = stride(from: 3, to: target.pixels.count, by: 4).filter { target.pixels[$0] == 255 }.count
        #expect(abs(Double(count) - Double.pi * 110 * 110) < 200)
    }

    @Test func transparentCircleSavedAsKritaDocumentPasses() throws {
        let url = try saved(target)
        defer { try? FileManager.default.removeItem(at: url) }
        let report = try ShapeVerifier.verifyDocument(at: url, target: target, color: blue)
        #expect(report.issues == [])
        #expect(report.passed)
        let m = try #require(report.metrics)
        #expect(m.iou == 1 && m.colorMatch == 1)
        #expect(m.backgroundOccupancy == 0 && m.strayPixels == 0)
        #expect(m.backgroundPixels > 45_000)
    }

    @Test func slightlyLargerAntialiasedCirclePasses() throws {
        var circle = RGBAImage.filledDisc(width: 300, height: 300, radius: 112, color: blue)
        for y in 0..<300 { for x in 0..<300 where circle.alpha(x: x, y: y) == 0 {
            let d = ((Double(x) + 0.5 - 150) * (Double(x) + 0.5 - 150) + (Double(y) + 0.5 - 150) * (Double(y) + 0.5 - 150)).squareRoot()
            if d < 113 { circle.set(x: x, y: y, color: blue, alpha: 90) }
        } }
        let url = try saved(circle)
        defer { try? FileManager.default.removeItem(at: url) }
        let report = try ShapeVerifier.verifyDocument(at: url, target: target, color: blue)
        #expect(report.passed, "\(report.issues)")
    }

    @Test func opaqueWhiteOutsideFailsDespitePerfectBlueIoU() throws {
        let merged = painted(target, (0..<300, 0..<300), .white, where: outside)
        let url = try saved(merged)
        defer { try? FileManager.default.removeItem(at: url) }
        let report = try ShapeVerifier.verifyDocument(at: url, target: target, color: blue)
        let m = try #require(report.metrics)
        #expect(m.iou == 1)
        #expect(m.colorMatch == 1)
        #expect(m.backgroundOccupancy == 1)
        #expect(!report.passed)
        #expect(report.issues.contains { $0.contains("background is not transparent") })
    }

    @Test func faintBackgroundFailsTransparencyWithoutCountingAsStrayPaint() throws {
        let merged = painted(target, (0..<300, 0..<300), .white, alpha: 60, where: outside)
        let report = ShapeVerifier.check(result: merged, target: target, color: blue)
        #expect(report.metrics?.iou == 1 && report.metrics?.strayPixels == 0)
        #expect(report.issues.count == 1 && report.issues[0].contains("background is not transparent"))
    }

    @Test func strayDifferentlyColouredPaintFails() throws {
        let merged = painted(target, (5..<35, 5..<35), SRGB8(220, 30, 30))
        let url = try saved(merged)
        defer { try? FileManager.default.removeItem(at: url) }
        let report = try ShapeVerifier.verifyDocument(at: url, target: target, color: blue)
        let m = try #require(report.metrics)
        #expect(m.iou == 1)
        #expect(m.strayPixels == 900)
        #expect(m.backgroundOccupancy <= ShapeThresholds().maxBackgroundOccupancy)
        #expect(report.issues.count == 1 && report.issues[0].contains("other colours"))
        #expect(!report.passed)
    }

    @Test func strayPaintInsideTheShapeFails() {
        let merged = painted(target, (130..<170, 130..<170), SRGB8(240, 210, 40))
        let report = ShapeVerifier.check(result: merged, target: target, color: blue)
        #expect((report.metrics?.iou ?? 0) >= 0.95)
        #expect(report.issues.contains { $0.contains("other colours") })
    }

    @Test func wrongShadeAndWrongShapeStillFail() {
        let shade = RGBAImage.filledDisc(width: 300, height: 300, radius: 110, color: SRGB8(50, 70, 150))
        #expect(ShapeVerifier.check(result: shade, target: target, color: blue).issues.contains { $0.contains("#1F3A93") })
        let small = RGBAImage.filledDisc(width: 300, height: 300, radius: 80, color: blue)
        #expect(ShapeVerifier.check(result: small, target: target, color: blue).issues.contains { $0.contains("IoU") })
    }

    @Test func documentProblemsAreIssuesOrErrors() throws {
        let missing = try ShapeVerifier.verifyDocument(at: temporaryURL("missing.kra"), target: target, color: blue)
        #expect(!missing.passed && missing.metrics == nil && missing.issues.first?.contains("does not exist") == true)
        let wrongSize = try saved(RGBAImage.filledDisc(width: 200, height: 300, radius: 90, color: blue))
        defer { try? FileManager.default.removeItem(at: wrongSize) }
        #expect(try ShapeVerifier.verifyDocument(at: wrongSize, target: target, color: blue).issues == ["document is 200×300"])
        let linked = try saved(target, layers: [.init(name: "Circle", image: target), .init(name: "Ref", image: nil, nodeType: "filelayer")])
        defer { try? FileManager.default.removeItem(at: linked) }
        #expect(try ShapeVerifier.verifyDocument(at: linked, target: target, color: blue).issues == ["file or clone layer"])
        let garbage = temporaryURL("garbage.kra")
        try Data("not a zip".utf8).write(to: garbage)
        defer { try? FileManager.default.removeItem(at: garbage) }
        #expect(throws: (any Error).self) { try ShapeVerifier.verifyDocument(at: garbage, target: target, color: blue) }
    }
}
