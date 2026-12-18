import Foundation

/// One high-level semantic interaction observed during a user demonstration.
/// Payloads from secure fields (`AXSecureTextField`) are discarded by `SemanticDemonstrationRecorder`.
public struct DemonstratedEvent: Equatable, Hashable, Codable, Sendable {
    public enum Kind: String, Equatable, Hashable, Codable, Sendable {
        case press
        case click
        case setValue = "set_value"
        case menu
        case key
    }

    public var kind: Kind
    public var role: String?
    public var label: String?
    public var identifier: String?
    public var value: String?
    public var menuPath: [String]?
    public var isSecureField: Bool
    public var timestamp: Date

    public init(kind: Kind, role: String? = nil, label: String? = nil, identifier: String? = nil,
                value: String? = nil, menuPath: [String]? = nil, isSecureField: Bool = false,
                timestamp: Date = Date()) {
        self.kind = kind
        self.role = role
        self.label = label
        self.identifier = identifier
        self.value = value
        self.menuPath = menuPath
        self.isSecureField = isSecureField || role == "AXSecureTextField"
        self.timestamp = timestamp
    }
}

/// Records observed human semantic interactions into a `Skill` **candidate** starting at `0` independently
/// verified runs (`uses = 0`, `successes = 0`, `verifiedBranches = [:]`), per master plan §7.5.
/// Never eligible for automatic replay until independently verified `>= 2` times.
public final class SemanticDemonstrationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recording = false
    private var events: [DemonstratedEvent] = []
    public let maxEvents: Int

    public init(maxEvents: Int = 200) {
        self.maxEvents = max(1, maxEvents)
    }

    public var isRecording: Bool { lock.withLock { recording } }

    public func start() {
        lock.withLock {
            events.removeAll()
            recording = true
        }
    }

    public func stop() {
        lock.withLock { recording = false }
    }

    public func clear() {
        lock.withLock { events.removeAll() }
    }

    public func recordedEvents() -> [DemonstratedEvent] {
        lock.withLock { events }
    }

    /// Appends an observed event while recording. Strips all values from secure password fields and skips
    /// raw keystrokes directed at secure fields.
    public func record(_ event: DemonstratedEvent) {
        lock.withLock {
            guard recording, events.count < maxEvents else { return }
            var clean = event
            if clean.isSecureField || clean.role == "AXSecureTextField" {
                clean.isSecureField = true
                clean.value = nil
                if clean.kind == .key { return }
            }
            events.append(clean)
        }
    }

    /// Converts the recorded events into a `.candidate` `Skill` with `0` verified runs.
    /// Text inputs on secure fields are converted into an explicit `escalate` handoff placeholder instead of storing secrets.
    public func buildCandidateSkill(app: String, appVersion: String? = nil, template: String,
                                    doneWhen: Condition? = nil, language: String? = "en",
                                    now: Date = Date()) -> Skill {
        let snapshot = lock.withLock { events }
        var steps: [Step] = []
        var nextId = 1
        var paramIndex = 1
        var params: [String: String] = [:]

        for ev in snapshot {
            let target = (ev.role != nil || ev.label != nil || ev.identifier != nil)
                ? Target(role: ev.role, label: ev.label, identifier: ev.identifier)
                : nil
            switch ev.kind {
            case .press:
                guard let target else { continue }
                steps.append(Step(id: nextId, action: .press, target: target))
            case .click:
                guard let target else { continue }
                steps.append(Step(id: nextId, action: .click, target: target))
            case .setValue:
                if ev.isSecureField {
                    steps.append(Step(id: nextId, action: .escalate, text: "enter secret value into secure field"))
                } else {
                    guard let target else { continue }
                    let pName = "input\(paramIndex)"
                    paramIndex += 1
                    // Never persist demonstrated personal field values as default parameter values (P3-06).
                    params[pName] = ""
                    steps.append(Step(id: nextId, action: .set, target: target, text: "{\(pName)}"))
                }
            case .menu:
                guard let path = ev.menuPath, !path.isEmpty else { continue }
                steps.append(Step(id: nextId, action: .menu, menu: path))
            case .key:
                guard let combo = ev.value, !combo.isEmpty else { continue }
                steps.append(Step(id: nextId, action: .key, text: combo))
            }
            nextId += 1
        }

        let program = Program(template: template, params: params, steps: steps, handlers: [], doneWhen: doneWhen)
        var skill = Skill(
            id: "demo-\(UUID().uuidString.prefix(8).lowercased())",
            app: app,
            appVersion: appVersion,
            language: language,
            template: template,
            program: program,
            fingerprints: [:],
            uses: 0,
            successes: 0,
            created: now,
            lastUsed: now
        )
        skill.verifiedBranches = [:]
        return skill
    }
}
