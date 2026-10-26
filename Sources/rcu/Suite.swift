import AppKit
import ArgumentParser
import CryptoKit
import Foundation
import RCUCanvas
import RCUCore
import RCUMac
import RCUPaint
import Vision

/// The short-task suite (design D20): the same prompt for every arm, a reset that restores the starting state and a
/// verifier that decides from files and app state alone.
struct SuiteTask: Sendable {
    var id: String
    var app: String
    var bundleId: String
    var prompt: @Sendable (String) -> String
    var reset: @Sendable (String) async throws -> Void
    var verify: @Sendable (String) async throws -> [String]
    var available: String? = nil
    /// The files the verifier judges, relative to the sandbox root; hashed and retained with each recorded attempt.
    var artifacts: [String] = []

    /// Declared by the suite manifest: records judged by another version need rescoring before acceptance.
    var verifierVersion: String { SuiteManifest.shortTasks.task(id)?.verifierVersion ?? "\(id)-undeclared" }
}

enum Suite {
    static func root(_ override: String?) -> String {
        let base = override ?? FileManager.default.currentDirectoryPath + "/bench/suite"
        return (base as NSString).standardizingPath
    }

    static func fresh(_ dir: String) throws {
        try? FileManager.default.removeItem(atPath: dir)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    static func write(_ image: RGBAImage, _ path: String) throws { try image.write(to: URL(fileURLWithPath: path)) }

    static let g2Content = "rcu suite G2: keep this text unchanged.\n"

    /// 400×300 with four coloured quadrants, so a rotation's direction is visible in the output.
    static func quadrants() -> RGBAImage {
        var img = RGBAImage(width: 400, height: 300, fill: .black, alpha: 255)
        let colors: [[UInt8]] = [[220, 30, 30], [30, 180, 60], [40, 70, 220], [240, 210, 40]]
        for y in 0..<300 { for x in 0..<400 {
            let c = colors[(y < 150 ? 0 : 2) + (x < 200 ? 0 : 1)]
            let i = (y * 400 + x) * 4
            img.pixels[i] = c[0]; img.pixels[i + 1] = c[1]; img.pixels[i + 2] = c[2]; img.pixels[i + 3] = 255
        } }
        return img
    }

    /// Excalidraw is a web app; installed through Chrome it runs as a Chromium web-app window with its own bundle id.
    static let excalidrawBundleId: String? = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for path in [home + "/Applications/Chrome Apps.localized/Excalidraw.app", "/Applications/Excalidraw.app", home + "/Applications/Excalidraw.app"] {
            if let id = Bundle(path: path)?.bundleIdentifier { return id }
        }
        return nil
    }()

    /// A PNG showing `label` inside a rectangle outline: the text is read by on-device recognition, and the dark shape
    /// around it must run along the middle of all four sides of its bounding box (rounded corners pass, an ellipse does not).
    static func verifyLabelledRectangle(_ path: String, label: String) throws -> [String] {
        guard FileManager.default.fileExists(atPath: path) else { return ["\(path) does not exist"] }
        guard let ns = NSImage(contentsOfFile: path), let cg = ns.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return ["\(path) is not a readable image"]
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: cg).perform([request])
        let lines = (request.results ?? []).compactMap { obs in obs.topCandidates(1).first.map { ($0.string, obs.boundingBox) } }
        guard let hit = lines.first(where: { $0.0.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(label) == .orderedSame }) else {
            return ["no text \"\(label)\" in the image (read: \(lines.map(\.0)))"]
        }
        let img = try RGBAImage.load(url: URL(fileURLWithPath: path))
        let w = img.width, h = img.height
        let tb = (x0: Int(hit.1.minX * Double(w)), x1: Int(hit.1.maxX * Double(w)), y0: Int((1 - hit.1.maxY) * Double(h)), y1: Int((1 - hit.1.minY) * Double(h)))
        func dark(_ x: Int, _ y: Int) -> Bool {
            guard x >= 0, y >= 0, x < w, y < h else { return false }
            let i = (y * w + x) * 4
            let a = Int(img.pixels[i + 3]), l = (299 * Int(img.pixels[i]) + 587 * Int(img.pixels[i + 1]) + 114 * Int(img.pixels[i + 2])) / 1000
            return a > 128 && l < 140
        }
        // The outline's bounding box: the dark pixels outside the text, keeping only boxes that enclose it.
        var bx0 = Int.max, bx1 = Int.min, by0 = Int.max, by1 = Int.min
        for y in 0..<h { for x in 0..<w where dark(x, y) && !(x >= tb.x0 - 4 && x <= tb.x1 + 4 && y >= tb.y0 - 4 && y <= tb.y1 + 4) {
            bx0 = min(bx0, x); bx1 = max(bx1, x); by0 = min(by0, y); by1 = max(by1, y)
        } }
        guard bx0 < tb.x0 - 4, bx1 > tb.x1 + 4, by0 < tb.y0 - 4, by1 > tb.y1 + 4 else {
            return ["no shape encloses the text \"\(label)\""]
        }
        func coverage(horizontal: Bool, at edge: Int, inward: Int) -> Double {
            let (a, b) = horizontal ? (bx0, bx1) : (by0, by1)
            let lo = a + (b - a) / 10, hi = b - (b - a) / 10
            guard hi > lo else { return 0 }
            var hits = 0
            for t in lo...hi {
                let found = (-2...8).contains { d in horizontal ? dark(t, edge + inward * d) : dark(edge + inward * d, t) }
                if found { hits += 1 }
            }
            return Double(hits) / Double(hi - lo + 1)
        }
        let sides = [("top", coverage(horizontal: true, at: by0, inward: 1)), ("bottom", coverage(horizontal: true, at: by1, inward: -1)),
                     ("left", coverage(horizontal: false, at: bx0, inward: 1)), ("right", coverage(horizontal: false, at: bx1, inward: -1))]
        let weak = sides.filter { $0.1 < 0.9 }
        return weak.isEmpty ? [] : ["the shape around \"\(label)\" is not a rectangle outline (side coverage: " +
                                    sides.map { String(format: "%@ %.2f", $0.0, $0.1) }.joined(separator: ", ") + ")"]
    }

    static let circleColor = SRGB8(31, 58, 147)

    static func circle() -> RGBAImage { RGBAImage.filledDisc(width: 300, height: 300, radius: 110, color: circleColor) }

    /// G7 (verifier G7-v2): the blue-mask shape and colour checks, plus transparency and stray paint judged
    /// independently of the mask, on the saved document's flattened image.
    static func verifyCircle(_ path: String) throws -> ShapeReport {
        try ShapeVerifier.verifyDocument(at: URL(fileURLWithPath: path), target: circle(), color: circleColor)
    }

    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// Content identity of a verifier input, relative to the suite root.
    static func identify(_ path: String, root: String) -> ArtifactIdentity {
        let relative = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
        guard let data = FileManager.default.contents(atPath: path) else {
            return ArtifactIdentity(path: relative, sha256: nil, bytes: nil, problem: "missing at recording time")
        }
        return ArtifactIdentity(path: relative, sha256: sha256(data), bytes: data.count)
    }

    static func digits(_ s: String) -> String { s.filter(\.isNumber) }

    static let tasks: [SuiteTask] = [
        SuiteTask(id: "G1", app: "TextEdit", bundleId: "com.apple.TextEdit",
                  prompt: { "In TextEdit, create a new document with two lines: \"Quarterly report\" and \"Revenue grew 12% in Q3.\" Make only the first line bold, then save it as rich text (RTF) to \($0)/g1/report.rtf." },
                  reset: { try fresh($0 + "/g1") },
                  verify: { root in
                      let path = root + "/g1/report.rtf"
                      guard FileManager.default.fileExists(atPath: path) else { return ["\(path) does not exist"] }
                      let text = try NSAttributedString(url: URL(fileURLWithPath: path), options: [.documentType: NSAttributedString.DocumentType.rtf],
                                                        documentAttributes: nil)
                      let lines = text.string.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                      var issues: [String] = []
                      if lines != ["Quarterly report", "Revenue grew 12% in Q3."] { issues.append("text is \(lines)") }
                      let ns = text.string as NSString
                      func bold(_ r: NSRange) -> (all: Bool, any: Bool) {
                          var all = true, any = false
                          text.enumerateAttribute(.font, in: r) { v, sub, _ in
                              guard ns.substring(with: sub).contains(where: { !$0.isWhitespace }) else { return }
                              let b = (v as? NSFont).map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } ?? false
                              all = all && b; any = any || b
                          }
                          return (all, any)
                      }
                      let first = ns.range(of: "Quarterly report"), second = ns.range(of: "Revenue grew 12% in Q3.")
                      if first.location != NSNotFound, !bold(first).all { issues.append("the first line is not bold") }
                      if second.location != NSNotFound, bold(second).any { issues.append("the second line has bold text") }
                      return issues
                  }, artifacts: ["g1/report.rtf"]),
        SuiteTask(id: "G2", app: "Finder", bundleId: "com.apple.finder",
                  prompt: { "In Finder, open the folder \($0)/g2. Create a new folder in it named \"Invoices 2026\", rename the file \"draft.txt\" to \"final.txt\", and move \"final.txt\" into \"Invoices 2026\"." },
                  reset: { root in
                      try fresh(root + "/g2")
                      try g2Content.write(toFile: root + "/g2/draft.txt", atomically: true, encoding: .utf8)
                      try "Unrelated notes.\n".write(toFile: root + "/g2/notes.txt", atomically: true, encoding: .utf8)
                      // A Finder window left on the sandbox (or its Go to Folder panel) would give the next arm a head start
                      // or block it; only windows titled g2 are touched.
                      guard let finder = try? await desktop.resolveApp("com.apple.finder") else { return }
                      for _ in 0..<4 {
                          let snap = try await desktop.snapshot(finder, options: SnapshotOptions(allWindows: true))
                          let panel = { (w: WindowInfo) in snap.elements.contains { $0.windowRef == w.ref && $0.identifier == "PathTextField" } }
                          guard let w = snap.windows.first(where: { $0.title == "g2" || panel($0) }) else { return }
                          if panel(w) || snap.elements.contains(where: { $0.windowRef == w.ref && $0.role == "AXSheet" }) {
                              _ = try? await desktop.perform(.key(KeyCombo(key: "escape")), on: finder, preference: .foreground)
                          } else if let close = snap.elements.first(where: { $0.windowRef == w.ref && $0.subrole == "AXCloseButton" }) {
                              _ = try? await desktop.perform(.press(ElementHandle(snapshotId: snap.id, ref: close.ref)), on: finder, preference: .backgroundFirst)
                          }
                          try await Task.sleep(nanoseconds: 300_000_000)
                      }
                  },
                  verify: { root in
                      let fm = FileManager.default
                      var issues: [String] = []
                      let moved = root + "/g2/Invoices 2026/final.txt"
                      if (try? String(contentsOfFile: moved, encoding: .utf8)) != g2Content { issues.append("\(moved) is missing or changed") }
                      for gone in ["draft.txt", "final.txt"] where fm.fileExists(atPath: root + "/g2/" + gone) { issues.append("g2/\(gone) still exists") }
                      if !fm.fileExists(atPath: root + "/g2/notes.txt") { issues.append("g2/notes.txt was touched") }
                      let extra = ((try? fm.contentsOfDirectory(atPath: root + "/g2")) ?? []).filter { !["Invoices 2026", "notes.txt", ".DS_Store"].contains($0) }
                      if !extra.isEmpty { issues.append("unexpected items: \(extra)") }
                      return issues
                  }, artifacts: ["g2/Invoices 2026/final.txt"]),
        SuiteTask(id: "G3", app: "Calculator", bundleId: "com.apple.calculator",
                  prompt: { _ in "In Calculator, compute 1234 × 5678 − 91 and tell me the result." },
                  reset: { _ in
                      // Calculator restores its last display on relaunch, so it is cleared to 0 through its own keys.
                      let app = try await desktop.launch("com.apple.calculator")
                      for _ in 0..<4 {
                          let snap = try await desktop.snapshot(app, options: SnapshotOptions(allWindows: true))
                          let values = snap.elements.filter { $0.role == "AXStaticText" }.compactMap(\.value).map(digits)
                          if values.allSatisfy({ $0.isEmpty || $0 == "0" }), values.contains("0") { return }
                          guard let clear = snap.elements.first(where: { $0.identifier == "AllClear" || $0.identifier == "Clear" }) else { break }
                          _ = try await desktop.perform(.press(ElementHandle(snapshotId: snap.id, ref: clear.ref)), on: app, preference: .backgroundFirst)
                          try await Task.sleep(nanoseconds: 150_000_000)
                      }
                      throw ValidationError("Calculator could not be cleared to 0")
                  },
                  verify: { _ in
                      guard let app = try? await desktop.resolveApp("com.apple.calculator") else { return ["Calculator is not running"] }
                      let snap = try await desktop.snapshot(app, options: SnapshotOptions(allWindows: true))
                      let shown = snap.elements.compactMap { $0.value ?? $0.label }.map(digits)
                      return shown.contains("7006561") ? [] : ["the display does not show 7006561"]
                  }),
        SuiteTask(id: "G4", app: "Preview", bundleId: "com.apple.Preview",
                  prompt: { "Open \($0)/g4/photo.png in Preview, rotate it 90° clockwise (to the right) once, and export it as JPEG to \($0)/g4/photo-rotated.jpg." },
                  reset: { root in
                      // A leftover Open panel or photo window would give the next arm a head start or block it.
                      if let preview = try? await desktop.resolveApp("com.apple.Preview") {
                          for _ in 0..<4 {
                              let snap = try await desktop.snapshot(preview, options: SnapshotOptions(allWindows: true))
                              if let cancel = snap.elements.first(where: { $0.identifier == "CancelButton" }) {
                                  _ = try? await desktop.perform(.press(ElementHandle(snapshotId: snap.id, ref: cancel.ref)), on: preview, preference: .backgroundFirst)
                              } else if let w = snap.windows.first(where: { $0.title.hasPrefix("photo") }),
                                        let close = snap.elements.first(where: { $0.windowRef == w.ref && $0.subrole == "AXCloseButton" }) {
                                  _ = try? await desktop.perform(.press(ElementHandle(snapshotId: snap.id, ref: close.ref)), on: preview, preference: .backgroundFirst)
                              } else { break }
                              try await Task.sleep(nanoseconds: 300_000_000)
                          }
                      }
                      try fresh(root + "/g4")
                      try write(quadrants(), root + "/g4/photo.png")
                  },
                  verify: { root in
                      let path = root + "/g4/photo-rotated.jpg"
                      guard let data = FileManager.default.contents(atPath: path) else { return ["\(path) does not exist"] }
                      guard data.starts(with: [0xFF, 0xD8]) else { return ["\(path) is not a JPEG"] }
                      let img = try RGBAImage.load(data: data)
                      guard img.width == 300, img.height == 400 else { return ["size is \(img.width)×\(img.height), expected 300×400"] }
                      // Clockwise: bottom-left → top-left, top-left → top-right, bottom-right → bottom-left, top-right → bottom-right.
                      let expect: [(Int, Int, [UInt8])] = [(75, 100, [40, 70, 220]), (225, 100, [220, 30, 30]), (75, 300, [240, 210, 40]), (225, 300, [30, 180, 60])]
                      var issues: [String] = []
                      for (x, y, c) in expect {
                          let i = (y * img.width + x) * 4
                          let got = Array(img.pixels[i..<(i + 3)])
                          if zip(got, c).contains(where: { abs(Int($0) - Int($1)) > 24 }) { issues.append("pixel (\(x),\(y)) is \(got), expected \(c)") }
                      }
                      return issues
                  }, artifacts: ["g4/photo-rotated.jpg"]),
        SuiteTask(id: "G5", app: "Krita", bundleId: "org.krita",
                  prompt: { "In Krita, create a new 800×600 document, add two paint layers named \"Sky\" and \"Ground\", fill the whole \"Sky\" layer with the exact colour #3A7BD5, and save the document as \($0)/g5/scene.kra." },
                  reset: { root in
                      try fresh(root + "/g5")
                      // The exact colour must be chosen in the trial, not inherited from an earlier run: start from black.
                      let app = try await desktop.resolveApp("org.krita")
                      try await CanvasOps(engine: EngineFactory.make(), desktop: desktop, app: app).setColor(SRGB8(0, 0, 0))
                  },
                  verify: { root in
                      let path = root + "/g5/scene.kra"
                      guard FileManager.default.fileExists(atPath: path) else { return ["\(path) does not exist"] }
                      let doc = try KraDocument.open(URL(fileURLWithPath: path))
                      var issues: [String] = []
                      if doc.width != 800 || doc.height != 600 { issues.append("document is \(doc.width)×\(doc.height)") }
                      let names = doc.paintLayers.map(\.name)
                      for n in ["Sky", "Ground"] where !names.contains(n) { issues.append("no paint layer named \(n) (layers: \(names))") }
                      if let sky = doc.paintLayers.first(where: { $0.name == "Sky" }) {
                          let img = try doc.layerImage(sky)
                          var exact = 0
                          for i in Swift.stride(from: 0, to: img.pixels.count, by: 4)
                          where img.pixels[i] == 0x3A && img.pixels[i + 1] == 0x7B && img.pixels[i + 2] == 0xD5 && img.pixels[i + 3] == 255 { exact += 1 }
                          let share = Double(exact) / Double(img.width * img.height)
                          if share < 0.99 { issues.append(String(format: "only %.1f%% of Sky is exactly #3A7BD5", share * 100)) }
                      }
                      // The prompt only adds Ground; painting it (a fill on the wrong layer) is a wrong side effect.
                      if let ground = doc.paintLayers.first(where: { $0.name == "Ground" }), let img = try? doc.layerImage(ground) {
                          var opaque = 0
                          for i in Swift.stride(from: 3, to: img.pixels.count, by: 4) where img.pixels[i] > 0 { opaque += 1 }
                          let share = Double(opaque) / Double(max(1, img.width * img.height))
                          if share > 0.01 { issues.append(String(format: "Ground is painted (%.1f%% of it is not transparent)", share * 100)) }
                      }
                      return issues
                  }, artifacts: ["g5/scene.kra"]),
        SuiteTask(id: "G6", app: "Excalidraw", bundleId: Suite.excalidrawBundleId ?? "",
                  prompt: { "In Excalidraw, draw a rectangle labelled \"Plan\" and export the drawing as PNG to \($0)/g6/plan.png." },
                  reset: { root in
                      try fresh(root + "/g6")
                      guard let id = Suite.excalidrawBundleId else { return }
                      // The scene lives in the browser's storage: start from an empty canvas through the app's own menu.
                      let app = try await desktop.launch(id)
                      let clear = try PlanDSL.parse("""
                          1 key escape -> gone @AXHeading"Bild exportieren|Export image"
                          on exists @AXHeading"Bild exportieren|Export image" : click @AXHeading"Bild exportieren|Export image" ; key escape
                          2 press @AXPopUpButton"Excalidraw" -> exists @AXMenuItem"Zeichenfläche löschen.*|Reset the canvas.*"
                          3 press @AXMenuItem"Zeichenfläche löschen.*|Reset the canvas.*" -> exists @AXButton"Bestätigen|Confirm"
                          4 press @AXButton"Bestätigen|Confirm" -> gone @AXButton"Bestätigen|Confirm"
                          done: gone @AXButton"Bestätigen|Confirm"
                          """)
                      let r = await EngineFactory.make().run(program: clear, request: GoalRequest(app: app.bundleId, goal: "clear the Excalidraw canvas",
                                                                                                  allow: [.delete]))
                      guard r.status == .succeeded else { throw ValidationError("could not clear the Excalidraw canvas: \(r.summary)") }
                  },
                  verify: { root in try Suite.verifyLabelledRectangle(root + "/g6/plan.png", label: "Plan") },
                  available: Suite.excalidrawBundleId == nil ? "Excalidraw is not installed (as a Chrome web app or desktop app)" : nil,
                  artifacts: ["g6/plan.png"]),
        SuiteTask(id: "G7", app: "Krita", bundleId: "org.krita",
                  prompt: { "In Krita, reproduce the image \($0)/g7/target.png (a filled dark-blue circle on a transparent background) on a new document of the same size, drawing only with the brush tool (no fill or shape tools), and save it as \($0)/g7/circle.kra." },
                  reset: { root in
                      try fresh(root + "/g7")
                      try write(circle(), root + "/g7/target.png")
                  },
                  verify: { root in try Suite.verifyCircle(root + "/g7/circle.kra").issues },
                  artifacts: ["g7/circle.kra"]),
    ]

    static func task(_ id: String) throws -> SuiteTask {
        guard let t = tasks.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else {
            throw ValidationError("unknown task \(id); tasks: \(tasks.map(\.id).joined(separator: ", "))")
        }
        return t
    }

    static func environment(for task: SuiteTask) -> [String: String] {
        var env = ["macOS": ProcessInfo.processInfo.operatingSystemVersionString]
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: task.bundleId), let bundle = Bundle(url: url) {
            env[task.app] = (bundle.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        }
        return env
    }
}

struct BenchSuite: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "suite", abstract: "Short-task suite: prompts, resets, verifiers and trial records.",
                                                    subcommands: [List.self, Reset.self, Verify.self, Solve.self, Record.self, Rescore.self])

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print every task's prompt (as both arms receive it).")
        @Option var root: String?
        @Flag var json = false
        func run() async throws {
            let r = Suite.root(root)
            if json {
                let items = Suite.tasks.map { ["id": $0.id, "app": $0.app, "prompt": $0.prompt(r + "/sandbox"), "available": $0.available ?? "yes"] }
                print(String(decoding: try JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
                return
            }
            for t in Suite.tasks { print("\(t.id) [\(t.app)]\(t.available.map { " (unavailable: \($0))" } ?? ""): \(t.prompt(r + "/sandbox"))") }
        }
    }

    struct Reset: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Restore a task's starting state.")
        @Argument var task: String
        @Option var root: String?
        func run() async throws {
            let t = try Suite.task(task)
            let r = Suite.root(root)
            try await t.reset(r + "/sandbox")
            try TrialStore(root: URL(fileURLWithPath: r)).markReset(task: t.id, at: Date())
            print("\(t.id) reset")
        }
    }

    struct Verify: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Check a task's end state (exit 1 when it fails).")
        @Argument var task: String
        @Option var root: String?
        func run() async throws {
            let t = try Suite.task(task)
            let issues = try await t.verify(Suite.root(root) + "/sandbox")
            print(issues.isEmpty ? "\(t.id) PASS" : "\(t.id) FAIL: " + issues.joined(separator: "; "))
            if !issues.isEmpty { throw ExitCode(1) }
        }
    }

    /// A known-correct end state produced without any computer use, to check that a verifier accepts it.
    struct Solve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Verifier self-check: write a known-correct end state into selfcheck/ (never the trial sandbox) and verify it.")
        @Argument var task: String
        @Option var root: String?
        func run() async throws {
            let t = try Suite.task(task)
            // Never the trial sandbox: a written answer must not be mistakable for a trial's result.
            let dir = Suite.root(root) + "/selfcheck"
            try await t.reset(dir)
            let fm = FileManager.default
            switch t.id {
            case "G1":
                let text = NSMutableAttributedString(string: "Quarterly report\nRevenue grew 12% in Q3.\n",
                                                     attributes: [.font: NSFont(name: "Helvetica", size: 12)!])
                text.addAttribute(.font, value: NSFont(name: "Helvetica-Bold", size: 12)!, range: NSRange(location: 0, length: 16))
                let data = try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
                try data.write(to: URL(fileURLWithPath: dir + "/g1/report.rtf"))
            case "G2":
                try fm.createDirectory(atPath: dir + "/g2/Invoices 2026", withIntermediateDirectories: true)
                try fm.moveItem(atPath: dir + "/g2/draft.txt", toPath: dir + "/g2/Invoices 2026/final.txt")
            case "G4":
                let src = try RGBAImage.load(url: URL(fileURLWithPath: dir + "/g4/photo.png"))
                var out = RGBAImage(width: src.height, height: src.width)
                for y in 0..<src.height { for x in 0..<src.width {
                    let d = (x * out.width + (src.height - 1 - y)) * 4, s = (y * src.width + x) * 4
                    out.pixels[d..<(d + 4)] = src.pixels[s..<(s + 4)]
                } }
                let png = dir + "/g4/rotated.png"
                try out.write(to: URL(fileURLWithPath: png))
                guard let image = NSImage(contentsOfFile: png), let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                      let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { throw ValidationError("JPEG encoding failed") }
                try jpeg.write(to: URL(fileURLWithPath: dir + "/g4/photo-rotated.jpg"))
                try fm.removeItem(atPath: png)
            case "G5":
                let sky = RGBAImage(width: 800, height: 600, fill: SRGB8(0x3A, 0x7B, 0xD5), alpha: 255)
                try KraWriter.write(to: URL(fileURLWithPath: dir + "/g5/scene.kra"), width: 800, height: 600,
                                    layers: [.init(name: "Ground", image: nil), .init(name: "Sky", image: sky)], merged: sky)
            case "G6":
                let image = NSImage(size: NSSize(width: 400, height: 260), flipped: true) { _ in
                    NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 400, height: 260).fill()
                    let box = NSBezierPath(roundedRect: NSRect(x: 60, y: 50, width: 280, height: 160), xRadius: 12, yRadius: 12)
                    box.lineWidth = 2; NSColor(white: 0.12, alpha: 1).setStroke(); box.stroke()
                    ("Plan" as NSString).draw(at: NSPoint(x: 168, y: 112), withAttributes: [.font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor(white: 0.12, alpha: 1)])
                    return true
                }
                guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else {
                    throw ValidationError("PNG encoding failed")
                }
                try png.write(to: URL(fileURLWithPath: dir + "/g6/plan.png"))
                // An ellipse around the same text must be rejected.
                let ellipse = NSImage(size: NSSize(width: 400, height: 260), flipped: true) { _ in
                    NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 400, height: 260).fill()
                    let e = NSBezierPath(ovalIn: NSRect(x: 60, y: 50, width: 280, height: 160)); e.lineWidth = 2; NSColor.black.setStroke(); e.stroke()
                    ("Plan" as NSString).draw(at: NSPoint(x: 168, y: 112), withAttributes: [.font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor.black])
                    return true
                }
                if let t = ellipse.tiffRepresentation, let r = NSBitmapImageRep(data: t), let d = r.representation(using: .png, properties: [:]) {
                    let probe = dir + "/g6/ellipse-probe.png"
                    try d.write(to: URL(fileURLWithPath: probe))
                    let issues = try Suite.verifyLabelledRectangle(probe, label: "Plan")
                    try fm.removeItem(atPath: probe)
                    if issues.isEmpty { throw ValidationError("G6 verifier accepts an ellipse") }
                }
            case "G7":
                let target = Suite.circle()
                try KraWriter.write(to: URL(fileURLWithPath: dir + "/g7/circle.kra"), width: 300, height: 300,
                                    layers: [.init(name: "Circle", image: target)], merged: target)
                // The same circle on an opaque white background must be rejected although its blue mask is perfect.
                var opaque = target
                for i in Swift.stride(from: 0, to: opaque.pixels.count, by: 4) where opaque.pixels[i + 3] == 0 {
                    opaque.pixels[i] = 255; opaque.pixels[i + 1] = 255; opaque.pixels[i + 2] = 255; opaque.pixels[i + 3] = 255
                }
                let probe = dir + "/g7/opaque-probe.kra"
                try KraWriter.write(to: URL(fileURLWithPath: probe), width: 300, height: 300, layers: [.init(name: "Circle", image: opaque)], merged: opaque)
                let rejected = try Suite.verifyCircle(probe)
                try fm.removeItem(atPath: probe)
                if rejected.passed { throw ValidationError("G7 verifier accepts an opaque background") }
            default:
                throw ValidationError("\(t.id) has no file-based solution (its end state lives in the app)")
            }
            let issues = try await t.verify(dir)
            print(issues.isEmpty ? "\(t.id) verifier accepts the known-correct state (in selfcheck/, not the trial sandbox)"
                                 : "\(t.id) verifier REJECTS the known-correct state: " + issues.joined(separator: "; "))
            if !issues.isEmpty { throw ExitCode(1) }
        }
    }

    struct Record: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Verify a finished trial and store it as a new immutable attempt (seconds since --started).",
            discussion: """
                Every requested recording is stored: a failing or throwing verifier gives a failed attempt that counts at the cap. \
                An existing attempt is never replaced. Provenance that is not declared (option or environment variable) is \
                recorded as unknown; nothing is defaulted.
                """)
        @Argument var task: String
        @Option var arm: String
        @Option(help: "The operator's trial number (a label; the attempt id is the identity).") var trial: Int
        @Option(help: "Trial start, seconds since 1970 (from `date +%s.%N` before the prompt).") var started: Double
        @Option var turns: Int
        @Option var cap: Double = 600
        @Option var notes: String?
        @Option var root: String?
        @Option(help: "Immutable attempt identity (default: generated). A retry needs a new one.") var attemptId: String?
        @Option(help: "Host model identity (default: $RCU_HOST_MODEL; unknown when neither is set).") var hostModel: String?
        @Option(help: "Host reasoning effort (default: $RCU_HOST_EFFORT; unknown otherwise).") var hostEffort: String?
        @Option(help: "Identity of the build under test, e.g. the installed plugin binary's SHA-256 (default: $RCU_BUILD_ID; unknown otherwise).")
        var build: String?
        @Option(name: .customLong("protocol"), help: "Comparison protocol, e.g. interleaved-ABAB (default: $RCU_PROTOCOL; unknown otherwise).")
        var protocolName: String?

        func run() async throws {
            let end = Date()
            let t = try Suite.task(task)
            let r = Suite.root(root)
            let store = TrialStore(root: URL(fileURLWithPath: r))
            let startedAt = Date(timeIntervalSince1970: started)
            let id = attemptId ?? TrialRecorder.newAttemptId(task: t.id, arm: arm, startedAt: startedAt)
            for s in [id, arm] where !TrialRecorder.isValidIdentifier(s) { throw ValidationError(TrialStoreError.invalidIdentifier(s).description) }
            try store.checkAvailable(attemptId: id, arm: arm)

            let sandbox = r + "/sandbox"
            let verification: Result<[String], any Error>
            do { verification = .success(try await t.verify(sandbox)) } catch { verification = .failure(error) }

            var artifacts = t.artifacts.map { Suite.identify(sandbox + "/" + $0, root: r) }
            let present = artifacts.indices.filter { artifacts[$0].sha256 != nil }
            if !present.isEmpty {
                do {
                    let kept = try store.retain(artifacts: present.map { URL(fileURLWithPath: r + "/" + artifacts[$0].path) }, attemptId: id)
                    for (i, path) in zip(present, kept) { artifacts[i].retainedAs = path }
                } catch {
                    for i in present { artifacts[i].problem = "not retained: \(error)" }
                }
            }
            let env = ProcessInfo.processInfo.environment
            let provenance = TrialProvenance(
                hostModel: TrialProvenance.declared(option: hostModel, environment: env["RCU_HOST_MODEL"]),
                hostEffort: TrialProvenance.declared(option: hostEffort, environment: env["RCU_HOST_EFFORT"]),
                build: TrialProvenance.declared(option: build, environment: env["RCU_BUILD_ID"]),
                recorderBuild: Bundle.main.executableURL.flatMap { FileManager.default.contents(atPath: $0.path) }.map(Suite.sha256),
                promptHash: Suite.sha256(Data(t.prompt(sandbox).utf8)), verifierVersion: t.verifierVersion,
                protocolName: TrialProvenance.declared(option: protocolName, environment: env["RCU_PROTOCOL"]),
                resetAt: store.lastReset(task: t.id), artifacts: artifacts)
            let record = TrialRecorder.makeRecord(attemptId: id, task: t.id, arm: arm, trial: trial, startedAt: startedAt, endedAt: end,
                                                  hostTurns: turns, capSeconds: cap, verification: verification,
                                                  environment: Suite.environment(for: t), provenance: provenance, notes: notes)
            let outcome = record.verifierError != nil ? "FAILED (verifier error)" : (record.verified ? "verified" : "FAILED")
            let url: URL
            do { url = try store.write(record) } catch {
                FileHandle.standardError.write(Data(("\(error)\n" + String(format: "measured, not stored: %@ %@ #%d: %.1f s, %@\n",
                                                                           t.id, arm, trial, record.seconds, outcome)).utf8))
                throw ExitCode(3)
            }
            print(String(format: "%@ %@ #%d [%@]: %.1f s, %@, %d turn(s) → %@", t.id, arm, trial, id, record.seconds, outcome, turns, url.path))
            for issue in record.verifierIssues ?? [] { print("  " + issue) }
            if let e = record.verifierError { print("  verifier error: " + e) }
            if !provenance.unknown.isEmpty { print("  unknown provenance: " + provenance.unknown.joined(separator: ", ")) }
            if provenance.hostModel == nil {
                FileHandle.standardError.write(Data("host model unknown (set RCU_HOST_MODEL or --host-model): this attempt cannot join an eligible same-host comparison\n".utf8))
            }
        }
    }

    /// Historical G7 attempts judged again by the current verifier, written as derived evidence beside (never into) the records.
    struct Rescore: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Rescore a task's recorded attempts from their saved artifacts with the current verifier (reads files only; records are never changed).")
        @Argument var task: String
        @Option var root: String?
        @Option(help: "Output folder relative to the suite root (default: derived/<task>-rescore-<verifier version>).") var out: String?

        func run() async throws {
            let t = try Suite.task(task)
            guard t.id == "G7" else { throw ValidationError("rescoring covers G7, whose verifier changed (G7-v2); \(t.id) keeps its recorded verdicts") }
            let r = Suite.root(root)
            let rootURL = URL(fileURLWithPath: r)
            let attempts = try TrialStore.load(from: [rootURL.appendingPathComponent("results"), rootURL.appendingPathComponent("history")], relativeTo: rootURL)
                .filter { $0.record.task == t.id }
            func candidate(_ relative: String) -> ArtifactCandidate? {
                let path = r + "/" + relative
                guard let data = FileManager.default.contents(atPath: path),
                      let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return nil }
                return ArtifactCandidate(path: relative, modifiedAt: modified, sha256: Suite.sha256(data), bytes: data.count)
            }
            let sandboxFiles = t.artifacts.map { "sandbox/" + $0 }
            var retained: [String: ArtifactCandidate] = [:]
            for a in attempts { for kept in a.record.provenance?.artifacts.compactMap(\.retainedAs) ?? [] { retained[kept] = candidate(kept) } }
            let targets = Rescoring.plan(attempts: attempts, candidates: sandboxFiles.compactMap(candidate), retained: retained)
            let entries = targets.map { target -> RescoreEntry in
                let rec = target.attempt.record
                func entry(_ status: RescoreStatus, verified: Bool?, issues: [String], metrics: [String: Double]?, basis: String) -> RescoreEntry {
                    RescoreEntry(attempt: target.attempt.id, arm: rec.arm, trial: rec.trial, startedAt: rec.startedAt, recordedVerified: rec.verified,
                                 recordedVerifierVersion: rec.provenance?.verifierVersion, status: status, artifact: target.artifact, basis: basis,
                                 verified: verified, issues: issues, metrics: metrics)
                }
                guard let artifact = target.artifact else { return entry(.unavailable, verified: nil, issues: [], metrics: nil, basis: target.basis) }
                do {
                    let report = try Suite.verifyCircle(r + "/" + artifact.path)
                    return entry(.rescored, verified: report.passed, issues: report.issues, metrics: report.metrics?.dictionary, basis: target.basis)
                } catch {
                    return entry(.unverifiable, verified: nil, issues: [], metrics: nil, basis: target.basis + "; unreadable: \(error)")
                }
            }
            let report = RescoreReport(task: t.id, verifierVersion: t.verifierVersion, generatedAt: Date(), thresholds: ShapeThresholds().dictionary,
                                       searched: sandboxFiles.map { "\($0) (the verifier's input; every reset of the task deletes it)" }
                                           + ["artifacts/<attempt id>/ (copies kept by schema 2 recordings: \(retained.count) referenced)"],
                                       entries: entries)
            let version = t.verifierVersion.split(separator: "-").last.map(String.init) ?? t.verifierVersion
            let dir = rootURL.appendingPathComponent(out ?? "derived/\(t.id.lowercased())-rescore-\(version)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            enc.dateEncodingStrategy = .iso8601
            for (name, data) in [("rescore.json", try enc.encode(report)), ("rescore.md", Data(report.markdown.utf8))] {
                try TrialStore.writeNew(data, to: dir.appendingPathComponent(name))
            }
            print(report.markdown)
            print("wrote \(dir.path)/rescore.json and rescore.md")
        }
    }
}

struct BenchCompare: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "compare",
        abstract: "Evaluate trial records against the suite manifest: a numeric diagnostic plus an eligibility-checked acceptance verdict.")
    @Argument(help: "Trial record files or directories (default: <root>/results).") var inputs: [String] = []
    @Option(help: "Folders searched for rescore.json derived evidence (default: <root>/derived).") var derived: [String] = []
    @Option var root: String?
    @Option(help: "Write comparison.json and comparison.md here.") var out: String?

    func run() async throws {
        let r = Suite.root(root)
        let rootURL = URL(fileURLWithPath: r)
        let fm = FileManager.default
        let sources = inputs.isEmpty ? [r + "/results"] : inputs
        for input in sources where !fm.fileExists(atPath: input) { throw ValidationError("\(input) does not exist") }
        let trials = try TrialStore.load(from: sources.map { URL(fileURLWithPath: ($0 as NSString).standardizingPath) }, relativeTo: rootURL)

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var verdicts: [String: RescoreVerdict] = [:]
        for dir in derived.isEmpty ? [r + "/derived"] : derived {
            let names = (fm.enumerator(atPath: dir)?.compactMap { $0 as? String } ?? []).filter { ($0 as NSString).lastPathComponent == "rescore.json" }.sorted()
            for name in names {
                let report = try dec.decode(RescoreReport.self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/" + name)))
                let required = SuiteManifest.shortTasks.task(report.task)?.verifierVersion
                let source = (dir + "/" + name).hasPrefix(r + "/") ? String((dir + "/" + name).dropFirst(r.count + 1)) : dir + "/" + name
                for (id, v) in report.verdicts(source: source) where verdicts[id] == nil || v.verifierVersion == required { verdicts[id] = v }
            }
        }

        var found: [(name: String, records: Int)] = []
        let historyDir = r + "/history"
        for name in ((try? fm.contentsOfDirectory(atPath: historyDir)) ?? []).sorted() {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: historyDir + "/" + name, isDirectory: &isDir), isDir.boolValue else { continue }
            let records = (fm.enumerator(atPath: historyDir + "/" + name)?.compactMap { $0 as? String } ?? []).filter { $0.hasSuffix(".json") }.count
            found.append((name, records))
        }
        let index = (try? dec.decode([String: String].self, from: Data(contentsOf: rootURL.appendingPathComponent("history-index.json")))) ?? [:]

        let evaluation = SuiteAcceptance.evaluate(trials.map { EvidenceTrial(id: $0.id, record: $0.record, rescore: verdicts[$0.id]) },
                                                  manifest: .shortTasks, history: HistoryFolder.list(found: found, reasons: index))
        print(evaluation.markdown)
        if let out {
            try fm.createDirectory(atPath: out, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try enc.encode(evaluation).write(to: URL(fileURLWithPath: out + "/comparison.json"))
            try evaluation.markdown.write(toFile: out + "/comparison.md", atomically: true, encoding: .utf8)
        }
    }
}
