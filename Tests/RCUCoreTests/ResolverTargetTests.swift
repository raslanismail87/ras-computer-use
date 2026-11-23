import Foundation
import Testing
@testable import RCUCore

extension PlanLanguageSuite {
    @Suite struct ResolverTargetTests {
        static let document = WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", frame: ScreenRect(x: 100, y: 50, width: 800, height: 600),
                                         isMain: true, isFocused: true, windowId: 7)

        static func resolve(_ t: Target, _ s: Snapshot, planning: Snapshot? = nil, desktop: FakeDesktop = FakeDesktop(),
                            grounder: FakeGrounder? = nil) async -> Result<ResolvedTarget, Error> {
            do {
                return .success(try await Resolver(desktop: desktop, grounder: grounder).resolve(t, in: s, planning: planning, app: desktop.app).0)
            } catch {
                return .failure(error)
            }
        }

        static func ambiguity(_ r: Result<ResolvedTarget, Error>) -> String? {
            guard case .failure(let e) = r, case ResolveError.ambiguous(let detail) = e else { return nil }
            return detail
        }

        // MARK: Windows

        @Test func aBareWindowRefIsTheWindowsFrameAndCentre() async throws {
            let s = snap([el("e1", "AXButton", "Save", frame: ScreenRect(x: 480, y: 340, width: 40, height: 20))], windows: [Self.document])
            let r = try await Self.resolve(Target(ref: "w1"), s).get()
            #expect(r.frame == Self.document.frame && r.point == ScreenPoint(x: 500, y: 350) && r.via == "window")
            #expect(r.element == nil && r.handle == nil, "the control under the centre is not the target")
        }

        @Test func aWindowIsFoundAgainAfterWindowsAreRenumbered() async throws {
            let planned = snap([], id: 1, windows: [Self.document])
            var moved = Self.document
            moved.ref = "w2"
            moved.frame = ScreenRect(x: 300, y: 100, width: 600, height: 400)
            let other = WindowInfo(ref: "w1", title: "Inspector", role: "AXWindow", subrole: "AXFloatingWindow", frame: ScreenRect(x: 0, y: 0, width: 200, height: 400), windowId: 9)
            let now = snap([], id: 2, windows: [other, moved])
            let r = try await Self.resolve(Target(ref: "w1"), now, planning: planned).get()
            #expect(r.frame == moved.frame && r.point == ScreenPoint(x: 600, y: 300))
            // An anchored ref (a check's target) finds it the same way without the plan's snapshot.
            let anchored = Target(ref: "w1", anchor: .window(id: 7, title: "Doc", frame: Self.document.frame))
            #expect(try await Self.resolve(anchored, now).get().frame == moved.frame)
            // Closed, it is gone: the window that now carries its ref is another one.
            let closed = snap([], id: 3, windows: [other])
            #expect((try? await Self.resolve(Target(ref: "w1"), closed, planning: planned).get()) == nil)
            #expect((try? await Self.resolve(Target(ref: "w2"), now, planning: planned).get()) == nil, "a ref the plan never saw names nothing")
        }

        @Test func aWindowBehindADialogOrShowingASheetIsBlocked() async {
            var back = Self.document
            back.isFocused = false
            let dialog = WindowInfo(ref: "w2", title: "", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 300, y: 200, width: 400, height: 300), isFocused: true)
            let behind = await Self.resolve(Target(ref: "w1"), snap([], windows: [back, dialog]))
            guard case .failure(let e) = behind, case ResolveError.blocked = e else { Issue.record("expected blocked, got \(behind)"); return }
            #expect((try? await Self.resolve(Target(ref: "w2"), snap([], windows: [back, dialog])).get())?.frame == dialog.frame)
            let sheet = snap([el("e2", "AXSheet", frame: ScreenRect(x: 300, y: 80, width: 400, height: 300))], windows: [Self.document])
            let covered = await Self.resolve(Target(ref: "w1"), sheet)
            guard case .failure(let f) = covered, case ResolveError.blocked = f else { Issue.record("expected blocked, got \(covered)"); return }
        }

        // MARK: Points inside what a target finds

        static func twoPreviews() -> Snapshot {
            snap([el("e1", "AXImage", "Preview", frame: ScreenRect(x: 110, y: 100, width: 200, height: 100)),
                  el("e2", "AXImage", "Preview", frame: ScreenRect(x: 510, y: 100, width: 200, height: 100))], windows: [document])
        }

        @Test func aPointInsideAnAmbiguousContainerStaysUnresolved() async throws {
            let target = Target(role: "AXImage", label: "Preview", relative: ScreenPoint(x: 0.5, y: 0.5))
            let detail = try #require(Self.ambiguity(await Self.resolve(target, Self.twoPreviews())))
            #expect(detail.contains("e1") && detail.contains("e2"))
            #expect(throws: ResolveError.self) { try Resolver.relative(target, in: Self.twoPreviews()) }
            // A clear visual choice settles it, as for a plain target.
            let g = FakeGrounder()
            g.chooseIndex = 1
            let r = try await Self.resolve(target, Self.twoPreviews(), grounder: g).get()
            #expect(r.point == ScreenPoint(x: 610, y: 150) && r.handle?.ref == "e2" && r.via == "relative" && g.chooseCalls == 1)
            g.probability = 0.2
            #expect(Self.ambiguity(await Self.resolve(target, Self.twoPreviews(), grounder: g)) != nil)
        }

        @Test func aSheetListedAlsoAsAWindowOfItsOwnIsNotBehindItself() async throws {
            // TextEdit lists its save sheet as a dialog window and as a sheet in the document window.
            let panel = ScreenRect(x: 305, y: 247, width: 404, height: 218)
            let dialog = WindowInfo(ref: "w1", title: "", role: "AXWindow", subrole: "AXDialog", frame: panel, isFocused: true, windowId: 31)
            var document = Self.document
            document.ref = "w2"
            document.isFocused = false
            var sheet = el("e30", "AXSheet", "save", frame: panel, window: "w2")
            sheet.depth = 1
            var save = el("e72", "AXButton", "Save", frame: ScreenRect(x: 589, y: 420, width: 101, height: 26), window: "w2")
            save.parentRef = "e30"
            save.depth = 2
            let text = el("e31", "AXTextArea", "Body", frame: ScreenRect(x: 214, y: 212, width: 586, height: 382), window: "w2")
            let s = snap([sheet, save, text], windows: [dialog, document])
            #expect(Resolver.blockedBy(save, in: s) == nil)
            #expect(Resolver.blockedBy(text, in: s) != nil, "the document behind the sheet still takes no input")
            let r = try await Self.resolve(Target(ref: "e72"), s).get()
            #expect(r.element?.ref == "e72")
        }

        @Test func anAlertWindowThatIsItsOwnSheetTakesInputOnItsButtons() async throws {
            // TextEdit's "replace?" alert: a window that lists itself as a sheet beside its own buttons.
            let frame = ScreenRect(x: 417, y: 275, width: 297, height: 277)
            let alert = WindowInfo(ref: "w1", title: "", role: "AXWindow", subrole: "AXDialog", frame: frame, isFocused: true, windowId: 40)
            var document = Self.document
            document.ref = "w2"
            document.isFocused = false
            let sheet = el("e6", "AXSheet", "Hinweis", frame: frame, window: "w1")
            let cancel = el("e4", "AXButton", "Abbrechen", frame: ScreenRect(x: 432, y: 507, width: 131, height: 30), window: "w1")
            let text = el("e25", "AXTextArea", "Body", frame: ScreenRect(x: 272, y: 270, width: 586, height: 382), window: "w2")
            let s = snap([sheet, cancel, text], windows: [alert, document])
            #expect(Resolver.blockedBy(cancel, in: s) == nil)
            #expect(Resolver.blockedBy(text, in: s) != nil, "the document behind the alert still takes no input")
            // A sheet smaller than its window still covers the rest of it.
            var dialogSheet = sheet
            dialogSheet.frame = ScreenRect(x: 450, y: 300, width: 200, height: 150)
            let covered = snap([dialogSheet, cancel], windows: [alert])
            #expect(Resolver.blockedBy(cancel, in: covered) != nil)
            // The untitled alert is named by a pattern that matches no text, and it is not gone while it is there.
            #expect(WaitHub.windowHolds(.windowAppears("^$"), s) && !WaitHub.windowHolds(.windowGone("^$"), s))
            #expect(!WaitHub.windowHolds(.windowAppears("^Export$"), s))
            #expect(Resolver.candidates(for: Target(role: "AXButton", label: "Abbrechen", window: "^$"), in: s).map(\.element.ref) == ["e4"])
        }

        @Test func aRowNamedLikeItsCellIsNotTakenForTheCell() async throws {
            var row = el("e1", "AXRow", "2", frame: ScreenRect(x: 110, y: 100, width: 700, height: 25))
            row.description = "Ada"
            let cell = el("e2", "AXCell", "Ada, header cell", frame: ScreenRect(x: 110, y: 100, width: 120, height: 25))
            let s = snap([row, cell], windows: [Self.document])
            let g = FakeGrounder()
            let r = try await Self.resolve(Target(role: "AXCell", label: "^Ada"), s, grounder: g).get()
            #expect(r.handle?.ref == "e2" && r.via == "match" && g.chooseCalls == 0)
            // Two cells of that name are still two.
            let twin = el("e3", "AXCell", "Ada, header cell", frame: ScreenRect(x: 110, y: 300, width: 120, height: 25))
            #expect(Self.ambiguity(await Self.resolve(Target(role: "AXCell", label: "^Ada"), snap([row, cell, twin], windows: [Self.document]))) != nil)
        }

        @Test func aPointInsideTheOnlyMatchingContainerResolves() async throws {
            let s = snap([el("e1", "AXImage", "Preview", frame: ScreenRect(x: 110, y: 100, width: 200, height: 100)),
                          el("e2", "AXImage", "Thumbnail", frame: ScreenRect(x: 510, y: 100, width: 200, height: 100))], windows: [Self.document])
            let target = Target(role: "AXImage", label: "Preview", relative: ScreenPoint(x: 0.25, y: 1))
            let r = try await Self.resolve(target, s).get()
            #expect(r.point == ScreenPoint(x: 160, y: 200) && r.handle?.ref == "e1")
            #expect(try Resolver.relative(target, in: s).point == r.point)
        }

        /// Only `text"…"` and `mark"…"` make a container of something drawn: fractions of a caption's box are no point in
        /// the element a role and label name.
        @Test func aContainerNamedByRoleAndLabelIsNeverACaption() async throws {
            let d = FakeDesktop()
            d.ocrBoxes = [TextBox(text: "Canvas Size…", frame: ScreenRect(x: 200, y: 60, width: 80, height: 14), confidence: 1)]
            let s = snap([el("e1", "AXButton", "Layers", frame: ScreenRect(x: 110, y: 100, width: 80, height: 24))], windows: [Self.document])
            for container in [Target(role: "AXImage", label: "Canvas"), Target(label: "Canvas"), Target(role: "AXImage", label: "Canvas", identifier: "canvas")] {
                var point = container
                point.relative = ScreenPoint(x: 0.3, y: 0.6)
                let r = await Self.resolve(point, s, desktop: d)
                guard case .failure(let e) = r, case ResolveError.notFound(let detail) = e else { Issue.record("expected not found, got \(r)"); continue }
                #expect(detail.contains("no container with a frame"), "\(detail)")
                #expect(throws: ResolveError.self) { try Resolver.relative(point, in: s) }
            }
            // The caption is still what a plain label falls back to, and what a text target names.
            #expect(try await Self.resolve(Target(role: "AXImage", label: "Canvas"), s, desktop: d).get().via == "ocr")
            let inText = try await Self.resolve(Target(text: "Canvas", relative: ScreenPoint(x: 0.25, y: 0.5)), s, desktop: d).get()
            #expect(inText.point == ScreenPoint(x: 220, y: 67) && inText.via == "relative")
        }

        @Test func aPointInsideDrawnTextLiesInItsBox() async throws {
            let d = FakeDesktop()
            d.ocrBoxes = [TextBox(text: "Layer 1", frame: ScreenRect(x: 200, y: 300, width: 60, height: 14), confidence: 1),
                          TextBox(text: "Layer 2", frame: ScreenRect(x: 200, y: 330, width: 60, height: 14), confidence: 1)]
            let s = snap([], windows: [Self.document])
            let r = try await Self.resolve(Target(text: "Layer 1", relative: ScreenPoint(x: 0.9, y: 0.5)), s, desktop: d).get()
            #expect(r.point == ScreenPoint(x: 254, y: 307) && r.via == "relative" && r.handle == nil)
            #expect(r.frame?.contains(r.point) == true && (r.frame?.width ?? 0) <= 9, "the frame is the small area around the point")
            #expect(try await Self.resolve(Target(text: "Layer 2"), s, desktop: d).get().point == ScreenPoint(x: 230, y: 337))
            // Without a look at the screen there is no such container, and never an arbitrary element instead.
            let withElements = snap([el("e1", "AXGroup", frame: ScreenRect(x: 100, y: 50, width: 800, height: 600))], windows: [Self.document])
            #expect(throws: ResolveError.self) { try Resolver.relative(Target(text: "Layer 1", relative: ScreenPoint(x: 0.9, y: 0.5)), in: withElements) }
        }

        @Test func aPointInsideAVisualMarkLiesInItsRect() async throws {
            let g = FakeGrounder()
            g.groundRect = ScreenRect(x: 400, y: 300, width: 40, height: 20)
            let s = snap([], windows: [Self.document])
            let r = try await Self.resolve(Target(mark: "volume knob", relative: ScreenPoint(x: 0.25, y: 0.5)), s, grounder: g).get()
            #expect(r.point == ScreenPoint(x: 410, y: 310) && r.via == "relative" && g.groundCalls == 1)
            g.probability = 0.2
            #expect((try? await Self.resolve(Target(mark: "another knob", relative: ScreenPoint(x: 0.25, y: 0.5)), s, grounder: g).get()) == nil,
                    "an uncertain mark gives no point either")
        }

        @Test func aPointInsideARememberedMarkSaysTheMarkWasRemembered() async throws {
            let d = FakeDesktop()
            let g = FakeGrounder()
            g.groundRect = ScreenRect(x: 400, y: 300, width: 40, height: 20)
            let resolver = Resolver(desktop: d, grounder: g)
            let s = snap([], windows: [Self.document])
            let dial = Target(mark: "dial", relative: ScreenPoint(x: 0.25, y: 0.5))
            #expect(try await resolver.resolve(dial, in: s, app: d.app).0.via == "relative")
            // The control moves while its window keeps its size: the remembered place is stale, and says where it came from.
            g.groundRect = ScreenRect(x: 500, y: 300, width: 40, height: 20)
            let stale = try await resolver.resolve(dial, in: s, app: d.app).0
            #expect(stale.via == "mark-cache" && stale.point == ScreenPoint(x: 410, y: 310) && g.groundCalls == 1)
            #expect(try await resolver.resolve(Target(mark: "dial"), in: s, app: d.app).0.via == "mark-cache")
            resolver.forgetMarks(app: d.app)
            let fresh = try await resolver.resolve(dial, in: s, app: d.app).0
            #expect(fresh.via == "relative" && fresh.point == ScreenPoint(x: 510, y: 310) && g.groundCalls == 2)
        }

        /// A step that used a remembered mark and missed its expectation drops the mark, also when it clicked a point
        /// inside it: the next use looks again instead of clicking the stale place for the rest of the session.
        @Test func aMissedExpectationAfterAPointInARememberedMarkGroundsAgain() async {
            let d = FakeDesktop()
            d.mutate { $0.elements = [el("e1", "AXStaticText", "Level", frame: ScreenRect(x: 10, y: 10, width: 80, height: 24))] }
            let g = FakeGrounder()
            g.groundRect = ScreenRect(x: 400, y: 300, width: 40, height: 20)
            let engine = TaskEngine(desktop: d, planner: nil, grounder: g)
            let dial = Target(mark: "dial", relative: ScreenPoint(x: 0.25, y: 0.5))
            func click(expecting expect: Condition?) async {
                _ = await engine.run(program: Program(steps: [Step(id: 1, action: .click, target: dial, expect: expect, timeoutMs: 200)]),
                                     request: GoalRequest(app: "Fake", goal: "turn the dial"))
            }
            await click(expecting: nil)
            #expect(g.groundCalls == 1 && d.performed.contains(.click(ScreenPoint(x: 410, y: 310))))
            g.groundRect = ScreenRect(x: 500, y: 300, width: 40, height: 20)
            await click(expecting: .exists(Target(role: "AXStaticText", label: "Level 7")))
            #expect(g.groundCalls == 1, "the second click used the remembered mark")
            await click(expecting: nil)
            #expect(g.groundCalls == 2 && d.performed.last == .click(ScreenPoint(x: 510, y: 310)), "\(d.performed)")
        }

        @Test func aPointInAHitUnderADialogIsRefusedButOneInsideASheetIsTheSheets() async throws {
            let d = FakeDesktop()
            d.ocrBoxes = [TextBox(text: "Export", frame: ScreenRect(x: 400, y: 300, width: 60, height: 14), confidence: 1)]
            var back = Self.document
            back.isFocused = false
            let panel = WindowInfo(ref: "w2", title: "", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 300, height: 200), isFocused: true)
            // The text was found in the document window, which an untitled panel in front blocks: the point is not under it,
            // so it resolves; a dialog over the point refuses it.
            let free = try await Self.resolve(Target(text: "Export", relative: ScreenPoint(x: 0.5, y: 0.5)), snap([], windows: [back, panel]), desktop: d).get()
            #expect(free.point == ScreenPoint(x: 430, y: 307))
            var over = panel
            over.frame = ScreenRect(x: 350, y: 250, width: 300, height: 200)
            d.ocrBoxes = [TextBox(text: "Export", frame: ScreenRect(x: 120, y: 80, width: 60, height: 14), confidence: 1)]
            let hidden = await Self.resolve(Target(text: "Export", relative: ScreenPoint(x: 0.5, y: 0.5)), snap([], windows: [back, over]), desktop: d)
            #expect((try? hidden.get()) != nil, "text outside the dialog's frame is not under it")
            d.ocrBoxes = [TextBox(text: "Export", frame: ScreenRect(x: 400, y: 300, width: 60, height: 14), confidence: 1)]
            let under = await Self.resolve(Target(text: "Export", relative: ScreenPoint(x: 0.5, y: 0.5)), snap([], windows: [back, over]), desktop: d)
            #expect((try? under.get())?.point == ScreenPoint(x: 430, y: 307), "text read in the focused dialog is the dialog's")
            // In a window with a sheet, text inside the sheet is reachable; text beside it is behind the sheet.
            let sheet = snap([el("e2", "AXSheet", frame: ScreenRect(x: 300, y: 250, width: 400, height: 300))], windows: [Self.document])
            #expect(try await Self.resolve(Target(text: "Export", relative: ScreenPoint(x: 0.5, y: 0.5)), sheet, desktop: d).get().point == ScreenPoint(x: 430, y: 307))
            d.ocrBoxes = [TextBox(text: "Export", frame: ScreenRect(x: 120, y: 80, width: 60, height: 14), confidence: 1)]
            let beside = await Self.resolve(Target(text: "Export", relative: ScreenPoint(x: 0.5, y: 0.5)), sheet, desktop: d)
            guard case .failure(let e) = beside, case ResolveError.blocked = e else { Issue.record("expected blocked, got \(beside)"); return }
        }

        // MARK: Drawn text

        @Test func theSameTextDrawnTwiceIsATie() async throws {
            let d = FakeDesktop()
            d.ocrBoxes = [TextBox(text: "Layer 1", frame: ScreenRect(x: 200, y: 300, width: 60, height: 14), confidence: 1),
                          TextBox(text: "Layer 10", frame: ScreenRect(x: 200, y: 330, width: 66, height: 14), confidence: 1),
                          TextBox(text: "Layer 1", frame: ScreenRect(x: 500, y: 300, width: 60, height: 14), confidence: 1)]
            let s = snap([], windows: [Self.document])
            let detail = try #require(Self.ambiguity(await Self.resolve(Target(text: "Layer 1"), s, desktop: d)))
            #expect(detail.contains("(230,307)") && detail.contains("(530,307)") && !detail.contains("Layer 10"))
            // A label that names no element falls back to the drawn text, with the same rule.
            #expect(Self.ambiguity(await Self.resolve(Target(role: "AXButton", label: "Layer 1"), s, desktop: d)) != nil)
            #expect(Self.ambiguity(await Self.resolve(Target(text: "Layer 1", relative: ScreenPoint(x: 0.5, y: 0.5)), s, desktop: d)) != nil)
            // A visual choice may settle it; an unavailable judge is said so.
            let g = FakeGrounder()
            g.chooseIndex = 1
            #expect(try await Self.resolve(Target(text: "Layer 1"), s, desktop: d, grounder: g).get().point == ScreenPoint(x: 530, y: 307))
            g.chooseError = ModelError.unavailable("offline")
            #expect(Self.ambiguity(await Self.resolve(Target(text: "Layer 1"), s, desktop: d, grounder: g))?.contains("no visual choice") == true)
        }

        @Test func theShortestCaptionWinsAndOneBoxReadTwiceIsOne() async throws {
            let d = FakeDesktop()
            let box = ScreenRect(x: 200, y: 300, width: 60, height: 14)
            d.ocrBoxes = [TextBox(text: "Layer 10", frame: ScreenRect(x: 200, y: 330, width: 66, height: 14), confidence: 1),
                          TextBox(text: "Layer 1", frame: box, confidence: 1), TextBox(text: "Layer 1", frame: box, confidence: 0.4)]
            let r = try await Self.resolve(Target(text: "Layer 1"), snap([], windows: [Self.document]), desktop: d).get()
            #expect(r.frame == box && r.via == "ocr")
        }

        // MARK: Label patterns

        @Test func aLabelPatternIsCompiledOnce() {
            let cache = MatcherCache()
            for i in 0..<200 { #expect(cache.matcher("Speichern|Save").score(["Element \(i)", "Sichern"]) == 4) }
            #expect(cache.matcher("Open.*").score(["Öffnen …"]) == 4)
            #expect(cache.compiled == 2)
        }

        @Test func aMatcherScoresAsBefore() {
            let save = LabelMatcher("Save")
            #expect(save.score(["Save"]) == 4 && save.score(["Save As…"]) == 2.5 && save.score(["Unsaved"]) == nil && save.score([]) == nil)
            #expect(LabelMatcher("OK").score(["Dokument"]) == nil, "a partial match covers whole words")
            // A pattern that is no regex is compared as plain text.
            let literal = LabelMatcher("C++ (beta")
            #expect(literal.score(["C++ (beta"]) == 4 && literal.score(["About C++ (beta) builds"]) == 2.5 && literal.score(["C"]) == nil)
        }

        @Test func aLargeSnapshotIsScannedWithTheSameResult() {
            var elements = (1...1500).map { el("e\($0)", $0 % 3 == 0 ? "AXButton" : "AXStaticText", "Item \($0)") }
            elements[1200] = el("e1201", "AXButton", "Exportieren …")
            let s = snap(elements, windows: [Self.document])
            let before = Resolver.matchers.compiled
            let ranked = Resolver.candidates(for: Target(role: "AXButton", label: "Export.*", window: "Doc"), in: s)
            #expect(ranked.first?.element.ref == "e1201" && ranked.count == 1)
            // Other suites compile their own patterns meanwhile: far fewer than one per element is the point.
            #expect(Resolver.matchers.compiled - before < 200)
        }
    }
}
