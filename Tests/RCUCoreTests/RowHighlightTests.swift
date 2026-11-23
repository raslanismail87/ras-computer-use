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
    let names = (0..<3).map { UIElement(ref: "e\($0)", role: "AXGroup", title: ["Inbox", "Archive", "Background"][$0],
                                        frame: ScreenRect(x: 100, y: Double(400 + $0 * 27), width: 214, height: 27), depth: 4, windowRef: "w1") }
    let icons = (0..<3).map { UIElement(ref: "i\($0)", role: "AXGroup", title: "eye",
                                        frame: ScreenRect(x: 60, y: Double(400 + $0 * 27), width: 22, height: 27), depth: 4, windowRef: "w1") }
    let s = snap(names + icons)
    #expect(RowHighlight.rows(of: names[1], in: s)?.map(\.ref) == ["e0", "e1", "e2"])
    #expect(RowHighlight.rows(of: icons[1], in: s) == nil)
    #expect(RowHighlight.rows(of: names[1], in: snap(Array(names.prefix(2)))) == nil)
}

@Suite struct RowHighlightWatchTests {
    static func watch(_ d: FakeDesktop, row: Int, timeoutMs: Int = 700) async -> (RowHighlight.Check, Double) {
        d.pixelWatch = true
        let start = DispatchTime.now()
        let check = await RowHighlight.confirm(row, rows: frames, window: nil, app: d.app, desktop: d, timeoutMs: timeoutMs)
        return (check, Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6)
    }

    @Test func aListThatDrawsNoHighlightIsUnreadableOnlyAfterTheWholeWatch() async {
        // A list with nothing selected shows no highlight until the click is drawn, so none seen yet is no verdict.
        let d = FakeDesktop()
        d.captureImage = listImage(highlight: nil)
        let (check, ms) = await Self.watch(d, row: 1, timeoutMs: 400)
        #expect(check == .unreadable)
        #expect(ms >= 390, "gave up after \(ms) ms")
    }

    @Test func aHighlightThatAppearsShortlyAfterTheClickConfirmsTheRow() async {
        let d = FakeDesktop()
        d.captureImage = listImage(highlight: nil)
        Task {
            try? await Task.sleep(nanoseconds: 80_000_000)
            d.captureImage = listImage(highlight: 1)
        }
        let (check, ms) = await Self.watch(d, row: 1)
        #expect(check == .confirmed && ms < 600)
    }

    @Test func aHighlightASlowAppDrawsLateStillConfirmsTheRow() async {
        // Nothing was selected before; the first click also activates the window, and the row lights up 320 ms later.
        let d = FakeDesktop()
        d.captureImage = listImage(highlight: nil)
        Task {
            try? await Task.sleep(nanoseconds: 320_000_000)
            d.captureImage = listImage(highlight: 1)
        }
        let (check, ms) = await Self.watch(d, row: 1)
        #expect(check == .confirmed, "watched for \(ms) ms")
    }

    @Test func aHighlightSeenElsewhereIsWatchedUntilItMovesOrTheTimeoutEnds() async {
        let moving = FakeDesktop()
        moving.captureImage = listImage(highlight: 0)
        Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            moving.captureImage = listImage(highlight: 2)
        }
        let (moved, _) = await Self.watch(moving, row: 2, timeoutMs: 1500)
        #expect(moved == .confirmed, "a highlight on another row shows the list draws one: it is waited for")
        let stuck = FakeDesktop()
        stuck.captureImage = listImage(highlight: 0)
        let (check, ms) = await Self.watch(stuck, row: 2, timeoutMs: 400)
        #expect(check == .notMoved && ms >= 390)
    }

    @Test func rowsThatDoNotChangeAreNotCapturedAgain() async {
        let d = FakeDesktop()
        d.captureImage = listImage(highlight: 0)
        let (check, _) = await Self.watch(d, row: 2, timeoutMs: 400)
        #expect(check == .notMoved)
        // One look, and one more once the watch runs (a change drawn while it started is not missed).
        #expect(d.captures == 2, "\(d.captures) captures of an unchanged list")
        // Each change is looked at once.
        let moving = FakeDesktop()
        moving.captureImage = listImage(highlight: nil)
        Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            moving.captureImage = listImage(highlight: 0)
            try? await Task.sleep(nanoseconds: 100_000_000)
            moving.captureImage = listImage(highlight: 2)
        }
        let (moved, _) = await Self.watch(moving, row: 2, timeoutMs: 1500)
        #expect(moved == .confirmed && moving.captures <= 4, "\(moving.captures) captures")
    }

    @Test func aRowIsClickedAgainOnlyWhileItIsStillThere() async throws {
        let rows = (0..<3).map { UIElement(ref: "e\($0 + 1)", role: "AXGroup", title: ["Inbox", "Archive", "Notes"][$0],
                                           frame: frames[$0], depth: 4, windowRef: "w1") }
        let d = FakeDesktop()
        d.toolkit = "qt"
        d.pixelWatch = true
        d.captureImage = listImage(highlight: 0)
        d.mutate { $0.elements = rows }
        var reclicks = 0
        let kept = try await VerifiedOps.confirmRowSelected(rows[2], in: snap(rows), app: d.app, desktop: d, timeoutMs: 150) { reclicks += 1 }
        #expect(kept == .notSelected && reclicks == 1)
        // The click removed the row: whatever now lies under its old place is not clicked.
        d.mutate { $0.elements = Array(rows.prefix(2)) }
        reclicks = 0
        let gone = try await VerifiedOps.confirmRowSelected(rows[2], in: snap(rows), app: d.app, desktop: d, timeoutMs: 150) { reclicks += 1 }
        #expect(gone == .unreadable && reclicks == 0)
    }

    @Test func aRowAlreadyHighlightedIsConfirmedWithoutAWatch() async {
        let d = FakeDesktop()
        d.captureImage = listImage(highlight: 2)
        let (check, _) = await Self.watch(d, row: 2)
        #expect(check == .confirmed && d.watchesStarted == 0 && d.captures == 1)
    }

    @Test func aWatchThatIsSlowToStartDoesNotOutlastTheTimeout() async {
        let d = FakeDesktop()
        d.captureImage = listImage(highlight: nil)
        d.watchStartMs = 3000
        let (check, ms) = await Self.watch(d, row: 1, timeoutMs: 300)
        #expect(check == .unreadable && ms < 900, "returned after \(ms) ms")
    }

    @Test func withoutAPixelWatchOneLookDecides() async {
        let d = FakeDesktop()
        d.captureImage = listImage(highlight: 0)
        let check = await RowHighlight.confirm(2, rows: frames, window: nil, app: d.app, desktop: NoWatchDesktop(d), timeoutMs: 400)
        #expect(check == .unreadable && d.captures == 1, "a highlight elsewhere seen once is no reason to click again")
    }
}

/// A desktop whose screen cannot be watched.
private final class NoWatchDesktop: DesktopIO, @unchecked Sendable {
    let base: FakeDesktop
    init(_ base: FakeDesktop) { self.base = base }
    func frontmostApp() async -> AppRef? { base.app }
    func resolveApp(_ query: String?) async throws -> AppRef { base.app }
    func launch(_ query: String) async throws -> AppRef { base.app }
    func activate(_ app: AppRef) async throws {}
    func snapshot(_ app: AppRef, options: SnapshotOptions) async throws -> Snapshot { try await base.snapshot(app, options: options) }
    func menuIndex(_ app: AppRef) async throws -> [MenuCommand] { [] }
    func capture(_ target: CaptureTarget) async throws -> CapturedImage { try await base.capture(target) }
    func encodeJPEG(_ image: CapturedImage, maxSide: Int, quality: Double) throws -> Data { Data() }
    func ocr(_ region: ScreenRect, in app: AppRef?) async throws -> [TextBox] { [] }
    func events(for app: AppRef) async -> AsyncStream<UIEvent> { await base.events(for: app) }
    func watchRegion(_ rect: ScreenRect) async throws -> any RegionWatch { throw DesktopError.unsupported("watchRegion") }
    func perform(_ action: PrimitiveAction, on app: AppRef, preference: DeliveryPreference) async throws -> ActionOutcome {
        try await base.perform(action, on: app, preference: preference)
    }
    func fileExists(_ path: String) -> Bool { false }
    func fileStamp(_ path: String) -> FileStamp? { nil }
    func textStyle(_ app: AppRef, element: ElementHandle?, text: String) async throws -> TextStyle { try await base.textStyle(app, element: element, text: text) }
}
