import Foundation
import Testing
@testable import RCUPaint

/// Developer aid: writes intermediate rasters for the reference to the scratch directory (set RCUPAINT_DEBUG=1).
@Test(.enabled(if: ProcessInfo.processInfo.environment["RCUPAINT_DEBUG"] != nil && TestResources.reference != nil))
func debugDump() throws {
    let reference = try RGBAImage.load(url: URL(fileURLWithPath: TestResources.reference!))
    try FileManager.default.createDirectory(at: TestResources.scratch, withIntermediateDirectories: true)
    let options = PaintPlanOptions()
    let analysis = Analysis(reference: reference, options: options)
    let w = reference.width, h = reference.height
    var image = RGBAImage(width: w, height: h, fill: .white, alpha: 255)
    let skeleton = Skeleton.thin(analysis.lineMasks.thin, width: w, height: h)
    for i in 0..<(w * h) {
        let x = i % w, y = i / w
        if skeleton[i] { image.set(x: x, y: y, color: SRGB8(255, 0, 0)) }
        else if analysis.lineMasks.thin[i] { image.set(x: x, y: y, color: SRGB8(0, 0, 0)) }
        else if analysis.lineMasks.thick[i] { image.set(x: x, y: y, color: SRGB8(0, 0, 255)) }
        else if analysis.foreground[i] { image.set(x: x, y: y, color: analysis.fit[i] ? SRGB8(220, 220, 220) : SRGB8(255, 200, 0)) }
    }
    try image.write(to: TestResources.scratch.appendingPathComponent("debug_lines.png"))
    let draft = Draft(analysis: analysis, quantization: analysis.quantize(fixedK: nil), minArea: options.minArea)
    var labels = RGBAImage(width: w, height: h)
    for i in 0..<(w * h) where draft.regions.labels[i] >= 0 {
        labels.set(x: i % w, y: i / w, color: draft.palette[Int(draft.regions.labels[i])])
    }
    try labels.write(to: TestResources.scratch.appendingPathComponent("debug_labels.png"))
    let plan = draft.buildPlan(assignment: draft.layerAssignment(labels: draft.colorNameLabels()))
    var linesOnly = plan
    linesOnly.layers = plan.layers.filter { $0.kind == .line }
    try Simulator.render(plan: linesOnly, background: .white).write(
        to: TestResources.scratch.appendingPathComponent("debug_pen.png"))
    var regionsOnly = plan
    regionsOnly.layers = plan.layers.filter { $0.kind == .region }
    try Simulator.render(plan: regionsOnly).write(
        to: TestResources.scratch.appendingPathComponent("debug_regions.png"))
}
