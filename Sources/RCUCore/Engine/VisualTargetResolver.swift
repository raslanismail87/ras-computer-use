import Foundation

extension TaskEngine {
    /// The window input must reach: the resolved element's window, or the window under a visual or point target.
    static func windowId(of resolved: ResolvedTarget?, in snap: Snapshot, target: Target? = nil, planning: Snapshot? = nil) -> UInt32? {
        if let id = resolved?.canvasFrame?.windowId { return id }
        if let id = resolved?.visualMark?.windowId { return id }
        if let w = resolved?.element?.windowRef { return snap.window(w)?.windowId }
        if let id = targetWindow(target, resolved: resolved, in: snap, planning: planning)?.windowId { return id }
        guard let p = resolved?.point else { return nil }
        // A hidden window can share the frame of the one shown (an app's template chooser behind its document).
        let containing = snap.windows.filter { $0.frame?.contains(p) == true }
        return (containing.first(where: \.isFocused) ?? containing.first(where: \.isMain) ?? containing.first)?.windowId
    }

    /// The window a target resolved without an element names: a bare window ref, or the container of a relative point
    /// (a window, or the element the point was placed in), found in `snap` the way the resolver found it.
    static func targetWindow(_ t: Target?, resolved: ResolvedTarget?, in snap: Snapshot, planning: Snapshot?) -> WindowInfo? {
        guard resolved?.element == nil, let t else { return nil }
        if t.relative == nil { return try? Resolver.window(t, in: snap, planning: planning) }
        if let base = (try? Resolver.rebound(t, in: snap, planning: planning))?.container, let ref = base.ref, base.role == nil, base.label == nil,
           let w = snap.window(ref) {
            return w
        }
        return (containerElement(resolved, in: snap)?.windowRef ?? resolved?.containerWindow).flatMap { snap.window($0) }
    }

    /// The element a relative point was placed in, when the resolver found one in `snap`.
    static func containerElement(_ resolved: ResolvedTarget?, in snap: Snapshot) -> UIElement? {
        guard resolved?.element == nil, let h = resolved?.handle, h.snapshotId == snap.id else { return nil }
        return snap.element(h.ref)
    }

    /// The frame a relative point's fractions were taken of: its container window or element, or what the resolver
    /// found by looking (drawn text, a visual mark).
    static func containerFrame(_ t: Target, resolved: ResolvedTarget?, in snap: Snapshot, planning: Snapshot?) -> ScreenRect? {
        if let base = (try? Resolver.rebound(t, in: snap, planning: planning))?.container, let ref = base.ref, base.role == nil, base.label == nil,
           let w = snap.window(ref) {
            return w.frame
        }
        return containerElement(resolved, in: snap)?.frame ?? resolved?.containerFrame
    }

    /// The smallest interactive element under a point, in the front-most window that contains it: what a click there operates.
    static func control(at p: ScreenPoint, in snap: Snapshot) -> UIElement? {
        func area(_ e: UIElement) -> Double { (e.frame?.width ?? 0) * (e.frame?.height ?? 0) }
        let hits = snap.elements.filter { $0.isInteractive && $0.frame?.contains(p) == true && area($0) > 0 }
        let window = snap.windows.first { $0.frame?.contains(p) == true }?.ref
        let inWindow = hits.filter { $0.windowRef == window }
        return (inWindow.isEmpty ? hits : inWindow).min { area($0) < area($1) }
    }

    /// True when `a` and `b` share an ancestor/descendant relationship in `snap` (not an unrelated sticky header/toolbar).
    static func isAncestorOrDescendant(_ a: UIElement, of b: UIElement, in snap: Snapshot) -> Bool {
        if a.ref == b.ref { return true }
        var seen = Set<String>([a.ref])
        var p = a.parentRef
        while let r = p, seen.insert(r).inserted {
            if r == b.ref { return true }
            p = snap.element(r)?.parentRef
        }
        seen = [b.ref]
        p = b.parentRef
        while let r = p, seen.insert(r).inserted {
            if r == a.ref { return true }
            p = snap.element(r)?.parentRef
        }
        return false
    }

    /// Verifies and resolves an anchored visual mark ref (`m#`) from `ShownStates` against the live window before dispatch:
    /// checks shown membership, window on screen, `!blockedBy`, window size (±2 pt), fast-path `isRegionUnchanged`, and
    /// fallback `windowRegion` crop asserting `VisualMark.ncc >= 0.85`.
    func resolveVisualMarkRef(_ target: Target, in snap: Snapshot, app: AppRef) async throws -> ResolvedTarget {
        guard let ref = target.ref else { throw ResolveError.notFound(target.description) }
        let mark: VisualMark? = shown.mark(ref, for: app) ?? {
            if case .visualMark(let m)? = target.anchor { return m }
            return nil
        }()
        guard let mark else {
            throw ResolveError.notFound("\(ref) (no visual mark \(ref) was shown for \(app.name); call look with overlay=\"marks\" first)")
        }
        guard let winId = mark.windowId,
              let win = snap.windows.first(where: { $0.windowId == winId }),
              win.placement != .hidden && win.placement != .otherSpace,
              let wf = win.frame, wf.width > 1, wf.height > 1 else {
            throw ResolveError.notFound("\(ref) (the window carrying \(ref) is no longer on screen)")
        }
        if let dialog = Resolver.blockingDialog(snap), dialog != win.ref {
            throw ResolveError.blocked("\(ref) is behind the dialog \(dialog), which takes input until it closes")
        }
        if snap.elements.contains(where: { $0.role == "AXSheet" && $0.windowRef == win.ref && !Resolver.isItsWindow($0, in: snap) }) {
            throw ResolveError.blocked("\(ref) shows a sheet, which takes input until it closes")
        }
        guard abs(wf.width - mark.windowFrame.width) <= 2 && abs(wf.height - mark.windowFrame.height) <= 2 else {
            throw ResolveError.notFound("\(ref) (window resized from \(Int(mark.windowFrame.width))x\(Int(mark.windowFrame.height)) to \(Int(wf.width))x\(Int(wf.height)); re-observe first)")
        }
        let nr = mark.normalizedRect
        let screenRect = ScreenRect(
            x: wf.x + nr.x * wf.width,
            y: wf.y + nr.y * wf.height,
            width: max(2, nr.width * wf.width),
            height: max(2, nr.height * wf.height)
        )
        let freshness = await desktop.regionFreshness(
            app: app, windowId: winId, normalizedRect: nr,
            sinceHostTime: mark.observedHostTime, epoch: mark.observedEpoch,
            streamInstanceId: mark.streamInstanceId
        )
        if freshness != .observedUnchanged {
            guard mark.signature != nil || !mark.patchHash.isEmpty else {
                throw ResolveError.notFound("\(ref) could not be verified visually (missing signature); re-observe first")
            }
            let padX = min(0.25, 4.0 / wf.width)
            let padY = min(0.25, 4.0 / wf.height)
            let nx0 = max(0.0, nr.x - padX)
            let ny0 = max(0.0, nr.y - padY)
            let nx1 = min(1.0, nr.x + nr.width + padX)
            let ny1 = min(1.0, nr.y + nr.height + padY)
            let paddedNorm = ScreenRect(x: nx0, y: ny0, width: max(0.001, nx1 - nx0), height: max(0.001, ny1 - ny0))
            let crop: CapturedImage
            do {
                crop = try await desktop.capture(.windowRegion(app, windowId: winId, normalizedRect: paddedNorm))
            } catch {
                throw ResolveError.notFound("\(ref) could not be captured for visual verification: \(error)")
            }
            let intersects = screenRect.intersection(crop.frame) != nil
            let sampleRect = intersects ? screenRect : crop.frame
            let border = intersects ? 4.0 : 0.0
            if let expectedSig = mark.signature {
                let liveSig = VisualSignature.sample(from: crop, rect: sampleRect, borderPt: border)
                let match = VisualSignature.compare(expectedSig, liveSig)
                guard match.matched else {
                    let detail = match.reason ?? String(format: "visual similarity %.2f < 0.85", match.lumaNCC)
                    throw ResolveError.notFound("\(ref) changed on screen (\(detail)); re-observe before acting")
                }
            } else {
                let livePatch = VisualMark.patch16x16(from: crop, rect: sampleRect, borderPt: border)
                let similarity = VisualMark.ncc(mark.patchHash, livePatch)
                guard similarity >= 0.85 else {
                    throw ResolveError.notFound("\(ref) changed on screen (visual similarity \(String(format: "%.2f", similarity)) < 0.85); re-observe before acting")
                }
            }
        }
        return ResolvedTarget(handle: nil, element: nil, frame: screenRect, point: screenRect.center,
                              via: "visual-mark", containerFrame: wf, containerWindow: win.ref, visualMark: mark)
    }

    /// Zero-key fallback when `grounder == nil` and a `mark"..."` or ambiguous selector needs visual disambiguation:
    /// runs local `desktop.visualScene`, registers returned `m#` marks in `ShownStates`, and formats an actionable note.
    func zeroKeyVisualFallbackNote(for app: AppRef, in snap: Snapshot) async -> String? {
        guard grounder == nil else { return nil }
        let focusedWin = snap.windows.first(where: \.isFocused) ?? snap.windows.first
        guard let scene = try? await desktop.visualScene(app, windowId: focusedWin?.windowId, normalizedRect: nil),
              !scene.marks.isEmpty else { return nil }
        let opts = shown.last(app)?.options ?? SnapshotOptions()
        shown.set(snap, refs: Set(scene.marks.map(\.ref)), marks: scene.marks, options: opts)
        let wRef = focusedWin?.ref ?? "w1"
        let listed = scene.marks.prefix(12).map { m -> String in
            let cx = String(format: "%.2f", m.normalizedRect.x + m.normalizedRect.width / 2)
            let cy = String(format: "%.2f", m.normalizedRect.y + m.normalizedRect.height / 2)
            let ocr = m.ocrText.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : " \"\($0)\"" } ?? ""
            return "\(m.ref)\(ocr) \(wRef)@(\(cx),\(cy))"
        }.joined(separator: ", ")
        let more = scene.marks.count > 12 ? " (+\(scene.marks.count - 12) more)" : ""
        return ". Local visual marks registered (no visual model key configured): \(listed)\(more); re-run targeting one of these m# refs"
    }

}
