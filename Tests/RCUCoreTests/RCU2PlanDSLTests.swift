import Foundation
import Testing
@testable import RCUCore

@Suite struct RCU2PlanDSLTests {
    // MARK: - Guarded conditionals (`if`)

    @Test func parsesConditionalSingleAndMultipleBranchSteps() throws {
        let single = try PlanDSL.parse(#"1 if exists @AXSheet : click @AXButton"OK""#)
        #expect(single.steps.count == 1)
        let s = single.steps[0]
        #expect(s.action == .conditional)
        #expect(s.guardCondition == .exists(Target(role: "AXSheet")))
        #expect(s.branchSteps?.count == 1)
        #expect(s.branchSteps?[0].action == .click)
        #expect(s.branchSteps?[0].target == Target(role: "AXButton", label: "OK"))

        let multi = try PlanDSL.parse(
            #"1 if !exists @AXButton"Bold" and exists @AXWindow"Inspector" or ocr_contains "Format" : click e1 ; type "Hi" ; key return"#
        )
        let guardCond = try #require(multi.steps[0].guardCondition)
        if case .any(let disjuncts) = guardCond {
            #expect(disjuncts.count == 2)
            if case .all(let conjuncts) = disjuncts[0] {
                #expect(conjuncts.count == 2)
                #expect(conjuncts[0] == .not(.exists(Target(role: "AXButton", label: "Bold"))))
            } else {
                Issue.record("expected `and` to bind tighter than `or`, got \(disjuncts[0])")
            }
            #expect(disjuncts[1] == .ocrContains(nil, "Format"))
        } else {
            Issue.record("expected top-level `.any` disjunction, got \(guardCond)")
        }
        #expect(multi.steps[0].branchSteps?.map(\.action) == [.click, .type, .key])
    }

    @Test func rejectsUnsafeOrNestedConditionals() {
        // `!` rejected on `check` and `changed`
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(#"1 if !check "is ready" : click e1"#)
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(#"1 if !changed window : click e1"#)
        }
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(#"1 key return -> !changed"#)
        }
        // Non-deterministic `check` rejected as `if` guard
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(#"1 if check "modal visible" : key escape"#)
        }
        // Nested `if` rejected
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(#"1 if exists e1 : if exists e2 : click e2"#)
        }
        // `keydown` / `keyup` rejected inside `if` branch
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(#"1 if exists e1 : keydown shift ; click e1 ; keyup shift"#)
        }
        // More than 6 branch steps rejected
        let seven = (1...7).map { "click e\($0)" }.joined(separator: " ; ")
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("1 if exists e1 : \(seven)")
        }
    }

    // MARK: - Target & menu fallbacks (`|`)

    @Test func parsesTargetFallbacksOutsideQuotesAndPreservesRegexPipeInsideQuotes() throws {
        let fallback = try PlanDSL.parse(#"1 click @AXButton"Save" | @AXButton"Export" | e12"#)
        let target = try #require(fallback.steps[0].target)
        #expect(target.role == "AXButton" && target.label == "Save")
        #expect(target.fallbacks == [Target(role: "AXButton", label: "Export"), Target(ref: "e12")])

        let regex = try PlanDSL.parse(#"1 click @AXButton"Save|Sichern""#)
        let regexTarget = try #require(regex.steps[0].target)
        #expect(regexTarget.role == "AXButton" && regexTarget.label == "Save|Sichern")
        #expect(regexTarget.fallbacks.isEmpty)

        // Up to 4 alternatives allowed; 5 rejected
        _ = try PlanDSL.parse("1 click e1 | e2 | e3 | e4")
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("1 click e1 | e2 | e3 | e4 | e5")
        }
    }

    @Test func parsesMenuFallbacks() throws {
        let p = try PlanDSL.parse(#"1 menu "File › Save As…" | "Datei › Sichern unter…" | "File › Export""#)
        let s = p.steps[0]
        #expect(s.action == .menu)
        #expect(s.menu == ["File", "Save As…"])
        #expect(s.menuFallbacks == [["Datei", "Sichern unter…"], ["File", "Export"]])
    }

    // MARK: - Target scopes (`inside`, spatial, ordinal, table cell)

    @Test func parsesInsideSpatialOrdinalAndCellScopes() throws {
        let inside = try PlanDSL.parse(#"1 click @AXButton"OK" inside @AXSheet"#)
        #expect(inside.steps[0].target?.scope == .inside(Target(role: "AXSheet")))

        for relation in SpatialRelation.allCases {
            let p = try PlanDSL.parse(#"1 click @AXTextField \#(relation.rawValue) @AXStaticText"Width""#)
            #expect(p.steps[0].target?.scope == .spatial(relation, Target(role: "AXStaticText", label: "Width")))
        }

        let first = try PlanDSL.parse(#"1 click @AXButton"Edit" #1"#)
        #expect(first.steps[0].target?.scope == .ordinal(1))
        let last = try PlanDSL.parse(#"1 click @AXButton"Edit" #-1"#)
        #expect(last.steps[0].target?.scope == .ordinal(-1))
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse(#"1 click @AXButton"Edit" #0"#)
        }

        let a1 = try PlanDSL.parse(#"1 click @AXTable[B2]"#)
        if case .cell(let row, let col)? = a1.steps[0].target?.scope {
            #expect(row != nil || col != nil)
        } else {
            Issue.record("expected .cell scope for [B2], got \(String(describing: a1.steps[0].target?.scope))")
        }

        let named = try PlanDSL.parse(#"1 click @AXTable[row="North", col="Sales"]"#)
        #expect(named.steps[0].target?.scope == .cell(row: "North", col: "Sales"))
    }

    // MARK: - `scroll_to`, `app`, `read` & taint static rules

    @Test func parsesScrollToAndAppSwitchAndForbidsHeldKeysAcrossApp() throws {
        let scroll = try PlanDSL.parse(#"1 scroll_to @AXRow"Item 150" in @AXScrollArea within 5000ms"#)
        #expect(scroll.steps[0].action == .scrollTo)
        #expect(scroll.steps[0].target == Target(role: "AXRow", label: "Item 150"))
        #expect(scroll.steps[0].to == Target(role: "AXScrollArea"))
        #expect(scroll.steps[0].timeoutMs == 5000)

        let sw = try PlanDSL.parse(#"1 app "Notes""#)
        #expect(sw.steps[0].action == .app)
        #expect(sw.steps[0].text == "Notes")

        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("1 keydown shift\n2 app \"Notes\"\n3 keyup shift")
        }
    }

    @Test func enforcesTaintRulesForReadVariables() throws {
        let ok = try PlanDSL.parse("""
        1 read e5 -> {code}
        2 type e6 "{code}" -> value e6 "{code}"
        3 paste "{code}" -> contains @AXTable "{code}"
        4 set e7 "{code}"
        """)
        #expect(ok.steps[0].action == .read)
        #expect(ok.steps[0].target == Target(ref: "e5"))
        #expect(ok.steps[0].text == "code")

        let forbiddenSinkPrograms = [
            "1 read e5 -> {code}\n2 key {code}",
            "1 read e5 -> {code}\n2 key cmd+{code}",
            #"1 read e5 -> {code}"# + "\n" + #"2 menu "File › {code}""#,
            #"1 read e5 -> {code}"# + "\n" + #"2 launch "{code}""#,
            #"1 read e5 -> {code}"# + "\n" + #"2 app "{code}""#,
            #"1 read e5 -> {code}"# + "\n" + #"2 call "{code}""#,
            #"1 read e5 -> {code}"# + "\n" + #"2 type e6 "{={code}+1}""#,
            #"1 read e5 -> {code}"# + "\n" + #"done: file "/tmp/{code}.txt""#,
        ]
        for bad in forbiddenSinkPrograms {
            #expect(throws: PlanDSL.ParseError.self, "should reject tainted sink: \(bad)") {
                _ = try PlanDSL.parse(bad)
            }
        }
    }

    // MARK: - Local visual conditions & `substituteTainted`

    @Test func parsesLocalVisualConditionsAndChecksDeterminism() throws {
        let p = try PlanDSL.parse("""
        1 click m1 -> ocr_contains w1 "Rendered" and region_color e7 "#FF0000"
        done: !ocr_contains "Error" and region_color w1@(0.5,0.5) "#00FF00"
        """)
        #expect(p.steps[0].target == Target(ref: "m1"))
        #expect(p.steps[0].expect == .all([
            .ocrContains(Target(ref: "w1"), "Rendered"),
            .regionColor(Target(ref: "e7"), "#FF0000"),
        ]))
        #expect(p.doneWhen == .all([
            .not(.ocrContains(nil, "Error")),
            .regionColor(Target(ref: "w1", relative: ScreenPoint(x: 0.5, y: 0.5)), "#00FF00"),
        ]))
        #expect(p.doneWhen?.isDeterministic == true)
        #expect(Condition.not(.regionChanged(nil)).isDeterministic == false)
        #expect(Condition.check("looks good").isDeterministic == false)
        #expect(Condition.exists(Target(mark: "knob")).isDeterministic == false)
    }

    @Test func substituteTaintedIsSinglePassAndNeverEvaluatesExpressions() {
        let tainted = [
            "a": "{b} {=2+2}",
            "b": "SECOND",
            "=2+2": "INJECTED",
        ]
        let out = Program.substituteTainted("first={a}; second={b}; expr={=2+2}; raw={missing}", tainted)
        #expect(out == "first={b} {=2+2}; second=SECOND; expr={=2+2}; raw={missing}")
    }

    @Test func roundTripsRCU2StatementsThroughSerializeAndParse() throws {
        let src = """
        1 app "Notes"
        2 scroll_to @AXRow"Target" in @AXScrollArea
        3 read e5 -> {val}
        4 if !exists @AXSheet : click @AXButton"Save" | @AXButton"OK" ; type e6 "{val}"
        5 menu "File › Export" | "Datei › Exportieren" -> ocr_contains "Exported"
        done: region_color e7 "#112233"
        """
        let first = try PlanDSL.parse(src)
        let serialized = PlanDSL.serialize(first)
        let reparsed = try PlanDSL.parse(serialized)
        #expect(reparsed.steps.map(\.action) == first.steps.map(\.action))
        #expect(reparsed.doneWhen == first.doneWhen)
    }
}
