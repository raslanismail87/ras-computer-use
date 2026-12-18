import Foundation

/// Bounded, event-driven closed-loop micro-steering runner combining a stateful `PilotSession` (e.g. `GeminiLivePilot`),
/// `PilotCoordinator` (sequence/intent stamping, `IRAdmitter`, bounds, circuit breaker), foveated `ObservationBundle`
/// capture, deterministic execution, and an optional post-action visual critic (e.g. `ActionCritic` over
/// `gemini-decision-2`) with automatic bounded undo (`key cmd+z`).
public struct MicroSteerRunner: Sendable {
    public struct CriticVerdict: Equatable, Sendable {
        public var shouldUndo: Bool
        public var summary: String
        public var recommendation: String

        public init(shouldUndo: Bool, summary: String, recommendation: String) {
            self.shouldUndo = shouldUndo
            self.summary = summary
            self.recommendation = recommendation
        }
    }

    public struct TurnRecord: Equatable, Sendable {
        public var turn: Int
        public var obsSeq: UInt64
        public var status: String
        public var dsl: String?
        public var criticSummary: String?
        public var undone: Bool
    }

    public struct Outcome: Equatable, Sendable {
        public enum Reason: String, Equatable, Sendable {
            case done
            case escalated
            case maxTurns
            case circuitBreaker
            case cancelled
        }

        public var reason: Reason
        public var summary: String
        public var turns: [TurnRecord]
        public var undoCount: Int
    }

    public let maxTurns: Int
    public let bounds: MicroSteerBounds
    public let chunkBounds: PilotChunkBounds
    public let privacy: PrivacyPolicy
    public let attention: AttentionPolicy

    public init(maxTurns: Int = 8, bounds: MicroSteerBounds = .default,
                chunkBounds: PilotChunkBounds = .default,
                privacy: PrivacyPolicy = .full, attention: AttentionPolicy = .foreground) {
        self.maxTurns = max(1, min(64, maxTurns))
        self.bounds = bounds
        self.chunkBounds = chunkBounds
        self.privacy = privacy
        self.attention = attention
    }

    public func run(
        goal: String,
        app: AppRef,
        session: any PilotSession,
        observe: @Sendable (_ obsSeq: UInt64, _ intentRev: UInt64, _ feedback: String?, _ crop: ScreenRect?) async throws -> ObservationBundle,
        execute: @Sendable (_ dsl: String) async throws -> (succeeded: Bool, safetyBlocked: Bool, summary: String, afterJPEG: Data?),
        critique: (@Sendable (_ afterJPEG: Data, _ intent: String) async throws -> CriticVerdict?)? = nil,
        undo: @Sendable () async throws -> Void
    ) async -> Outcome {
        var coordinator = PilotCoordinator(bounds: chunkBounds, maxConsecutiveRecoveries: 2)
        var records: [TurnRecord] = []
        var feedback: String?
        var pendingCrop: ScreenRect?
        var consecutiveUndos = 0
        var totalUndos = 0

        for turn in 1...maxTurns {
            if Task.isCancelled || OperationContext.current?.signal.isRevoked == true {
                return Outcome(reason: .cancelled, summary: "cancelled before turn \(turn)", turns: records, undoCount: totalUndos)
            }
            let seq = coordinator.nextObservationSeq()
            let intentRev = coordinator.intentRevision
            let bundle: ObservationBundle
            do {
                bundle = try await observe(seq, intentRev, feedback, pendingCrop)
                pendingCrop = nil
            } catch is CancellationError {
                return Outcome(reason: .cancelled, summary: "cancelled while observing", turns: records, undoCount: totalUndos)
            } catch {
                if coordinator.circuitBreaker.recordRecovery(reason: "observe failed: \(error)") {
                    return Outcome(reason: .circuitBreaker, summary: coordinator.circuitBreaker.trippedReason ?? "\(error)", turns: records, undoCount: totalUndos)
                }
                feedback = "observation error: \(error)"
                records.append(TurnRecord(turn: turn, obsSeq: seq, status: "observe_error", dsl: nil, criticSummary: nil, undone: false))
                continue
            }

            let response: PilotResponse
            do {
                response = try await session.step(bundle: bundle)
            } catch is CancellationError {
                return Outcome(reason: .cancelled, summary: "cancelled waiting for pilot", turns: records, undoCount: totalUndos)
            } catch {
                if coordinator.circuitBreaker.recordRecovery(reason: "pilot error: \(error)") {
                    return Outcome(reason: .circuitBreaker, summary: coordinator.circuitBreaker.trippedReason ?? "\(error)", turns: records, undoCount: totalUndos)
                }
                feedback = "pilot error: \(error)"
                records.append(TurnRecord(turn: turn, obsSeq: seq, status: "pilot_error", dsl: nil, criticSummary: nil, undone: false))
                continue
            }

            switch response {
            case .done(let summary, _, _, let callId, _):
                if let callId { try? await session.ackToolCall(id: callId, name: "finish_task", outcome: ["status": "ok"]) }
                records.append(TurnRecord(turn: turn, obsSeq: seq, status: "done", dsl: nil, criticSummary: nil, undone: false))
                return Outcome(reason: .done, summary: summary, turns: records, undoCount: totalUndos)

            case .escalate(let reason, _, _, let callId):
                if let callId { try? await session.ackToolCall(id: callId, name: "escalate", outcome: ["status": "ok"]) }
                records.append(TurnRecord(turn: turn, obsSeq: seq, status: "escalated", dsl: nil, criticSummary: nil, undone: false))
                return Outcome(reason: .escalated, summary: reason, turns: records, undoCount: totalUndos)

            case .requestCrop(_, let rect, let reason, _, _, let callId):
                pendingCrop = rect
                feedback = "provided requested crop (\(reason))"
                if let callId { try? await session.ackToolCall(id: callId, name: "request_crop", outcome: ["status": "ok"]) }
                records.append(TurnRecord(turn: turn, obsSeq: seq, status: "crop", dsl: nil, criticSummary: nil, undone: false))

            case .planChunk(let dsl, let gotSeq, let gotIntent, let isComplete, let hasNext, let callId, let usage):
                switch coordinator.admitChunk(dsl: dsl, obsSeq: gotSeq, intentRevision: gotIntent,
                                              isComplete: isComplete, hasNextBoundary: hasNext,
                                              usage: usage, privacy: privacy, attention: attention) {
                case .failure(let rej):
                    if let callId { try? await session.ackToolCall(id: callId, name: "run_plan", outcome: ["status": "rejected", "error_code": "invalid_argument"]) }
                    if coordinator.circuitBreaker.recordRecovery(reason: rej.description) {
                        return Outcome(reason: .circuitBreaker, summary: coordinator.circuitBreaker.trippedReason ?? rej.description, turns: records, undoCount: totalUndos)
                    }
                    feedback = "chunk rejected: \(rej.description)"
                    records.append(TurnRecord(turn: turn, obsSeq: seq, status: "rejected", dsl: dsl, criticSummary: nil, undone: false))

                case .success:
                    do {
                        let exec = try await execute(dsl)
                        if exec.safetyBlocked {
                            coordinator.circuitBreaker.recordSafetyBlock(reason: exec.summary)
                            if let callId { try? await session.ackToolCall(id: callId, name: "run_plan", outcome: ["status": "rejected", "error_code": "policy_blocked"]) }
                            records.append(TurnRecord(turn: turn, obsSeq: seq, status: "safety_blocked", dsl: dsl, criticSummary: nil, undone: false))
                            return Outcome(reason: .circuitBreaker, summary: coordinator.circuitBreaker.trippedReason ?? exec.summary, turns: records, undoCount: totalUndos)
                        }
                        if !exec.succeeded {
                            if let callId { try? await session.ackToolCall(id: callId, name: "run_plan", outcome: ["status": "failed"]) }
                            if coordinator.circuitBreaker.recordRecovery(reason: exec.summary) {
                                return Outcome(reason: .circuitBreaker, summary: coordinator.circuitBreaker.trippedReason ?? exec.summary, turns: records, undoCount: totalUndos)
                            }
                            feedback = "execution failed: \(exec.summary)"
                            records.append(TurnRecord(turn: turn, obsSeq: seq, status: "failed", dsl: dsl, criticSummary: nil, undone: false))
                            continue
                        }
                        var undone = false
                        var criticLine: String?
                        if let critique, let jpeg = exec.afterJPEG, let verdict = try? await critique(jpeg, goal) {
                            criticLine = verdict.summary
                            if verdict.shouldUndo && consecutiveUndos < bounds.maxConsecutiveUndos {
                                if !Task.isCancelled && OperationContext.current?.signal.isRevoked != true {
                                    try? await undo()
                                    undone = true
                                    consecutiveUndos += 1
                                    totalUndos += 1
                                }
                            } else if !verdict.shouldUndo {
                                consecutiveUndos = 0
                            }
                            feedback = undone
                                ? "critic recommended undo (\(verdict.recommendation)); undid previous chunk — adjust and retry"
                                : "ok; \(verdict.summary)"
                        } else {
                            consecutiveUndos = 0
                            feedback = "ok: \(exec.summary)"
                        }
                        coordinator.circuitBreaker.recordSuccess()
                        if let callId { try? await session.ackToolCall(id: callId, name: "run_plan", outcome: ["status": "ok"]) }
                        records.append(TurnRecord(turn: turn, obsSeq: seq, status: undone ? "undone" : "ok",
                                                  dsl: dsl, criticSummary: criticLine, undone: undone))
                    } catch is CancellationError {
                        return Outcome(reason: .cancelled, summary: "cancelled during execution", turns: records, undoCount: totalUndos)
                    } catch {
                        if coordinator.circuitBreaker.recordRecovery(reason: "execute error: \(error)") {
                            return Outcome(reason: .circuitBreaker, summary: coordinator.circuitBreaker.trippedReason ?? "\(error)", turns: records, undoCount: totalUndos)
                        }
                        feedback = "execute error: \(error)"
                        records.append(TurnRecord(turn: turn, obsSeq: seq, status: "error", dsl: dsl, criticSummary: nil, undone: false))
                    }
                }
            }
        }
        return Outcome(reason: .maxTurns, summary: "reached maxTurns (\(maxTurns))", turns: records, undoCount: totalUndos)
    }
}
