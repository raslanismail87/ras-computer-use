import Foundation
import Testing
@testable import RCUCore
@testable import RCUServer

@Suite struct Wave44ServerAtlasTests {
    private func decodeArgs(_ json: String) -> [String: JSONValue] {
        (try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))).object!
    }

    private var setColorMacro: AtlasMacro {
        AtlasMacro(
            name: "set_color",
            params: ["hex"],
            paramTypes: ["hex": "hex"],
            bodyLines: [
                #"press @AXButton"Farbe…""#,
                #"set @AXTextField"Hex" "{hex}""#,
                #"press @AXButton"OK""#,
            ],
            anchors: [AtlasAnchor(identifier: "hexInput", role: "AXTextField", label: "Hex")]
        )
    }

    @Test func atlasMacroInjectionExpandsUseSetColorViaProgramAndJSONArgs() throws {
        let src = """
        use set_color("#ff0000")
        draw canvas "circle 50 50 30"
        """
        let call = try GoalArguments.act(program: src, app: "Krita", atlasMacros: [setColorMacro])
        #expect(call.program.steps.count == 4)
        #expect(call.program.steps[0].action == .press && call.program.steps[0].target?.label == "Farbe…")
        #expect(call.program.steps[1].action == .set && call.program.steps[1].target?.label == "Hex" && call.program.steps[1].text == "#ff0000")
        #expect(call.program.steps[2].action == .press && call.program.steps[2].target?.label == "OK")
        #expect(call.program.steps[3].action == .draw)
        #expect(call.program.exportedMacros.isEmpty, "injected atlas macros must not be re-exported as caller export defs")

        // JSON MCP overload also forwards atlasMacros and supports numbered `use`, inline `repeat`, and `{input}` args.
        let jsonCall = try GoalArguments.act(
            decodeArgs(##"{"app":"Krita","program":"1 click e1\n2 use set_color(\"{c}\")\nrepeat 2 : use set_color(\"#00ff00\")","inputs":{"c":"#123456"}}"##),
            atlasMacros: [setColorMacro]
        )
        let resolved = jsonCall.program.resolved(with: jsonCall.request.inputs)
        #expect(resolved.steps.count == 10)
        #expect(resolved.steps[2].text == "#123456")
        #expect(resolved.steps[5].text == "#00ff00")
        #expect(resolved.steps[8].text == "#00ff00")
    }

    @Test func callerDefAndExportDefShadowAtlasMacro() throws {
        let defShadow = """
        def set_color(hex)
        set @field"CustomHex" "{hex}"
        end
        use set_color("#ff0000")
        """
        let defCall = try GoalArguments.act(program: defShadow, app: "Krita", atlasMacros: [setColorMacro])
        #expect(defCall.program.steps.count == 1)
        #expect(defCall.program.steps[0].target?.label == "CustomHex")
        #expect(defCall.program.steps[0].text == "#ff0000")
        #expect(defCall.program.exportedMacros.isEmpty)

        let exportShadow = """
        export def set_color(hex)
        set @field"ExportedHex" "{hex}"
        end
        use set_color("#abcdef")
        """
        let exportCall = try GoalArguments.act(program: exportShadow, app: "Krita", atlasMacros: [setColorMacro])
        #expect(exportCall.program.steps.count == 1)
        #expect(exportCall.program.steps[0].target?.label == "ExportedHex")
        #expect(exportCall.program.steps[0].text == "#abcdef")
        #expect(exportCall.program.exportedMacros.count == 1)
        #expect(exportCall.program.exportedMacros[0].name == "set_color")

        let inlineShadow = """
        def set_color(hex) : set @field"InlineHex" "{hex}"
        use set_color("#112233")
        """
        let inlineCall = try GoalArguments.act(program: inlineShadow, app: "Krita", atlasMacros: [setColorMacro])
        #expect(inlineCall.program.steps.count == 1)
        #expect(inlineCall.program.steps[0].target?.label == "InlineHex")
        #expect(inlineCall.program.steps[0].text == "#112233")
    }

    @Test func callerLineNumbersAndSyntaxErrorsPreservedWithAtlasMacros() {
        func problem(_ src: String) -> String {
            do {
                _ = try GoalArguments.act(program: src, app: "Krita", atlasMacros: [setColorMacro])
                return ""
            } catch {
                return "\(error)"
            }
        }

        // Stray line keeps exact 1-based caller line number even when atlas macros are provided.
        let stray = """
        use set_color("#ff0000")
        click e1
        not a valid statement
        """
        let strayMsg = problem(stray)
        #expect(strayMsg.contains("line 3: not a step"), "\(strayMsg)")

        // Step syntax error before `use` retains its step position without being shifted by injected defs.
        let badStep = """
        1 click e1
        2 click
        use set_color("#ff0000")
        """
        let badStepMsg = problem(badStep)
        #expect(badStepMsg.contains("line '2 click'"), "\(badStepMsg)")

        // Unclosed caller block reports missing 'end' rather than colliding with an injected `def`.
        let unclosed = """
        repeat 2
        use set_color("#ff0000")
        """
        let unclosedMsg = problem(unclosed)
        #expect(unclosedMsg.contains("missing 'end'"), "\(unclosedMsg)")

        // Unadvertised macro still fails cleanly as unknown macro.
        let unknownMsg = problem(##"use nonexistent_macro("#ff0000")"##)
        #expect(unknownMsg.contains("unknown macro 'nonexistent_macro'"), "\(unknownMsg)")

        // Wrong argument count against an injected atlas macro reports exact arity mismatch.
        let arityMsg = problem(##"use set_color("#ff0000", "#00ff00")"##)
        #expect(arityMsg.contains("macro 'set_color' expects 1 argument(s), got 2"), "\(arityMsg)")
    }

    @Test func transitiveAtlasMacrosAndExternalMacroDetection() throws {
        let paintRed = AtlasMacro(
            name: "paint_red",
            params: [],
            bodyLines: [
                ##"use set_color("#ff0000")"##,
                #"click canvas@(0.5,0.5)"#,
            ]
        )
        let unused = AtlasMacro(
            name: "unused_macro",
            params: ["x"],
            bodyLines: [#"type "{x}""#]
        )

        // Transitive dependency `paint_red -> set_color` expands cleanly; unused/duplicate entries never interfere.
        let call = try GoalArguments.act(
            program: "use paint_red",
            app: "Krita",
            atlasMacros: [paintRed, setColorMacro, setColorMacro, unused]
        )
        #expect(call.program.steps.count == 4)
        #expect(call.program.steps[1].text == "#ff0000")
        #expect(call.program.steps[3].action == .click)

        // Quoted text, comments, and caller-defined macros must NOT trigger external atlas lookup.
        #expect(!GoalArguments.mayReferenceExternalMacro(##"1 type @field"Notes" "use set_color(\"#ff0000\")""##))
        #expect(!GoalArguments.mayReferenceExternalMacro("# use set_color(\"#ff0000\")\n1 click e1"))
        #expect(!GoalArguments.mayReferenceExternalMacro("def f(x) : type \"{x}\"\nuse f(\"hi\")"))
        #expect(GoalArguments.mayReferenceExternalMacro(##"use set_color("#ff0000")"##))
        #expect(GoalArguments.mayReferenceExternalMacro(##"2 use set_color("#ff0000")"##))
        #expect(GoalArguments.mayReferenceExternalMacro(##"repeat 2 : use set_color("#ff0000")"##))

        // `referencedApps` finds explicit app/launch targets while ignoring comments and placeholders.
        let multiApp = """
        # launch "Ignored"
        launch "Krita" -> window "."
        1 app "Safari"
        2 app "{dynamic}"
        3 app "Krita"
        """
        #expect(GoalArguments.referencedApps(in: multiApp) == ["Krita", "Safari"])
    }

    @Test func scrollSignAndSetGuidanceStayWithinServerCatalogBudgets() throws {
        let act = try #require(ToolCatalog.named("act"))
        #expect(act.description.contains("scroll [T] dy [dx] (dy<0 down, dy>0 up)"))
        #expect(act.description.contains("set=popups/sliders"))

        let always = ToolCatalog.all.filter(\.alwaysLoad)
        #expect(Set(always.map(\.name)) == ["look", "act"])

        let alwaysBytes = try JSONEncoder().encode(always.map(\.json))
        let alwaysChars = String(decoding: alwaysBytes, as: UTF8.self).count
        #expect(alwaysChars < 4_500, "always-loaded catalog must stay < 4,500 chars (got \(alwaysChars))")

        let allBytes = try JSONEncoder().encode(ToolCatalog.all.map(\.json))
        let allChars = String(decoding: allBytes, as: UTF8.self).count
        #expect(allChars < 6_800, "full tool catalog must stay < 6,800 chars (got \(allChars))")
    }
}
