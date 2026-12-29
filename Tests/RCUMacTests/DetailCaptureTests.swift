import CoreGraphics
import CoreVideo
import Foundation
import RCUCore
import Testing
@testable import RCUMac

@Suite struct DetailCaptureTests {
    @Test func attachedPanelUsesOnlyItsRegionOnTheContainingDisplay() {
        let screen = CGRect(x: -1600, y: 20, width: 1600, height: 900)
        let parent = CGRect(x: -1500, y: 100, width: 1200, height: 760)
        let panel = CGRect(x: -1260, y: 125, width: 208, height: 106)
        #expect(CaptureLayout.panelRegion(panel, enclosing: [parent], display: screen) ==
                CGRect(x: 340, y: 105, width: 208, height: 106))
        #expect(CaptureLayout.panelRegion(parent, enclosing: [panel], display: screen) == nil)
        #expect(CaptureLayout.panelRegion(panel, enclosing: [panel], display: screen) == nil)
        #expect(CaptureLayout.panelRegion(panel, enclosing: [parent], display: screen.offsetBy(dx: 400, dy: 0)) == nil)
    }

    let window = ScreenRect(x: -1901, y: -97, width: 1801, height: 419)
    let detail = ScreenRect(x: -580, y: -38, width: 480, height: 360)

    private func buffer(_ layout: CaptureLayout, format: OSType = kCVPixelFormatType_32BGRA) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, layout.width, layout.height, format,
                                         [kCVPixelBufferBytesPerRowAlignmentKey: 128] as CFDictionary, &pixelBuffer) == kCVReturnSuccess)
        return try #require(pixelBuffer)
    }

    @Test(arguments: [1, 2])
    func nativeDetailKeepsIndividualPixelsAtNegativeOriginAndFarEdge(scale: Int) throws {
        let layout = try CaptureLayout(window: window, detail: detail, nativeScale: Double(scale))
        #expect(layout.width == 1801 * scale)
        #expect(layout.height == 419 * scale)
        let sample = try buffer(layout)
        try #require(CVPixelBufferLockBaseAddress(sample, []) == kCVReturnSuccess)
        let stride = CVPixelBufferGetBytesPerRow(sample)
        let base = try #require(CVPixelBufferGetBaseAddress(sample))
        base.initializeMemory(as: UInt8.self, repeating: 0xff, count: stride * layout.height)
        let first = scale * (59 * stride + 1321 * 4)
        base.storeBytes(of: UInt8(0x11), toByteOffset: first, as: UInt8.self)
        base.storeBytes(of: UInt8(0x22), toByteOffset: first + 4, as: UInt8.self)
        base.storeBytes(of: UInt8(0x33), toByteOffset: first + stride, as: UInt8.self)
        base.storeBytes(of: UInt8(0x44), toByteOffset: (layout.height - 1) * stride + (layout.width - 1) * 4, as: UInt8.self)
        CVPixelBufferUnlockBaseAddress(sample, [])

        let raw = try #require(layout.picture(sample))
        let shown = try raw.display(detail: detail)
        #expect(shown.view == LiveView(bounds: detail, width: 480 * scale, height: 360 * scale))
        #expect(try shown.view.screen(.init(x: 0, y: 0)) == ScreenPoint(x: -580, y: -38))
        #expect(try shown.view.screen(.init(x: Double(scale), y: Double(scale))) == ScreenPoint(x: -579, y: -37))
        let data = try #require(shown.image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        #expect(CFDataGetLength(data) == 480 * 360 * scale * scale * 4)
        #expect(bytes[0] == 0x11 && bytes[4] == 0x22)
        #expect(bytes[shown.image.bytesPerRow] == 0x33)
        #expect(bytes[CFDataGetLength(data) - 4] == 0x44)
    }

    @Test func closeUpDoesNotReuseDiscardedDetail() throws {
        let normal = try CaptureLayout(window: window, detail: nil, nativeScale: 2)
        #expect(normal.width == 2560)
        let zoom = try CaptureLayout(window: window, detail: detail, nativeScale: 2)
        let ordinary = try buffer(normal)
        #expect(zoom.picture(ordinary) == nil)
        let wrongFormat = try buffer(zoom, format: kCVPixelFormatType_32ARGB)
        #expect(zoom.picture(wrongFormat) == nil)
        let raw = try #require(normal.picture(ordinary))
        #expect(throws: DesktopError.self) { try raw.display(detail: detail) }
    }

    @Test func evidenceIsImmutableAndOnlyMatchesAtSameScaleAndPosition() throws {
        let a = try CaptureLayout(window: window, detail: detail, nativeScale: 2)
        let sample = try buffer(a)
        func paint(_ byte: UInt8) throws {
            try #require(CVPixelBufferLockBaseAddress(sample, []) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(sample, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(sample))
            base.initializeMemory(as: UInt8.self, repeating: byte, count: CVPixelBufferGetBytesPerRow(sample) * a.height)
        }
        try paint(255)
        let shown = try #require(a.picture(sample))
        let again = try #require(a.picture(sample))
        #expect(shown.matches(again, at: detail.center))
        var moved = detail
        moved.x -= 1
        let shifted = try CaptureLayout(window: window, detail: moved, nativeScale: 2)
        let shiftedPicture = try #require(shifted.picture(sample))
        #expect(!shown.matches(shiftedPicture, at: detail.center))
        let smaller = try CaptureLayout(window: window, detail: detail, nativeScale: 1)
        let lowerResolution = try #require(smaller.picture(buffer(smaller)))
        #expect(!shown.matches(lowerResolution, at: detail.center))
        try paint(0)
        let changed = try #require(a.picture(sample))
        #expect(!shown.matches(changed, at: detail.center))
        #expect(shown.change(from: changed, in: shown.view) != nil)
    }

    @Test func invalidDetailAndOversizedNativeFramesAreRejected() throws {
        var outside = detail
        outside.x += 1
        #expect(throws: DesktopError.self) { try CaptureLayout(window: window, detail: outside, nativeScale: 2) }
        #expect(throws: DesktopError.self) { try CaptureLayout(window: window, detail: detail, nativeScale: .nan) }
        let huge = ScreenRect(x: -1901, y: -97, width: 4096, height: 4096)
        #expect(throws: DesktopError.self) { try CaptureLayout(window: huge, detail: detail, nativeScale: 2) }
        #expect(try CaptureLayout(window: huge, detail: nil, nativeScale: 2).width == 2560)
    }
}
