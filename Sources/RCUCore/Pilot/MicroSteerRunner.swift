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

    public struct ExecutionResult: Sendable {
        public var succeeded: Bool
        public var safetyBlocked: Bool
        public var summary: String
        public var afterJPEG: Data?
        public var executedDrawStrokeCount: Int
        public var executedOtherMutatingCount: Int
        public var lastDrawWindowId: UInt32?
        public var hasUncertainReceipt: Bool
        public var criticNote: String?
        public var attemptedUndo: Bool
        public var verifiedUndo: Bool

        public init(succeeded: Bool, safetyBlocked: Bool = false, summary: String, afterJPEG: Data? = nil,
                    executedDrawStrokeCount: Int = 0, executedOtherMutatingCount: Int = 0,
                    lastDrawWindowId: UInt32? = nil, hasUncertainReceipt: Bool = false, criticNote: String? = nil,
                    attemptedUndo: Bool = false, verifiedUndo: Bool = false) {
            self.succeeded = succeeded
            self.safetyBlocked = safetyBlocked
            self.summary = summary
            self.afterJPEG = afterJPEG
            self.executedDrawStrokeCount = executedDrawStrokeCount
            self.executedOtherMutatingCount = executedOtherMutatingCount
            self.lastDrawWindowId = lastDrawWindowId
            self.hasUncertainReceipt = hasUncertainReceipt
            self.criticNote = criticNote
            self.attemptedUndo = attemptedUndo
            self.verifiedUndo = verifiedUndo
        }

        var singleCertainDraw: Bool {
            executedDrawStrokeCount == 1 && executedOtherMutatingCount == 0 && !hasUncertainReceipt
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
        public var verified: Bool = false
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
        execute: @Sendable (_ program: Program, _ allowAutoUndo: Bool) async throws -> ExecutionResult,
        critique: (@Sendable (_ afterJPEG: Data, _ intent: String) async throws -> CriticVerdict?)? = nil,
        undo: (@Sendable () async throws -> Void)? = nil,
        verifyDone: (@Sendable (_ summary: String, _ turns: [TurnRecord]) async throws -> (verified: Bool, reason: String))? = nil
    ) async -> Outcome {
        var coordinator = PilotCoordinator(bounds: chunkBounds, maxConsecutiveRecoveries: 2)
        var records: [TurnRecord] = []
        var feedback: String?
        var pendingCrop: ScreenRect?
        var consecutiveUndos = 0
        var totalUndos = 0
        var undoableWindow: UInt32?

        func outcome(_ reason: Outcome.Reason, _ summary: String, verified: Bool = false) -> Outcome {
            Outcome(reason: reason, summary: summary, turns: records, undoCount: totalUndos, verified: verified)
        }

        for turn in 1...maxTurns {
            let seq = coordinator.nextObservationSeq()
            let intentRev = coordinator.intentRevision
            var record = TurnRecord(turn: turn, obsSeq: seq, status: "observe_error", undone: false)
            var tool: (id: String?, name: String)?
            func acknowledge(_ status: String, error: String? = nil) async {
                guard let tool, let id = tool.id else { return }
                var response = ["status": status]
                response["error_code"] = error
                try? await session.ackToolCall(id: id, name: tool.name, outcome: response)
            }

            do {
                try OperationContext.checkLive()
                let bundle = try await observe(seq, intentRev, feedback, pendingCrop)
                pendingCrop = nil
                record.status = "pilot_error"
                let response = try await session.step(bundle: bundle)
                try OperationContext.checkLive()
                record.status = "rejected"
                switch response {
                case .done(let summary, let s, let r, let id, _):
                    tool = (id, "finish_task")
                    try coordinator.validateStamp(obsSeq: s, intentRevision: r)
                    guard let verifyDone else {
                        record.status = "unverified"
                        records.append(record)
                        await acknowledge("unverified")
                        return outcome(.done, "unverified: \(summary)")
                    }
                    record.status = "unverified"
                    let verdict = try await verifyDone(summary, records)
                    try OperationContext.checkLive()
                    guard verdict.verified else { throw PilotRejection.rejectedEarly(verdict.reason) }
                    record.status = "done"
                    records.append(record)
                    await acknowledge("ok")
                    return outcome(.done, summary, verified: true)

                case .escalate(let reason, let s, let r, let id):
                    tool = (id, "escalate")
                    try coordinator.validateStamp(obsSeq: s, intentRevision: r)
                    record.status = "escalated"
                    records.append(record)
                    await acknowledge("ok")
                    return outcome(.escalated, reason)

                case .requestCrop(_, let rect, let reason, let s, let r, let id):
                    tool = (id, "request_crop")
                    try coordinator.validateStamp(obsSeq: s, intentRevision: r)
                    pendingCrop = rect
                    feedback = "provided requested crop (\(reason))"
                    record.status = "crop"

                case .planChunk(let dsl, let gotSeq, let gotIntent, let isComplete, let hasNext, let id, let usage):
                    tool = (id, "run_plan")
                    record.dsl = dsl
                    let admitted = try coordinator.admitChunk(
                        dsl: dsl, obsSeq: gotSeq, intentRevision: gotIntent, isComplete: isComplete,
                        hasNextBoundary: hasNext, usage: usage, privacy: privacy, attention: attention
                    ).get()
                    let program = admitted.plan.source
                    let streak = try MicroSteerPlan.validateAdmittedProgram(
                        program, bounds: bounds, priorConsecutiveUndos: consecutiveUndos
                    )
                    let hasDraw = program.steps.contains { $0.action == .draw }
                    let allowsUndo = consecutiveUndos < bounds.maxConsecutiveUndos && hasDraw
                    if program.steps.contains(where: { $0.action == .key }) {
                        guard program.steps.count == 1, let id = undoableWindow,
                              bundle.images.first?.windowId == id else {
                            throw PilotRejection.rejectedEarly("cmd+z requires a preceding single, certain draw in this window")
                        }
                    }
                    undoableWindow = nil
                    record.status = "error"
                    try OperationContext.checkLive()
                    let exec = try await execute(program, allowsUndo)
                    record.criticSummary = exec.criticNote
                    if exec.safetyBlocked {
                        coordinator.circuitBreaker.recordSafetyBlock(reason: exec.summary)
                        record.status = "safety_blocked"
                        records.append(record)
                        await acknowledge("rejected", error: "policy_blocked")
                        return outcome(.circuitBreaker, coordinator.circuitBreaker.trippedReason ?? exec.summary)
                    }
                    guard exec.succeeded else {
                        record.status = "failed"
                        throw PilotRejection.rejectedEarly(exec.summary)
                    }
                    let eligible = allowsUndo && exec.singleCertainDraw
                    if exec.attemptedUndo {
                        guard eligible && exec.verifiedUndo else {
                            record.status = "undo_failed"
                            throw PilotRejection.rejectedEarly(exec.criticNote ?? "undo could not be verified")
                        }
                        record.undone = true
                    } else if eligible, let critique, let jpeg = exec.afterJPEG,
                              let verdict = try await critique(jpeg, goal) {
                        record.criticSummary = verdict.summary
                        if verdict.shouldUndo, let undo {
                            record.status = "undo_failed"
                            try OperationContext.checkLive()
                            try await undo()
                            record.undone = true
                        }
                    }
                    if record.undone {
                        consecutiveUndos += 1
                        totalUndos += 1
                    } else if allowsUndo || !exec.singleCertainDraw {
                        consecutiveUndos = streak
                        if eligible, let id = exec.lastDrawWindowId, id != 0 {
                            undoableWindow = id
                        }
                    }
                    record.status = record.undone ? "undone" : "ok"
                    feedback = "\(record.status): \(record.criticSummary ?? exec.summary)"
                    coordinator.circuitBreaker.recordSuccess()
                }
                records.append(record)
                await acknowledge(record.status == "undone" ? "undone" : "ok")
            } catch {
                let message = "\(record.status): \(error)"
                if error is CancellationError || Task.isCancelled || OperationContext.current?.signal.isRevoked == true {
                    if record.status == "undo_failed" {
                        record.criticSummary = message
                        records.append(record)
                    }
                    return outcome(.cancelled, "cancelled during turn \(turn): \(message)")
                }
                feedback = message
                if record.status == "undo_failed" || record.status == "unverified" {
                    record.criticSummary = message
                }
                records.append(record)
                if record.status == "rejected" {
                    await acknowledge("rejected", error: "invalid_argument")
                } else {
                    await acknowledge("failed", error: record.status)
                }
                if coordinator.circuitBreaker.recordRecovery(reason: message) {
                    return outcome(.circuitBreaker, coordinator.circuitBreaker.trippedReason ?? message)
                }
            }
        }
        return outcome(.maxTurns, "reached maxTurns (\(maxTurns))")
    }
}
