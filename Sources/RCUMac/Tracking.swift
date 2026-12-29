import Foundation
import RCUCore

struct TextSearch: Sendable {
    let label: String
    let area: ScreenRect
    let surface: Surface

    init(_ search: TextRegion, view: LiveView, surface: Surface) throws {
        self.label = search.text
        area = try view.screen(search.within)
        self.surface = surface
    }

    static func select(_ label: String, area: ScreenRect, controls: Catalog, words: Catalog) throws -> Anchor? {
        func candidates(_ list: Catalog) -> [Anchor] {
            list.items.filter {
                area.contains($0.center) && $0.landmark.name.localizedCaseInsensitiveCompare(label) == .orderedSame
            }
        }
        let visible = candidates(words)
        let native = candidates(controls)
        guard visible.count <= 1, native.count <= 1, words.items.count < 90 else {
            throw DesktopError.refused("ambiguous destination")
        }
        if let item = native.first {
            if let word = visible.first {
                guard item.landmark.frame.contains(word.center) else {
                    throw DesktopError.refused("text and control disagree")
                }
                if let context = word.context, context.localizedCaseInsensitiveCompare(label) != .orderedSame {
                    throw DesktopError.refused("inexact label in search area")
                }
            } else if controls.partial {
                throw DesktopError.destinationChanged("incomplete search without visual confirmation")
            }
            return item
        }
        guard let word = visible.first else { return nil }
        guard word.context?.localizedCaseInsensitiveCompare(label) == .orderedSame else {
            throw DesktopError.refused("inexact label in search area")
        }
        return word
    }

    func find(in image: Picture) async throws -> Anchor? {
        try await Deadline.raceThrowing(nanoseconds: 550_000_000, timeoutError: DesktopError.timeout("local target search"))
        {
            let scene = try Scene.read(surface.pid)
            guard scene.surface == surface else { throw DesktopError.destinationChanged("search window changed") }
            let crop = try image.cropped(to: area)
            async let controls = Catalog.read(scene, view: crop.view, find: label)
            var words = Catalog(bounds: area)
            try words.addWords(crop, matching: label, in: scene)
            let native = await controls
            try OperationContext.checkLive()
            guard let match = try Self.select(label, area: area, controls: native, words: words) else { return nil }
            let hit = try Control.hit(match.center, on: surface)
            if let bound = match.control {
                guard bound.same(hit) else { throw DesktopError.destinationChanged("cannot confirm unique owner") }
            } else {
                _ = try VisualLock(image, at: match.center)
            }
            try surface.check([match.center])
            return match
        }
    }
}

actor DragGuide {
    enum Source: Sendable {
        case control(Control)
        case visual(VisualLock, Control?)
        case text(Anchor, VisualLock, Control?)
        case reveal(TextSearch)
    }

    let source: Source
    let camera: Camera
    let surface: Surface
    let view: LiveView
    let verifyRisk: @Sendable ([String]) throws -> Void
    private var acquired: Anchor?
    private var feature: VisualLock?

    init?(
        gesture: Gesture, shown: ViewState, camera: Camera,
        verifyRisk: @escaping @Sendable ([String]) throws -> Void
    ) throws {
        guard case .drag(_, _, _, _, let tracking) = gesture.action, let end = gesture.end else { return nil }
        surface = gesture.surface
        view = shown.view
        self.camera = camera
        self.verifyRisk = verifyRisk
        switch tracking {
        case .reveal(let query):
            try verifyRisk([query.text])
            source = .reveal(try TextSearch(query, view: shown.view, surface: gesture.surface))
        case .visual:
            guard let old = shown.picture else { throw DesktopError.refused("missing visual target") }
            source = .visual(try VisualLock(old, at: end.point), end.control)
        case nil:
            guard let anchor = end.anchor else { return nil }
            if let control = anchor.control {
                source = .control(control)
            } else {
                guard let old = shown.picture else { throw DesktopError.refused("missing text target") }
                source = .text(anchor, try VisualLock(old, at: end.point), end.control)
            }
        }
    }

    private func revealed(_ search: TextSearch, at cursor: ScreenPoint, deadline: Double) async throws -> Anchor {
        let until = min(deadline, Clock.now + 2)
        var since = Clock.now
        var candidate: Anchor?
        while Clock.now < until {
            try OperationContext.checkLive()
            try surface.checkContact([cursor])
            let picture = try await camera.sample(since: since)
            since = Clock.now
            if let match = try await search.find(in: picture) {
                if let acquired {
                    guard acquired.control.matches(match.control), acquired.riskNames == match.riskNames else {
                        throw DesktopError.destinationChanged("revealed item replaced")
                    }
                    if let feature {
                        guard try feature.locate(in: picture).distance(to: match.center) < 5 else {
                            throw DesktopError.destinationChanged("revealed item changed")
                        }
                    }
                }
                if let candidate, candidate.center.distance(to: match.center) <= 1,
                    candidate.control.matches(match.control), candidate.riskNames == match.riskNames
                {
                    guard Clock.now < until else { break }
                    if acquired == nil {
                        acquired = match
                        if match.control == nil { feature = try VisualLock(picture, at: match.center) }
                    }
                    return match
                }
                candidate = match
            } else {
                if candidate != nil { throw DesktopError.destinationChanged("revealed label disappeared") }
                let mark = camera.frames.mark
                await camera.frames.wait(after: mark, ms: min(65, Int((until - Clock.now) * 1000)))
            }
        }
        throw DesktopError.timeout("could not confirm a stable destination")
    }

    func resolve(from cursor: ScreenPoint, deadline: Double) async throws -> ScreenPoint {
        try OperationContext.checkLive()
        try surface.check([cursor])
        let p: ScreenPoint
        var names = [String]()
        var expected: Control?
        var checkOwner = true
        switch source {
        case .control(let control):
            let live = try control.refresh()
            guard let bounds = live.frame, let frame = Anchor.visibleFrame(bounds, in: view.bounds) else {
                throw DesktopError.destinationChanged("control left the view")
            }
            p = frame.center
            expected = live
        case .visual(let feature, let owner):
            let current = try await camera.sample(since: Clock.now)
            p = try feature.locate(in: current)
            expected = owner
        case .text(let anchor, let feature, let owner):
            let current = try await camera.sample(since: Clock.now)
            p = try feature.locate(in: current)
            let scene = try Scene.read(surface.pid)
            guard scene.surface == surface else { throw DesktopError.destinationChanged("window changed during drag") }
            var found = Catalog(bounds: view.bounds)
            try found.addWords(current, matching: anchor.landmark.name, in: scene)
            let matches = found.items.filter {
                $0.landmark.name.localizedCaseInsensitiveCompare(anchor.landmark.name) == .orderedSame
                    && (anchor.context == nil || $0.context == anchor.context)
            }
            guard matches.count == 1, matches[0].center.distance(to: p) < 5 else {
                throw DesktopError.destinationChanged("text destination changed or ambiguous")
            }
            names = matches[0].riskNames
            expected = owner
        case .reveal(let search):
            let match = try await revealed(search, at: cursor, deadline: deadline)
            p = match.center
            names = match.riskNames
            expected = match.control
            checkOwner = expected != nil
        }
        try OperationContext.checkLive()
        guard view.bounds.contains(p) else { throw DesktopError.destinationChanged("destination outside picture") }
        let live = try Control.hit(p, on: surface)
        guard !checkOwner || expected.matches(live), live?.enabled != false else {
            throw DesktopError.destinationChanged("drop destination no longer owned or enabled")
        }
        try verifyRisk(names + (live?.names ?? []))
        try surface.check([p, cursor])
        return p
    }
}
