import Foundation
import RCUCore
import Testing
@testable import RCUMac

@Suite struct VisualSearchTests {
    private let image = ScreenRect(x: -500, y: 120, width: 400, height: 200)
    private let line = CGRect(x: 0.1, y: 0.7, width: 0.8, height: 0.1)
    private let first = CGRect(x: 0.1, y: 0.7, width: 0.2, height: 0.1)
    private let last = CGRect(x: 0.7, y: 0.7, width: 0.2, height: 0.1)

    @Test func nativeSearchFindsAlternateNamesAndRoles() {
        let names = ["Mirror options", "Mirror", "Spiegeln", "mirrorButton"]
        #expect(Catalog.matchingName(names, role: "AXButton", query: "mirror") == "Mirror")
        #expect(Catalog.matchingName(names, role: "AXButton", query: "SPIEG") == "Spiegeln")
        #expect(Catalog.matchingName(names, role: "AXButton", query: "button") == "mirrorButton")
        #expect(Catalog.matchingName([], role: "AXTextField", query: "textfield") == "")
        #expect(Catalog.matchingName(names, role: "AXButton", query: "print") == nil)
    }

    @Test func findUsesTheMatchedWordAndKeepsRiskContext() throws {
        var list = Catalog()
        let text = "Open Export Share"
        list.addLine(text, confidence: 0.5, query: "share", box: line, image: image, visible: { _ in true }) {
            #expect(text[$0] == "Share")
            return last
        }
        let item = try #require(list.items.first)
        #expect(list.items.count == 1)
        #expect(item.landmark.name == "Share")
        #expect(item.riskNames == ["Share", text])
        #expect(item.control == nil)
        #expect(item.center.distance(to: ScreenPoint(x: -180, y: 170)) < 0.01)
    }

    @Test func repeatedLabelsKeepDistinctReferences() throws {
        var list = Catalog()
        let text = "Öffnen  Öffnen"
        for _ in 0..<2 {
            list.addLine(text, confidence: 0.5, query: "öffnen", box: line, image: image, visible: { _ in true }) {
                $0.lowerBound == text.startIndex ? first : last
            }
        }
        let shown = list.items.map(\.landmark)
        #expect(shown.count == 2)
        #expect(throws: DesktopError.self) { try Landmark.resolve("Öffnen", in: shown) }
        #expect(try Landmark.resolve("@2", in: shown) == 1)
    }

    @Test func hybridSearchCoalescesOnlyWordsOwnedByTheNativeButton() throws {
        let button = Landmark(role: "Button", name: "Mirror options",
                              frame: ScreenRect(x: -470, y: 145, width: 140, height: 45))
        var list = Catalog(items: [Anchor(landmark: button, control: nil)])
        let text = "Mirror Mirror"
        list.addLine(text, confidence: 0.5, query: "Mirror", box: line, image: image, visible: { _ in true },
                     owns: { item, point in item.landmark == button && button.frame.contains(point) }) {
            $0.lowerBound == text.startIndex ? first : last
        }
        let shown = list.items.map(\.landmark)
        #expect(shown.map(\.name) == ["Mirror options", "Mirror"])
        #expect(try Landmark.resolve("Mirror", in: shown) == 1)

        list.addLine("Mirror", confidence: 0.5, query: "Mirror", box: first, image: image,
                     visible: { _ in true }, owns: { _, _ in false }, locate: { _ in nil })
        #expect(list.items.count == 3)
    }

    @Test func visualResultsAndHintsStayBounded() {
        var list = Catalog()
        for i in 0..<120 {
            let name = "Option \(i)"
            list.addLine(name, confidence: 0.5, query: name, box: first, image: image,
                         visible: { _ in true }, locate: { _ in nil })
            list.hint(name + "\nextra")
        }
        #expect(list.items.count == 90)
        #expect(list.hints.count == 8)
        #expect(list.hints.first == "Option 0 extra")
    }

    @Test func uncertainReadingsNeverReceiveNumbers() {
        var list = Catalog()
        for (text, query, confidence, location) in [
            ("Export Share", "Share", Float(0.5), nil as CGRect?),
            ("Share Export", "Share", 0.5, line),
            ("Share Share", "Share", 0.5, first),
            ("enregistrcr", "Enregistrer", 0.5, first),
            ("Mirror", "Mirror", 0.4, first),
            ("Shared", "Share", 0.5, first),
        ] {
            list.addLine(text, confidence: confidence, query: query, box: line, image: image,
                         visible: { _ in true }, locate: { _ in location })
            #expect(list.hints.contains(text))
        }
        #expect(list.items.isEmpty)
    }

    @Test func offscreenAndCoveredWordsAreExcludedBeforeNumbering() {
        var list = Catalog(bounds: ScreenRect(x: -300, y: 120, width: 200, height: 200))
        list.addLine("Open", confidence: 0.5, query: "Open", box: first, image: image,
                     visible: { _ in true }, locate: { _ in nil })
        list.addLine("Mirror", confidence: 0.5, query: "Mirror", box: last, image: image,
                     visible: { _ in false }, locate: { _ in nil })
        list.addLine("Rotate", confidence: 0.5, query: "Rotate", box: last, image: image,
                     visible: { _ in true }, locate: { _ in nil })
        #expect(list.items.map(\.landmark.name) == ["Rotate"])
        #expect(list.hints.isEmpty)
    }

    @Test func pendingContactsCannotFollowAControlOutsideTheCrop() {
        let moved = ScreenRect(x: -115, y: 145, width: 40, height: 30)
        let inside = ScreenRect(x: -145, y: 145, width: 50, height: 30)
        #expect(Anchor.visibleFrame(moved, in: image) == nil)
        #expect(Anchor.visibleFrame(inside, in: image)?.width == 45)
    }
}

@Suite struct TextDestinationTests {
    private let area = ScreenRect(x: 0, y: 0, width: 250, height: 180)

    private func label(_ y: Double, context: String? = "Folder") -> Anchor {
        let region = ScreenRect(x: 20, y: y, width: 80, height: 22)
        return Anchor(landmark: .init(role: "Text", name: "Folder", frame: region), control: nil, context: context)
    }

    @Test func partialResultsNeedIndependentAgreement() throws {
        let cut = Catalog(items: [label(40)], partial: true)
        #expect(throws: DesktopError.self) { try TextSearch.select("Folder", area: area, controls: cut, words: Catalog()) }
        let same = Catalog(items: [label(42)])
        #expect(try TextSearch.select("Folder", area: area, controls: cut, words: same)?.center == label(40).center)
        let other = Catalog(items: [label(95)])
        #expect(throws: DesktopError.self) { try TextSearch.select("Folder", area: area, controls: cut, words: other) }
    }

    @Test func rejectTwinsAndPartialWords() throws {
        let twins = Catalog(items: [label(35), label(75)])
        #expect(throws: DesktopError.self) { try TextSearch.select("Folder", area: area, controls: Catalog(), words: twins) }
        let another = Catalog(items: [label(55, context: "Folder options")])
        #expect(throws: DesktopError.self) { try TextSearch.select("Folder", area: area, controls: Catalog(), words: another) }
        let offscreen = Catalog(items: [label(205)])
        #expect(try TextSearch.select("Folder", area: area, controls: Catalog(), words: offscreen) == nil)
    }
}
