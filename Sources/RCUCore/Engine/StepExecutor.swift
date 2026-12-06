import Foundation

extension TaskEngine {
    static let needsTarget: Set<StepAction> = [.press, .click, .dclick, .rclick, .focus, .hover, .drag, .set, .draw, .scrollTo, .read]

    static func guessedLabel(_ step: Step, reason: String) -> Bool {
        guard let t = step.target, t.ref == nil, t.mark == nil, t.label != nil else { return false }
        return reason.hasPrefix("no element matches")
    }

    /// A dialog that blocks the window behind it also disables the app's menu commands: that, not a missing selection, is
    /// why a command is unavailable then.
    static func blockedMenuReason(_ path: [String], in snap: Snapshot?) -> String? {
        guard let snap, let ref = Resolver.blockingDialog(snap), let dialog = snap.window(ref) else { return nil }
        let name = dialog.title.isEmpty ? "a dialog" : "the dialog \"\(dialog.title)\""
        return "menu command \(path.joined(separator: " › ")) is unavailable while \(name) is open: it blocks the window behind it "
            + "and the app's menus, so finish or close it first"
    }

    static func picksGoalColour(_ r: ResolvedTarget?, _ run: Run) -> Bool {
        r?.element?.role == "AXColorWell" && goalColour(run.request.goal) != nil
    }

    /// The one exact colour a goal names ("#FF0000"); nil for none or several.
    static func goalColour(_ goal: String) -> (r: Int, g: Int, b: Int)? {
        let hexes = Set(PlanScore.colours(goal).map { $0.uppercased() })
        return hexes.count == 1 ? ColourSample.parse(hexes.first!) : nil
    }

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

    /// The strokes of a `draw` step on screen, and how they are to be delivered. They fill the target itself (for a
    /// point inside a container, that container), and every point stays inside it: a stroke never reaches a
    /// neighbouring control.
    static func drawing(_ step: Step, resolved: ResolvedTarget?, in snap: Snapshot?, planning: Snapshot? = nil) throws -> (strokes: [Stroke], options: StrokeGeometry.Options) {
        var area = resolved?.frame ?? resolved?.element?.frame
        if let t = step.target, t.relative != nil {
            // The resolver's frame for a point is the small area sampled around it, not the container.
            area = snap.flatMap { containerFrame(t, resolved: resolved, in: $0, planning: planning) }
            guard area != nil else { throw DesktopError.failed("draw at a point needs a container the executor can read (an element or a window)") }
        }
        guard let frame = area, !frame.isEmpty else {
            throw DesktopError.failed("draw needs a target with a frame (an element or a window)")
        }
        var options: StrokeGeometry.Options
        let strokes: [Stroke]
        do {
            options = try StrokeGeometry.options(step.options ?? [:])
            if step.target?.canvasTarget == .frame, step.options?["box"] == nil, let cf = resolved?.canvasFrame {
                options.viewBox = cf.defaultViewBox
            }
            if step.options?["speed"] == nil {
                options.straightStrideMultiplier = StrokeGeometry.fastStraightStrideMultiplier
            }
            let rawData = (step.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if StrokeBank.isStrokeToken(rawData) {
                guard let decomposed = StrokeBank.shared.resolve(rawData) else {
                    throw DesktopError.failed("stroke bank reference '\(rawData)' was not found (run decompose_image first or check the slice range)")
                }
                guard !decomposed.isEmpty else {
                    throw DesktopError.failed("stroke bank reference '\(rawData)' holds no strokes")
                }
                let refId = String(rawData.dropFirst().prefix(while: { $0 != ":" }))
                let ref = StrokeBank.shared.get(refId)
                let refBox: ScreenRect? = {
                    if let explicit = options.viewBox, step.options?["box"] != nil { return explicit }
                    if let ref, ref.width > 0, ref.height > 0 {
                        return ScreenRect(x: 0, y: 0, width: Double(ref.width), height: Double(ref.height))
                    }
                    return nil
                }()
                let defaultPressure: Double? = {
                    if case .constant(let p) = options.pressure { return p }
                    return nil
                }()
                let validDecomposed = decomposed.filter { $0.points.count >= 2 }
                let baseStrokes = CurveFitter.toStrokes(
                    validDecomposed,
                    in: frame,
                    viewBox: refBox,
                    preserveAspect: !options.stretch && refBox != nil,
                    defaultPressure: defaultPressure,
                    dwellEndTicks: options.dwellEndTicks ?? 0
                )
                if options.fill != nil || StrokeBank.isLayerFillToken(rawData) {
                    let rawFill = options.fill ?? 10.0
                    let scale: Double = {
                        guard let vb = refBox, vb.width > 0, vb.height > 0 else { return 1.0 }
                        return options.stretch
                            ? 0.5 * (frame.width / vb.width + frame.height / vb.height)
                            : min(frame.width / vb.width, frame.height / vb.height)
                    }()
                    var rings: [[ScreenPoint]] = []
                    var openList: [Stroke] = []
                    for (idx, s) in baseStrokes.enumerated() {
                        let isClosed = (idx < validDecomposed.count && validDecomposed[idx].closed)
                            || (s.points.count >= 4 && s.points.first!.distance(to: s.points.last!) <= 3.0)
                        if isClosed, s.points.count >= 3 {
                            rings.append(s.points)
                        } else {
                            openList.append(s)
                        }
                    }
                    strokes = try StrokeGeometry.filledStrokes(
                        rings: rings,
                        brushDiameter: max(1.0, rawFill * scale),
                        openStrokes: openList,
                        options: options
                    )
                } else {
                    strokes = baseStrokes
                }
            } else {
                strokes = try StrokeGeometry.strokes(step.text ?? "", in: frame, options: options)
            }
        } catch {
            throw DesktopError.failed("draw: \(error)")
        }
        guard strokes.contains(where: { !$0.points.isEmpty }) else { throw DesktopError.failed("the path data holds no stroke") }
        let inside = frame.insetBy(min(1, min(frame.width, frame.height) / 4))
        let clamped = strokes.filter { !$0.points.isEmpty }.map { s -> Stroke in
            var s = s
            s.points = s.points.map { ScreenPoint(x: min(max($0.x, inside.minX), inside.maxX), y: min(max($0.y, inside.minY), inside.maxY)) }
            return s
        }
        return (clamped, options)
    }

    /// What an action operates, independent of transport: the resolved element, or the control under a mark, OCR hit or
    /// point; for Return, the dialog it would confirm. Wires `VisualMark` OCR + enclosing panel context into `ActionIntent`.
    static func intent(of step: Step, resolved: ResolvedTarget?, destination: ResolvedTarget?, in snap: Snapshot, app: AppRef,
                       held: [KeyCombo] = [], planning: Snapshot? = nil) -> SafetyGate.ActionIntent {
        var names = resolved?.element?.names ?? []
        var descriptions: [String] = []
        var element = resolved?.element
        if element == nil, let p = resolved?.point {
            element = control(at: p, in: snap)
            names += element?.names ?? []
            if let t = step.target { descriptions += [t.mark, t.text, t.label].compactMap { $0 } }
        }
        if step.action == .drag {
            names += destination?.element?.names ?? destination.flatMap { control(at: $0.point, in: snap) }?.names ?? []
            if let t = step.to { descriptions += [t.mark, t.text, t.label].compactMap { $0 } }
        }
        // A stroke that starts on a control presses it: what lies under each stroke's first point is what the drawing
        // may act on (a canvas has nothing there).
        if step.action == .draw, let strokes = try? drawing(step, resolved: resolved, in: snap, planning: planning).strokes {
            for start in strokes.prefix(64).compactMap(\.points.first) {
                if let under = control(at: start, in: snap), under.ref != resolved?.element?.ref { names += under.names }
            }
        }
        // A key goes to the window in front; so does a line break in typed text, which is Return there.
        let keyLike = [.key, .keydown].contains(step.action) || step.action == .type && step.text?.contains(where: \.isNewline) == true
        // Text without a target goes to the field that has the keyboard: its window is the one the step acts in.
        let textLike = [.type, .paste, .set].contains(step.action)
        let windowRef = element?.windowRef ?? resolved?.containerWindow
            ?? (keyLike || textLike ? (focusedElement(snap)?.windowRef ?? snap.windows.first(where: \.isFocused)?.ref) : nil)
        let dialog = windowRef.flatMap { dialogContext($0, in: snap) }
        let focused = focusedElement(snap)
        let besideSearch = windowRef.map { w in snap.elements.contains { $0.windowRef == w && isSearchField($0) } } ?? false
        // A modifier held by an earlier `keydown` is part of whatever key this step presses.
        var heldModifiers: [Modifier] = []
        for combo in held {
            for m in combo.modifiers + [Self.modifier(named: combo.key)].compactMap({ $0 }) where !heldModifiers.contains(m) { heldModifiers.append(m) }
        }
        return SafetyGate.ActionIntent(step: step, app: app, targetNames: names, targetDescriptions: descriptions,
                                       dialogText: dialog?.text, dialogButtons: dialog?.buttons ?? [], inDialog: dialog != nil,
                                       returnInsertsText: focused?.role == "AXTextArea", besideSearchField: besideSearch,
                                       heldModifiers: heldModifiers, targetRole: element?.role,
                                       visualMark: resolved?.visualMark)
    }

    /// The text and buttons of `window` when it is a dialog or carries a sheet.
    static func dialogContext(_ window: String, in snap: Snapshot) -> (text: String, buttons: [String])? {
        guard let w = snap.window(window), w.subrole == "AXDialog" || w.subrole == "AXSystemDialog" || w.role == "AXSheet"
                || snap.elements.contains(where: { $0.windowRef == window && $0.role == "AXSheet" }) || Resolver.blockingDialog(snap) == window
        else { return nil }
        // A window carrying a sheet: the sheet is the dialog, not the panels behind it (a list's Remove button).
        let behind = Resolver.blockedBySheet(snap)
        let inside = snap.elements.filter { $0.windowRef == window && !behind.contains($0.ref) }
        let text = inside.filter { $0.role == "AXStaticText" }.compactMap { $0.value ?? $0.title }.joined(separator: " ")
        return (text, inside.filter { $0.role == "AXButton" }.compactMap(\.label))
    }

    /// Whether a window can skip `.raise` before pointer input: sole window, already focused, or no sibling window overlaps it.
    static func canElideRaise(windowRef: String, in snap: Snapshot) -> Bool {
        if snap.windows.count <= 1 { return true }
        guard let target = snap.window(windowRef) else { return false }
        if target.isFocused { return true }
        guard let tf = target.frame, !tf.isEmpty else { return false }
        return !snap.windows.contains { other in
            other.ref != target.ref && other.placement != .hidden && other.placement != .otherSpace && (other.frame?.intersection(tf) != nil)
        }
    }

    /// A click on a list row whose toolkit hides selection must move the highlight onto that row (Qt reports no
    /// selection, and a later command would act on the previous row). One more click, then the step fails.
    private func confirmRow(_ r: ResolvedTarget?, run: Run, click: () async throws -> Void) async throws {
        guard let el = r?.element, let snap = run.snapshot, snap.id == r?.handle?.snapshotId else { return }
        switch try await VerifiedOps.confirmRowSelected(el, in: snap, app: run.app, desktop: desktop, reclick: click) {
        case .confirmed: run.confirmedRow = el.ref
        case .unreadable: return
        case .notSelected: throw DesktopError.failed("\(el.title ?? "the row") did not become the selected row")
        }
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
        let unchanged = await desktop.isRegionUnchanged(
            app: app, windowId: winId, normalizedRect: nr,
            sinceHostTime: mark.observedHostTime, epoch: mark.observedEpoch
        )
        if !unchanged {
            guard !mark.patchHash.isEmpty else {
                throw ResolveError.notFound("\(ref) could not be verified visually (missing patch hash); re-observe first")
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
            let livePatch = VisualMark.patch16x16(from: crop, rect: sampleRect, borderPt: intersects ? 4 : 0)
            let similarity = VisualMark.ncc(mark.patchHash, livePatch)
            guard similarity >= 0.85 else {
                throw ResolveError.notFound("\(ref) changed on screen (visual similarity \(String(format: "%.2f", similarity)) < 0.85); re-observe before acting")
            }
        }
        return ResolvedTarget(handle: nil, element: nil, frame: screenRect, point: screenRect.center,
                              via: "visual-mark", containerFrame: wf, containerWindow: win.ref, visualMark: mark)
    }

    /// Live-guarded resolution of a native canvas target (`canvas`, `canvas@(u,v)`, `r#`, `r#@seed`):
    /// verifies active `CanvasFrame`, `windowId`, `windowFrame` (±2 pt), no covering modal/sheet,
    /// AND `await desktop.verifyCanvasBorder(...)`. Fails fast with an actionable refresh error if stale.
    func resolveCanvasTarget(_ target: Target, in snap: Snapshot, app: AppRef, run: Run) async throws -> ResolvedTarget {
        guard let canvas = run.activeCanvas ?? shown.canvas(for: app) else {
            throw ResolveError.notFound("\(target.description) (no active canvas frame for \(app.name); re-run look(overlay: \"canvas\") or bind via frame canvas = w1@(x,y,w,h))")
        }
        let resolved = try Resolver.resolveCanvasTarget(target, canvas: canvas, in: snap)
        let borderValid = await desktop.verifyCanvasBorder(windowId: canvas.windowId, frame: canvas)
        guard borderValid else {
            throw ResolveError.notFound(Resolver.staleCanvasMessage)
        }
        return resolved
    }

    /// Zero-key fallback when `grounder == nil` and a `mark"..."` or ambiguous selector needs visual disambiguation:
    /// runs local `desktop.visualScene`, registers returned `m#` marks in `ShownStates`, and formats an actionable note.
    private func zeroKeyVisualFallbackNote(for app: AppRef, in snap: Snapshot) async -> String? {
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

    /// Reveals an off-viewport element inside an `AXScrollArea` (`scroll_to` or auto-`scroll_into_view`):
    /// runs `settleInput`, invokes `PrimitiveAction.scrollToVisible`, falls back to bounded event-driven wheel scrolls
    /// (`waits.quiet` before `desktop.refresh`), and verifies via `freshSnapshot` that no sticky header/toolbar
    /// occludes the revealed point (applying 1 centering nudge if clipped, else throwing an honest failure).
    func revealInScrollArea(_ resolved: ResolvedTarget, explicitContainer: UIElement? = nil, app: AppRef,
                            window: UInt32?, preference: DeliveryPreference, run: Run) async throws -> ResolvedTarget {
        guard let el = resolved.element, let snap0 = run.snapshot else { return resolved }
        let scrollArea = explicitContainer ?? resolved.scrollContainer
        guard let scrollArea, let areaFrame = scrollArea.frame, !areaFrame.isEmpty else {
            throw DesktopError.failed("\(el.ref) \(el.role) lies outside the visible part of its window (scrolled out of view) and has no enclosing scroll area: scroll it into view first")
        }
        let fp = Resolver.fingerprint(of: el, in: snap0)
        await settleInput(run)

        // 1. Native AXScrollToVisible first.
        if let h = resolved.handle {
            let mark = waits.events(app)
            _ = try? await desktop.perform(.scrollToVisible(h), on: app, preference: preference, window: window)
            _ = await run.measure(\.waitMs) {
                await waits.quiet(app, since: mark, quietMs: 40, minMs: 15, firstEventMs: 120, maxMs: 250)
            }
        }

        // Check via refresh if native scrollToVisible already brought it into the clip rect.
        let winFrame = el.windowRef.flatMap { snap0.window($0)?.frame }
        let clip = winFrame.flatMap { $0.intersection(areaFrame) } ?? areaFrame
        func isClippedInside(_ f: ScreenRect?) -> Bool {
            guard let f, !f.isEmpty, let v = f.intersection(clip) else { return false }
            return v.width >= 2 && v.height >= 2
        }
        var currentFrame = resolved.handle.flatMap { _ in el.frame }
        if let h = resolved.handle, let refreshed = await desktop.refresh(h, app: app) {
            currentFrame = refreshed.frame
        }

        // 2. Bounded event-driven wheel scroll fallback (max 4 iterations) if still outside clip rect.
        let scrollPoint = winFrame.flatMap { areaFrame.intersection($0)?.center } ?? areaFrame.center
        if !isClippedInside(currentFrame) {
            for _ in 0..<4 {
                try OperationContext.checkLive()
                guard let f = currentFrame else { break }
                let dyDelta: Double = f.center.y > clip.maxY ? -min(6.0, max(2.0, (f.center.y - clip.center.y) / 60.0))
                    : f.center.y < clip.minY ? min(6.0, max(2.0, (clip.center.y - f.center.y) / 60.0)) : 0
                let dxDelta: Double = f.center.x > clip.maxX ? -min(6.0, max(2.0, (f.center.x - clip.center.x) / 60.0))
                    : f.center.x < clip.minX ? min(6.0, max(2.0, (clip.center.x - f.center.x) / 60.0)) : 0
                if dyDelta == 0 && dxDelta == 0 { break }
                let mark = waits.events(app)
                _ = try await desktop.perform(.scroll(scrollPoint, dx: dxDelta * 40, dy: dyDelta * 40), on: app, preference: preference, window: window)
                _ = await run.measure(\.waitMs) {
                    await waits.quiet(app, since: mark, quietMs: 40, minMs: 15, firstEventMs: 150, maxMs: 300)
                }
                guard let h = resolved.handle, let refreshed = await desktop.refresh(h, app: app) else { break }
                if refreshed.frame == currentFrame { break }
                currentFrame = refreshed.frame
                if isClippedInside(currentFrame) { break }
            }
        }

        // 3. Verify against a freshSnapshot (catching sticky headers/toolbars), with 1 centering nudge if occluded.
        func verifyNow() async throws -> (resolved: ResolvedTarget, occluded: Bool, snap: Snapshot) {
            let verifySnap = try await freshSnapshot(run)
            guard let live = Resolver.find(fp, in: verifySnap) ?? verifySnap.element(el.ref) else {
                throw DesktopError.elementGone("\(el.ref) \(el.role) disappeared while scrolling into view")
            }
            let r = Resolver.resolved(live, verifySnap, via: resolved.via)
            let hit = Self.control(at: r.point, in: verifySnap)
            let occluded = hit != nil && !Self.isAncestorOrDescendant(hit!, of: live, in: verifySnap)
            return (r, occluded, verifySnap)
        }

        var check = try await verifyNow()
        if check.resolved.outsideWindow || check.occluded {
            // One centering nudge toward the middle of the scroll viewport to clear sticky headers/toolbars.
            if let f = check.resolved.frame {
                let offsetY = clip.center.y - f.center.y
                let nudgeY = max(-5.0, min(5.0, offsetY / 50.0))
                if abs(nudgeY) >= 0.5 {
                    let mark = waits.events(app)
                    _ = try? await desktop.perform(.scroll(scrollPoint, dx: 0, dy: nudgeY * 40), on: app, preference: preference, window: window)
                    _ = await run.measure(\.waitMs) {
                        await waits.quiet(app, since: mark, quietMs: 40, minMs: 15, firstEventMs: 150, maxMs: 300)
                    }
                    check = try await verifyNow()
                }
            }
        }
        guard !check.resolved.outsideWindow && !check.occluded else {
            throw DesktopError.failed("\(el.ref) \(el.role) could not be scrolled into clear view (still clipped or covered by a header/toolbar)")
        }
        return check.resolved
    }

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
    private func targetScopedSnapshot(_ rawStep: Step, run: Run) async -> Snapshot? {
        let app = run.app
        // Bypass `.elementDestroyed` (e.g. Finder outline/list arrow navigation recycling ephemeral rows/previews)
        // when no window/sheet/menu structural event occurred, strictly for untargeted `actsOnFocus` keys without
        // expectations or bare-ref targets verified live via `desktop.refresh(handle)` below.
        let toleratesElementDestroyed: Bool = {
            if rawStep.target == nil && rawStep.expect == nil && Self.actsOnFocus(rawStep) { return true }
            if let t = rawStep.target, t.ref != nil, t.role == nil, t.label == nil, t.identifier == nil,
               t.mark == nil, t.text == nil, t.point == nil, t.scope == nil, t.fallbacks.isEmpty,
               !Self.isVisualMarkRef(t.ref) {
                return true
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
            if target.mark != nil || target.text != nil || target.point != nil || target.canvasTarget != nil || Self.isVisualMarkRef(target.ref) {
                return nil
            }
            if target.relative != nil {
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

    /// Reads and caches the app's top-level menu bar titles for the current structural epoch (~1 ms via 1-IPC default).
    private func topLevelMenuTitles(for app: AppRef, run: Run) async -> [String] {
        let smark = waits.structuralEvents(app)
        if let c = run.cachedTopLevelMenus, c.pid == app.pid, c.structuralMark == smark {
            return c.titles
        }
        let titles = (try? await desktop.menuTopLevelTitles(app)) ?? []
        if !titles.isEmpty { run.cachedTopLevelMenus = (app.pid, smark, titles) }
        return titles
    }

    /// Reads and caches the full menu index for `cmd`/`ctrl` shortcut gating during the current structural epoch.
    private func cachedMenuCommands(for app: AppRef, run: Run) async -> [MenuCommand] {
        let smark = waits.structuralEvents(app)
        if let c = run.cachedMenuIndex, c.pid == app.pid, c.structuralMark == smark {
            return c.commands
        }
        let commands = (try? await desktop.menuIndex(app)) ?? []
        if !commands.isEmpty { run.cachedMenuIndex = (app.pid, smark, commands) }
        return commands
    }

    func perform(_ rawStep: Step, run: Run, preference: DeliveryPreference, key: Int, hasFollowingBarrier: Bool = false) async -> StepOutcome {
        if waits.activeCanvas == nil {
            waits.activeCanvas = { [shown] a in shown.canvas(for: a) }
        }
        if run.activeCanvas == nil {
            run.activeCanvas = shown.canvas(for: run.app)
        }
        run.stepBackgroundKinds = []
        run.stepEffectShown = false
        run.lastResolvedLabel = nil
        let t0 = DispatchTime.now()
        var resolved: ResolvedTarget?
        var destination: ResolvedTarget?
        var snap: Snapshot

        // Multi-app context switch (`app "Name"`): settles the old app, forbids held keys, resolves and switches `run.app`.
        if rawStep.action == .app {
            let name = (rawStep.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            func rec(_ outcome: String, _ mode: DeliveryMode?) {
                run.records.append(StepRecord(id: rawStep.id, description: PlanDSL_describe(rawStep), outcome: outcome, mode: mode, resolvedVia: nil, ms: ms(t0)))
            }
            guard !name.isEmpty else {
                rec("action failed: app step requires an app name", nil)
                return .failure("app step requires an app name", retryForeground: false)
            }
            if let d = safety.classify(SafetyGate.ActionIntent(step: rawStep, app: run.app)), !d.isLifted(by: run.request.allow) {
                rec(d.refused ? "refused: \(d.reason)" : "gated (\(d.risk.rawValue))", nil)
                return .gated(d)
            }
            guard (run.target?.held ?? []).isEmpty else {
                rec("refused: cannot switch app while keys are held down", nil)
                return .failure("cannot switch app while keys are held down; release held keys first", retryForeground: false)
            }
            await settleInput(run)
            await desktop.settle(run.app)
            let nextApp: AppRef
            do {
                nextApp = try await desktop.resolveApp(name)
            } catch {
                rec("action failed: \(error)", nil)
                return .failure("could not switch to app \"\(name)\": \(error)", retryForeground: false)
            }
            if safety.isDenied(nextApp) {
                let d = SafetyGate.Decision(risk: .system, reason: "\(nextApp.name) is on the deny list; drive it through the host's own tools", refused: true)
                rec("refused: \(d.reason)", nil)
                return .gated(d)
            }
            run.app = nextApp
            if !run.touchedApps.contains(where: { $0.pid == nextApp.pid }) { run.touchedApps.append(nextApp) }
            run.target?.noteTouched(nextApp)
            run.target?.app = nextApp
            await waits.listen(nextApp)
            let recShown = shown.last(nextApp)
            run.target?.recordShownBefore(recShown, for: nextApp)
            run.activeCanvas = recShown?.canvas
            run.planningSnapshot = recShown?.snapshot
            run.snapshot = nil
            run.stale = true
            run.snapshotIsFullWalk = false
            run.targetHandleCache.removeAll(keepingCapacity: true)
            run.pendingInput = false
            run.pendingInputWasBurst = false
            run.lastActionMode = nil
            run.lastActionVerified = false
            run.lastActionEffectApplied = false
            run.lastStepMayOpenSheet = false
            run.typingTarget = nil
            run.replacing = nil
            run.replacingHandle = nil
            clearExplicitCoordClick(for: run)
            run.lastActionEventMark = waits.events(nextApp)
            run.target?.noteLastAction(mark: run.lastActionEventMark, inputPending: false, mode: nil, verified: false, app: nextApp)
            if let e = rawStep.expect {
                let o = await run.measureWait {
                    await waits.wait(e, app: nextApp, timeoutMs: min(rawStep.timeoutMs ?? 3000, max(200, run.remainingMs)),
                                     allowSessionWrittenFiles: run.explicit)
                }
                if !o.satisfied {
                    let detail = o.detail ?? "\(e) not met"
                    rec("unverified: \(detail)", nil)
                    return .failure("switched to \(nextApp.name), but \(detail)", retryForeground: false)
                }
            }
            rec("ok", nil)
            return .success
        }

        // A step that names no element acts on whatever has focus. While the app has reported nothing since the last
        // look, that look still stands and the tree is not walked again; keys that confirm or delete always look first.
        // Otherwise, try an event-fenced target-scoped live refresh (~1–3 ms) before falling back to a full AX walk.
        if Self.actsOnFocus(rawStep), let last = run.snapshot, waits.events(run.app) == run.snapshotMark {
            snap = last
        } else if let scoped = await targetScopedSnapshot(rawStep, run: run) {
            snap = scoped
        } else {
            do { snap = try await currentSnapshot(run) } catch { return .failure("observation failed: \(error)", retryForeground: false) }
        }
        let app = run.app

        // For multi-app explicit runs with `refsNeedObservation`, verify any refs used after an `.app` switch belong to this app.
        if run.explicit, run.request.refsNeedObservation, run.touchedApps.count > 1 {
            let stepRefs = Self.bareRefs(Program(steps: [rawStep]))
            if !stepRefs.isEmpty {
                guard let appShown = shown.last(app) else {
                    run.target?.showWhole = true
                    run.records.append(StepRecord(id: rawStep.id, description: PlanDSL_describe(rawStep), outcome: "refused: app not observed", mode: nil, resolvedVia: nil, ms: ms(t0)))
                    return .failure("the step names \(stepRefs[0]), but \(app.name) has not been looked at in this session; look first or name the target by role and label", retryForeground: false)
                }
                if let unseen = stepRefs.first(where: { !appShown.refs.contains($0) }) {
                    run.target?.showWhole = true
                    run.records.append(StepRecord(id: rawStep.id, description: PlanDSL_describe(rawStep), outcome: "refused: unseen ref \(unseen)", mode: nil, resolvedVia: nil, ms: ms(t0)))
                    return .failure("the step names \(unseen), which no observation of \(app.name) in this session has shown you", retryForeground: false)
                }
            }
        }

        // Single-pass literal substitution of tainted variables captured via `read` (safe sinks only).
        var step: Step
        do {
            step = try Self.applyingTainted(rawStep, tainted: run.taintedVars, inPanel: Self.panelInFront(snap))
            if !run.taintedVars.isEmpty, let expect = step.expect {
                func subColor(_ c: Condition) -> Condition {
                    switch c {
                    case .colorIs(let t, let spec): return .colorIs(t, Program.substituteTainted(spec, run.taintedVars))
                    case .regionColor(let t, let spec): return .regionColor(t, Program.substituteTainted(spec, run.taintedVars))
                    case .all(let cs): return .all(cs.map(subColor))
                    case .any(let cs): return .any(cs.map(subColor))
                    case .not(let inner): return .not(subColor(inner))
                    default: return c
                    }
                }
                step.expect = subColor(expect)
            }
        } catch {
            run.records.append(StepRecord(id: rawStep.id, description: PlanDSL_describe(rawStep), outcome: "refused: \(error)", mode: nil, resolvedVia: nil, ms: ms(t0)))
            return .failure("\(error)", retryForeground: false)
        }

        var healAuditNote: String?
        func record(_ outcome: String, _ mode: DeliveryMode?) {
            let finalOutcome = healAuditNote.map { "\(outcome) (\($0))" } ?? outcome
            run.records.append(StepRecord(id: step.id, description: PlanDSL_describe(step), outcome: finalOutcome, mode: mode,
                                          resolvedVia: resolved?.via, ms: ms(t0)))
            run.comparables[run.records.count - 1] = Self.comparable(step, target: actedOn(step.target, resolved), destination: actedOn(step.to, destination))
        }
        /// What a step's target resolved to on the screen it acted on.
        func actedOn(_ t: Target?, _ r: ResolvedTarget?) -> String? {
            guard let t, let r else { return nil }
            if let el = r.element ?? r.handle.flatMap({ snap.element($0.ref) }) { return Self.identity(el, in: snap) }
            return (try? Resolver.window(t, in: snap, planning: run.planningSnapshot)).map(Self.identity)
        }

        // Bind targets late, against the live UI.
        // Selecting text in "the text area" means the one that shows that text (a document's body, not its header fields).
        if step.action == .select, let target = step.target, target.ref == nil, target.label == nil, target.mark == nil, target.scope == nil,
           let text = step.text, let el = WaitHub.styleSubject(target, text: text, snap),
           Resolver.fold(el.value ?? "").contains(Resolver.fold(text)) {
            resolved = Resolver.resolved(el, snap, via: "text")
        } else if [.press, .click].contains(step.action), let target = step.target, target.ref == nil, target.mark == nil, target.scope == nil,
                  let label = target.label, UIWords.confirms(label), let ok = SystemDialogs.panelConfirmButton(in: snap) {
            // "Save" in a file panel is its default button, whatever the app labels it ("Exportieren", "Sichern").
            resolved = Resolver.resolved(ok, snap, via: "panel button")
        } else if let target = step.target, Self.needsTarget.contains(step.action) || [.type, .select, .scroll, .paste].contains(step.action) {
            do {
                if target.canvasTarget != nil, target.role == nil, target.label == nil, target.identifier == nil, target.scope == nil {
                    resolved = try await resolveCanvasTarget(target, in: snap, app: app, run: run)
                } else if Self.isVisualMarkRef(target.ref), target.role == nil, target.label == nil, target.identifier == nil, target.scope == nil {
                    resolved = try await resolveVisualMarkRef(target, in: snap, app: app)
                } else {
                    let ((r, usage), own) = try await run.span {
                        try await resolver.resolve(target, in: snap, planning: run.planningSnapshot, fingerprint: run.fingerprints[key],
                                                   app: app, allowAmbiguityJudge: !run.explicit)
                    }
                    run.attributeVisual(own, usage, rest: nil)
                    resolved = r
                    // A point inside an element is remembered by that element (its container).
                    if let el = r.element ?? r.handle.flatMap({ snap.element($0.ref) }) { run.fingerprints[key] = Resolver.fingerprint(of: el, in: snap) }
                }
            } catch {
                let isMarkRef = Self.isVisualMarkRef(target.ref) && target.role == nil && target.label == nil && target.identifier == nil && target.scope == nil
                let isCanvasRef = target.canvasTarget != nil && target.role == nil && target.label == nil && target.identifier == nil && target.scope == nil
                // Only retry snapshot/walk/settle on `.notFound`; fail fast (<1 ms) on `.ambiguous`, `.blocked`, `.uncertain`, visual marks, and live-guarded canvas refs.
                let shouldRetryNotFound: Bool = {
                    if isMarkRef || isCanvasRef { return false }
                    if let resolveErr = error as? ResolveError {
                        if case .notFound = resolveErr { return true }
                        return false
                    }
                    return true
                }()
                if shouldRetryNotFound {
                    if run.stale == false, run.snapshot?.id == run.planningSnapshot?.id || run.snapshotFromWait || !run.snapshotIsFullWalk {
                        run.stale = true
                        if let fresh = try? await currentSnapshot(run),
                           let ((r, usage), own) = try? await run.span({
                               try await resolver.resolve(target, in: fresh, planning: run.planningSnapshot, fingerprint: run.fingerprints[key],
                                                          app: app, allowAmbiguityJudge: !run.explicit)
                           }) {
                            run.attributeVisual(own, usage, rest: nil)
                            resolved = r
                            snap = fresh
                            if let el = r.element ?? r.handle.flatMap({ fresh.element($0.ref) }) { run.fingerprints[key] = Resolver.fingerprint(of: el, in: fresh) }
                        }
                    }
                    // The snapshot lists the app's other documents without reading them: a target that is in none of the
                    // windows it read is looked for in all of them before it counts as missing.
                    if resolved == nil, target.mark == nil, (run.snapshot ?? snap).windows.contains(where: { !$0.walked }),
                       var whole = try? await run.measure(\.observeMs, { try await desktop.snapshot(app, options: SnapshotOptions(walkAllWindows: true)) }) {
                        visibleText.apply(&whole)
                        if let ((r, usage), own) = try? await run.span({
                            try await resolver.resolve(target, in: whole, planning: run.planningSnapshot, fingerprint: run.fingerprints[key],
                                                       app: app, allowAmbiguityJudge: !run.explicit)
                        }) {
                            run.attributeVisual(own, usage, rest: nil)
                            resolved = r
                            snap = whole
                            run.snapshot = whole
                            run.stale = false
                            run.snapshotFromWait = false
                            run.snapshotIsFullWalk = true
                            run.snapshotMark = waits.events(app)
                            run.snapshotStructuralMark = waits.structuralEvents(app)
                            run.snapshotFullContentMark = waits.contentEvents(app)
                            run.targetHandleCache.removeAll(keepingCapacity: true)
                            if let el = r.element ?? r.handle.flatMap({ whole.element($0.ref) }) { run.fingerprints[key] = Resolver.fingerprint(of: el, in: whole) }
                        }
                    }
                    // The UI may still be changing after the previous step (a dialog opening/closing, a page re-rendering):
                    // after a dialog-opening cue (`menu ...`, `cmd+s`, ellipsis button), wait event-driven up to 1.2 s for
                    // the sheet/dialog to mount (waking immediately on the event) so 1-turn programs do not miss it.
                    if resolved == nil, target.mark == nil {
                        let mark = waits.events(app)
                        let awaitingDialog = run.lastStepMayOpenSheet || run.fieldMayOpen
                        let firstEventMs = awaitingDialog ? min(1200.0, Double(max(200, run.remainingMs))) : 80.0
                        let maxMs = awaitingDialog ? min(1600.0, Double(max(200, run.remainingMs))) : 800.0
                        _ = await run.measure(\.waitMs) {
                            await waits.quiet(app, since: mark, quietMs: awaitingDialog ? 60 : 120,
                                              minMs: awaitingDialog ? 25 : 60, firstEventMs: firstEventMs, maxMs: maxMs)
                        }
                        if waits.events(app) > mark || awaitingDialog, let fresh = try? await freshSnapshot(run),
                           let ((r, usage), own) = try? await run.span({
                               try await resolver.resolve(target, in: fresh, planning: run.planningSnapshot, fingerprint: run.fingerprints[key],
                                                          app: app, allowAmbiguityJudge: !run.explicit)
                           }) {
                            run.attributeVisual(own, usage, rest: nil)
                            resolved = r
                            snap = fresh
                            if let el = r.element ?? r.handle.flatMap({ fresh.element($0.ref) }) { run.fingerprints[key] = Resolver.fingerprint(of: el, in: fresh) }
                        }
                    }
                    // A remembered element existed when the procedure was recorded: when the app is still opening it (a
                    // panel after the step that opens it, whose wrong expectation was dropped), it gets a moment to appear.
                    if resolved == nil, let fp = run.fingerprints[key], let ref = target.ref, target.relative == nil {
                        let appeared = await run.measureWait {
                            await waits.wait(.exists(Target(ref: ref, anchor: .element(fp))), app: app, timeoutMs: min(Self.recordedElementWaitMs, max(200, run.remainingMs)))
                        }
                        if appeared.satisfied, let fresh = try? await freshSnapshot(run),
                           let ((r, usage), own) = try? await run.span({
                               try await resolver.resolve(target, in: fresh, planning: run.planningSnapshot, fingerprint: fp,
                                                          app: app, allowAmbiguityJudge: !run.explicit)
                           }) {
                            run.attributeVisual(own, usage, rest: nil)
                            resolved = r
                            snap = fresh
                        }
                    }
                }
                // A full path for a native open or save panel needs no particular field: it is entered through the panel.
                let panelPath = [.type, .set].contains(step.action) && SystemDialogs.isPath(step.text ?? "")
                    && (SystemDialogs.openPanelWindow(in: snap) != nil || snap.elements.contains { $0.identifier == "saveAsNameTextField" })
                // Opt-in bounded 1-shot safe selector healing (`act(heal: "safe")`) strictly on `.notFound`
                // after all Wave 1 deterministic retries have been exhausted.
                let isNotFound: Bool = {
                    if let resolveErr = error as? ResolveError, case .notFound = resolveErr { return true }
                    return false
                }()
                if resolved == nil, !panelPath, isNotFound, !isMarkRef, !isCanvasRef,
                   HealPolicy.canHeal(mode: run.request.heal, step: step, attemptsUsed: 0, isUncertainReceipt: false, isDoneCheck: false) {
                    let liveSnap = run.snapshot ?? snap
                    let behindSheet = Resolver.blockedBySheet(liveSnap)
                    let blockingDialog = Resolver.blockingDialog(liveSnap)
                    let eligibleElements = liveSnap.elements.filter { el in
                        if behindSheet.contains(el.ref) { return false }
                        if let dlg = blockingDialog, el.windowRef != dlg { return false }
                        return true
                    }
                    let candidates = HealPolicy.filterSafeCandidates(
                        eligibleElements,
                        allow: run.request.allow,
                        snapshot: liveSnap,
                        app: app,
                        safety: safety
                    )
                    if !candidates.isEmpty {
                        let query = target.label ?? target.identifier ?? target.text ?? target.description
                        var picked = HealPolicy.deterministicMatch(query: query, roleHint: target.role, candidates: candidates)
                        if picked == nil, let healer {
                            let deadline = min(HealPolicy.defaultDeadlineMs, max(200, run.remainingMs))
                            picked = await run.measure(\.judgeMs) {
                                await healer.pickCandidate(query: query, roleHint: target.role, candidates: candidates, deadlineMs: deadline)
                            }
                        }
                        if HealPolicy.accepts(picked, candidateCount: candidates.count), let picked {
                            let chosen = candidates[picked.candidateIndex]
                            if let el = liveSnap.element(chosen.ref) {
                                resolved = Resolver.resolved(el, liveSnap, via: "healed")
                                snap = liveSnap
                                run.fingerprints[key] = Resolver.fingerprint(of: el, in: liveSnap)
                                healAuditNote = picked.auditNote
                                run.progress?("step \(step.id): \(picked.auditNote)")
                            }
                        }
                    }
                }
                if resolved == nil, !panelPath {
                    var msg = "\(error)"
                    // Zero-key fallback: when `grounder == nil` and a visual/OCR query (`mark"..."` / `text"..."`) failed,
                    // run local visualScene, register m# marks in ShownStates, and report them cleanly. Accessible
                    // `.ambiguous` errors already list concrete `e#` candidate refs and fail fast without SCK+Vision.
                    let needsVisualFallback: Bool = {
                        guard grounder == nil else { return false }
                        if target.mark != nil { return true }
                        if target.text != nil, case ResolveError.ambiguous = error { return true }
                        return false
                    }()
                    if needsVisualFallback, let note = await zeroKeyVisualFallbackNote(for: app, in: snap) {
                        msg += note
                    }
                    record("target not found", nil)
                    return .failure(msg, retryForeground: false)
                }
            }
        }
        if let to = step.to {
            // A drag within one container (a selection gesture) finds the container as the start point did.
            let sameContainer = to.relative != nil && step.target.map { $0.container == to.container } == true
            do {
                if to.canvasTarget != nil, to.role == nil, to.label == nil, to.identifier == nil, to.scope == nil {
                    destination = try await resolveCanvasTarget(to, in: snap, app: app, run: run)
                } else if Self.isVisualMarkRef(to.ref), to.role == nil, to.label == nil, to.identifier == nil, to.scope == nil {
                    destination = try await resolveVisualMarkRef(to, in: snap, app: app)
                } else {
                    let ((r, usage), own) = try await run.span {
                        try await resolver.resolve(to, in: snap, planning: run.planningSnapshot, fingerprint: sameContainer ? run.fingerprints[key] : nil,
                                                   app: app, allowAmbiguityJudge: !run.explicit)
                    }
                    run.attributeVisual(own, usage, rest: nil)
                    destination = r
                }
            } catch {
                // The resolver's own words name the candidates of an ambiguous destination.
                let kindLabel = step.action == .scrollTo ? "scroll container" : "drag destination"
                record("\(kindLabel) not found", nil)
                return .failure("\(kindLabel): \(error)", retryForeground: false)
            }
        }

        run.lastResolvedTextInput = resolved?.element.flatMap { el in Self.isTextInput(el) ? Resolver.fingerprint(of: el, in: snap) : nil }
        run.lastResolvedLabel = resolved?.element?.label
        let wasOpenPanel = SystemDialogs.openPanelWindow(in: snap) != nil
            && !snap.elements.contains { $0.identifier == "saveAsNameTextField" }
        let standaloneSavePanel: Bool = {
            guard !wasOpenPanel, Self.panelInFront(snap) else { return false }
            // Attached AXSheets live inside their parent window; standalone panels are their own AXDialog/AXSystemDialog window.
            let hasAttachedSheet = snap.elements.contains { $0.role == "AXSheet" && !Resolver.isItsWindow($0, in: snap) }
            return !hasAttachedSheet
        }()
        run.lastStepInPanel = Self.panelInFront(snap)

        // Safety gate: what the action will operate, whichever transport reaches it.
        var intent = Self.intent(of: step, resolved: resolved, destination: destination, in: snap, app: app, held: run.target?.held ?? [],
                                 planning: run.planningSnapshot)
        // A planned step is judged against what the person asked for (a document they did not name is not the plan's
        // to choose); the steps of a program the caller wrote are the caller's own.
        if !run.request.explicit {
            intent.goal = ([run.request.goal, run.request.successCriterion].compactMap { $0 } + run.request.inputs.values.sorted()).joined(separator: "\n")
        }
        if let el = resolved?.element { intent.targetContainers = SafetyGate.containerNames(of: el, in: snap) }
        // Menu gating: `.menu` only needs the ordered top-level menu bar titles (~1 ms via 1-IPC) for `isDocumentCommand`
        // (`SafetyGate.classify` inspects `step.menu` directly); `cmd`/`ctrl` key shortcuts use a per-run cached menu index.
        var topLevelMenus: [String] = []
        if step.action == .menu {
            topLevelMenus = await topLevelMenuTitles(for: app, run: run)
        } else if [.key, .keydown].contains(step.action),
                  let combo = step.text.flatMap(KeyCombo.init(parsing:)).map({ SafetyGate.canonical($0, held: intent.heldModifiers) }),
                  combo.modifiers.contains(.command) || combo.modifiers.contains(.control) {
            intent.menu = await cachedMenuCommands(for: app, run: run)
        }
        let documentCommand = Self.isDocumentCommand(step, menu: intent.menu, topLevelTitles: topLevelMenus, held: intent.heldModifiers)
        if let d = safety.classify(intent), !d.isLifted(by: run.request.allow),
           !(!d.refused && d.risk == .delete && resolved?.element.map { SafetyGate.isKeypadKey($0, in: snap) } == true),
           !(!d.refused && d.risk == .overwrite && replacesOwnOutput(intent.dialogText, contract: run.contract)) {
            record(d.refused ? "refused: \(d.reason)" : "gated (\(d.risk.rawValue))", nil)
            return .gated(d)
        }
        if step.action == .openFile, !run.request.explicit, let path = step.text,
           let contract = run.contract, !contract.allowsOpening(path, goal: intent.goal ?? run.request.goal) {
            let file = ((path as NSString).expandingTildeInPath as NSString).lastPathComponent
            let d = SafetyGate.Decision(
                risk: .overwrite,
                reason: "the goal does not name '\(file)'; opening '\(path)' would choose a document on the person's behalf. Ask which document to use, or name it in the goal",
                refused: true)
            record("refused: \(d.reason)", nil)
            return .gated(d)
        }
        if [.launch, .activate].contains(step.action), let name = step.text, safety.isDenied(name: name) {
            record("refused: \(name) is on the deny list", nil)
            return .failure("\(name) is on the deny list; drive it through the host's own tools", retryForeground: false)
        }

        // Region watch must start before the action for "changed" expectations, on the window the step acts in.
        var watch: (any RegionWatch)?
        var unwatched: WaitHub.Unwatched?
        if let e = step.expect, Self.containsRegionChanged(e) {
            // The window the input goes to (a point, a mark or a window ref has no element to name one).
            let id = Self.windowId(of: resolved, in: snap, target: step.target, planning: run.planningSnapshot)
            let window = id.flatMap { id in snap.windows.first { $0.windowId == id } } ?? snap.windows.first(where: \.isFocused) ?? snap.windows.first
            if let rect = resolved?.frame ?? window?.frame {
                do { watch = try await desktop.watchRegion(rect, app: app, window: id ?? window?.windowId) }
                catch { unwatched = .failed("\(error)") }
            } else if snap.windows.isEmpty, step.action != .launch {
                unwatched = .noWindow
            }
        }
        defer { if let watch { Task { await watch.stop() } } }

        // Input barrier: accessibility actions must not overtake queued keyboard/mouse events.
        let traceSteps = ProcessInfo.processInfo.environment["RCU_DEBUG_STEPTIME"] != nil
        let tBarrier = DispatchTime.now()
        run.pressThroughQueue = step.action == .press && (run.target?.held ?? []).isEmpty && !Self.panelInFront(snap)
            && Self.takesAClick(resolved, in: snap)
            && (run.pendingInput || resolved?.element.map { Self.needsPointerClick($0, app: app, in: snap) } == true)
        if run.pendingInput, Self.overtakesInput.contains(step.action), !run.pressThroughQueue {
            _ = await run.measure(\.waitMs) { await waits.quiet(app, since: run.inputEventMark) }
            run.pendingInput = false
            run.pendingInputWasBurst = false
        } else if run.pendingInput, run.keyboardMayMove, [.key, .keydown].contains(step.action) {
            // A key goes to whatever has the keyboard when the app reads it: behind input that opens a sheet or starts
            // an edit, it waits until the app has shown its reaction to that input.
            _ = await run.measure(\.waitMs) { await waits.quiet(app, since: run.inputEventMark) }
            run.pendingInput = false
            run.pendingInputWasBurst = false
        } else if run.pendingInput, run.pendingInputWasBurst, Self.queuedInput.contains(step.action),
                  run.nextStep.map({ Self.overtakesInput.contains($0.action) }) ?? hasFollowingBarrier {
            // The last queued input before an accessibility action (or before post-run verification) goes
            // out only once a preceding multi-event burst or click has been handled.
            _ = await run.measure(\.waitMs) { await waits.quiet(app, since: run.inputEventMark) }
            run.pendingInput = false
            run.pendingInputWasBurst = false
        }
        // A dialog is confirmed or closed no sooner than a person could do it (preserved for EngineInputOrderTests).
        if let last = run.lastActionAt, Self.dismisses(step, resolved: resolved, in: snap) {
            let left = Self.confirmPacingMs - WaitHub.ms(since: last)
            if left > 0 { _ = await run.measure(\.waitMs) { await waits.quiet(app, quietMs: left, minMs: left, firstEventMs: left, maxMs: left) } }
        }
        // A command on the document follows the step before it no sooner than a person could issue it (preserved).
        if let last = run.lastActionAt, documentCommand {
            let left = Self.commandPacingMs - WaitHub.ms(since: last)
            if left > 0 { _ = await run.measure(\.waitMs) { await waits.quiet(app, quietMs: left, minMs: left, firstEventMs: left, maxMs: left) } }
        }
        if traceSteps { Diagnostics.write(String(format: "steptime %d: before acting %.0f ms (resolve+barrier)\n", step.id, ms(t0), ms(tBarrier))) }

        // Act.
        if let reason = Self.cancellationReason() { return .cancelled(reason) }
        let wasRunning = step.action == .launch ? (try? await desktop.resolveApp(step.text)) != nil : true
        var filesBefore: [String: FileStamp] = [:]
        for path in step.expect.map({ Self.filePaths(Program(steps: [], doneWhen: $0)) }) ?? [] { filesBefore[path] = desktop.fileStamp(path) }
        let eventMark = waits.events(app)
        let tAct = DispatchTime.now()
        var mode: DeliveryMode?
        var receipt: DeliveryReceipt?
        do {
            run.lastReceipt = nil
            mode = try await run.measure(\.actionMs) {
                try await act(step, resolved: resolved, destination: destination, app: app,
                              window: Self.windowId(of: resolved, in: snap, target: step.target, planning: run.planningSnapshot),
                              preference: preference, run: run)
            }
            receipt = run.lastReceipt
        } catch DesktopError.userBusy(let reason) {
            record("held back: \(reason)", mode)
            return .userBusy(reason)
        } catch DesktopError.cancelled(let reason) {
            record("cancelled: \(reason)", mode)
            return .cancelled(reason)
        } catch DesktopError.notDelivered(let reason) {
            // Typed or pasted text whose single key left the field as it was is repeated as real input only after the
            // same silence and unchanged look that prove a dropped pointer input.
            run.stale = true
            let silentMs = ms(tAct)
            let reacted = silentMs < Self.dropEvidenceMs
                ? await run.measure(\.waitMs, { await waits.contentReaction(app, since: eventMark, timeoutMs: min(Self.dropEvidenceMs - silentMs, Double(run.remainingMs))) })
                : waits.contentChanged(app, since: eventMark)
            var unchanged = false
            if !reacted, let now = try? await freshSnapshot(run) { unchanged = Self.showsNoChange(snap, now) }
            record(unchanged ? "not delivered: \(reason)" : "action failed: not delivered: \(reason)", .background)
            if let c = Self.cancellationReason() { return .cancelled(c) }
            return .failure(reason, retryForeground: unchanged && preference == .backgroundFirst)
        } catch {
            record("action failed: \(error)", mode)
            if let reason = Self.cancellationReason() { return .cancelled(reason) }
            return .failure("\(error)", retryForeground: false)
        }
        run.stale = true
        let waitEventMark = run.app.pid == app.pid ? eventMark : 0
        run.lastActionAt = .now()
        run.lastActionEventMark = waitEventMark
        run.lastActionMode = mode
        if step.target?.canvasTarget != nil, [.draw, .click, .drag].contains(step.action),
           let active = run.activeCanvas ?? shown.canvas(for: app) {
            let refreshed = await desktop.refreshCanvasBorder(windowId: active.windowId, frame: active)
            run.activeCanvas = refreshed
            shown.setCanvas(refreshed, for: app)
        }
        // A background menu shortcut whose `EffectProbe` already returned `.applied` has been processed and settled
        // by the app: do not force a redundant 200 ms input barrier or 120 ms `observeAfter` wait on top of it.
        let menuShortcutApplied = step.action == .menu && mode == .background && receipt == .applied
        let inputStillPending = (mode == .foreground || mode == .background) && !menuShortcutApplied
        run.lastActionVerified = menuShortcutApplied
        run.lastActionEffectApplied = menuShortcutApplied
        run.target?.noteLastAction(mark: waitEventMark, inputPending: inputStillPending,
                                   mode: mode, verified: menuShortcutApplied, effectApplied: menuShortcutApplied, app: run.app)
        run.fieldMayOpen = Self.mayOpenField(step)
        run.lastStepMayOpenSheet = {
            switch step.action {
            case .menu:
                let leaf = step.menu?.last?.trimmingCharacters(in: .whitespaces) ?? ""
                return documentCommand || leaf.hasSuffix("…") || leaf.hasSuffix("...")
            case .key, .keydown:
                guard let c = step.text.flatMap(KeyCombo.init(parsing:)) else { return true }
                return c.modifiers.contains(.command) || ["return", "enter", "keypadenter", "escape"].contains(c.key.lowercased())
            case .press, .click:
                let label = (resolved?.element?.label ?? step.target?.label ?? "").trimmingCharacters(in: .whitespaces)
                return label.hasSuffix("…") || label.hasSuffix("...")
            default:
                return false
            }
        }()
        if let note = run.appliedUnverified {
            run.appliedUnverified = nil
            record("unverified: \(note)", mode)
            return .failure("the action was performed, but \(note)", retryForeground: false)
        }
        if inputStillPending {
            run.pendingInput = true
            run.inputEventMark = waitEventMark
            run.keyboardMayMove = Self.mayMoveKeyboard(step)
            run.pendingInputWasBurst = [.type, .paste, .drag, .draw, .scroll, .click, .dclick, .rclick].contains(step.action) || run.keyboardMayMove
        } else if menuShortcutApplied {
            run.pendingInput = false
            run.pendingInputWasBurst = false
        }
        if step.action == .launch, safety.isDenied(run.app) {
            record("refused: \(run.app.name) is on the deny list", mode)
            return .failure("\(run.app.name) is on the deny list; no input is sent to it", retryForeground: false)
        }

        // A save panel that asks whether to replace an existing file is answered here, before anything is waited for:
        // skipped for pure Open panels (which never ask to replace a file).
        if run.lastStepInPanel, !wasOpenPanel, Self.confirmsPanel(step),
           let look = await afterOpening(run, standalonePanel: standaloneSavePanel),
           let button = SystemDialogs.replaceButton(in: look) {
            let answer = Step(id: step.id, action: .press, target: Target(ref: button.ref))
            var asked = Self.intent(of: answer, resolved: Resolver.resolved(button, look, via: "replace question"), destination: nil, in: look, app: app,
                                    held: [], planning: nil)
            if !run.request.explicit {
                asked.goal = ([run.request.goal, run.request.successCriterion].compactMap { $0 } + run.request.inputs.values.sorted()).joined(separator: "\n")
            }
            // A refusal (a document the goal does not name) stands as it is; otherwise the question is an overwrite.
            let found = safety.classify(asked)
            let decision = found?.refused == true ? found! : SafetyGate.Decision(
                risk: .overwrite,
                reason: "the save panel asks whether to replace the file that is there and waits for the answer: press \"\(button.label ?? "Replace")\" in a call that allows it")
            if !decision.isLifted(by: run.request.allow), !(decision.risk == .overwrite && replacesOwnOutput(asked.dialogText, contract: run.contract)) {
                record("the panel asks whether to replace the file: gated (\(decision.risk.rawValue))", mode)
                return .gated(decision)
            }
            do {
                _ = try await desktop.perform(.press(ElementHandle(snapshotId: look.id, ref: button.ref)), on: app, preference: preference, window: nil)
                run.stale = true
                run.lastActionAt = .now()
            } catch {
                record("action failed: the panel asked whether to replace the file, and \(error)", mode)
                return .failure("the panel asked whether to replace the file, and its \"\(button.label ?? "Replace")\" button could not be pressed: \(error)", retryForeground: false)
            }
        }

        // React. Launching an app that already runs changes nothing, and in background delivery it never comes to the
        // front: such an expectation is skipped rather than waited out.
        let launchNoOp = step.action == .launch && wasRunning && run.request.delivery == .backgroundFirst
        // A row whose highlight was confirmed is the selected one, which its toolkit cannot report.
        let rowExpectation: Bool = {
            guard let confirmed = run.confirmedRow, confirmed == resolved?.element?.ref, case .focused(let t)? = step.expect else { return false }
            if t == step.target || t.ref == confirmed { return true }
            // The expectation may name the same row another way (by its label instead of the ref that was clicked).
            guard let row = snap.element(confirmed), let named = Resolver.candidates(for: t, in: snap).first?.element else { return false }
            return Self.sameRow(row, named)
        }()
        run.confirmedRow = nil
        var unobservedNote: String?
        var expectationMet = false
        if let e = step.expect, !(launchNoOp && Self.onlyFrontmost(e)), !rowExpectation {
            let deferrable = step.action == .type && run.nextStep.map(Self.isCommitKey) == true
            let timeout = deferrable ? min(400, max(200, run.remainingMs))
                : min(step.timeoutMs ?? (step.action == .launch && !wasRunning ? 20_000 : 3000), max(200, run.remainingMs))
            let tWait = DispatchTime.now()
            // Strictly-gated `silentDropMs = 2000`: only for repeatable background/uncertain steps without explicit
            // `within`, file expectations, window expectations, or cold launch.
            let canSilentDrop = preference == .backgroundFirst && receipt != .applied
                && !(step.action == .launch && !wasRunning)
                && !Self.awaitsWindow(e) && !WaitHub.isFilePart(e) && step.timeoutMs == nil
                && (mode == .background || mode == .accessibility && [.press, .click].contains(step.action))
            let silentDropMs: Double? = canSilentDrop ? max(0.0, Self.dropEvidenceMs - ms(tAct)) : nil

            let o = await run.measureWait {
                await waits.wait(e, app: run.app, timeoutMs: timeout, regionWatch: watch, unwatched: unwatched,
                                 settleMs: (step.action == .launch && !wasRunning) || Self.awaitsWindow(e) || step.timeoutMs != nil ? nil : 1200,
                                 since: waitEventMark, from: [.launch, .activate].contains(step.action) ? nil : snap,
                                 otherWindowSettleMs: step.timeoutMs == nil && ![.launch, .activate].contains(step.action) ? Self.otherWindowSettleMs : nil,
                                 everyWindow: Self.actedElsewhere(resolved, in: snap),
                                 silentDropMs: silentDropMs,
                                 canvas: run.activeCanvas ?? shown.canvas(for: run.app),
                                 allowSessionWrittenFiles: run.explicit)
            }
            if o.judgeUnavailable { run.visualUnavailable = true }
            if o.satisfied, o.unobserved { unobservedNote = o.detail }
            expectationMet = o.satisfied && !o.unobserved
            if expectationMet,
               Self.showsEffect(e, step: step, before: snap, filesBefore: filesBefore, stamp: desktop.fileStamp, focusCounts: false) {
                run.stepEffectShown = true
            }
            // The snapshot the expectation was found to hold on is the screen the next step starts from.
            if o.satisfied, let reached = o.snapshot {
                run.snapshot = reached
                run.stale = false
                run.snapshotFromWait = true
                run.snapshotIsFullWalk = true
                run.snapshotMark = waits.events(run.app)
                run.snapshotStructuralMark = waits.structuralEvents(run.app)
                run.snapshotFullContentMark = waits.contentEvents(run.app)
                run.targetHandleCache.removeAll(keepingCapacity: true)
                run.titlesSeen.formUnion(reached.windows.map(\.title))
            }
            if traceSteps { Diagnostics.write(String(format: "steptime %d: act done at %.0f ms, expectation %.0f ms (%@)\n", step.id, ms(t0) - ms(tWait), ms(tWait), o.satisfied ? "met" : "not met")) }
            if let reason = Self.cancellationReason() {
                record("cancelled while waiting: \(reason)", mode)
                return .cancelled(reason)
            }
            // The expectation holds after the app reacted to this step's input, and holds by that input's effect: the input
            // has been handled, so the next accessibility action cannot overtake it and needs no barrier.
            if o.satisfied, run.pendingInput, waits.events(run.app) > waitEventMark,
               Self.showsInputHandled(e, step: step, before: snap, filesBefore: filesBefore, stamp: desktop.fileStamp) {
                run.pendingInput = false
                run.pendingInputWasBurst = false
            }
            if expectationMet && run.stepEffectShown {
                run.lastActionVerified = true
                run.target?.noteLastAction(mark: waitEventMark, inputPending: run.pendingInput,
                                           mode: mode, verified: true, app: run.app)
            }
            if !o.satisfied, deferrable {
                run.deferredCheck = e
                record("ok (checked after the next key: \(e))", mode)
                return .success
            }
            if !o.satisfied {
                let detail = o.detail ?? "\(e) not met"
                if resolved?.via == "mark-cache" { resolver.forgetMarks(app: app) }
                if o.unobserved {
                    record("unverified: \(detail)", mode)
                    return .failure("the action was performed, but its expectation could not be observed: \(detail)", retryForeground: false)
                }
                if waits.contentChanged(run.app, since: waitEventMark) || receipt == .applied {
                    record("unverified: the UI changed but \(detail)", mode)
                    return .failure("the action was performed and the UI changed, but \(detail); the expectation may be wrong"
                                    + (step.action == .drag && mode == .background ? Self.dropHint : ""), retryForeground: false)
                }
                let silentMs = ms(tAct)
                if silentMs < Self.dropEvidenceMs,
                   await run.measure(\.waitMs, { await waits.contentReaction(run.app, since: waitEventMark, timeoutMs: min(Self.dropEvidenceMs - silentMs, Double(run.remainingMs))) }) {
                    record("unverified: the app reacted late and \(detail)", mode)
                    return .failure("the action was performed and the app reacted late, but \(detail); the expectation may be wrong", retryForeground: false)
                }
                // Reuse the fresh complete post-2s snapshot attached by `silentDropMs` give-up when available.
                let fresh: Snapshot?
                if let attached = o.snapshot, !attached.truncated, !attached.unanswered {
                    fresh = attached
                    run.snapshot = attached
                    run.stale = false
                } else {
                    fresh = try? await freshSnapshot(run)
                }
                let unchanged = fresh.map { Self.showsNoChange(snap, $0) } ?? false
                let incomplete = fresh.map { snap.truncated || $0.truncated || snap.unanswered || $0.unanswered } ?? true
                let repeatable = unchanged && (mode == .background || mode == .accessibility && [.press, .click].contains(step.action))
                record(unchanged ? "expectation not met: \(detail); the app shows no change"
                       : "unverified: \(detail)" + (incomplete ? " (the app's accessibility tree was not read completely, so no change could be ruled out)" : ""),
                       mode)
                return .failure(detail, retryForeground: repeatable)
            }
        }
        // A background double or right click that shows nothing may never have reached the app (Qt opens no in-place
        // editor for it): after the same silence and unchanged look that prove a drop, it goes again as real input. A
        // caller's step without an expectation is sent as written, once.
        if !run.explicit, step.expect == nil, receipt == .uncertain, mode == .background, [.dclick, .rclick].contains(step.action) {
            let silentMs = ms(tAct)
            let reacted = silentMs < Self.dropEvidenceMs
                ? await run.measure(\.waitMs, { await waits.contentReaction(app, since: eventMark, timeoutMs: min(Self.dropEvidenceMs - silentMs, Double(run.remainingMs))) })
                : waits.contentChanged(app, since: eventMark)
            if !reacted, let now = try? await freshSnapshot(run), Self.showsNoChange(snap, now) {
                record("no effect: the app shows no change", mode)
                return .failure("the background \(step.action.rawValue) had no visible effect", retryForeground: true)
            }
        }
        // After `key cmd+t` / `key cmd+n` without an explicit expectation, give the new tab/window an event-driven
        // moment (bounded to `newTabOrWindowSettleMs`) to mount and shift focus before the next step snapshots.
        if step.expect == nil, Self.opensTabOrWindow(step), (run.nextStep != nil || hasFollowingBarrier) {
            await settleNewTabOrWindow(run, since: waitEventMark)
        }
        // A step whose own check held is not one that showed nothing.
        if run.explicit {
            if [.click, .dclick].contains(step.action), let target = step.target,
               target.relative != nil || target.mark != nil || target.point != nil || Self.isVisualMarkRef(target.ref),
               let pt = resolved?.point {
                let winRef = resolved?.element?.windowRef
                    ?? resolved?.containerWindow
                    ?? Self.targetWindow(target, resolved: resolved, in: snap, planning: run.planningSnapshot)?.ref
                    ?? snap.windows.first(where: { $0.frame?.contains(pt) == true })?.ref
                noteExplicitCoordClick(for: run, point: pt, windowRef: winRef)
            } else if [.click, .dclick, .focus, .press, .launch, .openFile].contains(step.action) {
                clearExplicitCoordClick(for: run)
            }
        }
        let readSuffix = run.lastReadPreview.map { " (= \"\($0)\")" } ?? ""
        run.lastReadPreview = nil
        record(unobservedNote.map { "ok (not observable: \($0))" } ?? (receipt == .uncertain && !expectationMet ? "ok (no effect seen yet)" : "ok" + readSuffix), mode)
        return .success
    }

    /// Maps a plan step to native actions (accessibility first, then background, then foreground input).
    func act(_ step: Step, resolved initialResolved: ResolvedTarget?, destination: ResolvedTarget?, app: AppRef, window: UInt32? = nil,
             preference: DeliveryPreference, run: Run) async throws -> DeliveryMode? {
        var resolved = initialResolved
        // Auto-`scroll_into_view` when a target is out of view inside an `AXScrollArea` (eliminating a host round-trip).
        // Runs after SafetyGate, inside DesktopLease/OperationContext.
        let needsPointerReveal = [.click, .dclick, .rclick, .hover, .drag, .draw, .focus, .type, .set, .paste].contains(step.action)
            || (step.action == .press && resolved?.element.map { Self.needsPointerClick($0, app: app, in: run.snapshot) } == true
                && (["AXCheckBox", "AXRadioButton"].contains(resolved?.element?.role ?? "") || (run.target?.held ?? []).isEmpty))
        if needsPointerReveal, let r = resolved, r.outsideWindow, r.scrollContainer != nil {
            resolved = try await revealInScrollArea(r, app: app, window: window, preference: preference, run: run)
        }

        // An expectation that proves the step's effect is its evidence: the desktop need not look for another.
        let ownEvidence = step.expect.map(Self.provesEffect) ?? false
        func perform(_ a: PrimitiveAction, _ pref: DeliveryPreference = preference, window targetWindow: UInt32? = nil) async throws -> ActionOutcome {
            try OperationContext.checkLive()
            let kind = a.inputKind
            // Input of a kind this run proved the app does not take in the background goes as real input.
            let sent: DeliveryPreference = pref == .backgroundFirst && kind.map { run.realInputKinds[app.pid]?.contains($0) == true } == true ? .foreground : pref
            do {
                let o = try await DeliveryHints.$effectEvidence.withValue(!ownEvidence) {
                    try await desktop.perform(a, on: app, preference: sent, window: targetWindow ?? window)
                }
                if o.mode == .background, let kind { run.stepBackgroundKinds.insert(kind) }
                if o.receipt != nil { run.lastReceipt = o.receipt }
                return o
            } catch DesktopError.notDelivered(let r) {
                if let kind { run.stepBackgroundKinds.insert(kind) }
                throw DesktopError.notDelivered(r)
            }
        }
        func point() throws -> ScreenPoint {
            guard let r = resolved else { throw DesktopError.failed("no target") }
            if r.outsideWindow, let el = r.element {
                throw DesktopError.failed("\(el.ref) \(el.role) lies outside the visible part of its window (scrolled out of view), so the pointer would miss it: scroll it into view first")
            }
            return r.point
        }
        /// Gives the target the keyboard for typed or pasted text. `focused` holds only when the field verifiably has
        /// it; `selectedCell` when a table cell is selected instead (its table keeps the keyboard and edits that cell).
        func takeKeyboard(_ r: ResolvedTarget, fingerprint: Fingerprint?) async throws -> (focused: Bool, selectedCell: Bool) {
            var focused = false
            // A page's focus write can report success while its keystrokes still go to the field the page focused
            // (WebKit in a background window): a page field is clicked, and focus counts only where it landed.
            let web = r.element.flatMap { el in run.snapshot.map { Self.inWebArea(el, $0) } } ?? false
            if !web, let h = r.handle { focused = try await perform(.focus(h)).honored == true }
            if !focused {
                // The click is input the app handles later: an accessibility read or write that follows waits for it.
                if !run.pendingInput { run.inputEventMark = waits.events(app) }
                _ = try await perform(.click(r.point))
                run.pendingInput = true
                if !web { if let h = r.handle { focused = try await perform(.focus(h)).honored == true } else { focused = true } }
                // Some toolkits (Electron) refuse the focus write although the click focused the field: read where focus is.
                if !focused, let fingerprint, let el = r.element, !["AXCell", "AXRow"].contains(el.role) {
                    let landed = await waits.wait(.focused(Target(ref: el.ref, anchor: .element(fingerprint))), app: app, timeoutMs: min(800, max(200, run.remainingMs)))
                    if landed.satisfied { focused = true; run.stale = true }
                }
            }
            // A spreadsheet cell never takes keyboard focus: its table keeps it and edits the selected cell.
            if !focused, let el = r.element, ["AXCell", "AXRow"].contains(el.role), let fingerprint {
                let selected = await waits.wait(.focused(Target(ref: el.ref, anchor: .element(fingerprint))), app: app, timeoutMs: min(1000, max(200, run.remainingMs)))
                if selected.satisfied {
                    run.stale = true
                    return (true, true)
                }
            }
            return (focused, false)
        }
        /// Opens a popup control (`AXComboBox`, `AXPopUpButton`, `AXMenuButton` — Qt `QComboBox`, AppKit/WebKit/Chromium
        /// menus and `<select>` popups) and chooses the item matching `targetValue`, verifying live readback. Returns nil
        /// if no popup opened (letting callers fall back).
        func choosePopupItem(_ r: ResolvedTarget, value targetValue: String, fingerprint: Fingerprint?) async throws -> DeliveryMode? {
            guard let el = r.element else { return nil }
            let beforeSnap = run.snapshot
            let beforeRefs = Set((beforeSnap?.elements ?? []).map(\.ref))
            let beforeWinIds = Set((beforeSnap?.windows ?? []).compactMap(\.windowId))
            let beforeWinRefs = Set((beforeSnap?.windows ?? []).map(\.ref))
            let want = Resolver.fold(targetValue).trimmingCharacters(in: .whitespacesAndNewlines)
            let popupContainerRoles: Set<String> = ["AXMenu", "AXMenuListPopup", "AXList", "AXTable", "AXOutline", "AXPopover", "AXScrollArea"]
            let itemRoles: Set<String> = ["AXMenuItem", "AXMenuListOption", "AXRow", "AXCell", "AXStaticText", "AXButton", "AXTextField"]

            func popupStatus(in s: Snapshot) -> (opened: Bool, freshlyOpened: Bool, match: UIElement?, popupWindow: WindowInfo?) {
                let newWins = s.windows.filter { w in
                    if let wid = w.windowId, !beforeWinIds.isEmpty { return !beforeWinIds.contains(wid) }
                    return !beforeWinRefs.contains(w.ref)
                }
                let newWinRefs = Set(newWins.map(\.ref))
                var opened = !newWinRefs.isEmpty
                var freshlyOpened = !newWinRefs.isEmpty
                var prefixHit: UIElement?
                var wordHit: UIElement?
                for e in s.elements where e.ref != el.ref {
                    let isNew = !beforeRefs.contains(e.ref)
                    if isNew && popupContainerRoles.contains(e.role) {
                        opened = true
                        freshlyOpened = true
                    }
                    guard e.enabled, itemRoles.contains(e.role) else { continue }
                    let inNewWindow = e.windowRef.map(newWinRefs.contains) ?? false
                    var underEl = false
                    var underNewContainer = false
                    var underMenuContainer = false
                    var seen: Set<String> = [e.ref]
                    var p = e.parentRef
                    while let ref = p, seen.insert(ref).inserted {
                        if ref == el.ref {
                            underEl = true
                            break
                        }
                        guard let parent = s.element(ref) else { break }
                        if popupContainerRoles.contains(parent.role) {
                            if isNew || !beforeRefs.contains(ref) { underNewContainer = true }
                            if parent.role == "AXMenu" || parent.role == "AXMenuListPopup" { underMenuContainer = true }
                        }
                        p = parent.parentRef
                    }
                    let isPopupItem: Bool = {
                        if e.role == "AXMenuItem" || e.role == "AXMenuListOption" {
                            return isNew || underEl || underNewContainer || inNewWindow
                        }
                        if inNewWindow { return true }
                        // Qt QComboBox keeps option AXStaticText children under the combo element even before opening;
                        // once a sibling popup dialog window opens, those children belong to the open popup list.
                        if isNew || !newWinRefs.isEmpty {
                            return underEl || underNewContainer
                        }
                        return underEl && underMenuContainer
                    }()
                    guard isPopupItem else { continue }
                    let rawTexts = [e.title, e.value, e.description, e.visibleText].compactMap { $0 }
                    let texts = rawTexts
                        .map { Resolver.fold($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    if isNew || inNewWindow || underNewContainer || !texts.isEmpty { opened = true }
                    if isNew || inNewWindow || underNewContainer { freshlyOpened = true }
                    if texts.contains(want) { return (true, freshlyOpened, e, newWins.first) }
                    if prefixHit == nil, texts.contains(where: { $0.hasPrefix(want) }) { prefixHit = e }
                    if wordHit == nil, !want.isEmpty, rawTexts.contains(where: { WaitHub.mentions($0, targetValue) }) { wordHit = e }
                }
                return (opened, freshlyOpened, prefixHit ?? wordHit, newWins.first)
            }

            let preferClick = app.toolkit == "qt" || (el.frame != nil && !el.actions.contains("AXPress"))
            if preferClick, el.frame != nil {
                _ = try await perform(.click(r.point))
            } else if let h = r.handle {
                _ = try? await perform(.press(h))
            } else {
                _ = try await perform(.click(r.point))
            }
            var found = try await waits.until(app, timeoutMs: Double(min(600, max(200, run.remainingMs))), pollMs: 25) { s -> (UIElement, WindowInfo?)? in
                let st = popupStatus(in: s)
                return st.match.map { ($0, st.popupWindow) }
            }
            if found == nil {
                // Retry once with the alternate opener if the popup didn't open yet.
                if preferClick, let h = r.handle, el.actions.contains("AXPress") {
                    _ = try? await perform(.press(h))
                    found = try await waits.until(app, timeoutMs: Double(min(400, max(150, run.remainingMs))), pollMs: 25) { s -> (UIElement, WindowInfo?)? in
                        let st = popupStatus(in: s)
                        return st.match.map { ($0, st.popupWindow) }
                    }
                } else if !preferClick, el.frame != nil {
                    _ = try await perform(.click(r.point))
                    found = try await waits.until(app, timeoutMs: Double(min(400, max(150, run.remainingMs))), pollMs: 25) { s -> (UIElement, WindowInfo?)? in
                        let st = popupStatus(in: s)
                        return st.match.map { ($0, st.popupWindow) }
                    }
                }
            }
            guard let ((item, popupWindow), popSnap) = found else {
                if let latest = try? await desktop.snapshot(app, options: SnapshotOptions()) {
                    let st = popupStatus(in: latest)
                    if st.opened {
                        if st.freshlyOpened { _ = try? await perform(.key(KeyCombo(key: "escape"))) }
                        throw DesktopError.failed("no option matching \"\(Self.quoted(targetValue))\" found in \(step.target?.description ?? el.role)")
                    }
                }
                return nil
            }
            let chooseMark = waits.events(app)
            let chooseMode: DeliveryMode
            // When a sibling popup dialog opens whose AXStaticText option rows carry stale/empty frames,
            // prefer on-device Vision OCR on the popup window before falling back to inset visible-sibling order.
            var popupClickPoint: ScreenPoint? = {
                if let f = item.frame, !f.isEmpty {
                    if let popFrame = popupWindow?.frame, !popFrame.isEmpty {
                        if popFrame.contains(f.center) { return f.center }
                    } else {
                        return f.center
                    }
                }
                return nil
            }()
            if popupClickPoint == nil, let popWid = popupWindow?.windowId {
                let lookupText = item.title ?? item.value ?? targetValue
                popupClickPoint = await desktop.locatePopupItem(windowId: popWid, text: lookupText)
            }
            if popupClickPoint == nil, let popFrame = popupWindow?.frame, !popFrame.isEmpty {
                let allSiblings = popSnap.elements.filter { $0.parentRef == item.parentRef && itemRoles.contains($0.role) }
                let visibleSiblings = allSiblings.filter { sibling in
                    if let f = sibling.frame, f.isEmpty { return false }
                    let text = (sibling.title ?? sibling.value ?? sibling.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return !text.isEmpty
                }
                let siblings = visibleSiblings.contains(where: { $0.ref == item.ref }) ? visibleSiblings : allSiblings
                if !siblings.isEmpty, let idx = siblings.firstIndex(where: { $0.ref == item.ref }) {
                    let insetY = min(6.0, popFrame.height * 0.06)
                    let usableH = max(1.0, popFrame.height - 2.0 * insetY)
                    let y = popFrame.minY + insetY + usableH * (Double(idx) + 0.5) / Double(siblings.count)
                    popupClickPoint = ScreenPoint(x: popFrame.center.x, y: y)
                }
            }
            if popupClickPoint == nil {
                popupClickPoint = item.frame.flatMap { $0.isEmpty ? nil : $0.center }
            }
            if app.toolkit == "qt", let pt = popupClickPoint {
                chooseMode = try await perform(.click(pt), window: popupWindow?.windowId).mode
            } else if item.role == "AXMenuItem" || item.role == "AXMenuListOption" || item.actions.contains("AXPress") {
                let pressOutcome = try await perform(.press(ElementHandle(snapshotId: popSnap.id, ref: item.ref)))
                if pressOutcome.honored == false, let pt = popupClickPoint {
                    chooseMode = try await perform(.click(pt), window: popupWindow?.windowId).mode
                } else {
                    chooseMode = pressOutcome.mode
                }
            } else if let pt = popupClickPoint {
                chooseMode = try await perform(.click(pt), window: popupWindow?.windowId).mode
            } else {
                chooseMode = try await perform(.press(ElementHandle(snapshotId: popSnap.id, ref: item.ref))).mode
            }
            run.stale = true
            let took = try await valueTook(fingerprint, targetValue, handle: r.handle, run: run, since: chooseMark, readbackMs: 250)
            if took == false {
                if el.role == "AXMenuButton" {
                    // Some AXMenuButtons reflect their active choice in `title` (leaving `value` nil) or carry a static
                    // action label whose popup simply closes once the chosen menu item fires.
                    let liveEl: UIElement?
                    if let h = r.handle, let refreshed = await desktop.refresh(h, app: app) {
                        liveEl = refreshed
                    } else if let fingerprint, let latest = try? await freshSnapshot(run) {
                        liveEl = Resolver.find(fingerprint, in: latest)
                    } else {
                        liveEl = nil
                    }
                    if let liveEl {
                        if WaitHub.shows(liveEl.title, targetValue) || WaitHub.shows(liveEl.description, targetValue) {
                            return chooseMode
                        }
                        if (liveEl.value == nil || liveEl.value?.isEmpty == true) && (el.value == nil || el.value?.isEmpty == true)
                            && liveEl.title == el.title {
                            if let latest = try? await desktop.snapshot(app, options: SnapshotOptions()),
                               !popupStatus(in: latest).freshlyOpened {
                                return chooseMode
                            }
                        }
                    }
                }
                let shownVal = run.lastShownValue ?? ""
                throw DesktopError.failed("\(step.target?.description ?? el.role) shows \"\(Self.quoted(shownVal))\" after selecting \"\(Self.quoted(targetValue))\"")
            }
            return chooseMode
        }
        // Mouse input lands on whatever window is on top at that point, so the target's own window is raised first —
        // elided when the app has a single window, the window is already focused, or no sibling window overlaps it.
        if [.click, .dclick, .rclick, .drag, .hover].contains(step.action) || step.action == .press && resolved?.handle == nil,
           let w = resolved?.element?.windowRef, let sid = resolved?.handle?.snapshotId,
           !(run.snapshot.map { Self.canElideRaise(windowRef: w, in: $0) } ?? false) {
            _ = try? await perform(.raise(ElementHandle(snapshotId: sid, ref: w)), .backgroundFirst)
        } else if [.click, .dclick, .rclick, .drag, .hover, .draw].contains(step.action), resolved?.element == nil, let snap = run.snapshot,
                  let w = Self.targetWindow(step.target, resolved: resolved, in: snap, planning: run.planningSnapshot),
                  !Self.canElideRaise(windowRef: w.ref, in: snap) {
            _ = try? await perform(.raise(ElementHandle(snapshotId: snap.id, ref: w.ref)), .backgroundFirst)
        }
        switch step.action {
        case .scrollTo:
            guard let r = resolved else { throw DesktopError.failed("scroll_to needs a target") }
            _ = try await revealInScrollArea(r, explicitContainer: destination?.element, app: app, window: window, preference: preference, run: run)
            return .accessibility
        case .read:
            guard let r = resolved else { throw DesktopError.failed("read needs a target") }
            let varName = (step.text ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "{} \t\n"))
            guard !varName.isEmpty else { throw DesktopError.failed("read needs a variable name") }
            if step.options?["kind"] == "color" {
                if let el = r.element, el.role == "AXSecureTextField" || el.subrole?.localizedCaseInsensitiveContains("secure") == true {
                    throw DesktopError.refused("refused to read color from a secure password field")
                }
                let snap = run.snapshot
                let sampleRect = r.frame ?? ScreenRect(x: r.point.x - 4, y: r.point.y - 4, width: 8, height: 8)
                let win = window.flatMap { id in snap?.windows.first { $0.windowId == id } }
                    ?? r.containerWindow.flatMap { snap?.window($0) }
                    ?? snap?.windows.first { $0.frame?.contains(r.point) == true }
                    ?? snap?.windows.first(where: \.isFocused) ?? snap?.windows.first
                let wid = window ?? win?.windowId
                let hex: String
                if let wid, let wf = win?.frame, wf.width > 1, wf.height > 1 {
                    let x0 = max(0.0, min(1.0, (sampleRect.minX - wf.minX) / wf.width))
                    let y0 = max(0.0, min(1.0, (sampleRect.minY - wf.minY) / wf.height))
                    let x1 = max(x0, min(1.0, (sampleRect.maxX - wf.minX) / wf.width))
                    let y1 = max(y0, min(1.0, (sampleRect.maxY - wf.minY) / wf.height))
                    let w = max(1.0 / wf.width, x1 - x0)
                    let h = max(1.0 / wf.height, y1 - y0)
                    let norm = ScreenRect(x: min(x0, max(0, 1 - w)), y: min(y0, max(0, 1 - h)), width: min(1.0, w), height: min(1.0, h))
                    if let probe = try? await desktop.sampleColor(windowId: wid, normalizedRect: norm) {
                        hex = probe.hex
                    } else if let image = try? await desktop.capture(.window(app, windowId: wid)),
                              let med = ColourSample.median(in: image, rect: sampleRect) {
                        hex = ColourSample.hex(med)
                    } else {
                        throw DesktopError.failed("read color could not sample pixels at \(step.target?.description ?? "target")")
                    }
                } else if let image = try? await desktop.capture(.window(app, windowId: wid)),
                          let med = ColourSample.median(in: image, rect: sampleRect) {
                    hex = ColourSample.hex(med)
                } else {
                    throw DesktopError.failed("read color could not sample pixels at \(step.target?.description ?? "target")")
                }
                run.taintedVars[varName] = hex
                run.lastReadPreview = hex
                return .accessibility
            }
            if let el = r.element {
                if el.role == "AXSecureTextField" || el.subrole?.localizedCaseInsensitiveContains("secure") == true {
                    throw DesktopError.refused("refused to read text from a secure password field")
                }
                let raw: String
                if let v = el.value, !v.isEmpty {
                    raw = v
                } else if let t = el.title, !t.isEmpty {
                    raw = t
                } else if let vis = el.visibleText, !vis.isEmpty {
                    raw = vis
                } else if let desc = el.description, !desc.isEmpty {
                    raw = desc
                } else if let snap = run.snapshot {
                    let kids = WaitHub.inside(el, snap)
                    if kids.contains(where: { $0.role == "AXSecureTextField" || $0.subrole?.localizedCaseInsensitiveContains("secure") == true }) {
                        throw DesktopError.refused("refused to read container holding a secure password field")
                    }
                    raw = kids.compactMap { $0.value.flatMap({ $0.isEmpty ? nil : $0 }) ?? $0.title }.joined(separator: " ")
                } else {
                    raw = ""
                }
                run.taintedVars[varName] = String(raw.prefix(WaitHub.shownValueLimit))
            } else if let mark = r.visualMark, let ocr = mark.ocrText {
                run.taintedVars[varName] = String(ocr.prefix(WaitHub.shownValueLimit))
            } else if let frame = r.frame, !frame.isEmpty {
                let boxes = (try? await desktop.ocr(frame, in: app)) ?? []
                run.taintedVars[varName] = String(boxes.map(\.text).joined(separator: " ").prefix(WaitHub.shownValueLimit))
            } else {
                run.taintedVars[varName] = ""
            }
            let captured = run.taintedVars[varName] ?? ""
            let oneLine = captured.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
            run.lastReadPreview = oneLine.count > 60 ? String(oneLine.prefix(60)) + "…" : oneLine
            return .accessibility
        case .press where Self.picksGoalColour(resolved, run), .click where Self.picksGoalColour(resolved, run):
            // Opening a colour well to pick the one colour the goal names: the executor sets it exactly instead.
            return try await ColourPanel.set(well: resolved!.element!, to: Self.goalColour(run.request.goal)!, engine: self, run: run)
        case .press:
            if run.pressThroughQueue, let r = resolved {
                let mode = try await perform(.click(Self.clickPoint(r, app: app, in: run.snapshot))).mode
                try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
                return mode
            }
            // A press that would only toggle in Qt is delivered as a click also where the queue asked for none;
            // a visible Qt push button is clicked unless a modifier key is held (which would make it a modified click).
            if let r = resolved, let el = r.element, Self.needsPointerClick(el, app: app, in: run.snapshot),
               (["AXCheckBox", "AXRadioButton"].contains(el.role) || (run.target?.held ?? []).isEmpty) {
                _ = try point()
                return try await perform(.click(Self.clickPoint(r, app: app, in: run.snapshot))).mode
            }
            if preference == .foreground, run.request.delivery != .foreground, let r = resolved, r.element?.frame != nil,
               let role = r.element?.role, Self.clickableRoles.contains(role) {
                let mode = try await perform(.click(r.point)).mode
                try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
                return mode
            }
            if let r = resolved, let h = r.handle, let el = r.element,
               el.actions.contains("AXPress") || Self.pressRoles.contains(el.role) || Self.unlistedPressRoles.contains(el.role) {
                let mode = try await perform(.press(h)).mode
                try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
                return mode
            }
            let mode = try await perform(.click(try point())).mode
            try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
            return mode
        case .click where !(step.modifiers ?? []).isEmpty:
            // A click with modifiers held (extend a selection, add to it) is that gesture, never a plain press.
            return try await perform(.click(try point(), modifiers: step.modifiers ?? [])).mode
        case .click where resolved?.outsideWindow == true && resolved?.handle != nil && resolved?.element?.actions.contains("AXPress") == true:
            // Scrolled out of view without an enclosing AXScrollArea, a control that takes a press is pressed where
            // the pointer cannot reach it, once the input before it has been handled.
            if let el = resolved?.element, ["AXCheckBox", "AXRadioButton"].contains(el.role), Self.needsPointerClick(el, app: app, in: run.snapshot) {
                throw DesktopError.failed("\(el.role) \"\(el.label ?? el.ref)\" is out of view, and pressing it through accessibility would only toggle it: scroll it into view first")
            }
            await settleInput(run)
            return try await perform(.press(resolved!.handle!)).mode
        case .click:
            // A click on a value control sets it where it lands (a slider spin box); to type into it, it is focused instead.
            if let el = resolved?.element, ["AXIncrementor", "AXSlider"].contains(el.role), let h = resolved?.handle,
               run.nextStep.map({ [.type, .key].contains($0.action) }) == true {
                await settleInput(run)
                if try await perform(.focus(h)).honored == true { return .accessibility }
            }
            // In the background a button is pressed through accessibility, which reaches a window that is not key; with
            // real input (`foreground`) a click is a click.
            if preference != .foreground, let r = resolved, let h = r.handle, let el = r.element, Self.pressRoles.contains(el.role),
               el.actions.contains("AXPress"), !Self.needsPointerClick(el, app: app, in: run.snapshot) {
                await settleInput(run)
                return try await perform(.press(h)).mode
            }
            if let r = resolved, r.element.map({ Self.needsPointerClick($0, app: app, in: run.snapshot) }) == true {
                _ = try point()
                return try await perform(.click(Self.clickPoint(r, app: app, in: run.snapshot))).mode
            }
            let mode = try await perform(.click(try point())).mode
            try await confirmRow(resolved, run: run) { _ = try await perform(.click(try point())) }
            // The click gives a text field the keyboard a moment later. Keys that follow at once would still go to
            // whatever had it before (the document, where they are commands), so the field is waited for.
            if let el = resolved?.element, Self.isTextInput(el), let snap = run.snapshot, snap.id == resolved?.handle?.snapshotId,
               run.nextStep.map({ [.type, .key, .paste, .keydown].contains($0.action) && $0.target == nil }) == true {
                let field = Target(ref: el.ref, anchor: .element(Resolver.fingerprint(of: el, in: snap)))
                if await waits.wait(.focused(field), app: app, timeoutMs: min(600, max(150, run.remainingMs))).satisfied { run.stale = true }
            }
            return mode
        case .dclick:
            return try await perform(.click(try point(), count: 2, modifiers: step.modifiers ?? [])).mode
        case .rclick:
            return try await perform(.click(try point(), button: .right, modifiers: step.modifiers ?? [])).mode
        case .hover:
            let dwellMs = Self.hoverDwellMs(step)
            let mode = try await perform(.hover(try point(), dwellMs: 0), .foreground).mode
            if dwellMs > 0 {
                try await Self.sleepCancellable(ms: dwellMs)
            }
            return mode
        case .focus:
            if !run.explicit, let reason = Self.misnamedSearchField(step, resolved, goal: run.request.goal) { throw DesktopError.refused(reason + ", so it was not focused") }
            if let h = resolved?.handle {
                let o = try await perform(.focus(h))
                if o.honored == true { return o.mode }
            }
            let mode = try await perform(.click(try point())).mode
            // Keys that follow go wherever focus is: a focus step that did not take must stop the program. Some toolkits
            // (WebKit, Electron) refuse the focus write although the click focused the field: where focus is decides.
            if let h = resolved?.handle, try await perform(.focus(h)).honored != true {
                var landed = false
                if let el = resolved?.element, let snap = run.snapshot, snap.id == h.snapshotId {
                    let fp = Resolver.fingerprint(of: el, in: snap)
                    landed = await waits.wait(.focused(Target(ref: el.ref, anchor: .element(fp))), app: app, timeoutMs: min(800, max(200, run.remainingMs))).satisfied
                }
                if !landed {
                    let hint = run.snapshot.flatMap { s in step.target.flatMap { TargetHints.focusHint(for: $0, in: s) } } ?? ""
                    throw DesktopError.failed("\(step.target?.description ?? "the target") did not take keyboard focus\(hint)")
                }
                run.stale = true
            }
            return mode
        case .type, .set:
            var step = step, resolved = resolved
            // A colour well's value cannot be written: it is set through the shared Colors panel.
            if step.action == .set, let el = resolved?.element, el.role == "AXColorWell", let rgb = ColourSample.parse(step.text ?? "") {
                return try await ColourPanel.set(well: el, to: rgb, engine: self, run: run)
            }
            if !run.explicit, let reason = Self.misnamedSearchField(step, resolved, goal: run.request.goal) { throw DesktopError.refused(reason + ", so nothing was written") }
            // Where keyboard focus is now, looked up once for all the checks below.
            var focusLook: Snapshot?
            func focusProbe() async -> Snapshot? {
                if focusLook == nil { focusLook = try? await freshSnapshot(run) }
                return focusLook
            }
            // A new window (another document) took focus after the plan was made: a target in a window that lost focus is
            // the old document, which the plan did not mean once it opened a new one. Replan from what is in front.
            if let el = resolved?.element, let w = el.windowRef, let snap = run.snapshot, let focusedNow = snap.windows.first(where: \.isFocused),
               focusedNow.ref != w, snap.window(w)?.isFocused == false, let planned = run.planningSnapshot?.windows.first(where: \.isFocused),
               Self.windowIdentity(planned) != Self.windowIdentity(focusedNow), !SystemDialogs.isPath(step.text ?? "") {
                throw DesktopError.refused("\(step.target?.description ?? "the target") is in a window that lost focus to \"\(focusedNow.title)\" since the plan was made, so nothing was typed")
            }
            // A path a step aims at the Go-to-folder field itself is that field's text, entered as written.
            // So is one typed while that field has the keyboard (the caller opened the sheet itself).
            let pathSnap = SystemDialogs.isPath(step.text ?? "") && !SystemDialogs.isGoToField(resolved?.element) ? try await currentSnapshot(run) : nil
            let pathField = pathSnap.flatMap { snap in resolved ?? snap.elements.first(where: \.focused).map { Resolver.resolved($0, snap, via: "focused") } }
            if let snap = pathSnap, !SystemDialogs.isGoToField(pathField?.element) {
                let field = pathField
                if SystemDialogs.openPanelWindow(in: snap) != nil {
                    let mode = try await SystemDialogs.openPath(step.text ?? "", engine: self, run: run)
                    run.openedThroughPanel = true
                    return mode
                }
                let nameField = field.flatMap { SystemDialogs.isSavePanelField($0.element, in: snap) ? $0 : nil }
                    ?? snap.elements.first { $0.identifier == "saveAsNameTextField" }.map { Resolver.resolved($0, snap, via: "save panel") }
                if let nameField {
                    return try await SystemDialogs.enterPath(step.text ?? "", field: nameField, engine: self, run: run)
                }
            }
            var value = step.text ?? ""
            // Typing a word the goal names into text that already holds it inserts a second copy; a goal that acts on the
            // word (make it bold, colour it) wants it selected.
            if step.action == .type, Self.duplicatesNamedText(value, goal: run.request.goal) {
                var field = resolved?.element
                if field == nil { field = await focusProbe().flatMap(Self.focusedElement) }
                if let field, ["AXTextArea", "AXTextField"].contains(field.role), (field.value ?? "").contains(value), !Self.isSearchField(field),
                   !field.names.contains(where: { n in UIWords.groups.first { $0[0] == "replace" }!.contains { Resolver.fold(n).hasPrefix(Resolver.fold($0)) } }) {
                    throw DesktopError.refused("typing \"\(Self.quoted(value))\" would insert a second copy into text that already holds it; to act on the existing text, select it (select T \"\(Self.quoted(value))\")")
                }
            }
            var selectedCell = false
            if resolved == nil, step.action == .type { await settleInput(run) }
            if resolved == nil, step.action == .type, run.fieldMayOpen, value.contains(where: { !$0.isNewline && $0 != "\t" }) { await awaitTextFocus(run) }
            // The click before this was aimed at a text field: typing must not go into another field that kept focus.
            if resolved == nil, step.action == .type, run.typingTarget != nil, let snap = await focusProbe(),
               let reason = Self.focusMissedAimedField(run.typingTarget, in: snap) {
                throw DesktopError.refused(reason + ", so nothing was typed")
            }
            if resolved == nil, step.action == .type, !run.explicit, let snap = await focusProbe(), let f = Self.focusedElement(snap),
               Self.isSearchField(f), !Self.mentionsSearch(run.request.goal),
               !(Self.isAddress(value) && Self.statedInGoal(value, run.request.goal)), !Self.findsTextToChange(value, run.request.goal) {
                throw DesktopError.refused("keyboard focus is in a search or filter field (\(f.names.first ?? f.role)), which the goal does not ask to use")
            }
            // A focused button takes no text: the letters would reach the app's shortcuts.
            if resolved == nil, step.action == .type, !run.explicit, let snap = await focusProbe() {
                if let f = Self.focusedElement(snap), Self.takesNoText.contains(f.role) {
                    throw DesktopError.refused("keyboard focus is on \(f.label.map { "\"\($0)\"" } ?? "a control") (\(f.role)), which takes no text, so nothing was typed; focus a text field first")
                }
                // A name the goal gives is meant for a text field; on a non-text surface its letters may trigger shortcuts.
                if value.contains(where: \.isLetter), Self.statedInGoal(value, run.request.goal), Self.focusIsNonTextSurface(snap) {
                    throw DesktopError.refused("no text field has keyboard focus (it is on a non-text document surface, where letters act as shortcuts), so \"\(Self.quoted(value))\" was not typed; open the field first and check that it appears")
                }
            }
            // A number typed into a field that shows a number (a spin box, a quantity) is its new value.
            if step.action == .type, Self.isNumber(value) {
                let snap = resolved == nil ? await focusProbe() : run.snapshot
                if let field = resolved?.element ?? snap.flatMap(Self.focusedElement), let snap, Self.replacesNumber(value, in: field) {
                    if resolved == nil { resolved = Resolver.resolved(field, snap, via: "focused") }
                    let keys = Self.trailingKeys(value)
                    if !keys.isEmpty {
                        if let r = resolved, let el = r.element, !el.focused {
                            let known = run.snapshot.flatMap { $0.id == r.handle?.snapshotId ? Resolver.fingerprint(of: el, in: $0) : nil }
                            guard try await takeKeyboard(r, fingerprint: known).focused else {
                                throw DesktopError.failed("\(step.target?.description ?? "the field") did not take keyboard focus, so nothing was typed")
                            }
                            await settleInput(run)
                        }
                        var number = step
                        number.action = .set
                        number.text = String(value.dropLast(keys.count))
                        let following = run.nextStep
                        run.nextStep = Step(id: step.id, action: .key, text: keys[0].key)
                        defer { run.nextStep = following }
                        var mode = try await act(number, resolved: resolved, destination: destination, app: app, window: window,
                                                 preference: preference, run: run)
                        for key in keys { mode = try await perform(.key(key)).mode }
                        if let check = run.deferredCheck {
                            run.deferredCheck = nil
                            let o = await run.measureWait { await waits.wait(check, app: run.app, timeoutMs: min(2500, max(200, run.remainingMs))) }
                            run.stale = true
                            if !o.satisfied { run.appliedUnverified = "after committing the typed number, \(o.detail ?? "\(check) not met")" }
                        }
                        return mode
                    }
                    step.action = .set
                }
            }
            let fingerprint = resolved?.element.flatMap { el in run.snapshot.flatMap { $0.id == resolved?.handle?.snapshotId ? Resolver.fingerprint(of: el, in: $0) : nil } }
            if step.action == .set, let el = resolved?.element {
                if TextEntryController.alreadyShowsExactValue(TextEntryController.effectiveControlValue(el), wanted: value) {
                    return .accessibility
                }
                value = TextEntryController.localizeNumericValue(value, fieldValue: el.value, role: el.role)
            }
            let typedOnly = step.action == .set && resolved?.element.map { el in run.snapshot.map { Self.mustBeTyped(el, app: app, in: $0) } ?? false } == true
            if step.action == .set, let r = resolved, let el = r.element,
               ["AXPopUpButton", "AXMenuButton"].contains(el.role) {
                if let mode = try await choosePopupItem(r, value: value, fingerprint: fingerprint) {
                    return mode
                }
                let web = run.snapshot.map { Self.inWebArea(el, $0) } ?? false
                if let h = r.handle {
                    let mark = waits.events(app)
                    let o = try await perform(.setValue(h, value))
                    if o.honored == true,
                       try await valueTook(fingerprint, value, handle: h, run: run, since: mark, readbackMs: 250) != false {
                        return o.mode
                    }
                    if o.honored != true,
                       try await valueTook(fingerprint, value, handle: h, run: run, since: mark, readbackMs: 250) == true {
                        return o.mode
                    }
                }
                if el.role == "AXPopUpButton", web {
                    // Web `<select>` popups whose native menu renders outside the app's AX tree: focus/click the
                    // popup button, type the target value prefix + Return, and verify via `valueTook`.
                    let typePrefix = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24))
                    var openedByFocus = false
                    var mode: DeliveryMode = .background
                    if let h = r.handle, try await perform(.focus(h)).honored == true {
                        openedByFocus = true
                        mode = .accessibility
                    } else if el.frame != nil {
                        mode = try await perform(.click(try point())).mode
                    } else if let h = r.handle {
                        mode = try await perform(.press(h)).mode
                    }
                    await settleInput(run)
                    let typeMark = waits.events(app)
                    if !typePrefix.isEmpty {
                        mode = try await perform(.type(typePrefix)).mode
                    }
                    run.stale = true
                    if openedByFocus,
                       try await valueTook(fingerprint, value, handle: r.handle, run: run, since: typeMark, readbackMs: 120) == true {
                        return mode
                    }
                    let retMark = waits.events(app)
                    mode = try await perform(.key(KeyCombo(key: "return"))).mode
                    run.stale = true
                    if try await valueTook(fingerprint, value, handle: r.handle, run: run, since: retMark, readbackMs: 300) == true {
                        return mode
                    }
                    if openedByFocus, el.frame != nil {
                        _ = try await perform(.click(try point()))
                        await settleInput(run)
                        if !typePrefix.isEmpty {
                            _ = try await perform(.type(typePrefix))
                        }
                        let ret2Mark = waits.events(app)
                        mode = try await perform(.key(KeyCombo(key: "return"))).mode
                        run.stale = true
                        if try await valueTook(fingerprint, value, handle: r.handle, run: run, since: ret2Mark, readbackMs: 300) == true {
                            return mode
                        }
                    }
                    let shown = run.lastShownValue ?? ""
                    throw DesktopError.failed("\(step.target?.description ?? "the popup button") shows \"\(Self.quoted(shown))\" after selecting \"\(Self.quoted(value))\"")
                }
                if let shown = run.lastShownValue, !shown.isEmpty, !WaitHub.shows(shown, value) {
                    throw DesktopError.failed("\(step.target?.description ?? el.role) shows \"\(Self.quoted(shown))\" after selecting \"\(Self.quoted(value))\"")
                }
                let hint = run.snapshot.flatMap { s in step.target.flatMap { TargetHints.focusHint(for: $0, in: s) } } ?? ""
                throw DesktopError.failed("\(step.target?.description ?? el.role) did not open a selectable menu for \"\(Self.quoted(value))\"\(hint)")
            }
            var comboAlreadyFocused = false
            if step.action == .set, let r = resolved, let el = r.element, el.role == "AXComboBox" {
                let web = run.snapshot.map { Self.inWebArea(el, $0) } ?? false
                let hasInnerEditor = run.snapshot.map { s in s.elements.contains { $0.parentRef == el.ref && $0.role == "AXTextField" } } ?? false
                if !hasInnerEditor {
                    // Non-editable dropdown combo boxes (e.g. Qt QComboBox): always try popup selection first rather than
                    // skipping it when AXFocus succeeds, and never fall through to raw typing if selection readback mismatches.
                    if let mode = try await choosePopupItem(r, value: value, fingerprint: fingerprint) {
                        return mode
                    }
                    if let h = r.handle {
                        let mark = waits.events(app)
                        let o = try await perform(.setValue(h, value))
                        if o.honored == true,
                           try await valueTook(fingerprint, value, handle: h, run: run, since: mark, readbackMs: 250) != false {
                            return o.mode
                        }
                        if let shown = run.lastShownValue, !shown.isEmpty, !WaitHub.shows(shown, value) {
                            throw DesktopError.failed("\(step.target?.description ?? "the combo box") shows \"\(Self.quoted(shown))\" after selecting \"\(Self.quoted(value))\"")
                        }
                    }
                    let hint = run.snapshot.flatMap { s in step.target.flatMap { TargetHints.focusHint(for: $0, in: s) } } ?? ""
                    throw DesktopError.failed("\(step.target?.description ?? "the combo box") did not open a selectable list or take keyboard focus\(hint)")
                }
                comboAlreadyFocused = el.focused
                if !web, !comboAlreadyFocused, let h = r.handle {
                    comboAlreadyFocused = try await perform(.focus(h)).honored == true
                }
            }
            if step.action == .set, !typedOnly, let h = resolved?.handle {
                let mark = waits.events(app)
                let o = try await perform(.setValue(h, value))
                if o.honored == true, try await valueTook(fingerprint, value, handle: h, run: run, since: mark, probeFirst: true) != false { return o.mode }
                if o.honored != true, try await valueTook(fingerprint, value, handle: h, run: run, since: mark, probeFirst: true) == true { return o.mode }
            }
            if step.action == .set, let r = resolved, let el = r.element, el.role == "AXSlider" {
                guard let target = Self.parseSliderNumber(value) else {
                    throw DesktopError.failed("\(step.target?.description ?? "the slider") requires a numeric value, got \"\(Self.quoted(value))\"")
                }
                _ = try point()
                guard let frame = el.frame, !frame.isEmpty else {
                    throw DesktopError.failed("\(step.target?.description ?? "the slider") has no readable frame for proportional adjustment")
                }
                let bounds = Self.sliderBounds(target: target, currentValue: el.value)
                let frac = max(0.0, min(1.0, (target - bounds.min) / max(1e-9, bounds.max - bounds.min)))
                let clickPt = Self.sliderClickPoint(frame: frame, fraction: frac)
                let clickMark = waits.events(app)
                var mode = try await perform(.click(clickPt)).mode
                run.stale = true
                let initialTook = try await valueTook(fingerprint, value, handle: r.handle, run: run, since: clickMark, readbackMs: 150)
                if initialTook != false { return mode }
                var shownStr = run.lastShownValue
                if shownStr == nil, let h = r.handle, let live = await desktop.refresh(h, app: app) {
                    shownStr = TextEntryController.effectiveControlValue(live)
                }
                if var cur = Self.parseSliderNumber(shownStr), !WaitHub.shows(shownStr, value) {
                    var prevVal: Double?
                    var focusedForArrows = false
                    for _ in 0..<8 {
                        try OperationContext.checkLive()
                        let diff = target - cur
                        if abs(diff) < 1e-9 || WaitHub.shows(shownStr, value) { return mode }
                        let arrow = diff > 0 ? "right" : "left"
                        let keyMark = waits.events(app)
                        mode = try await perform(.key(KeyCombo(key: arrow))).mode
                        run.stale = true
                        if try await valueTook(fingerprint, value, handle: r.handle, run: run, since: keyMark, readbackMs: 0) == true {
                            return mode
                        }
                        let nextShown = run.lastShownValue
                        guard let nextVal = Self.parseSliderNumber(nextShown) else { break }
                        if nextVal == cur {
                            if !focusedForArrows, let h = r.handle {
                                focusedForArrows = true
                                _ = try? await perform(.focus(h))
                                continue
                            }
                            break
                        }
                        // Avoid thrashing back and forth if the slider's step granularity cannot represent `target`.
                        if let prev = prevVal, nextVal == prev { break }
                        prevVal = cur
                        cur = nextVal
                        shownStr = nextShown
                    }
                }
                let finalShown = run.lastShownValue ?? shownStr ?? ""
                throw DesktopError.failed("\(step.target?.description ?? "the slider") shows \"\(Self.quoted(finalShown))\" after setting \"\(Self.quoted(value))\"")
            }
            var typePreference = preference
            if let r = resolved, !comboAlreadyFocused, step.action == .set || !(r.element?.focused ?? false) {
                var (focused, cell) = try await takeKeyboard(r, fingerprint: fingerprint)
                selectedCell = cell
                await settleInput(run)
                if step.action == .type, let el = r.element, el.role == "AXTextField", !el.focused, Self.isNavigableURLInput(value) {
                    func matchesURLField(_ live: UIElement) -> Bool {
                        if live.ref == el.ref || Self.sameField(live, el) { return true }
                        guard Self.isTextInput(live), live.windowRef == nil || el.windowRef == nil || live.windowRef == el.windowRef else { return false }
                        if let id = el.identifier, !id.isEmpty, live.identifier == id { return true }
                        let elNames = Set(el.names.map(Resolver.fold).filter { !$0.isEmpty })
                        return !elNames.isEmpty && live.names.contains(where: { elNames.contains(Resolver.fold($0)) })
                    }
                    func fieldHasLiveFocus() async -> Bool {
                        if let h = r.handle, let live = await desktop.refresh(h, app: app), live.focused { return true }
                        if let liveFocused = await desktop.focusedElement(app), matchesURLField(liveFocused) { return true }
                        return false
                    }
                    var liveFocused = await fieldHasLiveFocus()
                    if !focused || !liveFocused {
                        focused = false
                        // Retry 1: browser standard address-bar shortcut (`cmd+l`) under current delivery preference.
                        let bgMark = waits.events(app)
                        _ = try? await perform(.key(KeyCombo(key: "l", modifiers: [.command])))
                        _ = await waits.quiet(app, since: bgMark, quietMs: 40, minMs: 15, firstEventMs: 150, maxMs: 250)
                        liveFocused = await fieldHasLiveFocus()
                        if liveFocused {
                            focused = true
                            run.stale = true
                        }
                        // Retry 2: foreground `cmd+l` brings the browser key and selects the address bar cleanly.
                        if !focused, preference != .foreground {
                            let fgKeyMark = waits.events(app)
                            _ = try? await perform(.key(KeyCombo(key: "l", modifiers: [.command])), .foreground)
                            _ = await waits.quiet(app, since: fgKeyMark, quietMs: 40, minMs: 15, firstEventMs: 150, maxMs: 250)
                            liveFocused = await fieldHasLiveFocus()
                            if liveFocused {
                                focused = true
                                typePreference = .foreground
                                run.stale = true
                            }
                        }
                        // Retry 3: foreground AX focus on the target address field.
                        if !focused, let h = r.handle {
                            let fgFocusMark = waits.events(app)
                            let fgFocus = try await perform(.focus(h), .foreground)
                            _ = await waits.quiet(app, since: fgFocusMark, quietMs: 30, minMs: 15, firstEventMs: 120, maxMs: 200)
                            liveFocused = await fieldHasLiveFocus()
                            if fgFocus.honored == true || liveFocused {
                                focused = true
                                typePreference = .foreground
                                run.stale = true
                            }
                        }
                        // Retry 4: foreground pointer click on the address field.
                        if !focused, el.frame != nil {
                            let fgClickMark = waits.events(app)
                            _ = try? await perform(.click(try point()), .foreground)
                            _ = await waits.quiet(app, since: fgClickMark, quietMs: 40, minMs: 15, firstEventMs: 150, maxMs: 250)
                            liveFocused = await fieldHasLiveFocus()
                            if liveFocused {
                                focused = true
                                typePreference = .foreground
                                run.stale = true
                            }
                        }
                    }
                }
                if !focused, step.action == .set, r.element?.role == "AXComboBox",
                   let mode = try await choosePopupItem(r, value: value, fingerprint: fingerprint) {
                    return mode
                }
                if !focused, let el = r.element, let h = r.handle, let snap = run.snapshot, Self.inWebArea(el, snap) {
                    let mark = waits.events(app)
                    let text = step.action == .type ? (el.value ?? "") + value : value
                    if try await perform(.setValue(h, text)).honored == true, try await valueTook(fingerprint, text, handle: h, run: run, since: mark) != false {
                        return .accessibility
                    }
                }
                if !focused, typedOnly, let h = r.handle {
                    let mark = waits.events(app)
                    if try await perform(.setValue(h, value)).honored == true, try await valueTook(fingerprint, value, handle: h, run: run, since: mark) != false {
                        return .accessibility
                    }
                }
                guard focused else {
                    let hint = run.snapshot.flatMap { s in step.target.flatMap { TargetHints.focusHint(for: $0, in: s) } } ?? ""
                    throw DesktopError.failed("\(step.target?.description ?? "the field") did not take keyboard focus, so nothing was typed\(hint)")
                }
            }
            if step.action == .set, !selectedCell, resolved?.element != nil {
                var now = await desktop.focusedElement(app)
                if now == nil, let look = try? await freshSnapshot(run) { now = Self.focusedElement(look) }
                guard let now, Self.isTextInput(now) else {
                    let hint = run.snapshot.flatMap { s in step.target.flatMap { TargetHints.focusHint(for: $0, in: s) } } ?? ""
                    throw DesktopError.failed("\(step.target?.description ?? "the field") did not take the keyboard for typing, so nothing was typed\(hint)")
                }
                if let wanted = resolved?.element, !Self.sameField(now, wanted) {
                    throw DesktopError.failed("the keyboard is in \(now.role) \"\((now.label ?? now.value ?? "").prefix(40))\", not in \(step.target?.description ?? "the field"), so nothing was typed")
                }
            }
            if step.action == .set, !selectedCell { _ = try await perform(.key(KeyCombo(key: "a", modifiers: [.command]))) }
            let replacing = step.action == .type && resolved == nil ? run.replacing : nil
            let editorHandle = replacing == nil ? nil : run.replacingHandle
            run.replacing = nil
            run.replacingHandle = nil
            if let editor = replacing {
                var holdsFocus: Bool?
                if let h = editorHandle, let now = await desktop.refresh(h, app: app) {
                    if now.focused {
                        holdsFocus = true
                    } else if let focused = await desktop.focusedElement(app) {
                        holdsFocus = Self.sameField(focused, now)
                    }
                }
                if holdsFocus == nil {
                    holdsFocus = (try? await freshSnapshot(run)).map { snap in Self.focusedElement(snap).map { Resolver.find(editor, in: snap)?.ref == $0.ref } ?? false } ?? false
                }
                guard holdsFocus == true else {
                    throw DesktopError.refused("the text editor lost keyboard focus before typing, so nothing was typed")
                }
            }
            let typed = waits.events(app)
            let mode: DeliveryMode
            do {
                mode = try await perform(.type(value), typePreference).mode
            } catch DesktopError.notDelivered(let reason) where replacing != nil {
                throw DesktopError.failed(reason)
            }
            if let editor = replacing {
                var shownVal: String?
                if let h = editorHandle, waits.events(app) > typed, let now = await desktop.refresh(h, app: app),
                   let v = now.value, Resolver.fold(v) == Resolver.fold(value) {
                    shownVal = v
                    run.stale = true
                } else {
                    _ = await waits.quiet(app, since: typed)
                    if let h = editorHandle, let now = await desktop.refresh(h, app: app) {
                        shownVal = now.value
                        run.stale = true
                    } else if let now = Resolver.find(editor, in: try await freshSnapshot(run)) {
                        shownVal = now.value
                    }
                }
                if let shownVal, Resolver.fold(shownVal) != Resolver.fold(value) {
                    throw DesktopError.failed("the editor shows \"\(Self.quoted(shownVal))\" after typing \"\(Self.quoted(value))\"")
                }
            }
            if step.action == .set, !selectedCell, Self.appliesOnCommit.contains(resolved?.element?.role ?? ""), run.nextStep.map(Self.isCommitKey) == true,
               let target = resolved.flatMap({ r in r.element.map { Target(ref: $0.ref, anchor: fingerprint.map { .element($0) }) } }) {
                run.deferredCheck = .valueEquals(target, value)
                return mode
            }
            var readbackMark = typed
            var postCommitReadbackMs: Double = app.toolkit != "appkit" ? 250 : 0
            if step.action == .set, !selectedCell, let el = resolved?.element, Self.appliesOnCommit.contains(el.role) {
                let inDialog = run.snapshot.flatMap { snap in el.windowRef.flatMap { Self.dialogContext($0, in: snap) } } != nil
                readbackMark = waits.events(app)
                postCommitReadbackMs = 250
                _ = try await perform(.key(KeyCombo(key: inDialog ? "tab" : "return")))
            }
            if step.action == .set, !selectedCell,
               let shownVal = try await valueTook(fingerprint, value, handle: resolved?.handle, run: run, since: readbackMark,
                                                  readbackMs: postCommitReadbackMs).flatMap({ $0 ? nil : run.lastShownValue ?? "" }) {
                throw DesktopError.failed("\(step.target?.description ?? "the field") shows \"\(Self.quoted(shownVal))\" after setting \"\(Self.quoted(value))\"")
            }
            return mode
        case .select:
            if let el = resolved?.element, ["AXPopUpButton", "AXComboBox", "AXMenuButton", "AXRadioGroup", "AXSlider"].contains(el.role) {
                throw DesktopError.refused("select marks text inside a text element; to choose \"\(Self.quoted(step.text ?? ""))\" in this \(el.role), use set \(step.target?.description ?? el.ref) \"\(Self.quoted(step.text ?? ""))\"")
            }
            let o = try await perform(.selectText(resolved?.handle, step.text ?? ""))
            if o.honored == false { throw DesktopError.failed(o.note ?? "the selection did not take") }
            return o.mode
        case .key:
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)) else { throw DesktopError.failed("bad key combo \(step.text ?? "")") }
            if !run.explicit, combo.modifiers.isEmpty, combo.key.lowercased() == "tab",
               let snap = try? await currentSnapshot(run), Self.focusIsNonTextSurface(snap) {
                throw DesktopError.refused("\(combo) would reach a non-text document surface, where it switches the app's view instead of moving between fields")
            }
            if combo.modifiers == [.command], combo.key.lowercased() == "a", run.nextStep?.action == .type, run.nextStep?.target == nil {
                await settleInput(run)
                let snap = try? await freshSnapshot(run)
                guard let snap, let editor = Self.focusedElement(snap), Self.isTextInput(editor) else {
                    if run.explicit, let snap,
                       Self.allowsExplicitSelectAllBeforeType(in: snap, lastCoordClick: explicitCoordClick(for: run)) {
                        return try await perform(.key(combo)).mode
                    }
                    throw DesktopError.refused("cmd+a before typing needs a text field with keyboard focus, and none has it")
                }
                let mode = try await perform(.key(combo)).mode
                run.replacing = Resolver.fingerprint(of: editor, in: snap)
                run.replacingHandle = ElementHandle(snapshotId: snap.id, ref: editor.ref)
                return mode
            }
            return try await perform(.key(combo)).mode
        case .menu:
            let paths = [step.menu ?? []] + (step.menuFallbacks ?? [])
            var lastNotFound: String?
            for (idx, path) in paths.enumerated() {
                if idx > 0 {
                    // Classify each fallback menu path through SafetyGate so no risky fallback bypasses gating.
                    var altStep = step
                    altStep.menu = path
                    var altIntent = SafetyGate.ActionIntent(step: altStep, app: app)
                    if !run.request.explicit {
                        altIntent.goal = ([run.request.goal, run.request.successCriterion].compactMap { $0 } + run.request.inputs.values.sorted()).joined(separator: "\n")
                    }
                    if let d = safety.classify(altIntent), !d.isLifted(by: run.request.allow) {
                        throw DesktopError.refused("fallback menu path '\(path.joined(separator: " › "))' requires \(d.risk.rawValue) permission: \(d.reason)")
                    }
                }
                do {
                    let o = try await perform(.menu(path))
                    if o.receipt == .uncertain, let reason = Self.blockedMenuReason(path, in: run.snapshot) {
                        throw DesktopError.failed(reason)
                    }
                    return o.mode
                } catch DesktopError.failed(let reason) where reason.hasPrefix("menu command is disabled") {
                    throw DesktopError.failed(Self.blockedMenuReason(path, in: run.snapshot) ?? reason)
                } catch DesktopError.failed(let reason) where reason.hasPrefix("menu command not found") {
                    if lastNotFound == nil { lastNotFound = reason }
                    continue
                }
            }
            let commands = (try? await desktop.menuIndex(run.app)) ?? []
            throw DesktopError.failed(MenuHints.notFound(step.menu ?? [], in: commands) ?? (lastNotFound ?? "menu command not found"))
        case .drag:
            guard let a = resolved?.point, let b = destination?.point else { throw DesktopError.failed("drag needs two targets") }
            guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { throw DesktopError.failed("the drag has no finite end points") }
            let n = min(2_000, max(8, Int(a.distance(to: b) / 6)))
            let nudge = ScreenPoint(x: a.x + (b.x > a.x ? 4 : -4), y: a.y + (b.y > a.y ? 4 : -4))
            let path = Array(repeating: a, count: 12) + Array(repeating: nudge, count: 12) + (0...n).map { i -> ScreenPoint in
                let t = Double(i) / Double(n)
                return ScreenPoint(x: nudge.x + (b.x - nudge.x) * t, y: nudge.y + (b.y - nudge.y) * t)
            } + Array(repeating: b, count: 36)
            return try await perform(.drag(path, modifiers: step.modifiers ?? [])).mode
        case .scroll:
            let snap = try await currentSnapshot(run)
            let p = resolved?.point ?? (snap.windows.first(where: \.isFocused)?.frame?.center ?? ScreenPoint(x: 0, y: 0))
            return try await perform(.scroll(p, dx: (step.amountX ?? 0) * 40, dy: (step.amount ?? 3) * 40, modifiers: step.modifiers ?? [])).mode
        case .wait:
            let pause = step.amount.map { $0.isFinite ? min(600_000, max(0, $0)) : 0 } ?? 300
            try? await Task.sleep(nanoseconds: UInt64(pause) * 1_000_000)
            try OperationContext.checkLive()
            return nil
        case .launch:
            try OperationContext.checkLive()
            let launched = try await desktop.launch(step.text ?? app.name)
            if safety.isDenied(launched) { throw DesktopError.refused("\(launched.name) is on the deny list") }
            run.app = launched
            if !run.touchedApps.contains(where: { $0.pid == launched.pid }) { run.touchedApps.append(launched) }
            run.target?.noteTouched(launched)
            run.target?.app = launched
            await waits.listen(launched)
            return nil
        case .activate:
            try OperationContext.checkLive()
            try await desktop.activate(app)
            return .foreground
        case .openFile:
            try OperationContext.checkLive()
            guard let rawPath = step.text?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty else {
                throw DesktopError.failed("open needs a file path")
            }
            if let issue = PlanDSL.openFileIssue(step) {
                throw DesktopError.refused("open: \(issue)")
            }
            if let d = safety.sensitivePathDecision(rawPath) {
                throw DesktopError.refused(d.reason)
            }
            let expanded = (rawPath as NSString).expandingTildeInPath
            try await desktop.openFile(path: expanded, inApp: app)
            run.stale = true
            return .accessibility
        case .draw:
            let (clamped, options) = try Self.drawing(step, resolved: resolved, in: run.snapshot, planning: run.planningSnapshot)
            // When caller leaves `speed` at default, pass `pacingMicros: nil` so the display's native refresh pacing
            // (`EventPoster.strokePacingMicros`, ~8.9 ms @ 120 Hz ProMotion) governs instead of a 12 ms clamp.
            let pacingMicros: Int? = step.options?["speed"] != nil ? Int((options.eventInterval * 1_000_000).rounded()) : nil
            return try await perform(.draw(clamped, pacingMicros: pacingMicros, modifiers: step.modifiers ?? [])).mode
        case .paste:
            let text = step.text ?? ""
            guard !text.isEmpty else { throw DesktopError.failed("paste needs a text") }
            if let r = resolved, !(r.element?.focused ?? false) {
                let fingerprint = r.element.flatMap { el in run.snapshot.flatMap { $0.id == r.handle?.snapshotId ? Resolver.fingerprint(of: el, in: $0) : nil } }
                let (focused, _) = try await takeKeyboard(r, fingerprint: fingerprint)
                run.stale = true
                await settleInput(run)
                if !focused, let el = r.element, let h = r.handle, let snap = run.snapshot, Self.inWebArea(el, snap) {
                    let mark = waits.events(app)
                    let value = (el.value ?? "") + text
                    if try await perform(.setValue(h, value)).honored == true, try await valueTook(fingerprint, value, handle: h, run: run, since: mark) != false {
                        return .accessibility
                    }
                }
                guard focused else {
                    let hint = run.snapshot.flatMap { s in step.target.flatMap { TargetHints.focusHint(for: $0, in: s) } } ?? ""
                    throw DesktopError.failed("\(step.target?.description ?? "the field") did not take keyboard focus, so nothing was pasted\(hint)")
                }
            }
            if resolved == nil {
                await settleInput(run)
                if run.typingTarget != nil, let snap = try? await freshSnapshot(run), let reason = Self.focusMissedAimedField(run.typingTarget, in: snap) {
                    throw DesktopError.refused(reason + ", so nothing was pasted")
                }
            }
            return try await perform(.paste(text)).mode
        case .keydown, .keyup:
            guard let combo = step.text.flatMap(KeyCombo.init(parsing:)) else { throw DesktopError.failed("bad key \(step.text ?? "")") }
            let mode = try await perform(step.action == .keydown ? .keyDown(combo) : .keyUp(combo)).mode
            if step.action == .keydown { run.target?.hold(combo) } else { run.target?.release(combo) }
            return mode
        case .frame:
            let snap = try await currentSnapshot(run)
            let newFrame: CanvasFrame
            if case .region(let regionId, _)? = step.target?.canvasTarget {
                guard let current = run.activeCanvas ?? shown.canvas(for: app) else {
                    throw DesktopError.failed("frame canvas = \(regionId) requires an active canvas frame; run look(overlay: \"canvas\") first")
                }
                guard let region = current.region(regionId) else {
                    throw DesktopError.failed("frame canvas = \(regionId): region \(regionId) not found in active canvas frame")
                }
                guard let win = snap.windows.first(where: { $0.windowId == current.windowId }),
                      let wf = win.frame, !wf.isEmpty else {
                    throw DesktopError.failed(Resolver.staleCanvasMessage)
                }
                let winNorm = current.windowNormalized(fromCanvasRect: region.normalizedRect)
                if let detected = try? await desktop.detectCanvasFrame(windowId: current.windowId, axFrames: [], explicitRect: winNorm) {
                    newFrame = detected
                } else {
                    newFrame = CanvasFrame(kind: .explicit, windowId: current.windowId, windowFrame: wf, normalizedRect: winNorm)
                }
            } else if let rectStr = step.options?["rect"] {
                let nums = rectStr.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard nums.count == 4, nums.allSatisfy(\.isFinite), nums[2] > 0, nums[3] > 0 else {
                    throw DesktopError.failed("frame canvas requires a valid normalized rect x,y,w,h")
                }
                let explicitRect = ScreenRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
                let win: WindowInfo? = {
                    if let t = step.target {
                        if let w = try? Resolver.window(t, in: snap, planning: run.planningSnapshot) { return w }
                        if let ref = t.ref, let w = snap.window(ref) { return w }
                    }
                    return snap.windows.first(where: \.isFocused) ?? snap.windows.first(where: \.isMain) ?? snap.windows.first
                }()
                guard let win, let wid = win.windowId, let wf = win.frame, !wf.isEmpty else {
                    throw DesktopError.failed("frame canvas could not find a visible window with a frame")
                }
                if let detected = try? await desktop.detectCanvasFrame(windowId: wid, axFrames: [], explicitRect: explicitRect) {
                    newFrame = detected
                } else {
                    newFrame = CanvasFrame(kind: .explicit, windowId: wid, windowFrame: wf, normalizedRect: explicitRect)
                }
            } else {
                throw DesktopError.failed("frame canvas needs w1@(x,y,w,h) or r#")
            }
            run.activeCanvas = newFrame
            if shown.last(app) != nil {
                shown.setCanvas(newFrame, for: app)
            } else {
                shown.set(snap, refs: Set(snap.windows.map(\.ref)), options: SnapshotOptions(), canvas: newFrame)
            }
            return .accessibility
        case .escalate, .call, .app, .conditional:
            return nil
        }
    }

    /// Roles of standard AX text fields that normally expose keyboard focus.
    private static let standardTextFieldRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXSecureTextField"]

    /// Standard non-text interactive controls whose focus indicates a regular widget rather than an opaque container.
    private static let standardNonContainerFocusedRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXTab", "AXSlider", "AXLink", "AXDisclosureTriangle", "AXSwitch",
    ]

    /// True when `w` is an open, walked, on-screen non-main popup, floating panel, or dialog window.
    static func isOpenNonMainPopupOrDialog(_ w: WindowInfo, in snap: Snapshot) -> Bool {
        guard !w.isMain, w.walked, w.placement == nil else { return false }
        if ["AXPopover", "AXSheet", "AXMenu", "AXDialog"].contains(w.role) { return true }
        if let sub = w.subrole,
           ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSystemFloatingWindow", "AXUnknown", "AXPopover"].contains(sub) {
            return true
        }
        if w.subrole != "AXStandardWindow" {
            if w.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            if snap.elements.contains(where: { $0.windowRef == w.ref && ["AXMenu", "AXMenuItem", "AXPopover"].contains($0.role) }) {
                return true
            }
        }
        return false
    }

    /// Explicit `act` allowance for `cmd+a` before untargeted `type` when AX reports no focused text input:
    /// (a) the focused window is custom-drawn (`ObservationRenderer.drawnWindows`),
    /// (b) an open non-main popup/floating/dialog window has zero `AXTextField`/`AXTextArea`/`AXSearchField` elements, or
    /// (c) an earlier step in this explicit run clicked a coordinate/mark target, focus is nil or a non-standard container,
    ///     and no `AXTextField`/`AXTextArea`/`AXSearchField` sits at that clicked point.
    static func allowsExplicitSelectAllBeforeType(
        in snap: Snapshot,
        lastCoordClick: (point: ScreenPoint, windowRef: String?)?
    ) -> Bool {
        if let w = snap.windows.first(where: \.isFocused)?.ref, ObservationRenderer.drawnWindows(snap).contains(w) {
            return true
        }
        guard !snap.truncated, !snap.unanswered else { return false }
        let hasOpaquePopup = snap.windows.contains { w in
            guard isOpenNonMainPopupOrDialog(w, in: snap) else { return false }
            return !snap.elements.contains { $0.windowRef == w.ref && standardTextFieldRoles.contains($0.role) }
        }
        if hasOpaquePopup { return true }
        if let click = lastCoordClick {
            let focused = focusedElement(snap)
            let focusIsNilOrNonStandardContainer = focused.map {
                !standardNonContainerFocusedRoles.contains($0.role) && !isTextInput($0)
            } ?? true
            if focusIsNilOrNonStandardContainer {
                let textFieldAtPoint = snap.elements.contains { el in
                    guard standardTextFieldRoles.contains(el.role), let frame = el.frame, frame.contains(click.point) else { return false }
                    if let wRef = click.windowRef, let elW = el.windowRef, elW != wRef { return false }
                    return true
                }
                if !textFieldAtPoint { return true }
            }
        }
        return false
    }

    /// Parses a finite numeric target or readback for an `AXSlider`, accepting plain numbers and single-unit strings
    /// (e.g. `"75"`, `"75%"`, `"0.5"`, `"75,5"`).
    static func parseSliderNumber(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = Double(trimmed), direct.isFinite { return direct }
        let readings = WaitHub.unitNumberReadings(trimmed).readings
        guard !readings.isEmpty else { return nil }
        if readings.count == 1, let only = readings.first {
            let d = NSDecimalNumber(decimal: only).doubleValue
            return d.isFinite ? d : nil
        }
        let dotStripped = trimmed.replacingOccurrences(of: ",", with: ".")
        if let direct = Double(dotStripped), direct.isFinite { return direct }
        if let first = readings.first {
            let d = NSDecimalNumber(decimal: first).doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    /// Infers slider `[min, max]` bounds: uses `0...1` only when `0 <= target <= 1` with `target != 0 && target != 1`
    /// and the current value shows a decimal in `0...1`; otherwise defaults to `0...100`.
    static func sliderBounds(target: Double, currentValue: String?) -> (min: Double, max: Double) {
        if target > 0, target < 1,
           let curRaw = currentValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           curRaw.contains(".") || curRaw.contains(","),
           let cur = parseSliderNumber(curRaw), cur >= 0, cur <= 1 {
            return (0.0, 1.0)
        }
        return (0.0, 100.0)
    }

    /// Proportional click point inside a slider track (`horizontal` when `width >= height`, `vertical` when `height > width`).
    static func sliderClickPoint(frame: ScreenRect, fraction: Double) -> ScreenPoint {
        let clamped = max(0.0, min(1.0, fraction))
        if frame.height > frame.width {
            let inset = min(6.0, frame.height * 0.05)
            let span = max(0.0, frame.height - 2.0 * inset)
            return ScreenPoint(x: frame.center.x, y: frame.maxY - inset - clamped * span)
        }
        let inset = min(6.0, frame.width * 0.05)
        let span = max(0.0, frame.width - 2.0 * inset)
        return ScreenPoint(x: frame.minX + inset + clamped * span, y: frame.center.y)
    }

    /// True when typed text ends with a newline and begins with an HTTP(S) URL (browser address bar navigation).
    static func isNavigableURLInput(_ value: String) -> Bool {
        guard value.hasSuffix("\n") || value.hasSuffix("\r") else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
    }

    /// Resolves a `hover` step's dwell duration in milliseconds (default `300` ms, clamped to `0...10_000` ms).
    static func hoverDwellMs(_ step: Step) -> Int {
        guard let raw = step.amount, raw.isFinite else { return PlanDSL.defaultHoverMs }
        return min(Int(PlanDSL.maxHoverMs), max(0, Int(raw.rounded())))
    }

    /// Sleeps up to `ms` milliseconds, waking immediately on `OperationContext` revocation or Swift `Task` cancellation.
    static func sleepCancellable(ms: Int) async throws {
        try OperationContext.checkLive()
        let clamped = min(Int(PlanDSL.maxHoverMs), max(0, ms))
        guard clamped > 0 else { return }
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            private var continuation: CheckedContinuation<Void, Never>?
            func wait(_ c: CheckedContinuation<Void, Never>) {
                let already: Bool = lock.withLock {
                    if done { return true }
                    continuation = c
                    return false
                }
                if already { c.resume() }
            }
            func wake() {
                let c: CheckedContinuation<Void, Never>? = lock.withLock {
                    guard !done else { return nil }
                    done = true
                    defer { continuation = nil }
                    return continuation
                }
                c?.resume()
            }
        }
        let gate = Gate()
        let signal = OperationContext.current?.signal
        let token = signal?.addRevocationWaiter { gate.wake() }
        let timer = Task {
            do { try await Task.sleep(nanoseconds: UInt64(clamped) * 1_000_000) } catch {}
            gate.wake()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { gate.wait($0) }
        } onCancel: {
            gate.wake()
        }
        timer.cancel()
        signal?.removeRevocationWaiter(token)
        try OperationContext.checkLive()
    }
}
