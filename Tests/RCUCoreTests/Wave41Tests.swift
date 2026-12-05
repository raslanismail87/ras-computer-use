import Foundation
import Testing
@testable import RCUCore

@Suite(.serialized) struct Wave41Tests {

    @Test func foreachExpandsSeedBankSingleAndPairVariables() throws {
        let layer = DecomposedColorLayer(
            index: 1,
            hex: "#70C7EB",
            areaFraction: 0.32,
            seeds: [
                ScreenPoint(x: 0.25, y: 0.30),
                ScreenPoint(x: 0.72, y: 0.64),
            ],
            clearancePx: 24,
            strokes: []
        )
        let ref = DecomposedReference(
            id: "ref1",
            width: 800,
            height: 1000,
            mode: "contours",
            inkStrokes: [],
            layers: [layer],
            manifest: "ref1"
        )
        let id = StrokeBank.shared.store(ref)

        let singleSrc = """
        foreach {seed} in $\(id):layer_1:seeds : click {seed}
        """
        let singleProg = try PlanDSL.parse(singleSrc)
        #expect(singleProg.steps.count == 2)
        #expect(singleProg.steps[0].action == .click)
        #expect(singleProg.steps[0].target?.canvasTarget == .frame)
        #expect(singleProg.steps[0].target?.relative?.x == 0.25)
        #expect(singleProg.steps[0].target?.relative?.y == 0.30)
        #expect(singleProg.steps[1].target?.canvasTarget == .frame)
        #expect(singleProg.steps[1].target?.relative?.x == 0.72)
        #expect(singleProg.steps[1].target?.relative?.y == 0.64)

        let pairSrc = """
        foreach {x, y} in $\(id):layer_1:seeds : click canvas@({x},{y})
        """
        let pairProg = try PlanDSL.parse(pairSrc)
        #expect(pairProg.steps.count == 2)
        #expect(pairProg.steps[0].target?.canvasTarget == .frame)
        #expect(pairProg.steps[0].target?.relative?.x == 0.25)
        #expect(pairProg.steps[1].target?.relative?.y == 0.64)
    }

    @Test func foreachSeedBankRejectsMissingTokenAndWrongArity() {
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("foreach {seed} in $ref999999:layer_1:seeds : click {seed}")
        }
        let ref = DecomposedReference(
            id: "ref1", width: 100, height: 100, mode: "contours", inkStrokes: [],
            layers: [DecomposedColorLayer(index: 1, hex: "#FF0000", areaFraction: 0.2, seeds: [ScreenPoint(x: 0.5, y: 0.5)], clearancePx: 10, strokes: [])],
            manifest: "ref1"
        )
        let id = StrokeBank.shared.store(ref)
        #expect(throws: PlanDSL.ParseError.self) {
            _ = try PlanDSL.parse("foreach {a, b, c} in $\(id):layer_1:seeds : click canvas@({a},{b})")
        }
    }

    @Test func effectiveControlValueFallsBackToTitleForComboAndPopup() {
        let qtCombo = UIElement(ref: "e1", role: "AXComboBox", title: "Gewichtet", value: nil)
        #expect(TextEntryController.effectiveControlValue(qtCombo) == "Gewichtet")
        let emptyValCombo = UIElement(ref: "e2", role: "AXComboBox", title: "Basic", value: "")
        #expect(TextEntryController.effectiveControlValue(emptyValCombo) == "Basic")
        let valuedCombo = UIElement(ref: "e3", role: "AXComboBox", title: "Old", value: "Pixel")
        #expect(TextEntryController.effectiveControlValue(valuedCombo) == "Pixel")
        let textField = UIElement(ref: "e4", role: "AXTextField", title: "Label", value: nil)
        #expect(TextEntryController.effectiveControlValue(textField) == nil)
    }
}
