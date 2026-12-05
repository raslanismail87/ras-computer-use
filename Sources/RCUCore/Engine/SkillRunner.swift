import Foundation

extension TaskEngine {
    static let maxProcedures = 16
    static let callKeyBase = 50_000_000

    /// A skill saved before outcome contracts is replayed only if its completion check proves an outcome.
    /// Nor is one that checks none of the formatting `goal` names on the text itself: what it remembers as done
    /// may be a button that showed "on".
    static func trustedForReplay(_ s: Skill, contract: GoalContract, goal: String = "") -> Bool {
        let proves = s.program.doneWhen.map { provesOutcome($0, contract: contract) } ?? false
        return (s.version != nil || proves) && PlanScore.uncheckedFormats(s.program, goal: goal).isEmpty
    }

    /// Verified procedures a plan for `app` may call: the app's skills that succeeded, most reliable first.
    public func procedures(for app: AppRef) -> [String] {
        guard let memory else { return [] }
        return memory.procedures(for: app)
            .filter { $0.successes > 0 && $0.successes * 2 > $0.uses && ($0.language == nil || $0.language == Self.language) }
            .filter { Self.trustedForReplay($0, contract: GoalContract()) }
            .filter { s in app.version == nil || s.appVersion == nil || s.appVersion == app.version }
            .sorted { $0.successes > $1.successes }
            .prefix(Self.maxProcedures).map(\.template)
    }

    /// Runs the skill a `call` step names: its recorded steps (with their element fingerprints), then its completion check.
    func callProcedure(_ step: Step, run: Run, following: Step? = nil) async -> ExecOutcome {
        let query = step.text ?? ""
        guard let memory,
              let (skill, params) = memory.match(goal: query, app: run.app, language: Self.language)
                  ?? memory.matchTemplate(query, inputs: run.request.inputs, app: run.app, language: Self.language) else {
            return .failed(step: step, reason: "no verified procedure matches \"\(query)\"; plan its steps instead")
        }
        if run.failedProcedures.contains(skill.template) {
            return .failed(step: step, reason: "the procedure \"\(skill.template)\" already failed in this run; plan its steps instead")
        }
        // A planned call takes the goal's own values: one that names others (an earlier goal's numbers) does other work.
        if !run.request.explicit {
            let given = ([run.request.goal, run.request.successCriterion].compactMap { $0 } + run.request.inputs.values).joined(separator: "\n")
            let foreign = params.filter { !$0.value.isEmpty && !WaitHub.mentions(given, $0.value) }.map(\.value).sorted()
            if !foreign.isEmpty {
                return .failed(step: step, reason: "the procedure is called with values the goal does not give (\(foreign.map { "\"\($0)\"" }.joined(separator: ", "))); call it with the goal's own values, or plan its steps")
            }
        }
        var program = skill.program
        program.params.merge(params) { _, new in new }
        let sub = program.resolved(with: run.request.inputs)
        let unfit = PlanDSL.stepIssues(sub)
        guard unfit.isEmpty else {
            return .failed(step: step, reason: "the procedure cannot run as written: " + unfit.prefix(3).joined(separator: "; "))
        }
        let base = Self.callKeyBase + step.id * 10_000_000
        for (k, fp) in skill.fingerprints { run.fingerprints[base + run.pass * 100_000 + Self.stepKey(k)] = fp }
        run.progress?("step \(step.id): calling \"\(skill.template)\"")
        let outcome = await execute(sub, source: sub, run: run, keyBase: base, following: following)
        guard case .completed = outcome else {
            // Only a step that failed says something about the procedure; an interruption does not.
            if case .failed = outcome { memory.recordGuardFailure(skill.id, app: run.app) }
            run.failedProcedures.insert(skill.template)
            return outcome
        }
        if let done = sub.doneWhen {
            let o = await run.measureWait { await waits.wait(done, app: run.app, timeoutMs: min(3000, max(300, run.remainingMs))) }
            run.stale = true
            if !o.satisfied {
                memory.recordFailedReplay(skill.id, app: run.app)
                run.failedProcedures.insert(skill.template)
                return .failed(step: step, reason: "the procedure \"\(step.text ?? "")\" ran but \(o.detail ?? "its completion check failed")")
            }
        }
        // Only a proven outcome counts as a successful use of the procedure.
        memory.recordUse(skill.id, app: run.app, success: sub.doneWhen.map { Self.provesOutcome($0) } ?? false)
        return .completed
    }

    /// Builds and saves a learned skill from a clean, verified run. For explicit (`act`) runs, promotes ONLY when all
    /// verification gates hold: (1) GoalContract proven, (2) PlanScore.uncheckedFormats empty, (3) decidesOutcome
    /// true (no self-certified checks). Verified `act` runs always feed `EpisodeBuffer` (and optional `AppAtlas`
    /// dialog-envelope mining) even when `goal == "act"`; `SkillMemory` template storage additionally requires a
    /// non-generic goal whose `SkillMemory.learnTemplate` round-trips cleanly with no literal params.
    func learnSkillIfVerified(program: Program, run: Run, app: AppRef, contract: GoalContract, criterion: Condition?,
                              verified: Bool, clean: Bool, fixedProgram: Program?, skill: Skill?,
                              atlas: AppAtlas? = nil) -> SkillUse? {
        guard verified, clean else {
            if let memory, let s = skill, !verified { memory.recordUse(s.id, app: app, success: false) }
            return nil
        }
        if let memory, let s = skill, fixedProgram == nil {
            memory.recordUse(s.id, app: app, success: true)
            if s.version == nil { memory.markCurrent(s.id, app: app) }
            return nil
        }

        // Multi-app runs (`app "..."` switching) are not stored as single-app skills.
        guard run.touchedApps.count <= 1, !program.steps.isEmpty else { return nil }

        // For explicit caller `act` programs, enforce verification gates 1-3 strictly before ANY promotion.
        if fixedProgram != nil {
            guard let criterion else { return nil }
            // Gate 1: GoalContract proven (`verified` is true and completion proved an actual outcome).
            guard Self.provesOutcome(criterion, contract: contract) else { return nil }
            // Gate 2: No unchecked formatting requirements.
            guard PlanScore.uncheckedFormats(program, goal: run.request.goal).isEmpty else { return nil }
            // Gate 3: Outcome genuinely decided (never self-certified).
            guard Self.decidesOutcome(criterion, contract: contract, goal: run.request.goal,
                                      entered: run.enteredTexts, inputs: run.request.inputs,
                                      initialSnapshot: run.initialSnapshot) else { return nil }

            // Record the verified `act` episode for dialog-envelope micro-skill mining even when `goal == "act"`.
            let appKey = app.bundleId ?? app.name
            var episodeProg = program
            var episodeFingerprints: [Int: Fingerprint] = [:]
            if !run.performed.isEmpty {
                episodeProg.steps = run.performed.enumerated().map { i, p in
                    var step = p.step
                    step.id = i + 1
                    if p.unverified { step.expect = nil }
                    if let fp = run.fingerprints[p.key] { episodeFingerprints[i + 1] = fp }
                    return step
                }
            }
            episodes.append(EpisodeBuffer.Entry(goal: run.request.goal, appKey: appKey,
                                                program: episodeProg, fingerprints: episodeFingerprints, timestamp: Date()))
            if let atlas {
                _ = mineAndPromoteEpisodes(for: app, verified: true, atlas: atlas)
            }

            let trimmedGoal = run.request.goal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedGoal.count >= 6, trimmedGoal.lowercased() != "act" else { return nil }
        }

        guard let memory else { return nil }

        // Gate 4: SkillMemory.learnTemplate round-trips cleanly.
        let paramSource = fixedProgram != nil ? program.params.merging(run.request.inputs) { _, input in input } : program.params
        guard let (template, fixed) = SkillMemory.learnTemplate(goal: run.request.goal, params: paramSource,
                                                                order: Self.parameterOrder(run.performed.map(\.step) + program.steps),
                                                                appNames: SkillMemory.names(of: app)) else { return nil }
        var generic = program
        generic.template = template
        generic.params = fixed
        generic.next = nil
        // Replay the steps that took effect across every pass (a replan continues earlier work, so its program
        // alone would start mid-way); an expectation that proved wrong is dropped.
        var fingerprints: [Int: Fingerprint] = [:]
        if !run.performed.isEmpty {
            generic.steps = run.performed.enumerated().map { i, p in
                var step = p.step
                step.id = i + 1
                if p.unverified { step.expect = nil }
                if let fp = run.fingerprints[p.key] {
                    // An element named after a parameter value ("the folder Archive") is found by that parameter next
                    // time; its recorded names would only match the old value.
                    if step.target?.ref != nil, let param = Self.parameterNaming(fp, params: paramSource, template: template) {
                        step.target = Target(role: fp.role, label: "{\(param)}")
                    } else {
                        fingerprints[i + 1] = fp
                    }
                }
                return Self.namingFiles(step, params: paramSource, template: template)
            }
            run.fingerprints = fingerprints
        } else {
            generic.steps = generic.steps.map { Self.namingFiles($0, params: paramSource, template: template) }
        }
        generic.steps = generic.steps.map { Self.namingValues($0, params: paramSource, template: template) }
        generic.handlers = generic.handlers.map { Handler(when: $0.when, steps: $0.steps.map { Self.namingValues($0, params: paramSource, template: template) }) }
        generic.doneWhen = generic.doneWhen.map { Self.namingValues($0, params: paramSource, template: template) }
        // A parameter's value still written out in what the procedure enters would be entered again for every
        // other goal it replays for: such a run teaches nothing.
        guard Self.literalParameterValues(generic, params: program.params, template: template).isEmpty else { return nil }

        var skillRecord = Skill(id: UUID().uuidString.lowercased(), app: app.bundleId ?? app.name, appVersion: app.version,
                                language: Self.language, template: template, program: generic, fingerprints: run.fingerprints,
                                uses: 1, successes: 1, created: Date(), lastUsed: Date())
        skillRecord.version = SkillMemory.currentVersion
        memory.save(skillRecord)
        return SkillUse(template: template, replayed: false, learned: true)
    }

    // MARK: - AppAtlas Verified Promotion Helpers

    /// Promotes `export def name(params)` macros into `AppAtlas` ONLY when the enclosing run passed real verification.
    /// Returns the number of macros promoted (always `0` when `verified == false`).
    @discardableResult
    public func promoteExportedDefs(_ defs: [ExportedMacro], bundleId: String, verified: Bool, atlas: AppAtlas) -> Int {
        guard verified, !defs.isEmpty, !bundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return 0 }
        var promoted = 0
        let now = Date()
        for def in defs {
            let candidate = AtlasMacro(
                name: def.name,
                params: def.params,
                paramTypes: def.paramTypes,
                bodyLines: def.bodyLines,
                anchors: def.anchors,
                verifiedCount: 1,
                lastVerified: now
            )
            guard let clean = AppAtlas.sanitize(candidate) else { continue }
            atlas.recordMacro(clean, for: bundleId)
            promoted += 1
        }
        return promoted
    }

    /// Records a verified UI state transition (e.g. clicking a toolbar button reveals panel controls) into `AppAtlas`.
    /// Unverified transitions are strictly ignored.
    public func recordVerifiedTransition(fromStateSig: String, triggerAction: String, triggerLabel: String,
                                         revealedControls: [AtlasControl], bundleId: String,
                                         verified: Bool, atlas: AppAtlas) {
        guard verified, !bundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let edge = AtlasEdge(
            fromStateSig: fromStateSig,
            triggerAction: triggerAction,
            triggerLabel: triggerLabel,
            revealedControls: revealedControls,
            verifiedCount: 1,
            lastVerified: Date()
        )
        atlas.recordEdge(edge, for: bundleId)
    }

    /// Convenience overload that extracts privacy-sanitized `AtlasControl` metadata from live `UIElement`s.
    /// Unverified transitions are strictly ignored.
    public func recordVerifiedTransition(fromStateSig: String, triggerAction: String, triggerLabel: String,
                                         revealedElements: [UIElement], snapshot: Snapshot? = nil,
                                         bundleId: String, verified: Bool, atlas: AppAtlas) {
        guard verified, !bundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let byRef = snapshot.map { Dictionary(uniqueKeysWithValues: $0.elements.map { ($0.ref, $0) }) } ?? [:]
        let controls: [AtlasControl] = revealedElements.compactMap { el in
            var containerLabel: String?
            var parentRef = el.parentRef
            var hops = 0
            while let ref = parentRef, hops < 8, let parent = byRef[ref] {
                if let l = parent.label?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty {
                    containerLabel = l
                    break
                }
                parentRef = parent.parentRef
                hops += 1
            }
            return AppAtlas.sanitize(AtlasControl(
                role: el.role,
                identifier: el.identifier,
                label: el.label,
                container: containerLabel
            ))
        }
        recordVerifiedTransition(
            fromStateSig: fromStateSig,
            triggerAction: triggerAction,
            triggerLabel: triggerLabel,
            revealedControls: controls,
            bundleId: bundleId,
            verified: verified,
            atlas: atlas
        )
    }

    /// Mines dialog-envelope micro-skills from this engine's `EpisodeBuffer` for `app` and persists them to `atlas`.
    /// Strictly refuses when `verified == false`.
    @discardableResult
    public func mineAndPromoteEpisodes(for app: AppRef, verified: Bool, atlas: AppAtlas) -> [AtlasMacro] {
        guard verified else { return [] }
        let bundleId = app.bundleId ?? app.name
        guard !bundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let recent = episodes.recent(for: app)
        let mapped = recent.map { entry in
            AppAtlas.Episode(
                goal: entry.goal,
                appKey: entry.appKey,
                program: entry.program,
                fingerprints: entry.fingerprints,
                verified: true,
                timestamp: entry.timestamp
            )
        }
        let mined = AppAtlas.mineDialogMacros(from: mapped)
        for macro in mined {
            atlas.recordMacro(macro, for: bundleId)
        }
        return mined
    }

    /// Parameter names in order of first use in the steps.
    static func parameterOrder(_ steps: [Step]) -> [String] {
        var order: [String] = []
        let re = try! NSRegularExpression(pattern: #"\{([A-Za-z_][A-Za-z0-9_]*)\}"#)
        for step in steps {
            let text = PlanDSL.serialize(step)
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let r = Range(m.range(at: 1), in: text), !order.contains(String(text[r])) { order.append(String(text[r])) }
            }
        }
        return order
    }

    /// A value that is exactly a template parameter's (typed, set or checked as "25" where the goal said 25) means that
    /// parameter: a replay enters and checks the value of the goal it runs for, not the one the skill was learned with.
    /// "0" and "1" are also the states of a switch, and stay.
    static func namingValues(_ step: Step, params: [String: String], template: String) -> Step {
        var step = step
        if [.type, .set, .paste, .select].contains(step.action), let text = step.text {
            step.text = parameter(for: text, params: params, template: template) ?? namingCells(text, params: params, template: template)
        }
        step.expect = step.expect.map { namingValues($0, params: params, template: template) }
        return step
    }

    static func namingValues(_ c: Condition, params: [String: String], template: String) -> Condition {
        c.mapValues { parameter(for: $0, params: params, template: template) ?? $0 }
    }

    /// Text of several cells (tabs and line breaks between them) names each cell that is a parameter's value.
    static func namingCells(_ text: String, params: [String: String], template: String) -> String {
        guard text.contains(where: { $0 == "\n" || $0 == "\t" }) else { return text }
        var out = "", cell = ""
        func flush() {
            out += parameter(for: cell, params: params, template: template) ?? cell
            cell = ""
        }
        for c in text {
            if c == "\n" || c == "\t" {
                flush()
                out.append(c)
            } else {
                cell.append(c)
            }
        }
        flush()
        return out
    }

    /// The template parameters whose values a procedure still enters as written (typed, set or pasted).
    static func literalParameterValues(_ p: Program, params: [String: String], template: String) -> [String] {
        let entered = (p.steps + p.handlers.flatMap(\.steps)).filter { [.type, .set, .paste].contains($0.action) }
            .compactMap { $0.text?.replacingOccurrences(of: #"\{[^{}]*\}"#, with: " ", options: .regularExpression) }
        return params.filter { name, value in
            template.contains("{\(name)}") && !value.trimmingCharacters(in: .whitespaces).isEmpty
                && entered.contains { WaitHub.mentions($0, value) }
        }.map(\.key).sorted()
    }

    static func parameter(for value: String, params: [String: String], template: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty, v != "0", v != "1", !v.contains("{") else { return nil }
        let names = params.filter { template.contains("{\($0.key)}") && $0.value.trimmingCharacters(in: .whitespacesAndNewlines) == v }.map(\.key)
        return names.count == 1 ? "{\(names[0])}" : nil
    }

    /// The template parameter whose value names the fingerprinted element, if any.
    static func parameterNaming(_ fp: Fingerprint, params: [String: String], template: String) -> String? {
        let names = Set((fp.names + [fp.item].compactMap { $0 }).map { $0.lowercased() })
        if let key = params.first(where: { key, value in template.contains("{\(key)}") && !value.isEmpty && names.contains(value.lowercased()) })?.key {
            return key
        }
        // A file item shows the file's name: the path parameter fills it in as {param:name}.
        guard let item = fp.item?.lowercased() else { return nil }
        return params.first { key, value in template.contains("{\(key)}") && value.contains("/") && (value as NSString).lastPathComponent.lowercased() == item }
            .map { "\($0.key):name" }
    }

    /// A step that names a path parameter's file by its name alone (a Recent Documents item "notes.txt", a window titled
    /// after it) keeps it as `{param:name}`: replayed for another file, the step names that file, never the old one.
    static func namingFiles(_ step: Step, params: [String: String], template: String) -> Step {
        var s = step
        for (k, v) in params where template.contains("{\(k)}") && v.contains("/") {
            let base = (v as NSString).lastPathComponent
            guard base.count >= 3 else { continue }
            let placeholder = "{\(k):name}"
            func swap(_ t: String) -> String {
                t.contains(v) ? t : t.replacingOccurrences(of: NSRegularExpression.escapedPattern(for: base), with: placeholder)
                    .replacingOccurrences(of: base, with: placeholder)
            }
            s.menu = s.menu?.map(swap)
            if let t = s.text { s.text = swap(t) }
            s.expect = s.expect.map { c -> Condition in
                switch c {
                case .windowAppears(let w): return .windowAppears(swap(w))
                case .windowGone(let w): return .windowGone(swap(w))
                default: return c
                }
            }
        }
        return s
    }
}
