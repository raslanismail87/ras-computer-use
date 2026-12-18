import Foundation

extension TaskEngine {
    /// Attempts a live-fenced, target-scoped refresh on top of `run.snapshot` instead of walking the full AX tree.
    /// Guarantees:
    /// - Requires `waits.isListening(app)` and zero structural AX notifications since the last full walk.
    /// - Fence 1 (`windowHeaderCheck`, falling back to `maxElements: 0`) verifies no dialogs/sheets, no new on-screen
    ///   windows, unchanged focused/main window identity, and unchanged sizes (±1 pt) & on-screen status for active,
    ///   walked, and targeted windows (tolerating inactive background focus absence and off-Space/hidden differences
    ///   on unwalked secondary windows).
    /// - Fence 2 live-verifies the concrete target via `desktop.refresh(handle)` (role, subrole, names, frame) or
    ///   live keyboard focus via `desktop.focusedElement(app)` (never skipped for `type`/`paste`/select-all/Return/
    ///   Escape/Space/Backspace/Delete/Tab).
    /// - Falls back immediately to a full `currentSnapshot(run)` on any mismatch or uncertainty.
    func targetScopedSnapshot(_ rawStep: Step, run: Run) async -> Snapshot? {
        let app = run.app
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
        guard run.stale, !run.lastStepMayOpenSheet, let cached = run.snapshot,
              !cached.truncated, !cached.unanswered, !cached.windows.isEmpty,
              waits.isListening(app),
              !structureInvalidated() else { return nil }
        // Never skip a full walk when a dialog/sheet is open or the step changes app/layout context.
        guard Resolver.blockingDialog(cached) == nil,
              !cached.elements.contains(where: { $0.role == "AXSheet" && !Resolver.isItsWindow($0, in: cached) }) else { return nil }
        switch rawStep.action {
        case .launch, .app, .activate, .openFile, .scrollTo, .conditional, .call, .escalate, .frame:
            return nil
        case .dclick where !run.explicit, .rclick where !run.explicit:
            // Non-explicit dclick/rclick may compare complete pre/post digests on uncertain receipt.
            return nil
        default:
            break
        }
        // Preserve exact pre-step `before` digests for steps carrying expectations (`showsEffect` / `showsNoChange`).
        if rawStep.expect != nil, waits.contentChanged(app, since: run.snapshotFullContentMark) {
            return nil
        }
        if rawStep.to != nil { return nil }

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
        if let header = await run.measure(\.observeMs, { await desktop.windowHeaderCheck(app) }) {
            guard !header.hasDialogOrSheet,
                  !header.windows.contains(where: \.isDialogOrSheet),
                  !structureInvalidated() else { return nil }
            let isOnScreen: (WindowPlacement?) -> Bool = { $0 == nil || $0 == .unlisted }
            let cachedIds = Set(cached.windows.compactMap(\.windowId))
            if !cachedIds.isEmpty {
                let liveOnScreenIds = Set(header.windows.filter { isOnScreen($0.placement) }.compactMap(\.windowId))
                guard liveOnScreenIds.isSubset(of: cachedIds) else { return nil }
                let cachedNilIds = cached.windows.filter { $0.windowId == nil }.count
                let liveOnScreenNilIds = header.windows.filter { $0.windowId == nil && isOnScreen($0.placement) }.count
                guard liveOnScreenNilIds <= cachedNilIds else { return nil }
            } else {
                guard header.windows.count == cached.windows.count else { return nil }
            }
            let cachedFocused = cached.windows.first(where: \.isFocused)
            let cachedMain = cached.windows.first(where: \.isMain)
            let primaryCached = cachedFocused ?? cachedMain ?? cached.windows.first
            if let fid = header.focusedWindowId {
                if let cfid = cachedFocused?.windowId {
                    guard fid == cfid else { return nil }
                } else if let pwid = primaryCached?.windowId {
                    guard fid == pwid else { return nil }
                }
            }
            if let mid = header.mainWindowId {
                if let cmid = cachedMain?.windowId {
                    guard mid == cmid else { return nil }
                } else if let pwid = primaryCached?.windowId {
                    guard mid == pwid else { return nil }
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
                    guard let liveEntry, !liveEntry.isDialogOrSheet,
                          isOnScreen(oldW.placement) == isOnScreen(liveEntry.placement) else { return nil }
                    if headerReportsFocus {
                        if cachedFocused != nil {
                            guard liveEntry.isFocused == oldW.isFocused else { return nil }
                        } else if liveEntry.isFocused {
                            guard oldW.ref == primaryCached?.ref else { return nil }
                            updatedWindows[i].isFocused = true
                        }
                    }
                    if headerReportsMain {
                        if cachedMain != nil {
                            guard liveEntry.isMain == oldW.isMain else { return nil }
                        } else if liveEntry.isMain {
                            guard oldW.ref == primaryCached?.ref else { return nil }
                            updatedWindows[i].isMain = true
                        }
                    }
                    if let of = oldW.frame, let lf = liveEntry.frame {
                        if abs(lf.width - of.width) >= 1.0 || abs(lf.height - of.height) >= 1.0 { return nil }
                        let dx = lf.x - of.x, dy = lf.y - of.y
                        if abs(dx) >= 0.5 || abs(dy) >= 0.5 { deltas[oldW.ref] = (dx, dy) }
                        updatedWindows[i].frame = lf
                    } else if (oldW.frame == nil) != (liveEntry.frame == nil) {
                        return nil
                    }
                } else if let liveEntry {
                    guard !liveEntry.isDialogOrSheet, !liveEntry.isFocused, !liveEntry.isMain else { return nil }
                    if !isOnScreen(oldW.placement) && isOnScreen(liveEntry.placement) { return nil }
                    if let lf = liveEntry.frame {
                        updatedWindows[i].frame = lf
                    }
                }
            }
        } else {
            let listed: Snapshot
            do {
                listed = try await run.measure(\.observeMs) {
                    try await desktop.snapshot(app, options: SnapshotOptions(allWindows: true, maxElements: 0))
                }
            } catch {
                return nil
            }
            guard !listed.truncated, !listed.unanswered,
                  listed.windows.count == cached.windows.count,
                  Resolver.blockingDialog(listed) == nil,
                  !structureInvalidated() else { return nil }

            for i in cached.windows.indices {
                let oldW = cached.windows[i]
                let liveW = listed.windows.first(where: { w in
                    if let a = oldW.windowId, let b = w.windowId { return a == b }
                    return w.ref == oldW.ref
                })
                guard let liveW else { return nil }
                if liveW.role == "AXSheet" || liveW.subrole == "AXDialog" || liveW.subrole == "AXSystemDialog" { return nil }
                guard liveW.role == oldW.role, liveW.subrole == oldW.subrole,
                      liveW.isFocused == oldW.isFocused, liveW.isMain == oldW.isMain,
                      liveW.placement == oldW.placement else { return nil }
                if let of = oldW.frame, let lf = liveW.frame {
                    if abs(lf.width - of.width) >= 1.0 || abs(lf.height - of.height) >= 1.0 { return nil }
                    let dx = lf.x - of.x, dy = lf.y - of.y
                    if abs(dx) >= 0.5 || abs(dy) >= 0.5 { deltas[oldW.ref] = (dx, dy) }
                    updatedWindows[i].frame = lf
                } else if (oldW.frame == nil) != (liveW.frame == nil) {
                    return nil
                }
                updatedWindows[i].title = liveW.title
            }
        }

        var updatedElements = cached.elements
        if !deltas.isEmpty {
            for i in updatedElements.indices {
                if let wref = updatedElements[i].windowRef, let d = deltas[wref], let f = updatedElements[i].frame {
                    updatedElements[i].frame = ScreenRect(x: f.x + d.dx, y: f.y + d.dy, width: f.width, height: f.height)
                }
            }
        }
        var updatedFocusedRef = cached.focusedRef

        // Fence 2: Live action-specific verification.
        if let target = rawStep.target {
            if target.mark != nil || target.text != nil || Self.isVisualMarkRef(target.ref) {
                return nil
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
                      bound.container.identifier == nil, cached.window(ref) != nil else { return nil }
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
                    guard target.fallbacks.isEmpty, target.scope == nil else { return nil }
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
                    guard let resolvedRef else { return nil }
                    handle = ElementHandle(snapshotId: cached.id, ref: resolvedRef)
                }
                guard let idx = updatedElements.firstIndex(where: { $0.ref == handle.ref }) else { return nil }
                let oldEl = updatedElements[idx]
                guard let liveEl = await run.measure(\.observeMs, { await desktop.refresh(handle, app: app) }) else {
                    return nil
                }
                // Guard identity & SafetyGate: any role, subrole, or label change forces a full snapshot.
                guard liveEl.role == oldEl.role, liveEl.subrole == oldEl.subrole, liveEl.names == oldEl.names else {
                    return nil
                }
                // Reused list rows/cells whose text changed since the cached walk must fall back to a full walk.
                if ["AXRow", "AXCell"].contains(liveEl.role), waits.contentChanged(app, since: run.snapshotMark),
                   liveEl.value != oldEl.value || liveEl.title != oldEl.title {
                    return nil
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
                    guard let matchIdx, updatedElements[matchIdx].role == lf.role else { return nil }
                    for i in updatedElements.indices where updatedElements[i].focused && i != matchIdx {
                        updatedElements[i].focused = false
                    }
                    var merged = updatedElements[matchIdx].refreshed(from: lf)
                    merged.focused = true
                    updatedElements[matchIdx] = merged
                    updatedFocusedRef = merged.ref
                } else if [.type, .paste].contains(rawStep.action) || cached.focusedRef != nil {
                    return nil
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
