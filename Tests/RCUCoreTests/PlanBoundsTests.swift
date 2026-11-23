import Foundation
import Testing
@testable import RCUCore

extension PlanLanguageSuite {
    @Suite struct PlanBoundsTests {
        @Test(arguments: [
            ("1 scroll e5 -99999999", "scroll takes an amount from -\(Int(PlanDSL.maxScrollAmount)) to \(Int(PlanDSL.maxScrollAmount))"),
            ("1 scroll e5 1e10", "scroll several times"),
            ("1 scroll e5 3 1e10", "scroll takes an amount"),
            ("1 click (inf,0)", "two finite screen coordinates"),
            ("1 click (nan, nan)", "two finite screen coordinates"),
            ("1 drag (0,0) (1e12,0)", "two finite screen coordinates"),
            ("1 hover point(10,-inf)", "two finite screen coordinates"),
        ])
        func anOutOfRangeAmountOrPointIsRejected(_ text: String, _ reason: String) {
            #expect(parseIssue(text)?.contains(reason) == true, "\(parseIssue(text) ?? "accepted")")
        }

        @Test func ordinaryAmountsAndPointsAreKept() throws {
            let p = try PlanDSL.parse("1 scroll e5 -40 12\n2 click (1440.5, -900)\n3 drag (0,0) (2560,1600)")
            #expect(p.steps[0].amount == -40 && p.steps[0].amountX == 12)
            #expect(p.steps[1].target?.point == ScreenPoint(x: 1440.5, y: -900))
            #expect(p.steps[2].to?.point == ScreenPoint(x: 2560, y: 1600))
        }

        @Test func aStoredStepWithAnUnboundedValueCannotRun() {
            let scroll = Program(steps: [Step(id: 1, action: .scroll, target: Target(ref: "e5"), amount: 1e10)])
            #expect(PlanDSL.stepIssues(scroll).first?.contains("step 1: scroll takes an amount") == true)
            let sideways = Program(steps: [Step(id: 1, action: .scroll, amount: 3, amountX: -.infinity)])
            #expect(PlanDSL.stepIssues(sideways).first?.contains("step 1: scroll takes an amount") == true)
            let drag = Program(steps: [Step(id: 2, action: .drag, target: Target(point: ScreenPoint(x: 0, y: 0)),
                                            to: Target(point: ScreenPoint(x: .nan, y: 0)))])
            #expect(PlanDSL.stepIssues(drag).first?.contains("step 2: drag") == true)
            let fine = Program(steps: [Step(id: 1, action: .drag, target: Target(point: ScreenPoint(x: 0, y: 0)), to: Target(point: ScreenPoint(x: 900, y: 40)))])
            #expect(PlanDSL.stepIssues(fine).isEmpty)
        }
    }
}
