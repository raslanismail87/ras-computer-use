import CoreGraphics
import Foundation
import RCUCore
import Testing
@testable import RCUMac

@Suite struct PictureTests {
    private func image(mark: Bool) throws -> Picture {
        let c = try #require(CGContext(data: nil, width: 512, height: 384, bitsPerComponent: 8, bytesPerRow: 0,
                                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        c.setFillColor(gray: 1, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: 512, height: 384))
        if mark {
            c.setFillColor(gray: 0, alpha: 1)
            c.fill(CGRect(x: 80, y: 288, width: 64, height: 48))
        }
        return try Picture(image: #require(c.makeImage()), bounds: .init(x: -600, y: 300, width: 256, height: 192))
    }

    @Test func changeUsesTopLeftPixelsInReturnedView() throws {
        let old = try image(mark: false)
        let next = try image(mark: true)
        let view = try next.display(detail: nil).view
        #expect(next.change(from: old, in: view) == "Changed pixels near [40,24]–[72,48]")
        #expect(next.change(from: next, in: view) == nil)
        #expect(!old.matches(next, at: .init(x: -545, y: 336)))
        #expect(old.matches(next, at: .init(x: -415, y: 421)))
        #expect(!old.matches(next, at: .init(x: 0, y: 0)))
    }

    @Test func occlusionIsOrderedAndPointSpecific() {
        let behind = Windows.WindowRecord(id: 20, pid: 44, layer: 0, bounds: CGRect(x: 0, y: 0, width: 810, height: 500), onScreen: true)
        let menu = Windows.WindowRecord(id: 9, pid: 44, layer: 101, bounds: CGRect(x: 12, y: 50, width: 74, height: 260), onScreen: true)
        #expect(Surface.top(.init(x: 20, y: 93), in: [menu, behind]) == 9)
        #expect(Surface.top(.init(x: 99, y: 93), in: [menu, behind]) == 20)
        #expect(Surface.top(.init(x: -1, y: 93), in: [menu, behind]) == nil)
    }
}
