import Testing
@testable import RCUCore


@Test func rectIntersectionAndUnion() {
    let a = ScreenRect(x: 0, y: 0, width: 10, height: 10), b = ScreenRect(x: 5, y: 5, width: 10, height: 10)
    #expect(a.intersection(b) == ScreenRect(x: 5, y: 5, width: 5, height: 5))
    #expect(a.union(b) == ScreenRect(x: 0, y: 0, width: 15, height: 15))
    #expect(a.intersection(ScreenRect(x: 20, y: 20, width: 1, height: 1)) == nil)
}
