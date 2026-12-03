import Foundation
import Testing
@testable import RCUCore

/// Where an app draws a paragraph's lines tells its alignment when the app does not report it, and only when that is
/// unambiguous. A trait that cannot be read is neither met nor missed.
@Suite struct TextLayoutTests {
    /// Pages' body column and the lines it drew (measured: a centred title, then a two-line left-aligned paragraph).
    static let column = ScreenRect(x: 413.4, y: 174, width: 602.4, height: 911)
    static func line(_ x: Double, _ maxX: Double, y: Double = 180) -> ScreenRect { ScreenRect(x: x, y: y, width: maxX - x, height: 17) }

    @Test func aShortLineWithEqualRoomOnBothSidesIsCentred() {
        #expect(TextLayout.alignment(lines: [Self.line(663.6, 765.5)], column: Self.column) == .center)
    }

    @Test func aRaggedParagraphOnTheLeftEdgeIsLeftAligned() {
        let lines = [Self.line(413.4, 1009.1), Self.line(413.4, 537.9, y: 200)]
        #expect(TextLayout.alignment(lines: lines, column: Self.column) == .left)
        #expect(TextLayout.alignment(lines: [Self.line(413.4, 537.9)], column: Self.column) == .left)
    }

    @Test func linesFlushOnBothSidesButTheLastAreJustified() {
        let lines = [Self.line(413.4, 1015.8), Self.line(413.4, 1015.8, y: 200), Self.line(413.4, 600, y: 220)]
        #expect(TextLayout.alignment(lines: lines, column: Self.column) == .justified)
    }

    @Test func justifiedLinesInsideAnInsetAreStillJustified() {
        let box = ScreenRect(x: 100, y: 100, width: 200, height: 300)
        let lines = [Self.line(104, 296, y: 104), Self.line(104, 296, y: 120), Self.line(104, 180, y: 136)]
        #expect(TextLayout.alignment(lines: lines, column: box) == .justified)
    }

    @Test func aRightAlignedLineIsRight() {
        #expect(TextLayout.alignment(lines: [Self.line(800, 1015.8)], column: Self.column) == .right)
    }

    @Test func whatTheLinesDoNotSettleIsUnknown() {
        // A line that fills the column could have any alignment.
        #expect(TextLayout.alignment(lines: [Self.line(413.4, 1012)], column: Self.column) == nil)
        // Nearly centred, but not within the tolerance, and not near either edge.
        #expect(TextLayout.alignment(lines: [Self.line(600, 760)], column: Self.column) == nil)
        // A header area one point wide measures nothing.
        #expect(TextLayout.alignment(lines: [Self.line(413, 414)], column: ScreenRect(x: 413, y: 147, width: 1, height: 17)) == nil)
        // Lines of one paragraph that disagree.
        #expect(TextLayout.alignment(lines: [Self.line(663.6, 765.5), Self.line(413.4, 537.9, y: 200)], column: Self.column) == nil)
    }

    @Test func anAlignmentTheAppDoesNotReportIsNeitherMetNorMissed() {
        var style = TextStyle(bold: true, size: 24)
        style.alignmentUnreported = true
        #expect(!style.matches(["bold", "24pt", "centered"]))
        #expect(style.unreadable(["bold", "24pt", "centered"]) != nil)
        #expect(style.unreadable(["!centered"]) != nil)
        // A trait that is read and missed is a failure, not an unknown.
        #expect(style.unreadable(["italic", "centered"]) == nil)
        #expect(style.unreadable(["bold"]) == nil, "nothing unread is asked")
        #expect(style.summary.contains("alignment not reported"))
        style.alignment = .center
        style.alignmentUnreported = false
        #expect(style.matches(["bold", "24pt", "centered"]) && style.unreadable(["centered"]) == nil)
    }
}
