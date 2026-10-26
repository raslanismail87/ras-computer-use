import Foundation
import Testing
@testable import RCUCore

private func listImage(highlight: Int?, rows: Int = 3) -> CapturedImage {
    let w = 120, h = rows * 30
    var px = [UInt8](repeating: 0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let i = (y * w + x) * 4
            let lit = highlight == y / 30
            let text = x > 10 && x < 10 + 15 * (y / 30 + 1) && y % 30 > 10 && y % 30 < 18
            let c: (UInt8, UInt8, UInt8) = text ? (220, 220, 220) : lit ? (76, 106, 138) : (50, 50, 50)
            px[i] = c.0; px[i + 1] = c.1; px[i + 2] = c.2; px[i + 3] = 255
        }
    }
    return CapturedImage(width: w, height: h, pixels: px, origin: ScreenPoint(x: 0, y: 0), scale: 1)
}

private let frames = (0..<3).map { ScreenRect(x: 0, y: Double($0 * 30), width: 120, height: 30) }

@Test func highlightedRowIsTheOneThatStandsApart() {
    #expect(RowHighlight.highlighted(frames, in: listImage(highlight: 1)) == 1)
    #expect(RowHighlight.highlighted(frames, in: listImage(highlight: 2)) == 2)
}

@Test func noHighlightIsUnreadableNotARow() {
    #expect(RowHighlight.highlighted(frames, in: listImage(highlight: nil)) == nil)
}

@Test func rowsAreSameSizedStackedSiblingsAndNotNarrowIcons() {
    let names = (0..<3).map { UIElement(ref: "e\($0)", role: "AXGroup", title: ["Ground", "Sky", "Background"][$0],
                                        frame: ScreenRect(x: 100, y: Double(400 + $0 * 27), width: 214, height: 27), depth: 4, windowRef: "w1") }
    let icons = (0..<3).map { UIElement(ref: "i\($0)", role: "AXGroup", title: "eye",
                                        frame: ScreenRect(x: 60, y: Double(400 + $0 * 27), width: 22, height: 27), depth: 4, windowRef: "w1") }
    let s = snap(names + icons)
    #expect(RowHighlight.rows(of: names[1], in: s)?.map(\.ref) == ["e0", "e1", "e2"])
    #expect(RowHighlight.rows(of: icons[1], in: s) == nil)
    #expect(RowHighlight.rows(of: names[1], in: snap(Array(names.prefix(2)))) == nil)
}
