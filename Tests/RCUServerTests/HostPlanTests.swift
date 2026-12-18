import Foundation
import Testing
@testable import RCUServer
@testable import RCUCore

func args(_ json: String) -> [String: JSONValue] {
    (try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))).object!
}

@Suite struct ActCatalogueTests {
    static let act = ToolCatalog.named("act")!

    @Test func actAndLookAreAlwaysLoadedWhileModelToolsDefer() {
        #expect(Set(ToolCatalog.all.filter(\.alwaysLoad).map(\.name)) == ["look", "act"])
        #expect(Set(ToolCatalog.all.filter { !$0.alwaysLoad }.map(\.name)) == ["do", "ask", "decompose_image", "job"])
        #expect(MCPServer.instructions.contains("`act`"))
    }

    @Test func theDescriptionCarriesTheWholeGrammar() {
        let d = Self.act.description
        for act in ["press|click|dclick|rclick|hover|focus T", "type|paste|set|select [T] \"text\"",
                    "key|keydown|keyup <combo>", "menu \"", "drag T T", "scroll [T] dy [dx]",
                    "scroll_to T [in C] [within DUR]", "wait <ms>", "launch \"App\"", "app \"App\"",
                    "activate", "read T -> {var}", "draw T", "escalate \"reason\"", "call \"",
                    "`if` COND `:`", "`on` COND `:`"] {
            #expect(d.contains(act), "act: \(act)")
        }
        for target in ["e12", "w1", "m1", "@Role\"label\"#id", "@\"label\"", "text\"OCR\"", "mark\"desc\"",
                       "T@(0.5,0.5)", "(x,y)", "`inside`", "near|right_of|left_of|below|above", "`#1`/`#-1`", "`[B2]`"] {
            #expect(d.contains(target), "target: \(target)")
        }
        for expectation in ["window|gone window", "exists|gone|focused T", "value|contains T", "ocr_contains",
                            "changed [T]", "file \"p\"", "front \"App\"", "style [T]", "color|region_color T",
                            "check \"", "{=expr}"] {
            #expect(d.contains(expectation), "expectation: \(expectation)")
        }
        for addition in ["box=x,y,w,h", "fit=stretch", "pressure=taper", "speed=pps", "with cmd+shift+option+ctrl+fn",
                         "\\t=Tab, \\n=Return", "restores pasteboard", "`completed`", "`succeeded`", "step numbers optional",
                         "`repeat`", "`foreach`", "`def`", "`use`", "@btn", "@field", "@chk", "@sheet",
                         "rect", "circle", "ellipse", "line", "arrow", "poly", "star", "grid", "hatch"] {
            #expect(d.contains(addition), "addition: \(addition)")
        }
    }

    @Test func theDescriptionsFilePanelSnippetIsAValidProgram() throws {
        // Every inline backticked step from the File panels example in `actDescription` parses cleanly.
        let program = """
        key cmd+s -> exists @AXSheet
        type "/abs/path.ext"
        press @AXButton"Save" -> gone @AXSheet within 10s
        done: file "/abs/path.ext"
        """
        let parsed = try GoalArguments.act(program: program, app: nil).program
        #expect(parsed.steps.count == 3)
        #expect(parsed.steps[0].expect == .exists(Target(role: "AXSheet")))
        #expect(parsed.steps[2].expect == .gone(Target(role: "AXSheet")) && parsed.steps[2].timeoutMs == 10_000)
        #expect(parsed.doneWhen == .fileExists("/abs/path.ext"))
    }

    @Test func theDescriptionsSettingsAndModifiersAreRead() throws {
        #expect(try PlanDSL.parse("1 click e5 with shift").steps[0].modifiers == [.shift])
        #expect(try PlanDSL.parse("1 drag e3 e9 with option+cmd").steps[0].modifiers?.count == 2)
        let settings = try PlanDSL.parse("1 draw w1 \"M 0 0 L 9 9\" box=0,0,200,100 fit=stretch pressure=0.4 speed=1200").steps[0].options
        #expect(settings == ["box": "0,0,200,100", "fit": "stretch", "pressure": "0.4", "speed": "1200"])
    }

    @Test func theSchemasOfferTheHostPlanParameters() {
        let act = Self.act.inputSchema["properties"]?.object ?? [:]
        #expect(Set(act.keys) == ["program", "program_file", "app", "inputs", "allow", "foreground", "attention", "time_budget_ms", "max_steps", "image", "image_roi", "critic", "observe", "heal"])
        #expect(act["attention"]?["enum"] == ["strict_background", "background_first", "foreground"])
        #expect(act["observe"]?["enum"] == ["changes", "full", "none"])
        #expect(act["heal"]?["enum"] == ["off", "safe"])
        #expect(act["time_budget_ms"]?["maximum"] == 600_000 && act["time_budget_ms"]?["minimum"] == 1000)
        #expect(act["inputs"]?["additionalProperties"]?["type"] == "string")
        #expect(Self.act.inputSchema["required"] == nil, "either program or program_file")
        let goal = ToolCatalog.named("do")?.inputSchema["properties"]?.object ?? [:]
        #expect(goal["inputs"] != nil && goal["max_steps"] != nil)
    }
}

@Suite struct ActArgumentTests {
    @Test func defaultsFollowTheToolContract() throws {
        let call = try GoalArguments.act(args(#"{"program":"1 key cmd+n"}"#))
        #expect(call.request.timeBudgetMs == 45_000 && call.request.maxSteps == 200)
        #expect(call.request.delivery == .backgroundFirst && call.request.allow.isEmpty && !call.image)
        #expect(call.request.goal == "act" && call.program.steps.count == 1)
    }

    @Test func everyParameterReachesTheRequest() throws {
        let call = try GoalArguments.act(args(#"""
        {"program":"template: Fill the sheet\n1 click e3\n2 paste \"{rows}\"","app":"Numbers","time_budget_ms":120000,"max_steps":12,
         "allow":["overwrite"],"foreground":true,"image":true,"inputs":{"rows":"a\tb\nc\td"}}
        """#))
        #expect(call.request.app == "Numbers" && call.request.timeBudgetMs == 120_000 && call.request.maxSteps == 12)
        #expect(call.request.allow == [.overwrite] && call.request.delivery == .foreground && call.image)
        #expect(call.request.goal == "Fill the sheet")
        #expect(call.request.inputs == ["rows": "a\tb\nc\td"])
        #expect(call.program.resolved(with: call.request.inputs).steps[1].text == "a\tb\nc\td", "the program's {rows} is the caller's value")
    }

    @Test func anInputWinsOverTheProgramsDefault() throws {
        let call = try GoalArguments.act(args(#"{"program":"param name = Draft\n1 type \"{name}\"","inputs":{"name":"Final"}}"#))
        #expect(call.program.resolved(with: call.request.inputs).steps[0].text == "Final")
        #expect(try GoalArguments.act(args(#"{"program":"param name = Draft\n1 type \"{name}\""}"#)).program.resolved.steps[0].text == "Draft")
    }

    @Test(arguments: [(#"{}"#, "`program` or `program_file` is required"),
                      (#"{"program":"1 key cmd+n","program_file":"/tmp/p.txt"}"#, "not both"),
                      (#"{"program":"1 fly e1"}"#, "does not parse"),
                      (#"{"program":"1 key cmd+n","inputs":{"my rows":"x"}}"#, "letters, digits and _"),
                      (#"{"program":"1 key cmd+n","inputs":{"rows":3}}"#, "must be a string"),
                      (#"{"program":"1 key cmd+n","allow":["everything"]}"#, "unknown risk class")])
    func problemsAreNamed(_ json: String, _ expected: String) {
        #expect { try GoalArguments.act(args(json)) } throws: { "\($0)".contains(expected) }
    }

    @Test func aNumberGivenAsAnInputCanBeComputedWith() throws {
        let call = try GoalArguments.act(args(#"{"program":"1 type \"{=n*2}\" -> value e3 \"{={n}+1}\"","inputs":{"n":"21"}}"#))
        #expect(call.program.resolved(with: call.request.inputs).steps[0].text == "42")
        #expect(call.program.resolved(with: call.request.inputs).steps[0].expect == .valueEquals(Target(ref: "e3"), "22"))
        let overridden = try GoalArguments.act(program: "param n = 5\n1 type \"{=n*2}\"", app: nil, inputs: ["n": "21"])
        #expect(overridden.program.resolved(with: overridden.request.inputs).steps[0].text == "42", "the input wins over the program's own value")
        // R19-01: numeric inputs validate `{=...}` without being injected as synthetic `param` defaults.
        #expect(call.program.params.isEmpty)
        #expect(overridden.program.params == ["n": "5"])
        let withUnusedNum = try GoalArguments.act(
            program: "template: Save note as {value}\nparam value = default\n1 set @AXTextField\"Out\" \"{value}\"\ndone: value @AXStaticText\"Status\" \"Saved\"",
            app: "Fake",
            inputs: ["value": "Alice", "customer_id": "987654"]
        )
        #expect(withUnusedNum.program.params == ["value": "default"])
        #expect(throws: GoalArguments.Problem.self) { try GoalArguments.act(program: "1 type \"{=n*2}\"", app: nil, inputs: ["n": "many"]) }
        #expect(throws: GoalArguments.Problem.self) { try GoalArguments.act(program: "1 type \"{=n*2}\"", app: nil) }
    }

    @Test func bracesThatAreNoSyntaxArriveAsGiven() throws {
        let rows = "{\"a\": 1}\t{=SUM(A1:A3)}\t{unknown}\n{x:name} {rows}"
        let call = try GoalArguments.act(program: "1 paste \"{rows}\"", app: nil, inputs: ["rows": rows])
        #expect(call.program.resolved(with: call.request.inputs).steps[0].text == rows && call.request.inputs == ["rows": rows])
    }

    /// A program's own `param` values are computed and filled in; an input is data and arrives as given, whatever
    /// braces it holds.
    @Test(arguments: [["rows": "a\t{=2+2}\nb\t{=10/4}"], ["a": "A[{b}]", "b": "B[{a}]"], ["rows": "{=n}", "n": "3"], ["file": "{path:name}", "path": "/tmp/a.txt"]])
    func aValueWithBracesArrivesAsGiven(_ inputs: [String: String]) throws {
        let names = inputs.keys.sorted()
        let program = names.enumerated().map { "\($0.offset + 1) paste \"{\($0.element)}\"" }.joined(separator: "\n")
        let call = try GoalArguments.act(program: program, app: nil, inputs: inputs)
        let texts = call.program.resolved(with: call.request.inputs).steps.map(\.text)
        #expect(texts == names.map { inputs[$0] })
        // The program itself still only names them.
        #expect(call.program.steps.map(\.text) == names.map { "{\($0)}" })
    }

    @Test func aProgramsOwnValuesAreStillWorkedOutAroundAnInput() throws {
        let call = try GoalArguments.act(program: "param sep = ;\nparam sum = {=2+2}\n1 type \"{a}{sep}{sum}\"", app: nil, inputs: ["a": "x{sep}y"])
        #expect(call.program.resolved(with: call.request.inputs).steps[0].text == "x{sep}y;4")
        #expect(try GoalArguments.goal(args(#"{"goal":"Paste {rows}","inputs":{"rows":"{=2+2}"}}"#)).inputs == ["rows": "{=2+2}"])
        #expect(try GoalArguments.inputs(commandLine: ["a=A[{b}]", "b=B"]) == ["a": "A[{b}]", "b": "B"])
    }

    @Test func aProgramFileIsReadThroughTheGivenReader() throws {
        let call = try GoalArguments.act(args(#"{"program_file":"/somewhere/drawing.plan"}"#)) { path in
            #expect(path == "/somewhere/drawing.plan")
            return "1 draw e7 \"M 0 0 L 100 100\""
        }
        #expect(call.program.steps.first?.action == .draw)
    }

    @Test func doTakesInputsAndAStepLimit() throws {
        let request = try GoalArguments.goal(args(#"{"goal":"Enter {rows} into the table","inputs":{"rows":"1\t2"},"max_steps":90,"time_budget_ms":90000}"#))
        #expect(request.inputs == ["rows": "1\t2"] && request.maxSteps == 90 && request.timeBudgetMs == 90_000)
        #expect(try GoalArguments.goal(args(#"{"goal":"g"}"#)).maxSteps == 40)
        #expect(throws: GoalArguments.Problem.self) { try GoalArguments.goal(args(#"{"goal":"  "}"#)) }
    }

    @Test func commandLineInputsAreValuesOrFiles() throws {
        let values = try GoalArguments.inputs(commandLine: ["title=Q3 = final", "rows=@/data/rows.tsv", "empty="]) { path in
            #expect(path == "/data/rows.tsv")
            return "a\tb\n"
        }
        #expect(values == ["title": "Q3 = final", "rows": "a\tb\n", "empty": ""])
        for bad in ["novalue", "=x", "two words=x"] {
            #expect(throws: GoalArguments.Problem.self) { try GoalArguments.inputs(commandLine: [bad]) }
        }
    }
}

@Suite struct StrictProgramTests {
    func problem(_ program: String) -> String {
        do { _ = try GoalArguments.act(program: program, app: nil); return "" } catch { return "\(error)" }
    }

    @Test func aLineThatIsNoStatementRejectsTheProgram() {
        // A step may be written without its number; what is neither a step nor another statement is still named.
        let dropped = "1 menu \"Edit › Select All\"\nkey delete\n- 3 type \"x\"\ndone contains @AXTable \"Pears\""
        #expect(problem(dropped).contains("lines 3, 4: not a step"), "\(problem(dropped))")
        let unguarded = "1 click e31\n  -> focused e31\n2 paste \"x\""
        #expect(problem(unguarded).contains("line 2: not a step") && problem(unguarded).contains("after `->`"))
        #expect(problem("Here is the program:\n1 key cmd+n").contains("line 1"))
        #expect(problem("1 key cmd+n\ndone: exists e1\ndone: exists e2").contains("2 `done:` lines"))
    }

    @Test func commentsFencesBlankLinesAndContinuedQuotesBelongToTheProgram() throws {
        let text = """
        ```
        # fill the table

        // from the selected cell
        template: Fill the table
        param n = 2
        1 paste "Item\tQty
        Apples\t3

        3rd row"
        on window "Replace" : escalate "overwrite"
        2 key return -> gone window "Replace"
        done: exists e1 and exists e2
        ```
        """
        let lines = ProgramLines(text)
        #expect(lines.stray.isEmpty && lines.steps == 2 && lines.handlers == 1 && lines.outcomes == 1)
        let program = try GoalArguments.act(program: text, app: nil).program
        #expect(program.steps.count == 2 && program.handlers.count == 1 && program.doneWhen != nil)
        #expect(program.steps[0].text == "Item\tQty\nApples\t3\n\n3rd row")
        #expect(ProgramLines("1 paste \"a\n2 key return").steps == 2, "a statement ends a quote left open")
    }

    @Test func numberedRowsInsideAQuoteAreTextAsTheParserReadsThem() throws {
        let rows = "1 type e9 \"Scores:\n1 Ada 90\n2 Alan 85\"\n2 key return"
        let program = try GoalArguments.act(program: rows, app: nil).program
        #expect(program.steps.count == 2 && program.steps[0].text == "Scores:\n1 Ada 90\n2 Alan 85" && program.steps[1].action == .key)
        #expect(ProgramLines(rows).steps == 2)
        let tabbed = "1 paste e9 \"Item\tQty\n1\tApples\t3\n2\tPears\t5\"\ndone: contains e9 \"Pears\""
        #expect(try GoalArguments.act(program: tabbed, app: nil).program.steps.count == 1)
        // After the rows the quote is closed: a step written without its number is the second step.
        let unnumbered = try GoalArguments.act(program: rows.replacingOccurrences(of: "\n2 key return", with: "\nkey return"), app: nil).program
        #expect(unnumbered.steps.map(\.id) == [1, 2] && unnumbered.steps[0].text == "Scores:\n1 Ada 90\n2 Alan 85" && unnumbered.steps[1].action == .key)
        // A line that is no statement is still named.
        #expect(problem(rows + "\nthen save").contains("line 5: not a step"), "\(problem(rows + "\nthen save"))")
        // A numbered line that names an act ends a quote left open.
        #expect(ProgramLines("1 type \"unterminated\n2 key return\ndone: exists e1").steps == 2)
    }

    @Test func strayLinesAreNamedByNumberAndNeverQuoted() {
        let notAProgram = "TOKEN=synthetic-secret-value\r\n[default]\r\nuser = someone\r\n1 key a\r\n"
        let text = problem(notAProgram)
        #expect(text.contains("lines 1, 2, 3:") && !text.contains("synthetic") && !text.contains("someone"), "\(text)")
        let many = problem((1...9).map { "note \($0)" }.joined(separator: "\n"))
        #expect(many.contains("lines 1, 2, 3, 4, 5 and 4 more"), "\(many)")
    }

    @Test func aLongLineInAParserMessageIsCutShort() {
        let path = (0..<4_000).map { "L \($0) \($0)" }.joined(separator: " ")
        let text = problem("1 key cmd+n\n2 scribble e7 \"M 0 0 \(path)\"")
        #expect(text.count < 500 && text.contains("2 scribble e7 \"M 0 0 L 0 0") && text.hasSuffix("unknown action 'scribble'"), "\(text.prefix(300))")
        let many = problem("10 key cmd+n\n" + (1...9).map { "\($0) fly e\($0)" }.joined(separator: "\n"))
        #expect(many.contains("1 fly e1") && many.contains("6 fly e6") && !many.contains("7 fly e7") && many.hasSuffix("and 3 more"), "\(many)")
    }

    @Test func everyStatementWrittenMustHaveBeenRead() {
        let lines = ProgramLines("1 key a\n2 key b\non window \"X\" : key return")
        let one = Step(id: 1, action: .key, text: "a")
        #expect(lines.problem(parsedAs: Program(steps: [one]))?.contains("2 of its 3 step and handler lines were not read") == true)
        let all = Program(steps: [one, Step(id: 2, action: .key, text: "b")], handlers: [Handler(when: .windowAppears("X"), steps: [one])])
        #expect(lines.problem(parsedAs: all) == nil)
    }

    @Test func planDSL3ExpansionKeywordsAreAcceptedByProgramLines() {
        let expanded = """
        def fill(k, v)
        click @field"{k}"
        type "{v}"
        end
        repeat 3 : key tab
        foreach {name, val} in {rows}
        use fill("{name}", "{val}")
        end
        """
        let lines = ProgramLines(expanded)
        #expect(lines.stray.isEmpty && lines.hasExpansion)
        // Even if expansion produces a different count of steps than source lines, problem(parsedAs:) accepts it.
        #expect(lines.problem == nil)
        #expect(lines.problem(parsedAs: Program(steps: [Step(id: 1, action: .key, text: "tab")])) == nil)
    }
}

@Suite struct ProgramFileTests {
    let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-programfile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func problem(_ path: String) -> String {
        do { _ = try ProgramFile.read(path); return "" } catch { return "\(error)" }
    }

    @Test func aRegularFileOfTheUserIsRead() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("drawing.plan")
        try Data("1 draw e7 \"M 0 0 L 9 9\"\n".utf8).write(to: file)
        #expect(try ProgramFile.read(file.path) == "1 draw e7 \"M 0 0 L 9 9\"\n")
        #expect(try GoalArguments.act(args(#"{"program_file":"\#(file.path)"}"#)).program.steps.count == 1)
        let marked = dir.appendingPathComponent("marked.plan")
        try (Data([0xEF, 0xBB, 0xBF]) + Data("1 key cmd+n\r\n2 key cmd+w\r\n".utf8)).write(to: marked)
        #expect(try GoalArguments.act(args(#"{"program_file":"\#(marked.path)"}"#)).program.steps.count == 2, "a byte-order mark is no part of the first line")
    }

    @Test func anythingElseIsRefusedWithTheReason() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("p.plan")
        try Data("1 key cmd+n\n".utf8).write(to: file)
        let link = dir.appendingPathComponent("link.plan")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let binary = dir.appendingPathComponent("binary.plan")
        try Data([0xFF, 0xFE, 0xFD, 0x00, 0xC3]).write(to: binary)
        let env = dir.appendingPathComponent(".env")
        try Data("1 key cmd+n\n".utf8).write(to: env)

        #expect(problem(link.path).contains("symbolic link"))
        #expect(problem(dir.path).contains("not a regular file"))
        #expect(problem(dir.appendingPathComponent("missing.plan").path).contains("does not exist"))
        #expect(problem(binary.path).contains("not UTF-8"))
        #expect(problem(env.path).contains("environment file"))
        #expect(problem(dir.appendingPathComponent(".env.inception").path).contains("environment file"))
        #expect(problem("").contains("empty"))
        var info = stat()
        if getuid() != 0, stat("/etc/hosts", &info) == 0, info.st_uid != getuid() { #expect(problem("/etc/hosts").contains("not owned by you")) }
    }

    @Test func aKeyFileIsRefusedUnderAnyNameAndSpelling() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = dir.appendingPathComponent("model-keys.txt")
        try Data("1 key cmd+n\n".utf8).write(to: keys)
        let link = dir.appendingPathComponent("drawing.plan")
        try FileManager.default.linkItem(at: keys, to: link)
        let other = dir.appendingPathComponent("other.plan")
        try Data("1 key cmd+w\n".utf8).write(to: other)
        func problem(_ path: String) -> String {
            do { _ = try ProgramFile.read(path, keyFiles: [keys.path, dir.appendingPathComponent("absent").path]); return "" } catch { return "\(error)" }
        }
        #expect(problem(keys.path).contains("holds model keys"))
        #expect(problem(link.path).contains("holds model keys"), "the same file under another name")
        #expect(problem(other.path).isEmpty)
        #expect(try ProgramFile.read(link.path) == "1 key cmd+n\n", "without key files the name rule alone applies")
        for name in [".ENV", ".Env", ".ENV.Inception", ".env.local"] {
            #expect(problem(dir.appendingPathComponent(name).path).contains("environment file"), "\(name)")
        }
    }

    @Test func aFileThatIsTooLargeIsNotRead() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("huge.plan")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(ProgramFile.maxBytes) + 1)
        try handle.close()
        #expect(problem(file.path).contains("larger than"))
    }
}

@Suite struct SchemaValidationTests {
    @Test(arguments: [("job", #"{"job_id":"job-1-abc","action":"stop"}"#, "must be one of status, wait, cancel"),
                      ("do", #"{"goal":"g","timeBudgetMs":9000}"#, "unknown argument `timeBudgetMs`"),
                      ("do", #"{"app":"TextEdit"}"#, "`goal` is required"),
                      ("do", #"{"goal":"g","allow":["erase"]}"#, "`allow` item 1 must be one of"),
                      ("do", #"{"goal":"g","inputs":"rows"}"#, "`inputs` must be an object"),
                      ("act", #"{"program":"1 key a","inputs":{"rows":["a","b"]}}"#, "`inputs`.rows must be a string"),
                      ("act", #"{"program":"1 key a","max_steps":0}"#, "at least 1"),
                      ("act", #"{"program":"1 key a","time_budget_ms":600001}"#, "at most 600000"),
                      ("act", #"{"program":7}"#, "`program` must be a string"),
                      ("ask", #"{"questions":[1,2,3,4,5,6,7,8,9,10,11,12,13]}"#, "at most 12 items")])
    func theFirstProblemIsNamed(_ tool: String, _ json: String, _ expected: String) {
        #expect(ToolCatalog.invalidArgument(tool, args(json))?.contains(expected) == true, "\(ToolCatalog.invalidArgument(tool, args(json)) ?? "accepted")")
    }

    @Test(arguments: [("do", #"{"goal":"g","inputs":{"rows":"a\tb"},"max_steps":2000,"allow":["delete","send"]}"#),
                      ("act", #"{"program_file":"~/p.plan","image":true,"time_budget_ms":600000}"#),
                      ("job", #"{"job_id":"job-1-abc","action":"cancel"}"#), ("job", "{}"), ("look", #"{"app":"Finder","menu":true}"#)])
    func validArgumentsPass(_ tool: String, _ json: String) {
        #expect(ToolCatalog.invalidArgument(tool, args(json)) == nil)
    }
}
