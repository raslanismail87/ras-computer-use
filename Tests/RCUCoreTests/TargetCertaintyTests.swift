import Foundation
import Testing
@testable import RCUCore

@Suite struct TargetCertaintyTests {
    static func twoSaves() -> Snapshot {
        snap([el("e1", "AXButton", "Save", frame: ScreenRect(x: 10, y: 10, width: 60, height: 20)),
              el("e2", "AXButton", "Save", frame: ScreenRect(x: 200, y: 10, width: 60, height: 20))])
    }

    static func resolve(_ t: Target, _ s: Snapshot, grounder: FakeGrounder?) async -> Result<ResolvedTarget, Error> {
        let d = FakeDesktop()
        do { return .success(try await Resolver(desktop: d, grounder: grounder).resolve(t, in: s, app: d.app).0) } catch { return .failure(error) }
    }

    @Test func equalCandidatesStayUnresolvedWithoutAJudge() async {
        let r = await Self.resolve(Target(role: "AXButton", label: "Save"), Self.twoSaves(), grounder: nil)
        guard case .failure(let e) = r, case ResolveError.ambiguous(let detail) = e else { Issue.record("expected ambiguity, got \(r)"); return }
        #expect(detail.contains("e1") && detail.contains("e2"))
    }

    @Test func aFailedOrInconclusiveVisualChoiceClicksNothing() async {
        let g = FakeGrounder()
        g.chooseIndex = nil
        #expect((try? await Self.resolve(Target(role: "AXButton", label: "Save"), Self.twoSaves(), grounder: g).get()) == nil)
        g.chooseIndex = 1
        g.probability = 0.45
        g.confirmAnswer = 0.4
        #expect((try? await Self.resolve(Target(role: "AXButton", label: "Save"), Self.twoSaves(), grounder: g).get()) == nil)
        #expect(g.confirmCalls == 1)
        g.confirmAnswer = 0.95
        let ok = try? await Self.resolve(Target(role: "AXButton", label: "Save"), Self.twoSaves(), grounder: g).get()
        #expect(ok?.element?.ref == "e2")
    }

    @Test(arguments: [0.0, -0.5, 2.0, Double.nan, Double.infinity])
    func invalidProbabilitiesNeverAuthorizeInput(_ p: Double) async {
        let g = FakeGrounder()
        g.chooseIndex = 0
        g.probability = p
        g.confirmAnswer = 1
        #expect((try? await Self.resolve(Target(role: "AXButton", label: "Save"), Self.twoSaves(), grounder: g).get()) == nil, "p=\(p)")
    }

    @Test func aUniqueTargetNeedsNoModelCall() async throws {
        let g = FakeGrounder()
        let s = snap([el("e1", "AXButton", "Save"), el("e2", "AXButton", "Cancel")])
        let r = try await Self.resolve(Target(role: "AXButton", label: "Save"), s, grounder: g).get()
        #expect(r.element?.ref == "e1" && g.chooseCalls == 0 && g.groundCalls == 0)
    }

    @Test func uncertainMarksAreNotClickedOrCached() async throws {
        let d = FakeDesktop()
        let g = FakeGrounder()
        g.groundRect = ScreenRect(x: 50, y: 50, width: 20, height: 20)
        g.probability = 0.2
        let resolver = Resolver(desktop: d, grounder: g)
        let s = snap([el("e1", "AXGroup", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600))])
        await #expect(throws: ResolveError.self) { try await resolver.resolve(Target(mark: "the blue swatch"), in: s, app: d.app) }
        g.probability = 0.9
        _ = try await resolver.resolve(Target(mark: "the blue swatch"), in: s, app: d.app)
        let cached = try await resolver.resolve(Target(mark: "the blue swatch"), in: s, app: d.app)
        #expect(cached.0.via == "mark-cache" && g.groundCalls == 2)
        // A resized window is a different view: the cached answer is not reused.
        var resized = s
        resized.windows[0].frame = ScreenRect(x: 0, y: 0, width: 1200, height: 900)
        let fresh = try await resolver.resolve(Target(mark: "the blue swatch"), in: resized, app: d.app)
        #expect(fresh.0.via == "mark" && g.groundCalls == 3)
    }

    @Test func aFingerprintTieIdentifiesNothing() {
        let a = el("e1", "AXButton", "Layer", frame: ScreenRect(x: 10, y: 10, width: 60, height: 20))
        let b = el("e2", "AXButton", "Layer", frame: ScreenRect(x: 10, y: 10, width: 60, height: 20), window: "w1")
        var s = snap([a, b])
        let fp = Resolver.fingerprint(of: a, in: s)
        #expect(Resolver.find(fp, in: s) == nil)
        s.elements[1].title = "Other"
        #expect(Resolver.find(fp, in: s)?.ref == "e1")
    }
}

@Suite struct RowAndEditorTests {
    /// A Qt-like list: rows never report selection or focus; double-clicking a row opens an in-place editor.
    static func layers() -> FakeDesktop {
        let d = FakeDesktop()
        d.toolkit = "qt"
        d.mutate { s in
            s.elements = [el("e1", "AXGroup", "Malebene 2", frame: ScreenRect(x: 0, y: 100, width: 200, height: 24)),
                          el("e2", "AXGroup", "Malebene 1", frame: ScreenRect(x: 0, y: 124, width: 200, height: 24))]
        }
        return d
    }

    @Test func clickByRefAndExpectByLabelAreTheSameRow() async {
        let d = Self.layers()
        // The highlight cannot be read from a fake capture, so the row is confirmed through the alias rule directly.
        let s = snap(d.state.elements)
        #expect(TaskEngine.sameRow(s.elements[0], Resolver.candidates(for: Target(role: "AXGroup", label: "Malebene 2"), in: s).first!.element))
        #expect(!TaskEngine.sameRow(s.elements[0], Resolver.candidates(for: Target(role: "AXGroup", label: "Malebene 1"), in: s).first!.element))
    }

    @Test func renameTypingIsRefusedOnceTheEditorLostFocus() async {
        let d = Self.layers()
        d.react = { action, s in
            if case .click(_, _, 2, _) = action {
                s.elements.append(el("e3", "AXTextField", value: "Malebene 2", frame: ScreenRect(x: 40, y: 100, width: 150, height: 24)))
                s.elements[s.elements.count - 1].focused = true
                return .focusedElementChanged
            }
            // The editor closes on its own right after select-all.
            if case .key(let k) = action, k.key == "a" {
                s.elements.removeAll { $0.ref == "e3" }
                return .elementDestroyed
            }
            return nil
        }
        let program = Program(steps: [
            Step(id: 1, action: .dclick, target: Target(ref: "e1"), expect: .exists(Target(role: "AXTextField"))),
            Step(id: 2, action: .key, text: "cmd+a"),
            Step(id: 3, action: .type, text: "Sky"),
            Step(id: 4, action: .key, text: "return"),
        ], doneWhen: .exists(Target(label: "Sky")))
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "Rename the layer to Sky"))
        #expect(r.status != .succeeded)
        #expect(!d.performed.contains { if case .type = $0 { return true }; return false }, "\(r.compactText)")
    }

    @Test func aRenameThatDoesNotShowTheExactNameIsNotCommitted() async {
        let d = Self.layers()
        d.react = { action, s in
            if case .click(_, _, 2, _) = action {
                s.elements.append(el("e3", "AXTextField", value: "Malebene 2", frame: ScreenRect(x: 40, y: 100, width: 150, height: 24)))
                s.elements[s.elements.count - 1].focused = true
                return .focusedElementChanged
            }
            // The editor ignored the selection: the typing was appended.
            if case .type(let t) = action, let i = s.elements.firstIndex(where: { $0.ref == "e3" }) {
                s.elements[i].value = (s.elements[i].value ?? "") + t
                return .valueChanged
            }
            return nil
        }
        let program = Program(steps: [
            Step(id: 1, action: .dclick, target: Target(ref: "e1"), expect: .exists(Target(role: "AXTextField"))),
            Step(id: 2, action: .key, text: "cmd+a"),
            Step(id: 3, action: .type, text: "Sky"),
            Step(id: 4, action: .key, text: "return"),
        ], doneWhen: .exists(Target(label: "Sky")))
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "Rename the layer to Sky"))
        #expect(r.status != .succeeded)
        #expect(!d.performed.contains { if case .key(let k) = $0 { return k.key == "return" }; return false }, "\(r.compactText)")
    }
}

@Suite struct RowAliasIntegrationTests {
    static func desktop() -> FakeDesktop {
        let d = FakeDesktop()
        d.toolkit = "qt"
        d.mutate { s in
            s.elements = [el("e1", "AXGroup", "Malebene 3", frame: ScreenRect(x: 0, y: 100, width: 200, height: 24)),
                          el("e2", "AXGroup", "Malebene 2", frame: ScreenRect(x: 0, y: 124, width: 200, height: 24)),
                          el("e3", "AXGroup", "Malebene 1", frame: ScreenRect(x: 0, y: 148, width: 200, height: 24))]
        }
        // Row e2 (y 124–148) is highlighted after the click.
        var px = [UInt8](repeating: 240, count: 300 * 300 * 4)
        for y in 124..<148 { for x in 0..<200 { let i = (y * 300 + x) * 4; px[i] = 40; px[i + 1] = 90; px[i + 2] = 200 } }
        d.captureImage = CapturedImage(width: 300, height: 300, pixels: px, origin: ScreenPoint(x: 0, y: 0), scale: 1)
        return d
    }

    @Test func aRowClickedByRefSatisfiesAnExpectationNamingItByLabel() async {
        let d = Self.desktop()
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e2"), expect: .focused(Target(role: "AXGroup", label: "Malebene 2")))])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "select the layer"))
        #expect(r.steps.first?.outcome == "ok", "\(r.compactText)")
    }

    @Test func anExpectationNamingAnotherRowIsNotSatisfiedByTheHighlight() async {
        let d = Self.desktop()
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e2"), expect: .focused(Target(role: "AXGroup", label: "Malebene 1")),
                                           timeoutMs: 300)])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "select the layer"))
        #expect(r.steps.first?.outcome != "ok", "\(r.compactText)")
    }
}
