import Foundation

/// What a finished job produced: its domain outcome and the presentation it was returned with. The presentation is
/// opaque to the core (the server keeps its own result type there), so promotion never changes what a result means.
public struct JobOutcome: Sendable {
    public var state: JobManager.State
    public var summary: String
    public var payload: (any Sendable)?

    public init(state: JobManager.State, summary: String, payload: (any Sendable)? = nil) {
        self.state = state
        self.summary = summary
        self.payload = payload
    }
}

/// Long-running work as background jobs, so tool calls always return within the host's timeout.
public actor JobManager {
    public enum State: String, Codable, Sendable {
        case running, succeeded, failed, cancelled
        case needsConfirmation = "needs_confirmation"
        case needsHelp = "needs_help"
    }

    public struct Status: Sendable {
        public var id: String
        public var name: String
        public var state: State
        public var progress: String
        public var fraction: Double?
        public var elapsedMs: Double
        public var result: String?
        /// The finished work's own presentation (for the server: its complete tool result).
        public var payload: (any Sendable)?
    }

    public final class Context: @unchecked Sendable {
        private let lock = NSLock()
        private var _progress = "started"
        private var _fraction: Double?

        public func report(_ message: String, fraction: Double? = nil) {
            lock.withLock {
                _progress = message
                _fraction = fraction
            }
        }

        var snapshot: (String, Double?) { lock.withLock { (_progress, _fraction) } }
        public var isCancelled: Bool { Task.isCancelled }
    }

    private struct Job {
        var name: String
        var task: Task<JobOutcome, Error>
        var context: Context
        var started: Date
        var state: State = .running
        var result: String?
        var payload: (any Sendable)?
        var cancelRequested = false
    }

    private var jobs: [String: Job] = [:]
    private var counter = 0

    public init() {}

    public func start(_ name: String, work: @escaping @Sendable (Context) async throws -> String) -> String {
        start(name, outcome: { ctx in JobOutcome(state: .succeeded, summary: try await work(ctx)) })
    }

    public func start(_ name: String, outcome work: @escaping @Sendable (Context) async throws -> JobOutcome) -> String {
        counter += 1
        let id = "job-\(counter)-\(UUID().uuidString.prefix(6).lowercased())"
        let context = Context()
        let task = Task { try await work(context) }
        jobs[id] = Job(name: name, task: task, context: context, started: Date())
        Task { await self.finish(id) }
        return id
    }

    private func finish(_ id: String) async {
        guard let job = jobs[id] else { return }
        do {
            let r = try await job.task.value
            // A cancelled job stays cancelled even when its work returns a result; that result (partial execution) is kept.
            let cancelled = jobs[id]?.cancelRequested == true
            jobs[id]?.state = cancelled ? .cancelled : r.state
            jobs[id]?.result = r.summary
            jobs[id]?.payload = r.payload
        } catch is CancellationError {
            jobs[id]?.state = .cancelled
        } catch {
            let cancelled = jobs[id]?.cancelRequested == true || job.task.isCancelled
            jobs[id]?.state = cancelled ? .cancelled : .failed
            jobs[id]?.result = "\(error)"
        }
    }

    public func status(_ id: String) -> Status? {
        guard let j = jobs[id] else { return nil }
        let (p, f) = j.context.snapshot
        return Status(id: id, name: j.name, state: j.state, progress: p, fraction: f,
                      elapsedMs: Date().timeIntervalSince(j.started) * 1000, result: j.result, payload: j.payload)
    }

    public func list() -> [Status] { jobs.keys.sorted().compactMap { status($0) } }

    /// Waits until the job ends or `timeoutMs` passes, then returns its status.
    public func wait(_ id: String, timeoutMs: Int) async -> Status? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            guard let s = status(id) else { return nil }
            if s.state != .running { return s }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return status(id)
    }

    /// Cancels a running job; a job that already ended keeps its terminal state.
    public func cancel(_ id: String) -> Status? {
        if jobs[id]?.state == .running {
            jobs[id]?.cancelRequested = true
            jobs[id]?.task.cancel()
        }
        return status(id)
    }

    /// Runs `work`; if it is still running at the soft deadline it continues as a job and the handle is returned instead.
    public func runWithDeadline(_ name: String, softDeadlineMs: Int, work: @escaping @Sendable (Context) async throws -> String) async -> (result: String?, job: Status?) {
        let id = start(name, work: work)
        let s = await wait(id, timeoutMs: softDeadlineMs)
        if let s, s.state != .running {
            jobs[id] = nil
            if s.state == .succeeded { return (s.result, nil) }
            return ("error: \(s.result ?? s.state.rawValue)", nil)
        }
        return (nil, s)
    }
}
