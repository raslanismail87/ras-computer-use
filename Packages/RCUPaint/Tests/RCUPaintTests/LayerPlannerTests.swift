import Foundation
import Testing
@testable import RCUPaint

/// Labels groups from a fixed table keyed by palette colour; records what it was asked.
final class FakeLabeler: RegionLabeler, @unchecked Sendable {
    let table: [SRGB8: (String, Double)]
    private let lock = NSLock()
    private var calls: [(groups: [ColorGroupInfo], taxonomy: [String])] = []

    init(_ table: [SRGB8: (String, Double)]) { self.table = table }

    var recorded: [(groups: [ColorGroupInfo], taxonomy: [String])] { lock.withLock { calls } }

    func label(groups: [ColorGroupInfo], thumbnailPNG: Data, taxonomy: [String]) async throws -> [RegionLabel] {
        lock.withLock { calls.append((groups, taxonomy)) }
        return groups.map { group in
            let nearest = table.keys.min { LineArt.okDistance($0, group.color) < LineArt.okDistance($1, group.color) }!
            let (label, probability) = table[nearest]!
            return RegionLabel(index: group.index, label: label, probability: probability)
        }
    }
}

@Suite struct LayerPlannerTests {
    let colors = [SRGB8(220, 70, 120), SRGB8(160, 40, 80), SRGB8(250, 190, 150), SRGB8(90, 50, 20),
                  SRGB8(245, 245, 245), SRGB8(60, 160, 60)]
    let counts = [5000, 2000, 8000, 3000, 1500, 500]

    @Test func mergesByLabelAndFallsBackToColourNames() {
        let labels = [
            RegionLabel(index: 0, label: "dress/skirt", probability: 0.9),
            RegionLabel(index: 1, label: "dress/skirt", probability: 0.8),
            RegionLabel(index: 2, label: "skin", probability: 0.95),
            RegionLabel(index: 3, label: "hair", probability: 0.4),
            RegionLabel(index: 4, label: "other", probability: 0.99),
        ]
        let plan = LayerPlanner.plan(colors: colors, pixelCounts: counts, labels: labels, holes: [], minFlatLayers: 3)
        let names = plan.layers.map(\.name)
        #expect(Set(names) == Set(["Dress/skirt", "Skin", ColorNamer.name(colors[3]), "White", "Green"]))
        #expect(plan.layers.first { $0.name == "Dress/skirt" }?.groups.sorted() == [0, 1])
        #expect(plan.layers.first { $0.name == "Skin" }?.isSemantic == true)
        #expect(plan.layers.first { $0.name == "White" }?.isSemantic == false)
        #expect(plan.layers.flatMap(\.groups).sorted() == [0, 1, 2, 3, 4, 5])
    }

    @Test func splitsLargestMultiColourLayersToReachMinimum() {
        let labels = colors.indices.map { RegionLabel(index: $0, label: "character", probability: 1) }
        let plan = LayerPlanner.plan(colors: colors, pixelCounts: counts, labels: labels, holes: [], minFlatLayers: 4)
        #expect(plan.layers.count == 4)
        #expect(Set(plan.layers.map(\.name)).count == 4)
        #expect(plan.layers.flatMap(\.groups).sorted() == [0, 1, 2, 3, 4, 5])
        let unreachable = LayerPlanner.plan(colors: colors, pixelCounts: counts, labels: labels, holes: [], minFlatLayers: 20)
        #expect(unreachable.layers.count == 6)
    }

    @Test func ordersContainersBelowTheirContents() {
        let labels = colors.indices.map { RegionLabel(index: $0, label: "part \($0)", probability: 1) }
        // Green (5) has a hole holding white (4); white has a hole holding dark brown (3).
        let holes = [LayerPlanner.HoleRelation(owner: 5, contentMask: 1 << 4 | 1 << 3, weight: 40),
                     LayerPlanner.HoleRelation(owner: 4, contentMask: 1 << 3, weight: 20)]
        let plan = LayerPlanner.plan(colors: colors, pixelCounts: counts, labels: labels, holes: holes, minFlatLayers: 1)
        let position = Dictionary(uniqueKeysWithValues: plan.layers.enumerated().map { ($0.element.groups[0], $0.offset) })
        #expect(position[5]! < position[4]!)
        #expect(position[4]! < position[3]!)
    }

    @Test func plannerUsesLabelerAndPutsLineArtOnTop() async throws {
        let (base, palette) = syntheticLabelImage()
        var image = base
        for x in 20...180 { image.set(x: x, y: 140, color: SRGB8(20, 15, 10)) }
        let labeler = FakeLabeler([palette[0]: ("skin", 0.9), palette[1]: ("eyes", 0.8), palette[2]: ("hair", 0.3),
                                   palette[3]: ("dress/skirt", 0.95), palette[4]: ("skin", 0.7),
                                   SRGB8(20, 15, 10): ("line art", 0.9)])
        var options = PaintPlanOptions()
        options.fixedColorCount = 6
        options.minArea = 1
        options.minLayers = 4
        let result = try await Planner.makePlan(reference: image, options: options, labeler: labeler)
        let names = result.plan.layers.map(\.name)
        #expect(names.last == "Line Art")
        #expect(result.plan.layers.last?.kind == .line)
        #expect(names.contains("Skin") && names.contains("Eyes") && names.contains("Dress/skirt"))
        #expect(!names.contains("Hair"))
        #expect(result.plan.layers.filter { $0.kind == .region }.count >= 3)
        let call = try #require(labeler.recorded.first)
        #expect(call.taxonomy == PartTaxonomy.standard && call.taxonomy.count >= 30 && call.taxonomy.last == "other")
        #expect(call.groups.allSatisfy { !$0.highlightPNG.isEmpty && $0.pixelCount > 0 })
        #expect(result.metrics.iou > 0.99)
        let decoded = try JSONDecoder().decode(PaintPlan.self, from: JSONEncoder().encode(result.plan))
        #expect(decoded == result.plan)
    }
}
