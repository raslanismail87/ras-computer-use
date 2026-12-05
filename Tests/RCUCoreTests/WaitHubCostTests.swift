import Foundation
import Testing
@testable import RCUCore

private func elapsedMs(_ start: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }

/// Runs `body` after `ms` on the side (the app reacting while a wait is under way).
private func later(_ ms: UInt64, _ body: @escaping @Sendable () -> Void) {
    Task {
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
        body()
    }
}

private final class SlowChecker: ScreenChecker, @unchecked Sendable {
    let ms: UInt64
    private let lock = NSLock()
    private var asked = 0
    var calls: Int { lock.withLock { asked } }
    init(ms: UInt64) { self.ms = ms }

    func check(_ question: String, app: AppRef, detail: Bool) async throws -> (pYes: Double, usage: ModelUsage) {
        lock.withLock { asked += 1 }
        try await Task.sleep(nanoseconds: ms * 1_000_000)
        return (0.95, ModelUsage(model: "fake-judge", latencyMs: Double(ms)))
    }
}

/// Answers after `ms` with a fixed probability.
private struct DelayedChecker: ScreenChecker {
    let ms: UInt64
    let pYes: Double
    func check(_ question: String, app: AppRef, detail: Bool) async throws -> (pYes: Double, usage: ModelUsage) {
        try await Task.sleep(nanoseconds: ms * 1_000_000)
        return (pYes, ModelUsage(model: "fake-judge", latencyMs: Double(ms)))
    }
}

/// A pixel watch over a region that never changes.
private final class StillWatch: RegionWatch, @unchecked Sendable {
    func wait(for signal: RegionSignal, quietMs: Int, timeoutMs: Int) async -> Bool {
        try? await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
        return false
    }
    func stop() async {}
}

@Suite struct WaitHubSnapshotTests {
    @Test func oneLookTakesOneSnapshotWhateverIsInFront() async {
        let d = ProbeDesktop()
        d.base.mutate { $0.elements = [el("e1", "AXTextField", "Name", value: "Example")] }
        let hub = WaitHub(d)
        #expect(await hub.evaluate(.valueEquals(Target(role: "AXTextField", label: "Name"), "Example"), app: d.app))
        #expect(!(await hub.evaluate(.exists(Target(label: "Missing")), app: d.app)))
        #expect(d.snapshots.count == 2)
        // A dialog in front is found in the same snapshot's window list, not by a second walk.
        d.base.mutate { s in
            s.windows[0].isFocused = false
            s.windows.append(WindowInfo(ref: "w2", title: "", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 100, y: 100, width: 300, height: 200), isFocused: true))
            s.elements.append(el("e2", "AXButton", "Create", window: "w2"))
        }
        #expect(await hub.evaluate(.exists(Target(role: "AXButton", label: "Create")), app: d.app))
        #expect(!(await hub.evaluate(.exists(Target(role: "AXButton", label: "Missing")), app: d.app)))
        #expect(d.snapshots.count == 4)
    }

    @Test func thePartsOfAConditionShareOneSnapshot() async {
        let d = ProbeDesktop()
        var field = el("e1", "AXTextField", "Name", value: "Example")
        field.focused = true
        d.base.mutate { $0.elements = [field, el("e2", "AXButton", "Save")]; $0.files = ["/tmp/ready"] }
        let hub = WaitHub(d)
        let all = Condition.all([.fileExists("/tmp/ready"), .exists(Target(label: "Save")), .all([.valueEquals(Target(ref: "e1"), "Example"), .focused(Target(ref: "e1"))]),
                                 .windowAppears("Main"), .gone(Target(label: "Missing"))])
        #expect(await hub.evaluate(all, app: d.app))
        #expect(d.snapshots.count == 1)
        // A part that needs no UI and does not hold settles the look without any snapshot.
        #expect(!(await hub.evaluate(.all([.exists(Target(label: "Save")), .fileExists("/tmp/missing")]), app: d.app)))
        #expect(d.snapshots.count == 1)
    }

    @Test func aWaitHandsOverTheSnapshotThatSatisfiedIt() async {
        let d = ProbeDesktop()
        d.base.mutate { $0.files = ["/tmp/ready"] }
        later(60) {
            d.base.mutate { $0.elements = [el("e7", "AXButton", "Done")] }
            d.base.emit(.layoutChanged)
        }
        let hub = WaitHub(d)
        let o = await hub.wait(.all([.fileExists("/tmp/ready"), .exists(Target(label: "Done"))]), app: d.app, timeoutMs: 2000)
        #expect(o.satisfied)
        #expect(o.snapshot?.elements.map(\.ref) == ["e7"])
        #expect(o.snapshot?.id == UInt64(d.snapshots.count), "the last snapshot taken is the one handed over")
        // Nothing to hand over when no full snapshot was needed, or when the wait went on to a visual answer.
        #expect(await hub.wait(.fileExists("/tmp/ready"), app: d.app, timeoutMs: 500).snapshot == nil)
        #expect(await hub.wait(.windowAppears("Main"), app: d.app, timeoutMs: 500).snapshot == nil)
        let judged = await WaitHub(d, checker: FakeChecker([0.95])).wait(.all([.exists(Target(label: "Done")), .check("ok?")]), app: d.app, timeoutMs: 3000)
        #expect(judged.satisfied && judged.snapshot == nil && judged.usage.count == 1)
        #expect(await hub.wait(.exists(Target(label: "Never")), app: d.app, timeoutMs: 60).snapshot == nil)
    }

    @Test func aDecoratedSnapshotIsTheOneHandedOver() async {
        let d = ProbeDesktop()
        d.base.mutate { $0.elements = [el("e1", "AXSlider", "Size")] }
        let hub = WaitHub(d)
        hub.decorate = { s in for i in s.elements.indices { s.elements[i].visibleText = "Size:" } }
        let o = await hub.wait(.exists(Target(label: "Size")), app: d.app, timeoutMs: 500)
        #expect(o.snapshot?.elements.first?.visibleText == "Size:")
    }
}

@Suite struct WaitHubRereadTests {
    static func typing(_ d: ProbeDesktop, after ms: UInt64 = 30, event: UIEventKind? = .valueChanged) {
        later(ms) {
            d.base.mutate { $0.elements[0].value = "42" }
            if let event { d.base.emit(event) }
        }
    }

    @Test func anElementTheCallerAlreadyFoundIsReadAgainWithoutAWalk() async throws {
        let d = ProbeDesktop()
        d.base.mutate { $0.elements = [el("e1", "AXTextField", "Amount", value: "4"), el("e2", "AXButton", "OK")] }
        let seed = try await d.snapshot(d.app, options: SnapshotOptions())
        let anchored = Target(ref: "e1", anchor: Resolver.anchor("e1", in: seed))
        let hub = WaitHub(d)
        Self.typing(d)
        let o = await hub.wait(.valueEquals(anchored, "42"), app: d.app, timeoutMs: 2000, from: seed)
        #expect(o.satisfied && o.snapshot == nil)
        #expect(d.snapshots.count == 1, "only the caller's own snapshot: \(d.snapshots.count - 1) taken while waiting")
        #expect(d.rereadCount >= 2)
    }

    @Test func withoutASeedTheFirstLookBindsTheElement() async {
        let d = ProbeDesktop()
        d.base.mutate { $0.elements = [el("e1", "AXTextField", "Amount", value: "4")] }
        Self.typing(d)
        let o = await WaitHub(d).wait(.valueEquals(Target(ref: "e1"), "42"), app: d.app, timeoutMs: 2000)
        #expect(o.satisfied)
        #expect(d.walks == 1 && d.rereadCount >= 1)
    }

    @Test func aDesktopThatCannotRereadFallsBackToTheSnapshot() async throws {
        let d = ProbeDesktop()
        d.rereads = false
        d.base.mutate { $0.elements = [el("e1", "AXTextField", "Amount", value: "4")] }
        let seed = try await d.snapshot(d.app, options: SnapshotOptions())
        Self.typing(d)
        let o = await WaitHub(d).wait(.valueEquals(Target(ref: "e1"), "42"), app: d.app, timeoutMs: 2000, from: seed)
        #expect(o.satisfied && o.snapshot?.elements.first?.value == "42")
        #expect(d.rereadCount == 0)
    }

    @Test func onlyElementsNamedByRefAreReadAlone() {
        #expect(WaitHub.refreshable(.valueEquals(Target(ref: "e1"), "x")) != nil)
        #expect(WaitHub.refreshable(.focused(Target(ref: "e1"))) != nil)
        #expect(WaitHub.refreshable(.valueEquals(Target(role: "AXTextField", label: "Name"), "x")) == nil, "the best match may change")
        #expect(WaitHub.refreshable(.focused(Target(ref: "e1", relative: ScreenPoint(x: 0.5, y: 0.5)))) == nil)
        #expect(WaitHub.refreshable(.exists(Target(ref: "e1"))) == nil, "an element object can outlive its place in the UI")
        #expect(WaitHub.refreshable(.gone(Target(ref: "e1"))) == nil)
        #expect(WaitHub.refreshable(.contains(Target(ref: "e1"), "x")) == nil, "what is inside it needs the tree")
    }

    @Test func aStaleRereadCannotFailAWaitTheSnapshotSatisfies() async throws {
        // The app replaced the field: the old element object still answers with the old value.
        for timeoutMs in [150, 3000] {
            let d = ProbeDesktop()
            d.base.mutate { $0.elements = [el("e1", "AXTextField", "Amount", value: "4")] }
            d.stale = ["e1": el("e1", "AXTextField", "Amount", value: "4")]
            let seed = try await d.snapshot(d.app, options: SnapshotOptions())
            Self.typing(d, after: 20)
            let start = DispatchTime.now()
            let o = await WaitHub(d).wait(.valueEquals(Target(ref: "e1"), "42"), app: d.app, timeoutMs: timeoutMs, from: seed)
            #expect(o.satisfied, "timeout \(timeoutMs): \(o.detail ?? "")")
            #expect(elapsedMs(start) < 1500, "confirmed on a snapshot well before a long timeout")
        }
    }

    @Test func aFocusWaitReadsTheBoundElement() async throws {
        let d = ProbeDesktop()
        d.base.mutate { $0.elements = [el("e1", "AXCell", "A1"), el("e2", "AXTextField", "Name")] }
        let seed = try await d.snapshot(d.app, options: SnapshotOptions())
        later(40) {
            d.base.mutate { $0.elements[0].selected = true }
            d.base.emit(.selectionChanged)
        }
        let o = await WaitHub(d).wait(.focused(Target(ref: "e1")), app: d.app, timeoutMs: 2000, from: seed)
        #expect(o.satisfied && d.snapshots.count == 1)
    }

    @Test(arguments: [true, false])
    func keyboardFocusIsDecidedByWhereFocusIs(_ readsFocus: Bool) async throws {
        // A read of the field alone does not say that it has focus.
        let d = ProbeDesktop()
        d.rereadsFocus = false
        d.readsFocus = readsFocus
        d.base.mutate { $0.elements = [el("e1", "AXTextField", "Name"), el("e2", "AXTextField", "Email")] }
        let seed = try await d.snapshot(d.app, options: SnapshotOptions())
        later(40) {
            d.base.mutate { $0.elements[1].focused = true }
            d.base.emit(.focusedElementChanged)
        }
        let start = DispatchTime.now()
        let o = await WaitHub(d).wait(.focused(Target(ref: "e2")), app: d.app, timeoutMs: 3000, from: seed)
        #expect(o.satisfied && elapsedMs(start) < (readsFocus ? 400 : 1500), "found \(elapsedMs(start)) ms in")
        // With a read of the focused element no walk is needed; without one, the confirming snapshot tells.
        #expect(readsFocus ? d.snapshots.count == 1 : d.snapshots.count == 2)
        let other = await WaitHub(d).wait(.focused(Target(ref: "e1")), app: d.app, timeoutMs: 120, from: seed)
        #expect(!other.satisfied, "focus is in the other field")
    }
}

@Suite struct WaitHubBoundsTests {
    @Test func settleEndsCompoundAndWindowWaitsToo() async {
        for condition in [Condition.all([.exists(Target(label: "Never")), .focused(Target(label: "Never"))]), .windowAppears("Never"),
                          .all([.windowAppears("Never"), .frontmost("Fake")])] {
            let d = FakeDesktop()
            let hub = WaitHub(d)
            await hub.listen(d.app)
            let mark = hub.events(d.app)
            later(20) { d.emit(.valueChanged) }
            let o = await hub.wait(condition, app: d.app, timeoutMs: 3000, settleMs: 150, since: mark)
            #expect(!o.satisfied && o.detail?.contains("settled without") == true, "\(condition): \(o.detail ?? "")")
            #expect(o.ms < 1200, "\(condition) ended after \(o.ms) ms")
        }
    }

    @Test func aWindowWaitEndsOnceAnotherWindowOpenedAndTheAppWentQuiet() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let mark = hub.events(d.app)
        // The command opened a template chooser, not the document window the plan guessed.
        later(30) {
            d.mutate { $0.windows.append(WindowInfo(ref: "w9", title: "Choose a Template", role: "AXWindow", subrole: "AXDialog",
                                                    frame: ScreenRect(x: 0, y: 0, width: 400, height: 300), isFocused: true)) }
            d.emit(.windowCreated)
        }
        let o = await hub.wait(.windowAppears("Untitled"), app: d.app, timeoutMs: 3000, since: mark, otherWindowSettleMs: 200)
        #expect(!o.satisfied && o.detail?.contains("another window opened") == true, "\(o.detail ?? "")")
        #expect(o.ms < 1500, "ended after \(o.ms) ms")
    }

    @Test func aWindowThatOpensLateIsStillWaitedForWhenNoOtherOpened() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let mark = hub.events(d.app)
        // The app reacts at once, then the heavy dialog appears half a second later.
        later(20) { d.emit(.valueChanged) }
        later(500) {
            d.mutate { $0.windows.append(WindowInfo(ref: "w9", title: "Export", role: "AXWindow", subrole: "AXDialog",
                                                    frame: ScreenRect(x: 0, y: 0, width: 400, height: 300), isFocused: true)) }
            d.emit(.windowCreated)
        }
        let o = await hub.wait(.windowAppears("Export"), app: d.app, timeoutMs: 3000, since: mark, otherWindowSettleMs: 200)
        #expect(o.satisfied, "\(o.detail ?? "")")
    }

    @Test func aSilentAppIsWaitedOnForTheWholeTimeout() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let o = await hub.wait(.exists(Target(label: "Never")), app: d.app, timeoutMs: 250, settleMs: 50, since: hub.events(d.app))
        #expect(!o.satisfied && o.detail?.contains("timed out") == true && o.ms >= 240)
    }

    @Test func aMissingFileIsNotGivenUpOnWhenTheUISettles() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXButton", "Export")] }
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let mark = hub.events(d.app)
        // The app reacts at once and then writes the file without another notification.
        later(10) { d.emit(.valueChanged) }
        later(350) { d.mutate { $0.write("/tmp/rcu-wait/out.mov") } }
        let o = await hub.wait(.all([.exists(Target(label: "Export")), .fileExists("/tmp/rcu-wait/out.mov")]), app: d.app, timeoutMs: 3000, settleMs: 80, since: mark)
        #expect(o.satisfied, "\(o.detail ?? "")")
        #expect(o.ms >= 300)
    }

    @Test func aVisualCheckIsAbandonedAtTheWaitsTimeoutAsAFailureOfTheJudge() async {
        let d = FakeDesktop()
        let slow = SlowChecker(ms: 5000)
        let hub = WaitHub(d, checker: slow)
        let start = DispatchTime.now()
        let o = await hub.wait(.check("Is it done?"), app: d.app, timeoutMs: 1200)
        #expect(!o.satisfied && o.usage.isEmpty && o.judgeUnavailable && !o.unobserved)
        #expect(o.detail?.hasPrefix("visual check unavailable: no answer within") == true, "\(o.detail ?? "")")
        #expect(TaskEngine.visualFailure(o.detail ?? ""), "the engine takes it for an outage, not for what the screen shows")
        #expect(elapsedMs(start) >= 1100 && elapsedMs(start) < 2500)
        // Time the other parts used up is not given to the question again, and the reason stays readable in a compound.
        d.mutate { $0.files = [] }
        later(150) { d.mutate { $0.write("/tmp/rcu-wait/late") } }
        let compound = await hub.wait(.all([.fileExists("/tmp/rcu-wait/late"), .check("Is it done?")]), app: d.app, timeoutMs: 1600)
        #expect(!compound.satisfied && compound.judgeUnavailable && compound.ms < 2500)
        #expect(compound.detail?.contains("check \"Is it done?\" not met: visual check unavailable") == true, "\(compound.detail ?? "")")
        #expect(TaskEngine.visualFailure(compound.detail ?? ""))
        let quick = await WaitHub(d, checker: SlowChecker(ms: 20)).wait(.check("Is it done?"), app: d.app, timeoutMs: 2000)
        #expect(quick.satisfied && quick.usage.count == 1 && !quick.judgeUnavailable)
    }

    @Test func aVisualQuestionIsNotAskedWhenTooLittleTimeIsLeftForItsAnswer() async {
        let d = FakeDesktop()
        let slow = SlowChecker(ms: 20)
        let hub = WaitHub(d, checker: slow)
        // The 400 ms a typed text's deferred check gets: nothing is asked, paid for and thrown away.
        let o = await hub.wait(.check("Is it done?"), app: d.app, timeoutMs: 400)
        #expect(!o.satisfied && o.unobserved && !o.judgeUnavailable && slow.calls == 0)
        #expect(o.detail?.contains("too little for a visual check") == true, "\(o.detail ?? "")")
        #expect(!TaskEngine.visualFailure(o.detail ?? ""), "the judge did not fail: it was not asked")
        #expect(o.ms < 300)
        let marked = await hub.wait(.exists(Target(mark: "the red dot")), app: d.app, timeoutMs: WaitHub.judgeFloorMs - 1)
        #expect(!marked.satisfied && marked.unobserved && slow.calls == 0)
        #expect(await hub.wait(.check("Is it done?"), app: d.app, timeoutMs: 3000).satisfied && slow.calls == 1)
        // An uncertain first answer that leaves no time for the closer look stays unanswered; its cost is kept.
        let unsure = WaitHub(d, checker: DelayedChecker(ms: 700, pYes: 0.6))
        let half = await unsure.wait(.check("Is it done?"), app: d.app, timeoutMs: 1500)
        #expect(!half.satisfied && half.unobserved && half.usage.count == 1, "\(half.detail ?? "")")
    }

    @Test func aFailedVisualPartKeepsItsOwnReasonInACompound() async {
        let d = FakeDesktop()
        d.mutate { $0.files = ["/tmp/ready"] }
        let hub = WaitHub(d, checker: FakeChecker([], error: ModelError.unavailable("judge down")))
        let o = await hub.wait(.all([.fileExists("/tmp/ready"), .check("Is it done?")]), app: d.app, timeoutMs: 3000)
        #expect(!o.satisfied && o.judgeUnavailable && o.detail?.contains("visual check unavailable") == true, "\(o.detail ?? "")")
    }

    @Test func changedWithoutAPixelWatchIsUnobservedNotUnmet() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let unseen = await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 3000)
        #expect(unseen.satisfied && unseen.unobserved && unseen.detail?.contains("no pixel watch") == true, "\(unseen.detail ?? "")")
        #expect(unseen.ms < WaitHub.unwatchedReactionMs, "nothing can show a change, so nothing is waited for")
        // After an action the app's own report gets a moment, never the whole timeout: silence proves nothing.
        let mark = hub.events(d.app)
        let silent = await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 3000, settleMs: 1200, since: mark)
        #expect(silent.satisfied && silent.unobserved && silent.ms >= WaitHub.unwatchedReactionMs - 10 && silent.ms < 1000, "\(silent.ms) ms")
        // Activation and focus follow from delivering input: they are no change of content.
        d.emit(.appActivated)
        #expect(await hub.reaction(d.app, since: mark, timeoutMs: 2000))
        let activated = await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 3000, since: mark)
        #expect(activated.satisfied && activated.unobserved)
        // Content the app reports as changed stands in for the pixels.
        let counted = hub.events(d.app)
        d.emit(.valueChanged)
        #expect(await hub.reaction(d.app, since: counted, timeoutMs: 2000))
        let reported = await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 3000, since: mark)
        #expect(reported.satisfied && !reported.unobserved && reported.detail == nil && reported.ms < WaitHub.unwatchedReactionMs)
        let compound = await hub.wait(.all([.frontmost("Fake"), .regionChanged(nil)]), app: d.app, timeoutMs: 100)
        #expect(compound.satisfied && compound.unobserved)
        #expect(!(await hub.wait(.all([.exists(Target(label: "Never")), .regionChanged(nil)]), app: d.app, timeoutMs: 100)).satisfied, "the other parts still have to hold")
        let watched = await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 500, regionWatch: FakeWatch())
        #expect(watched.satisfied && !watched.unobserved)
        // Watched pixels that stay as they were are evidence: that is unmet, as before.
        let still = await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 120, regionWatch: StillWatch())
        #expect(!still.satisfied && !still.unobserved && still.detail?.contains("no visible change") == true)
    }

    @Test func aWaitThatNeverListenedStillHearsTheAppsReport() async {
        // Nothing but the wait itself starts the listener here.
        let d = FakeDesktop()
        let hub = WaitHub(d)
        let emitting = Task {
            while !Task.isCancelled {
                d.emit(.valueChanged)
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        var heard = false
        for _ in 0..<40 where !heard { heard = !(await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 3000, since: 0)).unobserved }
        emitting.cancel()
        #expect(heard)
    }

    @Test func aCanvasClickIsDeliveredOnceWhenNoPixelWatchCanBeStarted() async {
        // No screen recording permission, and the canvas posts no notification when it is painted on.
        let d = ProbeDesktop()
        d.watchFails = true
        d.base.mutate { $0.elements = [el("e1", "AXGroup", "Canvas", frame: ScreenRect(x: 0, y: 0, width: 400, height: 300), actions: ["AXPress"])] }
        d.base.backgroundUncertain = ["click"]
        let program = Program(steps: [Step(id: 1, action: .click, target: Target(ref: "e1"), expect: .regionChanged(nil))])
        let start = DispatchTime.now()
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "dab the canvas once"))
        let clicks = d.base.performed.filter { if case .click = $0 { return true }; return false }.count
        #expect(clicks == 1, "an unobservable change is no evidence of dropped input: \(r.compactText)")
        #expect(r.steps.count == 1 && r.steps[0].outcome.hasPrefix("ok (not observable") && r.status != .failed, "the step is not failed either: \(r.compactText)")
        #expect(elapsedMs(start) < 1500, "\(elapsedMs(start)) ms")
    }

    @Test func aCancelledWaitEndsAtOnce() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        let start = DispatchTime.now()
        let waiting = Task { await hub.wait(.exists(Target(label: "Never")), app: d.app, timeoutMs: 5000) }
        try? await Task.sleep(nanoseconds: 60_000_000)
        waiting.cancel()
        let o = await waiting.value
        #expect(!o.satisfied && o.detail?.contains("cancelled") == true)
        #expect(elapsedMs(start) < 1000)
    }

    @Test func aNotificationWakesTheBarrierAndTheReactionWait() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let mark = hub.events(d.app)
        let emitted = Task { () -> DispatchTime in
            try? await Task.sleep(nanoseconds: 80_000_000)
            d.emit(.valueChanged)
            return DispatchTime.now()
        }
        #expect(await hub.reaction(d.app, since: mark, timeoutMs: 3000))
        let lag = elapsedMs(await emitted.value)
        #expect(lag < 30, "woke \(lag) ms after the notification")
        #expect(!(await hub.reaction(d.app, since: hub.events(d.app), timeoutMs: 60)))
        // The barrier: nothing arrives, so it costs its first-event bound once; after a reaction, only the quiet time.
        let silent = await hub.quiet(d.app, since: hub.events(d.app), firstEventMs: 80)
        #expect(silent >= 75 && silent < 300)
        // Already quiet for ~140 ms since `mark`'s reaction: credits prior silence and returns immediately.
        let alreadyQuiet = await hub.quiet(d.app, since: mark, quietMs: 30)
        #expect(alreadyQuiet < 25)
        // Fresh reaction right before the barrier: still waits for the full quiet window.
        let freshMark = hub.events(d.app)
        d.emit(.valueChanged)
        #expect(await hub.reaction(d.app, since: freshMark, timeoutMs: 500))
        let reacted = await hub.quiet(d.app, since: freshMark, quietMs: 30)
        #expect(reacted >= 25 && reacted < 200)
    }
}

@Suite struct WaitHubWindowListTests {
    /// The app shows an Export dialog behind an alert that has focus; a window-list read shows the alert alone.
    static func alertInFront() -> ProbeDesktop {
        let d = ProbeDesktop()
        d.base.mutate { s in
            s.windows = [WindowInfo(ref: "w1", title: "Replace?", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 300, y: 300, width: 300, height: 120), isFocused: true),
                         WindowInfo(ref: "w2", title: "Export", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 200, y: 200, width: 500, height: 400)),
                         WindowInfo(ref: "w3", title: "Untitled", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true)]
            s.elements = [el("e1", "AXButton", "Replace", window: "w1"), el("e2", "AXButton", "Export", window: "w2")]
        }
        return d
    }

    @Test func aWindowBehindTheFocusedOneIsNotTakenForGone() async {
        let d = Self.alertInFront()
        let hub = WaitHub(d)
        #expect(!(await hub.evaluate(.windowGone("Export"), app: d.app)), "the dialog is still open behind the alert")
        #expect(await hub.evaluate(.windowGone("Preferences"), app: d.app))
        #expect(await hub.evaluate(.windowAppears("Replace"), app: d.app))
        #expect(d.snapshots.last?.maxElements == 0, "a window that is listed needs no walk")
        let o = await hub.wait(.windowGone("Export"), app: d.app, timeoutMs: 200)
        #expect(!o.satisfied)
        later(40) {
            d.base.mutate { $0.windows.removeAll { $0.title == "Export" } }
            d.base.emit(.windowDestroyed)
        }
        let gone = await hub.wait(.windowGone("Export"), app: d.app, timeoutMs: 2000)
        #expect(gone.satisfied && gone.snapshot?.windows.map(\.title) == ["Replace?", "Untitled"])
    }

    @Test func aWindowThatOpenedWithoutFocusIsFoundBeforeTheWaitGivesUp() async {
        for timeoutMs in [200, 3000] {
            let d = Self.alertInFront()
            let start = DispatchTime.now()
            let o = await WaitHub(d).wait(.windowAppears("Export"), app: d.app, timeoutMs: timeoutMs)
            #expect(o.satisfied, "timeout \(timeoutMs): \(o.detail ?? "")")
            #expect(elapsedMs(start) < 1500)
        }
    }

    @Test func aWindowTheAppReportsIsLookedForAtOnce() async {
        // A panel opens without taking focus; the app reports a new window.
        let d = Self.alertInFront()
        d.base.mutate { $0.windows.removeAll { $0.title == "Export" } }
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let mark = hub.events(d.app)
        let opened = Task { () -> DispatchTime in
            try? await Task.sleep(nanoseconds: 60_000_000)
            d.base.mutate { $0.windows.append(WindowInfo(ref: "w4", title: "Inspector", role: "AXWindow", subrole: "AXFloatingWindow")) }
            d.base.emit(.windowCreated)
            return DispatchTime.now()
        }
        let o = await hub.wait(.windowAppears("Inspector"), app: d.app, timeoutMs: 3000, since: mark)
        let lag = elapsedMs(await opened.value)
        #expect(o.satisfied && lag < 100, "found \(lag) ms after it opened")
        // One that opened between the action and the wait is found by the wait's first confirming look.
        let already = await hub.wait(.windowAppears("Inspector"), app: d.app, timeoutMs: 3000, since: mark)
        #expect(already.satisfied && already.ms < 100, "\(already.ms) ms")
    }

    @Test func aCompleteWindowListIsTrustedAsBefore() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        #expect(await hub.evaluate(.windowGone("Export"), app: d.app))
        #expect(!(await hub.evaluate(.windowAppears("Export"), app: d.app)))
        #expect(d.snapshotCount == 2)
    }
}

@Suite struct WaitHubContainsTests {
    static let tableFrame = ScreenRect(x: 100, y: 100, width: 400, height: 200)

    /// A table whose rows and cells hang under it, as accessibility lists them.
    static func nested() -> Snapshot {
        var table = el("e1", "AXTable", "Table 1", frame: tableFrame)
        table.childCount = 2
        var out = [table]
        for (r, row) in [["Region", "Revenue"], ["North", "1.250"]].enumerated() {
            var rowEl = el("e\(10 + r)", "AXRow", frame: ScreenRect(x: 100, y: 100 + Double(r) * 30, width: 400, height: 30))
            rowEl.parentRef = "e1"
            out.append(rowEl)
            for (c, text) in row.enumerated() {
                var cell = el("e\(20 + r * 2 + c)", "AXCell", value: text, frame: ScreenRect(x: 100 + Double(c) * 200, y: 100 + Double(r) * 30, width: 200, height: 30))
                cell.parentRef = rowEl.ref
                out.append(cell)
            }
        }
        out.append(el("e40", "AXStaticText", value: "Draft", frame: ScreenRect(x: 100, y: 400, width: 100, height: 20)))
        return snap(out)
    }

    /// The same table from a toolkit that lists the cells beside it, with no parent links.
    static func flat() -> Snapshot {
        var s = nested()
        for i in s.elements.indices { s.elements[i].parentRef = nil }
        s.elements.removeAll { $0.role == "AXRow" }
        return s
    }

    @Test(arguments: [true, false])
    func aTableShowsWhatItsCellsShow(_ linked: Bool) {
        let s = linked ? Self.nested() : Self.flat()
        let table = Target(role: "AXTable")
        #expect(WaitHub.evaluateElements(.contains(table, "North"), s))
        #expect(WaitHub.evaluateElements(.contains(table, "revenue"), s))
        #expect(WaitHub.evaluateElements(.contains(table, "Table 1"), s), "its own name counts")
        #expect(!WaitHub.evaluateElements(.contains(table, "Draft"), s), "a text outside the table is not in it")
        #expect(!WaitHub.evaluateElements(.contains(table, "South"), s))
        #expect(!WaitHub.evaluateElements(.contains(table, ""), s))
        #expect(!WaitHub.evaluateElements(.contains(Target(role: "AXOutline"), "North"), s))
        #expect(WaitHub.evaluateElements(.contains(Target(ref: "e1"), "North"), s))
    }

    @Test(arguments: [true, false])
    func aNumberIsShownOnlyAsAWholeNumber(_ linked: Bool) {
        let s = linked ? Self.nested() : Self.flat()
        let table = Target(role: "AXTable")
        #expect(WaitHub.evaluateElements(.contains(table, "1250"), s), "the grouping convention does not matter")
        #expect(WaitHub.evaluateElements(.contains(table, "1.250"), s))
        #expect(!WaitHub.evaluateElements(.contains(table, "250"), s))
        #expect(!WaitHub.evaluateElements(.contains(table, "125"), s))
        #expect(WaitHub.mentions("Total: 12 items", "12") && !WaitHub.mentions("Total: 112 items", "12") && !WaitHub.mentions("1.12", "12"))
    }

    @Test(arguments: [true, false])
    func aPastedBlockIsShownCellByCell(_ linked: Bool) {
        let s = linked ? Self.nested() : Self.flat()
        let table = Target(role: "AXTable")
        #expect(WaitHub.evaluateElements(.contains(table, "Region\tRevenue\nNorth\t1250"), s))
        #expect(!WaitHub.evaluateElements(.contains(table, "Region\tRevenue\nSouth\t1250"), s), "every cell must be there")
        // One element that shows the block whole (a text area) satisfies it as well.
        let text = snap([el("e1", "AXTextArea", value: "Region  Revenue\nNorth 1250")])
        #expect(WaitHub.evaluateElements(.contains(Target(role: "AXTextArea"), "Region\tRevenue\nNorth\t1250"), text))
    }

    @Test func whatLiesInsideFollowsParentLinksBeforeGeometry() {
        // A popover drawn over the table is not inside it while the table has cells of its own.
        var s = Self.nested()
        s.elements.append(el("e50", "AXStaticText", value: "Tooltip", frame: ScreenRect(x: 150, y: 120, width: 60, height: 16)))
        #expect(!WaitHub.evaluateElements(.contains(Target(role: "AXTable"), "Tooltip"), s))
        #expect(WaitHub.inside(s.elements[0], s).map(\.ref) == ["e1", "e10", "e20", "e21", "e11", "e22", "e23"])
    }

    @Test func aBareWindowRefIsATarget() {
        let windows = [WindowInfo(ref: "w1", title: "Budget", role: "AXWindow", frame: ScreenRect(x: 0, y: 0, width: 800, height: 600), isMain: true, isFocused: true, windowId: 7),
                       WindowInfo(ref: "w2", title: "Notes", role: "AXWindow", frame: ScreenRect(x: 50, y: 50, width: 400, height: 300), windowId: 8)]
        let s = snap([el("e1", "AXCell", value: "Rent", window: "w1"), el("e2", "AXTextArea", value: "Call the bank", window: "w2")], windows: windows)
        #expect(WaitHub.evaluateElements(.contains(Target(ref: "w1"), "Rent"), s))
        #expect(!WaitHub.evaluateElements(.contains(Target(ref: "w1"), "bank"), s))
        #expect(WaitHub.evaluateElements(.contains(Target(ref: "w2"), "Notes"), s), "a window shows its title")
        #expect(WaitHub.evaluateElements(.exists(Target(ref: "w2")), s) && !WaitHub.evaluateElements(.gone(Target(ref: "w2")), s))
        #expect(WaitHub.evaluateElements(.gone(Target(ref: "w3")), s) && !WaitHub.evaluateElements(.exists(Target(ref: "w3")), s))
        #expect(WaitHub.evaluateElements(.focused(Target(ref: "w1")), s) && !WaitHub.evaluateElements(.focused(Target(ref: "w2")), s))
        // Anchored to the window it named when the plan was made, the ref follows that window when refs are renumbered.
        let anchored = Target(ref: "w2", anchor: Resolver.anchor("w2", in: s))
        let renumbered = snap([el("e1", "AXTextArea", value: "Call the bank", window: "w1")], windows: [windows[1]].map { var w = $0; w.ref = "w1"; return w })
        #expect(WaitHub.evaluateElements(.contains(anchored, "bank"), renumbered))
        let closed = snap([el("e1", "AXCell", value: "Rent", window: "w1")], windows: [windows[0]])
        #expect(WaitHub.evaluateElements(.gone(anchored), closed) && !WaitHub.evaluateElements(.contains(anchored, "Rent"), closed))
    }

    /// Longer than a snapshot shows: the last sentences lie beyond the cut.
    static let prose = (1...600).map { "Sentence number \($0) of the pasted text." }.joined(separator: "\n")

    @Test func textBeyondWhatASnapshotShowsIsReadFromTheElementItself() async {
        // The snapshot shows the first part of the text area and "…", as the native one does.
        let d = ProbeDesktop()
        d.valueLimit = WaitHub.shownValueLimit
        d.base.mutate { $0.elements = [el("e1", "AXTextArea", "Body", value: Self.prose), el("e2", "AXButton", "OK")] }
        let hub = WaitHub(d)
        let area = Target(role: "AXTextArea")
        #expect(await hub.evaluate(.contains(area, "Sentence number 600 of the pasted text."), app: d.app))
        #expect(await hub.evaluate(.contains(area, Self.prose), app: d.app), "one paste for any amount of text")
        #expect(await hub.evaluate(.contains(Target(ref: "w1"), "Sentence number 599"), app: d.app))
        #expect(await hub.evaluate(.valueEquals(area, Self.prose), app: d.app))
        #expect(!(await hub.evaluate(.contains(area, "Sentence number 601"), app: d.app)), "the whole text was read and does not show it")
        let before = d.rereadCount
        #expect(await hub.evaluate(.contains(area, "Sentence number 2 of"), app: d.app))
        #expect(d.rereadCount == before, "what the snapshot shows needs no second read")
        let o = await hub.wait(.contains(area, "Sentence number 600"), app: d.app, timeoutMs: 500)
        #expect(o.satisfied && !o.unobserved && o.snapshot != nil)
    }

    @Test func textThatCannotBeReadInFullIsUndecidedNotAbsent() async {
        let d = ProbeDesktop()
        d.valueLimit = WaitHub.shownValueLimit
        d.rereads = false
        d.base.mutate { $0.elements = [el("e1", "AXTextArea", "Body", value: Self.prose)] }
        let hub = WaitHub(d)
        let o = await hub.wait(.contains(Target(ref: "e1"), "Sentence number 600"), app: d.app, timeoutMs: 150)
        #expect(!o.satisfied && o.unobserved, "no proof either way")
        #expect(o.detail?.contains("shows only the first \(WaitHub.shownValueLimit) characters") == true, "\(o.detail ?? "")")
        #expect(await hub.wait(.contains(Target(ref: "e1"), "Sentence number 2 of"), app: d.app, timeoutMs: 150).satisfied)
        // A short value that is not there is simply not there.
        d.base.mutate { $0.elements[0].value = "Short" }
        let absent = await hub.wait(.contains(Target(ref: "e1"), "Sentence number 600"), app: d.app, timeoutMs: 100)
        #expect(!absent.satisfied && !absent.unobserved)
        #expect(WaitHub.isCut(String(repeating: "a", count: WaitHub.shownValueLimit) + "…") && !WaitHub.isCut(String(repeating: "a", count: WaitHub.shownValueLimit + 1)) && !WaitHub.isCut("Loading…"))
    }

    @Test func aWaitForATableToShowAPasteTakesOneSnapshotPerLook() async {
        let d = ProbeDesktop()
        d.base.mutate { $0.elements = Self.flat().elements }
        let hub = WaitHub(d)
        #expect(await hub.wait(.contains(Target(role: "AXTable"), "North\t1250"), app: d.app, timeoutMs: 500).satisfied)
        #expect(d.snapshots.count == 1)
    }
}
