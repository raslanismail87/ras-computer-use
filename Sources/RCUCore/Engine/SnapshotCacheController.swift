import Foundation

extension TaskEngine {
    private static let traceSnapshot = ProcessInfo.processInfo.environment["RCU_DEBUG_SNAPSHOT"] == "1"
        || ProcessInfo.processInfo.environment["RCU_DEBUG_STEPTIME"] != nil

    // Event counters are nonnegative. A geometry-only view cannot satisfy an event-silence shortcut.
    private static let geometryOnlyMark = -1

    @TaskLocal package static var requiresFullAXWalk = false

    func snapshotAfterCacheMiss(_ step: Step, run: Run) async throws -> Snapshot {
        guard run.stale, let cached = run.snapshot,
              run.snapshotMark == Self.geometryOnlyMark || Self.geometryTarget(step, cached: cached, planning: run.planningSnapshot)
        else { return try await currentSnapshot(run) }
        return try await Self.$requiresFullAXWalk.withValue(true) { try await currentSnapshot(run) }
    }

    private static func translatedElements(_ elements: [UIElement], deltas: [String: (dx: Double, dy: Double)]) -> [UIElement] {
        guard !deltas.isEmpty else { return elements }
        var result = elements
        for i in result.indices {
            if let ref = result[i].windowRef, let d = deltas[ref], var frame = result[i].frame {
                frame.x += d.dx
                frame.y += d.dy
                result[i].frame = frame
            }
        }
        return result
    }

    private static func geometryTarget(_ step: Step, cached: Snapshot, planning: Snapshot?) -> Bool {
        guard [.hover, .draw, .click, .drag, .scroll].contains(step.action), step.expect == nil, step.to == nil,
              let t = step.target, t.role == nil, t.label == nil, t.identifier == nil, t.window == nil,
              t.scope == nil, t.mark == nil, t.text == nil, t.fallbacks.isEmpty, !t.isLiteralIdentity else { return false }
        if case .element = t.anchor { return false }
        if case .visualMark = t.anchor { return false }
        if let ref = t.ref {
            guard ref.hasPrefix("w"), t.relative != nil,
                  let bound = try? Resolver.rebound(t, in: cached, planning: planning),
                  let current = bound.ref else { return false }
            return cached.window(current)?.windowId != nil
        }
        return t.canvasTarget != nil || t.cursorOffset != nil || t.point != nil
    }

    /// Structural changes invalidate every element. Coordinate steps can still use positively verified window geometry.
    func targetScopedSnapshot(_ rawStep: Step, run: Run) async -> Snapshot? {
        let app = run.app
        func reject(_ reason: String) -> Snapshot? {
            if Self.traceSnapshot { Diagnostics.write("snapshot scoped: \(reason)\n") }
            return nil
        }
        // Bypass `.elementDestroyed` (e.g. Finder outline/list arrow navigation recycling ephemeral rows/previews)
        // when no window/sheet/menu structural event occurred, strictly for untargeted `actsOnFocus` keys without
        // expectations or bare-ref targets verified live via `desktop.refresh(handle)` below.
        let toleratesElementDestroyed: Bool = {
            if rawStep.target == nil && rawStep.expect == nil && Self.actsOnFocus(rawStep) { return true }
            if let t = rawStep.target, t.role == nil, t.label == nil, t.identifier == nil,
               t.mark == nil, t.text == nil, t.scope == nil, t.fallbacks.isEmpty {
                if t.ref != nil, t.point == nil, !Self.isVisualMarkRef(t.ref) {
                    return true
                }
                if t.point != nil || t.cursorOffset != nil || t.canvasTarget != nil {
                    return true
                }
            }
            return false
        }()
        func structureInvalidated() -> Bool {
            toleratesElementDestroyed
                ? waits.windowStructuralChanged(app, since: run.snapshotStructuralMark)
                : waits.structuralChanged(app, since: run.snapshotStructuralMark)
        }
        guard run.stale else { return reject("notStale") }
        guard !run.lastStepMayOpenSheet else { return reject("mayOpenSheet") }
        guard let cached = run.snapshot else { return reject("noSnapshot") }
        let geometryOnly = run.snapshotMark == Self.geometryOnlyMark
        guard !cached.unanswered else { return reject("unanswered") }
        guard !cached.truncated || geometryOnly else { return reject("truncated") }
        guard !cached.windows.isEmpty else { return reject("noWindows") }
        guard waits.isListening(app) else { return reject("notListening") }
        let coordinate = Self.geometryTarget(rawStep, cached: cached, planning: run.planningSnapshot)
        guard !geometryOnly || coordinate else { return reject("elementsStale") }
        guard coordinate || !structureInvalidated() else { return reject("structureInvalidated") }
        // Never skip a full walk when a dialog/sheet is open or the step changes app/layout context.
        guard Resolver.blockingDialog(cached) == nil,
              !cached.elements.contains(where: { $0.role == "AXSheet" && !Resolver.isItsWindow($0, in: cached) }) else { return reject("blockingDialog") }
        switch rawStep.action {
        case .launch, .app, .activate, .openFile, .scrollTo, .conditional, .call, .escalate, .frame:
            return reject("contextChange")
        case .dclick where !run.explicit, .rclick where !run.explicit:
            // Non-explicit dclick/rclick may compare complete pre/post digests on uncertain receipt.
            return reject("requiresDigest")
        default:
            break
        }
        // Preserve exact pre-step `before` digests for steps carrying expectations (`showsEffect` / `showsNoChange`).
        if rawStep.expect != nil, waits.contentChanged(app, since: run.snapshotFullContentMark) {
            return reject("expectContentChanged")
        }
        if rawStep.to != nil { return reject("destinationTarget") }

        let targetWindowRef: String? = {
            guard let target = rawStep.target else { return nil }
            if target.relative != nil,
               let bound = try? Resolver.rebound(target, in: cached, planning: run.planningSnapshot),
               let ref = bound.container.ref, cached.window(ref) != nil {
                return ref
            }
            if let ref = target.ref, target.role == nil, target.label == nil, target.identifier == nil,
               target.scope == nil, cached.window(ref) != nil {
                return ref
            }
            return nil
        }()

        // Fence 1: Lightweight live window header + dialog/sheet check (~1–2 ms via `windowHeaderCheck`,
        // falling back to `snapshot(..., maxElements: 0)` only when the desktop provides no header check).
        var updatedWindows = cached.windows
        var deltas: [String: (dx: Double, dy: Double)] = [:]
        let headerMark = waits.structuralEvents(app)
        if let header = await run.measure(\.observeMs, { await desktop.windowHeaderCheck(app) }) {
            guard !header.hasDialogOrSheet, !header.windows.contains(where: \.isDialogOrSheet) else {
                return reject("headerDialogOrSheet")
            }
            guard coordinate || !structureInvalidated() else { return reject("structureInvalidated") }
            let isOnScreen: (WindowPlacement?) -> Bool = { $0 == nil || $0 == .unlisted }
            let cachedIds = Set(cached.windows.compactMap(\.windowId))
            if coordinate, let target = rawStep.target {
                guard !waits.windowStructuralChanged(app, since: headerMark) else { return reject("structureChangedDuringHeader") }
                var visible: [UInt32: WindowHeaderCheck.WindowEntry] = [:]
                for entry in header.windows where isOnScreen(entry.placement) {
                    guard let id = entry.windowId else { return reject("unknownWindowId") }
                    guard cachedIds.contains(id) else { return reject("newOnScreenWindow") }
                    guard visible.updateValue(entry, forKey: id) == nil else { return reject("duplicateWindowId") }
                }
                var view = cached
                view.windows = cached.windows.compactMap { old in
                    guard let id = old.windowId, let live = visible[id] else { return nil }
                    if let before = old.frame, let after = live.frame, before.x != after.x || before.y != after.y {
                        deltas[old.ref] = (after.x - before.x, after.y - before.y)
                    }
                    var w = old
                    w.frame = live.frame
                    w.placement = live.placement
                    w.isFocused = header.focusedWindowId.map { $0 == id } ?? live.isFocused
                    w.isMain = header.mainWindowId.map { $0 == id } ?? live.isMain
                    w.walked = false
                    return w
                }
                let destination: WindowInfo?
                if target.canvasTarget != nil {
                    destination = view.windows.first { $0.windowId == run.activeCanvas?.windowId }
                } else if let point = target.point {
                    let containing = view.windows.filter { $0.frame?.contains(point) == true }
                    guard containing.count == 1 else { return reject("ambiguousPointWindow") }
                    destination = containing.first
                } else if target.cursorOffset != nil {
                    destination = view.windows.first(where: \.isFocused) ?? (view.windows.count == 1 ? view.windows.first : nil)
                } else {
                    destination = targetWindowRef.flatMap { view.window($0) }
                }
                guard let destination, destination.placement == nil else { return reject("targetOffScreen") }
                guard let f = destination.frame, !f.isEmpty, [f.x, f.y, f.maxX, f.maxY].allSatisfy(\.isFinite) else {
                    return reject("invalidTargetFrame")
                }
                // Keep known controls under pointer coordinates visible to SafetyGate, never as evidence of absence.
                view.elements = Self.translatedElements(cached.elements, deltas: deltas)
                view.focusedRef = nil
                view.truncated = true
                run.snapshot = view
                run.snapshotMark = Self.geometryOnlyMark
                run.snapshotIsFullWalk = false
                run.snapshotFromWait = false
                run.stale = true
                if Self.traceSnapshot {
                    let focusChanged = cached.windows.first(where: \.isFocused)?.windowId != view.windows.first(where: \.isFocused)?.windowId
                    let reason = structureInvalidated() ? "structureInvalidated" : (focusChanged ? "focusChanged" : "liveHeader")
                    Diagnostics.write("snapshot scoped: geometryOnly (\(reason))\n")
                }
                return view
            }
            if !cachedIds.isEmpty {
                let liveOnScreenIds = Set(header.windows.filter { isOnScreen($0.placement) }.compactMap(\.windowId))
                guard liveOnScreenIds.isSubset(of: cachedIds) else { return reject("newOnScreenWindow") }
                let cachedNilIds = cached.windows.filter { $0.windowId == nil }.count
                let liveOnScreenNilIds = header.windows.filter { $0.windowId == nil && isOnScreen($0.placement) }.count
                guard liveOnScreenNilIds <= cachedNilIds else { return reject("newUnidentifiedWindow") }
            } else {
                guard header.windows.count == cached.windows.count else { return reject("windowCountChanged") }
            }
            let cachedFocused = cached.windows.first(where: \.isFocused)
            let cachedMain = cached.windows.first(where: \.isMain)
            let primaryCached = cachedFocused ?? cachedMain ?? cached.windows.first
            if let fid = header.focusedWindowId {
                if let cfid = cachedFocused?.windowId {
                    guard fid == cfid else { return reject("focusChanged") }
                } else if let pwid = primaryCached?.windowId {
                    guard fid == pwid else { return reject("focusChanged") }
                }
            }
            if let mid = header.mainWindowId {
                if let cmid = cachedMain?.windowId {
                    guard mid == cmid else { return reject("mainChanged") }
                } else if let pwid = primaryCached?.windowId {
                    guard mid == pwid else { return reject("mainChanged") }
                }
            }
            let headerReportsFocus = header.focusedWindowId != nil || header.windows.contains(where: \.isFocused)
            let headerReportsMain = header.mainWindowId != nil || header.windows.contains(where: \.isMain)
            var usedNilIndices: Set<Int> = []
            for i in cached.windows.indices {
                let oldW = cached.windows[i]
                let liveEntry: WindowHeaderCheck.WindowEntry? = {
                    if let wid = oldW.windowId {
                        return header.windows.first(where: { $0.windowId == wid })
                    }
                    if i < header.windows.count, header.windows[i].windowId == nil, usedNilIndices.insert(i).inserted {
                        return header.windows[i]
                    }
                    if let idx = header.windows.indices.first(where: { header.windows[$0].windowId == nil && !usedNilIndices.contains($0) }) {
                        usedNilIndices.insert(idx)
                        return header.windows[idx]
                    }
                    return nil
                }()
                let isActiveWindow = oldW.isFocused || oldW.isMain || oldW.walked || oldW.ref == targetWindowRef
                if isActiveWindow {
                    guard let liveEntry else { return reject("missingWindow") }
                    guard isOnScreen(oldW.placement) == isOnScreen(liveEntry.placement) else { return reject("placementChanged") }
                    if headerReportsFocus {
                        if cachedFocused != nil {
                            guard liveEntry.isFocused == oldW.isFocused else { return reject("focusChanged") }
                        } else if liveEntry.isFocused {
                            guard oldW.ref == primaryCached?.ref else { return reject("focusChanged") }
                            updatedWindows[i].isFocused = true
                        }
                    }
                    if headerReportsMain {
                        if cachedMain != nil {
                            guard liveEntry.isMain == oldW.isMain else { return reject("mainChanged") }
                        } else if liveEntry.isMain {
                            guard oldW.ref == primaryCached?.ref else { return reject("mainChanged") }
                            updatedWindows[i].isMain = true
                        }
                    }
                    if let of = oldW.frame, let lf = liveEntry.frame {
                        if abs(lf.width - of.width) >= 1.0 || abs(lf.height - of.height) >= 1.0 { return reject("windowResized") }
                        let dx = lf.x - of.x, dy = lf.y - of.y
                        if abs(dx) >= 0.5 || abs(dy) >= 0.5 { deltas[oldW.ref] = (dx, dy) }
                        updatedWindows[i].frame = lf
                    } else if (oldW.frame == nil) != (liveEntry.frame == nil) {
                        return reject("frameAvailabilityChanged")
                    }
                } else if let liveEntry {
                    guard !liveEntry.isDialogOrSheet, !liveEntry.isFocused, !liveEntry.isMain else { return reject("secondaryWindowActive") }
                    if !isOnScreen(oldW.placement) && isOnScreen(liveEntry.placement) { return reject("secondaryWindowShown") }
                    if let lf = liveEntry.frame {
                        updatedWindows[i].frame = lf
                    }
                }
            }
        } else {
            if coordinate || structureInvalidated() { return reject("headerNil") }
            if Self.traceSnapshot { Diagnostics.write("snapshot header: headerNil, checking window list\n") }
            let listed: Snapshot
            do {
                listed = try await run.measure(\.observeMs) {
                    try await desktop.snapshot(app, options: SnapshotOptions(allWindows: true, maxElements: 0))
                }
            } catch {
                return reject("windowListFailed")
            }
            guard !listed.unanswered else { return reject("listedUnanswered") }
            guard !listed.truncated else { return reject("listedTruncated") }
            guard listed.windows.contains(where: \.walked) else { return reject("headerNil") }
            guard listed.windows.count == cached.windows.count else { return reject("windowCountChanged") }
            guard Resolver.blockingDialog(listed) == nil else { return reject("listedDialogOrSheet") }
            guard !structureInvalidated() else { return reject("structureInvalidated") }

            for i in cached.windows.indices {
                let oldW = cached.windows[i]
                let liveW = listed.windows.first(where: { w in
                    if let a = oldW.windowId, let b = w.windowId { return a == b }
                    return w.ref == oldW.ref
                })
                guard let liveW else { return reject("missingWindow") }
                if liveW.role == "AXSheet" || liveW.subrole == "AXDialog" || liveW.subrole == "AXSystemDialog" { return reject("listedDialogOrSheet") }
                guard liveW.role == oldW.role, liveW.subrole == oldW.subrole,
                      liveW.isFocused == oldW.isFocused, liveW.isMain == oldW.isMain,
                      liveW.placement == oldW.placement else { return reject("listedWindowChanged") }
                if let of = oldW.frame, let lf = liveW.frame {
                    if abs(lf.width - of.width) >= 1.0 || abs(lf.height - of.height) >= 1.0 { return reject("windowResized") }
                    let dx = lf.x - of.x, dy = lf.y - of.y
                    if abs(dx) >= 0.5 || abs(dy) >= 0.5 { deltas[oldW.ref] = (dx, dy) }
                    updatedWindows[i].frame = lf
                } else if (oldW.frame == nil) != (liveW.frame == nil) {
                    return reject("frameAvailabilityChanged")
                }
                updatedWindows[i].title = liveW.title
            }
        }

        var updatedElements = Self.translatedElements(cached.elements, deltas: deltas)
        var updatedFocusedRef = cached.focusedRef

        // Fence 2: Live action-specific verification.
        if let target = rawStep.target {
            if target.mark != nil || target.text != nil || Self.isVisualMarkRef(target.ref) {
                return reject("visualTarget")
            }
            if (target.point != nil || target.cursorOffset != nil || target.canvasTarget != nil),
               target.role == nil, target.label == nil, target.identifier == nil,
               target.scope == nil, target.fallbacks.isEmpty {
                // Pure coordinate, live-cursor, and canvas-frame targets depend only on live window geometry verified
                // by Fence 1 (plus `verifyCanvasBorder` inside `resolveCanvasTarget` for canvas targets).
            } else if target.relative != nil {
                // Window-relative targets (e.g. `draw w1@(0.2,0.3)`) only depend on live window geometry verified by Fence 1.
                guard let bound = try? Resolver.rebound(target, in: cached, planning: run.planningSnapshot),
                      let ref = bound.container.ref, bound.container.role == nil, bound.container.label == nil,
                      bound.container.identifier == nil, cached.window(ref) != nil else { return reject("relativeElement") }
            } else if let ref = target.ref, target.role == nil, target.label == nil, target.identifier == nil,
                      target.scope == nil, cached.window(ref) != nil {
                // Bare window ref (e.g. `draw w1 "..."`, `click w1`): Fence 1 already verified live window geometry,
                // focus/placement, and absence of dialogs/sheets.
            } else {
                // Resolve a concrete unique handle synchronously from `cached` (memoized per structurally unchanged snapshot).
                let cacheKey = target.description
                let handle: ElementHandle
                if let memo = run.targetHandleCache[cacheKey], memo.snapshotId == cached.id {
                    handle = memo.handle
                } else {
                    guard target.fallbacks.isEmpty, target.scope == nil else { return reject("scopedTarget") }
                    let resolvedRef: String?
                    if let ref = target.ref, target.role == nil, target.label == nil, target.identifier == nil {
                        if let planning = run.planningSnapshot, planning.id != cached.id, planning.element(ref) != nil,
                           let anchor = Resolver.anchor(ref, in: planning) {
                            resolvedRef = Resolver.locate(anchor, ref: ref, in: cached)
                        } else {
                            resolvedRef = cached.element(ref) != nil ? ref : nil
                        }
                    } else if target.role != nil || target.label != nil || target.identifier != nil {
                        let ranked = Resolver.candidates(for: target, in: cached)
                        if let best = ranked.first,
                           ranked.dropFirst().first.map({ best.score - $0.score >= Resolver.margin }) ?? true {
                            resolvedRef = best.element.ref
                        } else {
                            resolvedRef = nil
                        }
                    } else {
                        resolvedRef = nil
                    }
                    guard let resolvedRef else { return reject("unresolvedTarget") }
                    handle = ElementHandle(snapshotId: cached.id, ref: resolvedRef)
                }
                guard let idx = updatedElements.firstIndex(where: { $0.ref == handle.ref }) else { return reject("missingHandle") }
                let oldEl = updatedElements[idx]
                if rawStep.action == .set, ["AXPopUpButton", "AXMenuButton", "AXComboBox"].contains(oldEl.role) {
                    return reject("popupLifecycle")
                }
                guard let liveEl = await run.measure(\.observeMs, { await desktop.refresh(handle, app: app) }) else {
                    return reject("refreshFailed")
                }
                // Guard identity & SafetyGate: any role, subrole, or label change forces a full snapshot.
                guard liveEl.role == oldEl.role, liveEl.subrole == oldEl.subrole, liveEl.names == oldEl.names else {
                    return reject("identityChanged")
                }
                // Reused list rows/cells whose text changed since the cached walk must fall back to a full walk.
                if ["AXRow", "AXCell"].contains(liveEl.role), waits.contentChanged(app, since: run.snapshotMark),
                   liveEl.value != oldEl.value || liveEl.title != oldEl.title {
                    return reject("rowReused")
                }
                updatedElements[idx] = oldEl.refreshed(from: liveEl)
                run.targetHandleCache[cacheKey] = (cached.id, handle)
            }
        } else {
            // No-target steps (`key`, `keydown`, `keyup`, untargeted `type`/`paste`, `menu`, `scroll`, `wait`).
            // Catch #5: NEVER skip live `focusedElement` for `type`/`paste`/select-all/Return/Escape/Space/Backspace/Delete/Tab.
            let needsFocusCheck: Bool = {
                switch rawStep.action {
                case .type, .paste:
                    return true
                case .key, .keydown:
                    guard let c = rawStep.text.flatMap(KeyCombo.init(parsing:)) else { return true }
                    let k = c.key.lowercased()
                    if ["return", "enter", "keypadenter", "escape", "space", "backspace", "forward_delete", "delete", "tab"].contains(k) {
                        return true
                    }
                    if c.modifiers.contains(.command) && k == "a" { return true }
                    return waits.focusChanged(app, since: run.snapshotMark)
                default:
                    return waits.focusChanged(app, since: run.snapshotMark)
                }
            }()
            if needsFocusCheck {
                let liveFocused = await run.measure(\.observeMs) { await desktop.focusedElement(app) }
                if let lf = liveFocused {
                    let matchIdx: Int? = updatedElements.firstIndex(where: { $0.ref == lf.ref && $0.role == lf.role })
                        ?? updatedElements.firstIndex(where: { WaitHub.same($0, lf) || Self.sameField($0, lf) })
                    guard let matchIdx, updatedElements[matchIdx].role == lf.role else { return reject("focusChanged") }
                    for i in updatedElements.indices where updatedElements[i].focused && i != matchIdx {
                        updatedElements[i].focused = false
                    }
                    var merged = updatedElements[matchIdx].refreshed(from: lf)
                    merged.focused = true
                    updatedElements[matchIdx] = merged
                    updatedFocusedRef = merged.ref
                } else if [.type, .paste].contains(rawStep.action) || cached.focusedRef != nil {
                    return reject("focusMissing")
                }
            }
        }

        var updated = cached
        updated.windows = updatedWindows
        updated.elements = updatedElements
        updated.focusedRef = updatedFocusedRef
        run.snapshot = updated
        run.snapshotMark = waits.events(app)
        run.snapshotIsFullWalk = false
        run.snapshotFromWait = false
        run.stale = false
        run.titlesSeen.formUnion(updatedWindows.map(\.title))
        return updated
    }

}
