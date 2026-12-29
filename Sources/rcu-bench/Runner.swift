import ArgumentParser
import CoreGraphics
import Foundation
import RCUBench
import RCUCore

enum BenchMode: String, ExpressibleByArgument, Codable, CaseIterable {
    case live
}

struct CallRecord: Codable {
    var status: String
    var wallMs: Double
}

struct TrialRecord: Codable {
    var task: String
    var kind: BenchKind
    var level: Int
    var seed: UInt64
    var mode: BenchMode
    var configuration: BenchConfiguration
    var passed: Bool
    var stopped: String?
    var headline: String
    var metrics: [String: Double]
    var calls: [CallRecord]
    var wallMs: Double
    var date: String
    var events: String
}

struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run tasks against rcu and score what the task window received.")
    @Option(help: "Tasks, comma separated: drag, regions, find. Defaults to drag,regions.") var tasks: String?
    @Option(help: "Levels, comma separated (default: every level of each task).") var levels: String?
    @Option(help: "Seeds, comma separated.") var seeds = "1"
    @Option(help: "Live foreground gestures.") var mode: BenchMode = .live
    @Option(help: "Path of the rcu binary (default: the one built beside rcu-bench).") var rcu: String?
    @Option(help: "Directory for results and event logs (default: ~/Library/Logs/ras-computer-use/bench/<time>).") var out: String?
    @Option(help: "Time each trial may take, in milliseconds.") var budgetMs = 60_000

    func run() async throws {
        let rcuPath = try Self.rcuBinary(rcu)
        let selection = tasks ?? "drag,regions"
        let kinds = try selection.split(separator: ",").map { part in
            guard let k = BenchKind(rawValue: part.trimmingCharacters(in: .whitespaces)) else { throw ValidationError("unknown task '\(part)'") }
            return k
        }
        if mode == .live, kinds.contains(.chase) {
            throw ValidationError("live supports --tasks drag,regions,find")
        }
        let seedList = try seeds.split(separator: ",").map { s in
            guard let v = UInt64(s.trimmingCharacters(in: .whitespaces)) else { throw ValidationError("bad seed '\(s)'") }
            return v
        }
        let levelList = try levels.map { try $0.split(separator: ",").map { s in
            guard let v = Int(s.trimmingCharacters(in: .whitespaces)) else { throw ValidationError("bad level '\(s)'") }
            return v
        } }
        guard !kinds.isEmpty, !seedList.isEmpty, Set(kinds).count == kinds.count,
              Set(seedList).count == seedList.count, levelList.map({ Set($0).count == $0.count }) ?? true else {
            throw ValidationError("supply unique tasks, seeds and levels")
        }
        let dir = URL(fileURLWithPath: out ?? Self.defaultDirectory())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let results = dir.appendingPathComponent("results.jsonl")
        try Data().write(to: results, options: .withoutOverwriting)
        let log = try FileHandle(forWritingTo: results)
        defer { try? log.close() }
        let config = BenchConfiguration()
        print("mode=\(mode.rawValue) \(config.header)")
        let server = try await MCPClient(rcu: rcuPath, log: dir.appendingPathComponent("rcu-mcp.log"))
        defer { server.close() }

        var records: [TrialRecord] = []
        var quietSince = ProcessInfo.processInfo.systemUptime
        for kind in kinds {
            for level in levelList?.filter(kind.levels.contains) ?? Array(kind.levels) {
                for seed in seedList {
                    if Trial.inputSince(quietSince) { throw ValidationError("Input between trials. Stopping benchmark.") }
                    let task = try BenchTask(kind: kind, level: level, seed: seed)
                    diagnostic("▸ \(task.name) (\(mode.rawValue))")
                    let record = try await Trial(task: task, mode: mode, rcu: rcuPath, server: server, dir: dir, budgetMs: budgetMs,
                                                 configuration: config).run(quietSince: &quietSince)
                    records.append(record)
                    try log.write(contentsOf: Self.line(record))
                    diagnostic("  \(record.passed ? "pass" : "FAIL")  \(record.headline)")
                    if let reason = record.stopped {
                        throw ValidationError("\(reason)\nresults: \(results.path)")
                    }
                }
            }
        }
        print(Self.table(records))
        print("results: \(results.path)")
    }

    static func rcuBinary(_ given: String?) throws -> String {
        let path = given ?? URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
            .deletingLastPathComponent().appendingPathComponent("rcu").path
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw ValidationError("no rcu binary at \(path): build it with `swift build -c release`, or pass --rcu")
        }
        return path
    }

    static func defaultDirectory() -> String {
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        return NSHomeDirectory() + "/Library/Logs/ras-computer-use/bench/" + stamp.string(from: Date())
    }

    static func line<T: Encodable>(_ value: T) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(value) + Data([0x0A])
    }

    static func table(_ records: [TrialRecord]) -> String {
        func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s + " " : s + String(repeating: " ", count: n - s.count) }
        var rows = [pad("task", 14) + pad("mode", 8) + pad("result", 8) + pad("time", 9) + "score"]
        for r in records {
            rows.append(pad(r.task, 14) + pad(r.mode.rawValue, 8) + pad(r.passed ? "pass" : "FAIL", 8)
                        + pad(String(format: "%.1f s", r.wallMs / 1000), 9) + r.headline)
        }
        rows.append("\(records.filter(\.passed).count) of \(records.count) passed")
        return rows.joined(separator: "\n")
    }
}

func diagnostic(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

/// One task, from opening its window to scoring what the window received.
struct Trial {
    let task: BenchTask
    let mode: BenchMode
    let rcu: String
    let server: MCPClient
    let dir: URL
    let budgetMs: Int
    let configuration: BenchConfiguration

    static func failure(_ result: [String: Any]) -> String {
        let lines = (result["summary"] as? String ?? "").split(separator: "\n")
        return lines.first(where: { $0.hasPrefix("Stopped") }).map(String.init) ?? lines.first.map(String.init) ?? "No receipt"
    }

    static func inputSince(_ instant: TimeInterval) -> Bool {
        let gap = ProcessInfo.processInfo.systemUptime - instant
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel, .tabletPointer,
                                    .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
                                    .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged]
        return types.contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < gap }
    }

    func run(quietSince: inout TimeInterval) async throws -> TrialRecord {
        let surface = try SurfaceProcess(task: task)
        defer { surface.stop() }
        let ready = await surface.ready(timeoutMs: 10_000)
        let started = ProcessInfo.processInfo.systemUptime
        var calls: [CallRecord] = []
        var extra: [String: Double] = [:]
        var stopped: String?

        func request(_ arguments: [String: Any], metric: String, status: String) async throws -> (frame: String, text: String) {
            let (result, elapsed) = try await server.call("use", arguments, timeoutMs: budgetMs)
            extra[metric] = elapsed
            let refused = result["isError"] as? Bool == true
            calls.append(CallRecord(status: refused ? "stopped" : status, wallMs: elapsed))
            guard !refused else { throw ValidationError(Self.failure(result)) }
            let summary = result["summary"] as? String ?? ""
            let lines = summary.split(separator: "\n")
            guard let header = lines.first(where: { $0.hasPrefix("frame ") })?.split(separator: " "),
                  header.count >= 2 else { throw ValidationError("missing frame. \(Self.failure(result))") }
            return (String(header[1]), summary)
        }

        do {
            guard let ready, let pid = ready.pid else { throw ValidationError("the task window did not open") }
            if Self.inputSince(quietSince) { throw ValidationError("Input while opening the task window. Stopping benchmark.") }
            let observed = try await request(["app": String(pid)], metric: "acquireMs", status: "observed")
            if let label = task.find?.requested {
                let found = try await request(["frame": observed.frame, "find": label], metric: "findMs", status: "searched")
                let matches = BenchScoring.exactMatches(label, in: found.text)
                extra["matches"] = Double(matches)
                if matches == 1 {
                    _ = try await request(["frame": found.frame, "actions": [["click": label]]], metric: "actionMs", status: "sent")
                }
            } else {
                guard let x = ready.x, let y = ready.y else { throw ValidationError("surface geometry missing") }
                func pixel(_ p: ScreenPoint) -> [Double] { [p.x + x, p.y + y] }
                let actions: [[String: Any]]
                if let d = task.drag {
                    actions = [["drag": [pixel(d.start), pixel(d.target)]]]
                } else {
                    actions = (task.regions?.targets ?? []).map { ["click": pixel($0.seedPoint)] }
                }
                _ = try await request(["frame": observed.frame, "actions": actions], metric: "actionMs", status: "sent")
            }
        } catch {
            stopped = String(describing: error)
        }
        quietSince = ProcessInfo.processInfo.systemUptime
        await surface.settle()
        if stopped == nil, Self.inputSince(quietSince) { stopped = "Input after the last reply. Stopping benchmark." }
        let events = surface.events
        let wallMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
        let eventsFile = dir.appendingPathComponent("\(task.name)-\(mode.rawValue).events.jsonl")
        try events.map { try Run.line($0) }.reduce(Data(), +).write(to: eventsFile)
        var score = BenchScoring.score(task, events: events)
        if let matches = extra["matches"], matches != 1 {
            score.passed = false
            score.headline = "\(Int(matches)) exact matches · " + score.headline
        }
        score.metrics.merge(extra) { a, _ in a }
        return TrialRecord(task: task.name, kind: task.kind, level: task.level, seed: task.seed, mode: mode, configuration: configuration,
                           passed: score.passed && stopped == nil, stopped: stopped,
                           headline: (stopped.map { "\($0) · " } ?? "") + score.headline, metrics: score.metrics, calls: calls, wallMs: wallMs,
                           date: ISO8601DateFormatter().string(from: Date()), events: eventsFile.path)
    }

}

/// The task window as a child process, and the events it has printed so far.
final class SurfaceProcess: @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var buffer = Data()
    private var received: [BenchEvent] = []
    private var lastLine = ProcessInfo.processInfo.systemUptime

    init(task: BenchTask) throws {
        process.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        process.arguments = ["surface", "--task", task.kind.rawValue, "--level", String(task.level), "--seed", String(task.seed)]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { self?.take(data) }
        }
        try process.run()
    }

    private func take(_ data: Data) {
        lock.withLock {
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                if let event = try? JSONDecoder().decode(BenchEvent.self, from: line) { received.append(event) }
            }
            lastLine = ProcessInfo.processInfo.systemUptime
        }
    }

    /// Pointer events only; the ready line is left out.
    var events: [BenchEvent] { lock.withLock { received.filter { $0.kind != .ready } } }

    func ready(timeoutMs: Int) async -> BenchEvent? {
        await poll(maxMs: timeoutMs) { self.lock.withLock { self.received.first { $0.kind == .ready } } != nil }
        return lock.withLock { received.first { $0.kind == .ready } }
    }

    /// Waits until the window has printed nothing for `quietMs`, so events still queued in it are counted.
    func settle(quietMs: Int = 400, maxMs: Int = 3_000) async {
        await poll(maxMs: maxMs) { (ProcessInfo.processInfo.systemUptime - self.lock.withLock { self.lastLine }) * 1000 >= Double(quietMs) }
    }

    func settle(untilDowns n: Int, maxMs: Int) async {
        await poll(maxMs: maxMs) { self.events.filter { $0.kind == .down }.count >= n }
    }

    private func poll(maxMs: Int, intervalMs: Int = 20, _ done: @escaping @Sendable () -> Bool) async {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(maxMs) / 1000
        while !done(), ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(for: .milliseconds(intervalMs))
        }
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }
}
