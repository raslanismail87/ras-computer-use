import Foundation

extension TaskEngine {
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

        func scroll(_ action: PrimitiveAction) async throws {
            let outcome = try await desktop.perform(action, on: app, preference: preference, window: window)
            run.execution.executedOtherMutatingCount += 1
            if outcome.receipt == .uncertain { run.execution.hasUncertainReceipt = true }
        }

        // 1. Native AXScrollToVisible first.
        if let h = resolved.handle {
            let mark = waits.events(app)
            try? await scroll(.scrollToVisible(h))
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
                try await scroll(.scroll(scrollPoint, dx: dxDelta * 40, dy: dyDelta * 40))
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
                    try? await scroll(.scroll(scrollPoint, dx: 0, dy: nudgeY * 40))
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
