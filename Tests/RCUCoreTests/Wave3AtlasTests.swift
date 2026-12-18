import Foundation
import Testing
@testable import RCUCore

@Suite struct Wave3AtlasTests {
    private func makeTempDir() -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rcu-atlas-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    private func makeSnapshot(elements: [UIElement], windowFrame: ScreenRect = ScreenRect(x: 0, y: 0, width: 1000, height: 800),
                              unanswered: Bool = false) -> Snapshot {
        let app = AppRef(name: "Krita", bundleId: "org.kde.krita", pid: 777)
        let win = WindowInfo(ref: "w1", title: "Canvas", role: "AXWindow", frame: windowFrame, isMain: true, isFocused: true, windowId: 101)
        return Snapshot(id: 1, app: app, windows: [win], elements: elements, focusedRef: nil, truncated: false, unanswered: unanswered, durationMs: 4)
    }

    @Test func atlasDiskSaveLoadAndAdvertise() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let atlas = AppAtlas(directory: dir)
        let bundleId = "org.kde.krita"

        atlas.recordEdge(AtlasEdge(
            fromStateSig: "canvas_main",
            triggerAction: "press",
            triggerLabel: "Farbe…",
            revealedControls: [
                AtlasControl(role: "AXTextField", identifier: "hexInput", label: "Hex", container: "Color Dialog"),
                AtlasControl(role: "AXButton", identifier: "okBtn", label: "OK", container: "Color Dialog"),
            ]
        ), for: bundleId)
        atlas.recordEdge(AtlasEdge(
            fromStateSig: "canvas_main",
            triggerAction: "press",
            triggerLabel: "Ebenen",
            revealedControls: [
                AtlasControl(role: "AXOutline", identifier: "layersTree", label: "Layers", container: "Layers Dock"),
            ]
        ), for: bundleId)
        atlas.recordMacro(AtlasMacro(
            name: "set_color",
            params: ["hex"],
            paramTypes: ["hex": "hex"],
            bodyLines: ["press @AXButton\"Farbe…\"", "set @AXTextField\"Hex\" \"{hex}\"", "press @AXButton\"OK\""],
            anchors: [AtlasAnchor(identifier: "hexInput", role: "AXTextField", label: "Hex", container: "Color Dialog")]
        ), for: bundleId)
        atlas.recordMacro(AtlasMacro(
            name: "export_png",
            params: ["path"],
            paramTypes: ["path": "path"],
            bodyLines: ["menu \"File › Export…\"", "set @AXTextField\"Save As\" \"{path}\"", "press @AXButton\"Export\""]
        ), for: bundleId)

        // Reload from a brand-new AppAtlas instance pointing at the same directory.
        let reloaded = AppAtlas(directory: dir)
        let rec = reloaded.load(for: bundleId)
        #expect(rec.edges.count == 2)
        #expect(rec.macros.count == 2)
        #expect(rec.macros.contains { $0.name == "set_color" && $0.params == ["hex"] })

        let hint = reloaded.advertise(for: bundleId)
        #expect(hint != nil)
        #expect(hint!.contains("atlas macros:"))
        #expect(hint!.contains("set_color(hex)"))
        #expect(hint!.contains("export_png(path)"))
        #expect(hint!.contains("panels:"))
        #expect(hint!.contains("\"Farbe…\""))
        #expect(hint!.contains("\"Ebenen\""))
        #expect(hint!.count <= 220)
    }

    @Test func atlasPrivacyStrictSanitizationPreventsLeaks() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let atlas = AppAtlas(directory: dir)
        let bundleId = "com.example.editor"

        // Attempt to persist PII, file paths, document titles, emails, URLs, and delivery-mode quirks.
        atlas.recordEdge(AtlasEdge(
            fromStateSig: "doc_/Users/alice/Secrets.txt",
            triggerAction: "click",
            triggerLabel: "/Users/alice/Documents/TaxReturn2026.pdf",
            revealedControls: [
                AtlasControl(role: "AXTextField", identifier: "backgroundDrawDrop_field", label: "alice@example.com", container: "Budget.xlsx"),
            ]
        ), for: bundleId)

        atlas.recordEdge(AtlasEdge(
            fromStateSig: "editor_main",
            triggerAction: "press",
            triggerLabel: "Inspector",
            revealedControls: [
                AtlasControl(role: "AXTextField", identifier: "fontSizeField", label: "Font Size", container: "Inspector"),
                AtlasControl(role: "AXStaticText", identifier: nil, label: "Untitled — Edited", container: "Main"),
                AtlasControl(role: "AXTextField", identifier: nil, label: "https://internal.corp/secret?token=abc", container: "Inspector"),
            ]
        ), for: bundleId)

        // A macro containing a forbidden internal delivery-mode note is rejected ENTIRELY (never partially dropped).
        atlas.recordMacro(AtlasMacro(
            name: "save_doc_tainted",
            params: ["path"],
            paramTypes: ["path": "path"],
            bodyLines: [
                "open \"/Users/alice/Desktop/private_notes.txt\"",
                "type \"My secret diary entry for alice@example.com\"",
                "press @AXButton\"Save\" in \"TaxReturn2026.pdf\"",
                "note backgroundDrawDrop deliveryMode=foreground"
            ],
            anchors: [
                AtlasAnchor(identifier: "saveBtn", role: "AXButton", label: "Save", container: "Save Sheet"),
                AtlasAnchor(identifier: nil, role: "AXWindow", label: "Report_2026.docx", container: nil),
            ]
        ), for: bundleId)

        // A clean macro without forbidden lines is preserved with sensitive path/email/doc-title literals scrubbed.
        atlas.recordMacro(AtlasMacro(
            name: "save_doc",
            params: ["path"],
            paramTypes: ["path": "path"],
            bodyLines: [
                "open \"/Users/alice/Desktop/private_notes.txt\"",
                "type \"My secret diary entry for alice@example.com\"",
                "press @AXButton\"Save\" in \"TaxReturn2026.pdf\""
            ],
            anchors: [
                AtlasAnchor(identifier: "saveBtn", role: "AXButton", label: "Save", container: "Save Sheet"),
                AtlasAnchor(identifier: nil, role: "AXWindow", label: "Report_2026.docx", container: nil),
            ]
        ), for: bundleId)

        let fileURL = URL(fileURLWithPath: dir).appendingPathComponent("com.example.editor.json")
        let rawJSON = try String(contentsOf: fileURL, encoding: .utf8)

        // None of the sensitive strings may appear anywhere in the persisted JSON.
        let forbidden = [
            "/Users/alice",
            "TaxReturn2026.pdf",
            "alice@example.com",
            "Budget.xlsx",
            "Untitled — Edited",
            "https://internal.corp",
            "private_notes.txt",
            "secret diary",
            "Report_2026.docx",
            "backgroundDrawDrop",
            "deliveryMode",
        ]
        for secret in forbidden {
            #expect(!rawJSON.contains(secret), "Forbidden string leaked into atlas JSON: \(secret)")
        }

        // Structural metadata that IS safe remains intact; tainted macro was dropped as a whole.
        #expect(!rawJSON.contains("save_doc_tainted"))
        #expect(rawJSON.contains("Inspector"))
        #expect(rawJSON.contains("fontSizeField"))
        #expect(rawJSON.contains("\"save_doc\""))
        #expect(rawJSON.contains("{path}"))
    }

    @Test func exportDefPromotionRespectsVerificationGate() {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let atlas = AppAtlas(directory: dir)
        let desktop = FakeDesktop()
        let engine = TaskEngine(desktop: desktop, planner: nil)
        let bundleId = "org.kde.krita"

        let exported = [
            ExportedMacro(
                name: "brush_size",
                params: ["px"],
                paramTypes: ["px": "px"],
                bodyLines: ["set @AXSlider\"Size\" \"{px}\""],
                anchors: [AtlasAnchor(identifier: "brushSizeSlider", role: "AXSlider", label: "Size")]
            ),
        ]

        // Unverified run MUST be refused strictly.
        let unverifiedCount = engine.promoteExportedDefs(exported, bundleId: bundleId, verified: false, atlas: atlas)
        #expect(unverifiedCount == 0)
        #expect(atlas.macros(for: bundleId).isEmpty)

        // Unverified transition MUST also be refused.
        engine.recordVerifiedTransition(
            fromStateSig: "main",
            triggerAction: "press",
            triggerLabel: "Brush Settings",
            revealedControls: [AtlasControl(role: "AXSlider", label: "Size")],
            bundleId: bundleId,
            verified: false,
            atlas: atlas
        )
        #expect(atlas.edges(for: bundleId).isEmpty)

        // Verified run promotes cleanly.
        let verifiedCount = engine.promoteExportedDefs(exported, bundleId: bundleId, verified: true, atlas: atlas)
        #expect(verifiedCount == 1)
        #expect(atlas.macros(for: bundleId).count == 1)
        #expect(atlas.macros(for: bundleId).first?.name == "brush_size")

        engine.recordVerifiedTransition(
            fromStateSig: "main",
            triggerAction: "press",
            triggerLabel: "Brush Settings",
            revealedControls: [AtlasControl(role: "AXSlider", label: "Size")],
            bundleId: bundleId,
            verified: true,
            atlas: atlas
        )
        #expect(atlas.edges(for: bundleId).count == 1)
    }

    @Test func dialogEnvelopeMiningParameterizesHexAndNumbers() {
        let colorSteps: [Step] = [
            Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Color"), expect: .windowAppears("Color")),
            Step(id: 2, action: .set, target: Target(role: "AXTextField", label: "Hex"), text: "#FF44AA"),
            Step(id: 3, action: .set, target: Target(role: "AXTextField", label: "Brush Size"), text: "24 px"),
            Step(id: 4, action: .set, target: Target(role: "AXTextField", label: "Opacity"), text: "85"),
            Step(id: 5, action: .press, target: Target(role: "AXButton", label: "OK"), expect: .windowGone("Color")),
        ]

        let unverifiedEpisode = AppAtlas.Episode(
            goal: "act",
            appKey: "org.kde.krita",
            steps: colorSteps,
            verified: false
        )
        #expect(AppAtlas.mineDialogMacros(from: [unverifiedEpisode]).isEmpty)

        let verifiedEpisode = AppAtlas.Episode(
            goal: "act",
            appKey: "org.kde.krita",
            steps: colorSteps,
            fingerprints: [
                2: Fingerprint(role: "AXTextField", names: ["Hex"], identifier: "hexField"),
            ],
            verified: true
        )
        let mined = AppAtlas.mineDialogMacros(from: [verifiedEpisode])
        #expect(mined.count == 1)

        let macro = mined[0]
        #expect(macro.params == ["hex", "px", "n"])
        #expect(macro.paramTypes["hex"] == "hex")
        #expect(macro.paramTypes["px"] == "px")
        #expect(macro.paramTypes["n"] == "number")
        let joinedBody = macro.bodyLines.joined(separator: "\n")
        #expect(joinedBody.contains("{hex}"))
        #expect(joinedBody.contains("{px}"))
        #expect(joinedBody.contains("{n}"))
        #expect(!joinedBody.contains("#FF44AA"))
        #expect(macro.anchors.contains { $0.identifier == "hexField" && $0.role == "AXTextField" })
    }

    @Test func fourTierAtlasAnchorResolutionAndAmbiguityRefusal() {
        let panelA = UIElement(ref: "e1", role: "AXGroup", title: "Fill Panel", frame: ScreenRect(x: 0, y: 0, width: 300, height: 300), windowRef: "w1")
        let panelB = UIElement(ref: "e2", role: "AXGroup", title: "Stroke Panel", frame: ScreenRect(x: 400, y: 0, width: 300, height: 300), windowRef: "w1")
        let btnA = UIElement(ref: "e3", role: "AXButton", title: "Apply", identifier: "fillApplyBtn", frame: ScreenRect(x: 100, y: 100, width: 80, height: 30), parentRef: "e1", windowRef: "w1")
        let btnB = UIElement(ref: "e4", role: "AXButton", title: "Apply", identifier: "strokeApplyBtn", frame: ScreenRect(x: 500, y: 100, width: 80, height: 30), parentRef: "e2", windowRef: "w1")
        let iconBtn = UIElement(ref: "e5", role: "AXButton", title: nil, identifier: nil, frame: ScreenRect(x: 800, y: 400, width: 40, height: 40), windowRef: "w1")
        let snap = makeSnapshot(elements: [panelA, panelB, btnA, btnB, iconBtn])

        // Tier 1: AXIdentifier
        let tier1 = AtlasAnchor(identifier: "strokeApplyBtn", role: "AXButton", label: "Apply", container: "Stroke Panel")
        #expect(tier1.resolve(in: snap)?.ref == "e4")

        // Tier 2: role + label + container disambiguates two "Apply" buttons
        let tier2 = AtlasAnchor(identifier: nil, role: "AXButton", label: "Apply", container: "Fill Panel")
        #expect(tier2.resolve(in: snap)?.ref == "e3")

        // Ambiguity refusal: role + label without container matches both e3 & e4 -> MUST return nil!
        let ambiguous = AtlasAnchor(identifier: nil, role: "AXButton", label: "Apply", container: nil)
        #expect(ambiguous.resolve(in: snap) == nil)

        // Tier 4: normalized landmark within 5% (iconBtn center is (820, 420) in 1000x800 => (0.82, 0.525))
        let tier4Hit = AtlasAnchor(identifier: nil, role: "AXButton", label: nil, container: nil, normalizedPoint: ScreenPoint(x: 0.83, y: 0.53))
        #expect(tier4Hit.resolve(in: snap)?.ref == "e5")

        // Outside 5% tolerance -> nil
        let tier4Miss = AtlasAnchor(identifier: nil, role: "AXButton", label: nil, container: nil, normalizedPoint: ScreenPoint(x: 0.95, y: 0.95))
        #expect(tier4Miss.resolve(in: snap) == nil)

        // Unanswered snapshot -> nil
        let unansweredSnap = makeSnapshot(elements: [btnA], unanswered: true)
        #expect(tier1.resolve(in: unansweredSnap) == nil)
    }

    @Test func observationRendererAppendsAtlasHintWhenPresent() {
        let btn = UIElement(ref: "e1", role: "AXButton", title: "Fill", frame: ScreenRect(x: 20, y: 20, width: 60, height: 24), windowRef: "w1")
        let snap = makeSnapshot(elements: [btn])
        let renderer = ObservationRenderer.compact()

        let withoutHint = renderer.render(snap)
        #expect(!withoutHint.contains("atlas macros:"))

        let hint = "atlas macros: set_color(hex) · export_png(path) | panels: \"Farbe…\", \"Ebenen\""
        let withHint = renderer.render(snap, atlasHint: hint)
        #expect(withHint.contains(hint))
    }

    @Test func behaviorNarrativeDistillsCompactTimeline() {
        let steps = [
            StepRecord(id: 1, description: "click e12 \"Fill\"", outcome: "ok (focused Fill)", ms: 18),
            StepRecord(id: 2, description: "draw canvas \"M 10 10 L 50 50; M 20 20 L 60 60; M 30 30 L 70 70\"", outcome: "ok", ms: 240),
        ]
        let diff = VisualDiffSummary(changedFraction: 0.082, changedPixels: 6560, meanDeltaE: 14.3)

        let narrative = BehaviorNarrative.distill(steps: steps, visualDiff: diff, outcome: "succeeded")
        #expect(narrative.contains("1. click e12 \"Fill\" -> focus=Fill"))
        #expect(narrative.contains("2. draw canvas (3 strokes) -> changed=8.2% (dE=14.3)"))
        #expect(narrative.contains("outcome=succeeded"))
        #expect(narrative.split(separator: "\n").count <= 5)

        // Truncated DSL descriptions use `strokeCount` when recorded, and never fabricate `(1 stroke)` when absent.
        let truncatedDesc = "draw canvas \"M 10 10 C 20 20 30 30 40 40 C 50 50 60 60 70 70… (1420 characters)\""
        let withCount = BehaviorNarrative.distill(
            steps: [StepRecord(id: 1, description: truncatedDesc, outcome: "ok", ms: 400, strokeCount: 14)],
            outcome: "completed"
        )
        #expect(withCount.contains("1. draw canvas (14 strokes) -> ok"))
        let withoutCount = BehaviorNarrative.distill(
            steps: [StepRecord(id: 1, description: truncatedDesc, outcome: "ok", ms: 400)],
            outcome: "completed"
        )
        #expect(!withoutCount.contains("(1 stroke)"))

        // Empty steps still produce a crisp outcome line.
        let emptyNarrative = BehaviorNarrative.distill(steps: [], visualDiff: nil, outcome: "completed")
        #expect(emptyNarrative == "outcome=completed")
    }
}
