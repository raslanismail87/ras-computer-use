import ArgumentParser
import Foundation
import RCUBench
import RCUCore

enum BenchMode: String, ExpressibleByArgument, Codable, CaseIterable {
    /// `rcu act` with programs that know the task's geometry: perfect, instant perception.
    case oracle
    case predictiveOracle = "predictive-oracle"
    /// `rcu do` with the goal in words: the engine has to find everything on the screen.
    case goal = "do"
}

struct CallRecord: Codable {
    var status: String
    var summary: String?
    var wallMs: Double
    var engineMs: Double?
    var modelCost: Double?
    /// How each step's input went out: accessibility, background or foreground (the real pointer and keyboard).
    var modes: [String]?
}

struct TrialRecord: Codable {
    var task: String
    var kind: BenchKind
    var level: Int
    var seed: UInt64
    var mode: BenchMode
    var configuration: BenchConfiguration
    var passed: Bool
    var headline: String
    var metrics: [String: Double]
    var calls: [CallRecord]
    var wallMs: Double
    var date: String
    var events: String
}

struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run tasks against rcu and score what the task window received.")
    @Option(help: "Tasks, comma separated: trace, drag, chase, scene, regions.") var tasks: String?
    @Option(help: "Levels, comma separated (default: every level of each task).") var levels: String?
    @Option(help: "Seeds, comma separated.") var seeds = "1"
    @Option(help: "oracle (default), predictive-oracle (chase only), or do (the goal in words).") var mode: BenchMode = .oracle
    @Option(help: "Path of the rcu binary (default: the one built beside rcu-bench).") var rcu: String?
    @Option(help: "Directory for results and event logs (default: ~/Library/Logs/ras-computer-use/bench/<time>).") var out: String?
    @Option(help: "Time each trial may take, in milliseconds.") var budgetMs = 60_000
    @Flag(help: "Pass --foreground to rcu.") var foreground = false

    func run() async throws {
        let rcuPath = try Self.rcuBinary(rcu)
        let selection = tasks ?? (mode == .predictiveOracle ? "chase" : "trace,drag,chase")
        let kinds = try selection.split(separator: ",").map { part in
            guard let k = BenchKind(rawValue: part.trimmingCharacters(in: .whitespaces)) else { throw ValidationError("unknown task '\(part)'") }
            return k
        }
        if mode == .predictiveOracle, kinds.contains(where: { $0 != .chase }) {
            throw ValidationError("predictive-oracle supports only --tasks chase")
        }
        let seedList = try seeds.split(separator: ",").map { s in
            guard let v = UInt64(s.trimmingCharacters(in: .whitespaces)) else { throw ValidationError("bad seed '\(s)'") }
            return v
        }
        let levelList = try levels.map { try $0.split(separator: ",").map { s in
            guard let v = Int(s.trimmingCharacters(in: .whitespaces)) else { throw ValidationError("bad level '\(s)'") }
            return v
        } }
        let dir = URL(fileURLWithPath: out ?? Self.defaultDirectory())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let results = dir.appendingPathComponent("results.jsonl")
        FileManager.default.createFile(atPath: results.path, contents: nil)
        let log = try FileHandle(forWritingTo: results)
        let config = BenchConfiguration()
        print("mode=\(mode.rawValue) \(config.header)")
        let server = mode != .goal ? try await MCPClient(rcu: rcuPath, log: dir.appendingPathComponent("rcu-mcp.log")) : nil
        defer { server?.close() }

        var records: [TrialRecord] = []
        for kind in kinds {
            for level in levelList?.filter(kind.levels.contains) ?? Array(kind.levels) {
                for seed in seedList {
                    let task = try BenchTask(kind: kind, level: level, seed: seed)
                    diagnostic("▸ \(task.name) (\(mode.rawValue))")
                    let record = try await Trial(task: task, mode: mode, rcu: rcuPath, server: server, dir: dir, budgetMs: budgetMs,
                                                 foreground: foreground, configuration: config).run()
                    records.append(record)
                    log.write(try Self.line(record))
                    diagnostic("  \(record.passed ? "pass" : "FAIL")  \(record.headline)")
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
    /// The server oracle programs go to; `do` runs through the command line, which waits however long the goal takes.
    let server: MCPClient?
    let dir: URL
    let budgetMs: Int
    let foreground: Bool
    let configuration: BenchConfiguration

    func run() async throws -> TrialRecord {
        let surface = try SurfaceProcess(task: task)
        defer { surface.stop() }
        guard let ready = await surface.ready(timeoutMs: 10_000), let pid = ready.pid else {
            throw ValidationError("the task window did not open")
        }
        let started = ProcessInfo.processInfo.systemUptime
        var calls: [CallRecord] = []
        var extra: [String: Double] = [:]

        switch mode {
        case .goal:
            let (goal, criterion) = BenchDriver.goal(task)
            var args = ["do", goal, "--budget-ms", String(budgetMs), "--app", String(pid), "--json"] + (foreground ? ["--foreground"] : [])
            if let criterion { args += ["--criterion", criterion] }
            let rcuLog = dir.appendingPathComponent("\(task.name)-\(mode.rawValue).rcu.log")
            FileManager.default.createFile(atPath: rcuLog.path, contents: nil)
            calls.append(try await call(args, log: try FileHandle(forWritingTo: rcuLog)))
        case .predictiveOracle:
            guard let chase = task.chase, let t0 = ready.uptime else { throw ValidationError("missing chase start time") }
            extra = try await predictiveChase(chase, t0: t0, pid: pid, surface: surface, calls: &calls)
        case .oracle:
            if let program = BenchDriver.oracle(task) {
                calls.append(try await act(program, pid: pid, budgetMs: budgetMs))
            } else if let chase = task.chase, let t0 = ready.uptime {
                extra = try await chaseOracle(chase, t0: t0, pid: pid, surface: surface, calls: &calls)
            }
        }
        await surface.settle()
        let events = surface.events
        let wallMs = (ProcessInfo.processInfo.systemUptime - started) * 1000
        let eventsFile = dir.appendingPathComponent("\(task.name)-\(mode.rawValue).events.jsonl")
        try events.map { try Run.line($0) }.reduce(Data(), +).write(to: eventsFile)
        var score = BenchScoring.score(task, events: events)
        score.metrics.merge(extra) { a, _ in a }
        if let lag = extra["medianLagMs"] { score.headline += String(format: ", click lag %.0f ms", lag) }
        if let lead = extra["predictiveLagEWMAMs"] { score.headline += String(format: ", final EWMA lag %.0f ms", lead) }
        let realPointer = BenchScoring.foregroundCalls(calls.map(\.modes))
        score.metrics["foregroundCalls"] = Double(realPointer)
        if let note = BenchScoring.foregroundNote(realPointer, oracle: mode != .goal, asked: foreground) { score.headline += note }
        return TrialRecord(task: task.name, kind: task.kind, level: task.level, seed: task.seed, mode: mode, configuration: configuration, passed: score.passed,
                           headline: score.headline, metrics: score.metrics, calls: calls, wallMs: wallMs,
                           date: ISO8601DateFormatter().string(from: Date()), events: eventsFile.path)
    }

    func act(_ program: BenchDriver.Program, pid: Int32, budgetMs: Int) async throws -> CallRecord {
        guard let server else { throw ValidationError("oracle programs need the rcu server") }
        var arguments: [String: Any] = ["app": String(pid), "program": program.text, "time_budget_ms": budgetMs]
        if !program.inputs.isEmpty { arguments["inputs"] = program.inputs }
        if foreground { arguments["foreground"] = true }
        let (result, ms) = try await server.call("act", arguments, timeoutMs: budgetMs + 15_000)
        let timing = result["timing"] as? [String: Any]
        let modes = (result["steps"] as? [[String: Any]])?.compactMap { $0["mode"] as? String }
        return CallRecord(status: result["status"] as? String ?? "unknown", summary: result["summary"] as? String, wallMs: ms,
                          engineMs: timing?["total_ms"] as? Double, modelCost: timing?["model_cost"] as? Double, modes: modes)
    }

    /// Clicks where the dot is at the moment each program is written, one `act` call per click, until the wanted hits
    /// land, three times as many clicks went out, or the budget is spent. The lag is how long a click took to arrive.
    func chaseOracle(_ chase: BenchTask.Chase, t0: Double, pid: Int32, surface: SurfaceProcess,
                     calls: inout [CallRecord]) async throws -> [String: Double] {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(budgetMs) / 1000
        var planned: [Double] = []
        while planned.count < chase.hitsWanted * 3, ProcessInfo.processInfo.systemUptime < deadline {
            var state = ChaseState(chase)
            for e in surface.events { state.apply(e) }
            if state.hits >= chase.hitsWanted { break }
            let t = ProcessInfo.processInfo.systemUptime - t0
            planned.append(t)
            let remaining = max(1000, Int((deadline - ProcessInfo.processInfo.systemUptime) * 1000))
            calls.append(try await act(BenchDriver.click(at: chase.position(at: t)), pid: pid, budgetMs: min(remaining, 10_000)))
            await surface.settle(untilDowns: planned.count, maxMs: 500)
        }
        let downs = surface.events.filter { $0.kind == .down }.map(\.t)
        let lags = zip(planned, downs).map { ($1 - $0) * 1000 }.sorted()
        return lags.isEmpty ? [:] : ["medianLagMs": lags[lags.count / 2]]
    }

    func predictiveChase(_ chase: BenchTask.Chase, t0: Double, pid: Int32, surface: SurfaceProcess,
                         calls: inout [CallRecord]) async throws -> [String: Double] {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(budgetMs) / 1000
        var predictor = BenchDriver.PredictiveOracle()
        var lags: [Double] = []
        while calls.count < chase.hitsWanted * 3, ProcessInfo.processInfo.systemUptime < deadline {
            let events = surface.events
            var state = ChaseState(chase)
            for event in events { state.apply(event) }
            if state.hits >= chase.hitsWanted { break }
            let downs = events.filter { $0.kind == .down }.count
            let remaining = max(1000, Int((deadline - ProcessInfo.processInfo.systemUptime) * 1000))
            let t = ProcessInfo.processInfo.systemUptime - t0
            calls.append(try await act(predictor.click(chase, at: t), pid: pid, budgetMs: min(remaining, 10_000)))
            await surface.settle(untilDowns: downs + 1, maxMs: 500)
            let arrivals = surface.events.dropFirst(events.count).filter { $0.kind == .down && $0.t >= t }
            if arrivals.count == 1, let down = arrivals.first {
                predictor.observe(plannedAt: t, downAt: down.t)
                lags.append((down.t - t) * 1000)
            }
        }
        var metrics = ["predictiveLagEWMAMs": predictor.lagSec * 1000]
        if !lags.isEmpty { metrics["predictiveMedianLagMs"] = lags.sorted()[lags.count / 2] }
        return metrics
    }

    func call(_ args: [String], log: FileHandle) async throws -> CallRecord {
        let output = try await ChildProcess.run(rcu, args)
        log.write(Data("$ rcu \(args.prefix(2).joined(separator: " ")) …\n".utf8) + output.stderr)
        if let result = try? JSONDecoder().decode(GoalResult.self, from: output.stdout) {
            return CallRecord(status: result.status.rawValue, summary: result.summary, wallMs: output.ms,
                              engineMs: result.timing.totalMs, modelCost: result.timing.modelCost,
                              modes: result.steps.compactMap { $0.mode?.rawValue })
        }
        let tail = String(decoding: output.stderr.suffix(400), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return CallRecord(status: "exit \(output.status)", summary: tail, wallMs: output.ms)
    }
}

enum ChildProcess {
    struct Output: Sendable {
        var status: Int32
        var stdout: Data
        var stderr: Data
        var ms: Double
    }

    static func run(_ path: String, _ args: [String]) async throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        // `waitUntilExit` can miss an exit when called off the main thread and wait forever; the handler does not.
        let exited = DispatchGroup()
        exited.enter()
        process.terminationHandler = { _ in exited.leave() }
        let start = ProcessInfo.processInfo.systemUptime
        try process.run()
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                // Both pipes are drained at once: a child that fills one while the other is read would never exit.
                let group = DispatchGroup()
                nonisolated(unsafe) var stdout = Data(), stderr = Data()
                DispatchQueue.global().async(group: group) { stdout = out.fileHandleForReading.readDataToEndOfFile() }
                DispatchQueue.global().async(group: group) { stderr = err.fileHandleForReading.readDataToEndOfFile() }
                group.wait()
                exited.wait()
                continuation.resume(returning: Output(status: process.terminationStatus, stdout: stdout, stderr: stderr,
                                                      ms: (ProcessInfo.processInfo.systemUptime - start) * 1000))
            }
        }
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
