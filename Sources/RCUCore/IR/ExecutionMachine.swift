import Foundation

/// Explicit, guarded execution lifecycle state machine for a single run.
/// Rejects illegal jumps (e.g., `idle` -> `completed` or mutating from `paused`) and records a bounded trace.
public struct ExecutionMachine: Sendable {
    public enum State: Equatable, Hashable, Sendable {
        case idle
        case observing
        case compiling
        case admitting
        case simulating
        case executing(stepId: Int)
        case waiting(stepId: Int)
        case verifying
        case paused(String)
        case needsAttention(String)
        case completed(GoalStatus)
        case failed(String)

        public var isTerminal: Bool {
            switch self {
            case .completed, .failed: return true
            default: return false
            }
        }
    }

    public struct Transition: Equatable, Sendable {
        public var from: State
        public var to: State
        public var timestamp: Date

        public init(from: State, to: State, timestamp: Date = Date()) {
            self.from = from
            self.to = to
            self.timestamp = timestamp
        }
    }

    public struct IllegalTransition: Error, Equatable, Sendable, CustomStringConvertible {
        public var from: State
        public var to: State

        public var description: String {
            "illegal execution state transition from \(from) to \(to)"
        }
    }

    public private(set) var state: State
    public private(set) var trace: [Transition]
    public let maxTraceEntries: Int

    public init(initial: State = .idle, maxTraceEntries: Int = 256) {
        self.state = initial
        self.trace = []
        self.maxTraceEntries = max(1, maxTraceEntries)
    }

    /// Returns true if moving from `from` to `to` is permitted by the execution contract.
    public static func isAllowed(from: State, to: State) -> Bool {
        if from.isTerminal { return false }
        switch (from, to) {
        case (.idle, .observing), (.idle, .compiling), (.idle, .failed):
            return true
        case (.observing, .compiling), (.observing, .verifying), (.observing, .paused),
             (.observing, .needsAttention), (.observing, .failed):
            return true
        case (.compiling, .admitting), (.compiling, .failed):
            return true
        case (.admitting, .simulating), (.admitting, .executing), (.admitting, .verifying),
             (.admitting, .needsAttention), (.admitting, .failed):
            return true
        case (.simulating, .executing), (.simulating, .observing), (.simulating, .verifying),
             (.simulating, .needsAttention), (.simulating, .failed):
            return true
        case (.executing, .executing), (.executing, .waiting), (.executing, .observing),
             (.executing, .verifying), (.executing, .paused), (.executing, .needsAttention),
             (.executing, .failed):
            return true
        case (.waiting, .executing), (.waiting, .observing), (.waiting, .verifying),
             (.waiting, .paused), (.waiting, .needsAttention), (.waiting, .failed):
            return true
        case (.verifying, .completed), (.verifying, .observing), (.verifying, .executing),
             (.verifying, .paused), (.verifying, .needsAttention), (.verifying, .failed):
            return true
        // Resume from pause or attention requires fresh observation/re-admission (never jumps straight to mutating).
        case (.paused, .observing), (.paused, .failed):
            return true
        case (.needsAttention, .observing), (.needsAttention, .completed(.needsHelp)),
             (.needsAttention, .completed(.needsConfirmation)), (.needsAttention, .failed):
            return true
        default:
            return false
        }
    }

    /// Advances the state machine if allowed; otherwise leaves `state` untouched and throws `IllegalTransition`.
    @discardableResult
    public mutating func transition(to next: State, at timestamp: Date = Date()) throws -> Transition {
        guard Self.isAllowed(from: state, to: next) else {
            throw IllegalTransition(from: state, to: next)
        }
        let edge = Transition(from: state, to: next, timestamp: timestamp)
        state = next
        trace.append(edge)
        if trace.count > maxTraceEntries {
            trace.removeFirst(trace.count - maxTraceEntries)
        }
        return edge
    }
}
