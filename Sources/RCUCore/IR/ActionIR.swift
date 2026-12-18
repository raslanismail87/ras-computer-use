import Foundation

/// Provenance of a string value carried inside `ActionIR`.
public enum ValueOrigin: Equatable, Hashable, Codable, Sendable {
    /// Written literally in the plan text.
    case literal
    /// Supplied by a named parameter or caller input (`param` / `inputs`).
    case userInput(String)
    /// Captured from live untrusted UI via `read` or `scan`.
    case taintedUI(String)

    public var isTainted: Bool {
        if case .taintedUI = self { return true }
        return false
    }
}

/// String payload carrying its provenance and minimum disclosure sensitivity.
public struct TaggedValue: Equatable, Hashable, Codable, Sendable {
    public var text: String
    public var origin: ValueOrigin
    public var disclosure: DisclosurePolicy

    public init(text: String, origin: ValueOrigin = .literal, disclosure: DisclosurePolicy = .full) {
        self.text = text
        self.origin = origin
        self.disclosure = disclosure
    }
}

/// Stable, collision-free identifier for an IR instruction, including its enclosing handler/branch path.
/// Replaces arithmetic `stepKey` offsets (`60_000 + id`).
public struct IRInstructionID: Equatable, Hashable, Codable, Sendable, CustomStringConvertible, Comparable {
    public enum Scope: Equatable, Hashable, Codable, Sendable {
        case main
        case handler(Int)
    }

    public var scope: Scope
    public var stepId: Int
    public var branchPath: [Int]

    public init(scope: Scope = .main, stepId: Int, branchPath: [Int] = []) {
        self.scope = scope
        self.stepId = stepId
        self.branchPath = branchPath
    }

    public var description: String {
        let head: String
        switch scope {
        case .main: head = "m"
        case .handler(let idx): head = "h\(idx)"
        }
        if branchPath.isEmpty { return "\(head).\(stepId)" }
        return "\(head).\(stepId).b" + branchPath.map(String.init).joined(separator: ".")
    }

    public static func < (lhs: IRInstructionID, rhs: IRInstructionID) -> Bool {
        lhs.description < rhs.description
    }
}

/// Broad side-effect classification attached to every IR instruction for scheduling, simulation, and gating.
public enum IREffectKind: String, Equatable, Hashable, Codable, Sendable {
    case readOnly
    case uiMutation
    case textEntry
    case navigation
    case system
    case handoff

    public var isMutating: Bool {
        switch self {
        case .readOnly, .handoff: return false
        case .uiMutation, .textEntry, .navigation, .system: return true
        }
    }
}

/// One typed field assignment inside `IRNode.fill`.
public struct IRFillEntry: Equatable, Hashable, Codable, Sendable {
    public var target: Target
    public var value: TaggedValue

    public init(target: Target, value: TaggedValue) {
        self.target = target
        self.value = value
    }
}

/// Explicit convergence and safety bounds for `IRNode.adjust`.
public struct AdjustBounds: Equatable, Hashable, Codable, Sendable {
    public static let defaultTolerance: Double = 1.0
    public static let defaultMaxSteps: Int = 12
    public static let maxAllowedSteps: Int = 40

    public var targetValue: Double
    public var tolerance: Double
    public var maxSteps: Int

    public init(targetValue: Double, tolerance: Double = Self.defaultTolerance, maxSteps: Int = Self.defaultMaxSteps) {
        self.targetValue = targetValue
        self.tolerance = tolerance
        self.maxSteps = maxSteps
    }
}

/// Strict associated-value action representation so invalid combinations of operands are unrepresentable.
public enum IRNode: Equatable, Hashable, Codable, Sendable {
    public enum PointerKind: String, Equatable, Hashable, Codable, Sendable {
        case click, dclick, rclick, hover, drag, draw
    }

    public enum TextEntryKind: String, Equatable, Hashable, Codable, Sendable {
        case type, set, paste, select
    }

    public enum KeyKind: String, Equatable, Hashable, Codable, Sendable {
        case tap, down, up
    }

    public enum NavigationKind: Equatable, Hashable, Codable, Sendable {
        case focus
        case activate
        case scrollTo(container: Target?)
        case switchApp(TaggedValue)
        case launch(TaggedValue)
        case openFile(TaggedValue)
        case frame(target: Target?, rect: String?)
    }

    public enum ReadKind: String, Equatable, Hashable, Codable, Sendable {
        case text
        case color
    }

    case press(target: Target?)
    case pointer(kind: PointerKind, target: Target?, to: Target?, payload: TaggedValue?,
                 modifiers: [Modifier], options: [String: String], durationMs: Double?)
    case enterText(kind: TextEntryKind, target: Target?, value: TaggedValue)
    case choose(menu: [TaggedValue], fallbacks: [[TaggedValue]])
    case navigate(kind: NavigationKind, target: Target?)
    case key(kind: KeyKind, combo: TaggedValue)
    case scroll(target: Target?, deltaY: Double, deltaX: Double?, modifiers: [Modifier])
    case fill(entries: [IRFillEntry])
    case scan(target: Target?, limit: Int, variable: String)
    case adjust(target: Target?, bounds: AdjustBounds)
    case ensure(condition: Condition?, body: [IRInstruction])
    case branch(condition: Condition?, body: [IRInstruction])
    case invoke(procedure: TaggedValue)
    case verify(condition: Condition)
    case read(kind: ReadKind, target: Target?, variable: String)
    case wait(milliseconds: Double)
    case handoff(reason: TaggedValue)

    /// Returns the primary `StepAction` tag corresponding to this IR node for dual-run parity checks.
    public var legacyAction: StepAction {
        switch self {
        case .press: return .press
        case .pointer(let kind, _, _, _, _, _, _):
            switch kind {
            case .click: return .click
            case .dclick: return .dclick
            case .rclick: return .rclick
            case .hover: return .hover
            case .drag: return .drag
            case .draw: return .draw
            }
        case .enterText(let kind, _, _):
            switch kind {
            case .type: return .type
            case .set: return .set
            case .paste: return .paste
            case .select: return .select
            }
        case .choose: return .menu
        case .navigate(let kind, _):
            switch kind {
            case .focus: return .focus
            case .activate: return .activate
            case .scrollTo: return .scrollTo
            case .switchApp: return .app
            case .launch: return .launch
            case .openFile: return .openFile
            case .frame: return .frame
            }
        case .key(let kind, _):
            switch kind {
            case .tap: return .key
            case .down: return .keydown
            case .up: return .keyup
            }
        case .scroll: return .scroll
        case .fill: return .fill
        case .scan: return .scan
        case .adjust: return .adjust
        case .ensure: return .ensure
        case .branch: return .conditional
        case .invoke: return .call
        case .verify: return .wait
        case .read: return .read
        case .wait: return .wait
        case .handoff: return .escalate
        }
    }
}

/// One typed instruction inside an `IRProgram`.
public struct IRInstruction: Equatable, Hashable, Codable, Sendable {
    public var id: IRInstructionID
    public var sourceStepId: Int
    public var node: IRNode
    public var expect: Condition?
    public var timeoutMs: Int?
    public var effect: IREffectKind
    /// True when the preceding instruction enqueues window-server events and this instruction may overtake
    /// them through accessibility (so the executor must drain queued input before issuing it).
    public var requiresBarrier: Bool

    public init(id: IRInstructionID, sourceStepId: Int, node: IRNode, expect: Condition? = nil,
                timeoutMs: Int? = nil, effect: IREffectKind, requiresBarrier: Bool = false) {
        self.id = id
        self.sourceStepId = sourceStepId
        self.node = node
        self.expect = expect
        self.timeoutMs = timeoutMs
        self.effect = effect
        self.requiresBarrier = requiresBarrier
    }
}

/// Compiled interruption handler inside an `IRProgram`.
public struct IRHandler: Equatable, Hashable, Codable, Sendable {
    public var index: Int
    public var when: Condition
    public var instructions: [IRInstruction]

    public init(index: Int, when: Condition, instructions: [IRInstruction]) {
        self.index = index
        self.when = when
        self.instructions = instructions
    }
}

/// Compiled, immutable intermediate representation of a `Program`.
public struct IRProgram: Equatable, Hashable, Codable, Sendable {
    public var instructions: [IRInstruction]
    public var handlers: [IRHandler]
    public var doneWhen: Condition?
    public var template: String?
    public var params: [String: String]

    public init(instructions: [IRInstruction], handlers: [IRHandler] = [], doneWhen: Condition? = nil,
                template: String? = nil, params: [String: String] = [:]) {
        self.instructions = instructions
        self.handlers = handlers
        self.doneWhen = doneWhen
        self.template = template
        self.params = params
    }

    /// Deterministic flattening of all main instructions (including inline branches) and handler instructions.
    public var allInstructions: [IRInstruction] {
        func flatten(_ list: [IRInstruction]) -> [IRInstruction] {
            var out: [IRInstruction] = []
            for ins in list {
                out.append(ins)
                switch ins.node {
                case .branch(_, let body), .ensure(_, let body):
                    out.append(contentsOf: flatten(body))
                default:
                    break
                }
            }
            return out
        }
        return flatten(instructions) + handlers.flatMap { flatten($0.instructions) }
    }

    /// Names of every variable written by `read` or `scan` anywhere in the program.
    public var taintedVariables: Set<String> {
        var vars: Set<String> = []
        for ins in allInstructions {
            switch ins.node {
            case .read(_, _, let name), .scan(_, _, let name):
                if !name.isEmpty { vars.insert(name) }
            default:
                break
            }
        }
        return vars
    }
}
