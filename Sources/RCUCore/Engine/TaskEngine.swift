import Foundation

package enum Target: Sendable, Equatable {
    case point(ScreenPoint)
    case name(String)
}

package struct TextRegion: Sendable, Equatable {
    package let text: String
    package let within: ScreenRect

    package init(text: String, within: ScreenRect) {
        self.text = text
        self.within = within
    }
}

package enum DragTracking: Sendable, Equatable {
    case visual
    case reveal(TextRegion)

    package var isReveal: Bool {
        if case .reveal = self { return true }
        return false
    }
}

package enum Action: Sendable, Equatable {
    case click(Target, MouseButton, Int, [Modifier])
    case move(Target, via: ScreenPoint? = nil)
    case drag([Target], MouseButton, [Modifier], Int?, tracking: DragTracking? = nil)
    case scroll(Target, Int, Int, [Modifier], until: TextRegion? = nil)
    case key(KeyCombo)
    case type(String)
    case fill(Target, String)
    case choose(Int)

    package var targets: [Target] {
        switch self {
        case .click(let p, _, _, _), .move(let p, _), .scroll(let p, _, _, _, _), .fill(let p, _): [p]
        case .drag(let path, _, _, _, _): path
        default: []
        }
    }

    package var search: TextRegion? {
        switch self {
        case .drag(_, _, _, _, .reveal(let region)), .scroll(_, _, _, _, let region?): region
        default: nil
        }
    }

    package func requiresTextFocus(commands: [MenuCommand]) -> Bool {
        switch self {
        case .type: return true
        case .key(let combo): return combo.editsFocusedText
        case .choose(let i):
            guard i > 0, i <= commands.count else { return false }
            return commands[i - 1].shortcut.flatMap(KeyCombo.init(parsing:))?.editsFocusedText == true
        default: return false
        }
    }

    package var createsDocument: Bool {
        if case .key(let key) = self { return key == KeyCombo(key: "n", modifiers: [.command]) }
        return false
    }

    package var wantsEditor: Bool {
        if case .type = self { return true }
        return false
    }
}

extension KeyCombo {
    package var editsFocusedText: Bool {
        let key = SafetyGate.canonical(self)
        return key.modifiers == [.command] && ["a", "v"].contains(key.key)
    }
}

package struct Turn: Sendable {
    package var app: String?
    package var frame: String?
    package var actions: [Action]
    package var allow: Set<RiskClass>
    package var zoom: ScreenPoint?
    package var find: String?
    package var menu: Int?
    package var window: UInt32?
    package var wait: ObservationWait?
    package var keepZoom: Bool

    package init(app: String? = nil, frame: String? = nil, actions: [Action] = [], allow: Set<RiskClass> = [],
                 zoom: ScreenPoint? = nil, find: String? = nil, menu: Int? = nil, window: UInt32? = nil,
                 wait: ObservationWait? = nil, keepZoom: Bool = false) {
        self.app = app
        self.frame = frame
        self.actions = actions
        self.allow = allow
        self.zoom = zoom
        self.find = find
        self.menu = menu
        self.window = window
        self.wait = wait
        self.keepZoom = keepZoom
    }
}

package struct Landmark: Sendable, Equatable {
    package let role: String
    package let name: String
    package let frame: ScreenRect
    package let state: String?

    package init(role: String, name: String, frame: ScreenRect, state: String? = nil) {
        self.role = role
        self.name = name
        self.frame = frame
        self.state = state
    }

    package static func resolve(_ label: String, in shown: [Landmark]) throws -> Int {
        if label.first == "@" {
            guard let n = Int(label.dropFirst()), n > 0, n <= shown.count else {
                throw DesktopError.elementGone("unknown reference")
            }
            return n - 1
        }
        let matches = shown.indices.filter { shown[$0].name.localizedCaseInsensitiveCompare(label) == .orderedSame }
        guard !matches.isEmpty else { throw DesktopError.elementGone("target not shown. Inspect the returned frame or use find.") }
        guard matches.count == 1 else { throw DesktopError.refused("more than one match. Use a specific @number.") }
        return matches[0]
    }
}

package struct Observation: Sendable {
    package var text: String
    package var image: Data?
    package var view: LiveView
    package var controls: [Landmark]
    package var commands: [MenuCommand]

    package init(_ text: String, image: Data?, view: LiveView, controls: [Landmark] = [], commands: [MenuCommand] = []) {
        self.text = text
        self.image = image
        self.view = view
        self.controls = controls
        self.commands = commands
    }

    func validate(_ actions: [Action], wait: ObservationWait? = nil) throws {
        if let region = wait?.region { _ = try view.screen(region) }
        for (i, action) in actions.enumerated() {
            if let search = action.search {
                let area = try view.screen(search.within)
                guard i == actions.count - 1 else { throw DesktopError.refused("finish the batch with the search") }
                let expected: ScreenPoint
                switch action.targets.last {
                case .point(let p): expected = try view.screen(p)
                case .name(let name): expected = controls[try Landmark.resolve(name, in: controls)].frame.center
                case nil: throw DesktopError.refused("missing search point")
                }
                guard area.contains(expected) else {
                    throw DesktopError.refused("search point outside region")
                }
            }
            if case .move(_, let via?) = action { _ = try view.screen(via) }
            if case .choose(let i) = action {
                guard i > 0, i <= commands.count, commands[i-1].enabled, !commands[i-1].alternate else {
                    throw DesktopError.refused("command unavailable in this menu")
                }
            }
            for target in action.targets {
                switch target {
                case .name(let name): _ = try Landmark.resolve(name, in: controls)
                case .point(let p): _ = try view.screen(p)
                }
            }
        }
    }
}

package struct Reply: Sendable {
    package let text: String
    package let image: Data?
    package let stopped: Bool
    package init(text: String, image: Data?, stopped: Bool) { self.text = text; self.image = image; self.stopped = stopped }
}

package protocol DesktopIO: Actor {
    func begin(_ query: String?, stop: OperationSignal) async throws
    func inspect(_ turn: Turn) async throws -> Observation
    func admit(_ actions: [Action]) throws
    func perform(_ action: Action, next: Action?, allow: Set<RiskClass>) async throws -> String
    func end() async
}

package actor TaskEngine {
    package static let confirmPacingMs = 250
    package static let commandPacingMs = 250

    package static func isDocumentCommand(_ key: KeyCombo, commands: [MenuCommand], headings: [String]) -> Bool {
        guard key.modifiers.contains(.command) else { return false }
        let matches = commands.filter { $0.shortcut.flatMap(KeyCombo.init(parsing:)).map { SafetyGate.canonical($0) } == SafetyGate.canonical(key) }
        return matches.isEmpty || matches.contains { headings.prefix(2).contains($0.path.first ?? "") }
    }

    private let desktop: any DesktopIO
    private var frame: (id: String, picture: Observation)?
    private var stop = OperationSignal()
    private var busy = false
    private var serial: UInt64 = 0
    private let session = UUID().uuidString.prefix(6).lowercased()

    package init(desktop: any DesktopIO) { self.desktop = desktop }

    package func close() async {
        stop.revoke("session ended")
        frame = nil
        await desktop.end()
    }

    private func expire(_ id: String) async {
        if frame?.id == id && !busy { await close() }
    }

    package func run(_ turn: Turn) async throws -> Reply {
        guard !busy, let operation = OperationContext.current else { throw DesktopError.refused("desktop unavailable") }
        busy = true
        defer { busy = false }
        try OperationContext.checkLive()
        if let id = turn.frame {
            guard frame?.id == id else { throw DesktopError.refused("stale frame. No actions sent.") }
        } else {
            guard turn.actions.isEmpty else { throw DesktopError.refused("inspect the app first") }
            await close()
            stop = OperationSignal()
        }

        let signal = operation.signal
        let life = stop
        let link = life.addRevocationWaiter { [weak life] in
            signal.revoke(life?.revocationReason ?? "observation invalidated", interruption: life?.interruption)
        }
        defer { life.removeRevocationWaiter(link) }
        if let shown = frame {
            try signal.check()
            try shown.picture.validate(turn.actions, wait: turn.wait)
            try await desktop.admit(turn.actions)
        }
        frame = nil
        var results = [String]()
        var issue: String?
        var stage = DispatchStage.untouched
        do {
            try signal.check()
            if turn.frame == nil { try await desktop.begin(turn.app, stop: life) }
            for (i, action) in turn.actions.enumerated() {
                try OperationContext.checkLive()
                let next = i + 1 < turn.actions.count ? turn.actions[i + 1] : nil
                stage = .started
                let receipt = try await desktop.perform(action, next: next, allow: turn.allow)
                results.append(receipt)
                stage = .untouched
            }
        } catch {
            issue = String(describing: error)
            if let failure = error as? ActionFailure { stage = failure.stage }
        }

        let progress = "Processed \(results.count)/\(turn.actions.count)"
        let summary = turn.actions.isEmpty ? "" : ([progress] + results).joined(separator: " · ") + "\n"
        if issue != nil && results.count < turn.actions.count {
            issue = "Action \(results.count+1): \(stage.rawValue) " + (issue ?? "")
        }
        do {
            try OperationContext.checkLive()
            if turn.frame == nil, let issue { throw DesktopError.failed(issue) }
            var observation = turn
            if issue != nil { observation.wait = nil }
            let picture = try await desktop.inspect(observation)
            try OperationContext.checkLive()
            serial += 1
            let id = session + "-" + String(serial)
            frame = (id, picture)
            DispatchQueue.global().asyncAfter(deadline: .now() + 120) { [weak self] in Task { await self?.expire(id) } }
            let message = (issue.map { "Stopped · \($0)\n" } ?? "") + "frame \(id) · " + picture.text
            return Reply(text: summary + message, image: picture.image, stopped: issue != nil)
        } catch {
            let reason = signal.revocationReason ?? String(describing: error)
            let message = issue.map { $0.hasSuffix(reason) ? $0 : $0 + " · " + reason } ?? reason
            await close()
            return Reply(text: summary + "Stopped · \(message)\nNo frame.", image: nil, stopped: true)
        }
    }
}
