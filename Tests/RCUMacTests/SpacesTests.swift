import CoreGraphics
import Testing
@testable import RCUMac

/// Bringing an app forward takes the person to the Space of the window input needs, and only when it is elsewhere.
@Suite struct SpacesTests {
    static func window(_ id: CGWindowID, _ placement: WindowServer.Placement, layer: Int = 0) -> WindowServer.Window {
        WindowServer.Window(id: id, title: "", layer: layer, bounds: CGRect(x: 0, y: 0, width: 400, height: 300), placement: placement)
    }

    @Test func theWindowInputNeedsIsFollowedToItsSpace() {
        let windows = [Self.window(1, .onScreen), Self.window(2, .otherSpace)]
        #expect(Spaces.away(window: 2, among: windows) == 2)
        #expect(Spaces.away(window: 1, among: windows) == nil, "it is on screen")
    }

    @Test func withoutAWindowNamedTheAppIsFollowedOnlyWhenNoneOfItsWindowsIsShown() {
        #expect(Spaces.away(window: nil, among: [Self.window(1, .onScreen), Self.window(2, .otherSpace)]) == nil)
        #expect(Spaces.away(window: nil, among: [Self.window(3, .notShown), Self.window(2, .otherSpace)]) == 2)
        #expect(Spaces.away(window: nil, among: [Self.window(3, .notShown)]) == nil, "a closed or minimized window is no Space to go to")
        #expect(Spaces.away(window: nil, among: []) == nil)
    }

    @Test func onlyRegularWindowsCount() {
        // A floating panel on screen is not the app's document on screen, and one elsewhere is no reason to switch.
        #expect(Spaces.away(window: nil, among: [Self.window(4, .onScreen, layer: 3), Self.window(2, .otherSpace)]) == 2)
        #expect(Spaces.away(window: nil, among: [Self.window(4, .otherSpace, layer: 3)]) == nil)
        #expect(Spaces.away(window: 9, among: [Self.window(2, .otherSpace)]) == nil, "a window the window server does not list")
    }
}
