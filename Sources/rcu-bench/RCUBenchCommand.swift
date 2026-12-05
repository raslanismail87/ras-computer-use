import ArgumentParser
import Foundation
import RCUBench
import RCUCore

@main
struct RCUBenchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rcu-bench",
        abstract: "Graded pointer tasks for rcu: trace an outline, drag onto a target, click a moving dot.",
        subcommands: [Run.self, ListTasks.self, Score.self, Surface.self, Dump.self])
}

struct ListTasks: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "Show every task and level.")
    @Option var seed: UInt64 = 1

    func run() async throws {
        for kind in BenchKind.allCases {
            for level in kind.levels {
                let task = try BenchTask(kind: kind, level: level, seed: seed)
                var detail = ""
                if let d = task.drag { detail = String(format: "handle %.0f pt, %.0f pt away", d.side, d.start.distance(to: d.target)) }
                if let c = task.chase { detail = String(format: "dot %.0f pt across at %.0f pt/s", 2 * c.radius, c.speed) }
                if task.trace != nil { detail = ["circle", "star", "curve"][level - 1] }
                if let s = task.scene { detail = "\(s.shapes.count) shapes" }
                if let r = task.regions { detail = "\(r.targets.count) regions" }
                print("\(task.name.padding(toLength: 14, withPad: " ", startingAt: 0)) \(detail.padding(toLength: 32, withPad: " ", startingAt: 0)) \(BenchDriver.goal(task).goal)")
            }
        }
    }
}

struct Score: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Score a saved events file again (after a change to the scoring).")
    @Argument(help: "An .events.jsonl file written by `run`.") var events: String
    @Option var task: BenchKind
    @Option var level: Int
    @Option var seed: UInt64 = 1

    func run() async throws {
        let spec = try BenchTask(kind: task, level: level, seed: seed)
        let lines = try String(contentsOfFile: events, encoding: .utf8).split(separator: "\n")
        let parsed = lines.compactMap { try? JSONDecoder().decode(BenchEvent.self, from: Data($0.utf8)) }
        let score = BenchScoring.score(spec, events: parsed)
        print("\(score.passed ? "pass" : "FAIL")  \(score.headline)")
    }
}

struct Dump: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Print a seeded BenchTask specification as JSON.")
    @Option var task: BenchKind
    @Option var level: Int = 1
    @Option var seed: UInt64 = 1

    func run() async throws {
        let spec = try BenchTask(kind: task, level: level, seed: seed)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try enc.encode(spec)
        if let text = String(data: data, encoding: .utf8) { print(text) }
    }
}
