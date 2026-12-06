import Foundation
import Testing
@testable import RCUCore

@Suite(.serialized) struct Wave45CorePolishTests {

    // MARK: 1. Parenthesized Boolean Conditions in PlanDSL

    @Test func parsesAndRoundTripsParenthesizedAndNegatedGroupConditions() throws {
        let src = """
        1 click e1 -> (exists @sheet or window "Save") and exists @btn"OK"
        2 if !(exists e1 or exists e2) : click e3
        3 if !((exists @sheet or window "Save (Draft)") and exists @btn"OK") : key escape
        on (exists @sheet or window "Replace") and exists @btn"OK" : click @btn"OK"
        done: (exists @sheet or window "Save") and exists @btn"OK" and !(exists e1 or exists e2)
        """
        let program = try PlanDSL.parse(src)

        let expectedGroup: Condition = .all([
            .any([.exists(Target(role: "AXSheet")), .windowAppears("Save")]),
            .exists(Target(role: "AXButton", label: "OK")),
        ])
        let expectedNegOr: Condition = .not(.any([.exists(Target(ref: "e1")), .exists(Target(ref: "e2"))]))
        let expectedNestedNeg: Condition = .not(.all([
            .any([.exists(Target(role: "AXSheet")), .windowAppears("Save (Draft)")]),
            .exists(Target(role: "AXButton", label: "OK")),
        ]))

        #expect(program.steps[0].expect == expectedGroup)
        #expect(program.steps[1].guardCondition == expectedNegOr)
        #expect(program.steps[2].guardCondition == expectedNestedNeg)
        #expect(program.handlers.first?.when == .all([
            .any([.exists(Target(role: "AXSheet")), .windowAppears("Replace")]),
            .exists(Target(role: "AXButton", label: "OK")),
        ]))
        #expect(program.doneWhen == .all([
            .any([.exists(Target(role: "AXSheet")), .windowAppears("Save")]),
            .exists(Target(role: "AXButton", label: "OK")),
            expectedNegOr,
        ]))

        let serialized = PlanDSL.serialize(program)
        #expect(serialized.contains(#"(exists @AXSheet or window "Save") and exists @AXButton"OK""#), "\(serialized)")
        #expect(serialized.contains("!(exists e1 or exists e2)"), "\(serialized)")
        #expect(serialized.contains(#"!((exists @AXSheet or window "Save (Draft)") and exists @AXButton"OK")"#), "\(serialized)")

        let reparsed = try PlanDSL.parse(serialized)
        #expect(reparsed == program)
    }

    @Test func preservesTargetParensAndQuotedParensInsideGroupedConditions() throws {
        let cond = try #require(try PlanDSL.parseCondition(
            ##"(color w1@(0.5,0.5) "#FF0000" or window "Report (Q1)") and exists @AXButton"Save (1)""##
        ))
        #expect(cond == .all([
            .any([
                .colorIs(Target(ref: "w1", relative: ScreenPoint(x: 0.5, y: 0.5)), "#FF0000"),
                .windowAppears("Report (Q1)"),
            ]),
            .exists(Target(role: "AXButton", label: "Save (1)")),
        ]))
        let serialized = PlanDSL.serialize(cond)
        #expect(try PlanDSL.parseCondition(serialized) == cond)
    }

    @Test func rejectsForbiddenNegationsUnbalancedParensAndBranchLimitOverflows() {
        let invalidPrograms: [(String, String)] = [
            ("1 click e1\ndone: !(exists e1 or check \"ready\")", "cannot negate 'check'"),
            ("1 click e1\ndone: !(exists e1 and changed window)", "cannot negate 'changed'"),
            ("1 click e1\ndone: !(exists e1 or (exists e2 and changed))", "cannot negate 'changed'"),
            ("1 click e1\ndone: !(!exists e1)", "double negation"),
            ("1 click e1\ndone: !!(exists e1 or exists e2)", "double negation"),
            ("1 click e1\ndone: (exists e1 or exists e2", "unclosed '('"),
            ("1 click e1\ndone: exists e1 or exists e2)", "unexpected ')'"),
            ("1 click e1\ndone: ()", "empty '()'"),
            ("1 click e1\ndone: !()", "empty '()'"),
            // Exceeds maxOrBranches (4) inside parens and via nested flattening
            ("1 click e1\ndone: (exists e1 or exists e2 or exists e3 or exists e4 or exists e5) and exists e6", "at most 4"),
            ("1 click e1\ndone: (exists e1 or exists e2) or (exists e3 or exists e4 or exists e5)", "at most 4"),
            // Exceeds maxAndConjuncts (6) via nested flattening
            ("1 click e1\ndone: (exists e1 and exists e2 and exists e3 and exists e4) and (exists e5 and exists e6 and exists e7)", "at most 6"),
        ]
        for (src, expectedReason) in invalidPrograms {
            do {
                _ = try PlanDSL.parse(src)
                Issue.record("expected ParseError containing '\(expectedReason)' for:\n\(src)")
            } catch {
                #expect("\(error)".contains(expectedReason), "got '\(error)' for:\n\(src)")
            }
        }

        // Independent 2-branch disjunctions inside a 3-conjunct `.all` stay within both caps.
        #expect(throws: Never.self) {
            _ = try PlanDSL.parse("1 click e1\ndone: (exists e1 or exists e2) and (exists e3 or exists e4) and (exists e5 or exists e6)")
        }
    }

    @Test func enforcesTaintChecksRecursivelyInsideParenthesizedAndNegatedConditions() {
        let taintedPrograms = [
            "1 read e5 -> {code}\ndone: (exists e1 or file \"/tmp/{code}.txt\") and exists e2",
            "1 read e5 -> {code}\ndone: !(exists e1 or file \"/tmp/{code}.txt\")",
            "1 read e5 -> {code}\n2 if (exists e1 or window \"{={code}+1}\") and exists e2 : click e3",
        ]
        for src in taintedPrograms {
            #expect(throws: PlanDSL.ParseError.self, "should reject tainted condition in:\n\(src)") {
                _ = try PlanDSL.parse(src)
            }
        }
    }

    @Test func waitHubEvaluatesParenthesizedAndNegatedGroupConditions() async throws {
        let d = FakeDesktop()
        d.mutate { s in
            s.windows = [
                WindowInfo(ref: "w1", title: "Save", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 600, height: 400), isMain: true, isFocused: true),
            ]
            s.elements = [
                el("e10", "AXButton", "OK", frame: ScreenRect(x: 480, y: 340, width: 80, height: 28)),
            ]
        }
        let hub = WaitHub(desktop: d, resolver: Resolver(desktop: d), checker: nil)
        let group = try #require(try PlanDSL.parseCondition(#"(exists @sheet or window "Save") and exists @btn"OK""#))
        #expect(await hub.evaluate(group, app: d.app))

        let negOr = try #require(try PlanDSL.parseCondition("!(exists e1 or exists e2)"))
        #expect(await hub.evaluate(negOr, app: d.app))

        d.mutate { $0.elements.append(el("e2", "AXButton", "Cancel")) }
        #expect(!(await hub.evaluate(negOr, app: d.app)))
    }

    // MARK: 2. Explicit `act` `cmd+a` Allowance in Opaque Popups / Coordinate-Clicked Controls

    @Test func explicitActAllowsCmdABeforeTypeInOpaqueUnfocusedPopupWindow() async {
        let d = FakeDesktop()
        d.toolkit = "qt"
        d.mutate { s in
            s.windows = [
                WindowInfo(ref: "w1", title: "Krita — Animation", role: "AXWindow", subrole: "AXStandardWindow",
                           frame: ScreenRect(x: 0, y: 0, width: 1200, height: 800), isMain: true, isFocused: true, windowId: 1),
                WindowInfo(ref: "w4", title: "", role: "AXWindow", subrole: "AXUnknown",
                           frame: ScreenRect(x: 500, y: 400, width: 220, height: 140), isMain: false, isFocused: false, windowId: 4),
            ]
            s.elements = [
                el("e1", "AXTextField", "Opacity", value: "100%", frame: ScreenRect(x: 900, y: 120, width: 120, height: 24), window: "w1"),
                el("e2", "AXMenuItem", "", frame: ScreenRect(x: 504, y: 404, width: 212, height: 132), window: "w4"),
            ]
        }
        let program = Program(steps: [
            Step(id: 1, action: .click, target: Target(ref: "w4", relative: ScreenPoint(x: 0.7, y: 0.25))),
            Step(id: 2, action: .key, text: "cmd+a"),
            Step(id: 3, action: .type, text: "12"),
        ])

        let engine = TaskEngine(desktop: d, planner: nil)
        let r = await engine.run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .completed, "\(r.compactText)")
        #expect(d.performed.contains { if case .key(let k) = $0 { return k.description == "cmd+a" }; return false })
        #expect(d.performed.contains { if case .type(let t) = $0 { return t == "12" }; return false })

        // A follow-up explicit `act` while the opaque popup `w4` is still open also permits `cmd+a` + `type`.
        let r2 = await engine.run(
            program: Program(steps: [Step(id: 1, action: .key, text: "cmd+a"), Step(id: 2, action: .type, text: "24")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(r2.status == .completed, "\(r2.compactText)")
        #expect(d.performed.contains { if case .type(let t) = $0 { return t == "24" }; return false })

        // Non-explicit (`do`) mode still refuses `cmd+a` without a focused AX text input.
        let doDesktop = FakeDesktop()
        doDesktop.toolkit = "qt"
        doDesktop.state = d.state
        let doResult = await TaskEngine(desktop: doDesktop, planner: nil).run(
            program: program,
            request: GoalRequest(app: "Fake", goal: "set fps to 12", explicit: false)
        )
        #expect(doResult.status != .completed && doResult.status != .succeeded, "\(doResult.compactText)")
        #expect(!doDesktop.performed.contains { if case .key(let k) = $0 { return k.description == "cmd+a" }; return false })
    }

    @Test func explicitActAllowsCmdAAfterCoordinateClickOutsideTextFieldButRefusesNormalUnfocusedForm() async {
        // Case A: Coordinate click inside an opaque custom container (no AXTextField at clicked point) -> allowed.
        let custom = FakeDesktop()
        custom.toolkit = "qt"
        custom.mutate { s in
            var group = el("e5", "AXGroup", "SpinBox", frame: ScreenRect(x: 300, y: 200, width: 120, height: 28), window: "w1")
            group.focused = true
            s.elements = [
                el("e1", "AXTextField", "Name", value: "Doc", frame: ScreenRect(x: 40, y: 40, width: 200, height: 24), window: "w1"),
                group,
            ]
        }
        let customResult = await TaskEngine(desktop: custom, planner: nil).run(
            program: Program(steps: [
                Step(id: 1, action: .click, target: Target(ref: "e5", relative: ScreenPoint(x: 0.5, y: 0.5))),
                Step(id: 2, action: .key, text: "cmd+a"),
                Step(id: 3, action: .type, text: "48"),
            ]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(customResult.status == .completed, "\(customResult.compactText)")
        #expect(custom.performed.contains { if case .key(let k) = $0 { return k.description == "cmd+a" }; return false })
        #expect(custom.performed.contains { if case .type(let t) = $0 { return t == "48" }; return false })

        // Case B: Normal AX form window with unfocused AXTextField (no popup, no coord click) -> REFUSED.
        let form = FakeDesktop()
        form.mutate { s in
            s.elements = [
                el("e1", "AXTextField", "Title", value: "Old", frame: ScreenRect(x: 40, y: 40, width: 200, height: 24), window: "w1"),
                el("e2", "AXButton", "Submit", frame: ScreenRect(x: 40, y: 90, width: 100, height: 28), window: "w1"),
            ]
        }
        let formResult = await TaskEngine(desktop: form, planner: nil).run(
            program: Program(steps: [
                Step(id: 1, action: .key, text: "cmd+a"),
                Step(id: 2, action: .type, text: "New"),
            ]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(formResult.status != .completed && formResult.status != .succeeded, "\(formResult.compactText)")
        #expect(formResult.summary.contains("cmd+a before typing needs a text field with keyboard focus"), "\(formResult.summary)")
        #expect(!form.performed.contains { if case .key(let k) = $0 { return k.description == "cmd+a" }; return false })
        #expect(!form.performed.contains { if case .type = $0 { return true }; return false })

        // Case C: Coordinate click directly on an unfocused AXTextField that failed to take focus -> REFUSED.
        let missedField = FakeDesktop()
        missedField.mutate { s in
            s.windows = [WindowInfo(ref: "w1", title: "Form", role: "AXWindow", subrole: "AXStandardWindow",
                                    frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true)]
            s.elements = [
                el("e1", "AXTextField", "Title", value: "Old", frame: ScreenRect(x: 40, y: 40, width: 200, height: 40), window: "w1"),
            ]
        }
        // w1@(0.15, 0.1) resolves to (120, 60), which lies squarely inside `e1`.
        let missedResult = await TaskEngine(desktop: missedField, planner: nil).run(
            program: Program(steps: [
                Step(id: 1, action: .click, target: Target(ref: "w1", relative: ScreenPoint(x: 0.15, y: 0.1))),
                Step(id: 2, action: .key, text: "cmd+a"),
                Step(id: 3, action: .type, text: "New"),
            ]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(missedResult.status != .completed && missedResult.status != .succeeded, "\(missedResult.compactText)")
        #expect(!missedField.performed.contains { if case .key(let k) = $0 { return k.description == "cmd+a" }; return false })

        // Case D: Non-main dialog window that DOES expose an unfocused AXTextField -> REFUSED.
        let formDialog = FakeDesktop()
        formDialog.mutate { s in
            s.windows = [
                WindowInfo(ref: "w1", title: "Main", role: "AXWindow", subrole: "AXStandardWindow",
                           frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: false),
                WindowInfo(ref: "w2", title: "Export", role: "AXWindow", subrole: "AXDialog",
                           frame: ScreenRect(x: 200, y: 150, width: 400, height: 240), isMain: false, isFocused: true),
            ]
            s.elements = [
                el("e1", "AXTextField", "Filename", value: "out.png", frame: ScreenRect(x: 240, y: 200, width: 280, height: 24), window: "w2"),
                el("e2", "AXButton", "OK", frame: ScreenRect(x: 500, y: 340, width: 80, height: 24), window: "w2"),
            ]
        }
        let dialogResult = await TaskEngine(desktop: formDialog, planner: nil).run(
            program: Program(steps: [Step(id: 1, action: .key, text: "cmd+a"), Step(id: 2, action: .type, text: "new.png")]),
            request: GoalRequest(app: "Fake", goal: "act", explicit: true)
        )
        #expect(dialogResult.status != .completed && dialogResult.status != .succeeded, "\(dialogResult.compactText)")
        #expect(!formDialog.performed.contains { if case .key(let k) = $0 { return k.description == "cmd+a" }; return false })
    }

    // MARK: 3. Same-Engine Session-Verified `done: file` Idempotence on No-Op Re-Saves

    @Test func actSecondCallSatisfiesDoneFileOnNoOpResaveAfterFirstCallVerifiedWrite() async {
        let path = "/tmp/rcu-wave45/anim.kra"
        let aliasPath = "/tmp/rcu-wave45/sub/../anim.kra"
        let d = FakeDesktop()
        d.reactionDelayMs = 10
        d.mutate { $0.elements = [el("e1", "AXTextArea", "Editor", value: "hello", frame: ScreenRect(x: 0, y: 0, width: 400, height: 300))] }

        // First Cmd+S writes the file; subsequent Cmd+S is a 0-byte no-op (document is clean).
        let dirty = LockedFlag()
        dirty.set(true)
        d.react = { action, state in
            if case .key(let k) = action, k.description == "cmd+s" {
                if dirty.get() {
                    dirty.set(false)
                    state.write(path)
                    return .titleChanged
                }
                return nil
            }
            return nil
        }

        let engine = TaskEngine(desktop: d, planner: nil)
        let saveProgram = Program(steps: [Step(id: 1, action: .key, text: "cmd+s")], doneWhen: .fileExists(path))

        // Call 1: genuine fresh write -> succeeds and records session-verified stamp.
        let first = await engine.run(program: saveProgram, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(first.status == .succeeded, "\(first.compactText)")
        #expect(first.verification == .verified)

        // Call 2 (same engine, act mode, no-op re-save): idempotently succeeds via sessionWrittenFiles.
        let second = await engine.run(program: saveProgram, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(second.status == .succeeded, "\(second.compactText)")
        #expect(second.verification == .verified)

        // Standardized path lookup matches canonical key.
        let aliasDesktop = FakeDesktop()
        aliasDesktop.mutate { s in
            s.files.insert(aliasPath)
            s.writes[aliasPath] = d.state.writes[path]
            s.writtenAt[aliasPath] = d.state.writtenAt[path]
        }
        #expect(engine.sessionWrittenFileStamp(aliasPath) == d.fileStamp(path))

        // Call 3 (same engine, `do` mode `explicit: false`, no-op re-save): NEVER weakens FileStamp.written!
        let doRun = await engine.run(
            program: saveProgram,
            request: GoalRequest(app: "Fake", goal: "Save the document to \(path)", timeBudgetMs: 1200, explicit: false)
        )
        #expect(doRun.status != .succeeded, "do mode must reject untouched file even after earlier act write: \(doRun.compactText)")

        // Separate TaskEngine instance has empty sessionWrittenFiles -> rejects untouched file even in `act` mode.
        let freshEngine = TaskEngine(desktop: d, planner: nil)
        let otherEngineRun = await freshEngine.run(
            program: saveProgram,
            request: GoalRequest(app: "Fake", goal: "act", timeBudgetMs: 1200, explicit: true)
        )
        #expect(otherEngineRun.status != .succeeded, "fresh engine must reject file it never wrote: \(otherEngineRun.compactText)")
        #expect(otherEngineRun.summary.contains("this call has not written it"), "\(otherEngineRun.summary)")
    }

    @Test func preExistingUntouchedOrExternallyChangedOrEmptyFilesRemainRejectedInActMode() async {
        // 1. Pre-existing fixture never written by this TaskEngine -> strictly rejected.
        let prePath = "/tmp/rcu-wave45/preexisting.txt"
        let d1 = FakeDesktop()
        d1.mutate { s in
            s.files.insert(prePath)
            s.writes[prePath] = 100
            s.writtenAt[prePath] = Date(timeIntervalSinceNow: -60)
        }
        let e1 = TaskEngine(desktop: d1, planner: nil)
        let r1 = await e1.run(
            program: Program(steps: [Step(id: 1, action: .key, text: "cmd+s")], doneWhen: .fileExists(prePath)),
            request: GoalRequest(app: "Fake", goal: "act", timeBudgetMs: 1200, explicit: true)
        )
        #expect(r1.status != .succeeded, "\(r1.compactText)")
        #expect(r1.summary.contains("this call has not written it"), "\(r1.summary)")

        // 2. File written in Call 1, then modified externally before Call 2 (stamp differs) -> Call 2 no-op rejected.
        let extPath = "/tmp/rcu-wave45/external.txt"
        let d2 = FakeDesktop()
        d2.reactionDelayMs = 10
        let firstWrite = LockedFlag()
        firstWrite.set(true)
        d2.react = { action, state in
            if case .key(let k) = action, k.description == "cmd+s", firstWrite.get() {
                firstWrite.set(false)
                state.write(extPath)
                return .titleChanged
            }
            return nil
        }
        let e2 = TaskEngine(desktop: d2, planner: nil)
        let prog2 = Program(steps: [Step(id: 1, action: .key, text: "cmd+s")], doneWhen: .fileExists(extPath))
        let ok2 = await e2.run(program: prog2, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(ok2.status == .succeeded, "\(ok2.compactText)")

        // External process mutates the file before Call 2.
        d2.mutate { s in
            s.writes[extPath] = 99
            s.writtenAt[extPath] = Date(timeIntervalSinceNow: 5)
        }
        let rejected2 = await e2.run(program: prog2, request: GoalRequest(app: "Fake", goal: "act", timeBudgetMs: 1200, explicit: true))
        #expect(rejected2.status != .succeeded, "externally modified stamp must not match sessionWrittenFiles: \(rejected2.compactText)")

        // 3. Zero-byte empty file never satisfies session idempotence.
        let emptyPath = "/tmp/rcu-wave45/empty.txt"
        let d3 = FakeDesktop()
        let emptyStamp = FileStamp(modified: Date(timeIntervalSinceNow: -5), size: 0)
        d3.mutate { s in
            s.files.insert(emptyPath)
            s.writes[emptyPath] = 0
            s.writtenAt[emptyPath] = emptyStamp.modified
        }
        let e3 = TaskEngine(desktop: d3, planner: nil)
        e3.recordSessionWrittenFile(emptyPath, stamp: emptyStamp)
        let rejected3 = await e3.run(
            program: Program(steps: [Step(id: 1, action: .key, text: "cmd+s")], doneWhen: .fileExists(emptyPath)),
            request: GoalRequest(app: "Fake", goal: "act", timeBudgetMs: 1200, explicit: true)
        )
        #expect(rejected3.status != .succeeded, "0-byte file must never satisfy session idempotence: \(rejected3.compactText)")
    }
}
