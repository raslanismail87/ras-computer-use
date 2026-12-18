import Foundation

/// Compiles a parsed or constructed `Program` into a typed `IRProgram`.
/// Assigns stable branch-aware instruction IDs, tags value provenance (`literal`, `userInput`, `taintedUI`),
/// classifies side effects, and marks AX/queued-input barrier edges.
public enum IRCompiler {
    /// Default row/item limit used when `scan` omits an explicit `limit N`.
    public static let defaultScanLimit = 50
    /// Hard maximum row/item limit accepted by `scan`.
    public static let maxScanLimit = 500
    /// Hard maximum number of field assignments accepted by `fill`.
    public static let maxFillEntries = 32

    public static func compile(_ program: Program) -> IRProgram {
        let paramNames = Set(program.params.keys)
        var knownTainted = Set<String>()
        // Collect declared read/scan sinks upfront so handlers and forward references are tagged consistently.
        for step in flatten(program.steps) + flatten(program.handlers.flatMap(\.steps)) {
            if (step.action == .read || step.action == .scan), let name = cleanVarName(step.text), !name.isEmpty {
                knownTainted.insert(name)
            }
        }

        let main = compileList(program.steps, scope: .main, branchPath: [],
                               paramNames: paramNames, tainted: knownTainted, precedingQueued: false)
        let handlers = program.handlers.enumerated().map { idx, handler in
            IRHandler(index: idx,
                      when: handler.when,
                      instructions: compileList(handler.steps, scope: .handler(idx), branchPath: [],
                                                paramNames: paramNames, tainted: knownTainted, precedingQueued: false))
        }
        return IRProgram(instructions: main, handlers: handlers, doneWhen: program.doneWhen,
                         template: program.template, params: program.params)
    }

    private static func flatten(_ steps: [Step]) -> [Step] {
        steps.flatMap { [$0] + ($0.branchSteps.map(flatten) ?? []) }
    }

    private static func compileList(_ steps: [Step], scope: IRInstructionID.Scope, branchPath: [Int],
                                    paramNames: Set<String>, tainted: Set<String>,
                                    precedingQueued: Bool) -> [IRInstruction] {
        var out: [IRInstruction] = []
        out.reserveCapacity(steps.count)
        var prevQueued = precedingQueued
        for (idx, step) in steps.enumerated() {
            let id: IRInstructionID
            if branchPath.isEmpty {
                id = IRInstructionID(scope: scope, stepId: step.id, branchPath: [])
            } else {
                id = IRInstructionID(scope: scope, stepId: step.id, branchPath: branchPath + [idx])
            }
            let needsBarrier = prevQueued && TaskEngine.overtakesInput.contains(step.action)
            let (node, effect) = compileNode(step, id: id, paramNames: paramNames, tainted: tainted,
                                             precedingQueued: prevQueued)
            out.append(IRInstruction(id: id, sourceStepId: step.id, node: node, expect: step.expect,
                                     timeoutMs: step.timeoutMs, effect: effect, requiresBarrier: needsBarrier))
            prevQueued = leavesQueuedInput(step, prevQueued: prevQueued)
        }
        return out
    }

    private static func leavesQueuedInput(_ step: Step, prevQueued: Bool) -> Bool {
        if TaskEngine.queuedInput.contains(step.action) { return true }
        if TaskEngine.overtakesInput.contains(step.action) { return false }
        switch step.action {
        case .conditional, .ensure:
            guard let body = step.branchSteps, !body.isEmpty else { return prevQueued }
            return body.contains { TaskEngine.queuedInput.contains($0.action) } || prevQueued
        case .fill, .adjust:
            return false
        default:
            return prevQueued
        }
    }

    /// Shared base effect classification for `StepAction` (used by both IR compilation and executor proof checks — R5-05).
    public static func baseEffectKind(for action: StepAction) -> IREffectKind {
        switch action {
        case .hover, .frame, .wait, .read, .scan:
            return .readOnly
        case .escalate:
            return .handoff
        case .focus, .activate, .scrollTo, .app, .scroll:
            return .navigation
        case .launch, .openFile:
            return .system
        case .type, .set, .paste, .fill:
            return .textEntry
        case .press, .click, .dclick, .rclick, .drag, .draw, .select, .menu,
             .key, .keydown, .keyup, .call, .adjust, .conditional, .ensure:
            return .uiMutation
        }
    }

    private static func compileNode(_ step: Step, id: IRInstructionID, paramNames: Set<String>,
                                    tainted: Set<String>, precedingQueued: Bool) -> (IRNode, IREffectKind) {
        func tag(_ text: String?, sensitive: Bool = false) -> TaggedValue {
            let s = text ?? ""
            let origin = classifyOrigin(s, paramNames: paramNames, tainted: tainted)
            let disc: DisclosurePolicy = (sensitive || origin.isTainted) ? .structural : .full
            return TaggedValue(text: s, origin: origin, disclosure: disc)
        }
        let mods = step.modifiers ?? []
        let opts = step.options ?? [:]
        switch step.action {
        case .press:
            return (.press(target: step.target), .uiMutation)
        case .click:
            return (.pointer(kind: .click, target: step.target, to: nil, payload: nil, modifiers: mods, options: opts, durationMs: nil), .uiMutation)
        case .dclick:
            return (.pointer(kind: .dclick, target: step.target, to: nil, payload: nil, modifiers: mods, options: opts, durationMs: nil), .uiMutation)
        case .rclick:
            return (.pointer(kind: .rclick, target: step.target, to: nil, payload: nil, modifiers: mods, options: opts, durationMs: nil), .uiMutation)
        case .hover:
            return (.pointer(kind: .hover, target: step.target, to: nil, payload: nil, modifiers: mods, options: opts, durationMs: step.amount), .readOnly)
        case .drag:
            return (.pointer(kind: .drag, target: step.target, to: step.to, payload: nil, modifiers: mods, options: opts, durationMs: nil), .uiMutation)
        case .draw:
            return (.pointer(kind: .draw, target: step.target, to: nil, payload: tag(step.text), modifiers: mods, options: opts, durationMs: nil), .uiMutation)
        case .type:
            return (.enterText(kind: .type, target: step.target, value: tag(step.text, sensitive: true)), .textEntry)
        case .set:
            return (.enterText(kind: .set, target: step.target, value: tag(step.text, sensitive: true)), .textEntry)
        case .paste:
            return (.enterText(kind: .paste, target: step.target, value: tag(step.text, sensitive: true)), .textEntry)
        case .select:
            return (.enterText(kind: .select, target: step.target, value: tag(step.text)), .uiMutation)
        case .menu:
            let primary = (step.menu ?? []).map { tag($0) }
            let fallbacks = (step.menuFallbacks ?? []).map { $0.map { tag($0) } }
            return (.choose(menu: primary, fallbacks: fallbacks), .uiMutation)
        case .focus:
            return (.navigate(kind: .focus, target: step.target), .navigation)
        case .activate:
            return (.navigate(kind: .activate, target: step.target), .navigation)
        case .scrollTo:
            return (.navigate(kind: .scrollTo(container: step.to), target: step.target), .navigation)
        case .app:
            return (.navigate(kind: .switchApp(tag(step.text)), target: nil), .navigation)
        case .launch:
            return (.navigate(kind: .launch(tag(step.text)), target: nil), .system)
        case .openFile:
            return (.navigate(kind: .openFile(tag(step.text, sensitive: true)), target: nil), .system)
        case .frame:
            return (.navigate(kind: .frame(target: step.target, rect: opts["rect"]), target: step.target), .readOnly)
        case .key:
            return (.key(kind: .tap, combo: tag(step.text)), .uiMutation)
        case .keydown:
            return (.key(kind: .down, combo: tag(step.text)), .uiMutation)
        case .keyup:
            return (.key(kind: .up, combo: tag(step.text)), .uiMutation)
        case .scroll:
            return (.scroll(target: step.target, deltaY: step.amount ?? 3, deltaX: step.amountX, modifiers: mods), .navigation)
        case .wait:
            return (.wait(milliseconds: step.amount ?? 300), .readOnly)
        case .escalate:
            return (.handoff(reason: tag(step.text)), .handoff)
        case .call:
            return (.invoke(procedure: tag(step.text)), .uiMutation)
        case .read:
            let kind: IRNode.ReadKind = (opts["kind"] == "color") ? .color : .text
            return (.read(kind: kind, target: step.target, variable: cleanVarName(step.text) ?? ""), .readOnly)
        case .scan:
            let rawLimit = opts["limit"].flatMap(Int.init) ?? defaultScanLimit
            return (.scan(target: step.target, limit: rawLimit, variable: cleanVarName(step.text) ?? ""), .readOnly)
        case .fill:
            let entries = (step.fillEntries ?? []).map { entry in
                IRFillEntry(target: entry.target, value: tag(entry.value, sensitive: true))
            }
            return (.fill(entries: entries), .textEntry)
        case .adjust:
            let targetVal = step.amount ?? .nan
            let tol = opts["tolerance"].flatMap(Double.init) ?? AdjustBounds.defaultTolerance
            let maxSteps = opts["max"].flatMap(Int.init) ?? AdjustBounds.defaultMaxSteps
            return (.adjust(target: step.target, bounds: AdjustBounds(targetValue: targetVal, tolerance: tol, maxSteps: maxSteps)), .uiMutation)
        case .conditional:
            let childScopePath = id.branchPath + [id.stepId]
            let body = compileList(step.branchSteps ?? [], scope: id.scope, branchPath: childScopePath,
                                   paramNames: paramNames, tainted: tainted, precedingQueued: precedingQueued)
            let effect: IREffectKind = body.contains(where: { $0.effect.isMutating }) ? .uiMutation : .readOnly
            return (.branch(condition: step.guardCondition, body: body), effect)
        case .ensure:
            let childScopePath = id.branchPath + [id.stepId]
            let body = compileList(step.branchSteps ?? [], scope: id.scope, branchPath: childScopePath,
                                   paramNames: paramNames, tainted: tainted, precedingQueued: precedingQueued)
            let effect: IREffectKind = body.contains(where: { $0.effect.isMutating }) ? .uiMutation : .readOnly
            return (.ensure(condition: step.guardCondition, body: body), effect)
        }
    }

    static func cleanVarName(_ raw: String?) -> String? {
        raw?.trimmingCharacters(in: CharacterSet(charactersIn: "{} \t\n"))
    }

    /// Classifies provenance conservatively: any reference to a tainted UI variable wins over user input or literal.
    static func classifyOrigin(_ text: String, paramNames: Set<String>, tainted: Set<String>) -> ValueOrigin {
        guard text.contains("{") else { return .literal }
        let ns = text as NSString
        var firstParam: String?
        for m in Program.placeholder.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: m.range(at: 1))
            if raw.hasPrefix("=") {
                for v in tainted.sorted() {
                    if raw.contains("{\(v)}") || raw.contains("{\(v):number}") || raw.contains("{\(v):name}") {
                        return .taintedUI(v)
                    }
                    let pat = "(?<![A-Za-z0-9_])" + NSRegularExpression.escapedPattern(for: v) + "(?![A-Za-z0-9_])"
                    if raw.range(of: pat, options: .regularExpression) != nil {
                        return .taintedUI(v)
                    }
                }
                continue
            }
            let base = raw.hasSuffix(":number") ? String(raw.dropLast(7))
                : raw.hasSuffix(":name") ? String(raw.dropLast(5)) : raw
            if tainted.contains(base) { return .taintedUI(base) }
            if paramNames.contains(base) && firstParam == nil { firstParam = base }
        }
        if let p = firstParam { return .userInput(p) }
        return .literal
    }
}
