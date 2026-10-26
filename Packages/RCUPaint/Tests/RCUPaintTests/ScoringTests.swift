import Foundation
import Testing
@testable import RCUPaint

private func metrics(ssim: Double = 0.99, meanDeltaE: Double = 1, iou: Double = 0.999) -> QualityMetrics {
    QualityMetrics(ssimWhite: ssim, ssimGray: ssim, ssim: ssim, meanDeltaE: meanDeltaE, p95DeltaE: meanDeltaE * 3,
                   iou: iou, lineFScore: nil, linePrecision: nil, lineRecall: nil, comparedPixels: 100)
}

private func layers(_ count: Int) -> [LayerReport] {
    (0..<count).map { LayerReport(name: "Part \($0)", nodeType: "paintlayer", visible: true, named: true, nonEmpty: true) }
}

@Suite struct BenchScoreTests {
    @Test func passesExactlyAtThresholds() {
        let report = BenchScore.evaluate(metrics: metrics(ssim: 0.97, meanDeltaE: 3.0, iou: 0.99), layers: layers(8),
                                         integrityIssues: [])
        #expect(report.passed)
        #expect(report.checks.allSatisfy { $0.passed })
        #expect(report.namedNonEmptyPaintLayers == 8)
    }

    @Test func failsJustBeyondEachThreshold() {
        let epsilon = 1e-6
        let cases: [(QualityMetrics, Int, String)] = [
            (metrics(ssim: 0.97 - epsilon), 8, "ssim"),
            (metrics(meanDeltaE: 3.0 + epsilon), 8, "meanDeltaE"),
            (metrics(iou: 0.99 - epsilon), 8, "iou"),
            (metrics(), 7, "namedNonEmptyPaintLayers"),
        ]
        for (m, count, failing) in cases {
            let report = BenchScore.evaluate(metrics: m, layers: layers(count), integrityIssues: [])
            #expect(!report.passed)
            #expect(report.checks.filter { !$0.passed }.map(\.name) == [failing])
        }
        let issue = IntegrityIssue(kind: .referenceCopy, layer: "x", detail: "")
        #expect(!BenchScore.evaluate(metrics: metrics(), layers: layers(9), integrityIssues: [issue]).passed)
    }

    @Test func layerCountIgnoresDefaultNamesHiddenEmptyAndNonPaintLayers() {
        var reports = layers(8)
        reports.append(LayerReport(name: "Paint Layer 3", nodeType: "paintlayer", visible: true,
                                   named: !BenchScore.isDefaultLayerName("Paint Layer 3"), nonEmpty: true))
        reports[0].visible = false
        reports[1].nonEmpty = false
        reports[2].nodeType = "grouplayer"
        #expect(BenchScore.evaluate(metrics: metrics(), layers: reports, integrityIssues: []).namedNonEmptyPaintLayers == 5)
        #expect(BenchScore.isDefaultLayerName("Ebene 2") && BenchScore.isDefaultLayerName("Background")
                && BenchScore.isDefaultLayerName("") && !BenchScore.isDefaultLayerName("Hair"))
    }

    @Test func reportIsCodable() throws {
        let report = BenchScore.evaluate(metrics: metrics(), layers: layers(8), integrityIssues: [])
        let decoded = try JSONDecoder().decode(ScoreReport.self, from: JSONEncoder().encode(report))
        #expect(decoded == report)
    }
}

@Suite struct IntegrityTests {
    func writeDocument(layers: [KraWriter.LayerSpec], merged: RGBAImage) throws -> URL {
        let url = temporaryURL("doc.kra")
        try KraWriter.write(to: url, width: merged.width, height: merged.height, layers: layers, merged: merged)
        return url
    }

    @Test func cleanPaintedDocumentScoresAndPasses() throws {
        let reference = patternImage(width: 96, height: 64, seed: 9)
        let specs = (0..<8).map { i -> KraWriter.LayerSpec in
            var part = RGBAImage(width: 96, height: 64)
            for y in (i * 8)..<(i * 8 + 8) {
                for x in 0..<96 where reference.alpha(x: x, y: y) > 0 {
                    part.set(x: x, y: y, color: reference.color(x: x, y: y), alpha: reference.alpha(x: x, y: y))
                }
            }
            return KraWriter.LayerSpec(name: "Band \(i)", image: part, compressed: i % 2 == 0)
        }
        let url = try writeDocument(layers: specs.reversed(), merged: reference)
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try KraDocument.open(url)
        #expect(Integrity.check(document: document, reference: reference).isEmpty)
        let report = try BenchScore.score(document: document, reference: reference)
        #expect(report.passed, "\(report.checks)")
        #expect(report.namedNonEmptyPaintLayers == 8)
        #expect(abs(report.metrics.ssim - 1) < 1e-9 && report.metrics.meanDeltaE == 0)
    }

    @Test func rejectsReferenceCopiesFileAndCloneLayersAndOpenedReference() throws {
        let reference = patternImage(width: 80, height: 60, seed: 4)
        var nearCopy = reference
        for i in stride(from: 0, to: nearCopy.pixels.count, by: 4) where nearCopy.pixels[i + 3] > 0 {
            nearCopy.pixels[i] = nearCopy.pixels[i] < 255 ? nearCopy.pixels[i] + 1 : 254
        }
        let url = try writeDocument(layers: [
            .init(name: "Ink", image: patternImage(width: 80, height: 60, seed: 11)),
            .init(name: "Totally my own work", image: nearCopy, visible: false),
            .init(name: "Linked", image: nil, nodeType: "filelayer"),
            .init(name: "Mirror", image: nil, nodeType: "clonelayer"),
        ], merged: reference)
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try KraDocument.open(url)
        let referencePath = "/Users/someone/Downloads/download.png"
        let issues = Integrity.check(document: document, reference: reference, referencePath: referencePath,
                                     recentDocuments: ["/tmp/other.kra", "file:///Users/someone/Downloads/download.png"])
        #expect(Set(issues.map(\.kind)) == [.referenceCopy, .fileLayer, .cloneLayer, .referenceOpened])
        #expect(issues.first { $0.kind == .referenceCopy }?.layer == "Totally my own work")
        let report = try BenchScore.score(document: document, reference: reference)
        #expect(!report.passed)
        #expect(report.integrityIssues.contains { $0.kind == .referenceCopy })
    }
}
