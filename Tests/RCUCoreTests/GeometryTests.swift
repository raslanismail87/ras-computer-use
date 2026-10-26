import Testing
@testable import RCUCore

@Test func capturedImagePixelToPointIsExact() {
    let img = CapturedImage(width: 800, height: 600, pixels: [], origin: ScreenPoint(x: 100.5, y: 33), scale: 2)
    let p = img.screenPoint(px: 400, 300)
    #expect(p == ScreenPoint(x: 300.5, y: 183))
    let back = img.pixel(of: p)
    #expect(back.x == 400 && back.y == 300)
    #expect(img.frame == ScreenRect(x: 100.5, y: 33, width: 400, height: 300))
}

@Test func rectIntersectionAndUnion() {
    let a = ScreenRect(x: 0, y: 0, width: 10, height: 10), b = ScreenRect(x: 5, y: 5, width: 10, height: 10)
    #expect(a.intersection(b) == ScreenRect(x: 5, y: 5, width: 5, height: 5))
    #expect(a.union(b) == ScreenRect(x: 0, y: 0, width: 15, height: 15))
    #expect(a.intersection(ScreenRect(x: 20, y: 20, width: 1, height: 1)) == nil)
}
