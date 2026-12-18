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
        case running, paused, succeeded, failed, cancelled
        /// A caller-written program ran to its end and its own checks held; it named no outcome to verify.
        case completed
        case needsConfirmation = "needs_confirmation"
        case needsAttention = "needs_attention"
        case needsHelp = "needs_help"

        /// True only when the job reached a final outcome and may be evicted without losing an active/pending state.
        public var isTerminal: Bool {
            switch self {
            case .succeeded, .completed, .failed, .cancelled:
                return true
            case .running, .paused, .needsConfirmation, .needsAttention, .needsHelp:
                return false
            }
        }

        /// True while the job has not ended and may still run or be resumed/cancelled.
        public var isActive: Bool {
            switch self {
            case .running, .paused, .needsAttention:
                return true
            case .succeeded, .completed, .failed, .cancelled, .needsConfirmation, .needsHelp:
                return false
            }
        }
    }

    public struct Status: Sendable {
        public var id: String
        public var name: String
        public var state: State
        public var progress: String
        public var fraction: Double?
        /// Time the job has run, or ran until it ended.
        public var elapsedMs: Double
        public var result: String?
        /// The finished work's own presentation (for the server: its complete tool result).
        public var payload: (any Sendable)?
    }

    public final class Context: @unchecked Sendable {
        private let lock = NSLock()
        private var _progress: String
        private var _fraction: Double?

        init(progress: String = "started", fraction: Double? = nil) {
            _progress = progress
            _fraction = fraction
        }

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
        var ended: Date?
        var state: State = .running
        var result: String?
        var payload: (any Sendable)?
        var cancelRequested = false
        var delivered = false
    }

    private var jobs: [String: Job] = [:]
    private var counter = 0
    private var waiters: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]
    /// Finished jobs whose result a caller already received are kept for late readers, up to this many.
    public let keepDelivered: Int
    /// Finished jobs nobody read are kept up to this many (their results hold text and pictures).
    public let keepUnread: Int

    public init(keepDelivered: Int = 4, keepUnread: Int = 32) {
        self.keepDelivered = max(0, keepDelivered)
        self.keepUnread = max(1, keepUnread)
    }

    public func start(_ name: String, work: @escaping @Sendable (Context) async throws -> String) -> String {
        start(name, outcome: { ctx in JobOutcome(state: .succeeded, summary: try await work(ctx)) })
    }

    /// `progress` is where the work stands when it becomes a job (it may have been running for a while).
    public func start(_ name: String, progress: String = "started", fraction: Double? = nil,
                      outcome work: @escaping @Sendable (Context) async throws -> JobOutcome) -> String {
        counter += 1
        let id = "job-\(counter)-\(UUID().uuidString.prefix(6).lowercased())"
        let context = Context(progress: progress, fraction: fraction)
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
        jobs[id]?.ended = Date()
        for waiter in (waiters.removeValue(forKey: id) ?? [:]).values { waiter.resume() }
        evict()
    }

    public func status(_ id: String) -> Status? {
        guard let j = jobs[id] else { return nil }
        let (p, f) = j.context.snapshot
        return Status(id: id, name: j.name, state: j.state, progress: p, fraction: f,
                      elapsedMs: (j.ended ?? Date()).timeIntervalSince(j.started) * 1000, result: j.result, payload: j.payload)
    }

    /// Running jobs and the finished ones still kept, oldest first.
    public func list() -> [Status] {
        jobs.sorted { $0.value.started < $1.value.started }.compactMap { status($0.key) }
    }

    /// Waits until the job ends or `timeoutMs` passes, then returns its status.
    public func wait(_ id: String, timeoutMs: Int) async -> Status? {
        guard let job = jobs[id] else { return nil }
        if job.state == .running, timeoutMs > 0 {
            let key = UUID()
            let timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
                self.wake(id, key)
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    // The job may have ended, or this wait been cancelled, while the timer task was being set up.
                    if jobs[id]?.state == .running, !Task.isCancelled { waiters[id, default: [:]][key] = c } else { c.resume() }
                }
            } onCancel: {
                Task { await self.wake(id, key) }
            }
            timer.cancel()
        }
        return status(id)
    }

    private func wake(_ id: String, _ key: UUID) {
        waiters[id]?.removeValue(forKey: key)?.resume()
    }

    /// Transitions an unfinished job between active states (e.g. `.paused` or `.needsAttention` under user takeover).
    public func setState(_ id: String, _ state: State, progress: String? = nil) {
        guard let job = jobs[id], job.ended == nil else { return }
        jobs[id]?.state = state
        if let progress { job.context.report(progress) }
        if state != .running {
            for waiter in (waiters.removeValue(forKey: id) ?? [:]).values { waiter.resume() }
        }
    }

    /// Cancels a running, paused, or attention-waiting job; a job that already ended keeps its terminal state.
    public func cancel(_ id: String) -> Status? {
        if let job = jobs[id], job.ended == nil, job.state.isActive {
            jobs[id]?.cancelRequested = true
            jobs[id]?.task.cancel()
            if job.state != .running {
                jobs[id]?.state = .cancelled
                for waiter in (waiters.removeValue(forKey: id) ?? [:]).values { waiter.resume() }
            }
        }
        return status(id)
    }

    /// Cancels every active job (the server is shutting down); returns how many there were.
    @discardableResult
    public func cancelAll() -> Int {
        let active = jobs.filter { $0.value.ended == nil && $0.value.state.isActive }.map(\.key)
        for id in active { _ = cancel(id) }
        return active.count
    }

    /// Records that a caller received the finished job's result. Its entry stays for late readers until newer
    /// deliveries push it out.
    public func delivered(_ id: String) {
        guard let job = jobs[id], job.state != .running, !job.delivered else { return }
        jobs[id]?.delivered = true
        evict()
    }

    private func evict() {
        let evictable = jobs.filter {
            $0.value.state.isTerminal || $0.value.ended != nil
        }.sorted { ($0.value.ended ?? $0.value.started) < ($1.value.ended ?? $1.value.started) }
        let read = evictable.filter(\.value.delivered).map(\.key)
        let unread = evictable.filter { !$0.value.delivered }.map(\.key)
        for id in read.dropLast(keepDelivered) + unread.dropLast(keepUnread) { jobs[id] = nil }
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
