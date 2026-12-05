import Foundation
import Testing
@testable import RCUCore

@Suite struct RCU3DslObsTests {

    // MARK: - ObsV3 Compact Renderer & ObservationDiff

    @Test func compactRendererPrunesChromeOffscreenCombosAndPacksPalettes() {
        let win = WindowInfo(ref: "w1", title: "Canvas App", role: "AXWindow",
                             frame: ScreenRect(x: 0, y: 33, width: 1200, height: 800), isMain: true, isFocused: true)
        var elements: [UIElement] = []
        // Title bar controls (should be pruned in compact mode)
        var closeBtn = el("e1", "AXButton", nil, frame: ScreenRect(x: 8, y: 41, width: 16, height: 16))
        closeBtn.subrole = "AXCloseButton"
        var minBtn = el("e2", "AXButton", nil, frame: ScreenRect(x: 31, y: 41, width: 16, height: 16))
        minBtn.subrole = "AXMinimizeButton"
        let titleTxt = el("e3", "AXStaticText", nil, value: "Canvas App", frame: ScreenRect(x: 80, y: 40, width: 200, height: 18))
        // Scrollbar (should be pruned)
        let sbar = el("e4", "AXScrollBar", nil, value: "0.2", frame: ScreenRect(x: 1180, y: 100, width: 16, height: 600))
        // Closed combobox with 5 popup options (should collapse to (+5 opts) and exclude option refs from ShownStates)
        let combo = el("e5", "AXComboBox", "Normal", frame: ScreenRect(x: 900, y: 120, width: 140, height: 24))
        elements += [closeBtn, minBtn, titleTxt, sbar, combo]
        for k in 0..<5 {
            var opt = el("e\(6 + k)", "AXStaticText", "Mode \(k)", frame: ScreenRect(x: 0, y: Double(k * 20), width: 120, height: 20))
            opt.parentRef = "e5"
            elements.append(opt)
        }
        // 6 checkboxes forming an inline palette
        for k in 0..<6 {
            let chk = el("e\(20 + k)", "AXCheckBox", "Tool \(k)", value: k == 2 ? "1" : "0",
                         frame: ScreenRect(x: 10, y: Double(100 + k * 28), width: 26, height: 26))
            elements.append(chk)
        }
        // Off-screen non-focused button (should collapse into [+1 offscreen] and NOT enter ShownStates)
        let off = el("e30", "AXButton", "Hidden Docker", frame: ScreenRect(x: -500, y: -500, width: 40, height: 24))
        // Unnamed interactive button (must keep frame for spatial grounding)
        let unnamed = el("e31", "AXButton", nil, frame: ScreenRect(x: 500, y: 60, width: 24, height: 24))
        // Canvas surface (must keep frame)
        let canvas = UIElement(ref: "e32", role: "AXGroup", frame: ScreenRect(x: 100, y: 100, width: 800, height: 600),
                               actions: [], depth: 1, windowRef: "w1")
        elements += [off, unnamed, canvas]

        let snap = Snapshot(id: 1, app: AppRef(name: "DrawApp", bundleId: "com.example.draw", pid: 77, toolkit: "qt"),
                            windows: [win], elements: elements, focusedRef: nil, truncated: false, durationMs: 1)

        let verbose = ObservationRenderer().rendered(snap)
        let compact = ObservationRenderer.compact().rendered(snap)

        #expect(compact.text.count < verbose.text.count / 2, "compact should be >2x smaller than verbose: \(compact.text.count) vs \(verbose.text.count)")
        // Chrome & scrollbars pruned
        #expect(!compact.text.contains("CloseButton") && !compact.text.contains("MinimizeButton"))
        #expect(!compact.text.contains("AXScrollBar") && !compact.text.contains(" sbar "))
        #expect(!compact.refs.contains("e1") && !compact.refs.contains("e4"))
        // Combo collapsed & popup refs excluded from ShownStates
        #expect(compact.text.contains("e5 combo \"Normal\" (+5 opts)"), "\(compact.text)")
        #expect(compact.refs.contains("e5") && !compact.refs.contains("e6") && !compact.refs.contains("e10"))
        // `under: "e5"` expands combo options on demand
        let expanded = ObservationRenderer.compact().rendered(snap, under: "e5")
        #expect(expanded.text.contains("Mode 0") && expanded.refs.contains("e6"))
        // Inline palette packing keeps all 6 tool refs clickable & resolves via mention/PlanScore
        #expect(compact.text.contains("chk:") && compact.text.contains("e22*\"Tool 2\""), "\(compact.text)")
        for k in 0..<6 { #expect(compact.refs.contains("e\(20 + k)")) }
        #expect(ObservationRenderer.mention(of: "e22", in: compact.text) == "e22*\"Tool 2\"")
        #expect(PlanScore.role(of: "e22", in: compact.text) == "AXCheckBox")
        #expect(PlanScore.label(of: "e22", in: compact.text) == "Tool 2")
        // Off-screen collapsed & excluded from ShownStates
        #expect(compact.text.contains("[+1 offscreen; use find/scroll_to]"), "\(compact.text)")
        #expect(!compact.refs.contains("e30"))
        // Unnamed button and canvas keep their frames
        #expect(compact.text.contains("e31 btn @500,60 24×24"), "\(compact.text)")
        #expect(compact.text.contains("e32 grp @100,100 800×600 [canvas]"), "\(compact.text)")
        #expect(PlanScore.frame(of: "e32", in: compact.text) == ScreenRect(x: 100, y: 100, width: 800, height: 600))
    }

    @Test func compactMenuGroupsByParentAndOmitsCurrentDisabled() {
        let win = WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 600, height: 400), isMain: true, isFocused: true)
        let snap = Snapshot(id: 1, app: AppRef(name: "Editor", bundleId: "com.example.ed", pid: 10), windows: [win],
                            elements: [el("e1", "AXButton", "Save")], focusedRef: nil, truncated: false, durationMs: 1)
        let menu = [
            MenuCommand(path: ["File", "New"], enabled: true, shortcut: "cmd+n"),
            MenuCommand(path: ["File", "Open…"], enabled: true, shortcut: "cmd+o"),
            MenuCommand(path: ["File", "Revert"], enabled: false, shortcut: nil),
            MenuCommand(path: ["File", "Delete"], enabled: false, shortcut: "cmd+backspace"),
            MenuCommand(path: ["Edit", "Copy"], enabled: true, shortcut: "cmd+c"),
        ]
        let cur = ObservationRenderer.compact().render(snap, menu: menu, menuState: .current)
        #expect(cur.contains("File: New (⌘n) | Open… (⌘o)"), "\(cur)")
        #expect(cur.contains("Edit: Copy (⌘c)"), "\(cur)")
        #expect(!cur.contains("Revert") && !cur.contains("Delete"))
        #expect(cur.contains("(+2 disabled omitted)"), "\(cur)")

        let stale = ObservationRenderer.compact().render(snap, menu: menu, menuState: .stale)
        #expect(stale.contains("Revert✗") && stale.contains("bg; states may be stale"), "\(stale)")
    }

    @Test func compactDiffFormatsValueArrowsAndAdditionsCleanly() throws {
        let win = WindowInfo(ref: "w1", title: "Form", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 600, height: 400), isMain: true, isFocused: true)
        let app = AppRef(name: "FormApp", bundleId: "com.example.form", pid: 11)
        let before = Snapshot(id: 1, app: app, windows: [win],
                              elements: [el("e1", "AXTextField", "Name", value: "Alice")], focusedRef: "e1", truncated: false, durationMs: 1)
        let after = Snapshot(id: 2, app: app, windows: [win],
                             elements: [el("e1", "AXTextField", "Name", value: "Bob"), el("e2", "AXButton", "Submit")],
                             focusedRef: "e1", truncated: false, durationMs: 1)
        let report = try #require(ObservationDiff.report(from: before, to: after, renderer: .compact()))
        #expect(report.text.contains("~ e1 field \"Name\" \"Alice\"→\"Bob\""), "\(report.text)")
        #expect(report.text.contains("+ e2 btn \"Submit\""), "\(report.text)")
        #expect(report.refs.contains("e1") && report.refs.contains("e2"))

        let same = try #require(ObservationDiff.report(from: before, to: before, renderer: .compact()))
        #expect(same.unchanged && same.text == "no change")
    }

    // MARK: - PlanDSL 3.0 Compile-Time Expansion & Safety

    @Test func repeatUnrollsInlineAndRangeWithArithmetic() throws {
        let prog = try PlanDSL.parse("""
        repeat 3 : key tab ; type "0"
        repeat 1..3 step 1 as {k}
          click @field"Row {k}"
          type "{=k*10}"
        end
        """)
        #expect(prog.steps.count == 12)
        #expect(prog.steps[0].action == .key && prog.steps[0].text == "tab")
        #expect(prog.steps[1].action == .type && prog.steps[1].text == "0")
        #expect(prog.steps[6].target?.role == "AXTextField" && prog.steps[6].target?.label == "Row 1")
        #expect(prog.steps[7].text == "10")
        #expect(prog.steps[10].target?.label == "Row 3")
        #expect(prog.steps[11].text == "30")
        #expect(prog.steps.map(\.id) == Array(1...12))
    }

    @Test func foreachUnrollsTsvCsvInlineListAndTuplesAndSealsBraces() throws {
        let tsv = "Name\tEmail\nAda\tada@ex.com\nGrace\tgrace@ex.com\n"
        let pTsv = try PlanDSL.parse("""
        foreach {name, email} in {rows}
          set @field"Name" "{name}"
          set @field"Email" "{email}"
          press @btn"Add"
        end
        """, inputs: ["rows": tsv])
        #expect(pTsv.steps.count == 6)
        #expect(pTsv.steps[0].text == "Ada" && pTsv.steps[1].text == "ada@ex.com")
        #expect(pTsv.steps[3].text == "Grace" && pTsv.steps[4].text == "grace@ex.com")

        // CSV with quoted comma + literal braces that must NOT fail invalidExpressions or double-expand
        let csv = "Item,Note\n\"A, B\",\"CODE-{=bad_expr}\"\n\"C\",\"Price {Item}\"\n"
        let pCsv = try PlanDSL.parse("""
        foreach {item, note} in {rows}
          type "{item}: {note}"
        end
        """, inputs: ["rows": csv])
        #expect(pCsv.steps.count == 2)
        #expect(pCsv.steps[0].text == "A, B: CODE-{=bad_expr}")
        #expect(pCsv.steps[1].text == "C: Price {Item}")

        // Inline string list + inline tuple list for canvas point batching
        let pInline = try PlanDSL.parse("""
        foreach {lbl} in ["Bold", "Italic"] : press @chk"{lbl}"
        foreach {x, y} in [(0.2, 0.3), (0.8, 0.7)] : click e1@({x},{y})
        """)
        #expect(pInline.steps.count == 4)
        #expect(pInline.steps[0].target?.role == "AXCheckBox" && pInline.steps[0].target?.label == "Bold")
        #expect(pInline.steps[1].target?.label == "Italic")
        #expect(pInline.steps[2].target?.relative == ScreenPoint(x: 0.2, y: 0.3))
        #expect(pInline.steps[3].target?.relative == ScreenPoint(x: 0.8, y: 0.7))
    }

    @Test func macrosExpandUpToMaxDepthAndRejectRecursion() throws {
        let ok = try PlanDSL.parse("""
        def leaf(v) : type "{v}\t"
        def pair(a, b)
          use leaf("{a}")
          use leaf("{b}")
        end
        use pair("One", "Two")
        """)
        #expect(ok.steps.count == 2)
        #expect(ok.steps[0].text == "One\t" && ok.steps[1].text == "Two\t")

        // Recursion rejected
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            def loop(x)
              use loop("{x}")
            end
            use loop("a")
            """)
        }

        // Depth > maxMacroDepth (2) rejected
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            def m1 : key tab
            def m2 : use m1
            def m3 : use m2
            use m3
            """)
        }
    }

    @Test func expansionEnforcesCapsTaintAndSafetyGateOnUnrolledSteps() throws {
        // Repeat cap > 100 rejected
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("repeat 101 : key tab")
        }
        // Expanded step cap > 500 rejected
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            repeat 50
              repeat 11 : key tab
            end
            """)
        }
        // Tainted read variable banned from repeat count, foreach source, and macro args
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            read e1 -> {n}
            repeat {n} : key tab
            """)
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            read e1 -> {rows}
            foreach {x} in {rows} : type "{x}"
            """)
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            def emit(v) : type "{v}"
            read e1 -> {secret}
            use emit("{secret}")
            """)
        }
        // SafetyGate classifies concrete unrolled steps from foreach
        let risky = try PlanDSL.parse(#"foreach {cmd} in ["Save", "Delete"] : press @btn"{cmd}""#)
        let gate = SafetyGate()
        let app = AppRef(name: "Notes", bundleId: "com.apple.Notes", pid: 1)
        let d0 = gate.classify(step: risky.steps[0], elementNames: [risky.steps[0].target?.label ?? ""], dialogText: nil, app: app)
        let d1 = gate.classify(step: risky.steps[1], elementNames: [risky.steps[1].target?.label ?? ""], dialogText: nil, app: app)
        #expect(d0 == nil)
        #expect(d1?.risk == .delete)
    }

    @Test func shortRoleAliasesAndNumberedPreserveDirectives() throws {
        let src = """
        repeat 2 : press @btn"Next"
        press @sheet
        set @field"Title" "Hello"
        """
        #expect(PlanDSL.numbered(src) == src)
        let prog = try PlanDSL.parse(src)
        #expect(prog.steps.count == 4)
        #expect(prog.steps[0].target?.role == "AXButton")
        #expect(prog.steps[2].target?.role == "AXSheet")
        #expect(prog.steps[3].target?.role == "AXTextField")
    }

    // MARK: - StrokeGeometry Shape Primitives & Bounds

    @Test func strokeGeometryParsesAllShapePrimitivesAndComputesBounds() throws {
        let scene = "rect 10 20 40 30; rect 55 20 30 30 r=5; circle 50 50 20; ellipse 50 50 30 15; line 0 0 100 100; arrow 10 80 90 80 head=8; poly 50 50 25 6; star 50 50 30 12 5; grid 0 0 80 60 4 3; hatch 10 10 40 40 10 angle=45"
        try StrokeGeometry.validate(scene)
        let frame = ScreenRect(x: 100, y: 100, width: 400, height: 400)
        let strokes = try StrokeGeometry.strokes(scene, in: frame, options: StrokeGeometry.Options())
        // 1 (rect) + 1 (rrect) + 1 (circle) + 1 (ellipse) + 1 (line) + 2 (arrow) + 1 (poly) + 1 (star) + 9 (grid 4x3) + >=5 (hatch)
        #expect(strokes.count >= 22, "got \(strokes.count) strokes")

        let rectBounds = try #require(StrokeGeometry.bounds(of: "rect 10 20 40 30"))
        #expect(abs(rectBounds.x - 10) < 0.01 && abs(rectBounds.y - 20) < 0.01)
        #expect(abs(rectBounds.width - 40) < 0.01 && abs(rectBounds.height - 30) < 0.01)

        let circleBounds = try #require(StrokeGeometry.bounds(of: "circle 50 50 20"))
        #expect(abs(circleBounds.x - 30) < 0.1 && abs(circleBounds.width - 40) < 0.1 && abs(circleBounds.height - 40) < 0.1)

        // PlanScore.spans understands shape primitives
        let drawProg = try PlanDSL.parse(#"1 draw e1 "rect 0 0 50 25" box=0,0,100,100"#)
        let obs = "app: Paint\nwindow w1 \"Doc\" focused @0,0 500×500\n e1 grp @0,0 400×400 [canvas]"
        #expect(PlanScore.spans(drawProg, size: ["200", "100"], observation: obs))

        // Invalid shape arguments rejected at PlanDSL admission
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(#"1 draw e1 "circle 50 50 -5""#)
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(#"1 draw e1 "hatch 0 0 100 100 0.1""#)
        }
    }

    @Test func unbracedForEachAndVertexListPolyParseCleanly() throws {
        let tsv = "r\titem\tqty\n1\tApples\t4\n2\tPears\t7\n"
        let prog = try PlanDSL.parse("""
        foreach r,item,qty in {rows}
          type "{r}: {item}={qty}"
        end
        repeat 1..2 as k : key tab
        """, inputs: ["rows": tsv])
        #expect(prog.steps.count == 4)
        #expect(prog.steps[0].text == "1: Apples=4" && prog.steps[1].text == "2: Pears=7")
        #expect(prog.steps[2].action == .key && prog.steps[3].action == .key)

        // Vertex-list `poly` and `polygon` auto-close and compute exact bounds
        let tri = "poly 10,80 50,10 90,80"
        let quad = "polygon 0 0 40 0 40 20 0 20"
        try StrokeGeometry.validate(tri)
        try StrokeGeometry.validate(quad)
        let triStrokes = try StrokeGeometry.strokes(tri, in: ScreenRect(x: 0, y: 0, width: 100, height: 100), options: StrokeGeometry.Options(maxSpeed: 1e9))
        #expect(triStrokes.count == 1)
        #expect(triStrokes[0].points.first == ScreenPoint(x: 10, y: 80) && triStrokes[0].points.last == ScreenPoint(x: 10, y: 80))
        #expect(triStrokes[0].points.count == 4)
        let b = try #require(StrokeGeometry.bounds(of: tri))
        #expect(abs(b.x - 10) < 0.01 && abs(b.y - 10) < 0.01 && abs(b.width - 80) < 0.01 && abs(b.height - 70) < 0.01)
    }

    @Test func straightStrideMultiplierCutsStraightPointsWhilePreservingCornersAndCurves() throws {
        let frame = ScreenRect(x: 0, y: 0, width: 1000, height: 1000)
        var fast = StrokeGeometry.Options()
        fast.straightStrideMultiplier = StrokeGeometry.fastStraightStrideMultiplier
        let normalSquare = try #require(try StrokeGeometry.strokes("rect 10 10 80 80", in: frame, options: StrokeGeometry.Options()).first)
        let fastSquare = try #require(try StrokeGeometry.strokes("rect 10 10 80 80", in: frame, options: fast).first)
        #expect(fastSquare.points.count < normalSquare.points.count / 2, "fast straight stride should cut points >2x: \(fastSquare.points.count) vs \(normalSquare.points.count)")
        for corner in [ScreenPoint(x: 100, y: 100), ScreenPoint(x: 900, y: 100), ScreenPoint(x: 900, y: 900), ScreenPoint(x: 100, y: 900)] {
            #expect(fastSquare.points.contains(corner), "sharp corner \(corner) must remain exact")
        }
        // Curves retain exact tolerance & point sampling
        let normalCircle = try #require(try StrokeGeometry.strokes("circle 50 50 40", in: frame, options: StrokeGeometry.Options()).first)
        let fastCircle = try #require(try StrokeGeometry.strokes("circle 50 50 40", in: frame, options: fast).first)
        #expect(fastCircle.points.count == normalCircle.points.count, "curved segments must keep identical tolerance sampling")
    }

    @Test func compactRendererOutputsActionableCanvasScene() {
        let win = WindowInfo(ref: "w1", title: "Canvas", role: "AXWindow",
                             frame: ScreenRect(x: 0, y: 33, width: 1000, height: 800), isMain: true, isFocused: true, windowId: 77)
        let snap = Snapshot(id: 1, app: AppRef(name: "Paint", bundleId: "com.example.paint", pid: 77),
                            windows: [win], elements: [el("e1", "AXButton", "Brush")], focusedRef: nil, truncated: false, durationMs: 1)
        let scene = CanvasScene(
            windowId: 77, windowFrame: win.frame,
            viewport: ScreenRect(x: 0.05, y: 0.10, width: 0.85, height: 0.85),
            backgroundRGB: "#FFFFFF",
            inkBounds: ScreenRect(x: 0.20, y: 0.25, width: 0.30, height: 0.35),
            openSpaces: [ScreenRect(x: 0.55, y: 0.15, width: 0.30, height: 0.70)],
            regions: [
                CanvasRegion(id: "r1", bounds: ScreenRect(x: 0.20, y: 0.25, width: 0.30, height: 0.35),
                             areaFraction: 0.12, interiorSeed: ScreenPoint(x: 0.28, y: 0.42), avgRGB: "#D9480F",
                             vertices: [ScreenPoint(x: 0.20, y: 0.25), ScreenPoint(x: 0.50, y: 0.25), ScreenPoint(x: 0.50, y: 0.60)]),
            ],
            durationMs: 38
        )
        let out = ObservationRenderer.compact().render(snap, canvas: scene)
        #expect(out.contains("canvas (w1): viewport (0.05,0.10,0.85,0.85) bg=#FFFFFF ink=(0.20,0.25,0.30,0.35)"), "\(out)")
        #expect(out.contains("open: (0.55,0.15,0.30,0.70)"), "\(out)")
        #expect(out.contains("r1 seed=w1@(0.28,0.42) box=(0.20,0.25,0.30,0.35) area=12% #D9480F"), "\(out)")
    }

    @Test func numericSanitizedTaintedReadExpressionsAllowedOnlyInSafeDataSinks() throws {
        // Explicit `:number` arithmetic over `read` vars is allowed in safe data sinks (`type`, `set`, `value`, `file contains`).
        let ok = try PlanDSL.parse("""
        1 read e1 -> {a}
        2 read e2 -> {b}
        3 type e3 "Total: {={a:number} + {b:number}}" -> contains e3 "{={a:number} + {b:number}}"
        done: file "/tmp/receipt.txt" contains "{={a:number} + {b:number}}"
        """)
        #expect(ok.steps.count == 3)

        // Raw `{={a}+1}` without `:number` remains strictly rejected.
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            1 read e1 -> {a}
            2 type e2 "{={a}+1}"
            """)
        }
        // `:number` remains strictly rejected in control sinks (`key`, file path, `repeat`).
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            1 read e1 -> {a}
            2 key "{={a:number}+1}"
            """)
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("""
            1 read e1 -> {a}
            done: file "/tmp/{={a:number}+1}.txt"
            """)
        }
    }

    @Test func trailingColonAndInlineColonWorkOnForEachRepeatAndDefHeaders() throws {
        let tsv = "item\tqty\nOak\t2\nPine\t5\n"
        let prog = try PlanDSL.parse("""
        def emit(x):
          type "{x}"
        end
        foreach {item, qty} in {rows}:
          use emit("{item}={qty}")
        end
        repeat 2:
          key tab
        end
        repeat 2: key return
        foreach {lbl} in ["A", "B"]: press @btn"{lbl}"
        """, inputs: ["rows": tsv])
        #expect(prog.steps.count == 8)
        #expect(prog.steps[0].text == "Oak=2" && prog.steps[1].text == "Pine=5")
        #expect(prog.steps[2].text == "tab" && prog.steps[3].text == "tab")
        #expect(prog.steps[4].text == "return" && prog.steps[5].text == "return")
        #expect(prog.steps[6].target?.label == "A" && prog.steps[7].target?.label == "B")

        // Also allow trailing ` :` with space before colon on block headers
        let spaced = try PlanDSL.parse("""
        foreach {item, qty} in {rows} :
          type "{item}"
        end
        """, inputs: ["rows": tsv])
        #expect(spaced.steps.count == 2 && spaced.steps[0].text == "Oak" && spaced.steps[1].text == "Pine")
    }
}
