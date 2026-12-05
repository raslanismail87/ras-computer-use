import Foundation

/// Chooses among candidate programs for the same goal without running them, in two stages. First admissibility: what
/// the goal names that the program must produce (files to save, quoted names, exact colours, sizes) has to appear in
/// what the program executes, not merely in its template or parameters; a candidate that leaves one out is rejected.
/// Then cost (lower is better): fewer steps, a completion check, no typing into non-text elements, no expected numbers
/// the model worked out itself. A step counts once whatever it carries: one draw or paste with a page of data costs
/// what one click costs. Coverage is a necessary condition, never a proof that a program is complete.
public enum PlanScore {
    /// One thing the goal asks for that a program leaves out, or one reason it cannot run as written.
    public enum Gap: Sendable, Equatable {
        case output(String)
        case name(String)
        case colour(String)
        case size([String])
        case number(String, unit: String)
        case visualUnavailable
        case savesBeforeChange(step: Int)
        /// Formatting the goal names (style traits) that no check reads from the text itself.
        case format([String])
        /// A ref the observation does not show.
        case unknownRef(String)
        /// A command that asks for more (its title ends in an ellipsis) is expected to open a window by a title the plan
        /// cannot have seen.
        case guessedWindow(String)
        /// A step types into a table cell and leaves the text uncommitted (no Return or Tab after it).
        case uncommittedCell(step: Int)
        /// The goal asks for a new document and no step makes one: the program would write into one already open.
        case newDocument
        /// The goal replaces a text's content and the program only inserts (types or pastes with nothing selected).
        case insertsInsteadOfReplacing(step: Int)

        public var reason: String {
            switch self {
            case .output: return "missing-output"
            case .name: return "missing-name"
            case .colour: return "missing-colour"
            case .size: return "missing-size"
            case .number: return "missing-number"
            case .visualUnavailable: return "visual-unavailable"
            case .savesBeforeChange: return "saves-before-change"
            case .format: return "missing-format-check"
            case .unknownRef: return "unknown-ref"
            case .guessedWindow: return "guessed-window"
            case .uncommittedCell: return "uncommitted-cell"
            case .newDocument: return "no-new-document"
            case .insertsInsteadOfReplacing: return "inserts-instead-of-replacing"
            }
        }
    }

    public struct Assessment: Sendable, Equatable {
        /// A short content-free identifier of the candidate (a hash of its text).
        public var id: String
        public var admissible: Bool
        /// Reason codes for rejection (`missing-output`, `missing-name`, `missing-colour`, `missing-size`), one per gap.
        public var reasons: [String]
        public var score: Double
        /// How the score is made up, by component.
        public var components: [String: Double]
        /// What keeps the candidate from being admitted (empty when it is admissible).
        public var gaps: [Gap] = []
        /// The candidate ends with `next:`: it stops at a screen it has not seen and leaves the rest to a later round.
        public var partial = false

        /// Admissible, complete, and nothing counts against it but its steps: another candidate could only be shorter.
        public var isClean: Bool { admissible && !partial && components.keys.allSatisfy { $0 == "steps" } }
    }

    public static func score(_ p: Program, goal: String, observation: String) -> Double {
        assess(p, goal: goal, observation: observation).score
    }

    public static func best(_ programs: [Program], goal: String, observation: String, contract: GoalContract? = nil) -> Program? {
        select(programs, goal: goal, observation: observation, contract: contract).best
    }

    /// The cheapest admissible candidate (earliest on ties), with the assessment of every candidate. A candidate that
    /// stops at `next:` is cheap only on paper: it costs at least one more round of observing and planning. So where a
    /// complete candidate has nothing against it, the partial ones do not compete with it.
    public static func select(_ programs: [Program], goal: String, observation: String, contract: GoalContract? = nil,
                              visualUnavailable: Bool = false, done: [String] = [], inputs: [String] = []) -> (best: Program?, assessments: [Assessment]) {
        let assessed = programs.map {
            assess($0, goal: goal, observation: observation, contract: contract, visualUnavailable: visualUnavailable, done: done, inputs: inputs)
        }
        var candidates = assessed.enumerated().filter { $0.element.admissible }
        if candidates.contains(where: { $0.element.isClean }) { candidates.removeAll { $0.element.partial } }
        let pick = candidates.min { a, b in
            a.element.score != b.element.score ? a.element.score < b.element.score : a.offset < b.offset
        }
        return (pick.map { programs[$0.offset] }, assessed)
    }

    /// What `p` leaves out of the goal or cannot do as written: the one account of admission, which `assess` turns into
    /// reason codes and a planner into the words it sends back to the model. `done` describes steps earlier programs of
    /// the run already performed: a replan that continues after them covers what they did (it is told not to redo it).
    /// `inputs` are the caller's named values ("name = preview", see `inputValue`): the data of a step that uses
    /// `{name}` is not in the program, so what admission can see of it is the preview of that value.
    public static func gaps(_ p: Program, goal: String, observation: String, contract: GoalContract? = nil,
                            visualUnavailable: Bool = false, done: [String] = [], inputs: [String] = []) -> [Gap] {
        let own = executedText(p, observation: observation)
        let used = inputs.filter { entry in inputName(entry).map { own.contains("{\($0.lowercased())}") } ?? false }
        // Where a step uses an input, admission reads the preview of the value in place of the placeholder (whose name
        // is not something the program enters).
        func seen(_ text: String) -> String {
            let filled = used.reduce(text) { text, entry in
                text.replacingOccurrences(of: "{\((inputName(entry) ?? "").lowercased())}", with: inputValue(entry).lowercased())
            }
            return ([filled] + done.map { $0.lowercased() }).joined(separator: "\n")
        }
        let executed = seen(own)
        let screen = observation.lowercased()
        let contract = contract ?? GoalContract.derive(goal: goal, criterion: nil)
        var gaps: [Gap] = []
        // A program that stops at a screen it has not seen (`next:`) leaves the rest of the goal to the programs planned
        // from that screen: its obligations are checked when the run completes, not here.
        if p.next == nil {
            for path in contract.outputs where !covers(executed, path) { gaps.append(.output(path)) }
            // A name inside an output path is not evidence that it was entered in the document.
            var named = executed
            for path in contract.outputs {
                named = named.replacingOccurrences(of: path.lowercased(), with: " ")
                    .replacingOccurrences(of: (path as NSString).expandingTildeInPath.lowercased(), with: " ")
            }
            for name in goalQuotes(goal) where !named.contains(name.lowercased()) && !screen.contains(name.lowercased()) {
                if !contract.outputs.contains(where: { $0.contains(name) }) { gaps.append(.name(name)) }
            }
            for hex in colours(goal) where !executed.contains(hex.lowercased()) && !executed.contains(String(hex.lowercased().dropFirst())) {
                gaps.append(.colour(hex))
            }
            // A size is entered as numbers, drawn or dragged across, or lies in the data a step takes from an input.
            // The numbers inside a figure's own data are coordinates: a draw step meets a size by its geometry alone.
            let entered = seen(executedText(p, observation: observation) { $0.action != .draw })
            for size in dimensions(goal) where !size.allSatisfy({ entered.contains($0) }) && !spans(p, size: size, observation: observation)
                && !takesSizedData(p, from: used) {
                gaps.append(.size(size))
            }
            for n in unitNumbers(goal) where !containsNumber(executed, n.number) { gaps.append(.number(n.number, unit: n.unit)) }
            let unchecked = uncheckedFormats(p, goal: goal)
            if !unchecked.isEmpty { gaps.append(.format(unchecked)) }
            if let menu = guessedWindow(p, observation: observation) { gaps.append(.guessedWindow(menu)) }
            if asksForNewDocument(goal), !makesDocument(p, done: done, observation: observation) { gaps.append(.newDocument) }
            if contract.replacement != nil, let step = insertsOnly(p) { gaps.append(.insertsInsteadOfReplacing(step: step)) }
        }
        if visualUnavailable, usesVisualJudge(p) { gaps.append(.visualUnavailable) }
        if let call = savesBeforeChange(p, contract: contract) { gaps.append(.savesBeforeChange(step: call)) }
        if let step = uncommittedCell(p, observation: observation) { gaps.append(.uncommittedCell(step: step)) }
        gaps += unknownRefs(p, observation: observation).map { .unknownRef($0) }
        return gaps
    }

    /// The element and window refs `p` names (targets, drag destinations, expectations, handlers and its completion
    /// check) that `observation` does not show, each once, in the order the program names them. A program is judged
    /// against the observation it was planned from: refs number one snapshot, so one the observation lacks names
    /// nothing or a different element. Only a whole observation, with its window headers or "windows: none", tells
    /// which refs exist; without one (none given, or a few lines of one) nothing is judged.
    static func unknownRefs(_ p: Program, observation: String) -> [String] {
        var named: [String] = []
        func add(_ t: Target?) {
            guard let t else { return }
            if let ref = t.ref { named.append(ref) }
            if let scope = t.scope {
                switch scope {
                case .inside(let inner), .spatial(_, let inner): add(inner)
                case .ordinal, .cell: break
                }
            }
            for fb in t.fallbacks { add(fb) }
        }
        func add(_ c: Condition?) {
            switch c {
            case .exists(let t)?, .gone(let t)?, .valueEquals(let t, _)?, .contains(let t, _)?, .focused(let t)?,
                 .colorIs(let t, _)?, .regionColor(let t, _)?:
                add(t)
            case .regionChanged(let t)?, .styled(let t, _, _)?, .ocrContains(let t, _)?, .visualMatch(let t, _, _)?:
                add(t)
            case .all(let cs)?, .any(let cs)?:
                cs.forEach { add($0) }
            case .not(let inner)?:
                add(inner)
            default: break
            }
        }
        for step in PlanDSL.allSteps(p) {
            add(step.target)
            add(step.to)
            add(step.expect)
            add(step.guardCondition)
        }
        p.handlers.forEach { add($0.when) }
        add(p.doneWhen)
        guard !named.isEmpty else { return [] }
        let shown = ShownRefs(observation)
        guard shown.whole else { return [] }
        var seen = Set<String>()
        return named.filter { seen.insert($0).inserted && !shown.contains($0) }
    }

    /// The refs an observation shows, read in one pass: every ref written outside quotes (an element's line, a cell in
    /// a row's line, a window's header and the sheet it names), every ref of a range of empty cells (`e23..e26 empty`),
    /// and the cells that follow each first cell of a group of empty rows (`rows 2-4 empty: first cells e31 e37 (6
    /// cells per row, …)`, else as many as the table above has columns). Where the list of first cells is cut short
    /// (`… e37 …`), every element ref from its first cell on counts: the rows it leaves out are not told.
    struct ShownRefs {
        /// The observation has its window headers (or says the app has no window): it shows every ref there is.
        private(set) var whole = false
        private var refs = Set<String>()
        /// Element numbers, sorted and disjoint.
        private var spans: [ClosedRange<Int>] = []
        private var openFrom: Int?

        init(_ observation: String) {
            var spans: [ClosedRange<Int>] = []
            var columns: Int?
            for line in observation.split(separator: "\n", omittingEmptySubsequences: true) {
                let bytes = Array(line.utf8)
                // Element numbers written outside quotes, in order.
                var elements: [Int] = []
                // The first end of an `eA..eB` range (a cell's name in quotes may follow it), and whether `..` followed.
                var rangeStart: Int?, afterDots = false
                var ellipsis = false, quoted = false
                var i = 0
                while i < bytes.count {
                    let b = bytes[i]
                    if quoted {
                        if b == 0x5C { i += 2; continue }
                        if b == 0x22 { quoted = false }
                        i += 1
                        continue
                    }
                    if b == 0x22 { quoted = true; i += 1; continue }
                    if b == 0x2E, i + 1 < bytes.count, bytes[i + 1] == 0x2E, rangeStart != nil, !afterDots {
                        afterDots = true
                        i += 2
                        continue
                    }
                    if (b == 0x65 || b == 0x77 || b == 0x6D), i == 0 || !Self.alphanumeric(bytes[i - 1]), i + 1 < bytes.count, Self.digit(bytes[i + 1]) {
                        var end = i + 1, n = 0
                        while end < bytes.count, Self.digit(bytes[end]) {
                            if end - i <= Self.maxDigits { n = n * 10 + Int(bytes[end] - 0x30) }
                            end += 1
                        }
                        refs.insert(String(decoding: bytes[i..<end], as: UTF8.self))
                        // Ranges and rows take part only with numbers that cannot overflow when they are counted on.
                        if b == 0x65, end - i - 1 <= Self.maxDigits {
                            elements.append(n)
                            if afterDots, let a = rangeStart, a <= n { spans.append(a...n) }
                            rangeStart = afterDots ? nil : n
                        } else {
                            rangeStart = nil
                        }
                        afterDots = false
                        i = end
                        continue
                    }
                    if b == 0xE2, i + 2 < bytes.count, bytes[i + 1] == 0x80, bytes[i + 2] == 0xA6 { ellipsis = true }
                    rangeStart = nil
                    afterDots = false
                    i += 1
                }
                let text = line.drop { $0 == " " || $0 == "\t" }
                if text.hasPrefix("window w") || text.hasPrefix("windows: none") { whole = true }
                if text.hasPrefix("rows "), let list = text.range(of: "first cells ") {
                    let width = max(1, Self.number(before: " cells per row", in: text[list.upperBound...]) ?? columns ?? 1)
                    for f in elements { spans.append(f...(f + width - 1)) }
                    if ellipsis, let low = elements.min() { openFrom = min(openFrom ?? low, low) }
                } else if text.contains(" rows × "), let n = Self.number(before: " columns", in: text) {
                    columns = n
                } else if let xPos = text.range(of: "×"),
                          let afterX = text[xPos.upperBound...].split(maxSplits: 1, whereSeparator: { !$0.isNumber }).first,
                          let n = Int(afterX),
                          text[..<xPos.lowerBound].last?.isNumber == true {
                    columns = n
                }
            }
            spans.sort { $0.lowerBound < $1.lowerBound }
            for span in spans {
                if let last = self.spans.last, span.lowerBound <= last.upperBound + 1 {
                    self.spans[self.spans.count - 1] = last.lowerBound...max(last.upperBound, span.upperBound)
                } else {
                    self.spans.append(span)
                }
            }
        }

        func contains(_ ref: String) -> Bool {
            if refs.contains(ref) { return true }
            guard ref.hasPrefix("e"), let n = Int(ref.dropFirst()) else { return false }
            if let low = openFrom, n >= low { return true }
            var lo = 0, hi = spans.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if spans[mid].upperBound < n { lo = mid + 1 } else { hi = mid }
            }
            return lo < spans.count && spans[lo].contains(n)
        }

        private static let maxDigits = 9
        private static func digit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }
        private static func alphanumeric(_ b: UInt8) -> Bool { digit(b) || (b | 0x20 >= 0x61 && b | 0x20 <= 0x7A) || b >= 0x80 }

        /// The whole number written just before `marker` ("6 cells per row", "4 rows × 2 columns").
        private static func number(before marker: String, in text: Substring) -> Int? {
            guard let r = text.range(of: marker) else { return nil }
            let digits = text[..<r.lowerBound].reversed().prefix { $0.isASCII && $0.isNumber }
            return digits.isEmpty || digits.count > maxDigits ? nil : Int(String(digits.reversed()))
        }
    }

    /// The name an `inputs` entry starts with ("rows = Item…").
    static func inputName(_ entry: String) -> String? {
        let name = entry.drop { $0 == "{" || $0 == " " || $0 == "-" }.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
        return name.isEmpty ? nil : String(name)
    }

    /// What an `inputs` entry shows of the value itself: the preview after the name and its "=" or ":", without a
    /// closing count such as "… (30 lines)". The name and the count describe the value; neither is in it.
    static func inputValue(_ entry: String) -> String {
        guard let name = inputName(entry), let head = entry.range(of: name) else { return "" }
        return entry[head.upperBound...]
            .replacingOccurrences(of: #"^\}? *[=:]? ?"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*\(\d[^()]*\)\s*$"#, with: "", options: .regularExpression)
    }

    /// Whether a step takes from one of `inputs` data whose size the program cannot show: the figure handed to a draw
    /// step, or a table (a preview with more than one cell) handed to a paste or type step. An input used elsewhere,
    /// such as a caption that is typed, says nothing about a size the goal asks for.
    static func takesSizedData(_ p: Program, from inputs: [String]) -> Bool {
        let steps = PlanDSL.allSteps(p.resolved)
        return inputs.contains { entry in
            guard let name = inputName(entry) else { return false }
            let value = inputValue(entry)
            let table = ["\t", "\n", "\\t", "\\n"].contains { value.contains($0) }
            return steps.contains { step in
                guard step.text?.lowercased().contains("{\(name.lowercased())}") ?? false else { return false }
                return step.action == .draw || (table && (step.action == .paste || step.action == .type))
            }
        }
    }

    public static func assess(_ p: Program, goal: String, observation: String, contract: GoalContract? = nil,
                              visualUnavailable: Bool = false, done: [String] = [], inputs: [String] = []) -> Assessment {
        let gaps = gaps(p, goal: goal, observation: observation, contract: contract, visualUnavailable: visualUnavailable, done: done, inputs: inputs)
        let reasons = gaps.map(\.reason)
        let partial = p.next != nil

        var c: [String: Double] = ["steps": Double(p.steps.count)]
        if partial { c["continues"] = 2 } else if p.doneWhen == nil { c["no-check"] = 5 }
        // A control named by a label the screen does not show is a guess about a dialog or menu not yet open: such
        // programs fail at the guess, where one that stops there sees the real controls.
        let guesses = unseenTargets(p, observation: Resolver.fold(observation), goal: Resolver.fold(goal))
        if guesses > 0 { c["unseen-targets"] = 3 * Double(guesses) }
        // Typing at an element the observation shows is no text input sends keys nowhere useful (or is refused).
        for step in p.steps where step.action == .type || step.action == .set {
            guard let ref = step.target?.ref, let role = role(of: ref, in: observation) else { continue }
            // A cell takes typed text once it is selected; a colour well takes a set colour through the colour panel.
            if !textRoles.contains(role) && !(step.action == .set && ["AXIncrementor", "AXSlider", "AXPopUpButton", "AXColorWell"].contains(role))
                && !(step.action == .type && role == "AXCell") {
                c["typing-into-non-text", default: 0] += 5
            }
        }
        // Names the goal shares with on-screen labels are probably targets: a draft that never touches one likely does
        // only part of the goal (a soft penalty: the same element may be reached by a shortcut).
        let missingLabels = uncovered(p, goal: goal, observation: observation)
        if !missingLabels.isEmpty { c["uncovered-labels"] = 4 * Double(missingLabels.count) }
        let known = numbers(in: ([goal, observation] + p.params.values + inputs.map(inputValue)).joined(separator: " "), parts: true)
        for value in expectedValues(p) {
            for n in numbers(in: value, parts: false) where n.count >= 3 && !known.contains(n) { c["self-computed", default: 0] += 10 }
        }
        return Assessment(id: identifier(p), admissible: reasons.isEmpty, reasons: reasons, score: c.values.reduce(0, +), components: c,
                          gaps: gaps, partial: partial)
    }

    // MARK: Geometry

    /// Whether a drag or a draw of the program spans `size` (width, height). A goal such as "draw a 200x100 rectangle"
    /// is met by geometry, with neither number typed anywhere.
    static func spans(_ p: Program, size: [String], observation: String) -> Bool {
        guard size.count == 2, let w = Double(size[0]), let h = Double(size[1]) else { return false }
        func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= max(2, 0.03 * b) }
        return p.resolved.steps.contains { step in
            extent(step, observation: observation).map { close($0.width, w) && close($0.height, h) } ?? false
        }
    }

    /// The width and height a drag or a draw step covers, in screen points where the observation gives the frame it
    /// happens in. Only a draw on a target whose frame the observation does not give is measured in the units of its
    /// own data. Nil when the size cannot be told, or when the data leaves its box: the figure would not stay inside
    /// the target.
    static func extent(_ step: Step, observation: String) -> (width: Double, height: Double)? {
        switch step.action {
        case .drag:
            guard let a = step.target.flatMap({ point($0, observation: observation) }),
                  let b = step.to.flatMap({ point($0, observation: observation) }) else { return nil }
            return (abs(b.x - a.x), abs(b.y - a.y))
        case .draw:
            guard let drawn = bounds(ofPathData: step.text ?? "") else { return nil }
            let n = (step.options?["box"] ?? "").split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            let box = n.count == 4 && n[2] > 0 && n[3] > 0 ? ScreenRect(x: n[0], y: n[1], width: n[2], height: n[3])
                : ScreenRect(x: 0, y: 0, width: 100, height: 100)
            let slack = 0.005 * max(box.width, box.height)
            guard drawn.minX >= box.minX - slack, drawn.maxX <= box.maxX + slack,
                  drawn.minY >= box.minY - slack, drawn.maxY <= box.maxY + slack else { return nil }
            guard let frame = step.target?.ref.flatMap({ frame(of: $0, in: observation) }) else { return (drawn.width, drawn.height) }
            var sx = frame.width / box.width, sy = frame.height / box.height
            if step.options?["fit"] != "stretch" { sx = min(sx, sy); sy = sx }
            return (drawn.width * sx, drawn.height * sy)
        default:
            return nil
        }
    }

    /// Where a target lies on screen as far as the observation tells: a point, a point inside a ref's frame, or its centre.
    static func point(_ t: Target, observation: String) -> ScreenPoint? {
        if let p = t.point { return p }
        guard let ref = t.ref, let f = frame(of: ref, in: observation) else { return nil }
        let r = t.relative ?? ScreenPoint(x: 0.5, y: 0.5)
        return ScreenPoint(x: f.x + r.x * f.width, y: f.y + r.y * f.height)
    }

    /// The frame the observation states for an element ref or a window ref ("@x,y w×h" on its line).
    static func frame(of ref: String, in observation: String) -> ScreenRect? {
        let re = try! NSRegularExpression(pattern: "(?m)^\\s*(?:window )?" + NSRegularExpression.escapedPattern(for: ref) + #" .*@(-?\d+),(-?\d+) (\d+)×(\d+)"#)
        let ns = observation as NSString
        guard let m = re.firstMatch(in: observation, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let n = (1...4).compactMap { Double(ns.substring(with: m.range(at: $0))) }
        return n.count == 4 ? ScreenRect(x: n[0], y: n[1], width: n[2], height: n[3]) : nil
    }

    /// The box that SVG path data or a point list ("x,y x,y; x,y") covers, in the data's own units. Every segment
    /// counts with what it really covers: a curve or an arc bulges past the points it ends at, and a curve's control
    /// points lie outside it.
    static func bounds(ofPathData data: String) -> ScreenRect? {
        if let rect = StrokeGeometry.bounds(of: data) { return rect }
        var cover = Cover()
        guard data.range(of: "[MLHVCSQTAZmlhvcsqtaz]", options: .regularExpression) != nil else {
            for part in data.components(separatedBy: CharacterSet(charactersIn: "; \n\t")) {
                let n = part.split(separator: ",").compactMap { Double($0) }
                if n.count >= 2 { cover.add(ScreenPoint(x: n[0], y: n[1])) }
            }
            return cover.rect
        }
        var scan = PathScanner(data)
        var at = ScreenPoint(x: 0, y: 0), start = at
        // The second control point of the last cubic segment and the control point of the last quadratic one: the
        // smooth forms (S, T) mirror them.
        var cubic: ScreenPoint?, quadratic: ScreenPoint?
        var command: Character = "M"
        let arity: [Character: Int] = ["M": 2, "L": 2, "T": 2, "H": 1, "V": 1, "C": 6, "S": 4, "Q": 4, "A": 7]
        while true {
            if let letter = scan.command() {
                command = letter
                if letter == "Z" || letter == "z" { at = start; cubic = nil; quadratic = nil }
                continue
            }
            let kind = Character(command.uppercased())
            guard let need = arity[kind] else { break }
            var a: [Double] = []
            while a.count < need, let value = kind == "A" && (a.count == 3 || a.count == 4) ? scan.flag() : scan.number() { a.append(value) }
            guard a.count == need else { break }
            let base = command.isLowercase ? at : ScreenPoint(x: 0, y: 0)
            func point(_ i: Int) -> ScreenPoint { ScreenPoint(x: base.x + a[i], y: base.y + a[i + 1]) }
            let from = at
            var nextCubic: ScreenPoint?, nextQuadratic: ScreenPoint?
            switch kind {
            case "H": at.x = base.x + a[0]
            case "V": at.y = base.y + a[0]
            case "C", "S":
                let first = kind == "C" ? point(0) : cubic.map { ScreenPoint(x: 2 * from.x - $0.x, y: 2 * from.y - $0.y) } ?? from
                let second = point(need - 4)
                at = point(need - 2)
                cover.addCurve(from, first, second, at)
                nextCubic = second
            case "Q", "T":
                let control = kind == "Q" ? point(0) : quadratic.map { ScreenPoint(x: 2 * from.x - $0.x, y: 2 * from.y - $0.y) } ?? from
                at = point(need - 2)
                // The same curve as a cubic one.
                cover.addCurve(from, ScreenPoint(x: from.x + 2 / 3 * (control.x - from.x), y: from.y + 2 / 3 * (control.y - from.y)),
                               ScreenPoint(x: at.x + 2 / 3 * (control.x - at.x), y: at.y + 2 / 3 * (control.y - at.y)), at)
                nextQuadratic = control
            case "A":
                at = point(5)
                cover.addArc(from, to: at, rx: abs(a[0]), ry: abs(a[1]), degrees: a[2], large: a[3] != 0, sweep: a[4] != 0)
            default:
                at = point(0)
            }
            cover.add(at)
            cubic = nextCubic
            quadratic = nextQuadratic
            if kind == "M" {
                start = at
                // Further pairs after a move are lines.
                command = command.isLowercase ? "l" : "L"
            }
        }
        return cover.rect
    }

    /// The smallest box around the points added to it.
    private struct Cover {
        private var low: ScreenPoint?, high = ScreenPoint(x: 0, y: 0)

        var rect: ScreenRect? { low.map { ScreenRect(x: $0.x, y: $0.y, width: high.x - $0.x, height: high.y - $0.y) } }

        mutating func add(_ p: ScreenPoint) {
            guard let l = low else { low = p; high = p; return }
            low = ScreenPoint(x: min(l.x, p.x), y: min(l.y, p.y))
            high = ScreenPoint(x: max(high.x, p.x), y: max(high.y, p.y))
        }

        /// A cubic Bézier segment: its ends and the points where it turns back along either axis.
        mutating func addCurve(_ p0: ScreenPoint, _ p1: ScreenPoint, _ p2: ScreenPoint, _ p3: ScreenPoint) {
            add(p0)
            add(p3)
            func turns(_ a0: Double, _ a1: Double, _ a2: Double, _ a3: Double) -> [Double] {
                // The derivative is a·t² + b·t + c (times three).
                let a = -a0 + 3 * a1 - 3 * a2 + a3, b = 2 * (a0 - 2 * a1 + a2), c = a1 - a0
                guard abs(a) > 1e-12 else { return abs(b) > 1e-12 ? [-c / b] : [] }
                let d = b * b - 4 * a * c
                return d < 0 ? [] : [(-b + d.squareRoot()) / (2 * a), (-b - d.squareRoot()) / (2 * a)]
            }
            for t in turns(p0.x, p1.x, p2.x, p3.x) + turns(p0.y, p1.y, p2.y, p3.y) where t > 0 && t < 1 {
                let u = 1 - t
                let w = (u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t)
                add(ScreenPoint(x: w.0 * p0.x + w.1 * p1.x + w.2 * p2.x + w.3 * p3.x, y: w.0 * p0.y + w.1 * p1.y + w.2 * p2.y + w.3 * p3.y))
            }
        }

        /// An elliptical arc as SVG gives it (end points, radii, rotation, the two flags): its ends and the points
        /// of the ellipse that lie furthest along either axis, where the arc passes through them.
        mutating func addArc(_ p: ScreenPoint, to q: ScreenPoint, rx: Double, ry: Double, degrees: Double, large: Bool, sweep: Bool) {
            add(p)
            add(q)
            guard rx > 0, ry > 0, p != q else { return }
            let phi = degrees * .pi / 180, cosPhi = cos(phi), sinPhi = sin(phi)
            // The centre and the angles of the ends, from the end points (SVG implementation notes, F.6.5).
            let dx = (p.x - q.x) / 2, dy = (p.y - q.y) / 2
            let x1 = cosPhi * dx + sinPhi * dy, y1 = -sinPhi * dx + cosPhi * dy
            var rx = rx, ry = ry
            let lambda = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry)
            if lambda > 1 { rx *= lambda.squareRoot(); ry *= lambda.squareRoot() }
            let under = rx * rx * y1 * y1 + ry * ry * x1 * x1
            let factor = (large != sweep ? 1.0 : -1.0) * (max(0, rx * rx * ry * ry - under) / under).squareRoot()
            let cx1 = factor * rx * y1 / ry, cy1 = -factor * ry * x1 / rx
            let centre = ScreenPoint(x: cosPhi * cx1 - sinPhi * cy1 + (p.x + q.x) / 2, y: sinPhi * cx1 + cosPhi * cy1 + (p.y + q.y) / 2)
            let from = atan2((y1 - cy1) / ry, (x1 - cx1) / rx), to = atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx)
            var turn = (to - from).truncatingRemainder(dividingBy: 2 * .pi)
            if sweep, turn < 0 { turn += 2 * .pi }
            if !sweep, turn > 0 { turn -= 2 * .pi }
            // Where x and where y stop growing on the whole ellipse, each angle and the one opposite it.
            let extremes = [atan2(-ry * sinPhi, rx * cosPhi), atan2(ry * cosPhi, rx * sinPhi)].flatMap { [$0, $0 + .pi] }
            for angle in extremes {
                var along = ((angle - from) * (turn < 0 ? -1 : 1)).truncatingRemainder(dividingBy: 2 * .pi)
                if along < 0 { along += 2 * .pi }
                guard along < abs(turn) else { continue }
                add(ScreenPoint(x: centre.x + rx * cos(angle) * cosPhi - ry * sin(angle) * sinPhi,
                                y: centre.y + rx * cos(angle) * sinPhi + ry * sin(angle) * cosPhi))
            }
        }
    }

    /// Reads SVG path data one command letter or number at a time.
    private struct PathScanner {
        private let bytes: [UInt8]
        private var i = 0

        init(_ data: String) { bytes = Array(data.utf8) }

        private func digit(_ at: Int) -> Bool { at < bytes.count && bytes[at] >= 0x30 && bytes[at] <= 0x39 }
        private func byte(_ at: Int, _ options: String) -> Bool { at < bytes.count && options.utf8.contains(bytes[at]) }

        private mutating func skipSeparators() {
            while byte(i, " ,\t\n\r") { i += 1 }
        }

        mutating func command() -> Character? {
            skipSeparators()
            guard byte(i, "MLHVCSQTAZmlhvcsqtaz") else { return nil }
            defer { i += 1 }
            return Character(UnicodeScalar(bytes[i]))
        }

        mutating func number() -> Double? {
            skipSeparators()
            var end = i
            if byte(end, "+-") { end += 1 }
            let whole = end
            while digit(end) { end += 1 }
            var digits = end - whole
            if byte(end, ".") {
                let fraction = end + 1
                end = fraction
                while digit(end) { end += 1 }
                digits += end - fraction
            }
            guard digits > 0 else { return nil }
            if byte(end, "eE") {
                var exponent = end + 1
                if byte(exponent, "+-") { exponent += 1 }
                if digit(exponent) {
                    while digit(exponent) { exponent += 1 }
                    end = exponent
                }
            }
            defer { i = end }
            return Double(String(decoding: bytes[i..<end], as: UTF8.self))
        }

        /// One of an arc's two flags: a single 0 or 1, which may touch the number after it ("a5 5 0 015 5").
        mutating func flag() -> Double? {
            skipSeparators()
            guard byte(i, "01") else { return nil }
            defer { i += 1 }
            return bytes[i] == 0x31 ? 1 : 0
        }
    }

    /// The id of a `call` whose procedure saves a goal output ("… and save it as {path}") while later steps still change
    /// the document and nothing saves again: the file would miss those changes.
    public static func savesBeforeChange(_ p: Program, contract: GoalContract) -> Int? {
        let steps = p.resolved.steps
        let saveWords = UIWords.groups.first { $0[0] == "save" } ?? ["save"]
        func text(_ s: Step) -> String { ([s.text].compactMap { $0 } + (s.menu ?? [])).joined(separator: " ").lowercased() }
        func writesOutput(_ s: Step) -> Bool { contract.outputs.contains { covers(text(s), $0) } }
        func saves(_ s: Step) -> Bool {
            if writesOutput(s) { return true }
            if s.action == .key, let k = s.text.flatMap(KeyCombo.init(parsing:)), k.modifiers.contains(.command), k.key.lowercased() == "s" { return true }
            guard s.action == .menu, let item = s.menu?.last.map(Resolver.fold) else { return false }
            return saveWords.contains { item.hasPrefix(Resolver.fold($0)) }
        }
        let changes: Set<StepAction> = [.type, .paste, .draw, .set, .press, .click, .dclick, .rclick, .menu, .key, .drag, .select, .call]
        guard let i = steps.lastIndex(where: { $0.action == .call && writesOutput($0) }) else { return nil }
        let after = steps[(i + 1)...]
        guard after.contains(where: { changes.contains($0.action) }), !after.contains(where: saves) else { return nil }
        return steps[i].id
    }

    /// Numbers the goal gives with a unit ("10 px", "12 pt", "50 %"): the plan must enter each.
    public static func unitNumbers(_ goal: String) -> [(number: String, unit: String)] {
        let re = try! NSRegularExpression(pattern: #"(?<![\d.,])(\d+(?:[.,]\d+)?)\s?(px|pt|%|pixels?)(?![\p{L}])"#, options: [.caseInsensitive])
        // Sizes ("400 x 300 pixels") are the size rule's; quoted text is a name, not a setting.
        let text = goal.replacingOccurrences(of: #"\b\d{2,5}\s*[×x]\s*\d{2,5}\b"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #""[^"]*"|“[^”]*”"#, with: " ", options: .regularExpression)
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { (ns.substring(with: $0.range(at: 1)), ns.substring(with: $0.range(at: 2))) }
    }

    /// The menu command whose title ends in an ellipsis (it opens a window that asks for more) when the program expects
    /// that window by a title the observation does not show: on the command's own step, or in `done:` when the command
    /// is the last step. Nil when there is none, or when the observation is not a whole one (it names no windows).
    /// The step that types into a table cell of the observation and leaves its text uncommitted: the text ends in
    /// neither a line break nor a tab, and neither a Return or Tab key nor a click on another cell follows. A cell holds
    /// typed text only once it is committed. Typing goes to the cell a click, press or focus step chose, or to the one
    /// the step names; keys that move the selection keep it in the table.
    static func uncommittedCell(_ p: Program, observation: String) -> Int? {
        let cells = cellRefs(observation)
        guard !cells.isEmpty else { return nil }
        let steps = p.resolved.steps
        var inCell = false
        for (i, step) in steps.enumerated() {
            switch step.action {
            case .click, .dclick, .press, .focus, .select:
                inCell = step.target?.ref.map(cells.contains) ?? false
            case .type:
                if let t = step.target { inCell = t.ref.map(cells.contains) ?? false }
                guard inCell, let text = step.text, let last = text.last else { continue }
                if last == "\n" || last == "\t" || last == "\r" { continue }
                if i + 1 < steps.count {
                    let next = steps[i + 1]
                    if TaskEngine.isCommitKey(next) { continue }
                    if [.click, .dclick, .press, .focus].contains(next.action), let ref = next.target?.ref, cells.contains(ref) { continue }
                }
                return step.id
            case .key, .wait:
                continue
            default:
                inCell = false
            }
        }
        return nil
    }

    /// The refs of table cells an observation shows in its rows (`e9"A2"="Apple"`, `e19..e22 empty`), leaving out cells
    /// that are text fields: those take their text as they are typed into.
    static func cellRefs(_ observation: String) -> Set<String> {
        let row = rowLine, cell = cellEntry
        var out = Set<String>()
        for line in observation.split(separator: "\n") {
            let text = String(line), ns = text as NSString
            guard let head = row.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { continue }
            let rest = NSRange(location: head.range.upperBound, length: ns.length - head.range.upperBound)
            for m in cell.matches(in: text, range: rest) {
                guard let first = Int(ns.substring(with: m.range(at: 1))) else { continue }
                if m.range(at: 2).location != NSNotFound {
                    guard m.range(at: 3).location == NSNotFound, let last = Int(ns.substring(with: m.range(at: 2))), last >= first, last - first < 10_000 else { continue }
                    for n in first...last { out.insert("e\(n)") }
                } else if m.range(at: 4).location == NSNotFound || !ns.substring(with: m.range(at: 4)).contains("field") {
                    out.insert("e\(first)")
                }
            }
        }
        return out
    }

    /// The step that types or pastes text first while nothing is selected, in a program that never replaces text with
    /// `set`: what it enters lands beside the old text. Select-all (cmd+a) or a selection before it replaces.
    static func insertsOnly(_ p: Program) -> Int? {
        var selected = false
        for step in p.resolved.steps {
            switch step.action {
            case .set: return nil
            case .select: selected = true
            case .key:
                if let combo = step.text.flatMap(KeyCombo.init(parsing:)), combo.modifiers.contains(.shift) || (combo.key == "a" && combo.modifiers == [.command]) {
                    selected = true
                }
            case .type, .paste:
                return selected ? nil : step.id
            case .menu:
                // Select All from the menu selects too.
                if let leaf = step.menu?.last, leaf.range(of: #"(?i)^\s*(?:select all|alles auswählen)"#, options: .regularExpression) != nil { selected = true }
            default:
                break
            }
        }
        return nil
    }

    /// "Make a new TextEdit document", "create a blank spreadsheet", "eine neue Notiz".
    static func asksForNewDocument(_ goal: String) -> Bool {
        goal.range(of: #"(?i)\b(?:new|blank|empty|neue[nrs]?|leere[nrs]?)\s+(?:[\p{L}-]+\s+){0,2}(?:document|spreadsheet|presentation|note|image|canvas|drawing|dokument|tabellendokument|präsentation|notiz|bild|zeichnung)\b"#,
                    options: .regularExpression) != nil
    }

    static let newCommand = try! NSRegularExpression(
        pattern: #"(?i)^\s*(?:new|neu|neue[nrs]?|nouveau|nouvelle|nuevo|nueva|nuovo|nuova|blank|leer|empty)\b"#)

    /// Whether the program, or what earlier rounds did, makes a document: an app's New command, its shortcut, a New or
    /// Blank button (a template chooser), or a procedure that does.
    static func makesDocument(_ p: Program, done: [String], observation: String) -> Bool {
        func isNew(_ text: String) -> Bool { newCommand.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
        for step in p.resolved.steps {
            switch step.action {
            case .menu:
                if let leaf = step.menu?.last, isNew(leaf) { return true }
            case .key:
                if let combo = step.text.flatMap(KeyCombo.init(parsing:)), combo.key == "n", combo.modifiers.contains(.command) { return true }
            case .press, .click, .dclick:
                if let label = step.target?.label, label.split(separator: "|").contains(where: { isNew(String($0)) }) { return true }
                if let ref = step.target?.ref, let name = label(of: ref, in: observation), isNew(name) { return true }
            case .call:
                if let text = step.text, asksForNewDocument(text) || text.range(of: #"(?i)\b(?:new|neu)\b"#, options: .regularExpression) != nil { return true }
            case .launch:
                return true
            default:
                break
            }
        }
        return done.contains { line in
            line.range(of: #"(?i)\bmenu "[^"]*›\s*(?:new|neu|neue[nrs]?|nouveau|nouvelle|nuevo|nuovo)\b|\bkey "?cmd\+n\b|\b(?:press|click|dclick)\b[^"]*"(?:[^"|]*\|)*(?:new|neu|neue[nrs]?|blank|leer)\b"#, options: .regularExpression) != nil
        }
    }

    static let rowLine = try! NSRegularExpression(pattern: #"^\s*(?:e\d+ AXRow \d+(?: "(?:[^"\\]|\\.)*")?|row \d+): "#)
    static let cellEntry = try! NSRegularExpression(pattern: #"(?<![\w.])e(\d+)(?:"(?:[^"\\]|\\.)*")?(?:\.\.e(\d+)(?:"(?:[^"\\]|\\.)*")? empty( fields)?|(?:="(?:[^"\\]|\\.)*")?(\[[^\]]*\])?)"#)

    static func guessedWindow(_ p: Program, observation: String) -> String? {
        let ns = observation as NSString
        let header = try! NSRegularExpression(pattern: #"(?m)^window w\d+ "((?:[^"\\]|\\.)*)""#)
        let titles = header.matches(in: observation, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
        guard !titles.isEmpty || observation.contains("windows: none") else { return nil }
        func shown(_ pattern: String) -> Bool {
            let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            return titles.contains { title in
                re.map { $0.firstMatch(in: title, range: NSRange(location: 0, length: (title as NSString).length)) != nil } ?? false
                    || Resolver.fold(title).contains(Resolver.fold(pattern))
            }
        }
        func windows(_ c: Condition?) -> [String] {
            (c?.parts ?? []).compactMap { if case .windowAppears(let t) = $0 { return t }; return nil }
        }
        let steps = p.resolved.steps
        for (i, step) in steps.enumerated() where step.action == .menu {
            guard let leaf = step.menu?.last?.trimmingCharacters(in: .whitespaces), leaf.hasSuffix("…") || leaf.hasSuffix("...") else { continue }
            var expected = windows(step.expect)
            if i == steps.count - 1, p.next == nil { expected += windows(p.resolved.doneWhen) }
            if expected.contains(where: { !shown($0) }) { return (step.menu ?? []).joined(separator: " › ") }
        }
        return nil
    }

    /// Text formatting the goal asks for, as style traits ("bold", "centered", "24pt"). Quoted text is content, not a
    /// request, and a formatting the goal takes away ("not bold", "remove the underline") is none either. A size in
    /// points counts only next to other formatting or a word for the font: lines and figures have points too.
    public static func formats(_ goal: String) -> [String] {
        let text = goal.replacingOccurrences(of: #""[^"\n]*"|“[^”\n]*”|„[^“\n]*“|(?<![\p{L}\d])'[^'\n]*'(?![\p{L}\d])"#, with: " ", options: .regularExpression)
        let ns = text as NSString
        func asked(_ pattern: String) -> [NSTextCheckingResult] {
            let re = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).filter { m in
                let before = ns.substring(with: NSRange(location: max(0, m.range.location - 24), length: min(24, m.range.location)))
                // Only the clause the word stands in can take it away.
                let clause = before.components(separatedBy: CharacterSet(charactersIn: ",;.:")).last ?? before
                return clause.range(of: #"(?i)(?:\b(?:not|no|non|remove\w*|without|clear\w*|undo|nicht|kein\w*|entfern\w*|ohne)\b|\bun-?$)"#, options: .regularExpression) == nil
            }
        }
        var out: [String] = []
        // A word before an extension is a file's name; "the centre of" is a place, "centre the title" a request.
        let word = #"\b(?!\.\w)"#
        for (trait, pattern) in [("bold", #"\b(?:bold|fett)"# + word), ("italic", #"\b(?:italics?|italici[sz]ed?|kursiv)"# + word),
                                 ("underline", #"\b(?:underlined?|unterstrichen|unterstreich\w*)"# + word),
                                 ("strikethrough", #"\b(?:strikethrough|strike-through|struck through|durchgestrichen)"# + word),
                                 ("centered", #"\b(?:cent(?:ere|re)d|cent(?:er|re)-aligned|zentriert|zentriere)"# + word
                                    + #"|(?<!the )(?<!its )(?<!a )\bcent(?:er|re)\s+(?=(?:the|it|this|that|all|each|every|both)\b)"#)]
        where !asked(pattern).isEmpty {
            out.append(trait)
        }
        let fontTalk = !out.isEmpty || text.range(of: #"(?i)\b(?:font|schrift\w*|point size|text size)\b"#, options: .regularExpression) != nil
        for m in asked(#"(?<![\d.,])(\d{1,3}(?:[.,]\d)?)\s?(pt|points?|punkte?)\b"#) {
            let unit = ns.substring(with: m.range(at: 2)).lowercased()
            guard fontTalk, !unit.isEmpty, let size = Double(ns.substring(with: m.range(at: 1)).replacingOccurrences(of: ",", with: ".")), size >= 4 else { continue }
            let trait = (size == size.rounded() ? String(Int(size)) : String(size)) + "pt"
            if !out.contains(trait) { out.append(trait) }
        }
        return out
    }

    /// The formats of the goal that no check of the program reads from the text: a style check that has the trait, or a
    /// visual question that names it (for apps that report no text styles). A control showing "on" proves neither.
    public static func uncheckedFormats(_ p: Program, goal: String) -> [String] {
        let wanted = formats(goal)
        guard !wanted.isEmpty else { return [] }
        func flatten(_ c: Condition?) -> [Condition] {
            guard let c else { return [] }
            switch c {
            case .all(let cs), .any(let cs): return cs.flatMap { flatten($0) }
            case .not: return [] // A negated format check does not prove the positive trait.
            default: return [c]
            }
        }
        let conditions = flatten(p.doneWhen) + PlanDSL.allSteps(p).flatMap { flatten($0.expect) }
        func words(_ trait: TextStyle.Trait) -> [String] {
            switch trait {
            case .bold: return ["bold", "fett"]
            case .italic: return ["italic", "kursiv"]
            case .underline: return ["underline", "unterstrichen"]
            case .strikethrough: return ["strikethrough", "struck", "strike", "durchgestrichen"]
            case .aligned(.center): return ["center", "centre", "zentriert", "mittig"]
            case .size(let n): return [n == n.rounded() ? String(Int(n)) : String(n)]
            default: return []
            }
        }
        return wanted.filter { want in
            guard let trait = TextStyle.trait(want)?.trait else { return false }
            return !conditions.contains { condition in
                switch condition {
                case .styled(_, _, let traits): return traits.contains { TextStyle.trait($0).map { $0.trait == trait && !$0.negated } ?? false }
                case .check(let question): return words(trait).contains { question.lowercased().contains($0) }
                default: return false
                }
            }
        }
    }

    public static func containsNumber(_ text: String, _ number: String) -> Bool {
        let alternatives = Set([number, number.replacingOccurrences(of: ",", with: "."), number.replacingOccurrences(of: ".", with: ",")])
        return alternatives.contains { text.range(of: "(?<![\\d])" + NSRegularExpression.escapedPattern(for: $0) + "(?![\\d])", options: .regularExpression) != nil }
    }

    /// Whether a program needs the visual judge: a mark target or a check question anywhere.
    public static func usesVisualJudge(_ p: Program) -> Bool {
        func target(_ t: Target?) -> Bool {
            guard let t else { return false }
            return !t.hasNoVisualQuery
        }
        func condition(_ c: Condition?) -> Bool {
            switch c {
            case .check?: return true
            case .exists(let t)?, .gone(let t)?, .valueEquals(let t, _)?, .contains(let t, _)?, .focused(let t)?,
                 .colorIs(let t, _)?, .regionColor(let t, _)?:
                return target(t)
            case .regionChanged(let t)?, .styled(let t, _, _)?, .ocrContains(let t, _)?, .visualMatch(let t, _, _)?:
                return target(t)
            case .all(let cs)?, .any(let cs)?: return cs.contains { condition($0) }
            case .not(let inner)?: return condition(inner)
            default: return false
            }
        }
        let steps = PlanDSL.allSteps(p)
        return steps.contains { target($0.target) || target($0.to) || condition($0.expect) || condition($0.guardCondition) }
            || condition(p.doneWhen) || p.handlers.contains { condition($0.when) }
    }

    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"]

    /// Steps whose target is named only by a label that no alternative of appears on screen or in the goal (a file or item
    /// the goal names is the user's data, not a guess), standard macOS words such as Save or Cancel aside (the native
    /// panels that show them are known).
    static func unseenTargets(_ p: Program, observation: String, goal: String) -> Int {
        func unseen(_ t: Target?) -> Bool {
            guard let t, t.ref == nil, t.mark == nil, t.text == nil, t.point == nil, let label = t.label else { return false }
            let bases = label.components(separatedBy: "|").map { Resolver.fold(UIWords.split($0).0) }.filter { $0.count >= 2 }
            guard !bases.isEmpty else { return false }
            return !bases.contains { observation.contains($0) || goal.contains($0) || UIWords.byWord[$0] != nil }
        }
        return p.resolved.steps.filter { unseen($0.target) || unseen($0.to) }.count
    }

    /// What the program does, lowercased: the text it types, pastes or sets, the data and settings of what it draws,
    /// menus, keys, call names and the names of its targets (a ref counts with the element's or window's line in the
    /// observation). Template, parameters and checks are excluded.
    public static func executedText(_ p: Program, observation: String) -> String {
        executedText(p, observation: observation) { _ in true }
    }

    /// The same for the steps `counts` picks.
    static func executedText(_ p: Program, observation: String, where counts: (Step) -> Bool) -> String {
        let lines = observation.split(separator: "\n")
        func target(_ t: Target?) -> [String] {
            guard let t else { return [] }
            var out = [t.label, t.text, t.mark, t.identifier, t.window].compactMap { $0 }
            // An element has a line of its own or, as a table cell, an entry in its row's line; a window has its header.
            if let ref = t.ref {
                if let line = ObservationRenderer.mention(of: ref, in: observation) {
                    out.append(line)
                } else if let header = lines.first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("window " + ref + " ") }) {
                    out.append(String(header))
                }
            }
            if let scope = t.scope {
                switch scope {
                case .inside(let inner), .spatial(_, let inner): out += target(inner)
                case .cell(let row, let col): out += [row, col].compactMap { $0 }
                case .ordinal: break
                }
            }
            for fb in t.fallbacks { out += target(fb) }
            return out
        }
        let steps = PlanDSL.allSteps(p.resolved)
        var parts: [String] = []
        for s in steps where counts(s) {
            if let text = s.text { parts.append(text) }
            for (key, value) in (s.options ?? [:]).sorted(by: { $0.key < $1.key }) { parts.append("\(key)=\(value)") }
            parts += s.menu ?? []
            parts += (s.menuFallbacks ?? []).flatMap { $0 }
            parts += target(s.target) + target(s.to)
        }
        return parts.joined(separator: "\n").lowercased()
    }

    public static func covers(_ executed: String, _ path: String) -> Bool {
        let expanded = (path as NSString).expandingTildeInPath.lowercased()
        return executed.contains(path.lowercased()) || executed.contains(expanded)
    }

    /// Exact colours the goal names (#RRGGBB).
    public static func colours(_ goal: String) -> [String] {
        let re = try! NSRegularExpression(pattern: #"#[0-9A-Fa-f]{6}\b"#)
        let ns = goal as NSString
        return re.matches(in: goal, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    /// Sizes the goal gives as width × height ("800×600", "1060 x 1484"): both numbers must be entered.
    public static func dimensions(_ goal: String) -> [[String]] {
        let re = try! NSRegularExpression(pattern: #"\b(\d{2,5})\s*[×x]\s*(\d{2,5})\b"#)
        let ns = goal as NSString
        return re.matches(in: goal, range: NSRange(location: 0, length: ns.length)).map {
            [ns.substring(with: $0.range(at: 1)), ns.substring(with: $0.range(at: 2))]
        }
    }

    /// Words of the goal that label an on-screen element (not the app header) and that nothing the program executes names.
    static func uncovered(_ p: Program, goal: String, observation: String) -> [String] {
        let planText = executedText(p, observation: observation)
        var names = Set(goalQuotes(goal).map { $0.lowercased() })
        let lines = observation.split(separator: "\n")
        let labels = Set(lines.dropFirst().flatMap { quoted(String($0)) }.map { $0.lowercased() })
        let header = lines.first.map { $0.lowercased() } ?? ""
        let words = goal.components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "-_"))).filter { !$0.isEmpty }
        for n in 1...3 where words.count >= n {
            for i in 0...(words.count - n) {
                let gram = words[i..<(i + n)].joined(separator: " ").lowercased()
                if gram.count >= 3, labels.contains(gram), !header.contains(gram) { names.insert(gram) }
            }
        }
        return names.filter { !$0.isEmpty && !planText.contains($0) }.sorted()
    }

    /// What a goal quotes, in double quotes or in single ones. An apostrophe is no quote: an opening quote has no letter
    /// or digit before it, and a closing one none after it ("the document's text with 'Total'").
    public static func goalQuotes(_ goal: String) -> [String] {
        let ns = goal as NSString
        let single = singleQuote.matches(in: goal, range: NSRange(location: 0, length: ns.length)).map { (ns.substring(with: $0.range(at: 1)), $0.range.location) }
        let double = GoalContract.quotes(in: goal, single: false).filter { (1...80).contains($0.text.count) && !$0.text.contains("\n") }
        return (double.map { ($0.text, $0.location) } + single).sorted { $0.1 < $1.1 }.map(\.0)
    }

    static let singleQuote = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])['‘]([^'‘’\n]{1,80})['’](?![\p{L}\p{N}])"#)

    public static func quoted(_ text: String) -> [String] {
        let re = try! NSRegularExpression(pattern: #""([^"\n]{1,80})"|“([^”\n]{1,80})”|„([^“\n]{1,80})“"#)
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            (1...3).lazy.map { m.range(at: $0) }.first { $0.location != NSNotFound }.map { ns.substring(with: $0) }
        }
    }

    /// The name an observation line gives a ref (`e5 AXButton "Neues Dokument"`).
    static func label(of ref: String, in observation: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: ref)
        let ns = observation as NSString
        if let re = try? NSRegularExpression(pattern: "(?m)^\\s*" + escaped + #" [A-Za-z/]+ "((?:[^"\\]|\\.)*)""#),
           let m = re.firstMatch(in: observation, range: NSRange(location: 0, length: ns.length)) {
            return ns.substring(with: m.range(at: 1))
        }
        if let re = try? NSRegularExpression(pattern: "(?m)^\\s*(?:btn|chk|radio):.*?(?<![A-Za-z0-9])" + escaped + #"\*?"((?:[^"\\]|\\.)*)""#),
           let m = re.firstMatch(in: observation, range: NSRange(location: 0, length: ns.length)) {
            return ns.substring(with: m.range(at: 1))
        }
        return nil
    }

    static func role(of ref: String, in observation: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: ref)
        let ns = observation as NSString
        if let re = try? NSRegularExpression(pattern: "(?m)^\\s*" + escaped + " ([A-Za-z]+)"),
           let m = re.firstMatch(in: observation, range: NSRange(location: 0, length: ns.length)) {
            let tok = ns.substring(with: m.range(at: 1))
            if tok.hasPrefix("AX") { return tok }
            if let mapped = ObservationRenderer.axRole(tok) { return mapped }
        }
        if let re = try? NSRegularExpression(pattern: "(?m)^\\s*(btn|chk|radio):.*?(?<![A-Za-z0-9])" + escaped + #"(?![0-9])"#),
           let m = re.firstMatch(in: observation, range: NSRange(location: 0, length: ns.length)) {
            return ObservationRenderer.axRole(ns.substring(with: m.range(at: 1)))
        }
        return nil
    }

    /// Digit runs with grouping separators removed ("7.006.561" → "7006561"), and with `parts` their pieces too.
    static func numbers(in text: String, parts: Bool) -> Set<String> {
        let re = try! NSRegularExpression(pattern: #"\d[\d., ]*\d|\d"#)
        let ns = text as NSString
        var out = Set<String>()
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: m.range)
            out.insert(raw.filter(\.isNumber))
            if parts { for part in raw.split(whereSeparator: { !$0.isNumber }) { out.insert(String(part)) } }
        }
        return out
    }

    static func expectedValues(_ p: Program) -> [String] {
        func values(_ c: Condition?) -> [String] {
            switch c {
            case .valueEquals(_, let v)?, .contains(_, let v)?, .ocrContains(_, let v)?: return [v]
            case .all(let cs)?, .any(let cs)?: return cs.flatMap { values($0) }
            case .not(let inner)?: return values(inner)
            default: return []
            }
        }
        return PlanDSL.allSteps(p).flatMap { values($0.expect) } + values(p.doneWhen)
    }

    /// FNV-1a of the program text: identifies a candidate in diagnostics without revealing it.
    public static func identifier(_ p: Program) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in PlanDSL.serialize(p).utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16).leftPadded(16)
    }
}

private extension String {
    func leftPadded(_ n: Int) -> String { count >= n ? self : String(repeating: "0", count: n - count) + self }
}
