import Foundation

package enum WaitCondition: String, Sendable, CaseIterable {
    case dialog, menu, window
    case textFocus = "text_focus"
    case regionChange = "region_change"

    package func matches(previous: WindowState, current: WindowState, newTextFocus: Bool) -> Bool {
        guard current.id != nil else { return false }
        switch self {
        case .dialog: return current.dialog && (!previous.dialog || current.id != previous.id)
        case .menu: return current.menu && (!previous.menu || current.id != previous.id)
        case .window: return !current.menu && !current.dialog && current.id != previous.id
        case .textFocus: return newTextFocus && !current.menu
        case .regionChange: return false
        }
    }
}

package struct WindowState: Sendable, Equatable {
    package let id: UInt32?
    package let dialog: Bool
    package let menu: Bool

    package init(id: UInt32?, dialog: Bool = false, menu: Bool = false) {
        self.id = id
        self.dialog = dialog
        self.menu = menu
    }
}

package struct ObservationWait: Sendable, Equatable {
    package let condition: WaitCondition
    package let timeoutMs: Int
    package let region: ScreenRect?

    package init(_ condition: WaitCondition, timeoutMs: Int = 1600, region: ScreenRect? = nil) {
        self.condition = condition
        self.timeoutMs = timeoutMs
        self.region = region
    }

    package func deadline(from now: Double, turnDeadline: Double?) -> Double {
        min(now + Double(timeoutMs) / 1000, (turnDeadline ?? .infinity) - 1.6)
    }
}

package enum DispatchStage: String, Sendable {
    case untouched = "No input sent."
    case moved = "Pointer moved. No press sent."
    case modifiers = "Modifier input only."
    case started = "Input may be partial. Inspect before continuing."
    case menu = "Menu dispatch attempted. Effect uncertain."
    case sent = "Input sent. Effect unverified."
    case text = "Text sent. Value unverified."
}

package struct ActionFailure: Error, Sendable, CustomStringConvertible {
    package let description: String
    package let stage: DispatchStage

    package init(_ error: any Error, stage: DispatchStage) {
        description = String(describing: error)
        self.stage = stage
    }
}
