import CoreGraphics
import Testing
@testable import RCUCore
@testable import RCUMac

@Suite struct WindowPulseTests {
    static let frame = CGRect(x: 100, y: 50, width: 960, height: 480)

    @Test func aClickRegionCoversOnlyTheTilesAroundIt() {
        let g = WindowPulse.grid
        // 960 × 480 points on 48 × 48 tiles: a tile is 20 × 10 points.
        let cells = WindowPulse.cells(of: ScreenRect(x: 300, y: 150, width: 40, height: 20), in: Self.frame)
        #expect(cells == [10 * g + 10, 10 * g + 11, 11 * g + 10, 11 * g + 11])
    }

    @Test func withoutARegionTheTitleBarCountsForNothing() {
        let g = WindowPulse.grid
        let cells = WindowPulse.cells(of: nil, in: Self.frame)
        // The first 30 points are three rows of tiles.
        #expect(cells.first == 3 * g && cells.last == g * g - 1 && cells.count == (g - 3) * g)
    }

    @Test func aRegionOutsideTheWindowCoversNothing() {
        #expect(WindowPulse.cells(of: ScreenRect(x: 2000, y: 2000, width: 50, height: 50), in: Self.frame).isEmpty)
        // One that reaches past the edge is cut to the window.
        let g = WindowPulse.grid
        let cut = WindowPulse.cells(of: ScreenRect(x: 1050, y: 520, width: 200, height: 200), in: Self.frame)
        #expect(cut == [(g - 1) * g + (g - 1)])
    }

    @Test func onlyAChangeInsideTheWatchedTilesCounts() {
        let g = WindowPulse.grid
        let before = [Float](repeating: 100, count: g * g)
        var after = before
        after[5 * g + 5] = 140
        #expect(WindowPulse.differs(before, after, [5 * g + 5, 5 * g + 6]))
        #expect(!WindowPulse.differs(before, after, [20 * g + 20]))
        // Noise below the threshold is no change, and views of different sizes are never compared.
        after[5 * g + 5] = 100.5
        #expect(!WindowPulse.differs(before, after, [5 * g + 5]))
        #expect(!WindowPulse.differs(before, [Float](repeating: 0, count: 16), [0]))
    }

    static let second: UInt64 = 1_000_000_000

    @Test func theWindowActedOnLastKeepsItsStreamThroughAPause() {
        let used: UInt64 = 100 * Self.second
        // Four seconds of a host thinking: the newest pulse is still running, an older one has stopped.
        #expect(!WindowPulse.expired(lastUse: used, now: used + 4 * Self.second, newest: true, idleMs: 2_500, warmMs: 20_000))
        #expect(WindowPulse.expired(lastUse: used, now: used + 4 * Self.second, newest: false, idleMs: 2_500, warmMs: 20_000))
        // Past the warm time it stops too.
        #expect(WindowPulse.expired(lastUse: used, now: used + 21 * Self.second, newest: true, idleMs: 2_500, warmMs: 20_000))
        // Without a warm time the newest pulse is idle like any other, and a warm time never shortens the idle one.
        #expect(WindowPulse.expired(lastUse: used, now: used + 4 * Self.second, newest: true, idleMs: 2_500, warmMs: 0))
        #expect(!WindowPulse.expired(lastUse: used, now: used + 2 * Self.second, newest: true, idleMs: 2_500, warmMs: 0))
        // A use stamped after the sweep's clock reading is no idleness.
        #expect(!WindowPulse.expired(lastUse: used, now: used - Self.second, newest: false, idleMs: 2_500, warmMs: 0))
    }

    @Test func theWarmTimeIsReadWithinBounds() {
        #expect(WindowPulse.warmSetting(nil) == 20_000)
        #expect(WindowPulse.warmSetting(" ") == 20_000)
        #expect(WindowPulse.warmSetting("seven") == 20_000)
        #expect(WindowPulse.warmSetting("0") == 0)
        #expect(WindowPulse.warmSetting(" 5000 ") == 5_000)
        #expect(WindowPulse.warmSetting("-3") == 0)
        #expect(WindowPulse.warmSetting("999999") == WindowPulse.maxWarmMs)
    }
}
