import Foundation

/// Whether a route may carry a model's requests right now.
public enum RouteStanding: Sendable, Equatable {
    case usable
    /// Left alone until the date, after an HTTP status that asking again would not change.
    case held(status: Int, until: Date)
    /// The hold ran out: one request tests the route before it carries a round again.
    case due(status: Int)
}

/// What the client has learned about each (route, model) pair: the latency of its recent answers and, after an answer
/// that asking again would not change (the model has no endpoint there, the key is refused, the request shape is
/// rejected, a rate limit), a hold during which the route is left alone. Holds and latencies are shared between
/// processes through a small file next to the model log (route, model, status, until, milliseconds: nothing of any
/// request), so a command-line run does not rediscover a dead route.
final class RouteHealth: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        var route: ChatProvider
        var model: String
    }

    struct Hold: Codable, Equatable, Sendable {
        var route: ChatProvider
        var model: String
        var status: Int
        var until: Date
    }

    struct Latency: Codable, Sendable {
        var route: ChatProvider
        var model: String
        var ms: [Double]
    }

    struct Stored: Codable, Sendable {
        var holds: [Hold] = []
        var latencies: [Latency] = []
    }

    /// A refused key holds the route for every model.
    static let wholeRoute = "*"
    static let keyHoldSeconds: TimeInterval = 60
    /// "No such model" or "no endpoint for it" changes on the scale of provider outages, not of requests.
    static let missingModelHoldSeconds: TimeInterval = 900
    /// A rejected request can be that request's own fault (its content, its size): only a second, different request
    /// rejected in a row holds the route.
    static let badRequestHoldSeconds: TimeInterval = 60
    static let badRequestStrikes = 2
    static let rateLimitSeconds: ClosedRange<TimeInterval> = 0.5...60
    /// After a probe that neither succeeded nor was refused again (a timeout, an outage).
    static let probeRetrySeconds: TimeInterval = 30
    /// A route that just timed out or failed in transit ranks after one that did not.
    static let demotionSeconds: TimeInterval = 60
    static let window = 12
    static let minSamples = 3
    /// Medians closer than this are a tie: the configured order decides, so routes do not flap.
    static let tieShare = 0.15
    static let latencyWriteInterval: TimeInterval = 30
    static let staleSeconds: TimeInterval = 86_400

    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private let file: URL?
    private let queue = DispatchQueue(label: "rcu.route-health")
    private var holds: [Key: Hold] = [:]
    private var latencies: [Key: [Double]] = [:]
    private var strikes: [Key: Set<Int>] = [:]
    private var demotedUntil: [Key: Date] = [:]
    private var probing: Set<Key> = []
    private var touched: Set<Key> = []
    private var latenciesWrittenAt: Date?

    init(file: URL?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.file = file
        self.now = now
        guard let stored = Self.read(file) else { return }
        let t = now()
        for var h in stored.holds where t.timeIntervalSince(h.until) < Self.staleSeconds {
            // A date further off than any hold lasts comes from another clock: it is not trusted beyond the longest hold.
            h.until = min(h.until, t.addingTimeInterval(Self.missingModelHoldSeconds))
            // The file does not say which key was refused, and this process may hold a corrected one: its first
            // request tests the route at once, and every other waits for that answer.
            if h.model == Self.wholeRoute { h.until = min(h.until, t) }
            holds[Key(route: h.route, model: h.model)] = h
        }
        for l in stored.latencies { latencies[Key(route: l.route, model: l.model)] = Array(l.ms.suffix(Self.window)) }
    }

    // MARK: Reading

    func standing(_ route: ChatProvider, model: String) -> RouteStanding {
        lock.withLock { standingLocked(route, model).standing }
    }

    /// The hold that decides the route's standing: the key's own before the model's, a running hold before one that ran out.
    private func standingLocked(_ route: ChatProvider, _ model: String) -> (standing: RouteStanding, key: Key?) {
        let t = now()
        var due: (RouteStanding, Key)?
        for key in [Key(route: route, model: Self.wholeRoute), Key(route: route, model: model)] {
            guard let h = holds[key] else { continue }
            if h.until > t { return (.held(status: h.status, until: h.until), key) }
            // A rate limit is over when its time is: nothing needs testing.
            if h.status == 429 { holds[key] = nil; touched.insert(key); continue }
            if due == nil { due = (.due(status: h.status), key) }
        }
        return due.map { ($0.0, $0.1) } ?? (.usable, nil)
    }

    func median(_ route: ChatProvider, model: String) -> Double? {
        lock.withLock { medianLocked(Key(route: route, model: model)) }
    }

    private func medianLocked(_ key: Key) -> Double? {
        guard let s = latencies[key]?.sorted(), s.count >= Self.minSamples else { return nil }
        return s[s.count / 2]
    }

    /// `routes` in the order to try them: one that just stumbled last, then the better recent median; the given order
    /// stands while a route is unmeasured or the medians are close.
    func ranked(_ routes: [ChatProvider], model: (ChatProvider) -> String) -> [ChatProvider] {
        lock.withLock {
            let t = now()
            let rated = routes.enumerated().map { i, route -> (route: ChatProvider, index: Int, demoted: Bool, median: Double?) in
                let key = Key(route: route, model: model(route))
                return (route, i, (demotedUntil[key] ?? .distantPast) > t, medianLocked(key))
            }
            return rated.sorted { a, b in
                if a.demoted != b.demoted { return !a.demoted }
                if let ma = a.median, let mb = b.median, abs(ma - mb) > Self.tieShare * max(ma, mb) { return ma < mb }
                return a.index < b.index
            }.map(\.route)
        }
    }

    // MARK: Recording

    func succeeded(_ route: ChatProvider, model: String, latencyMs: Double?) {
        lock.withLock {
            let key = Key(route: route, model: model)
            var changed = false
            for k in [key, Key(route: route, model: Self.wholeRoute)] where holds.removeValue(forKey: k) != nil {
                touched.insert(k)
                changed = true
            }
            strikes[key] = nil
            demotedUntil[key] = nil
            if let latencyMs {
                latencies[key, default: []].append(latencyMs)
                if latencies[key]!.count > Self.window { latencies[key]!.removeFirst() }
                let t = now()
                if latenciesWrittenAt.map({ t.timeIntervalSince($0) >= Self.latencyWriteInterval }) ?? true {
                    latenciesWrittenAt = t
                    changed = true
                }
            }
            if changed { saveLocked() }
        }
    }

    /// An HTTP status the route answered with instead of a result. `request` tells requests apart (copies of one
    /// rejected request are one finding). Returns whether the route is now held.
    @discardableResult
    func refused(_ route: ChatProvider, model: String, status: Int, retryAfter: TimeInterval? = nil, request: Int = 0) -> Bool {
        lock.withLock {
            let key = Key(route: route, model: model), whole = Key(route: route, model: Self.wholeRoute)
            var hold: (key: Key, seconds: TimeInterval)?
            switch status {
            case 401, 402:
                hold = (whole, Self.keyHoldSeconds)
            case 403 where route != .openRouter:
                hold = (whole, Self.keyHoldSeconds)
            case 404:
                hold = (key, Self.missingModelHoldSeconds)
            // OpenRouter answers 403 for one request or one model (a moderation flag, a guardrail, a permission), not
            // for the key as such.
            case 400, 403:
                strikes[key, default: []].insert(request)
                if strikes[key]!.count >= Self.badRequestStrikes { hold = (key, Self.badRequestHoldSeconds) }
            case 429:
                hold = (key, min(max(retryAfter ?? 2, Self.rateLimitSeconds.lowerBound), Self.rateLimitSeconds.upperBound))
            default:
                demotedUntil[key] = now().addingTimeInterval(Self.demotionSeconds)
            }
            // Any answer but a refused key came from behind the key check: whatever became of this request, the key
            // is accepted, and the route is open again to every other model.
            var changed = false
            if hold?.key != whole, holds.removeValue(forKey: whole) != nil {
                touched.insert(whole)
                changed = true
            }
            if let hold {
                holds[hold.key] = Hold(route: route, model: hold.key.model, status: status, until: now().addingTimeInterval(hold.seconds))
                touched.insert(hold.key)
                changed = true
            }
            if changed { saveLocked() }
            return hold != nil
        }
    }

    /// A timeout or a transport failure: no verdict on the route, but a reason to try the other one first for a while.
    func stumbled(_ route: ChatProvider, model: String) {
        lock.withLock { demotedUntil[Key(route: route, model: model)] = now().addingTimeInterval(Self.demotionSeconds) }
    }

    // MARK: Probing

    /// Claims the one test request of a hold that ran out. Nil while the route is usable, still held, or being tested.
    func claimProbe(_ route: ChatProvider, model: String) -> Key? {
        lock.withLock {
            let (standing, key) = standingLocked(route, model)
            guard case .due = standing, let key, probing.insert(key).inserted else { return nil }
            return key
        }
    }

    /// The test request ended. A success cleared the hold, and so did any answer that shows the hold's reason is gone
    /// (a key hold after an answer other than a refused key); the same refusal renewed it. Without an answer (a
    /// timeout, a lost connection) nothing is known, and the route is tested again later.
    func probeEnded(_ key: Key) {
        lock.withLock {
            probing.remove(key)
            guard var h = holds[key], h.until <= now() else { return }
            h.until = now().addingTimeInterval(Self.probeRetrySeconds)
            holds[key] = h
            touched.insert(key)
            saveLocked()
        }
    }

    // MARK: Persistence

    private static func read(_ file: URL?) -> Stored? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Stored.self, from: data)
    }

    /// Writes this process's view over the file's current content: holds and latencies another process recorded for
    /// other routes survive, and so does a hold this process has not touched since it last wrote.
    private func saveLocked() {
        guard let file else { return }
        let mine = Stored(holds: Array(holds.values), latencies: latencies.map { Latency(route: $0.key.route, model: $0.key.model, ms: $0.value) })
        let changed = touched
        touched = []
        let t = now()
        queue.async {
            var merged = mine
            let theirs = Self.read(file) ?? Stored()
            let held = Set(mine.holds.map { Key(route: $0.route, model: $0.model) }).union(changed)
            merged.holds += theirs.holds.filter { !held.contains(Key(route: $0.route, model: $0.model)) && t.timeIntervalSince($0.until) < Self.staleSeconds }
            let measured = Set(mine.latencies.map { Key(route: $0.route, model: $0.model) })
            merged.latencies += theirs.latencies.filter { !measured.contains(Key(route: $0.route, model: $0.model)) }
            merged.holds.sort { ($0.route.rawValue, $0.model) < ($1.route.rawValue, $1.model) }
            merged.latencies.sort { ($0.route.rawValue, $0.model) < ($1.route.rawValue, $1.model) }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(merged) else { return }
            try? data.write(to: file, options: .atomic)
        }
    }

    /// Waits until every change made so far is on disk.
    func flush() { queue.sync {} }
}
