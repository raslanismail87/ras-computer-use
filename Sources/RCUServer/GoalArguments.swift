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
        /// Requested post-run image mode (`none`, `full`, `diff`, `canvas`, `roi`).
        public var imageMode: ImageMode
        /// Optional region of interest for `image: "roi"` (`"canvas:x,y,w,h"` or `"x,y,w,h"`).
        public var imageROI: ToolCatalog.RegionSpec?
        /// Optional plain-language intent for post-action visual critique (`ActionCritic` via `gemini-decision-2`),
        /// promoting `image` to `.fovea` and sending `cmd+z` automatically when `shouldUndo` holds.
        public var critic: String?
        /// Backward-compatible view: true whenever any image mode other than `.none` was requested.
        public var image: Bool { imageMode != .none }
    }

    /// A parsed color probe point or normalized box specification (e.g. `"canvas@(0.5,0.2)"`, `"w1@(0.3,0.4,0.1,0.1)"`).
    public struct ProbeSpec: Sendable, Equatable {
        public enum Space: String, Sendable, Equatable {
            case canvas
            case window
        }

        public var raw: String
        public var space: Space
        public var windowRef: String?
        /// Normalized rect in `space` (`width == 0 && height == 0` for a point probe).
        public var rect: ScreenRect

        public var isPoint: Bool { rect.width <= 0 || rect.height <= 0 }
        public var point: ScreenPoint { ScreenPoint(x: rect.x, y: rect.y) }

        public init(raw: String, space: Space, windowRef: String? = nil, rect: ScreenRect) {
            self.raw = raw
            self.space = space
            self.windowRef = windowRef
            self.rect = rect
        }
    }

    /// Parsed `look(topology: ...)` request.
    public struct TopologyRequest: Sendable, Equatable {
        public static let defaultGapPx = 6
        public var gapPx: Int
        public var previewFill: ProbeSpec?

        public init(gapPx: Int = defaultGapPx, previewFill: ProbeSpec? = nil) {
            self.gapPx = gapPx
            self.previewFill = previewFill
        }
    }

    /// Parsed Wave 2 visual inspection options for `look`.
    public struct LookOptions: Sendable, Equatable {
        public var region: ToolCatalog.RegionSpec?
        public var canvasRect: ScreenRect?
        public var resetCanvasRect: Bool
        public var zoom: Int?
        public var probes: [ProbeSpec]
        public var topology: TopologyRequest?
        public var compare: String?
        public var flipHorizontal: Bool

        public init(region: ToolCatalog.RegionSpec? = nil, canvasRect: ScreenRect? = nil, resetCanvasRect: Bool = false,
                    zoom: Int? = nil, probes: [ProbeSpec] = [], topology: TopologyRequest? = nil, compare: String? = nil,
                    flipHorizontal: Bool = false) {
            self.region = region
            self.canvasRect = canvasRect
            self.resetCanvasRect = resetCanvasRect
            self.zoom = zoom
            self.probes = probes
            self.topology = topology
            self.compare = compare
            self.flipHorizontal = flipHorizontal
        }
    }

    /// Parses `act`'s `image` argument (`bool` or `"none" | "full" | "diff" | "canvas" | "roi"`).
    /// Unknown strings or unexpected types fall back safely to `.none`.
    public static func parseImageMode(_ value: JSONValue?) -> ImageMode {
        guard let value else { return .none }
        if let b = value.bool { return b ? .full : .none }
        if let s = value.string {
            return ImageMode(rawValue: s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .none
        }
        return .none
    }

    public static func imageMode(_ a: [String: JSONValue]) -> ImageMode {
        if let raw = a["image"] { return parseImageMode(raw) }
        if a["image_roi"]?.string != nil { return .roi }
        return .none
    }

    public static func imageROI(_ a: [String: JSONValue]) throws -> ToolCatalog.RegionSpec? {
        guard let raw = a["image_roi"] else { return nil }
        guard let text = raw.string else {
            throw Problem("`image_roi` must be a string (got \(raw.debugText))")
        }
        guard let spec = ToolCatalog.parseRegionSpec(text) else {
            throw Problem("`image_roi` must be normalized \"[canvas:]x,y,w,h\" in 0..1 with positive width and height (got \"\(text.prefix(40))\")")
        }
        return spec
    }

    /// Parses a color probe / fill seed spec like `"canvas@(0.5,0.2)"`, `"canvas@(0.3,0.4,0.1,0.1)"`,
    /// `"w1@(0.3,0.4,0.1,0.1)"`, `"canvas:0.5,0.2"`, or `"0.5,0.2"`.
    public static func parseProbeSpec(_ raw: String) -> ProbeSpec? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        let space: ProbeSpec.Space
        var windowRef: String?
        let coordText: String

        if let atIdx = trimmed.firstIndex(of: "@") {
            let prefix = String(trimmed[..<atIdx]).trimmingCharacters(in: .whitespaces).lowercased()
            let suffix = String(trimmed[trimmed.index(after: atIdx)...]).trimmingCharacters(in: .whitespaces)
            guard suffix.hasPrefix("("), suffix.hasSuffix(")") else { return nil }
            coordText = String(suffix.dropFirst().dropLast())
            if prefix == "canvas" {
                space = .canvas
            } else if prefix.isEmpty {
                space = .window
            } else if prefix.hasPrefix("w"), prefix.count > 1, prefix.dropFirst().allSatisfy(\.isNumber) {
                space = .window
                windowRef = prefix
            } else {
                return nil
            }
        } else if lower.hasPrefix("canvas:") {
            space = .canvas
            coordText = String(trimmed.dropFirst("canvas:".count))
        } else if trimmed.hasPrefix("("), trimmed.hasSuffix(")") {
            space = .window
            coordText = String(trimmed.dropFirst().dropLast())
        } else {
            space = .window
            coordText = trimmed
        }

        let parts = coordText.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { Double($0) }
        guard parts.allSatisfy(\.isFinite) else { return nil }
        switch parts.count {
        case 2:
            let (x, y) = (parts[0], parts[1])
            guard x >= 0, x <= 1, y >= 0, y <= 1 else { return nil }
            return ProbeSpec(raw: trimmed, space: space, windowRef: windowRef, rect: ScreenRect(x: x, y: y, width: 0, height: 0))
        case 4:
            let (x, y, w, h) = (parts[0], parts[1], parts[2], parts[3])
            guard x >= 0, x <= 1, y >= 0, y <= 1, w > 0, h > 0, x + w <= 1.001, y + h <= 1.001 else { return nil }
            return ProbeSpec(raw: trimmed, space: space, windowRef: windowRef,
                             rect: ScreenRect(x: x, y: y, width: min(w, 1 - x), height: min(h, 1 - y)))
        default:
            return nil
        }
    }

    /// Parses Wave 2 visual options for `look` (`region`, `canvas_rect`, `zoom`, `probe`, `topology`).
    public static func lookOptions(_ a: [String: JSONValue]) throws -> LookOptions {
        let region: ToolCatalog.RegionSpec?
        if let raw = a["region"] {
            guard let s = raw.string, let parsed = ToolCatalog.parseRegionSpec(s) else {
                throw Problem("`region` must be normalized \"[canvas:]x,y,w,h\" in 0..1 (got \(raw.debugText))")
            }
            region = parsed
        } else {
            region = nil
        }

        let canvasRect: ScreenRect?
        var resetCanvasRect = false
        if let raw = a["canvas_rect"] {
            guard let s = raw.string else {
                throw Problem("`canvas_rect` must be normalized \"x,y,w,h\" in 0..1 or \"auto\" (got \(raw.debugText))")
            }
            if s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "auto" {
                canvasRect = nil
                resetCanvasRect = true
            } else if let parsed = ToolCatalog.parseNormalizedRegion(s) {
                canvasRect = parsed
            } else {
                throw Problem("`canvas_rect` must be normalized \"x,y,w,h\" in 0..1 or \"auto\" (got \(raw.debugText))")
            }
        } else {
            canvasRect = nil
        }

        let zoom: Int?
        if let raw = a["zoom"] {
            guard let z = raw.int, z == 2 || z == 4 else {
                throw Problem("`zoom` must be 2 or 4 (got \(raw.debugText))")
            }
            zoom = z
        } else {
            zoom = nil
        }

        var probes: [ProbeSpec] = []
        if let raw = a["probe"] {
            guard let arr = raw.array else { throw Problem("`probe` must be an array (got \(raw.debugText))") }
            for (i, item) in arr.enumerated() {
                guard let s = item.string, let spec = parseProbeSpec(s) else {
                    throw Problem("`probe` item \(i + 1) must be \"canvas@(x,y[,w,h])\" or \"w1@(x,y[,w,h])\" (got \(item.debugText))")
                }
                probes.append(spec)
            }
        }

        let topology: TopologyRequest?
        if let raw = a["topology"] {
            if let b = raw.bool {
                topology = b ? TopologyRequest() : nil
            } else if let obj = raw.object {
                let gapPx: Int
                if let g = obj["gap_px"] {
                    guard let v = g.int, (1...64).contains(v) else {
                        throw Problem("`topology`.gap_px must be an integer between 1 and 64 (got \(g.debugText))")
                    }
                    gapPx = v
                } else {
                    gapPx = TopologyRequest.defaultGapPx
                }
                let preview: ProbeSpec?
                if let pf = obj["preview_fill"] {
                    guard let s = pf.string, let spec = parseProbeSpec(s) else {
                        throw Problem("`topology`.preview_fill must be \"canvas@(x,y)\" or \"w1@(x,y)\" (got \(pf.debugText))")
                    }
                    preview = spec
                } else {
                    preview = nil
                }
                topology = TopologyRequest(gapPx: gapPx, previewFill: preview)
            } else {
                throw Problem("`topology` must be true, false, or an object (got \(raw.debugText))")
            }
        } else {
            topology = nil
        }

        let compare: String?
        if let raw = a["compare"] {
            guard let s = raw.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
                throw Problem("`compare` must be a non-empty local image file path (got \(raw.debugText))")
            }
            compare = s
        } else {
            compare = nil
        }

        return LookOptions(region: region, canvasRect: canvasRect, resetCanvasRect: resetCanvasRect, zoom: zoom,
                           probes: probes, topology: topology, compare: compare, flipHorizontal: a["flip_h"]?.bool == true)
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

    /// Opt-in selector healing mode for `act` (`off` by default; `safe` allows 1 bounded safe heal on `.notFound`).
    public static func heal(_ a: [String: JSONValue]) throws -> HealMode {
        guard let value = a["heal"] else { return .default }
        guard let name = value.string, let mode = HealMode(rawValue: name) else {
            throw Problem("`heal` must be one of \(HealMode.allCases.map(\.rawValue).joined(separator: ", ")) (got \(value.debugText))")
        }
        return mode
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
        if let raw = a["attention"]?.string, let parsed = AttentionPolicy.parse(raw) {
            if parsed == .strictBackground { return .backgroundFirst }
            if parsed == .foreground && a["foreground"] == nil { return .foreground }
        }
        return a["foreground"]?.bool == true ? .foreground : .backgroundFirst
    }

    public static func attention(_ a: [String: JSONValue]) throws -> AttentionPolicy? {
        guard let value = a["attention"] else { return nil }
        guard let raw = value.string, let parsed = AttentionPolicy.parse(raw) else {
            throw Problem("`attention` must be strict_background, background_first, or foreground (got \(value.debugText))")
        }
        return parsed
    }

    public static func goal(_ a: [String: JSONValue]) throws -> GoalRequest {
        guard let goal = a["goal"]?.string, !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Problem("`goal` is required") }
        return GoalRequest(app: a["app"]?.string, goal: goal, successCriterion: a["success_criterion"]?.string,
                           timeBudgetMs: a["time_budget_ms"]?.int ?? defaultBudgetMs, maxSteps: a["max_steps"]?.int ?? defaultDoSteps,
                           allow: try allow(a), delivery: delivery(a), inputs: try inputs(a),
                           attention: try attention(a))
    }

    /// `read` loads a `program_file`. Inputs fill the program's `{name}` placeholders and win over a `param` line of
    /// the same name, which is that placeholder's default.
    public static func act(_ a: [String: JSONValue], read: (String) throws -> String = ProgramFile.read,
                           atlasMacros: [AtlasMacro] = [], targetBundleId: String? = nil) throws -> Act {
        let text: String
        let fromFile: Bool
        switch (a["program"]?.string, a["program_file"]?.string) {
        case (.some, .some): throw Problem("give either `program` or `program_file`, not both")
        case (let inline?, nil): text = inline; fromFile = false
        case (nil, let path?): text = try read(path); fromFile = true
        case (nil, nil): throw Problem("`program` or `program_file` is required")
        }
        let mode = imageMode(a)
        let roi = try imageROI(a)
        let healMode = try heal(a)
        let attentionPolicy = try attention(a)
        let criticIntent = a["critic"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveMode: ImageMode = (mode == .none && criticIntent?.isEmpty == false) ? .fovea : mode
        return try act(program: text, app: a["app"]?.string, timeBudgetMs: a["time_budget_ms"]?.int ?? defaultBudgetMs,
                       maxSteps: a["max_steps"]?.int ?? defaultActSteps, allow: try allow(a), delivery: delivery(a),
                       inputs: try inputs(a), image: effectiveMode != .none, imageMode: effectiveMode, imageROI: roi,
                       critic: criticIntent?.isEmpty == true ? nil : criticIntent, after: try after(a),
                       refsNeedObservation: true, fromFile: fromFile, heal: healMode, atlasMacros: atlasMacros,
                       targetBundleId: targetBundleId, attention: attentionPolicy)
    }

    public static func act(program written: String, app: String?, timeBudgetMs: Int = defaultBudgetMs, maxSteps: Int = defaultActSteps,
                           allow: Set<RiskClass> = [], delivery: DeliveryPreference = .backgroundFirst, inputs: [String: String] = [:],
                           image: Bool = false, imageMode: ImageMode? = nil, imageROI: ToolCatalog.RegionSpec? = nil,
                           critic: String? = nil, after: AfterObservation = .none, refsNeedObservation: Bool = false,
                           fromFile: Bool = false, heal: HealMode = .off,
                           atlasMacros: [AtlasMacro] = [], targetBundleId: String? = nil,
                           attention: AttentionPolicy? = nil) throws -> Act {
        // The lines are judged as the caller wrote them, so that a problem names the caller's own line.
        let lines = ProgramLines(written)
        let text = PlanDSL.numbered(written)
        if let problem = lines.problem { throw Problem("the program does not parse: \(problem)") }
        // The parser checks every `{=…}` against the values it knows; supply numeric inputs strictly as validation
        // bindings (never as synthetic `param` declarations) so caller-supplied numbers never pollute `program.params`
        // or get persisted as fixed defaults in learned skills (R19-01).
        let validationNumbers = Dictionary(uniqueKeysWithValues: inputs.compactMap { key, value -> (String, String)? in
            guard value.range(of: #"^-?\d+(\.\d+)?$"#, options: .regularExpression) != nil else { return nil }
            return (key, value.trimmingCharacters(in: .whitespacesAndNewlines))
        })
        // Advertised `AppAtlas` macros referenced via `use <name>` (and not shadowed by a caller `def` / `export def`)
        // are appended as plain `def` blocks after `written` so caller line numbers stay unchanged and `exportedMacros`
        // keeps only definitions the caller explicitly marked `export def`.
        let injectedDefs = atlasMacroDefinitions(for: written, atlasMacros: atlasMacros, targetBundleId: targetBundleId ?? app)
        let declared = ([text] + injectedDefs).joined(separator: "\n")
        let program: Program
        do {
            program = try PlanDSL.parse(declared, inputs: inputs, validationInputs: validationNumbers)
        } catch let error as PlanDSL.ParseError {
            let named = error.issues.prefix(6).map(brief) + (error.issues.count > 6 ? ["and \(error.issues.count - 6) more"] : [])
            let joined = named.joined(separator: "; ")
            let hint = (!fromFile && error.issues.count <= 3) ? syntaxHint(for: error.issues) : nil
            let suffix = hint.flatMap { joined.count + $0.count < 420 ? $0 : nil } ?? ""
            throw Problem("the program does not parse: " + joined + suffix)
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
                                  refsNeedObservation: refsNeedObservation, heal: heal, attention: attention)
        let resolvedMode = imageMode ?? (image ? .full : .none)
        let cleanCritic = critic?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Act(program: program, request: request, imageMode: resolvedMode, imageROI: imageROI,
                   critic: cleanCritic?.isEmpty == true ? nil : cleanCritic)
    }

    /// Actionable one-line syntax hint for common inline PlanDSL mistakes (never quotes file content).
    static func syntaxHint(for issues: [String]) -> String? {
        for issue in issues {
            if issue.contains("if needs '<condition> : <step>'") {
                return " — hint: put spaces around ':' and ';', e.g. `if exists @AXSheet : press @AXButton\"OK\"`"
            }
            if issue.contains("read needs '-> {var}'") || issue.contains("read destination must be {var}") {
                return " — hint: write `read e5 -> {name}`"
            }
            if issue.contains("tainted variable") {
                return " — hint: `read` vars are data-only (`type`/`paste`/`set`/`value`/`contains`), never `key`/`menu`/`app`/`launch`/`call`/`file`/`{=expr}`"
            }
            if issue.contains("unexpected |") {
                return " — hint: use `or` between conditions; `|` is for target/menu fallbacks"
            }
            if issue.contains("unknown action 'tap'") {
                return " — hint: use `press` or `click`"
            }
            if issue.contains("unknown action 'scroll_into_view'") || issue.contains("unknown action 'scrollto'") {
                return " — hint: use `scroll_to T [in C]`"
            }
            if issue.contains("unknown action 'switch'") || issue.contains("unknown action 'switch_app'") {
                return " — hint: use `app \"Name\"`"
            }
            if issue.contains("'!' cannot negate") {
                return " — hint: `!` negates deterministic checks (`!exists`, `!window`, `!ocr_contains`), not `check` or `changed`"
            }
        }
        return nil
    }

    /// A parser message quotes the line it is about; a long one (a drawing's path data) is cut to its beginning and end.
    static func brief(_ issue: String) -> String {
        issue.count <= 320 ? issue : "\(issue.prefix(180)) … \(issue.suffix(120))"
    }

    /// True when `written` contains at least one `use <name>` call that is not already defined via `def`/`export def`
    /// inside `written` itself (fast bailout when `use` does not appear).
    public static func mayReferenceExternalMacro(_ written: String) -> Bool {
        guard written.range(of: "use", options: .caseInsensitive) != nil else { return false }
        let scan = scanMacros(in: PlanDSL.statements(written).map(\.text))
        return !scan.unbalanced && !scan.usedNames.subtracting(scan.definedNames).isEmpty
    }

    /// App names explicitly targeted by `app "..."` or `launch "..."` statements in `written`, in order of appearance.
    public static func referencedApps(in written: String) -> [String] {
        var apps: [String] = []
        var seen: Set<String> = []
        for stmt in PlanDSL.statements(written).map(\.text) {
            let trimmed = stmt.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("//") { continue }
            let line = stripTrailingComment(trimmed)
            let stripped = stripLeadingStepNumber(line)
            let lower = stripped.lowercased()
            let rest: Substring?
            if lower.hasPrefix("app ") {
                rest = stripped.dropFirst(4)
            } else if lower.hasPrefix("launch ") {
                rest = stripped.dropFirst(7)
            } else {
                rest = nil
            }
            guard let rest, let quoted = leadingQuotedString(rest.trimmingCharacters(in: .whitespaces)),
                  !quoted.isEmpty, !quoted.contains("{"), seen.insert(quoted).inserted else { continue }
            apps.append(quoted)
        }
        return apps
    }

    /// Serializes plain `def` blocks for `atlasMacros` referenced via `use <name>` in `written` (including transitive
    /// macro calls inside injected bodies) and NOT already defined via `def`/`export def` in `written`.
    static func atlasMacroDefinitions(for written: String, atlasMacros: [AtlasMacro],
                                      targetBundleId: String? = nil) -> [String] {
        guard !atlasMacros.isEmpty, written.range(of: "use", options: .caseInsensitive) != nil else { return [] }
        let scan = scanMacros(in: PlanDSL.statements(written).map(\.text))
        guard !scan.unbalanced else { return [] }
        let unresolved = scan.usedNames.subtracting(scan.definedNames)
        guard !unresolved.isEmpty else { return [] }

        // Scope macro lookup by `bundleId` when present; refuse ambiguous cross-app name collisions
        // when two distinct applications supply the same macro name without a matching `targetBundleId`.
        let wantedBundle = targetBundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var grouped: [String: [AtlasMacro]] = [:]
        for macro in atlasMacros {
            grouped[macro.name, default: []].append(macro)
        }
        var byName: [String: AtlasMacro] = [:]
        for (name, candidates) in grouped {
            let distinctBundles = Set(
                candidates.compactMap { $0.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty }
            )
            if let wantedBundle, !wantedBundle.isEmpty {
                if let exact = candidates.first(where: { $0.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wantedBundle }) {
                    byName[name] = exact
                } else if distinctBundles.isEmpty,
                          Set(candidates.map(\.bodyLines)).count == 1,
                          let legacy = candidates.first {
                    // Accept legacy unscoped macros (no recorded bundleId) only when no bundle-scoped
                    // candidate exists and all copies agree; any non-empty mismatched bundleId is refused.
                    byName[name] = legacy
                }
                continue
            }
            if distinctBundles.count > 1 { continue }
            if let first = candidates.first {
                byName[name] = first
            }
        }

        var blocks: [String] = []
        var queue = unresolved.sorted()
        var visited: Set<String> = []
        while !queue.isEmpty {
            let name = queue.removeFirst()
            guard !scan.definedNames.contains(name), visited.insert(name).inserted,
                  let macro = byName[name],
                  macro.verifiedCount >= 1,
                  validInputName(macro.name),
                  macro.params.allSatisfy(validInputName),
                  Set(macro.params).count == macro.params.count else { continue }
            let body = macro.bodyLines
                .flatMap { $0.split(whereSeparator: \.isNewline).map(String.init) }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !body.isEmpty else { continue }
            if let depHashes = macro.dependencyHashes, !depHashes.isEmpty {
                let depsMatch = depHashes.allSatisfy { depName, expectedHash in
                    // Refuse if the caller shadowed a hash-verified dependency with a local `def` (R2-22).
                    guard !scan.definedNames.contains(depName), let dep = byName[depName] else { return false }
                    return dep.computedHash(for: dep.bundleId ?? macro.bundleId) == expectedHash
                }
                guard depsMatch else { continue }
            }
            let header = "def \(macro.name)(\(macro.params.joined(separator: ", ")))"
            blocks.append(([header] + body + ["end"]).joined(separator: "\n"))
            let nested = scanMacros(in: body)
            for dep in nested.usedNames.sorted() where !visited.contains(dep) && !scan.definedNames.contains(dep) {
                queue.append(dep)
            }
        }
        return blocks
    }

    private struct MacroScan {
        var definedNames: Set<String> = []
        var usedNames: Set<String> = []
        var unbalanced = false
    }

    private static func scanMacros(in statements: [String]) -> MacroScan {
        var result = MacroScan()
        var blockDepth = 0

        func splitHeader(_ rest: String) -> (String, String)? {
            PlanDSL.splitOutsideQuotes(rest, separator: " : ") ?? PlanDSL.splitOutsideQuotes(rest, separator: ": ")
        }

        func scanInlineBody(_ bodyRaw: String) {
            let trimmed = bodyRaw.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("if ") { return }
            for segment in PlanDSL.splitAllOutsideQuotes(trimmed, separator: " ; ") {
                scanLine(segment, trackBlocks: false)
            }
        }

        func scanLine(_ raw: String, trackBlocks: Bool) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("//") { return }
            let line = stripTrailingComment(trimmed)
            if line.isEmpty { return }
            let stripped = stripLeadingStepNumber(line)
            let lower = stripped.lowercased()

            if lower == "end" || lower.hasPrefix("end ") {
                if trackBlocks {
                    if blockDepth > 0 { blockDepth -= 1 } else { result.unbalanced = true }
                }
                return
            }

            let defRest: String? = {
                if lower.hasPrefix("def ") {
                    return String(stripped.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                }
                if lower.hasPrefix("export ") {
                    let afterExport = stripped.dropFirst(7).trimmingCharacters(in: .whitespaces)
                    if afterExport.lowercased().hasPrefix("def ") {
                        return String(afterExport.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                    }
                }
                return nil
            }()
            if let rest = defRest {
                if let (sig, bodyRaw) = splitHeader(rest) {
                    if let name = macroIdentifier(from: sig) { result.definedNames.insert(name) }
                    scanInlineBody(bodyRaw)
                } else {
                    let head = rest.hasSuffix(":") ? String(rest.dropLast()).trimmingCharacters(in: .whitespaces) : rest
                    if let name = macroIdentifier(from: head) { result.definedNames.insert(name) }
                    if trackBlocks { blockDepth += 1 }
                }
                return
            }

            if lower.hasPrefix("repeat ") {
                let rest = String(stripped.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                if let (_, bodyRaw) = splitHeader(rest) {
                    scanInlineBody(bodyRaw)
                } else if trackBlocks {
                    blockDepth += 1
                }
                return
            }

            if lower.hasPrefix("foreach ") {
                let rest = String(stripped.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                if let (_, bodyRaw) = splitHeader(rest) {
                    scanInlineBody(bodyRaw)
                } else if trackBlocks {
                    blockDepth += 1
                }
                return
            }

            if lower.hasPrefix("use ") {
                let callRaw = String(stripped.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                if let name = macroIdentifier(from: callRaw) { result.usedNames.insert(name) }
            }
        }

        for stmt in statements { scanLine(stmt, trackBlocks: true) }
        if blockDepth != 0 { result.unbalanced = true }
        return result
    }

    private static func macroIdentifier(from head: String) -> String? {
        let trimmed = head.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let rawName: String
        if let open = trimmed.firstIndex(of: "(") {
            rawName = String(trimmed[..<open]).trimmingCharacters(in: .whitespaces)
        } else {
            rawName = String(trimmed.split(maxSplits: 1, whereSeparator: { $0.isWhitespace || $0 == ":" }).first ?? "")
        }
        return validInputName(rawName) ? rawName : nil
    }

    private static func stripLeadingStepNumber(_ line: String) -> String {
        let t = line.trimmingCharacters(in: .whitespaces)
        let lower = t.lowercased()
        if lower.hasPrefix("template:") || lower.hasPrefix("param ")
            || lower.hasPrefix("done:") || lower.hasPrefix("next:") || lower.hasPrefix("on ") {
            return t
        }
        let parts = t.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard parts.count == 2,
              Int(parts[0].trimmingCharacters(in: CharacterSet(charactersIn: ".):"))) != nil else { return t }
        return String(parts[1]).trimmingCharacters(in: .whitespaces)
    }

    private static func stripTrailingComment(_ line: String) -> String {
        var inQuotes = false
        var escaped = false
        var prevWasWhitespace = false
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if inQuotes {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inQuotes = false }
                prevWasWhitespace = false
            } else if ch == "\"" {
                inQuotes = true
                prevWasWhitespace = false
            } else if prevWasWhitespace, ch == "#" {
                let next = line.index(after: idx)
                if next == line.endIndex || line[next].isWhitespace {
                    return String(line[..<idx]).trimmingCharacters(in: .whitespaces)
                }
                prevWasWhitespace = false
            } else if prevWasWhitespace, ch == "/" {
                let next = line.index(after: idx)
                if next < line.endIndex, line[next] == "/" {
                    let after = line.index(after: next)
                    if after == line.endIndex || line[after].isWhitespace {
                        return String(line[..<idx]).trimmingCharacters(in: .whitespaces)
                    }
                }
                prevWasWhitespace = false
            } else {
                prevWasWhitespace = ch.isWhitespace
            }
            idx = line.index(after: idx)
        }
        return line
    }

    private static func leadingQuotedString(_ s: String) -> String? {
        guard s.first == "\"" else { return nil }
        var out = ""
        var escaped = false
        var idx = s.index(after: s.startIndex)
        while idx < s.endIndex {
            let ch = s[idx]
            if escaped {
                out.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "\"" {
                return out
            } else {
                out.append(ch)
            }
            idx = s.index(after: idx)
        }
        return nil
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
    var hasExpansion = false

    init(_ text: String) {
        for (number, statement) in Self.statements(text) {
            let line = statement.trimmingCharacters(in: .whitespaces)
            let lower = line.prefix(9).lowercased()
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("//") { continue }
            let directiveLine: String = {
                let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                guard parts.count == 2,
                      Int(parts[0].trimmingCharacters(in: CharacterSet(charactersIn: ".):"))) != nil else { return line }
                return String(parts[1]).trimmingCharacters(in: .whitespaces)
            }()
            let word = directiveLine.split(maxSplits: 1, whereSeparator: \.isWhitespace).first?.lowercased() ?? ""
            let isExportDef = word == "export" && directiveLine.dropFirst(6).trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("def ")
            if word == "repeat" || word == "foreach" || word == "def" || isExportDef || word == "use" || word == "end" {
                hasExpansion = true
            } else if line.first?.isNumber == true || PlanDSL.startsBareStep(line) {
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
        if hasExpansion {
            let missingHandlers = max(0, handlers - program.handlers.count)
            return missingHandlers > 0 ? "\(missingHandlers) of its \(handlers) handler lines were not read" : nil
        }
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
        do {
            return try SafeFile.readUTF8(at: path, maxBytes: maxBytes, keyFiles: keyFiles)
        } catch let err as SafeFileError {
            switch err {
            case .emptyPath:
                throw GoalArguments.Problem("the file path is empty")
            case .environmentFile:
                throw GoalArguments.Problem("\(path) is an environment file; it is not read")
            case .symlink:
                throw GoalArguments.Problem("\(path) is a symbolic link; give the path of the file itself")
            case .notFound:
                throw GoalArguments.Problem("\(path) does not exist")
            case .openFailed(_, let reason):
                throw GoalArguments.Problem("\(path) cannot be opened: \(reason)")
            case .statFailed:
                throw GoalArguments.Problem("\(path) cannot be inspected")
            case .notRegularFile:
                throw GoalArguments.Problem("\(path) is not a regular file")
            case .wrongOwner:
                throw GoalArguments.Problem("\(path) is not owned by you")
            case .insecurePermissions:
                throw GoalArguments.Problem("\(path) has unsafe permissions")
            case .holdsKeys:
                throw GoalArguments.Problem("\(path) holds model keys; it is not read")
            case .tooLarge:
                throw GoalArguments.Problem("\(path) is larger than \(maxBytes >> 20) MB")
            case .invalidUTF8:
                throw GoalArguments.Problem("\(path) is not UTF-8 text")
            }
        }
    }
}
