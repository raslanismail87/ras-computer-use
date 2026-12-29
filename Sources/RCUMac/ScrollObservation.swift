@preconcurrency import ApplicationServices
import Foundation
import RCUCore

private struct ScrollBar: @unchecked Sendable {
    let element: AXUIElement
    let pane: AXUIElement
    let horizontal: Bool
    let initial: Double

    static func position(_ element: AXUIElement) -> Double? {
        guard let value = AX.attribute(element, kAXValueAttribute) as? NSNumber, value.doubleValue.isFinite else {
            return nil
        }
        return value.doubleValue
    }

    static func ancestors(_ start: Control?, horizontal: Bool) -> [ScrollBar] {
        let attribute = horizontal ? kAXHorizontalScrollBarAttribute : kAXVerticalScrollBarAttribute
        var node = start?.element
        var bars = [ScrollBar]()
        for _ in 0..<14 {
            guard let next = node else { break }
            if let bar = AX.element(next, attribute), let value = position(bar),
                !bars.contains(where: { CFEqual($0.element, bar) })
            {
                bars.append(ScrollBar(element: bar, pane: next, horizontal: horizontal, initial: value))
            }
            if AX.string(next, kAXRoleAttribute) == "AXWindow" { break }
            node = AX.element(next, kAXParentAttribute)
        }
        return bars
    }

    func read() throws -> Double {
        let key = horizontal ? kAXHorizontalScrollBarAttribute : kAXVerticalScrollBarAttribute
        guard let bar = AX.element(pane, key), CFEqual(element, bar), let value = Self.position(bar) else {
            throw DesktopError.destinationChanged("scroll pane changed")
        }
        return value
    }
}

actor ScrollObservation {
    private let bars: [ScrollBar]
    private let horizontal: Bool
    private let direction: Int
    private let point: ScreenPoint
    private let surface: Surface
    private let camera: Camera
    private let query: TextSearch?
    private let area: ScreenRect
    private var previous: Raster?
    private let outside: ScreenRect?
    private var outerSample: Raster?
    private var observed = 0

    init?(gesture: Gesture, shown: ViewState, camera: Camera) throws {
        guard case .scroll(_, let dx, let dy, _, let until) = gesture.action else { return nil }
        let horizontal = abs(dx) > abs(dy)
        let at = gesture.start.point
        let query = try until.map { try TextSearch($0, view: shown.view, surface: gesture.surface) }
        guard query?.area.contains(at) != false else { throw DesktopError.destinationChanged("point left search area") }
        let box = query?.area ?? ScreenRect(x: at.x - 112, y: at.y - 112, width: 224, height: 224)
        guard let area = shown.view.bounds.intersection(box) else { throw DesktopError.refused("no visible pane") }
        let bars = ScrollBar.ancestors(gesture.start.control, horizontal: horizontal)
        self.bars = bars
        self.horizontal = horizontal
        self.direction = horizontal ? dx : dy
        self.point = at
        self.area = area
        self.surface = gesture.surface
        self.camera = camera
        self.query = query
        previous = try shown.picture.map { try Raster($0, in: area, limit: 192) }
        let bounds = shown.view.bounds
        let candidates =
            horizontal
            ? [
                ScreenRect(x: area.x, y: area.minY - 68, width: area.width, height: 56),
                ScreenRect(x: area.x, y: area.maxY + 12, width: area.width, height: 56),
            ]
            : [
                ScreenRect(x: area.minX - 68, y: area.y, width: 56, height: area.height),
                ScreenRect(x: area.maxX + 12, y: area.y, width: 56, height: area.height),
            ]
        let outside = query != nil && bars.isEmpty ? candidates.first { bounds.intersection($0) == $0 } : nil
        self.outside = outside
        if let outside, let image = shown.picture { outerSample = try Raster(image, in: outside, limit: 192) }
    }

    private func panePosition() throws -> Double? {
        guard let first = bars.first else { return nil }
        for outer in bars.dropFirst() where try abs(outer.read() - outer.initial) > 0.00001 {
            throw DesktopError.destinationChanged("outer scroll pane moved")
        }
        return try first.read()
    }

    func beforeScroll() async throws -> String? {
        if let position = try panePosition(), edge(position) { return "scroll limit reached · no wheel input" }
        if let query, try await query.find(in: camera.sample(fresh: true)) != nil {
            return "text already visible · no wheel input"
        }
        return nil
    }

    private func edge(_ value: Double) -> Bool {
        direction > 0 ? value >= 1 : value <= 0
    }

    func check(_ done: Bool) async throws -> String? {
        try OperationContext.checkLive()
        try surface.checkContact([point])
        let since = Clock.now
        let mark = camera.frames.mark
        if camera.time <= since { await camera.frames.wait(after: mark, ms: 40) }
        let sample = camera.snapshot(after: since)
        let position = try panePosition()
        if let first = bars.first, let position {
            let owners = ScrollBar.ancestors(try Control.hit(point, on: surface), horizontal: horizontal)
            guard let now = owners.first, CFEqual(first.element, now.element) else {
                throw DesktopError.destinationChanged("pointer left scroll pane")
            }
            if (position - first.initial) * Double(direction) < -0.00001 {
                throw DesktopError.destinationChanged("unexpected scroll direction")
            }
        }
        if let query {
            let image: Picture
            if let sample { image = sample.picture } else { image = try await camera.sample(fresh: true) }
            if let outside, let outerSample {
                let next = try Raster(image, in: outside, limit: 192)
                if let shift = next.displacement(from: outerSample, horizontal: horizontal), abs(shift) >= 3 {
                    throw DesktopError.destinationChanged("movement detected outside scroll region")
                }
                self.outerSample = next
            }
            if try await query.find(in: image) != nil { return "text visible" }
        }
        if let position, let first = bars.first {
            let progress = String(format: "pane offset changed by %.4f", position - first.initial)
            if edge(position) { return "scroll limit · " + progress }
            if done { return progress + (query == nil ? "" : " · text not confirmed") }
        } else if let sample {
            let next = try Raster(sample.picture, in: area, limit: 192)
            if let previous, let delta = next.displacement(from: previous, horizontal: horizontal) {
                observed += delta
            }
            previous = next
        }
        if done {
            let evidence = observed == 0 ? "displacement unverified" : "local content shift observed ≈ \(observed) pt"
            return evidence + (query == nil ? "" : " · text not confirmed")
        }
        return nil
    }
}
