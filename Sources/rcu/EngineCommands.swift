import ArgumentParser
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

enum EngineFactory {
    /// What callers of this process were shown: kept across engines (see `TaskEngine.init`).
    static let shown = TaskEngine.ShownStates()
    /// Persistent privacy-safe per-app structural atlas (verified `export def` macros & dialog-envelope skills).
    static let atlas = AppAtlas(directory: AppAtlas.defaultDirectory)

    /// Looks up persisted `AppAtlas` macros for the target app (plus any `app`/`launch` targets named in `programText`)
    /// when `programText` may invoke an external `use <macro>` (or when loading a `program_file`).
    static func atlasMacros(forApp appQuery: String?, programText: String?, fromFile: Bool = false) async -> [AtlasMacro] {
        let shouldLookup = fromFile || programText.map(GoalArguments.mayReferenceExternalMacro) == true
        guard shouldLookup else { return [] }
        let safety = SafetyGate()
        var macros: [AtlasMacro] = []
        var seen: Set<String> = []
        var triedQueries: Set<String> = []
        func collect(from query: String?) async {
            let queryKey = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            guard triedQueries.insert(queryKey).inserted else { return }
            guard let target = try? await desktop.resolveApp(query),
                  AppAccess.refusal(target, safety: safety) == nil else { return }
            let bundleKey = target.bundleId ?? target.name
            for var macro in atlas.macros(for: bundleKey) {
                if macro.bundleId == nil || macro.bundleId?.isEmpty == true { macro.bundleId = bundleKey }
                let scopedKey = "\(bundleKey.lowercased())::\(macro.name.lowercased())"
                if seen.insert(scopedKey).inserted {
                    macros.append(macro)
                }
            }
        }
        await collect(from: appQuery)
        if let programText {
            for targetApp in GoalArguments.referencedApps(in: programText) {
                await collect(from: targetApp)
            }
        }
        return macros
    }

    static func make() -> TaskEngine {
        let ceiling = Models.currentCeiling
        let client = ceiling.allowsRemoteInference ? Models.warmClient() : Models.clientOrNil()
        let allowFull = ceiling.disclosure == .full
        let judge = allowFull ? JudgeFactory.makeConfiguredJudge(remoteClient: client) : nil
        let healer = JudgeFactory.makeHealer()
        let session = client?.sessionId ?? "rcu"
        return TaskEngine(desktop: desktop, planner: allowFull ? client.map { ModelPlanner(client: $0) } : nil,
                          grounder: judge.map { MarkGrounder(desktop: desktop, judge: $0, sessionId: session) },
                          checker: judge.map { DecisionScreenChecker(desktop: desktop, judge: $0, sessionId: session) },
                          memory: SkillMemory(directory: SkillMemory.defaultDirectory), sessionId: session, shown: shown,
                          healer: healer, atlas: atlas)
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

/// The options `do` and `act` share.
struct RunOptions: ParsableArguments {
    @Option(help: "App name, bundle id or pid (default: frontmost).") var app: String?
    @Option(help: "Allowed risk classes, comma separated (delete, overwrite, send, purchase, discard, quit, system, settings).") var allow: String?
    @Flag(help: "Send pointer and key input as real input from the start: the app comes to the front and the real pointer and keyboard are used. Accessibility actions are still used where they apply.") var foreground = false
    @Option(help: "Time the run may take, in milliseconds.") var budgetMs = GoalArguments.defaultBudgetMs
    @Option(help: "Most steps the run may execute (default: 40 for do, 200 for act).") var maxSteps: Int?
    @Option(name: .customLong("input"), help: "A named value used as {name}: name=value, or name=@/path/to/file (repeatable).") var inputs: [String] = []
    @Flag var json = false

    func validate() throws {
        guard (1000...GoalArguments.maxBudgetMs).contains(budgetMs) else { throw ValidationError("--budget-ms must be between 1000 and \(GoalArguments.maxBudgetMs)") }
        if let maxSteps, !(1...GoalArguments.maxSteps).contains(maxSteps) { throw ValidationError("--max-steps must be between 1 and \(GoalArguments.maxSteps)") }
    }

    var delivery: DeliveryPreference { foreground ? .foreground : .backgroundFirst }

    func inputValues() throws -> [String: String] {
        do { return try GoalArguments.inputs(commandLine: inputs, read: Models.readFile) } catch { throw ValidationError("\(error)") }
    }

    /// Prints the result; exits with 2 unless the run succeeded or ran a caller's program to its end.
    func finish(_ result: GoalResult) throws {
        if json { printJSON(result) } else { print(GoalPresentation.text(result)) }
        if result.status != .succeeded && result.status != .completed { throw ExitCode(2) }
    }
}

let printProgress: @Sendable (String) -> Void = { diagnosticLine("· \($0)") }

struct Do: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "do", abstract: "Execute a whole goal in an app (planning, acting and verifying internally).")
    @Argument(help: "The goal, e.g. \"Create a new document and type Hello\".") var goal: String
    @Option(help: "Natural-language success criterion, checked visually when needed.") var criterion: String?
    @OptionGroup var options: RunOptions

    func run() async throws {
        let ceiling = Models.currentCeiling
        if ceiling.disclosure == .structural {
            throw ValidationError("do planning is disabled under structural disclosure policy")
        }
        var request = GoalRequest(app: options.app, goal: goal, successCriterion: criterion, timeBudgetMs: options.budgetMs,
                                  maxSteps: options.maxSteps ?? GoalArguments.defaultDoSteps, allow: try parseAllow(options.allow),
                                  delivery: options.delivery, inputs: try options.inputValues())
        request.privacy = ceiling
        let finalRequest = request
        let engine = EngineFactory.make()
        try options.finish(try await Lifecycle.operation { await engine.run(finalRequest, progress: printProgress) })
    }
}

struct Act: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run a program written in the plan language (no planning).")
    @Option(help: "Program text (plan language); use \\n between lines.") var program: String?
    @Option(help: "Read the program from a file.") var file: String?
    @Option(help: "What to print of the app after the run: none, changes or full (one command has no earlier observation to compare with, so changes prints all of it).") var observe = AfterObservation.none.rawValue
    @OptionGroup var options: RunOptions

    func run() async throws {
        // A one-line --program may separate steps with a literal "\n"; with real line breaks, "\n" is a text escape.
        let inline = program.map { $0.contains("\n") ? $0 : $0.replacingOccurrences(of: "\\n", with: "\n") }
        let text: String
        if let file {
            do { text = try Models.readFile(file) } catch { throw ValidationError("\(error)") }
        } else {
            text = inline ?? ""
        }
        let atlasMacros = await EngineFactory.atlasMacros(forApp: options.app, programText: text)
        let targetBundleId = atlasMacros.isEmpty ? nil : (try? await desktop.resolveApp(options.app))?.bundleId
        var call: GoalArguments.Act
        do {
            call = try GoalArguments.act(program: text, app: options.app, timeBudgetMs: options.budgetMs,
                                         maxSteps: options.maxSteps ?? GoalArguments.defaultActSteps, allow: try parseAllow(options.allow),
                                         delivery: options.delivery, inputs: try options.inputValues(),
                                         after: try GoalArguments.after(["observe": .string(observe)]),
                                         atlasMacros: atlasMacros, targetBundleId: targetBundleId)
        } catch let problem as GoalArguments.Problem {
            throw ValidationError(problem.description)
        }
        call.request.privacy = Models.currentCeiling
        let finalCall = call
        let engine = EngineFactory.make()
        try options.finish(try await Lifecycle.operation { await engine.run(program: finalCall.program, request: finalCall.request, progress: printProgress) })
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
            print("\(s.id.prefix(8))  \(s.app)  \"\(s.template)\"  steps \(s.program.steps.count)  used \(s.uses)× (\(s.successes) ok)\(s.demoted ? "  demoted" : "")")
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
