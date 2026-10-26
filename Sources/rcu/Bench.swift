import ArgumentParser
import Foundation
import RCUModels
import RCUCanvas
import RCUPaint
import RCUCore
import RCUMac

struct Bench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Benchmarks.", subcommands: [BenchCapture.self, BenchKrita.self, BenchScoreCmd.self, BenchDiff.self, BenchOffset.self, BenchSuite.self, BenchCompare.self])
}

struct BenchCapture: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "capture", abstract: "Capture and encode latency (p50/p95).")
    @Option var n = 100
    @Option(help: "Also time window capture of this app.") var app: String?

    func run() async throws {
        var display: [Double] = [], jpeg: [Double] = [], window: [Double] = []
        var last: CapturedImage?
        for _ in 0..<n {
            let t0 = DispatchTime.now()
            let cap = try await desktop.capture(.display)
            display.append(ms(since: t0))
            let t1 = DispatchTime.now()
            _ = try desktop.encodeJPEG(cap, maxSide: Int(Double(max(cap.width, cap.height)) / cap.scale), quality: 0.8)
            jpeg.append(ms(since: t1))
            last = cap
        }
        if let app {
            let target = try await desktop.resolveApp(app)
            for _ in 0..<n {
                let t0 = DispatchTime.now()
                _ = try await desktop.capture(.window(target, windowId: nil))
                window.append(ms(since: t0))
            }
        }
        if let last { print("display capture: \(last.width)×\(last.height) px") }
        print(String(format: "display capture  p50 %.1f ms  p95 %.1f ms", percentile(display, 0.5), percentile(display, 0.95)))
        print(String(format: "JPEG encode (1x) p50 %.1f ms  p95 %.1f ms", percentile(jpeg, 0.5), percentile(jpeg, 0.95)))
        if !window.isEmpty {
            print(String(format: "window capture   p50 %.1f ms  p95 %.1f ms", percentile(window, 0.5), percentile(window, 0.95)))
        }
    }
}

struct BenchScoreCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "score", abstract: "Score a saved Krita document against the reference.")
    @Argument(help: "The .kra document.") var document: String
    @Argument(help: "The reference image.") var reference: String
    @Option var minLayers = 8
    @Flag var json = false

    /// Krita's recent-documents list (read only), used to prove the reference itself was never opened in Krita.
    static func kritaRecentDocuments() -> [String] {
        let rc = NSHomeDirectory() + "/Library/Preferences/kritarc"
        guard let text = try? String(contentsOfFile: rc, encoding: .utf8) else { return [] }
        var inRecent = false
        var files: [String] = []
        for line in text.split(separator: "\n") {
            if line.hasPrefix("[") { inRecent = line == "[RecentFiles]"; continue }
            if inRecent, line.hasPrefix("File"), let eq = line.firstIndex(of: "=") { files.append(String(line[line.index(after: eq)...])) }
        }
        return files
    }

    func run() async throws {
        let doc = try KraDocument.open(URL(fileURLWithPath: (document as NSString).expandingTildeInPath))
        let refPath = (reference as NSString).expandingTildeInPath
        let ref = try RGBAImage.load(url: URL(fileURLWithPath: refPath))
        var thresholds = ScoreThresholds()
        thresholds.minNamedLayers = minLayers
        let report = try BenchScore.score(document: doc, reference: ref, thresholds: thresholds, referencePath: refPath,
                                          recentDocuments: Self.kritaRecentDocuments())
        if json { printJSON(report); return }
        for c in report.checks { print(String(format: "%@ %-12@ %.4f %@ %.4f", c.passed ? "PASS" : "FAIL", c.name, c.value, c.comparison, c.threshold)) }
        print(String(format: "     P95 ΔE %.2f, line F %.3f", report.metrics.p95DeltaE, report.metrics.lineFScore ?? 0))
        print("layers counted: \(report.namedNonEmptyPaintLayers) (\(report.layers.filter(\.counts).map(\.name).joined(separator: ", ")))")
        if !report.integrityIssues.isEmpty { print("integrity: \(report.integrityIssues)") }
        print(report.passed ? "RESULT: PASS" : "RESULT: FAIL")
        if !report.passed { throw ExitCode(2) }
    }
}

struct BenchDiff: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "diff", abstract: "Error maps of a painted document against the reference and against its plan's simulation.")
    @Argument var document: String
    @Argument var reference: String
    @Option(help: "Directory with plan.json (the simulation is compared too).") var plan: String?
    @Option var out = "bench/tmp/diff"

    static func heat(_ map: [Float], width: Int, height: Int, over base: RGBAImage) -> RGBAImage {
        var px = base.composited(over: SRGB8(255, 255, 255)).pixels
        for i in 0..<(width * height) {
            let d = min(1, Double(map[i]) / 30)
            guard d > 0.1 else { continue }
            px[i * 4] = 255
            px[i * 4 + 1] = UInt8(Double(px[i * 4 + 1]) * (1 - d))
            px[i * 4 + 2] = UInt8(Double(px[i * 4 + 2]) * (1 - d))
            px[i * 4 + 3] = 255
        }
        return RGBAImage(width: width, height: height, pixels: px)
    }

    func run() async throws {
        let doc = try KraDocument.open(URL(fileURLWithPath: document))
        let result = try doc.mergedImage()
        let ref = try RGBAImage.load(url: URL(fileURLWithPath: reference))
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        func report(_ name: String, _ expected: RGBAImage) throws {
            let map = ResidualAnalysis.deltaEMap(expected: expected, actual: result)
            let sorted = map.sorted()
            let mean = map.reduce(0, +) / Float(map.count)
            var alphaOnlyResult = 0, alphaOnlyExpected = 0
            for i in 0..<(result.width * result.height) {
                let ra = result.pixels[i * 4 + 3] >= 128, ea = expected.pixels[i * 4 + 3] >= 128
                if ra && !ea { alphaOnlyResult += 1 } else if ea && !ra { alphaOnlyExpected += 1 }
            }
            let blobs = ResidualAnalysis.errorBlobs(expected: expected, actual: result, deltaEThreshold: 10, minArea: 12)
            print(String(format: "%@: mean ΔE %.2f, P95 %.1f, painted outside %d px, missing %d px, %d error blobs (largest %d px)", name, mean,
                         sorted[Int(Double(sorted.count) * 0.95)], alphaOnlyResult, alphaOnlyExpected, blobs.count, blobs.map(\.area).max() ?? 0))
            try Self.heat(map, width: result.width, height: result.height, over: result).write(to: URL(fileURLWithPath: "\(out)/\(name).png"))
        }
        try report("vs-reference", ref)
        if let plan {
            let p = try JSONDecoder().decode(PaintPlan.self, from: Data(contentsOf: URL(fileURLWithPath: plan + "/plan.json")))
            let sim = Simulator.render(plan: p)
            try sim.write(to: URL(fileURLWithPath: "\(out)/simulation.png"))
            try report("vs-simulation", sim)
            let m = Metrics.compare(result: sim, reference: ref, lineMask: LineArt.darkMask(of: ref))
            print(String(format: "simulation vs reference (the plan's own limit): SSIM %.4f, ΔE %.2f, IoU %.4f", m.ssim, m.meanDeltaE, m.iou))
        }
        try result.write(to: URL(fileURLWithPath: "\(out)/result.png"))
        print("wrote \(out)/")
    }
}

struct BenchOffset: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "offset", abstract: "Which sub-pixel shift of the plan's simulation best matches the painted result.")
    @Argument var document: String
    @Option var plan: String

    func run() async throws {
        let result = try KraDocument.open(URL(fileURLWithPath: document)).mergedImage()
        let base = try JSONDecoder().decode(PaintPlan.self, from: Data(contentsOf: URL(fileURLWithPath: plan + "/plan.json")))
        var rows: [(Double, Double, Double)] = []
        for dy in stride(from: -1.0, through: 1.0, by: 0.25) {
            for dx in stride(from: -1.0, through: 1.0, by: 0.25) {
                var p = base
                for l in p.layers.indices { for s in p.layers[l].strokes.indices {
                    p.layers[l].strokes[s].points = p.layers[l].strokes[s].points.map { Point(x: $0.x + dx, y: $0.y + dy) }
                } }
                let sim = Simulator.render(plan: p)
                let m = Metrics.compare(result: result, reference: sim, lineMask: nil)
                rows.append((dx, dy, m.ssim))
            }
        }
        for r in rows.sorted(by: { $0.2 > $1.2 }).prefix(6) { print(String(format: "shift (%+.1f, %+.1f): SSIM %.4f", r.0, r.1, r.2)) }
    }
}

/// The drawing benchmark end to end: Krita, a new document, painting, saving, scoring and a report folder.
struct BenchKrita: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "krita", abstract: "Run the Krita drawing benchmark and write a report folder.")
    @Option(help: "Reference image to reproduce (PNG/JPEG).") var reference: String
    @Option(help: "Report folder (default: bench/runs/krita-<time>).") var out: String?
    @Option var minLayers = 8

    func run() async throws {
        let started = Date()
        let refPath = (reference as NSString).expandingTildeInPath
        let dir = out ?? "bench/runs/krita-\(Int(started.timeIntervalSince1970))"
        let absDir = (dir as NSString).isAbsolutePath ? dir : FileManager.default.currentDirectoryPath + "/" + dir
        try FileManager.default.createDirectory(atPath: absDir, withIntermediateDirectories: true)
        @Sendable func log(_ s: String) {
            FileHandle.standardError.write(Data("· \(s)\n".utf8))
            if let h = FileHandle(forWritingAtPath: absDir + "/log.txt") { h.seekToEndOfFile(); h.write(Data("\(s)\n".utf8)); try? h.close() }
        }
        FileManager.default.createFile(atPath: absDir + "/log.txt", contents: nil)
        var phases: [String: Double] = [:]
        func phase<T>(_ name: String, _ work: () async throws -> T) async rethrows -> T {
            let t = Date()
            defer { phases[name, default: 0] += Date().timeIntervalSince(t) }
            return try await work()
        }

        let app = try await phase("launch") { () -> AppRef in
            if let running = try? await desktop.resolveApp("org.krita") { return running }
            return try await desktop.launch("org.krita")
        }
        let (plan, scale, rec, labels) = try await phase("plan") { try await PaintPlanning.make(reference: refPath, offlineLabels: false, log: log) }
        let engine = EngineFactory.make()
        let ops = CanvasOps(engine: engine, desktop: desktop, app: app)
        ops.log = log
        try await phase("new document") { try await ops.newDocument(width: plan.width, height: plan.height) }
        let kra = absDir + "/result.kra"
        let session = CanvasSession(ops: ops, desktop: desktop, plan: plan, scale: scale,
                                    replan: PaintPlanning.replanner(reference: refPath, labels: labels, recommendation: rec)) { m, f in
            log((f.map { String(format: "[%3.0f%%] ", $0 * 100) } ?? "") + m)
        }
        var options = PaintJobOptions(savePath: kra, checkpointPath: absDir + "/checkpoint.json")
        options.reference = try? RGBAImage.load(url: URL(fileURLWithPath: refPath))
        var paint = try await phase("paint") { try await session.run(options) }
        let painted = paint.plan
        paint.plan = nil

        let doc = try KraDocument.open(URL(fileURLWithPath: kra))
        let ref = try RGBAImage.load(url: URL(fileURLWithPath: refPath))
        var thresholds = ScoreThresholds()
        thresholds.minNamedLayers = minLayers
        let score = try BenchScore.score(document: doc, reference: ref, thresholds: thresholds, referencePath: refPath,
                                         recentDocuments: BenchScoreCmd.kritaRecentDocuments())
        let result = try doc.mergedImage()
        try ref.write(to: URL(fileURLWithPath: absDir + "/reference.png"))
        try result.write(to: URL(fileURLWithPath: absDir + "/result.png"))
        try BenchDiff.heat(ResidualAnalysis.deltaEMap(expected: ref, actual: result), width: result.width, height: result.height, over: result)
            .write(to: URL(fileURLWithPath: absDir + "/diff.png"))
        if let painted { try JSONEncoder().encode(painted).write(to: URL(fileURLWithPath: absDir + "/plan.json")) }
        let total = Date().timeIntervalSince(started)

        struct Report: Codable {
            var reference: String; var scale: Double; var score: ScoreReport; var paint: PaintReport
            var phases: [String: Double]; var totalSeconds: Double; var passed: Bool
        }
        let report = Report(reference: refPath, scale: scale, score: score, paint: paint, phases: phases, totalSeconds: total, passed: score.passed)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(report).write(to: URL(fileURLWithPath: absDir + "/report.json"))
        var md = ["# Krita drawing benchmark: \(score.passed ? "PASS" : "FAIL")", "",
                  "Reference `\(refPath)` (\(plan.width)×\(plan.height)), painted at \(scale) pt per image pixel with brush and pen strokes only.", "",
                  "| Check | Value | Threshold | Result |", "|---|---|---|---|"]
        for c in score.checks { md.append(String(format: "| %@ | %.4f | %@ %.4f | %@ |", c.name, c.value, c.comparison, c.threshold, c.passed ? "pass" : "FAIL")) }
        md.append(String(format: "| P95 ΔE | %.2f | | |", score.metrics.p95DeltaE))
        md.append(String(format: "| line F-score | %.3f | | |", score.metrics.lineFScore ?? 0))
        md += ["", "Layers counted: " + score.layers.filter(\.counts).map(\.name).joined(separator: ", "),
               "Integrity issues: " + (score.integrityIssues.isEmpty ? "none" : "\(score.integrityIssues)"), "",
               String(format: "Total %.1f min. Painting: %d pieces in %d tiles (%@ order), %d colour and %d size changes, %d pans, %d interruptions, %d strokes corrected.",
                      total / 60, paint.pieces, paint.tiles, paint.strategy, paint.colorChanges, paint.sizeChanges, paint.pans, paint.interruptions, paint.corrected), "",
               "| Phase | Seconds |", "|---|---|"]
        for (k, v) in phases.sorted(by: { $0.key < $1.key }) { md.append(String(format: "| %@ | %.1f |", k, v)) }
        for (k, v) in paint.seconds.sorted(by: { $0.key < $1.key }) { md.append(String(format: "| paint: %@ | %.1f |", k, v)) }
        md += ["", "Images: reference.png, result.png, diff.png (red: ΔE against the reference)."]
        try md.joined(separator: "\n").write(toFile: absDir + "/report.md", atomically: true, encoding: .utf8)
        print(md.prefix(14).joined(separator: "\n"))
        print("report: \(absDir)/report.md")
        if !score.passed { throw ExitCode(2) }
    }
}
