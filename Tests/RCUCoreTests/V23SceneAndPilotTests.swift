import Foundation
import Testing
@testable import RCUCore

@Suite struct V23SceneAndPilotTests {
    private func makeApp(pid: Int32 = 4242) -> AppRef {
        AppRef(name: "Fake", bundleId: "com.example.fake", pid: pid, version: "1.0", toolkit: "appkit")
    }

    private func makeSnapshot(pid: Int32 = 4242, windowId: UInt32 = 10, elements: [UIElement] = [],
                              truncated: Bool = false, unanswered: Bool = false) -> Snapshot {
        let app = makeApp(pid: pid)
        let win = WindowInfo(ref: "w1", title: "Doc", role: "AXWindow",
                             frame: ScreenRect(x: 0, y: 0, width: 800, height: 600),
                             isMain: true, isFocused: true, windowId: windowId)
        return Snapshot(id: 1, app: app, windows: [win], elements: elements,
                        focusedRef: elements.first(where: \.focused)?.ref,
                        truncated: truncated, unanswered: unanswered, durationMs: 0.1)
    }

    // MARK: - SceneGraphStore

    @Test func sceneGraphIsDemandDrivenAndPreservesDistinctEvidenceTypes() {
        let store = SceneGraphStore()
        #expect(!store.isWatched(pid: 4242))
        #expect(store.snapshot(for: 4242) == nil)

        // autoWatch: false does no work for unwatched apps.
        let snap = makeSnapshot(elements: [
            UIElement(ref: "e1", role: "AXButton", title: "Save",
                      frame: ScreenRect(x: 100, y: 100, width: 80, height: 30), enabled: true, windowRef: "w1"),
        ])
        let interval = ObservedInterval(startHostTimeNs: 100, endHostTimeNs: 150)
        #expect(store.ingestSnapshot(snap, interval: interval, autoWatch: false) == nil)
        #expect(!store.isWatched(pid: 4242))

        // Ingest AX and an overlapping visual mark — they must stay distinct entities (no privilege merging).
        let diff1 = store.ingestSnapshot(snap, interval: interval, autoWatch: true)
        #expect(diff1?.added.count == 2) // win + e1
        let mark = VisualMark(ref: "m1", windowId: 10,
                              windowFrame: ScreenRect(x: 0, y: 0, width: 800, height: 600),
                              normalizedRect: ScreenRect(x: 100.0 / 800.0, y: 100.0 / 600.0, width: 80.0 / 800.0, height: 30.0 / 600.0))
        _ = store.ingestVisualMarks([mark], pid: 4242, windowId: 10, interval: interval)
        let graph = store.snapshot(for: 4242)!
        let overlapping = graph.entities(intersecting: ScreenRect(x: 105, y: 105, width: 10, height: 10))
        let sources = Set(overlapping.map(\.source))
        #expect(sources.contains(.accessibility))
        #expect(sources.contains(.visualMark))
        let axBtn = graph.entity(forRef: "e1")!
        let visMark = graph.entity(forRef: "m1")!
        #expect(axBtn.id != visMark.id)
        #expect(axBtn.enabled == true)
        #expect(visMark.enabled == nil)

        // Truncated snapshot must NOT remove previously seen AX elements; it marks them stale instead.
        let truncated = makeSnapshot(elements: [], truncated: true)
        let diffTrunc = store.ingestSnapshot(truncated, interval: ObservedInterval(instantHostTimeNs: 200))
        #expect(diffTrunc?.removed.isEmpty == true)
        let afterTrunc = store.snapshot(for: 4242)?.entity(forRef: "e1")
        #expect(afterTrunc != nil)
        #expect(afterTrunc?.freshness.isFresh == false)

        store.unwatch(pid: 4242)
        #expect(!store.isWatched(pid: 4242))
    }

    @Test func sceneGraphBlocksDeliveryOnAXVsWindowServerModalConflict() {
        let store = SceneGraphStore()
        let snap = makeSnapshot(windowId: 10, elements: [
            UIElement(ref: "e1", role: "AXButton", title: "Save",
                      frame: ScreenRect(x: 100, y: 100, width: 80, height: 30), enabled: true, windowRef: "w1"),
        ])
        _ = store.ingestSnapshot(snap, interval: ObservedInterval(instantHostTimeNs: 10))
        // Clean WindowServer view: delivery allowed.
        let wsClean = [WindowRecord(windowId: 10, title: "Doc", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), zOrder: 0)]
        _ = store.ingestWindowServer(wsClean, pid: 4242, interval: ObservedInterval(instantHostTimeNs: 20))
        if case .failure(let c) = store.canDeliver(toRef: "e1", pid: 4242) {
            Issue.record("expected clean delivery, got conflict: \(c)")
        }

        // WindowServer reveals a modal sheet above window 10 while AX still reports Save enabled with no sheet.
        let wsWithSheet = [
            WindowRecord(windowId: 99, title: "Confirm", frame: ScreenRect(x: 200, y: 50, width: 400, height: 200),
                         layer: 3, isModalOrSheet: true, zOrder: 0),
            WindowRecord(windowId: 10, title: "Doc", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), zOrder: 1),
        ]
        _ = store.ingestWindowServer(wsWithSheet, pid: 4242, interval: ObservedInterval(instantHostTimeNs: 30))
        let blocked = store.canDeliver(toRef: "e1", pid: 4242)
        if case .failure(.modalSheetBlockingAX(let wid, let sheet, let ref)) = blocked {
            #expect(wid == 10 && sheet == 99 && ref == "e1")
        } else {
            Issue.record("expected modalSheetBlockingAX conflict, got \(blocked)")
        }
    }

    // MARK: - CallerView & ShadowPrefetcher

    @Test func callerViewStaysImmutableAcrossLiveUpdatesAndExpiresByTTL() {
        let store = SceneGraphStore()
        let snap1 = makeSnapshot(elements: [
            UIElement(ref: "e1", role: "AXButton", title: "Original",
                      frame: ScreenRect(x: 10, y: 10, width: 80, height: 24), windowRef: "w1"),
        ])
        _ = store.ingestSnapshot(snap1, interval: ObservedInterval(instantHostTimeNs: 10))
        let registry = CallerViewRegistry()
        let t0 = Date(timeIntervalSince1970: 1_000)
        let view = registry.publish(from: store, snapshot: snap1, disclosedRefs: ["w1", "e1"], ttlSeconds: 30, now: t0)

        // Mutate live SceneGraph: CallerView must still resolve "Original" and NOT expose "e2".
        let snap2 = makeSnapshot(elements: [
            UIElement(ref: "e1", role: "AXButton", title: "Changed",
                      frame: ScreenRect(x: 10, y: 10, width: 80, height: 24), windowRef: "w1"),
            UIElement(ref: "e2", role: "AXButton", title: "New",
                      frame: ScreenRect(x: 100, y: 10, width: 80, height: 24), windowRef: "w1"),
        ])
        _ = store.ingestSnapshot(snap2, interval: ObservedInterval(instantHostTimeNs: 20))

        let resolved1 = view.resolve("e1", now: t0.addingTimeInterval(5))
        if case .success(let ent) = resolved1 { #expect(ent.label == "Original") } else { Issue.record("expected Original") }
        #expect(view.resolve("e2", now: t0.addingTimeInterval(5)) == .failure(.unknownRef("e2")))
        #expect(view.resolve("e1", now: t0.addingTimeInterval(31)) == .failure(.expired(viewId: view.id)))
    }

    @Test func shadowPrefetchRunsReadOnlyStagesRespectsStructuralAndSuspension() async {
        final class FakeSource: ShadowPrefetchSource, @unchecked Sendable {
            let lock = NSLock()
            var calls: [String] = []
            func fetchWindowGeometry(pid: Int32) async -> [WindowRecord]? {
                lock.withLock { calls.append("geom") }
                return [WindowRecord(windowId: 10, title: "Canvas", frame: ScreenRect(x: 0, y: 0, width: 400, height: 300))]
            }
            func fetchDirtyMenus(pid: Int32) async -> [MenuCommand]? {
                lock.withLock { calls.append("menu") }
                return [MenuCommand(path: ["File", "Save"], enabled: true, shortcut: "cmd+s", checked: false, alternate: false)]
            }
            func fetchLowAXVisualMarks(pid: Int32, windowId: UInt32) async -> [VisualMark]? {
                lock.withLock { calls.append("marks") }
                return [VisualMark(ref: "m9", windowId: windowId,
                                   windowFrame: ScreenRect(x: 0, y: 0, width: 400, height: 300),
                                   normalizedRect: ScreenRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))]
            }
            func fetchHighResCrop(pid: Int32, windowId: UInt32, normalizedRect: ScreenRect) async -> Data? {
                lock.withLock { calls.append("crop") }
                return Data([0xFF, 0xD8, 0xFF])
            }
        }

        let store = SceneGraphStore()
        store.watch(AppIncarnation(pid: 4242))
        store.ingestDirtyRects([ScreenRect(x: 0.2, y: 0.2, width: 0.3, height: 0.3)],
                               pid: 4242, windowId: 10, stream: .healthy(instanceId: 1, epoch: 1))
        let views = CallerViewRegistry()
        let frozen = views.publish(from: store, snapshot: makeSnapshot(), disclosedRefs: ["w1"])
        let prefetcher = ShadowPrefetcher(store: store)

        // Full disclosure: all 4 stages run; CallerView remains untouched (no `m9`).
        let srcFull = FakeSource()
        await prefetcher.schedule(pid: 4242, privacy: .full, source: srcFull).value
        #expect(srcFull.lock.withLock { srcFull.calls } == ["geom", "menu", "marks", "crop"])
        #expect(prefetcher.cachedCrop(pid: 4242, windowId: 10) == Data([0xFF, 0xD8, 0xFF]))
        #expect(frozen.resolve("m9") == .failure(.unknownRef("m9")))

        // Structural disclosure: stops after geometry + menus (zero pixel/Vision stages).
        let srcStruct = FakeSource()
        await prefetcher.schedule(pid: 4242, privacy: .structural, source: srcStruct).value
        #expect(srcStruct.lock.withLock { srcStruct.calls } == ["geom", "menu"])

        // Suspended workflow: skips all stages completely.
        store.suspend(pid: 4242, reason: "password entry")
        let srcSusp = FakeSource()
        await prefetcher.schedule(pid: 4242, privacy: .full, source: srcSusp).value
        #expect(srcSusp.lock.withLock { srcSusp.calls }.isEmpty)
    }

    // MARK: - ObservationBundle, SSEPlanAccumulator, CircuitBreaker, PilotCoordinator & Ablation

    @Test func observationBundleStripsImagesUnderStructuralDisclosure() {
        let bundle = ObservationBundle(
            obsSeq: 3, baselineGen: 9, intentRevision: 2,
            app: makeApp(), goal: "Save", semanticDiff: "window w1",
            images: [ImageAttachment(kind: .keyframe, data: Data([1, 2, 3]))],
            privacy: .structural
        )
        let safe = bundle.redactedForOutbound()
        #expect(safe.images.isEmpty)
        #expect(safe.formattedPrompt().contains("structural (images omitted)"))
    }

    @Test func sseAccumulatorGatesExecutionAndRejectsEarly() {
        var acc = SSEPlanAccumulator()
        let e1 = acc.append("1 press @AXButton\"OK\"\n")
        if case .prefetchHint(let target) = e1 { #expect(target.hasPrefix("@AXButton")) } else { Issue.record("expected prefetchHint, got \(e1)") }
        #expect(!acc.hasNextBoundary)

        let e2 = acc.append("next: inspect dialog\n")
        if case .nextBoundaryReady = e2 { /* expected */ } else { Issue.record("expected nextBoundaryReady, got \(e2)") }
        #expect(acc.hasNextBoundary)

        var bad = SSEPlanAccumulator()
        let eBad = bad.append("1 launch \"Terminal\"\n")
        if case .rejectedEarly(let why) = eBad { #expect(why.contains("denied")) } else { Issue.record("expected early rejection for denied app, got \(eBad)") }
    }

    @Test func pilotCircuitBreakerAndCoordinatorEnforceGuards() {
        var breaker = PilotCircuitBreaker(maxConsecutiveRecoveries: 2)
        let r1 = breaker.recordRecovery(reason: "miss 1")
        #expect(!r1 && !breaker.isTripped)
        breaker.recordSuccess()
        #expect(breaker.consecutiveRecoveries == 0)
        _ = breaker.recordRecovery(reason: "miss 2")
        let r2 = breaker.recordRecovery(reason: "miss 3")
        #expect(r2 && breaker.isTripped)

        var safetyBreaker = PilotCircuitBreaker()
        safetyBreaker.recordSafetyBlock(reason: "delete")
        #expect(safetyBreaker.isTripped)

        var coord = PilotCoordinator(bounds: PilotChunkBounds(maxExpandedSteps: 3))
        let seq1 = coord.nextObservationSeq()
        let seq2 = coord.nextObservationSeq()
        let usage = PilotUsage(model: "gemini-4-live", latencyMs: 120)

        // Stale obsSeq rejected.
        let stale = coord.admitChunk(dsl: "1 press @AXButton\"OK\"", obsSeq: seq1, intentRevision: coord.intentRevision,
                                     isComplete: true, hasNextBoundary: false, usage: usage)
        if case .failure(.staleObservation) = stale { /* ok */ } else { Issue.record("expected staleObservation, got \(stale)") }

        // Incomplete SSE draft (no completion and no `next:`) rejected.
        let partial = coord.admitChunk(dsl: "1 press @AXButton\"OK\"", obsSeq: seq2, intentRevision: coord.intentRevision,
                                       isComplete: false, hasNextBoundary: false, usage: usage)
        if case .failure(.incompleteDraft) = partial { /* ok */ } else { Issue.record("expected incompleteDraft, got \(partial)") }

        // Exceeding expanded step cap (3) rejected.
        let tooLong = coord.admitChunk(dsl: "1 wait 1\n2 wait 1\n3 wait 1\n4 wait 1", obsSeq: seq2, intentRevision: coord.intentRevision,
                                       isComplete: true, hasNextBoundary: false, usage: usage)
        if case .failure(.exceedsBounds) = tooLong { /* ok */ } else { Issue.record("expected exceedsBounds, got \(tooLong)") }

        // Valid chunk admitted.
        let ok = coord.admitChunk(dsl: "1 press @AXButton\"OK\"", obsSeq: seq2, intentRevision: coord.intentRevision,
                                  isComplete: true, hasNextBoundary: false, usage: usage)
        if case .success(let chunk) = ok { #expect(chunk.expandedStepCount == 1) } else { Issue.record("expected success, got \(ok)") }

        // Bumping intent revision rejects stale intent.
        _ = coord.bumpIntentRevision()
        let oldIntent = coord.admitChunk(dsl: "1 press @AXButton\"OK\"", obsSeq: seq2, intentRevision: 1,
                                         isComplete: true, hasNextBoundary: false, usage: usage)
        if case .failure(.staleIntentRevision) = oldIntent { /* ok */ } else { Issue.record("expected staleIntentRevision, got \(oldIntent)") }
    }

    @Test func ablationPromotionGateChecksAllFourArmsAndThresholds() {
        let arms: [AblationPromotionGate.ArmMetrics] = [
            .init(arm: .baselineDo, tasksCompletedPerHour: 10, verifiedSuccessRate: 0.8, p50AdmitLatencyMs: 2000, p95AdmitLatencyMs: 4000),
            .init(arm: .doSSEAdaptive, tasksCompletedPerHour: 15, verifiedSuccessRate: 0.8, p50AdmitLatencyMs: 1600, p95AdmitLatencyMs: 3000),
            .init(arm: .statefulTextPilot, tasksCompletedPerHour: 35, verifiedSuccessRate: 0.75, p50AdmitLatencyMs: 650, p95AdmitLatencyMs: 1400),
            .init(arm: .statefulMultimodalPilot, tasksCompletedPerHour: 52, verifiedSuccessRate: 0.82, p50AdmitLatencyMs: 500, p95AdmitLatencyMs: 1200),
        ]
        #expect(AblationPromotionGate.evaluate(arms).promote)
        #expect(!AblationPromotionGate.evaluate(Array(arms.dropFirst())).promote)
        var weak = arms
        weak[3].tasksCompletedPerHour = 45
        #expect(!AblationPromotionGate.evaluate(weak).promote)
    }

    // MARK: - Local 120 Hz Visual Servoing (synthetic chase L4 at 400 pt/s, zero oracle geometry)

    private func renderDot(width: Int, height: Int, cx: Double, cy: Double, radius: Double,
                           origin: ScreenPoint = ScreenPoint(x: 0, y: 0), scale: Double = 1.0) -> CapturedImage {
        let pxW = Int((Double(width) * scale).rounded())
        let pxH = Int((Double(height) * scale).rounded())
        let pcx = (cx - origin.x) * scale
        let pcy = (cy - origin.y) * scale
        let pr = radius * scale
        var pixels = [UInt8](repeating: 255, count: pxW * pxH * 4)
        let r2 = pr * pr
        let x0 = max(0, Int(floor(pcx - pr - 1)))
        let x1 = min(pxW - 1, Int(ceil(pcx + pr + 1)))
        let y0 = max(0, Int(floor(pcy - pr - 1)))
        let y1 = min(pxH - 1, Int(ceil(pcy + pr + 1)))
        for y in y0...y1 {
            let dy = (Double(y) + 0.5) - pcy
            for x in x0...x1 {
                let dx = (Double(x) + 0.5) - pcx
                if dx * dx + dy * dy <= r2 {
                    let i = (y * pxW + x) * 4
                    pixels[i] = 245; pixels[i + 1] = 125; pixels[i + 2] = 25; pixels[i + 3] = 255
                }
            }
        }
        return CapturedImage(width: pxW, height: pxH, pixels: pixels, origin: origin, scale: scale)
    }

    @Test func visualServoIntercepts400PtPerSecMultiBounceRetinaDotFromPixelsAlone() {
        let origin = ScreenPoint(x: 120, y: 45)
        let bounds = ScreenRect(x: origin.x, y: origin.y, width: 220, height: 170)
        let radius = 14.0
        let speed = 400.0
        let angle = 0.62
        let vx0 = speed * cos(angle)
        let vy0 = speed * sin(angle)
        let start = ScreenPoint(x: origin.x + 70, y: origin.y + 60)

        // Independent step-wise oracle (does not call `VisualServoController.reflect`).
        func oraclePos(at t: Double) -> (pos: ScreenPoint, bounces: Int) {
            let minX = bounds.minX + radius, maxX = bounds.maxX - radius
            let minY = bounds.minY + radius, maxY = bounds.maxY - radius
            let steps = max(1, Int((t * 4800.0).rounded()))
            let h = t / Double(steps)
            var x = start.x, y = start.y, vx = vx0, vy = vy0
            var bounces = 0
            for _ in 0..<steps {
                x += vx * h; y += vy * h
                if x < minX { x = minX + (minX - x); vx = -vx; bounces += 1 }
                else if x > maxX { x = maxX - (x - maxX); vx = -vx; bounces += 1 }
                if y < minY { y = minY + (minY - y); vy = -vy; bounces += 1 }
                else if y > maxY { y = maxY - (y - maxY); vy = -vy; bounces += 1 }
            }
            return (ScreenPoint(x: x, y: y), bounces)
        }

        // Verify the simulated trajectory genuinely hits >= 2 walls within 1.5 s (180 frames at 120 Hz).
        #expect(oraclePos(at: 1.5).bounces >= 2)

        var servo = VisualServoController(tracker: ColorTargetTracker(red: 245, green: 125, blue: 25, tolerance: 35))
        let dt = 1.0 / 120.0
        let leadSec = 0.030
        var hits = 0
        var attempts = 0
        let sampleFrames: Set<Int> = [12, 35, 75, 115, 155]

        for frame in 0..<180 {
            let t = Double(frame) * dt
            let p = oraclePos(at: t).pos
            let img = renderDot(width: Int(bounds.width), height: Int(bounds.height),
                                cx: p.x, cy: p.y, radius: radius, origin: origin, scale: 2.0)
            let obs = servo.observe(image: img, at: t)
            #expect(obs != nil)
            if sampleFrames.contains(frame) {
                attempts += 1
                let predicted = servo.predictIntercept(leadTimeSec: leadSec, bounds: bounds, radius: radius)!
                let actual = oraclePos(at: t + leadSec).pos
                if hypot(predicted.x - actual.x, predicted.y - actual.y) <= radius * 1.15 { hits += 1 }
            }
        }
        #expect(attempts == sampleFrames.count)
        #expect(hits >= 4)

        // Out-of-order / duplicate timestamp must be ignored without overwriting position (P3-04).
        var filter = AlphaBetaFilter2D()
        filter.update(position: ScreenPoint(x: 10, y: 20), at: 1.0)
        filter.update(position: ScreenPoint(x: 30, y: 40), at: 2.0)
        let savedPos = filter.position
        let savedVel = filter.velocity
        filter.update(position: ScreenPoint(x: 999, y: 999), at: 1.5)
        filter.update(position: ScreenPoint(x: 888, y: 888), at: 2.0)
        #expect(filter.position == savedPos)
        #expect(filter.velocity == savedVel)
    }
}
