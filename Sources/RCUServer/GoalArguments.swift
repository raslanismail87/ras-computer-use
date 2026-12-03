import Foundation
import RCUCore

/// Turns the arguments of `do` and `act` into engine requests. Kept apart from the executable so it can be tested
/// without a desktop.
public enum GoalArguments {
    public struct Problem: Error, CustomStringConvertible, Equatable, Sendable {
        public var description: String
        public init(_ description: String) { self.description = description }
    }

    public static let defaultBudgetMs = 45_000
    public static let maxBudgetMs = 600_000
    public static let defaultDoSteps = 40
    /// A caller-written program is not limited by what a planner can write in one answer.
    public static let defaultActSteps = 200
    public static let maxSteps = 2_000

    public struct Act: Sendable {
        public var program: Program
        public var request: GoalRequest
        /// Attach a picture of the app's focused window after the run.
        public var image: Bool
    }

    /// What a tool call's result says of the app after the run (`observe`); a tool call reports the changes unless
    /// told otherwise.
    public static func after(_ a: [String: JSONValue]) throws -> AfterObservation {
        guard let value = a["observe"] else { return .changes }
        guard let name = value.string, let after = AfterObservation(rawValue: name) else {
            throw Problem("`observe` must be one of \(AfterObservation.allCases.map(\.rawValue).joined(separator: ", ")) (got \(value.debugText))")
        }
        return after
    }

    public static func allow(_ a: [String: JSONValue]) throws -> Set<RiskClass> {
        try Set((a["allow"]?.array ?? []).map { item in
            guard let s = item.string, let r = RiskClass(rawValue: s) else {
                throw Problem("unknown risk class \(item.debugText); use \(RiskClass.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            return r
        })
    }

    /// A program refers to an input as `{name}`, so a name is letters, digits and `_`.
    public static func validInputName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil
    }

    public static func inputs(_ a: [String: JSONValue]) throws -> [String: String] {
        var out: [String: String] = [:]
        for (name, value) in (a["inputs"]?.object ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard validInputName(name) else { throw Problem("input name \"\(name.prefix(40))\" must be letters, digits and _ (it is used as {name})") }
            guard let text = value.string else { throw Problem("input `\(name)` must be a string (got \(value.debugText))") }
            out[name] = text
        }
        return out
    }

    /// Command-line inputs: `name=value`, or `name=@path` to take the value from a file.
    public static func inputs(commandLine items: [String], read: (String) throws -> String = ProgramFile.read) throws -> [String: String] {
        var out: [String: String] = [:]
        for item in items {
            guard let eq = item.firstIndex(of: "="), eq != item.startIndex else { throw Problem("input \"\(item.prefix(40))\" must be name=value or name=@/path/to/file") }
            let name = String(item[..<eq])
            let value = String(item[item.index(after: eq)...])
            guard validInputName(name) else { throw Problem("input name \"\(name.prefix(40))\" must be letters, digits and _ (it is used as {name})") }
            out[name] = value.hasPrefix("@") ? try read(String(value.dropFirst())) : value
        }
        return out
    }

    private static func delivery(_ a: [String: JSONValue]) -> DeliveryPreference {
        a["foreground"]?.bool == true ? .foreground : .backgroundFirst
    }

    public static func goal(_ a: [String: JSONValue]) throws -> GoalRequest {
        guard let goal = a["goal"]?.string, !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Problem("`goal` is required") }
        return GoalRequest(app: a["app"]?.string, goal: goal, successCriterion: a["success_criterion"]?.string,
                           timeBudgetMs: a["time_budget_ms"]?.int ?? defaultBudgetMs, maxSteps: a["max_steps"]?.int ?? defaultDoSteps,
                           allow: try allow(a), delivery: delivery(a), inputs: try inputs(a))
    }

    /// `read` loads a `program_file`. Inputs fill the program's `{name}` placeholders and win over a `param` line of
    /// the same name, which is that placeholder's default.
    public static func act(_ a: [String: JSONValue], read: (String) throws -> String = ProgramFile.read) throws -> Act {
        let text: String
        switch (a["program"]?.string, a["program_file"]?.string) {
        case (.some, .some): throw Problem("give either `program` or `program_file`, not both")
        case (let inline?, nil): text = inline
        case (nil, let path?): text = try read(path)
        case (nil, nil): throw Problem("`program` or `program_file` is required")
        }
        return try act(program: text, app: a["app"]?.string, timeBudgetMs: a["time_budget_ms"]?.int ?? defaultBudgetMs,
                       maxSteps: a["max_steps"]?.int ?? defaultActSteps, allow: try allow(a), delivery: delivery(a),
                       inputs: try inputs(a), image: a["image"]?.bool == true, after: try after(a), refsNeedObservation: true)
    }

    public static func act(program written: String, app: String?, timeBudgetMs: Int = defaultBudgetMs, maxSteps: Int = defaultActSteps,
                           allow: Set<RiskClass> = [], delivery: DeliveryPreference = .backgroundFirst, inputs: [String: String] = [:],
                           image: Bool = false, after: AfterObservation = .none, refsNeedObservation: Bool = false) throws -> Act {
        // The lines are judged as the caller wrote them, so that a problem names the caller's own line.
        let lines = ProgramLines(written)
        let text = PlanDSL.numbered(written)
        if let problem = lines.problem { throw Problem("the program does not parse: \(problem)") }
        // The parser checks every `{=…}` against the values it knows, so a number given as an input is declared to it.
        // The declarations come last: an input wins over the program's own `param` line.
        let numbers = inputs.filter { $0.value.range(of: #"^-?\d+(\.\d+)?$"#, options: .regularExpression) != nil }.sorted { $0.key < $1.key }
        let declared = ([text] + numbers.map { "param \($0.key) = \($0.value.trimmingCharacters(in: .whitespacesAndNewlines))" }).joined(separator: "\n")
        let program: Program
        do {
            program = try PlanDSL.parse(declared)
        } catch let error as PlanDSL.ParseError {
            let named = error.issues.prefix(6).map(brief) + (error.issues.count > 6 ? ["and \(error.issues.count - 6) more"] : [])
            throw Problem("the program does not parse: " + named.joined(separator: "; "))
        } catch {
            throw Problem("the program does not parse: \(error)")
        }
        if let problem = lines.problem(parsedAs: program) { throw Problem("the program does not parse: \(problem)") }
        // The inputs stay beside the program: the engine fills them in as data, as given, wherever it reads the
        // program (`Program.resolved(with:)`), so braces in a value are never read as the plan's own.
        // A program the caller wrote is carried out as written: the checks that guard against a planner's mistakes
        // (a key on a surface that takes no text, a field the goal does not name) do not second-guess it.
        let request = GoalRequest(app: app, goal: program.template ?? "act", timeBudgetMs: timeBudgetMs, maxSteps: maxSteps,
                                  allow: allow, delivery: delivery, inputs: inputs, explicit: true, after: after,
                                  refsNeedObservation: refsNeedObservation)
        return Act(program: program, request: request, image: image)
    }

    /// A parser message quotes the line it is about; a long one (a drawing's path data) is cut to its beginning and end.
    static func brief(_ issue: String) -> String {
        issue.count <= 320 ? issue : "\(issue.prefix(180)) … \(issue.suffix(120))"
    }

}

/// A caller's program as its lines stand. The parser reads a planner's answer and skips what it does not know as prose
/// around the program. A host writes no prose: a line the parser would skip is a mistake (a step without its number,
/// an expectation on a line of its own), and running the rest without it would run a different program.
struct ProgramLines: Equatable {
    /// Lines (counted from 1) that are no statement, comment or continued quote.
    var stray: [Int] = []
    var steps = 0
    var handlers = 0
    var outcomes = 0

    init(_ text: String) {
        for (number, statement) in Self.statements(text) {
            let line = statement.trimmingCharacters(in: .whitespaces)
            let lower = line.prefix(9).lowercased()
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            if line.first?.isNumber == true || PlanDSL.startsBareStep(line) {
                steps += 1
            } else if lower.hasPrefix("on ") {
                handlers += 1
            } else if lower.hasPrefix("done:") {
                outcomes += 1
            } else if !["template:", "param ", "next:"].contains(where: lower.hasPrefix) {
                stray.append(number)
            }
        }
    }

    static func statements(_ text: String) -> [(line: Int, text: String)] { PlanDSL.statements(text) }

    /// What is wrong with the lines as written. Lines are named by number only: the text may come from a file, and a
    /// file that is no program is not quoted back to the caller.
    var problem: String? {
        if !stray.isEmpty {
            let named = stray.prefix(5).map(String.init).joined(separator: ", ") + (stray.count > 5 ? " and \(stray.count - 5) more" : "")
            return "line\(stray.count == 1 ? "" : "s") \(named): not a step, a handler, `done:`, `param`, `template:` or a # comment "
                + "(a step starts with its act, or with a number before it; an expectation follows its step on the same line after `->`)"
        }
        if outcomes > 1 { return "\(outcomes) `done:` lines; write one and join its checks with `and`" }
        return nil
    }

    /// Set when the parser took fewer steps or handlers than were written.
    func problem(parsedAs program: Program) -> String? {
        let missing = max(0, steps - program.steps.count) + max(0, handlers - program.handlers.count)
        return missing > 0 ? "\(missing) of its \(steps + handlers) step and handler lines were not read" : nil
    }
}

/// Reads a program or an input value from a file the caller named.
public enum ProgramFile {
    public static let maxBytes = 8 << 20

    public static func read(_ path: String) throws -> String { try read(path, keyFiles: []) }

    /// The text of a regular file owned by the user. Anything else (a link, a directory, a device, another user's
    /// file) is refused with the reason, as are key files, which this process never reads on a caller's word: a file
    /// named like an environment file, and any file that is one of `keyFiles` under whatever name (another spelling
    /// on a volume that ignores case, a hard link).
    public static func read(_ path: String, keyFiles: [String]) throws -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let name = (expanded as NSString).lastPathComponent.lowercased()
        guard !expanded.isEmpty else { throw GoalArguments.Problem("the file path is empty") }
        if name == ".env" || name.hasPrefix(".env.") { throw GoalArguments.Problem("\(path) is an environment file; it is not read") }
        // The checks run on the opened file, so what is checked is what is read.
        let fd = open(expanded, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ELOOP { throw GoalArguments.Problem("\(path) is a symbolic link; give the path of the file itself") }
            if code == ENOENT { throw GoalArguments.Problem("\(path) does not exist") }
            throw GoalArguments.Problem("\(path) cannot be opened: \(String(cString: strerror(code)))")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw GoalArguments.Problem("\(path) cannot be inspected") }
        guard info.st_mode & S_IFMT == S_IFREG else { throw GoalArguments.Problem("\(path) is not a regular file") }
        guard info.st_uid == getuid() else { throw GoalArguments.Problem("\(path) is not owned by you") }
        let holdsKeys = keyFiles.contains { keyFile in
            var key = stat()
            return stat((keyFile as NSString).expandingTildeInPath, &key) == 0 && key.st_dev == info.st_dev && key.st_ino == info.st_ino
        }
        guard !holdsKeys else { throw GoalArguments.Problem("\(path) holds model keys; it is not read") }
        let tooLarge = GoalArguments.Problem("\(path) is larger than \(maxBytes >> 20) MB")
        guard info.st_size <= maxBytes else { throw tooLarge }
        let data = (try? handle.read(upToCount: maxBytes + 1)) ?? Data()
        guard data.count <= maxBytes else { throw tooLarge }
        guard let text = String(data: data, encoding: .utf8) else { throw GoalArguments.Problem("\(path) is not UTF-8 text") }
        // A byte-order mark is no part of the text; left in, it would keep the first line from being a statement.
        return text.unicodeScalars.first == "\u{FEFF}" ? String(String.UnicodeScalarView(text.unicodeScalars.dropFirst())) : text
    }
}
