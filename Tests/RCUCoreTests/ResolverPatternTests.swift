import Foundation
import Testing
@testable import RCUCore

extension PlanLanguageSuite {
    @Suite struct ResolverPatternTests {
        static let document = WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", frame: ScreenRect(x: 100, y: 50, width: 800, height: 600),
                                         isMain: true, isFocused: true, windowId: 7)

        static func resolve(_ t: Target, _ s: Snapshot, desktop: FakeDesktop = FakeDesktop()) async -> Result<ResolvedTarget, Error> {
            do {
                return .success(try await Resolver(desktop: desktop, grounder: nil).resolve(t, in: s, app: desktop.app).0)
            } catch {
                return .failure(error)
            }
        }

        // MARK: Regex patterns

        @Test func aPatternStartingWithAnyCharacterMatches() {
            #expect(LabelMatcher(".*Export.*").score(["Quick Export…"]) == 4)
            #expect(LabelMatcher(".*").score(["Doc"]) == 4)
            #expect(LabelMatcher("Save|.*Export").score(["Quick Export"]) == 4)
            #expect(LabelMatcher(".*Export.*").score(["Import"]) == nil)
        }

        @Test func anyWindowAndNoWindowAreCheckedByTheDefaultPattern() {
            #expect(Resolver.labelScore(pattern: ".*", names: ["Untitled", "", "AXWindow"]) == 4)
            #expect(Resolver.labelScore(pattern: ".*", names: ["", "", "AXWindow"]) == 4, "an untitled window is a window")
        }

        @Test func escapesKeepTheirCase() {
            #expect(LabelMatcher(#"\S+ files"#).score(["12 files"]) == 4)
            #expect(LabelMatcher(#"Page \D"#).score(["Page A"]) == 4 && LabelMatcher(#"Page \D"#).score(["Page 2"]) == nil)
            #expect(LabelMatcher(#"\d+ items"#).score(["3 items"]) == 4)
        }

        @Test func aTrailingEllipsisOrColonIsDroppedFromEachAlternative() {
            #expect(LabelMatcher("Export…|Save As:").score(["Export"]) == 4)
            #expect(LabelMatcher("Export…|Save As:").score(["Save As…"]) == 4)
            #expect(LabelMatcher("Speichern unter:?").score(["Sichern unter:"]) != nil)
            #expect(LabelMatcher(#"Open\.\.\."#).score(["Open..."]) == 4, "an escaped trailing mark goes with its backslash")
            #expect(LabelMatcher(#"Export|Save As\:"#).score(["Save As:"]) == 4)
        }

        @Test func anUnclosedBracketKeepsTheLaterAlternatives() {
            #expect(LabelMatcher("Open (beta|Save").score(["Save"]) == 4)
            #expect((LabelMatcher("Open (beta|Save").score(["Open (beta"]) ?? 0) >= 4)
            #expect(LabelMatcher("A [draft|Save").score(["Save"]) == 4)
            #expect(Resolver.alternatives(of: "Open (beta|Save", groups: true) == ["Open (beta", "Save"])
            #expect(Resolver.alternatives(of: "Budget (Q1|Q2)|Save", groups: true) == ["Budget (Q1|Q2)", "Save"])
        }

        // MARK: Literal names

        @Test(arguments: ["Report (1).pdf", "Budget (Q1)", "Notes (old)", "A [draft]", "$5 off", "C++", "What?"])
        func aNameWithRegexCharactersMatchesTheElementShowingIt(_ name: String) {
            #expect(LabelMatcher(name).score([name]) == 4 + LabelMatcher.literalBonus, "\(name)")
        }

        @Test(arguments: [("Report (1).pdf", "Report 1.pdf"), ("Budget (Q1)", "Budget Q1"), ("C++", "C"), ("What?", "Wha"),
                          ("A [draft]", "A d")])
        func theElementShowingANameOutranksOneMatchingItsRegexReading(_ name: String, _ lookalike: String) async throws {
            #expect(LabelMatcher(name).score([lookalike]) == 4, "the regex reading still matches \(lookalike)")
            let s = snap([el("e1", "AXRow", lookalike), el("e2", "AXRow", name), el("e3", "AXRow", lookalike)], windows: [Self.document])
            #expect(try await Self.resolve(Target(role: "AXRow", label: name), s).get().element?.ref == "e2", "\(name)")
        }

        @Test func aNameShownAsWholeWordsOutranksALookalikeShownSo() async throws {
            let s = snap([el("e1", "AXRow", "Budget Q1 — Edited"), el("e2", "AXRow", "Budget (Q1) — Edited")], windows: [Self.document])
            #expect(try await Self.resolve(Target(role: "AXRow", label: "Budget (Q1)"), s).get().element?.ref == "e2")
        }

        @Test func aWindowTitledAsWrittenStandsForTheTitle() async throws {
            let exact = WindowInfo(ref: "w2", title: "Report (1).pdf", role: "AXWindow", frame: ScreenRect(x: 100, y: 50, width: 800, height: 600),
                                   isMain: false, isFocused: false, windowId: 8)
            let lookalike = WindowInfo(ref: "w3", title: "Report 1.pdf", role: "AXWindow", frame: ScreenRect(x: 120, y: 70, width: 800, height: 600),
                                       isMain: true, isFocused: true, windowId: 9)
            let s = snap([el("e1", "AXButton", "Print", window: "w3"), el("e2", "AXButton", "Print", window: "w2")], windows: [lookalike, exact])
            #expect(try await Self.resolve(Target(role: "AXButton", label: "Print", window: "Report (1).pdf"), s).get().element?.ref == "e2")
            let only = snap([el("e1", "AXButton", "Print", window: "w3")], windows: [lookalike])
            #expect(Resolver.candidates(for: Target(role: "AXButton", label: "Print", window: "Report (1).pdf"), in: only).map(\.element.ref) == ["e1"],
                    "without the window titled as written, the regex reading still names one")
        }

        @Test func aNameWithRegexCharactersMatchesAsWholeWords() {
            #expect(LabelMatcher("Budget (Q1)").score(["Budget (Q1) — Edited"]) == 2.5 + LabelMatcher.literalBonus)
            #expect(LabelMatcher("Report (1).pdf").score(["Report (1).pdfx"]) == nil)
            #expect(Resolver.labelScore(pattern: "Report (1).pdf", names: ["Report (2).pdf"]) == nil)
        }

        @Test func aPatternThatIsNoRegexIsReadAsText() {
            let literal = LabelMatcher("C++ (beta")
            #expect(literal.score(["C++ (beta"]) == 4 && literal.score(["About C++ (beta) builds"]) == 2.5 && literal.score(["C"]) == nil)
            #expect(literal.score(["XC++ (beta"]) == nil, "the text is matched as whole words")
        }

        @Test func aGoneCheckOnALiteralNameSeesTheRow() {
            let s = snap([el("e1", "AXRow", "Report (1).pdf"), el("e2", "AXRow", "Report.pdf")], windows: [Self.document])
            let ranked = Resolver.candidates(for: Target(role: "AXRow", label: "Report (1).pdf"), in: s)
            #expect(ranked.map(\.element.ref) == ["e1"])
        }

        // MARK: Identifiers

        @Test func anIdentifierWithARoleMatchesOnlyThatIdentifier() async {
            let s = snap([el("e1", "AXTextField", "Name"), el("e2", "AXTextArea", "Notes")], windows: [Self.document])
            #expect(Resolver.candidates(for: Target(role: "AXTextField", identifier: "saveAsNameTextField"), in: s).isEmpty)
            let r = await Self.resolve(Target(role: "AXTextField", identifier: "saveAsNameTextField"), s)
            guard case .failure(let e) = r, case ResolveError.notFound = e else { Issue.record("expected not found, got \(r)"); return }
            let withField = snap([el("e1", "AXTextField", "Name"), el("e3", "AXTextField", id: "saveAsNameTextField")], windows: [Self.document])
            #expect(Resolver.candidates(for: Target(role: "AXTextField", identifier: "saveAsNameTextField"), in: withField).map(\.element.ref) == ["e3"])
            #expect(Resolver.candidates(for: Target(role: "AXTextField", label: "Name", identifier: "saveAsNameTextField"), in: s).first?.element.ref == "e1",
                    "a label beside the identifier still names the control")
        }

        // MARK: Drawn text

        @Test func aLabelFoundInDrawnTextIsAWholeWord() async throws {
            let d = FakeDesktop()
            d.ocrBoxes = [TextBox(text: "Book", frame: ScreenRect(x: 200, y: 300, width: 40, height: 14), confidence: 1)]
            let r = await Self.resolve(Target(role: "AXButton", label: "OK"), snap([], windows: [Self.document]), desktop: d)
            guard case .failure(let e) = r, case ResolveError.notFound = e else { Issue.record("expected not found, got \(r)"); return }
            d.ocrBoxes.append(TextBox(text: "OK", frame: ScreenRect(x: 400, y: 300, width: 20, height: 14), confidence: 1))
            #expect(try await Self.resolve(Target(role: "AXButton", label: "OK"), snap([], windows: [Self.document]), desktop: d).get().point
                    == ScreenPoint(x: 410, y: 307))
        }

        @Test func aCaptionEqualToTheLabelWinsOverOneHoldingIt() async throws {
            let d = FakeDesktop()
            let accept = ScreenRect(x: 400, y: 300, width: 50, height: 14)
            d.ocrBoxes = [TextBox(text: "OK all", frame: ScreenRect(x: 200, y: 300, width: 50, height: 14), confidence: 1),
                          TextBox(text: "Accept", frame: accept, confidence: 1)]
            let r = try await Self.resolve(Target(text: "OK|Accept"), snap([], windows: [Self.document]), desktop: d).get()
            #expect(r.frame == accept && r.via == "ocr")
        }

        @Test func drawnTextHoldsALiteralNameAsWholeWords() async throws {
            let d = FakeDesktop()
            let copy = ScreenRect(x: 200, y: 340, width: 120, height: 14)
            d.ocrBoxes = [TextBox(text: "Report (1).pdfx", frame: ScreenRect(x: 200, y: 300, width: 80, height: 14), confidence: 1),
                          TextBox(text: "Copy of Report (1).pdf", frame: copy, confidence: 1)]
            #expect(try await Self.resolve(Target(text: "Report (1).pdf"), snap([], windows: [Self.document]), desktop: d).get().frame == copy)
        }
    }
}
