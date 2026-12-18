import Foundation

extension TaskEngine {
    /// True when `ref` is a visual mark reference (`m1`, `m2`, …).
    static func isVisualMarkRef(_ ref: String?) -> Bool {
        guard let ref, ref.hasPrefix("m"), ref.count > 1 else { return false }
        return ref.dropFirst().allSatisfy(\.isNumber)
    }

    /// The program with every bare ref in its checks anchored to what it names in the snapshot the program was planned
    /// on, so later snapshots (numbered afresh) check that element, not whatever then carries the ref. Checks kept from an
    /// earlier plan keep their own anchors.
    static func anchored(_ p: Program, in s: Snapshot?, marks: [String: VisualMark] = [:]) -> Program {
        guard s != nil || !marks.isEmpty else { return p }
        func anchor(_ t: Target) -> Target {
            var t = t
            if t.anchor == nil, let ref = t.ref, t.role == nil, t.label == nil, t.identifier == nil {
                if let mark = marks[ref] {
                    t.anchor = .visualMark(mark)
                } else if let s {
                    t.anchor = Resolver.anchor(ref, in: s)
                }
            }
            if let scope = t.scope {
                switch scope {
                case .inside(let inner): t.scope = .inside(anchor(inner))
                case .spatial(let rel, let inner): t.scope = .spatial(rel, anchor(inner))
                case .ordinal, .cell: break
                }
            }
            if !t.fallbacks.isEmpty { t.fallbacks = t.fallbacks.map(anchor) }
            return t
        }
        func steps(_ ss: [Step]) -> [Step] {
            ss.map { st in
                var st = st
                st.expect = st.expect?.mapTargets(anchor)
                st.guardCondition = st.guardCondition?.mapTargets(anchor)
                st.branchSteps = st.branchSteps.map(steps)
                return st
            }
        }
        var p = p
        p.steps = steps(p.steps)
        p.handlers = p.handlers.map { Handler(when: $0.when.mapTargets(anchor), steps: steps($0.steps)) }
        p.doneWhen = p.doneWhen?.mapTargets(anchor)
        if var origin = p.sealedOrigin {
            origin.steps = steps(origin.steps)
            origin.handlers = origin.handlers.map { Handler(when: $0.when.mapTargets(anchor), steps: steps($0.steps)) }
            origin.doneWhen = origin.doneWhen?.mapTargets(anchor)
            p.sealedOrigin = origin
        }
        return p
    }

    /// The program as a planner working from a later snapshot can read it: refs are numbered afresh in every snapshot,
    /// so each bare ref is replaced by the role and name of what it named in `s`, the snapshot the program was planned
    /// on. A check keeps the anchor `anchored` gave it.
    static func described(_ p: Program, in s: Snapshot?, now: Snapshot? = nil) -> Program {
        var p = p
        p.sealedOrigin = nil
        p.steps = p.steps.map { described($0, in: s, now: now) }
        p.handlers = p.handlers.map { Handler(when: $0.when.mapTargets { named($0, in: s, now: now) }, steps: $0.steps.map { described($0, in: s, now: now) }) }
        p.doneWhen = p.doneWhen?.mapTargets { named($0, in: s, now: now) }
        return p
    }

    static func described(_ step: Step, in s: Snapshot?, now: Snapshot? = nil) -> Step {
        var step = step
        step.target = step.target.map { named($0, in: s, now: now) }
        step.to = step.to.map { named($0, in: s, now: now) }
        step.expect = step.expect?.mapTargets { named($0, in: s, now: now) }
        step.guardCondition = step.guardCondition?.mapTargets { named($0, in: s, now: now) }
        step.branchSteps = step.branchSteps?.map { described($0, in: s, now: now) }
        return step
    }

    static func named(_ t: Target, in s: Snapshot?, now: Snapshot? = nil) -> Target {
        var out = t
        if let scope = out.scope {
            switch scope {
            case .inside(let inner): out.scope = .inside(named(inner, in: s, now: now))
            case .spatial(let rel, let inner): out.scope = .spatial(rel, named(inner, in: s, now: now))
            case .ordinal, .cell: break
            }
        }
        if !out.fallbacks.isEmpty {
            out.fallbacks = out.fallbacks.map { named($0, in: s, now: now) }
        }
        guard let ref = out.ref, out.role == nil, out.label == nil, out.identifier == nil,
              case .element(let fp)? = out.anchor ?? s.flatMap({ Resolver.anchor(ref, in: $0) }) else { return out }
        var replaced = named(fp, relative: out.relative, now: now)
        replaced.scope = out.scope
        replaced.fallbacks = out.fallbacks
        return replaced
    }

    /// A cell's name is what it showed, which editing changes: it is told by its ref in `now`, the snapshot the
    /// planner reads, where that finds it.
    static func named(_ fp: Fingerprint, relative: ScreenPoint? = nil, now: Snapshot?) -> Target {
        if fp.row != nil, let now, let ref = Resolver.locate(.element(fp), ref: nil, in: now) {
            return Target(ref: ref, relative: relative)
        }
        return Target(role: fp.role, label: fp.item ?? fp.names.first { !$0.isEmpty }, relative: relative)
    }

    /// The refs a program names by themselves (`e12`, `w1`, `m3`, the container of `e12@(0.3,0.6)`), in the order written.
    static func bareRefs(_ p: Program) -> [String] {
        var out: [String] = []
        func note(_ t: Target?) {
            guard let t else { return }
            if let ref = (t.relative == nil ? t : t.container).ref, t.role == nil, t.label == nil, t.identifier == nil,
               !out.contains(ref) {
                out.append(ref)
            }
            if let scope = t.scope {
                switch scope {
                case .inside(let inner), .spatial(_, let inner): note(inner)
                case .ordinal, .cell: break
                }
            }
            for fb in t.fallbacks { note(fb) }
        }
        func note(_ c: Condition?) { _ = c?.mapTargets { note($0); return $0 } }
        func note(_ steps: [Step]) {
            for s in steps {
                note(s.target)
                note(s.to)
                note(s.expect)
                note(s.guardCondition)
                if let branch = s.branchSteps { note(branch) }
                if let entries = s.fillEntries { for e in entries { note(e.target) } }
            }
        }
        note(p.steps)
        for h in p.handlers { note(h.when); note(h.steps) }
        note(p.doneWhen)
        return out
    }

    /// Paths of every file check in a program.
    static func filePaths(_ p: Program) -> [String] {
        func paths(_ c: Condition?) -> [String] {
            guard let c else { return [] }
            switch c {
            case .fileExists(let path), .fileContains(let path, _): return [path]
            case .all(let cs), .any(let cs): return cs.flatMap { paths($0) }
            case .not(let inner): return paths(inner)
            default: return []
            }
        }
        func stepPaths(_ steps: [Step]) -> [String] {
            steps.flatMap { s in paths(s.expect) + paths(s.guardCondition) + stepPaths(s.branchSteps ?? []) }
        }
        return paths(p.doneWhen) + stepPaths(p.steps) + p.handlers.flatMap { paths($0.when) + stepPaths($0.steps) }
    }

    /// The key of a step within its program and pass. Numbers up to 999 are their own key; handler steps take the
    /// thousands above them, so a longer program's steps (1000 and up) are keyed past the handlers.
    static func stepKey(_ id: Int) -> Int { id < 1_000 ? id : 60_000 + id }

    /// Steps whose action took effect, including those whose expectation was unmet although the app reacted.
    static func performed(_ records: [StepRecord]) -> [StepRecord] { records.filter(tookEffect) }

    static func tookEffect(_ r: StepRecord) -> Bool { r.resolvedEffectState.tookEffect }

    /// What earlier steps did, in words a plan made from a later screen can follow: a ref names an element of an old
    /// snapshot, so it is replaced by the role and name of the element it acted on.
    static func readable(_ performed: [(step: Step, key: Int, unverified: Bool)], fingerprints: [Int: Fingerprint], params: [String: String],
                         data: [String: String] = [:], now: Snapshot? = nil) -> [String] {
        let shouldSub = !(params.isEmpty && data.isEmpty)
        let baseBytes = shouldSub
            ? params.values.reduce(0) { $0 + $1.utf8.count }
                + data.values.reduce(0) { $0 + $1.utf8.count }
                + performed.reduce(0) { $0 + $1.step.rawTextBytes }
            : 0
        var budget = Program.SubstitutionBudget(remaining: Program.maxProgramExpansionBytes + baseBytes)
        return performed.map { p in
            // Skip substitution when both maps are empty so already-resolved sealed `{=...}` literals stay untouched (R15-04).
            var step = shouldSub ? p.step.substituting(params, data: data, budget: &budget) : p.step
            if step.target?.ref != nil, let fp = fingerprints[p.key] { step.target = named(fp, now: now) }
            return PlanDSL_describe(step)
        }
    }

    /// A target whose spelling does not say what it names in another snapshot: a ref (numbered afresh by every snapshot),
    /// a visual mark or a point.
    static func needsIdentity(_ t: Target) -> Bool { t.ref != nil || t.mark != nil || t.point != nil || t.relative != nil }

    /// What an element is across snapshots: its role, names, identifier, item, window and place in that window. The
    /// window is its window-server id where known (a title changes as the document is edited).
    static func identity(_ el: UIElement, in snap: Snapshot) -> String {
        let fp = Resolver.fingerprint(of: el, in: snap)
        let window = el.windowRef.flatMap { snap.window($0) }.map(identity) ?? ""
        let frame = fp.relativeFrame.map { "\(Int($0.x.rounded())),\(Int($0.y.rounded())),\(Int($0.width.rounded())),\(Int($0.height.rounded()))" } ?? ""
        let names = fp.row.flatMap { row in fp.column.map { "cell \(row),\($0)" } } ?? fp.names.joined(separator: "|")
        return ["element", fp.role, names, fp.identifier ?? "", fp.item ?? "", window, frame].joined(separator: "\u{1F}")
    }

    static func identity(_ w: WindowInfo) -> String {
        ["window", w.windowId.map(String.init) ?? Resolver.titleStem(w.title)].joined(separator: "\u{1F}")
    }

    static func windowIdentity(_ w: WindowInfo) -> String { w.windowId.map(String.init) ?? w.title }

    /// What a target names in the snapshot a program was planned on: a bare ref's element or window, or the one
    /// element a role and label find there without a close second. Nil for a mark, a point, or what is not there.
    static func subject(_ t: Target, in snap: Snapshot?) -> String? {
        guard let snap, t.mark == nil, t.point == nil, t.relative == nil, t.text == nil else { return nil }
        if let ref = t.ref, t.scope == nil {
            if let el = snap.element(ref) { return identity(el, in: snap) }
            return snap.window(ref).map(identity)
        }
        guard t.role != nil || t.label != nil || t.identifier != nil || t.scope != nil else { return nil }
        let ranked = Resolver.candidates(for: t, in: snap)
        guard let best = ranked.first, ranked.dropFirst().first.map({ best.score - $0.score >= Resolver.margin }) ?? true else { return nil }
        return identity(best.element, in: snap)
    }

    /// A step as the repeat checks compare it: a target whose identity is known is written as what it names (`target`,
    /// `destination`), so a ref of a new snapshot never passes for the element an old one numbered alike, and a step a
    /// later round wrote by role and label is the step an earlier round wrote by ref. Nil when a target that
    /// `needsIdentity` has none; a label without one is compared as written.
    static func comparable(_ step: Step, target: String?, destination: String?) -> String? {
        var s = step
        if let t = s.target {
            if let target { s.target = Target(label: target) } else if needsIdentity(t) { return nil }
        }
        if let t = s.to {
            if let destination { s.to = Target(label: destination) } else if needsIdentity(t) { return nil }
        }
        return PlanDSL_describe(s)
    }

    /// The program's steps as `comparable` writes them, their refs read in `planning`; a step that cannot be identified
    /// gets a form nothing else has.
    static func comparableSteps(_ program: Program, inputs: [String: String], planning: Snapshot?) -> [String] {
        program.resolved(with: inputs).steps.enumerated().map { i, step in
            comparable(step, target: step.target.flatMap { subject($0, in: planning) }, destination: step.to.flatMap { subject($0, in: planning) })
                ?? "\u{2}unidentified planned step \(i)"
        }
    }

    /// A replan sometimes resumes by repeating the steps that just succeeded (creating the same item twice):
    /// those leading steps would duplicate their effects. A repeat of the failed step itself is a retry and is kept.
    /// `completed` and `failed` are written by `comparable`; `planning` is the snapshot the program's refs number.
    static func repeatedTail(_ program: Program, completed: [String], failed: String, inputs: [String: String] = [:], planning: Snapshot? = nil) -> Int {
        let steps = comparableSteps(program, inputs: inputs, planning: planning)
        guard let first = steps.first, first != failed else { return 0 }
        for k in stride(from: min(completed.count, steps.count - 1), through: 1, by: -1) where Array(steps[..<k]) == Array(completed.suffix(k)) {
            return k
        }
        return 0
    }

    /// A replan sometimes starts the goal over ("new document", the same typing). The leading steps that repeat, in
    /// order, the steps this run already completed would duplicate their effects, so they are skipped.
    static func restartedPrefix(_ program: Program, completed: [String], inputs: [String: String] = [:], planning: Snapshot? = nil) -> Int {
        let steps = comparableSteps(program, inputs: inputs, planning: planning)
        var n = 0
        while n < steps.count, n < completed.count, steps[n] == completed[n] { n += 1 }
        return n == steps.count ? 0 : n
    }

    /// How often the last step was done, when that is a click or press done three times or more in the run: the goal is
    /// not getting closer, whatever else changed on screen (a highlight, a focus ring, a clock). Nil otherwise.
    static func circling(_ done: [String]) -> Int? {
        guard let last = done.last, let act = last.split(separator: " ").first, ["click", "press", "dclick", "rclick"].contains(String(act)) else { return nil }
        let n = done.filter { $0 == last }.count
        return n >= 3 ? n : nil
    }

    /// A content digest of what accessibility shows (windows and elements, their values, states, culled row counts and
    /// frames): equal digests before and after an action mean the action had no visible effect.
    static func digest(_ snap: Snapshot) -> Int {
        var h = Hasher()
        for w in snap.windows { h.combine(w.ref); h.combine(w.title); h.combine(w.isFocused); h.combine(w.frame.map { Int($0.width) }) }
        for e in snap.elements {
            h.combine(e.role); h.combine(e.title); h.combine(e.value); h.combine(e.enabled); h.combine(e.selected); h.combine(e.focused)
            h.combine(e.hiddenRows)
            if let f = e.frame { h.combine(Int(f.x.rounded())); h.combine(Int(f.y.rounded())); h.combine(Int(f.width.rounded())); h.combine(Int(f.height.rounded())) }
        }
        h.combine(snap.elements.count)
        return h.finalize()
    }

    /// True when any container in `snap` has rows culled out of the accessibility snapshot (`hiddenRows > 0`).
    static func hasCulledRows(_ snap: Snapshot) -> Bool {
        snap.elements.contains { ($0.hiddenRows ?? 0) > 0 }
    }

    /// Two snapshots show no change only when both are complete and have no culled containers: a snapshot the app did
    /// not finish answering, one cut at a limit, or one with unread rows proves nothing absent and nothing unchanged.
    static func showsNoChange(_ before: Snapshot, _ after: Snapshot) -> Bool {
        !before.truncated && !after.truncated && !before.unanswered && !after.unanswered
            && !hasCulledRows(before) && !hasCulledRows(after)
            && digest(before) == digest(after)
    }

    /// Two elements on the same row of the same list (a row and one of its cells, or two cells).
    static func sameRow(_ a: UIElement, _ b: UIElement) -> Bool {
        guard a.windowRef == b.windowRef, let fa = a.frame, let fb = b.frame else { return false }
        return abs(fa.center.y - fb.center.y) < min(fa.height, fb.height) / 2 && fa.intersection(fb) != nil
    }

    /// A text as failure and refusal messages quote it: its beginning when it is long.
    static func quoted(_ text: String) -> String {
        text.count > 80 ? text.prefix(80) + "… (\(text.count) characters)" : text
    }
}
