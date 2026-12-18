import Foundation

extension TaskEngine {
    /// The strokes of a `draw` step on screen, and how they are to be delivered. They fill the target itself (for a
    /// point inside a container, that container), and every point stays inside it: a stroke never reaches a
    /// neighbouring control.
    static func drawing(_ step: Step, resolved: ResolvedTarget?, in snap: Snapshot?, planning: Snapshot? = nil,
                        strokes bank: StrokeBank = .shared,
                        eventInterval: Double? = nil) throws -> (strokes: [Stroke], options: StrokeGeometry.Options) {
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
            } else if let eventInterval, eventInterval.isFinite, eventInterval > 0 {
                options.eventInterval = eventInterval
            }
            let rawData = (step.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if StrokeBank.isStrokeToken(rawData) {
                guard let decomposed = bank.resolve(rawData) else {
                    throw DesktopError.failed("stroke bank reference '\(rawData)' was not found (run decompose_image first or check the slice range)")
                }
                guard !decomposed.isEmpty else {
                    throw DesktopError.failed("stroke bank reference '\(rawData)' holds no strokes")
                }
                let refId = String(rawData.dropFirst().prefix(while: { $0 != ":" }))
                let ref = bank.get(refId)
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

    /// Live-guarded resolution of a native canvas target (`canvas`, `canvas@(u,v)`, `r#`, `r#@seed`):
    /// verifies active `CanvasFrame`, `windowId`, `windowFrame` (±2 pt), no covering modal/sheet,
    /// AND `await desktop.verifyCanvasBorder(...)`. Fails fast with an actionable refresh error if stale.
    func resolveCanvasTarget(_ target: Target, in snap: Snapshot, app: AppRef, run: Run) async throws -> ResolvedTarget {
        guard let canvas = run.activeCanvas ?? shown.canvas(for: app) else {
            throw ResolveError.notFound("\(target.description) (no active canvas frame for \(app.name); re-run look(overlay: \"canvas\") or bind via frame canvas = w1@(x,y,w,h))")
        }
        let resolved = try Resolver.resolveCanvasTarget(target, canvas: canvas, in: snap)
        let now = DispatchTime.now()
        let reuseVerified: Bool = {
            guard target.canvasTarget == .frame,
                  run.timeline.last?.step.action == .draw,
                  let cached = run.lastVerifiedCanvas,
                  cached.windowId == canvas.windowId,
                  abs(cached.windowFrame.x - canvas.windowFrame.x) <= 0.5,
                  abs(cached.windowFrame.y - canvas.windowFrame.y) <= 0.5,
                  abs(cached.windowFrame.width - canvas.windowFrame.width) <= 0.5,
                  abs(cached.windowFrame.height - canvas.windowFrame.height) <= 0.5,
                  !waits.windowsChanged(app, since: cached.windowEventMark) else { return false }
            let elapsedMs = Double(now.uptimeNanoseconds &- cached.at.uptimeNanoseconds) / 1e6
            return elapsedMs >= 0 && elapsedMs < 500.0
        }()
        if !reuseVerified {
            let mark = waits.events(app)
            let borderValid = await desktop.verifyCanvasBorder(windowId: canvas.windowId, frame: canvas)
            guard borderValid else {
                run.lastVerifiedCanvas = nil
                throw ResolveError.notFound(Resolver.staleCanvasMessage)
            }
            if target.canvasTarget == .frame {
                run.lastVerifiedCanvas = (canvas.windowId, canvas.windowFrame, now, mark)
            }
        }
        return resolved
    }

}
