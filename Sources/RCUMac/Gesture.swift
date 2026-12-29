import Foundation
import RCUCore

struct Aim: Sendable {
    let point: ScreenPoint
    let width: Double
    let control: Control?
    let words: [String]
    let visual: Bool
    let anchor: Anchor?

    init(_ target: Target, shown: ViewState, surface: Surface) throws {
        let anchor: Anchor?
        let p: ScreenPoint
        switch target {
        case .point(let pixel):
            p = try shown.view.screen(pixel)
            anchor = nil
        case .name(let label):
            let index = try Landmark.resolve(label, in: shown.catalog.items.map(\.landmark))
            let item = shown.catalog.items[index]
            anchor = item
            if let bound = item.control {
                let fresh = try bound.refresh()
                guard let box = fresh.frame, let frame = Anchor.visibleFrame(box, in: shown.view.bounds) else {
                    throw DesktopError.destinationChanged("control left the shown view")
                }
                p = frame.center
            } else {
                p = item.center
            }
        }
        let live = try Control.hit(p, on: surface)
        if let bound = anchor?.control, !bound.same(live) {
            throw DesktopError.destinationChanged("the control no longer owns that point")
        }
        if let live, live.interactive && !live.enabled { throw DesktopError.refused("disabled control") }
        let box = live?.frame
        point = p
        let nativeWidth = box.map { min($0.width, $0.height) }
        if anchor == nil, live?.interactive != true {
            width = min(nativeWidth ?? 80, shown.picture?.targetWidth(at: p) ?? 20)
        } else {
            width = nativeWidth ?? 20
        }
        control = live
        words = (live?.names ?? []) + (anchor?.riskNames ?? shown.catalog.items.filter {
            $0.landmark.frame.contains(p)
        }.flatMap(\.riskNames))
        visual = anchor?.control == nil
        self.anchor = anchor
    }

    func verify(_ surface: Surface) throws {
        guard try control.matches(Control.hit(point, on: surface)) else {
            throw DesktopError.destinationChanged("control changed during approach")
        }
    }
}

struct Gesture: Sendable {
    let surface: Surface
    let start: Aim
    let end: Aim?
    let points: [ScreenPoint]
    let action: Action

    init(action: Action, shown: ViewState, surface: Surface) throws {
        self.surface = surface
        self.action = action
        let targets = action.targets
        let aims = try targets.enumerated().map { index, target -> Aim? in
            if case .point = target, index != 0, index != targets.count - 1 { return nil }
            return try Aim(target, shown: shown, surface: surface)
        }
        guard let first = aims.first, let start = first else { throw DesktopError.refused("missing target") }
        self.start = start
        end = aims.count > 1 ? aims[aims.count - 1] : nil
        points = try zip(aims, targets).map { aim, target in
            if let aim { return aim.point }
            guard case .point(let p) = target else { throw DesktopError.refused("missing point") }
            return try shown.view.screen(p)
        }
    }

    func perform(_ hand: Hand, shown: ViewState, camera: Camera,
                 verifyRisk: @escaping @Sendable ([String]) throws -> Void) async throws -> String {
        if case .move(_, let via) = action {
            let waypoint = try via.map { try shown.view.screen($0) }
            try surface.check([waypoint, start.point].compactMap { $0 })
            if let waypoint {
                try await hand.move(waypoint, width: 10, straight: true, check: surface.checkDuringGesture)
                try surface.check([start.point])
                try start.verify(surface)
            }
            try await hand.move(start.point, width: start.width, straight: via != nil, check: surface.checkDuringGesture)
            return "pointer moved"
        }
        let samples: [Motion.Sample]?
        if case .drag(_, _, _, let duration, _) = action {
            samples = try Motion.drag(points, durationMs: duration, hz: Hand.refresh(at: start.point))
        } else { samples = nil }
        let path = samples?.map(\.point) ?? points
        try surface.check(path)
        let guide = try DragGuide(gesture: self, shown: shown, camera: camera, verifyRisk: verifyRisk)
        let scroll = try ScrollObservation(gesture: self, shown: shown, camera: camera)
        let visual = [start, end].compactMap { $0 }.filter(\.visual)
        guard visual.isEmpty || shown.picture != nil else {
            throw DesktopError.destinationChanged("no picture for visual contact")
        }
        let began = Clock.now
        async let sample: Picture? = visual.isEmpty ? nil : camera.sample(fresh: Clock.now - camera.time > 0.1)
        try await hand.move(start.point, width: start.width, check: surface.checkDuringGesture)
        if let old = shown.picture, let fresh = try await sample {
            for target in visual where !old.matches(fresh, at: target.point) {
                throw DesktopError.destinationChanged("target pixels changed. No press.")
            }
            if camera.time > began {
                guard let latest = camera.latest(), latest.view == old.view else {
                    throw DesktopError.destinationChanged("cannot verify the latest picture. No press.")
                }
                for target in visual where target.control?.interactive != true && !old.matches(latest, at: target.point) {
                    throw DesktopError.destinationChanged("surface changed during approach. No press.")
                }
            }
        }
        let landing: Hand.Guard = {
            try surface.check(path)
            try start.verify(surface)
            try end?.verify(surface)
        }
        let contact: Action
        if case .fill = action { contact = .click(.point(start.point), .left, 1, []) }
        else { contact = action }
        if let message = try await scroll?.beforeScroll() { return message }
        var resolve: Hand.Destination?
        if let guide { resolve = { point, limit in try await guide.resolve(from: point, deadline: limit) } }
        var progress: Hand.ScrollCheck?
        if let scroll { progress = { done in try await scroll.check(done) } }
        return try await hand.contact(contact, at: points, landing: landing, duringDrag: { try surface.checkContact(path) },
                                      prepared: samples, guide: resolve, checkPath: { try surface.check($0) }, scrollCheck: progress)
    }
}
