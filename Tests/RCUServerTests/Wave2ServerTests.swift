import Foundation
import Testing
@testable import RCUCore
@testable import RCUServer

@Suite struct Wave2ServerTests {
    private func decodeArgs(_ json: String) -> [String: JSONValue] {
        (try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))).object!
    }

    // MARK: - Tool Catalog & Schema Validation

    @Test func alwaysLoadRemainsStrictlyLookAndActWithinBudget() throws {
        let always = ToolCatalog.all.filter(\.alwaysLoad)
        let deferred = ToolCatalog.all.filter { !$0.alwaysLoad }
        #expect(Set(always.map(\.name)) == ["look", "act"])
        #expect(Set(deferred.map(\.name)) == ["do", "ask", "decompose_image", "job"])

        let alwaysBytes = try JSONEncoder().encode(always.map(\.json))
        let alwaysChars = String(decoding: alwaysBytes, as: UTF8.self).count
        #expect(alwaysChars < 4_500, "always-loaded catalog must stay < 4,500 chars (got \(alwaysChars))")

        let allBytes = try JSONEncoder().encode(ToolCatalog.all.map(\.json))
        let allChars = String(decoding: allBytes, as: UTF8.self).count
        #expect(allChars < 6_800, "full tool catalog must stay < 6,800 chars (got \(allChars))")

        let actProps = try #require(ToolCatalog.named("act")?.inputSchema["properties"]?.object)
        #expect(actProps["image"]?["oneOf"]?.array?.count == 2)
        #expect(actProps["image_roi"]?["type"] == "string")

        let lookProps = try #require(ToolCatalog.named("look")?.inputSchema["properties"]?.object)
        #expect(lookProps["canvas_rect"]?["type"] == "string")
        #expect(lookProps["zoom"]?["enum"] == [2, 4])
        #expect(lookProps["probe"]?["type"] == "array")
        #expect(lookProps["topology"]?["oneOf"]?.array?.count == 2)
        let overlays = lookProps["overlay"]?["enum"]?.array?.compactMap(\.string) ?? []
        #expect(overlays.contains("canvas") && overlays.contains("canvas+grid"))
    }

    // MARK: - act image & image_roi Parsing

    @Test func actImageParsesBooleansEnumsAndInvalidFallback() throws {
        let cases: [(JSONValue?, ImageMode, Bool)] = [
            (nil, .none, false),
            (.bool(true), .full, true),
            (.bool(false), .none, false),
            (.string("none"), .none, false),
            (.string("full"), .full, true),
            (.string("diff"), .diff, true),
            (.string("canvas"), .canvas, true),
            (.string("roi"), .roi, true),
            (.string("DIFF"), .diff, true),
            (.string("bogus"), .none, false),
            (.number(42), .none, false),
        ]

        for (raw, expectedMode, expectedBool) in cases {
            #expect(GoalArguments.parseImageMode(raw) == expectedMode)
            var dict: [String: JSONValue] = ["program": "1 key cmd+n"]
            if let raw { dict["image"] = raw }
            let parsed = try GoalArguments.act(dict)
            #expect(parsed.imageMode == expectedMode)
            #expect(parsed.image == expectedBool)
        }

        // Schema validation accepts bool + all 5 strings and rejects invalid modes.
        for valid in [
            #"{"program":"1 key a","image":true}"#,
            #"{"program":"1 key a","image":false}"#,
            #"{"program":"1 key a","image":"none"}"#,
            #"{"program":"1 key a","image":"full"}"#,
            #"{"program":"1 key a","image":"diff"}"#,
            #"{"program":"1 key a","image":"canvas"}"#,
            #"{"program":"1 key a","image":"roi","image_roi":"canvas:0.1,0.2,0.5,0.4"}"#,
        ] {
            #expect(ToolCatalog.invalidArgument("act", decodeArgs(valid)) == nil, "\(valid)")
        }
        #expect(ToolCatalog.invalidArgument("act", decodeArgs(#"{"program":"1 key a","image":"bogus"}"#))?.contains("must be one of") == true)
        #expect(ToolCatalog.invalidArgument("act", decodeArgs(#"{"program":"1 key a","image":42}"#)) != nil)
    }

    @Test func actImageROIParsesCanvasAndWindowRects() throws {
        let canvasCall = try GoalArguments.act(decodeArgs(#"{"program":"1 key a","image":"roi","image_roi":"canvas:0.1,0.2,0.5,0.4"}"#))
        #expect(canvasCall.imageMode == .roi)
        #expect(canvasCall.imageROI == ToolCatalog.RegionSpec(rect: ScreenRect(x: 0.1, y: 0.2, width: 0.5, height: 0.4), inCanvas: true))

        let windowCall = try GoalArguments.act(decodeArgs(#"{"program":"1 key a","image_roi":"0.2,0.3,0.4,0.5"}"#))
        #expect(windowCall.imageMode == .roi, "omitting `image` while passing `image_roi` defaults to .roi")
        #expect(windowCall.imageROI == ToolCatalog.RegionSpec(rect: ScreenRect(x: 0.2, y: 0.3, width: 0.4, height: 0.5), inCanvas: false))

        let disabledCall = try GoalArguments.act(decodeArgs(#"{"program":"1 key a","image":false,"image_roi":"0.2,0.3,0.4,0.5"}"#))
        #expect(disabledCall.imageMode == .none, "explicit `image: false` wins over `image_roi`")

        #expect(ToolCatalog.invalidArgument("act", decodeArgs(#"{"program":"1 key a","image_roi":"canvas:0.8,0.8,0.5,0.5"}"#))?.contains("`image_roi`") == true)
        #expect(ToolCatalog.invalidArgument("act", decodeArgs(#"{"program":"1 key a","image_roi":"bad"}"#))?.contains("`image_roi`") == true)
        #expect(throws: GoalArguments.Problem.self) {
            _ = try GoalArguments.act(decodeArgs(#"{"program":"1 key a","image_roi":"0,0,0,0.5"}"#))
        }
    }

    // MARK: - look Wave 2 Options Parsing

    @Test func lookOptionsParsesRegionZoomProbeTopologyAndCanvasRect() throws {
        let raw = decodeArgs(#"""
        {
            "overlay": "canvas+grid",
            "region": "canvas:0.25,0.20,0.50,0.40",
            "canvas_rect": "0.10,0.08,0.80,0.84",
            "zoom": 4,
            "probe": ["canvas@(0.5,0.2)", "w1@(0.3,0.4,0.1,0.1)", "canvas@(0.1,0.2,0.3,0.4)"],
            "topology": {"gap_px": 10, "preview_fill": "canvas@(0.42,0.55)"}
        }
        """#)
        #expect(ToolCatalog.invalidArgument("look", raw) == nil)

        let opts = try GoalArguments.lookOptions(raw)
        #expect(opts.region == ToolCatalog.RegionSpec(rect: ScreenRect(x: 0.25, y: 0.20, width: 0.50, height: 0.40), inCanvas: true))
        #expect(opts.canvasRect == ScreenRect(x: 0.10, y: 0.08, width: 0.80, height: 0.84))
        #expect(opts.zoom == 4)
        #expect(opts.probes.count == 3)
        #expect(opts.probes[0].space == .canvas && opts.probes[0].isPoint && opts.probes[0].point == ScreenPoint(x: 0.5, y: 0.2))
        #expect(opts.probes[1].space == .window && opts.probes[1].windowRef == "w1" && !opts.probes[1].isPoint
                && opts.probes[1].rect == ScreenRect(x: 0.3, y: 0.4, width: 0.1, height: 0.1))
        #expect(opts.probes[2].space == .canvas && !opts.probes[2].isPoint
                && opts.probes[2].rect == ScreenRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))
        #expect(opts.topology?.gapPx == 10)
        #expect(opts.topology?.previewFill?.space == .canvas && opts.topology?.previewFill?.point == ScreenPoint(x: 0.42, y: 0.55))

        // Boolean topology shorthand
        let boolTrue = try GoalArguments.lookOptions(decodeArgs(#"{"topology":true,"zoom":2}"#))
        #expect(boolTrue.topology == GoalArguments.TopologyRequest(gapPx: 6, previewFill: nil))
        #expect(boolTrue.zoom == 2)

        let boolFalse = try GoalArguments.lookOptions(decodeArgs(#"{"topology":false}"#))
        #expect(boolFalse.topology == nil)
    }

    @Test func lookSchemaRejectsInvalidWave2Arguments() {
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"zoom":3}"#))?.contains("`zoom`") == true)
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"zoom":"2"}"#))?.contains("`zoom`") == true)
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"canvas_rect":"canvas:0.1,0.1,0.5,0.5"}"#))?.contains("`canvas_rect`") == true)
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"region":"canvas:0.9,0.9,0.5,0.5"}"#))?.contains("`region`") == true)
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"probe":["bad@(0.5,0.5)"]}"#))?.contains("`probe`") == true)
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"probe":["canvas@(1.5,0.5)"]}"#))?.contains("`probe`") == true)
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"topology":{"gap_px":0}}"#))?.contains("gap_px") == true)
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"topology":{"gap_px":99}}"#))?.contains("gap_px") == true)
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"topology":{"unknown":1}}"#))?.contains("unknown") == true)
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"topology":{"preview_fill":"nope"}}"#))?.contains("preview_fill") == true)
        #expect(ToolCatalog.invalidArgument("look", decodeArgs(#"{"topology":"yes"}"#)) != nil)
    }

    // MARK: - GoalPresentation Wave 2 Formatting

    @Test func presentationFormatsVisualDiffAndOmitsZeroChangeImage() throws {
        let base = GoalResult(status: .completed, summary: "all 1 step(s) ran",
                              steps: [StepRecord(id: 1, description: "draw canvas \"line 0 0 100 100\"", outcome: "ok", mode: .foreground, ms: 42)],
                              timing: Timing(), app: "Krita")
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])

        // 0% change -> omit image (0 vision tokens) and preserve structured visual_diff.
        let zeroDiff = VisualDiffSummary(changedFraction: 0.0, changedPixels: 0, meanDeltaE: 0.0, omittedImage: true, cropped: false)
        let omittedResult = GoalPresentation.toolResult(base, image: jpeg, visualDiff: zeroDiff)
        #expect(omittedResult.content.count == 1, "omittedImage must drop the JPEG payload")
        #expect(omittedResult.text.contains("visual_diff: 0.0% (0 px, dE=0.0)"))
        #expect(omittedResult.text.contains("[image omitted]"))
        let structuredDiff = try #require(omittedResult.structured?["visual_diff"]?.object)
        #expect(structuredDiff["omitted_image"] == true)
        #expect(structuredDiff["changed_pixels"] == 0)

        // Non-zero cropped diff -> attach JPEG, include 1-line summary, clear structuredContent.
        let changedDiff = VisualDiffSummary(
            changedFraction: 0.014,
            changedPixels: 1_240,
            meanDeltaE: 41.2,
            windowBox: ScreenRect(x: 0.30, y: 0.25, width: 0.20, height: 0.15),
            canvasBox: ScreenRect(x: 0.26, y: 0.23, width: 0.26, height: 0.15),
            omittedImage: false,
            cropped: true
        )
        let croppedResult = GoalPresentation.toolResult(base, image: jpeg, visualDiff: changedDiff)
        #expect(croppedResult.content.count == 2)
        #expect(croppedResult.text.contains("visual_diff: 1.4% (1240 px, dE=41.2)"))
        #expect(croppedResult.text.contains("canvas=(0.26,0.23,0.26,0.15)"))
        #expect(croppedResult.text.contains("[cropped]"))
        #expect(croppedResult.structured == nil, "results with images omit structuredContent")
    }

    @Test func presentationFormatsProbeTopologyAndZoomHeader() {
        let probes = [
            ColorProbeResult(hex: "#E8C3A0", r: 232, g: 195, b: 160, labL: 81.4, labA: 8.2, labB: 21.5,
                             stddev: 1.3, palette: ["#E8C3A0", "#FFFFFF"], location: "canvas@(0.5,0.2)"),
        ]
        let probeLines = GoalPresentation.probeLines(probes)
        #expect(probeLines.count == 1)
        #expect(probeLines[0].contains("probe: canvas@(0.5,0.2) #E8C3A0"))
        #expect(probeLines[0].contains("Lab(81.4,8.2,21.5)"))
        #expect(probeLines[0].contains("sd=1.3"))
        #expect(probeLines[0].contains("palette=[#E8C3A0,#FFFFFF]"))

        let topo = CanvasTopologyResult(
            regions: [
                CanvasRegion(id: "r1", normalizedRect: ScreenRect(x: 0.10, y: 0.20, width: 0.30, height: 0.25),
                             interiorSeed: ScreenPoint(x: 0.25, y: 0.325), clearancePx: 18, areaFraction: 0.062, avgRGB: "#FFFFFF"),
            ],
            gaps: [
                CanvasGap(id: "g1", point: ScreenPoint(x: 0.482, y: 0.614), widthPx: 4,
                          repair: "line 478 611 486 617", leaksTo: "exterior"),
            ],
            previewEnclosed: false,
            previewLeaksTo: "exterior",
            previewAreaFraction: 0.72,
            previewSeed: ScreenPoint(x: 0.42, y: 0.55),
            previewGapIds: ["g1"]
        )
        let topoLines = GoalPresentation.topologyLines(topo)
        #expect(topoLines.contains { $0.contains("r1 seed=canvas@(0.250,0.325)") && $0.contains("clear=18px") })
        #expect(topoLines.contains { $0.hasPrefix("gaps: ") && $0.contains("g1@canvas@(0.482,0.614)") && $0.contains("width=4px") && $0.contains("repair=\"line 478 611 486 617\"") })
        #expect(topoLines.contains { $0.hasPrefix("preview_fill: ") && $0.contains("enclosed=false") && $0.contains("leaks_to=exterior") && $0.contains("gaps=[g1]") })

        let closedTopo = CanvasTopologyResult(
            regions: [CanvasRegion(id: "r1", normalizedRect: ScreenRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4),
                                   interiorSeed: ScreenPoint(x: 0.4, y: 0.4), clearancePx: 24, areaFraction: 0.16)],
            gaps: [],
            previewEnclosed: true,
            previewAreaFraction: 0.16
        )
        #expect(GoalPresentation.topologyLines(closedTopo).contains("gaps: none"))

        let header = GoalPresentation.zoomRegionHeader(
            windowRect: ScreenRect(x: 0.2, y: 0.25, width: 0.3, height: 0.3),
            canvasRect: ScreenRect(x: 0.1, y: 0.15, width: 0.5, height: 0.5),
            zoom: 4
        )
        #expect(header == "crop: zoom=4x canvas=(0.100,0.150,0.500,0.500) win=(0.200,0.250,0.300,0.300) coords=unzoomed")
    }
}
