import Foundation

extension TaskEngine {
    private static let toggleRoles: Set<String> = ["AXCheckBox", "AXSwitch", "AXRadioButton"]
    private static let strictNumericPattern = try! NSRegularExpression(pattern: #"^([+-]?(?:\d+(?:\.\d+)?|\.\d+))\s*(?:%|px|pt|deg)?$"#)

    private struct ScannedItem: Encodable {
        let id: String
        let ref: String
        let role: String
        let label: String
        let value: String?
        let row: Int?
    }

    private struct ScanPayload: Encodable {
        let complete: Bool
        let reason: String?
        let total: Int
        let items: [ScannedItem]
    }

    /// Executes `ensure <cond> [within <ms>] : <step> [; <step> ...]` using a 3-valued verdict:
    /// `.true` skips with zero mutations, `.unknown` stops without mutating, `.false` runs the branch and verifies.
    func executeEnsure(_ step: Step, run: Run, keyBase: Int, following: Step?, sourceStep: Step? = nil,
                       inMainProgram: Bool = true, trackBranches: Bool = true) async -> ExecOutcome {
        let t0 = DispatchTime.now()
        guard let guardCond = step.guardCondition, let branch = step.branchSteps, !branch.isEmpty else {
            return .failed(step: step, reason: "ensure step is missing its condition or branch steps")
        }
        guard guardCond.isDeterministic else {
            return .failed(step: step, reason: "ensure condition must be deterministic")
        }
        if IRAdmitter.containsRegionChanged(guardCond) {
            return .failed(step: step, reason: "ensure condition cannot use region_changed without a pre-action baseline")
        }
        if branch.contains(where: { $0.action == .conditional || $0.action == .ensure }) {
            return .failed(step: step, reason: "nested conditional is not allowed inside ensure")
        }

        let anchoredGuard: Condition
        switch validateAndAnchorPostSwitch(guardCond, run: run) {
        case .success(let c): anchoredGuard = c
        case .failure(let refErr): return .failed(step: step, reason: refErr)
        }

        let initial = await waits.evaluateVerdict(anchoredGuard, app: run.app, canvas: run.activeCanvas,
                                                  allowSessionWrittenFiles: run.explicit)
        switch initial {
        case .true:
            let decision = "\(step.id):skip"
            if trackBranches, let guardInfo = run.expectedBranchDecisions,
               let expected = guardInfo.decisions[step.id], expected != decision {
                return .failed(step: step, reason: "the procedure \"\(guardInfo.label)\" diverged from its verified branch (\(expected) vs \(decision))")
            }
            if trackBranches {
                run.branchDecisions.append(decision)
                run.stepBranchOutcomes[keyBase + Self.stepKey(step.id)] = "skip"
            }
            run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                          outcome: "skipped: already holds \(guardCond)",
                                          mode: nil, resolvedVia: nil, ms: ms(t0), effectState: .notIssued))
            run.progress?("step \(step.id): skipped, already holds \(guardCond)")
            return .completed
        case .unknown(let why):
            run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                          outcome: "unreadable: \(why)",
                                          mode: nil, resolvedVia: nil, ms: ms(t0), effectState: .notIssued))
            run.progress?("step \(step.id): cannot ensure \(guardCond), \(why)")
            return .failed(step: step, reason: "cannot ensure \(guardCond): \(why)")
        case .false:
            let decision = "\(step.id):run"
            if trackBranches, let guardInfo = run.expectedBranchDecisions,
               let expected = guardInfo.decisions[step.id], expected != decision {
                return .failed(step: step, reason: "the procedure \"\(guardInfo.label)\" diverged from its verified branch (\(expected) vs \(decision))")
            }
            if trackBranches {
                run.branchDecisions.append(decision)
                run.stepBranchOutcomes[keyBase + Self.stepKey(step.id)] = "run"
            }
            break
        }

        let srcBranch: Program? = sourceStep?.branchSteps.map { Program(steps: $0) }
        let recordsBefore = run.records.count
        // Do NOT flatten `ensure` branch children into `run.performed` (`recordPerformed: false`) or attribute child
        // step IDs to top-level macro promotion (`inMainProgram: false`) — R3-01, R3-02.
        let sub = await execute(Program(steps: branch), source: srcBranch, run: run,
                                keyBase: keyBase - run.pass * 100_000 + (step.id + 1) * 2000,
                                following: following, inMainProgram: false, recordPerformed: false,
                                trackBranches: false)
        guard case .completed = sub else { return sub }
        let branchMutated = run.records[recordsBefore...].contains(where: { $0.resolvedEffectState.isObservableExecutionProof })

        let budgetMs = min(step.timeoutMs ?? 3000, max(200, run.remainingMs))
        let waited = await run.measureWait {
            await waits.wait(anchoredGuard, app: run.app, timeoutMs: budgetMs,
                             allowSessionWrittenFiles: run.explicit)
        }
        run.stale = true
        if waited.unobserved {
            let detail = waited.detail ?? "unreadable after branch"
            run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                          outcome: "unverified: \(detail)", mode: nil, resolvedVia: nil,
                                          ms: ms(t0), effectState: .uncertain))
            return .failed(step: step, reason: "ensure \(guardCond) could not be verified: \(detail)")
        }
        if waited.satisfied {
            run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                          outcome: "ok", mode: nil, resolvedVia: nil, ms: ms(t0),
                                          effectState: branchMutated ? .verified("\(guardCond)") : .notIssued))
            return .completed
        }

        let after = await waits.evaluateVerdict(anchoredGuard, app: run.app, canvas: run.activeCanvas,
                                                allowSessionWrittenFiles: run.explicit)
        if case .unknown(let why) = after {
            run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                          outcome: "unverified: \(why)", mode: nil, resolvedVia: nil,
                                          ms: ms(t0), effectState: .uncertain))
            return .failed(step: step, reason: "ensure \(guardCond) could not be verified: \(why)")
        }
        run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                      outcome: "failed: \(guardCond) still does not hold",
                                      mode: nil, resolvedVia: nil, ms: ms(t0),
                                      effectState: .disproven("\(guardCond)")))
        return .failed(step: step, reason: "ensure \(guardCond) still does not hold after executing branch")
    }

    /// Executes `fill T1 = "v1", T2 = "v2"` sequentially, resolving every target uniquely via `resolver`, choosing
    /// `.press` (when needed) for toggles and `.set` for value controls, then requiring exact committed readback.
    func executeFill(_ step: Step, run: Run, keyBase: Int, following: Step?, sourceStep: Step? = nil) async -> ExecOutcome {
        let t0 = DispatchTime.now()
        guard let rawEntries = step.fillEntries, !rawEntries.isEmpty else {
            return .failed(step: step, reason: "fill requires at least one field assignment")
        }

        let resolvedStep: Step
        do {
            let initialSnap = try await currentSnapshot(run)
            resolvedStep = try Self.applyingTainted(step, tainted: run.taintedVars, inPanel: Self.panelInFront(initialSnap),
                                                    sourceStep: sourceStep, inputs: run.activeParams)
        } catch {
            run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                          outcome: "refused: \(error)", mode: nil, resolvedVia: nil,
                                          ms: ms(t0), effectState: .notIssued))
            return .failed(step: step, reason: "\(error)")
        }
        let entries = resolvedStep.fillEntries ?? rawEntries
        var sawSecure = false

        func resolveUniqueWithHandle(_ target: Target, in snap: Snapshot) async -> Result<(element: UIElement, handle: ElementHandle?), Error> {
            do {
                let (r, _) = try await resolver.resolve(target, in: snap, planning: run.planningSnapshot,
                                                        app: run.app, allowAmbiguityJudge: false)
                guard let el = r.element else {
                    return .failure(DesktopError.failed("target \(target.description) did not resolve to an accessibility element"))
                }
                return .success((el, r.handle))
            } catch {
                return .failure(error)
            }
        }
        func resolveUnique(_ target: Target, in snap: Snapshot) async -> Result<UIElement, Error> {
            await resolveUniqueWithHandle(target, in: snap).map(\.element)
        }

        var didMutate = false
        for (idx, entry) in entries.enumerated() {
            if let reason = Self.cancellationReason() { return .cancelled(step: step, reason: reason) }
            if run.remainingMs <= 0 { return .outOfTime(step: step) }
            if run.records.count >= run.request.maxSteps { return .outOfSteps(step: step) }

            let snap: Snapshot
            do {
                snap = try await currentSnapshot(run)
            } catch {
                return .failed(step: step, reason: "fill observation failed: \(error)")
            }

            let element: UIElement
            let resolvedHandle: ElementHandle?
            switch await resolveUniqueWithHandle(entry.target, in: snap) {
            case .success(let pair):
                element = pair.element
                resolvedHandle = pair.handle
            case .failure(let err):
                // Still let `perform` classify/refuse secure or missing elements consistently when target is not a toggle,
                // except fail immediately on ambiguity or unresolvable target.
                return .failed(step: step, reason: "fill could not resolve \(entry.target.description): \(err)")
            }
            let role = element.role
            let subKey = keyBase + Self.stepKey(step.id) + (idx + 1) * 10_000
            let hasFollowing = (idx + 1 < entries.count)
                ? true
                : (following.map { Self.overtakesInput.contains($0.action) } ?? false)

            if Self.toggleRoles.contains(role) {
                guard let desired = Self.parseBool(entry.value) else {
                    return .failed(step: step, reason: "fill \(entry.target.description) is a \(role) and expects a boolean value (true/false/on/off/1/0/checked/unchecked), got \"\(entry.value)\"")
                }
                guard let currentState = Self.isToggleOn(element) else {
                    return .failed(step: step, reason: "fill \(entry.target.description) toggle state is unreadable (value=\"\(element.value ?? "nil")\")")
                }
                if currentState == desired {
                    continue
                }
                didMutate = true
                let pressedRef = element.ref
                let pressedParentRef = element.parentRef
                let prePressOtherRefs = Set(snap.elements.map(\.ref)).subtracting([pressedRef])
                let preSnapComplete = !snap.truncated && !snap.unanswered
                let prePressIdCounts: [String: Int] = Dictionary(
                    snap.elements.compactMap { el in
                        guard let id = el.identifier, !id.isEmpty else { return nil }
                        return (id, 1)
                    },
                    uniquingKeysWith: +
                )
                let pressedWindowRef = element.windowRef
                let pressedWindowId = element.windowRef.flatMap { ref in snap.windows.first { $0.ref == ref }?.windowId }
                let prePressedFp = Resolver.fingerprint(of: element, in: snap)
                let toggleMark = waits.events(run.app)
                let pressStep = Step(id: step.id, action: .press, target: entry.target)
                let subStarted = Date()
                let outcome = await perform(pressStep, run: run, preference: run.request.delivery,
                                            key: subKey, hasFollowingBarrier: hasFollowing)
                if case .success = outcome {
                    recordTimelineStep(pressStep, started: subStarted, inPanel: run.lastStepInPanel, run: run)
                } else if run.records.last?.outcome.hasPrefix("unverified") == true {
                    recordTimelineStep(pressStep, started: subStarted, inPanel: run.lastStepInPanel, run: run)
                }
                if let mapped = mapSubOutcome(outcome, step: step) { return mapped }
                let pressedFp = run.fingerprints[subKey] ?? prePressedFp
                let sameAsPre = (run.fingerprints[subKey] == nil || run.fingerprints[subKey] == prePressedFp)
                let pressedHandle = sameAsPre ? resolvedHandle : nil
                let pressedPrimaryLabel = sameAsPre ? element.label.map(Resolver.fold) : pressedFp.names.first.map(Resolver.fold)
                let pressedHasStableId = pressedFp.identifier.map(Resolver.isStableIdentifier) ?? false
                func readToggleState() async -> Bool? {
                    // Prefer refreshing the exact live accessibility handle pressed (cannot alias a different control — R10-01).
                    if let handle = pressedHandle, let live = await desktop.refresh(handle, app: run.app) {
                        guard live.role == pressedFp.role else { return nil }
                        if let wantSub = pressedFp.subrole, live.subrole != wantSub { return nil }
                        if let wantId = pressedFp.identifier, !wantId.isEmpty, live.identifier != wantId { return nil }
                        return Self.isToggleOn(live)
                    }
                    guard let afterSnap = try? await freshSnapshot(run) else { return nil }
                    // Bind strictly to the pressed control's fingerprint, role, subrole, and window —
                    // never re-resolve fallback alternatives or accept a weak fuzzy match during verification (R9-02, R10-01).
                    guard let afterEl = Resolver.find(pressedFp, in: afterSnap),
                          afterEl.role == pressedFp.role else {
                        return nil
                    }
                    if let wantSub = pressedFp.subrole, afterEl.subrole != wantSub {
                        return nil
                    }
                    if let wantWinId = pressedWindowId {
                        let gotWinId = afterEl.windowRef.flatMap { ref in afterSnap.windows.first { $0.ref == ref }?.windowId }
                        guard gotWinId == wantWinId else { return nil }
                    } else if let wantWinRef = pressedWindowRef {
                        guard afterEl.windowRef == wantWinRef else { return nil }
                    }
                    if let wantTitle = pressedFp.windowTitle {
                        let gotTitle = afterEl.windowRef.flatMap { ref in afterSnap.windows.first { $0.ref == ref }?.title }
                        if let gotTitle, gotTitle != wantTitle { return nil }
                    }
                    // Never accept a candidate whose ref already belonged to a distinct control before the press,
                    // regardless of whether its identifier matches `Resolver.isStableIdentifier` (R11-01, R12-01).
                    guard !prePressOtherRefs.contains(afterEl.ref) else { return nil }
                    if pressedHasStableId, let wantId = pressedFp.identifier {
                        guard afterEl.identifier == wantId else { return nil }
                        // `Resolver.isStableIdentifier` checks syntax only, not uniqueness. When rebinding across a
                        // ref change (e.g. a recreated AX node), require `sameAsPre`, complete pre/post snapshots,
                        // and a unique match for `wantId` in both snapshots (R12-01).
                        if !sameAsPre || afterEl.ref != pressedRef {
                            let afterComplete = !afterSnap.truncated && !afterSnap.unanswered
                            guard sameAsPre,
                                  preSnapComplete,
                                  afterComplete,
                                  prePressIdCounts[wantId] == 1,
                                  afterSnap.elements.filter({ $0.identifier == wantId }).count == 1 else {
                                return nil
                            }
                        }
                    } else {
                        // Without a stable identifier, require the exact pre-press ref (never a distinct
                        // pre-existing sibling or newly minted ref that collapsed into the same frame), exact
                        // parent ref, exact primary label, matching ancestor path, and bounded relative geometry.
                        // `RefTable` preserves refs for live elements and never reuses a number (R10-01, R11-01).
                        guard sameAsPre, afterEl.ref == pressedRef else {
                            return nil
                        }
                        if let wantParent = pressedParentRef {
                            guard afterEl.parentRef == wantParent else { return nil }
                        }
                        if let wantId = pressedFp.identifier, !wantId.isEmpty, afterEl.identifier != wantId {
                            return nil
                        }
                        if let wantLabel = pressedPrimaryLabel {
                            guard afterEl.label.map(Resolver.fold) == wantLabel else { return nil }
                        } else {
                            guard afterEl.label == nil, afterEl.names == pressedFp.names else { return nil }
                        }
                        let afterFp = Resolver.fingerprint(of: afterEl, in: afterSnap)
                        if let wantAnc = pressedFp.ancestorPath, !wantAnc.isEmpty {
                            guard afterFp.ancestorPath == wantAnc else { return nil }
                        }
                        if let wantFrame = pressedFp.relativeFrame {
                            guard let gotFrame = afterFp.relativeFrame,
                                  abs(gotFrame.x - wantFrame.x) <= 8,
                                  abs(gotFrame.y - wantFrame.y) <= 8,
                                  abs(gotFrame.width - wantFrame.width) <= 8,
                                  abs(gotFrame.height - wantFrame.height) <= 8 else {
                                return nil
                            }
                        }
                    }
                    return Self.isToggleOn(afterEl)
                }
                var afterStateOpt = await readToggleState()
                if afterStateOpt != desired {
                    // Event-driven read-only settle for asynchronous AX toggle value-changed notifications (no second press).
                    _ = await waits.quiet(run.app, since: toggleMark, quietMs: 40, minMs: 0, firstEventMs: 500, maxMs: 600)
                    afterStateOpt = await readToggleState()
                }
                guard let afterState = afterStateOpt else {
                    let detail = "fill \(entry.target.description) toggle state could not be read back after press"
                    run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                  outcome: "unverified: \(detail)", mode: nil, resolvedVia: nil,
                                                  ms: ms(t0), effectState: .uncertain))
                    return .failed(step: step, reason: detail)
                }
                if afterState != desired {
                    let detail = "fill \(entry.target.description) toggle remained \(afterState)"
                    run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                  outcome: "failed: \(detail)", mode: nil, resolvedVia: nil,
                                                  ms: ms(t0), effectState: .disproven(detail)))
                    return .failed(step: step, reason: detail)
                }
                markLastRecordVerified(run, proof: "fill:\(entry.target.description)=\(desired)")
                continue
            }

            let isSecure = Self.isSecureElement(element)
            if isSecure { sawSecure = true }
            let rawValue = rawEntries[idx].value
            let entryWasTainted = (entry.value != rawValue) || (resolvedStep.taintedText == true && rawValue.contains("{"))
            didMutate = true
            let setStep = Step(id: step.id, action: .set, target: entry.target, text: rawValue, taintedText: entryWasTainted ? true : nil)
            let recordedSetStep = Step(id: step.id, action: .set, target: entry.target, text: entry.value)
            let entrySourceStep = sourceStep?.fillEntries.flatMap { idx < $0.count ? Step(id: step.id, action: .set, target: $0[idx].target, text: $0[idx].value) : nil }
            let subStarted = Date()
            let outcome = await perform(setStep, run: run, preference: run.request.delivery,
                                        key: subKey, hasFollowingBarrier: hasFollowing, sourceStep: entrySourceStep)
            let entryReceiptUncertain = (run.lastReceipt == .uncertain || run.records.last?.resolvedEffectState == .uncertain)
            // Account each issued substep immediately with its resolved text so partial/uncertain edits survive later failure (R2-16).
            if case .success = outcome {
                recordTimelineStep(recordedSetStep, started: subStarted, inPanel: run.lastStepInPanel, run: run)
            } else if run.records.last?.outcome.hasPrefix("unverified") == true {
                recordTimelineStep(recordedSetStep, started: subStarted, inPanel: run.lastStepInPanel, run: run)
            }
            if let mapped = mapSubOutcome(outcome, step: step) { return mapped }

            if !isSecure {
                let menuLikeRoles: Set<String> = ["AXPopUpButton", "AXComboBox", "AXMenuButton"]
                guard let afterSnap = try? await freshSnapshot(run),
                      case .success(let afterEl) = await resolveUnique(entry.target, in: afterSnap),
                      let actual = menuLikeRoles.contains(afterEl.role) ? (afterEl.value ?? afterEl.title) : afterEl.value else {
                    let detail = "fill \(entry.target.description) could not read back committed value"
                    run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                  outcome: "unverified: \(detail)", mode: nil, resolvedVia: nil,
                                                  ms: ms(t0), effectState: .uncertain))
                    return .failed(step: step, reason: detail)
                }
                if afterEl.role == "AXCell" {
                    let uncommittedInSnap = WaitHub.uncommitted(afterSnap).contains(afterEl.ref)
                    let liveFocused = await desktop.focusedElement(run.app)
                    // Preserve uncertainty if the live focus read fails on a focused cell, if a focused text editor
                    // lacks geometry (so frame containment cannot confirm it is outside the cell), or if an editor
                    // is nested anywhere inside `afterEl` in the snapshot (R3-08).
                    let liveEditing: Bool = {
                        guard let lf = liveFocused else {
                            // If the snapshot is truncated/unanswered and the live focus probe returned nil,
                            // we cannot exclude a missing nested cell editor — preserve uncertainty (R4-07).
                            return afterEl.focused || afterSnap.truncated || afterSnap.unanswered
                        }
                        if WaitHub.editing(lf, in: afterEl) { return true }
                        if WaitHub.textRoles.contains(lf.role) {
                            if lf.parentRef == afterEl.ref { return true }
                            if (lf.frame == nil || afterEl.frame == nil)
                                && (lf.windowRef == nil || afterEl.windowRef == nil || lf.windowRef == afterEl.windowRef) {
                                return true
                            }
                        }
                        return false
                    }()
                    let nestedTextFocused = WaitHub.inside(afterEl, afterSnap).contains {
                        $0.ref != afterEl.ref && $0.focused && WaitHub.textRoles.contains($0.role)
                    }
                    if uncommittedInSnap || liveEditing || nestedTextFocused {
                        let detail = "fill \(entry.target.description) cell editor is still open (value not yet committed)"
                        run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                      outcome: "unverified: \(detail)", mode: nil, resolvedVia: nil,
                                                      ms: ms(t0), effectState: .uncertain))
                        return .failed(step: step, reason: detail)
                    }
                }
                if actual != entry.value {
                    let detail = "fill \(entry.target.description) expected \"\(entry.value)\" but read back \"\(actual)\""
                    let state: EffectState = entryReceiptUncertain ? .uncertain : .disproven(detail)
                    run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                  outcome: "failed: \(detail)", mode: nil, resolvedVia: nil,
                                                  ms: ms(t0), effectState: state))
                    return .failed(step: step, reason: detail)
                }
                markLastRecordVerified(run, proof: "fill:\(entry.target.description)")
            }
        }

        let summary = sawSecure
            ? "ok (\(entries.count) field\(entries.count == 1 ? "" : "s"), secure readback omitted)"
            : "ok (\(entries.count) field\(entries.count == 1 ? "" : "s"))"
        let effect: EffectState = !didMutate ? .notIssued : (sawSecure ? .observed("fill:\(entries.count)") : .verified("fill:\(entries.count)"))
        run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                      outcome: summary, mode: nil, resolvedVia: nil, ms: ms(t0),
                                      effectState: effect))
        return .completed
    }

    /// Executes `scan <target> [limit N] -> {var}` without mutating UI.
    /// Stores compact JSON with explicit `complete`, `reason`, `total`, and stable item IDs into `run.taintedVars`.
    func executeScan(_ step: Step, run: Run) async -> ExecOutcome {
        let t0 = DispatchTime.now()
        guard let target = step.target else {
            return .failed(step: step, reason: "scan requires a target")
        }
        guard let varName = IRCompiler.cleanVarName(step.text), !varName.isEmpty else {
            return .failed(step: step, reason: "scan requires a destination variable")
        }
        let rawLimit = step.options?["limit"].flatMap(Int.init) ?? IRCompiler.defaultScanLimit
        let limit = max(1, min(IRCompiler.maxScanLimit, rawLimit))

        let snap: Snapshot
        do {
            snap = try await currentSnapshot(run)
        } catch {
            return .failed(step: step, reason: "scan observation failed: \(error)")
        }

        let resolved: ResolvedTarget
        do {
            let (r, _) = try await resolver.resolve(target, in: snap, planning: run.planningSnapshot,
                                                    app: run.app, allowAmbiguityJudge: false)
            resolved = r
        } catch {
            return .failed(step: step, reason: "scan could not resolve \(target.description): \(error)")
        }

        guard let container = resolved.element else {
            return .failed(step: step, reason: "scan requires an accessibility container element, not \(resolved.via)")
        }
        if Self.isSecureElement(container) {
            let msg = "refused to scan a secure password field"
            run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                          outcome: "refused: \(msg)", mode: nil, resolvedVia: resolved.via,
                                          ms: ms(t0), effectState: .notIssued))
            return .failed(step: step, reason: msg)
        }

        let descendants = WaitHub.inside(container, snap)
        if descendants.contains(where: Self.isSecureElement) {
            let msg = "refused to scan container holding a secure password field"
            run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                          outcome: "refused: \(msg)", mode: nil, resolvedVia: resolved.via,
                                          ms: ms(t0), effectState: .notIssued))
            return .failed(step: step, reason: msg)
        }

        let rows = descendants.filter { $0.role == "AXRow" }
        let directChildren = descendants.filter { $0.parentRef == container.ref }
        let leaves = descendants.filter { $0.role == "AXCell" || $0.role == "AXStaticText" }
        let chosen: [UIElement] = !rows.isEmpty ? rows : (!directChildren.isEmpty ? directChildren : leaves)

        let hidden = max(0, container.hiddenRows ?? 0)
            + descendants.filter { $0.ref != container.ref }.reduce(0) { $0 + max(0, $1.hiddenRows ?? 0) }
        var baseReasons: [String] = []
        if snap.unanswered { baseReasons.append("snapshot unanswered") }
        if snap.truncated { baseReasons.append("snapshot truncated") }
        if hidden > 0 { baseReasons.append("virtualized (\(hidden) hidden rows)") }
        if chosen.count > limit { baseReasons.append("limit reached (\(limit) of \(chosen.count))") }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let maxBytes = max(128, WaitHub.shownValueLimit)
        let totalCount = chosen.count + hidden
        // Reserve worst-case envelope size for `"output byte budget reached"` so final JSON is never truncated mid-record.
        let budgetReason = (baseReasons + ["output byte budget reached"]).joined(separator: "; ")

        var items: [ScannedItem] = []
        items.reserveCapacity(min(limit, chosen.count))
        var budgetReached = false
        for (idx, item) in chosen.prefix(limit).enumerated() {
            let label: String
            if item.role == "AXRow" {
                let parts = WaitHub.inside(item, snap)
                    .compactMap { $0.value.flatMap({ $0.isEmpty ? nil : $0 }) ?? $0.title.flatMap({ $0.isEmpty ? nil : $0 }) }
                label = !parts.isEmpty ? parts.joined(separator: " | ") : (item.label ?? "")
            } else {
                label = item.label ?? item.value ?? ""
            }
            let stableId = item.identifier.flatMap({ $0.isEmpty ? nil : $0 }) ?? "row:\(item.row ?? idx):\(label)"
            let candidate = ScannedItem(id: stableId, ref: item.ref, role: item.role, label: label, value: item.value, row: item.row)
            var trial = items
            trial.append(candidate)
            let trialPayload = ScanPayload(complete: false, reason: budgetReason, total: totalCount, items: trial)
            guard let trialData = try? encoder.encode(trialPayload), trialData.count <= maxBytes else {
                budgetReached = true
                break
            }
            items.append(candidate)
        }

        var reasons = baseReasons
        if budgetReached { reasons.append("output byte budget reached") }
        let complete = reasons.isEmpty
        let payload = ScanPayload(complete: complete, reason: complete ? nil : reasons.joined(separator: "; "),
                                  total: totalCount, items: items)

        guard let data = try? encoder.encode(payload), let json = String(data: data, encoding: .utf8) else {
            return .failed(step: step, reason: "scan failed to encode JSON result")
        }

        run.taintedVars[varName] = json
        run.lastReadPreview = "\(items.count) items (complete=\(complete))"
        run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                      outcome: "ok (scanned \(items.count) items, complete=\(complete))",
                                      mode: .accessibility, resolvedVia: resolved.via,
                                      ms: ms(t0), effectState: .notIssued))
        return .completed
    }

    /// Executes `adjust <target> to <number> [tolerance <eps>] [max <N>]` via a bounded local feedback loop.
    /// Attempts direct `.set` first, then bounded proportional/bisection updates with stall and range guards.
    func executeAdjust(_ step: Step, run: Run, keyBase: Int, following: Step?) async -> ExecOutcome {
        let t0 = DispatchTime.now()
        guard let target = step.target else {
            return .failed(step: step, reason: "adjust requires a target")
        }
        guard let goal = step.amount, goal.isFinite else {
            return .failed(step: step, reason: "adjust requires a finite target number")
        }
        let tolerance = step.options?["tolerance"].flatMap(Double.init) ?? AdjustBounds.defaultTolerance
        let maxSteps = step.options?["max"].flatMap(Int.init) ?? AdjustBounds.defaultMaxSteps
        guard tolerance.isFinite, tolerance > 0, (1...AdjustBounds.maxAllowedSteps).contains(maxSteps) else {
            return .failed(step: step, reason: "adjust bounds are invalid")
        }

        func readControl(fresh: Bool) async throws -> UIElement {
            let snap = fresh ? try await freshSnapshot(run) : try await currentSnapshot(run)
            let (r, _) = try await resolver.resolve(target, in: snap, planning: run.planningSnapshot,
                                                    app: run.app, allowAmbiguityJudge: false)
            guard let el = r.element else {
                throw DesktopError.failed("adjust target \(target.description) did not resolve to an element")
            }
            return el
        }

        var previousValue: Double?
        var previousCommand: Double?
        var stallCount = 0
        var lastReceiptUncertain = false
        var lastValue: Double?

        for iteration in 1...maxSteps {
            if let reason = Self.cancellationReason() { return .cancelled(step: step, reason: reason) }
            if run.remainingMs <= 0 { return .outOfTime(step: step) }
            if run.records.count >= run.request.maxSteps { return .outOfSteps(step: step) }

            let el: UIElement
            do {
                el = try await readControl(fresh: iteration > 1)
            } catch {
                return .failed(step: step, reason: "adjust could not read \(target.description): \(error)")
            }

            if let lo = el.minValue, goal + tolerance < lo {
                return .failed(step: step, reason: "adjust goal \(PlanDSL.number(goal)) is below minimum \(PlanDSL.number(lo))")
            }
            if let hi = el.maxValue, goal - tolerance > hi {
                return .failed(step: step, reason: "adjust goal \(PlanDSL.number(goal)) is above maximum \(PlanDSL.number(hi))")
            }
            guard let current = Self.parseNumeric(el.value ?? el.visibleText) else {
                return .failed(step: step, reason: "adjust \(target.description) does not expose a numeric value")
            }
            lastValue = current
            let error = goal - current
            if abs(error) <= tolerance {
                let proof = "adjust:\(PlanDSL.number(current))"
                // An already-satisfied target on iteration 1 issued zero mutations and must not count as verified proof (R3-02).
                let state: EffectState = iteration == 1 ? .notIssued : .verified(proof)
                run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                              outcome: "ok (value=\(PlanDSL.number(current)))",
                                              mode: nil, resolvedVia: nil, ms: ms(t0),
                                              effectState: state))
                return .completed
            }

            if let prev = previousValue {
                if abs(current - prev) <= 1e-9 {
                    if lastReceiptUncertain {
                        let detail = "adjust \(target.description) did not confirm the previous accepted write; stopping to avoid duplicate input"
                        run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                      outcome: "failed: \(detail)", mode: nil, resolvedVia: nil,
                                                      ms: ms(t0), effectState: .uncertain))
                        return .failed(step: step, reason: detail)
                    }
                    stallCount += 1
                    if stallCount >= 2 {
                        let detail = "adjust \(target.description) stopped changing at \(PlanDSL.number(current))"
                        run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                      outcome: "failed: \(detail)", mode: nil, resolvedVia: nil,
                                                      ms: ms(t0), effectState: .disproven(detail)))
                        return .failed(step: step, reason: detail)
                    }
                } else {
                    stallCount = 0
                    lastReceiptUncertain = false
                }
            }

            var command = goal
            if let prev = previousValue, let prevCmd = previousCommand {
                let prevError = goal - prev
                let overshot = (prevError > 0 && error < 0) || (prevError < 0 && error > 0)
                if overshot {
                    // Bisect toward the goal when the last command overshot it.
                    command = current + error * 0.5
                } else if abs(current - prev) > 1e-9, abs(prevCmd - prev) > 1e-9 {
                    let gain = max(0.25, min(2.0, (prevCmd - prev) / (current - prev)))
                    command = current + error * gain
                }
            }
            if let lo = el.minValue { command = max(lo, command) }
            if let hi = el.maxValue { command = min(hi, command) }

            previousValue = current
            previousCommand = command

            let setStep = Step(id: step.id, action: .set, target: target, text: PlanDSL.number(command),
                               options: ["single_step": "1"])
            let subStarted = Date()
            let outcome = await perform(setStep, run: run, preference: run.request.delivery,
                                        key: keyBase + Self.stepKey(step.id) + iteration * 10_000,
                                        hasFollowingBarrier: true)
            lastReceiptUncertain = (run.lastReceipt == .uncertain || run.records.last?.resolvedEffectState == .uncertain)
            if case .success = outcome {
                recordTimelineStep(setStep, started: subStarted, inPanel: run.lastStepInPanel, run: run)
            } else if run.records.last?.outcome.hasPrefix("unverified") == true {
                recordTimelineStep(setStep, started: subStarted, inPanel: run.lastStepInPanel, run: run)
            }
            if let mapped = mapSubOutcome(outcome, step: step) {
                if case .failed(_, let why) = mapped {
                    // Preserve uncertainty when the prior write was accepted without confirmation (e.g. throwing readback — R7-07).
                    let state: EffectState = lastReceiptUncertain ? .uncertain : .disproven(why)
                    run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                                  outcome: "failed: \(why)", mode: nil, resolvedVia: nil,
                                                  ms: ms(t0), effectState: state))
                }
                return mapped
            }
        }

        // One final read after the last bounded update so a slider that converged on iteration `maxSteps` succeeds.
        var finalReadConfirmed = false
        if let finalEl = try? await readControl(fresh: true),
           let finalVal = Self.parseNumeric(finalEl.value ?? finalEl.visibleText) {
            finalReadConfirmed = true
            lastValue = finalVal
            if abs(goal - finalVal) <= tolerance {
                let proof = "adjust:\(PlanDSL.number(finalVal))"
                run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                              outcome: "ok (value=\(PlanDSL.number(finalVal)))",
                                              mode: nil, resolvedVia: nil, ms: ms(t0),
                                              effectState: .verified(proof)))
                return .completed
            }
        }

        let got = lastValue.map(PlanDSL.number) ?? "unknown"
        let detail = "adjust \(target.description) did not reach \(PlanDSL.number(goal)) ± \(PlanDSL.number(tolerance)) within \(maxSteps) step(s) (last=\(got))"
        let unchangedAfterUncertain = lastReceiptUncertain
            && (!finalReadConfirmed || previousValue.map { abs((lastValue ?? .nan) - $0) <= 1e-9 } == true)
        let terminalState: EffectState = unchangedAfterUncertain ? .uncertain : .disproven(detail)
        run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step),
                                      outcome: "failed: \(detail)", mode: nil, resolvedVia: nil,
                                      ms: ms(t0), effectState: terminalState))
        return .failed(step: step, reason: detail)
    }

    // MARK: Helpers

    private func mapSubOutcome(_ outcome: StepOutcome, step: Step) -> ExecOutcome? {
        switch outcome {
        case .success: return nil
        case .failure(let reason, _): return .failed(step: step, reason: reason)
        case .gated(let decision): return .gated(step: step, decision: decision)
        case .userBusy(let reason): return .userBusy(step: step, reason: reason)
        case .cancelled(let reason): return .cancelled(step: step, reason: reason)
        }
    }

    private func markLastRecordVerified(_ run: Run, proof: String) {
        guard !run.records.isEmpty else { return }
        run.records[run.records.count - 1].effectState = .verified(proof)
    }

    private static func quickElement(for target: Target, in snapshot: Snapshot) -> UIElement? {
        if let ref = target.ref, target.role == nil, target.label == nil, target.identifier == nil,
           let direct = snapshot.element(ref) {
            return direct
        }
        return Resolver.candidates(for: target, in: snapshot).first?.element
    }

    private static func isSecureElement(_ el: UIElement) -> Bool {
        el.role == "AXSecureTextField" || el.subrole?.localizedCaseInsensitiveContains("secure") == true
    }

    private static func parseBool(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "on", "yes", "checked": return true
        case "false", "0", "off", "no", "unchecked": return false
        default: return nil
        }
    }

    private static func isToggleOn(_ el: UIElement) -> Bool? {
        guard let v = el.value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        if ["1", "true", "on", "checked"].contains(v) { return true }
        if ["0", "false", "off", "unchecked"].contains(v) { return false }
        return nil
    }

    private static func parseNumeric(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(",") else { return nil }
        let ns = trimmed as NSString
        guard let match = strictNumericPattern.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 2,
              let val = Double(ns.substring(with: match.range(at: 1))), val.isFinite else {
            return nil
        }
        return val
    }
}
