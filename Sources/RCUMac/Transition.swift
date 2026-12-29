import Foundation
import RCUCore

extension Scene {
    var windowState: WindowState {
        WindowState(id: surface?.logical, dialog: surface?.dialog == true, menu: surface?.floating == true)
    }

    func satisfies(_ condition: WaitCondition, from old: ViewState, focus: Control?) -> Bool {
        let changed = condition == .textFocus && focus?.text == true && focus?.enabled == true &&
            focus?.isSameElement(as: old.focus) == false && focus?.belongs(to: self) == true
        return condition.matches(previous: old.scene.windowState, current: windowState, newTextFocus: changed)
    }
}

struct Transition {
    enum Step: Equatable {
        case capture
        case poll(Int)
        case settle(Int)
    }

    let condition: WaitCondition
    let deadline: Double
    private let previous: ViewState
    private let area: ScreenRect?
    private let before: Raster?
    private var matched: WindowState?
    private var editor: Control?

    init?(_ wait: ObservationWait?, previous: ViewState?, now: Double = Clock.now) {
        guard let wait, let previous else { return nil }
        condition = wait.condition
        self.previous = previous
        let rect = wait.region.flatMap { try? previous.view.screen($0) }
        area = rect
        if let rect, let picture = previous.picture { before = try? Raster(picture, in: rect, limit: 96) }
        else { before = nil }
        deadline = wait.deadline(from: now, turnDeadline: OperationContext.current?.deadlineUptime)
    }

    private func stillMatches(_ scene: Scene, _ focus: Control?) -> Bool {
        matched == scene.windowState && (condition != .textFocus || editor?.isSameElement(as: focus) == true)
    }

    private func regionChanged(_ scene: Scene, _ picture: Picture?) -> Bool {
        guard scene.surface == previous.scene.surface, let before, let area, let picture,
              let current = try? Raster(picture, in: area, limit: 96) else { return false }
        return current.changed(from: before)
    }

    mutating func probe(_ scene: Scene, focus: Control?, picture: Picture? = nil, now: Double = Clock.now) -> Step {
        let remaining = Int(ceil((deadline - now) * 1000))
        if condition == .regionChange {
            guard scene.surface == previous.scene.surface, before != nil else { matched = nil; return .capture }
            if matched != nil || remaining <= 0 { return .capture }
            if regionChanged(scene, picture) {
                matched = scene.windowState
                return .capture
            }
            return .poll(min(60, remaining))
        }
        if scene.satisfies(condition, from: previous, focus: focus) {
            if stillMatches(scene, focus) { return .capture }
            matched = nil
            if remaining > 0 {
                matched = scene.windowState
                editor = focus
                if remaining > 1 { return .settle(min(100, remaining)) }
            }
            return .capture
        }
        matched = nil
        let current = scene.windowState
        if remaining <= 0 || ((current.dialog || current.menu) && current != previous.scene.windowState) {
            return .capture
        }
        return .poll(min(60, remaining))
    }

    func report(_ scene: Scene, focus: Control?, picture: Picture? = nil) -> String {
        let satisfies = condition == .regionChange ? regionChanged(scene, picture) : scene.satisfies(condition, from: previous, focus: focus)
        if stillMatches(scene, focus) && satisfies {
            return "Wait · \(condition.rawValue) observed"
        }
        let reason = Clock.now >= deadline ? "within the time limit" : "before the window changed"
        return "Wait · \(condition.rawValue) not observed \(reason). Inspect this frame."
    }
}
