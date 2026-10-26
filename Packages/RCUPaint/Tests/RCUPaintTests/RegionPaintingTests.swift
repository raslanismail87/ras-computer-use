import Foundation
import Testing
@testable import RCUPaint

/// Pixel-exact synthetic artwork: A is a disc with a hole holding B (on a lower layer) and a transparent hole,
/// C sits inside A on A's layer (painted later), D touches A from the side, E is a 1–2 px sliver inside A.
func syntheticLabelImage() -> (image: RGBAImage, colors: [SRGB8]) {
    let colors = [SRGB8(240, 180, 120), SRGB8(120, 200, 250), SRGB8(250, 230, 120), SRGB8(200, 140, 220),
                  SRGB8(160, 230, 160)]
    let w = 200, h = 150
    var image = RGBAImage(width: w, height: h)
    for y in 0..<h {
        for x in 0..<w {
            let dx = Double(x) + 0.5 - 90, dy = Double(y) + 0.5 - 75
            var label = -1
            if dx * dx + dy * dy < 62 * 62 { label = 0 }
            if (Double(x) - 70) * (Double(x) - 70) + (Double(y) - 60) * (Double(y) - 60) < 15 * 15 { label = 1 }
            if x >= 95 && x < 110 && y >= 90 && y < 102 { label = -1 }
            if x >= 100 && x < 125 && y >= 45 && y < 70 { label = 2 }
            if x >= 150 && x < 190 && y >= 40 && y < 110 { label = 3 }
            if y == 115 && x >= 60 && x < 110 || (y == 116 && x >= 60 && x < 100) { label = 4 }
            if label >= 0 { image.set(x: x, y: y, color: colors[label]) }
        }
    }
    return (image, colors)
}

@Suite struct RegionPaintingTests {
    func makeDraft(_ image: RGBAImage, k: Int, minArea: Int = 1) -> Draft {
        var options = PaintPlanOptions()
        options.fixedColorCount = k
        options.minArea = minArea
        let analysis = Analysis(reference: image, options: options)
        return Draft(analysis: analysis, quantization: analysis.quantize(fixedK: k), minArea: minArea)
    }

    func agreement(_ rendered: RGBAImage, _ reference: RGBAImage, palette: [SRGB8]) -> Double {
        var agree = 0
        for y in 0..<reference.height {
            for x in 0..<reference.width {
                let expectedForeground = reference.alpha(x: x, y: y) >= 128
                let gotForeground = rendered.alpha(x: x, y: y) >= 128
                guard expectedForeground == gotForeground else { continue }
                if !expectedForeground { agree += 1; continue }
                let c = rendered.color(x: x, y: y)
                let nearest = palette.min { LineArt.okDistance($0, c) < LineArt.okDistance($1, c) }!
                if nearest == reference.color(x: x, y: y) { agree += 1 }
            }
        }
        return Double(agree) / Double(reference.pixelCount)
    }

    @Test func painterOrderReproducesLabelMapWithLowerLayerHoles() {
        let (image, colors) = syntheticLabelImage()
        let draft = makeDraft(image, k: 5)
        #expect(Set(draft.palette) == Set(colors))
        func index(_ c: SRGB8) -> Int { draft.palette.firstIndex(of: c)! }
        // B below A forces A's strokes around B's hole; C after A on A's layer is simply painted over A.
        let assignment = LayerAssignment(layers: [
            .init(name: "B", groups: [index(colors[1])], isSemantic: true),
            .init(name: "A", groups: [index(colors[0]), index(colors[4]), index(colors[2])], isSemantic: true),
            .init(name: "D", groups: [index(colors[3])], isSemantic: true),
        ])
        let plan = draft.buildPlan(assignment: assignment)
        #expect(plan.layers.map(\.name) == ["B", "A", "D"])
        #expect(plan.layers.allSatisfy { $0.kind == .region })
        let rendered = Simulator.render(plan: plan)
        let score = agreement(rendered, image, palette: draft.palette)
        #expect(score >= 0.995, "agreement \(score)")
        // The transparent hole and B's hole stay unpainted by A.
        #expect(rendered.alpha(x: 102, y: 96) < 128)
        #expect(rendered.color(x: 70, y: 60) == colors[1])
        // The opposite stacking (B above A) is equally correct.
        let flipped = LayerAssignment(layers: [assignment.layers[1], assignment.layers[0], assignment.layers[2]])
        let other = agreement(Simulator.render(plan: draft.buildPlan(assignment: flipped)), image, palette: draft.palette)
        #expect(other >= 0.995, "agreement \(other)")
    }

    @Test func ringsCoverInteriorsWithoutSeams() {
        let color = SRGB8(220, 90, 140)
        var image = RGBAImage(width: 180, height: 140)
        for y in 0..<140 {
            for x in 0..<180 {
                let dx = (Double(x) + 0.5 - 90) / 80, dy = (Double(y) + 0.5 - 70) / 60
                if dx * dx + dy * dy < 1 { image.set(x: x, y: y, color: color) }
            }
        }
        let draft = makeDraft(image, k: 1)
        let plan = draft.buildPlan(assignment: draft.layerAssignment(labels: draft.colorNameLabels()))
        let rendered = Simulator.render(plan: plan)
        let inside = DistanceTransform.distances(features: image.alphaMask().values.map { !$0 }, width: 180, height: 140)
        var seams = 0
        for i in 0..<image.pixelCount where inside[i] >= 2 {
            if rendered.pixels[i * 4 + 3] != 255 || rendered.color(x: i % 180, y: i / 180) != color { seams += 1 }
        }
        #expect(seams == 0)
        let metrics = Metrics.compare(result: rendered, reference: image)
        #expect(metrics.iou > 0.995)
        #expect(plan.stats.brushStrokes >= 1)
        #expect(plan.layers.flatMap(\.strokes).allSatisfy { $0.width >= 1 })
    }

    @Test func speckMergingKeepsSalientSpecks() {
        let skin = SRGB8(250, 200, 170), similar = SRGB8(246, 196, 166), highlight = SRGB8(255, 255, 255)
        var labels = [Int32](repeating: 0, count: 30 * 30)
        labels[5 * 30 + 5] = 1
        for (x, y) in [(20, 20), (21, 20), (20, 21), (21, 21)] { labels[y * 30 + x] = 2 }
        let merged = RegionMap.mergeSpecks(labels: labels, width: 30, height: 30, palette: [skin, similar, highlight],
                                           minArea: 8, salientDeltaE: 15, salientMinPixels: 4)
        #expect(merged[5 * 30 + 5] == 0)
        #expect(merged[20 * 30 + 20] == 2)
    }

    @Test func holesRecordTheirContents() {
        let (image, colors) = syntheticLabelImage()
        let draft = makeDraft(image, k: 5)
        let a = Int32(draft.palette.firstIndex(of: colors[0])!), b = draft.palette.firstIndex(of: colors[1])!
        let holes = draft.regions.holes.filter { $0.ownerLabel == a }
        #expect(holes.contains { $0.contentLabels & (1 << UInt64(b)) != 0 })
        #expect(holes.contains { $0.containsBackground })
    }

    @Test func planningIsDeterministic() async throws {
        let (image, _) = syntheticLabelImage()
        var options = PaintPlanOptions()
        options.minLayers = 3
        let first = try await Planner.makePlan(reference: image, options: options)
        let second = try await Planner.makePlan(reference: image, options: options)
        #expect(first.plan == second.plan)
        #expect(first.metrics == second.metrics)
        #expect(first.candidates.filter(\.chosen).count == 1)
    }
}
