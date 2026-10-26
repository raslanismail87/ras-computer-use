import ArgumentParser
import Foundation
import RCUCanvas
import RCUCore
import RCUMac
import RCUModels
import RCUPaint

enum EngineFactory {
    static func make() -> TaskEngine {
        let client = try? Models.client()
        client?.warmUp()
        let judge = client.map { LunaJudge(client: $0) }
        let session = client?.sessionId ?? "rcu"
        return TaskEngine(desktop: desktop, planner: client.map { MercuryPlanner(client: $0) },
                          grounder: judge.map { MarkGrounder(desktop: desktop, judge: $0, sessionId: session) },
                          checker: judge.map { LunaScreenChecker(desktop: desktop, judge: $0, sessionId: session) },
                          memory: SkillMemory(directory: SkillMemory.defaultDirectory), sessionId: session)
    }
}

func parseAllow(_ s: String?) throws -> Set<RiskClass> {
    guard let s, !s.isEmpty else { return [] }
    return try Set(s.split(separator: ",").map { part in
        guard let r = RiskClass(rawValue: part.trimmingCharacters(in: .whitespaces)) else {
            throw ValidationError("unknown risk class '\(part)'; use \(RiskClass.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return r
    })
}

struct Do: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "do", abstract: "Execute a whole goal in an app (planning, acting and verifying internally).")
    @Option(help: "App name, bundle id or pid (default: frontmost).") var app: String?
    @Argument(help: "The goal, e.g. \"Create a new document and type Hello\".") var goal: String
    @Option(help: "Natural-language success criterion, checked visually when needed.") var criterion: String?
    @Option(help: "Allowed risk classes, comma separated (delete, overwrite, send, purchase, discard, quit, system, settings).") var allow: String?
    @Flag(help: "Use foreground input instead of background-first delivery.") var foreground = false
    @Option var budgetMs = 45_000
    @Flag var json = false

    func run() async throws {
        let engine = EngineFactory.make()
        let request = GoalRequest(app: app, goal: goal, successCriterion: criterion, timeBudgetMs: budgetMs, allow: try parseAllow(allow),
                                  delivery: foreground ? .foreground : .backgroundFirst)
        let result = await engine.run(request) { FileHandle.standardError.write(Data("· \($0)\n".utf8)) }
        if json { printJSON(result) } else { print(result.compactText) }
        if result.status != .succeeded { throw ExitCode(2) }
    }
}

struct Act: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run a guarded batch of steps written in the plan language (no planning).")
    @Option var app: String?
    @Option(help: "Program text (plan language); use \\n between lines.") var program: String?
    @Option(help: "Read the program from a file.") var file: String?
    @Option var allow: String?
    @Flag var foreground = false
    @Flag var json = false

    func run() async throws {
        // A one-line --program may separate steps with a literal "\n"; with real line breaks, "\n" is a text escape.
        let inline = program.map { $0.contains("\n") ? $0 : $0.replacingOccurrences(of: "\\n", with: "\n") }
        let text = try file.map { try String(contentsOfFile: $0, encoding: .utf8) } ?? inline ?? ""
        let parsed = try PlanDSL.parse(text)
        let engine = EngineFactory.make()
        let request = GoalRequest(app: app, goal: parsed.template ?? "act", allow: try parseAllow(allow), delivery: foreground ? .foreground : .backgroundFirst)
        let result = await engine.run(program: parsed, request: request) { FileHandle.standardError.write(Data("· \($0)\n".utf8)) }
        if json { printJSON(result) } else { print(result.compactText) }
        if result.status != .succeeded { throw ExitCode(2) }
    }
}

struct Skills: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List, show or forget learned skills.", subcommands: [SkillsList.self, SkillsShow.self, SkillsForget.self], defaultSubcommand: SkillsList.self)
}

struct SkillsList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list")
    @Option var app: String?

    func run() async throws {
        let skills = SkillMemory(directory: SkillMemory.defaultDirectory).list(app: app)
        if skills.isEmpty { print("no skills yet (\(SkillMemory.defaultDirectory))"); return }
        for s in skills.sorted(by: { $0.lastUsed > $1.lastUsed }) {
            print("\(s.id.prefix(8))  \(s.app)  \"\(s.template)\"  steps \(s.program.steps.count)  used \(s.uses)× (\(s.successes) ok)")
        }
    }
}

struct SkillsShow: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show")
    @Argument var id: String

    func run() async throws {
        guard let s = SkillMemory(directory: SkillMemory.defaultDirectory).list().first(where: { $0.id.hasPrefix(id) || $0.template == id }) else {
            throw ValidationError("no skill \(id)")
        }
        print("template: \(s.template)\napp: \(s.app) \(s.appVersion ?? "") language \(s.language ?? "-")\n" + PlanDSL.serialize(s.program))
    }
}

struct SkillsForget: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "forget")
    @Argument var idOrTemplate: String

    func run() async throws {
        let mem = SkillMemory(directory: SkillMemory.defaultDirectory)
        let full = mem.list().first { $0.id.hasPrefix(idOrTemplate) }?.id ?? idOrTemplate
        print("forgot \(mem.forget(full)) skill(s)")
    }
}
