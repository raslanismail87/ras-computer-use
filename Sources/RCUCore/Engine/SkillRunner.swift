import Foundation

extension TaskEngine {
    static let maxProcedures = 16
    static let callKeyBase = 50_000_000

    /// A skill saved before outcome contracts is replayed only if its completion check proves an outcome.
    /// Nor is one that checks none of the formatting `goal` names on the text itself: what it remembers as done
    /// may be a button that showed "on". Unified eligibility (`ProcedureEligibility`) governs autonomous replay.
    /// True when `program` contains any `.call` step recursively (including branches and handlers).
    /// Stored skills do not pin called-procedure digests, so every replay and learning entry point rejects them (R6-04, R7-05).
    static func containsUnpinnedCall(_ program: Program) -> Bool {
        PlanDSL.allSteps(program).contains { $0.action == .call }
    }

    static func trustedForReplay(_ s: Skill, contract: GoalContract, goal: String = "",
                                 mode: ProcedureEligibility.InvocationMode = .automatic,
                                 branch: String? = ProcedureEligibility.defaultBranch) -> Bool {
        // Refuse replaying persisted skills with `sealedOrigin`, legacy unpinned parameter targets, or unpinned `.call` steps (R6-04, R16-01, R19-03).
        guard SkillMemory.isValidStored(s), !containsUnpinnedCall(s.program) else { return false }
        let tier = ProcedureEligibility.skillTier(s, branch: branch)
        guard ProcedureEligibility.allows(mode, tier: tier, demoted: s.demoted, verifiedCount: s.successes) else { return false }
        let proves = s.program.doneWhen.map { provesOutcome($0, contract: contract) } ?? false
        return (s.version != nil || proves) && PlanScore.uncheckedFormats(s.program, goal: goal).isEmpty
    }

    /// Predicts the execution branch signature and per-step decisions for a *resolved* (parameter-bound) program
    /// when `skill` records branch counts, returning `(defaultBranch, [:])` otherwise (R3-03).
    func predictBranch(for resolved: Program, skill: Skill, run: Run) async -> (branch: String, decisions: [Int: String]) {
        guard let branches = skill.verifiedBranches, !branches.isEmpty,
              resolved.steps.contains(where: { $0.action == .conditional || $0.action == .ensure }) else {
            return (ProcedureEligibility.defaultBranch, [:])
        }
        var predicted: [String] = []
        var byStep: [Int: String] = [:]
        for s in resolved.steps {
            if s.action == .conditional, let cond = s.guardCondition, cond.isDeterministic {
                let verdict = await waits.evaluateVerdict(cond, app: run.app, canvas: run.activeCanvas,
                                                          allowSessionWrittenFiles: run.explicit)
                let d: String
                switch verdict {
                case .true: d = "\(s.id):run"
                case .false: d = "\(s.id):skip"
                case .unknown: d = "\(s.id):unknown"
                }
                predicted.append(d)
                byStep[s.id] = d
            } else if s.action == .ensure, let cond = s.guardCondition, cond.isDeterministic {
                let verdict = await waits.evaluateVerdict(cond, app: run.app, canvas: run.activeCanvas,
                                                          allowSessionWrittenFiles: run.explicit)
                let d: String
                switch verdict {
                case .true: d = "\(s.id):skip"
                case .false: d = "\(s.id):run"
                case .unknown: d = "\(s.id):unknown"
                }
                predicted.append(d)
                byStep[s.id] = d
            }
        }
        return (ProcedureEligibility.branchSignature(predicted), byStep)
    }

    /// Verified procedures a plan for `app` may call: the app's verified skills, most reliable first.
    /// Single-run `.candidate` procedures are excluded from autonomous planner advertisement.
    public func procedures(for app: AppRef) -> [String] {
        guard let memory else { return [] }
        return memory.procedures(for: app)
            .filter { $0.successes > 0 && $0.successes * 2 > $0.uses && ($0.language == nil || $0.language == Self.language) }
            .filter { Self.trustedForReplay($0, contract: GoalContract(), mode: .plannerCall, branch: nil) }
            .filter { s in app.version == nil || s.appVersion == nil || s.appVersion == app.version }
            .sorted { $0.successes > $1.successes }
            .prefix(Self.maxProcedures).map(\.template)
    }

    /// Runs the skill a `call` step names: its recorded steps (with their element fingerprints), then its completion check.
    func callProcedure(_ step: Step, run: Run, following: Step? = nil) async -> ExecOutcome {
        let query = step.text ?? ""
        let invocationMode: ProcedureEligibility.InvocationMode = run.request.explicit ? .explicitCall : .plannerCall
        guard let memory,
              let (skill, params) = memory.match(goal: query, app: run.app, language: Self.language)
                  ?? memory.matchTemplate(query, inputs: run.request.inputs, app: run.app, language: Self.language) else {
            return .failed(step: step, reason: "no verified procedure matches \"\(query)\"; plan its steps instead")
        }
        if run.failedProcedures.contains(skill.template) {
            return .failed(step: step, reason: "the procedure \"\(skill.template)\" already failed in this run; plan its steps instead")
        }
        // Apply the same `sealedOrigin`, legacy parameter-target, and recursive `.call` prohibitions on direct `callProcedure` entry (R7-05, R16-01, R19-03).
        if skill.program.sealedOrigin != nil {
            return .failed(step: step, reason: "the procedure \"\(skill.template)\" contains an unauthenticated sealed origin and cannot be replayed; plan its steps instead")
        }
        if SkillMemory.hasLegacyParameterTarget(skill) {
            return .failed(step: step, reason: "the procedure \"\(skill.template)\" contains a legacy parameter-name target and must be re-learned; plan its steps instead")
        }
        if Self.containsUnpinnedCall(skill.program) {
            return .failed(step: step, reason: "the procedure \"\(skill.template)\" contains an unpinned procedure call and cannot be replayed; plan its steps instead")
        }
        // A planned call takes the goal's own values: one that names others (an earlier goal's numbers) does other work.
        if !run.request.explicit {
            let given = ([run.request.goal, run.request.successCriterion].compactMap { $0 } + run.request.inputs.values).joined(separator: "\n")
            let foreign = params.filter { !$0.value.isEmpty && !WaitHub.mentions(given, $0.value) }.map(\.value).sorted()
            if !foreign.isEmpty {
                return .failed(step: step, reason: "the procedure is called with values the goal does not give (\(foreign.map { "\"\($0)\"" }.joined(separator: ", "))); call it with the goal's own values, or plan its steps")
            }
        }
        // Bind parameters and resolve `sub` BEFORE predicting branch eligibility (R3-03), while keeping `program`
        // (unresolved) as `source` so placeholder provenance stays intact across tainted substitutions (R3-21).
        // Keep extracted procedure bindings in sealed `callInputs` rather than `program.params` so braces or
        // `{=...}` inside them are never interpreted as trusted templates (R13-01).
        let program = skill.program
        let callInputs = params.merging(run.request.inputs) { _, input in input }
        let (sub, resolvedParams, paramIssues) = program.resolvedValidated(with: callInputs)
        guard paramIssues.isEmpty else {
            return .failed(step: step, reason: "the procedure cannot run as written: " + paramIssues.prefix(3).joined(separator: "; "))
        }
        let (targetBranch, predictedDecisions) = await predictBranch(for: sub, skill: skill, run: run)
        guard ProcedureEligibility.allows(invocationMode, tier: ProcedureEligibility.skillTier(skill, branch: targetBranch),
                                          demoted: skill.demoted, verifiedCount: skill.successes) else {
            return .failed(step: step, reason: "the procedure \"\(skill.template)\" is still a candidate (\(skill.successes)/\(ProcedureEligibility.requiredVerifiedRuns) verified runs); explicit `act` may invoke it, or plan its steps instead")
        }
        let unfit = PlanDSL.stepIssues(sub)
        guard unfit.isEmpty else {
            return .failed(step: step, reason: "the procedure cannot run as written: " + unfit.prefix(3).joined(separator: "; "))
        }
        let base = Self.callKeyBase + step.id * 10_000_000
        for (k, fp) in skill.fingerprints { run.fingerprints[base + run.pass * 100_000 + Self.stepKey(k)] = fp }
        run.progress?("step \(step.id): calling \"\(skill.template)\"")
        let decisionsBefore = run.branchDecisions.count
        let unverifiedBefore = run.unverifiedContinues
        let prevBranchGuard = run.expectedBranchDecisions
        let prevActiveParams = run.activeParams
        let executedHash = skill.computedHash()
        run.activeParams = resolvedParams
        if !run.request.explicit, !predictedDecisions.isEmpty {
            run.expectedBranchDecisions = (predictedDecisions, skill.template)
        } else {
            run.expectedBranchDecisions = nil
        }
        defer {
            run.activeParams = prevActiveParams
            run.expectedBranchDecisions = prevBranchGuard
            if run.branchDecisions.count > decisionsBefore {
                run.branchDecisions.removeSubrange(decisionsBefore...)
            }
        }
        let outcome = await execute(sub, source: program, run: run, keyBase: base, following: following,
                                    inMainProgram: false, recordPerformed: false, trackBranches: true)
        guard case .completed = outcome else {
            // Only a step that failed says something about the procedure; an interruption does not.
            if case .failed = outcome { memory.recordGuardFailure(skill.id, app: run.app, expectedHash: executedHash) }
            run.failedProcedures.insert(skill.template)
            return outcome
        }
        if let done = sub.doneWhen {
            let o = await run.measureWait { await waits.wait(done, app: run.app, timeoutMs: min(3000, max(300, run.remainingMs))) }
            run.stale = true
            if !o.satisfied {
                memory.recordFailedReplay(skill.id, app: run.app, expectedHash: executedHash)
                run.failedProcedures.insert(skill.template)
                return .failed(step: step, reason: "the procedure \"\(step.text ?? "")\" ran but \(o.detail ?? "its completion check failed")")
            }
        }
        // Only a proven outcome without nested unverified continuations counts as a successful use (R10-02).
        let callDecisions = Array(run.branchDecisions.dropFirst(decisionsBefore))
        let branch = ProcedureEligibility.branchSignature(callDecisions)
        let proved = sub.doneWhen.map { Self.provesOutcome($0) } ?? false
        let hadUnverifiedChild = run.unverifiedContinues > unverifiedBefore
        if !hadUnverifiedChild || !proved {
            memory.recordUse(skill.id, app: run.app, success: proved && !hadUnverifiedChild,
                             branch: branch, expectedHash: executedHash)
        }
        return .completed
    }

    /// Builds and saves a learned skill from a clean, verified run. For explicit (`act`) runs, promotes ONLY when all
    /// verification gates hold: (1) GoalContract proven, (2) PlanScore.uncheckedFormats empty, (3) decidesOutcome
    /// true (no self-certified checks). Verified `act` runs always feed `EpisodeBuffer` (and optional `AppAtlas`
    /// dialog-envelope mining) even when `goal == "act"`; `SkillMemory` template storage additionally requires a
    /// non-generic goal whose `SkillMemory.learnTemplate` round-trips cleanly with no literal params.
    func learnSkillIfVerified(program: Program, run: Run, app: AppRef, contract: GoalContract, criterion: Condition?,
                              verified: Bool, clean: Bool, fixedProgram: Program?, skill: Skill?,
                              atlas: AppAtlas? = nil, replayBindings: [String: String] = [:],
                              replayBindingConflicted: Bool = false,
                              verifiedDoneWhen: Condition? = nil,
                              verifiedHandlers: [Handler]? = nil) -> SkillUse? {
        guard verified, clean else {
            if let memory, let s = skill, !verified {
                memory.recordUse(s.id, app: app, success: false, expectedHash: s.computedHash())
            }
            return nil
        }
        if let memory, let s = skill, fixedProgram == nil {
            let h = s.computedHash()
            memory.recordUse(s.id, app: app, success: true,
                             branch: ProcedureEligibility.branchSignature(run.branchDecisions),
                             expectedHash: h)
            if s.version == nil { memory.markCurrent(s.id, app: app, expectedHash: h) }
            return nil
        }

        // Multi-app runs (`app "..."` switching) are not stored as single-app skills.
        guard run.touchedApps.count <= 1, !program.steps.isEmpty else { return nil }
        // Refuse learning or episode-mining sequences containing `.call` anywhere (including `if`/`ensure` branches
        // and handlers) because `Skill` does not pin called procedure digests (R4-01, R5-01).
        if Self.containsUnpinnedCall(program) || Self.containsUnpinnedCall(Program(steps: run.performed.map(\.step))) {
            return nil
        }
        // Exclude runs with any unreadable (`unknown`) conditional guard from learning or episode mining (R6-03).
        if run.stepBranchOutcomes.values.contains("unknown") {
            return nil
        }

        // Recursively check for unguarded ref-based `fill` entries (including indirect scoped/fallback bare refs)
        // and nested bare-ref actions/conditions before BOTH episode mining and skill persistence (R2-24, R4-02, R5-02, R6-05).
        func hasBareRef(_ t: Target?) -> Bool {
            guard let t else { return false }
            if t.ref != nil && t.role == nil && t.label == nil && t.identifier == nil && t.anchor == nil { return true }
            if let scope = t.scope {
                switch scope {
                case .inside(let inner), .spatial(_, let inner):
                    if hasBareRef(inner) { return true }
                case .ordinal, .cell:
                    break
                }
            }
            return t.fallbacks.contains(where: hasBareRef)
        }
        func hasIndirectBareRef(_ t: Target) -> Bool {
            if let scope = t.scope {
                switch scope {
                case .inside(let inner), .spatial(_, let inner):
                    if hasBareRef(inner) { return true }
                case .ordinal, .cell:
                    break
                }
            }
            return t.fallbacks.contains(where: hasBareRef)
        }
        func hasUnguardedRef(_ steps: [Step], nested: Bool, fingerprints: [Int: Fingerprint]) -> Bool {
            for s in steps {
                if nested {
                    if hasBareRef(s.target) || hasBareRef(s.to) { return true }
                    var condHasBare = false
                    _ = s.guardCondition?.mapTargets { if hasBareRef($0) { condHasBare = true }; return $0 }
                    _ = s.expect?.mapTargets { if hasBareRef($0) { condHasBare = true }; return $0 }
                    if condHasBare { return true }
                }
                if s.action == .fill, let entries = s.fillEntries {
                    // Fallback and scoped bare refs inside `fill` entries are never covered by `Skill.fingerprints` (R5-02).
                    if entries.contains(where: { hasIndirectBareRef($0.target) }) {
                        return true
                    }
                    let refEntries = entries.filter { $0.target.ref != nil || hasBareRef($0.target) }
                    if !refEntries.isEmpty {
                        if nested || refEntries.count > 1 || fingerprints[s.id] == nil {
                            return true
                        }
                    }
                }
                if let branch = s.branchSteps, hasUnguardedRef(branch, nested: true, fingerprints: fingerprints) {
                    return true
                }
            }
            return false
        }

        // Never record episodes, mine AppAtlas macros, or persist skills from externally expanded (`sealedOrigin`)
        // or replay-binding-conflicted programs (R14-01, R15-03, R19-02, R20-01).
        guard !replayBindingConflicted, program.sealedOrigin == nil else { return nil }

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
            episodeProg.exportedMacros = []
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
            // Do not record episodes containing unguarded/indirect bare refs into dialog mining (R6-05).
            if hasUnguardedRef(episodeProg.steps, nested: false, fingerprints: episodeFingerprints)
                || episodeProg.handlers.contains(where: { hasUnguardedRef($0.steps, nested: true, fingerprints: episodeFingerprints) }) {
                return nil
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
        // Gate 4: SkillMemory.learnTemplate round-trips cleanly. Carry execution-time `replayBindings` into
        // template generalization so recovered skills never persist stale default values (R14-01). On explicit `act`
        // runs, feed only caller inputs whose `{name}` placeholder appears in the goal, and never persist transient
        // caller inputs into `fixed` defaults (R18-02).
        let baseParams = program.params.merging(replayBindings) { _, binding in binding }
        let trimmedGoalForTemplate = run.request.goal.trimmingCharacters(in: .whitespacesAndNewlines)
        let templateInputs = fixedProgram != nil
            ? run.request.inputs.filter { trimmedGoalForTemplate.contains("{\($0.key)}") }
            : [:]
        let paramSource = baseParams.merging(templateInputs) { _, input in input }
        let appNames = SkillMemory.names(of: app)
        guard let (template, rawFixed, templateBindings) = SkillMemory.learnTemplateWithBindings(
            goal: run.request.goal, params: paramSource,
            order: Self.parameterOrder(run.performed.map(\.step) + program.steps),
            appNames: appNames
        ) else { return nil }
        var fixed = rawFixed
        for k in templateInputs.keys where fixed[k] != nil {
            if let trusted = baseParams[k] { fixed[k] = trusted } else { fixed.removeValue(forKey: k) }
        }
        // Refuse to promote a brace-bearing sealed replay binding into trusted `generic.params` defaults (R14-01).
        if replayBindings.keys.contains(where: { k in fixed[k].map({ $0.contains("{") || $0.contains("}") }) == true }) {
            return nil
        }
        var generic = program
        generic.template = template
        generic.params = fixed
        generic.next = nil
        generic.exportedMacros = []
        // Replay the steps that took effect across every pass (a replan continues earlier work, so its program
        // alone would start mid-way); an expectation that proved wrong is dropped.
        var fingerprints: [Int: Fingerprint] = [:]
        var persistedBranchDecisions: [String] = []
        var rewrittenTargets: [Int: Target] = [:]
        if !run.performed.isEmpty {
            generic.steps = run.performed.enumerated().map { i, p in
                var step = p.step
                step.id = i + 1
                if p.unverified { step.expect = nil }
                if let outcome = run.stepBranchOutcomes[p.key] {
                    persistedBranchDecisions.append("\(i + 1):\(outcome)")
                } else if step.action == .conditional {
                    persistedBranchDecisions.append("\(i + 1):run")
                }
                if let fp = run.fingerprints[p.key] {
                    // An element named after a parameter value ("the folder Archive") is found by that parameter next
                    // time; its recorded names would only match the old value.
                    if step.target?.ref != nil, let param = Self.parameterNaming(fp, params: paramSource, template: template) {
                        // Require exact literal label matching so regex metacharacters in filenames/names (e.g.
                        // `Report (1).pdf`) cannot match look-alikes like `Report 1.pdf` on replay (R18-04), and mark
                        // `fp.item`-derived rewrites so only the live list item's value can match (R19-05).
                        let isItem = fp.item != nil && (param.hasSuffix(":name")
                            || fp.item?.caseInsensitiveCompare(paramSource[param] ?? "") == .orderedSame)
                        let rewritten = Target(role: fp.role, label: "{\(param)}", literalLabel: true, literalItem: isItem)
                        step.target = rewritten
                        // Resolve using normal sealed `:name` substitution so `file:name` matches `lastPathComponent` (R17-05).
                        rewrittenTargets[i] = rewritten.substituting([:], data: paramSource)
                    } else {
                        fingerprints[i + 1] = fp
                    }
                }
                return Self.namingFiles(step, params: paramSource, template: template)
            }
            run.fingerprints = fingerprints
        } else {
            generic.steps = generic.steps.map { Self.namingFiles($0, params: paramSource, template: template) }
            persistedBranchDecisions = run.branchDecisions
        }
        // Refuse learning sequences containing `.call` recursively (R4-01, R5-01).
        if Self.containsUnpinnedCall(generic) {
            return nil
        }
        generic.steps = generic.steps.map { Self.namingValues($0, params: paramSource, template: template) }
        generic.handlers = generic.handlers.map { Handler(when: $0.when, steps: $0.steps.map { Self.namingValues($0, params: paramSource, template: template) }) }
        generic.doneWhen = generic.doneWhen.map { Self.namingValues($0, params: paramSource, template: template) }
        // A parameter's value still written out in what the procedure enters (including compound `fill` and branch
        // steps) would be entered again for every other goal it replays for: such a run teaches nothing.
        guard Self.literalParameterValues(generic, params: paramSource, template: template).isEmpty else { return nil }

        if hasUnguardedRef(generic.steps, nested: false, fingerprints: run.fingerprints)
            || generic.handlers.contains(where: { hasUnguardedRef($0.steps, nested: true, fingerprints: run.fingerprints) }) {
            return nil
        }
        // Verify the reconstructed candidate reproduces every verified replay binding, performed step's execution-time
        // operands/guards/verified expectations, `doneWhen`, and `handlers` using ONLY bindings validated from its
        // stored template and fixed defaults — never transient `run.request.inputs` overrides (R14-01, R15-01,
        // R16-04, R16-05, R17-01, R17-04).
        if !replayBindings.isEmpty || !run.performed.isEmpty || !run.executedHandlers.isEmpty || verifiedDoneWhen != nil || verifiedHandlers != nil {
            let (candProgram, candVals, candIssues) = generic.resolvedValidated(with: templateBindings)
            guard candIssues.isEmpty, replayBindings.allSatisfy({ candVals[$0.key] == $0.value }) else {
                return nil
            }
            if let verifiedDoneWhen, candProgram.doneWhen != verifiedDoneWhen {
                return nil
            }
            if verifiedDoneWhen == nil, candProgram.doneWhen != nil {
                return nil
            }
            if let verifiedHandlers {
                guard candProgram.handlers.count == verifiedHandlers.count,
                      zip(candProgram.handlers, verifiedHandlers).allSatisfy(Self.sameHandler) else {
                    return nil
                }
            }
            var maxFiredBySnapshot: [Int: Int] = [:]
            for exec in run.executedHandlers {
                maxFiredBySnapshot[exec.snapshot] = max(maxFiredBySnapshot[exec.snapshot] ?? -1, exec.index)
            }
            for (snapIdx, maxIdx) in maxFiredBySnapshot {
                guard snapIdx >= 0, snapIdx < run.executedHandlerSnapshots.count else { return nil }
                let snap = run.executedHandlerSnapshots[snapIdx]
                guard maxIdx >= 0, maxIdx < snap.count, maxIdx < candProgram.handlers.count else { return nil }
                for i in 0...maxIdx {
                    guard Self.sameHandler(candProgram.handlers[i], snap[i]) else { return nil }
                }
            }
            if !run.performed.isEmpty {
                guard candProgram.steps.count == run.performed.count else { return nil }
                for (i, performed) in run.performed.enumerated() {
                    guard Self.sameActionOperands(candProgram.steps[i], performed.resolved,
                                                  unverified: performed.unverified,
                                                  expectedTarget: rewrittenTargets[i]) else {
                        return nil
                    }
                }
            }
        }

        let branch = ProcedureEligibility.branchSignature(persistedBranchDecisions)
        var skillRecord = Skill(id: UUID().uuidString.lowercased(), app: app.bundleId ?? app.name, appVersion: app.version,
                                language: Self.language, template: template, program: generic, fingerprints: run.fingerprints,
                                uses: 1, successes: 1, created: Date(), lastUsed: Date())
        skillRecord.version = SkillMemory.currentVersion
        skillRecord.canonicalHash = skillRecord.computedHash()
        skillRecord.verifiedBranches = [branch: 1]
        guard SkillMemory.isValidStored(skillRecord) else { return nil }
        memory.save(skillRecord)
        return SkillUse(template: template, replayed: false, learned: true)
    }

    private static func sameHandler(_ candidate: Handler, _ executed: Handler) -> Bool {
        candidate.when == executed.when
            && candidate.steps.count == executed.steps.count
            && zip(candidate.steps, executed.steps).allSatisfy { sameActionOperands($0, $1, unverified: false) }
    }

    private static func sameActionOperands(_ candidate: Step, _ executed: Step,
                                           unverified: Bool, expectedTarget: Target? = nil) -> Bool {
        let wantTarget = expectedTarget ?? executed.target
        guard candidate.action == executed.action,
              candidate.text == executed.text,
              candidate.menu == executed.menu,
              candidate.menuFallbacks == executed.menuFallbacks,
              candidate.amount == executed.amount,
              candidate.amountX == executed.amountX,
              candidate.modifiers == executed.modifiers,
              candidate.options == executed.options,
              candidate.target == wantTarget,
              candidate.to == executed.to,
              candidate.guardCondition == executed.guardCondition,
              candidate.fillEntries == executed.fillEntries else {
            return false
        }
        if !unverified {
            guard candidate.expect == executed.expect else { return false }
        }
        let cb = candidate.branchSteps ?? []
        let eb = executed.branchSteps ?? []
        return cb.count == eb.count && zip(cb, eb).allSatisfy {
            sameActionOperands($0, $1, unverified: unverified)
        }
    }

    // MARK: - AppAtlas Verified Promotion Helpers

    /// Promotes invoked `export def name(params)` macros into `AppAtlas` ONLY when the enclosing run passed real
    /// verification and an invocation-specific effect was observed. Uninvoked definitions are ignored.
    /// Returns the number of macros promoted (always `0` when `verified == false`).
    @discardableResult
    public func promoteExportedDefs(_ defs: [ExportedMacro], bundleId: String, verified: Bool, atlas: AppAtlas,
                                    appVersion: String? = nil, toolkit: String? = nil,
                                    branch: String = ProcedureEligibility.defaultBranch,
                                    invocationEffectObserved: Bool = true) -> Int {
        guard verified, invocationEffectObserved, !defs.isEmpty,
              !bundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return 0 }
        let existingByName: [String: AtlasMacro] = Dictionary(
            atlas.macros(for: bundleId).map { ($0.name.lowercased(), $0) },
            uniquingKeysWith: { a, _ in a }
        )
        // Do NOT pre-populate `batchPromoted` with stale atlas entries: same-pass dependencies must pass sanitization
        // and match their exact transitive closure signature + pass, while external atlas dependencies must match their
        // verified transitive closure signature (preventing cross-pass or leaf substitution — R4-05, R5-06).
        struct PassName: Hashable {
            let pass: Int?
            let name: String
        }
        var batchPromoted: [String: [(hash: String, closureSig: String, pass: Int?)]] = [:]
        var promotedDigestsThisRun: Set<String> = []
        var promoted = 0
        let now = Date()
        // Topologically sort invoked definitions scoped by `(pass, lowercasedName)` so dependency hashes are
        // independent of declaration order and same-name definitions across passes never alias (P1-21, R5-06).
        let invoked = defs.filter(\.invoked)
        var batchNamesByPass: [Int?: Set<String>] = [:]
        for def in defs {
            batchNamesByPass[def.pass, default: []].insert(def.name.lowercased())
        }
        var remaining = invoked
        var ordered: [ExportedMacro] = []
        var placed: Set<PassName> = []
        while !remaining.isEmpty {
            var progressed = false
            var next: [ExportedMacro] = []
            for def in remaining {
                let depsReady = def.dependencies.allSatisfy { dep in
                    let k = PassName(pass: def.pass, name: dep.lowercased())
                    return placed.contains(k) || !remaining.contains(where: { PassName(pass: $0.pass, name: $0.name.lowercased()) == k })
                }
                if depsReady {
                    ordered.append(def)
                    placed.insert(PassName(pass: def.pass, name: def.name.lowercased()))
                    progressed = true
                } else {
                    next.append(def)
                }
            }
            if !progressed {
                ordered.append(contentsOf: next)
                break
            }
            remaining = next
        }
        for def in ordered {
            var depHashes: [String: String] = [:]
            var hasUnpinnedDependency = false
            let samePassBatchNames = batchNamesByPass[def.pass] ?? []
            for dep in def.dependencies {
                let k = dep.lowercased()
                guard let expectedSig = def.dependencySignatures[k] else {
                    hasUnpinnedDependency = true
                    break
                }
                if samePassBatchNames.contains(k) {
                    if let match = batchPromoted[k]?.first(where: { $0.pass == def.pass && $0.closureSig == expectedSig }) {
                        depHashes[dep] = match.hash
                    } else {
                        hasUnpinnedDependency = true
                        break
                    }
                } else if let existing = existingByName[k],
                          AppAtlas.macroClosureSignature(for: k, in: existingByName, bundleId: bundleId) == expectedSig {
                    depHashes[dep] = existing.computedHash(for: bundleId)
                } else {
                    hasUnpinnedDependency = true
                    break
                }
            }
            // Refuse promoting a macro whose dependency (e.g. a non-exported helper or rejected macro) has no pinned hash (R3-05).
            if hasUnpinnedDependency { continue }
            var candidate = AtlasMacro(
                name: def.name,
                params: def.params,
                paramTypes: def.paramTypes,
                bodyLines: def.bodyLines,
                anchors: def.anchors,
                verifiedCount: 1,
                lastVerified: now,
                bundleId: bundleId,
                appVersion: appVersion,
                toolkit: toolkit,
                dependencyHashes: depHashes.isEmpty ? nil : depHashes,
                branchCounts: [branch: 1]
            )
            guard var clean = AppAtlas.sanitize(candidate), clean.verifiedCount > 0 else { continue }
            clean.bundleId = bundleId
            let digest = clean.computedHash(for: bundleId)
            clean.canonicalHash = digest
            candidate = clean
            let closureSig = AppAtlas.macroClosureDigest(
                bodySignature: AppAtlas.macroBodySignature(params: candidate.params, bodyLines: candidate.bodyLines),
                dependencySignatures: def.dependencySignatures
            )
            batchPromoted[candidate.name.lowercased(), default: []].append((digest, closureSig, def.pass))
            // Deduplicate identical verified macro digests across planning passes without letting zero-credit
            // candidates consume a slot (R5-05, R6-06).
            if promotedDigestsThisRun.insert(digest).inserted {
                atlas.recordMacro(candidate, for: bundleId)
                promoted += 1
            }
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
        let fresh = episodes.takeUnmined(for: app).filter { $0.program.sealedOrigin == nil }
        guard !fresh.isEmpty else { return [] }
        let mapped = fresh.map { entry in
            AppAtlas.Episode(
                goal: entry.goal,
                appKey: entry.appKey,
                program: entry.program,
                fingerprints: entry.fingerprints,
                verified: true,
                timestamp: entry.timestamp,
                runId: entry.runId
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
    static func branchSignature(from records: [StepRecord]) -> String {
        let decisions: [String] = records.compactMap { rec in
            if rec.outcome.hasPrefix("skipped:") {
                return "\(rec.id):skip"
            }
            if rec.description.hasPrefix("if ") || rec.description.hasPrefix("ensure ") {
                return "\(rec.id):run"
            }
            return nil
        }
        return ProcedureEligibility.branchSignature(decisions)
    }

    static func namingValues(_ step: Step, params: [String: String], template: String) -> Step {
        var step = step
        if [.type, .set, .paste, .select].contains(step.action), let text = step.text {
            step.text = parameter(for: text, params: params, template: template) ?? namingCells(text, params: params, template: template)
        }
        if step.action == .fill, var entries = step.fillEntries {
            for i in entries.indices {
                let v = entries[i].value
                entries[i].value = parameter(for: v, params: params, template: template) ?? namingCells(v, params: params, template: template)
            }
            step.fillEntries = entries
        }
        if let branch = step.branchSteps {
            step.branchSteps = branch.map { namingValues($0, params: params, template: template) }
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

    /// The template parameters whose values a procedure still enters as written (typed, set, pasted, filled, or nested).
    static func literalParameterValues(_ p: Program, params: [String: String], template: String) -> [String] {
        func stripPlaceholders(_ s: String) -> String {
            s.replacingOccurrences(of: #"\{[^{}]*\}"#, with: " ", options: .regularExpression)
        }
        var entered: [String] = []
        for step in PlanDSL.allSteps(p) {
            if [.type, .set, .paste].contains(step.action), let text = step.text {
                entered.append(stripPlaceholders(text))
            }
            if step.action == .fill, let entries = step.fillEntries {
                for entry in entries {
                    entered.append(stripPlaceholders(entry.value))
                }
            }
        }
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
