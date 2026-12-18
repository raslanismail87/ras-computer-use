import Foundation
import RCUCore
@testable import RCUServer
import Testing

@Suite("Natural cursor server helpers")
struct NaturalCursorServerTests {
    @Test func foveaNormalizedRectPadsAndClampsInsideWindow() throws {
        let win = ScreenRect(x: 100, y: 50, width: 1000, height: 800)
        let strokeBox = ScreenRect(x: 500, y: 400, width: 40, height: 20)
        let rect = try #require(SharedPictureCapture.foveaNormalizedRect(actionBounds: strokeBox, in: win))
        // Centered around (520, 410) -> norm (0.42, 0.45), padded to >= 136x120 pt.
        #expect(abs((rect.x + rect.width * 0.5) - 0.42) < 0.01)
        #expect(abs((rect.y + rect.height * 0.5) - 0.45) < 0.01)
        #expect(rect.width * win.width >= 120 && rect.height * win.height >= 120)

        // Outside the window returns nil.
        #expect(SharedPictureCapture.foveaNormalizedRect(actionBounds: ScreenRect(x: 1500, y: 1500, width: 10, height: 10), in: win) == nil)
    }

    @Test func lookAndActParseFlipHAndFovea() throws {
        let opts = try GoalArguments.lookOptions(["flip_h": .bool(true)])
        #expect(opts.flipHorizontal)
        #expect(GoalArguments.parseImageMode(.string("fovea")) == .fovea)
    }

    @Test func actCriticPromotesImageModeToFovea() throws {
        let promoted = try GoalArguments.act([
            "program": .string("1 hover cursor+(5,0) 0"),
            "critic": .string("  check cursor alignment  "),
        ])
        #expect(promoted.critic == "check cursor alignment")
        #expect(promoted.imageMode == .fovea)

        let explicitFull = try GoalArguments.act([
            "program": .string("1 hover cursor+(5,0) 0"),
            "image": .string("full"),
            "critic": .string("check whole window"),
        ])
        #expect(explicitFull.imageMode == .full)

        let blankCritic = try GoalArguments.act([
            "program": .string("1 hover cursor+(5,0) 0"),
            "critic": .string("   "),
        ])
        #expect(blankCritic.critic == nil)
        #expect(blankCritic.imageMode == .none)
    }
}
