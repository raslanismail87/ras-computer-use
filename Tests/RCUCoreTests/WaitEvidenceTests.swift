import Foundation
import Testing
@testable import RCUCore

private func elapsedMs(_ start: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }

private func after(_ ms: UInt64, _ body: @escaping @Sendable () -> Void) {
    Task {
        try? await Task.sleep(nanoseconds: ms * 1_000_000)
        body()
    }
}

/// A pixel watch over a region that never changes; it answers only when its time is up.
private final class UnchangingWatch: RegionWatch, @unchecked Sendable {
    func wait(for signal: RegionSignal, quietMs: Int, timeoutMs: Int) async -> Bool {
        try? await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
        return false
    }
    func stop() async {}
}

/// A file that grows by one byte every few milliseconds, as an export that writes in place.
private final class GrowingFile: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    var stamp: FileStamp {
        lock.withLock {
            reads += 1
            return FileStamp(modified: Date(), size: 1000 + reads, inode: 7)
        }
    }
}

@Suite struct WaitAbsenceEvidenceTests {
    @Test func anAppThatDidNotAnswerProvesNoElementGone() async {
        let d = ProbeDesktop()
        d.base.mutate { $0.elements = [el("e1", "AXButton", "Cancel")] }
        d.unanswered = true
        let hub = WaitHub(d)
        #expect(!(await hub.evaluate(.gone(Target(label: "Cancel")), app: d.app)))
        let o = await hub.wait(.gone(Target(label: "Cancel")), app: d.app, timeoutMs: 300)
        #expect(!o.satisfied && o.unobserved, "\(o.detail ?? "")")
        #expect(o.detail?.contains("did not answer") == true, "\(o.detail ?? "")")
        // Once the app answers in full, absence is proven by what it shows.
        d.unanswered = false
        d.base.mutate { $0.elements = [] }
        #expect(await hub.wait(.gone(Target(label: "Cancel")), app: d.app, timeoutMs: 300).satisfied)
    }

    @Test func anAppThatDidNotAnswerProvesNoWindowGone() async {
        let d = ProbeDesktop()
        d.unanswered = true
        let hub = WaitHub(d)
        #expect(!(await hub.evaluate(.windowGone("Main"), app: d.app)))
        let o = await hub.wait(.windowGone("Main"), app: d.app, timeoutMs: 300)
        #expect(!o.satisfied && o.unobserved, "\(o.detail ?? "")")
        // A silent app that later answers in full shows the window still there: that is a firm "not gone".
        d.unanswered = false
        let still = await hub.wait(.windowGone("Main"), app: d.app, timeoutMs: 300)
        #expect(!still.satisfied && !still.unobserved, "\(still.detail ?? "")")
    }

    @Test func aWindowListThatCouldNotBeReadProvesNoWindowGone() async {
        let d = ProbeDesktop()
        d.listFails = true
        let hub = WaitHub(d)
        #expect(!(await hub.evaluate(.windowGone("Main"), app: d.app)))
        #expect(!(await hub.wait(.windowGone("Main"), app: d.app, timeoutMs: 200).satisfied))
        d.base.mutate { $0.windows[0].title = "Other" }
        #expect(await hub.evaluate(.windowGone("Main"), app: d.app))
    }

    @Test func anElementBeyondTheElementLimitIsNotGone() async {
        let d = ProbeDesktop()
        d.base.mutate { $0.elements = [el("e1", "AXButton", "Open"), el("e2", "AXButton", "Save"), el("e3", "AXProgressIndicator", "Exporting")] }
        d.cut = 2
        let hub = WaitHub(d)
        // The default read stops before the indicator; a wider read finds it.
        #expect(!(await hub.evaluate(.gone(Target(label: "Exporting")), app: d.app)))
        d.base.mutate { $0.elements.removeLast() }
        #expect(await hub.evaluate(.gone(Target(label: "Exporting")), app: d.app))
        // When even the wider read is cut, absence stays unproven.
        d.base.mutate { $0.elements.append(el("e3", "AXButton", "Close")) }
        d.cutsWide = true
        let o = await hub.wait(.gone(Target(label: "Exporting")), app: d.app, timeoutMs: 250)
        #expect(!o.satisfied && o.unobserved, "\(o.detail ?? "")")
        // What is found is found, cut or not.
        #expect(await hub.evaluate(.exists(Target(label: "Open")), app: d.app))
    }

    @Test func textMissingFromATableWithRowsOutOfViewIsUnreadNotAbsent() async {
        let d = ProbeDesktop()
        var table = el("e1", "AXTable", "People")
        table.hiddenRows = 200
        table.childCount = 1
        var cell = el("e2", "AXCell", value: "Ada")
        cell.parentRef = "e1"
        d.base.mutate { $0.elements = [table, cell] }
        let hub = WaitHub(d)
        let o = await hub.wait(.contains(Target(ref: "e1"), "Grace"), app: d.app, timeoutMs: 200)
        #expect(!o.satisfied && o.unobserved, "\(o.detail ?? "")")
        #expect(o.detail?.contains("200 rows of e1 are out of view") == true, "\(o.detail ?? "")")
        #expect(await hub.wait(.contains(Target(ref: "e1"), "Ada"), app: d.app, timeoutMs: 200).satisfied)
        // A table whose rows were all read says firmly that the text is not there.
        d.base.mutate { $0.elements[0].hiddenRows = nil }
        let firm = await hub.wait(.contains(Target(ref: "e1"), "Grace"), app: d.app, timeoutMs: 200)
        #expect(!firm.satisfied && !firm.unobserved)
    }
}

@Suite struct WaitFileWriteTests {
    static let path = "/tmp/rcu-wait-evidence/out.mov"

    @Test func aFileStillBeingWrittenIsNotYetTheFile() async {
        let d = ProbeDesktop()
        let file = GrowingFile()
        d.stamp = { $0 == Self.path ? file.stamp : nil }
        let hub = WaitHub(d)
        let ctx = OperationContext()
        ctx.files.register(Self.path, nil)
        let o = await OperationContext.$current.withValue(ctx) {
            await hub.wait(.fileExists(Self.path), app: d.app, timeoutMs: 600)
        }
        #expect(!o.satisfied, "\(o.detail ?? "")")
        #expect(o.detail?.contains("still being written") == true, "\(o.detail ?? "")")
    }

    @Test func aWrittenFileCountsOnceItIsLeftAlone() async {
        let d = ProbeDesktop()
        let hub = WaitHub(d)
        let ctx = OperationContext()
        ctx.files.register(Self.path, nil)
        after(50) { d.base.mutate { $0.write(Self.path) } }
        let start = DispatchTime.now()
        let o = await OperationContext.$current.withValue(ctx) {
            await hub.wait(.fileExists(Self.path), app: d.app, timeoutMs: 2000)
        }
        #expect(o.satisfied, "\(o.detail ?? "")")
        #expect(elapsedMs(start) >= 50 + WaitHub.writeQuietMs - 20)
    }

    @Test func aWriteCountsOnlyAfterItsQuietPeriod() {
        let full = FileStamp(modified: Date(), size: 12)
        #expect(!WaitHub.writeSettled(full, quietMs: WaitHub.writeQuietMs - 1))
        #expect(WaitHub.writeSettled(full, quietMs: WaitHub.writeQuietMs))
        // An empty file is what an in-place writer makes first: it has to stay empty for longer.
        let empty = FileStamp(modified: Date(), size: 0)
        #expect(!WaitHub.writeSettled(empty, quietMs: WaitHub.writeQuietMs))
        #expect(WaitHub.writeSettled(empty, quietMs: WaitHub.emptyFileQuietMs))
    }
}

@Suite struct WaitSettleTests {
    @Test func activationAndFocusNotificationsDoNotStartTheSettleClock() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let mark = hub.events(d.app)
        d.emit(.appActivated)
        d.emit(.focusedWindowChanged)
        d.emit(.focusedElementChanged)
        let o = await hub.wait(.exists(Target(label: "Never")), app: d.app, timeoutMs: 400, settleMs: 60, since: mark)
        #expect(!o.satisfied && o.detail?.contains("timed out") == true, "\(o.detail ?? "")")
        #expect(o.ms >= 390)
        // Changed content does start it.
        let mark2 = hub.events(d.app)
        d.emit(.valueChanged)
        let settled = await hub.wait(.exists(Target(label: "Never")), app: d.app, timeoutMs: 2000, settleMs: 60, since: mark2)
        #expect(!settled.satisfied && settled.detail?.contains("settled") == true, "\(settled.detail ?? "")")
        #expect(settled.ms < 1000)
    }

    @Test func aContentReactionIgnoresActivationAndFocus() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let mark = hub.events(d.app)
        d.emit(.appActivated)
        d.emit(.focusedWindowChanged)
        #expect(!(await hub.contentReaction(d.app, since: mark, timeoutMs: 120)))
        #expect(await hub.reaction(d.app, since: mark, timeoutMs: 120))
        after(20) { d.emit(.valueChanged) }
        #expect(await hub.contentReaction(d.app, since: mark, timeoutMs: 1000))
    }

    @Test func aPixelWaitEndsSoonAfterItsOperationIsRevoked() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        let ctx = OperationContext()
        after(50) { ctx.signal.revoke("the time budget ran out") }
        let start = DispatchTime.now()
        let o = await OperationContext.$current.withValue(ctx) {
            await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 3000, regionWatch: UnchangingWatch())
        }
        #expect(!o.satisfied)
        #expect(elapsedMs(start) < 1000, "the wait looked at its operation only after the whole timeout")
    }

    @Test func aPixelWaitSettlesWhileTheWatchStaysUnchanged() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let mark = hub.events(d.app)
        d.emit(.valueChanged)
        let start = DispatchTime.now()
        let o = await hub.wait(.regionChanged(Target(ref: "e1")), app: d.app, timeoutMs: 3000, regionWatch: UnchangingWatch(), settleMs: 150, since: mark)
        #expect(!o.satisfied && o.detail?.contains("settled") == true, "\(o.detail ?? "")")
        #expect(elapsedMs(start) < 1000)
    }

    @Test func aChangeAnywhereIsWhatTheAppReportsOrThePixelsShow() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let mark = hub.events(d.app)
        d.emit(.valueChanged)
        // `changed` without a target asks for a reaction: the app's own report of changed content is one, also where
        // the watched pixels (a covered window's, which is not drawn anew) stay as they were.
        let anywhere = await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 3000, regionWatch: UnchangingWatch(), settleMs: 150, since: mark)
        #expect(anywhere.satisfied && !anywhere.unobserved, "\(anywhere.detail ?? "")")
        // `changed T` asks for the pixels of T.
        let ofOne = await hub.wait(.regionChanged(Target(ref: "e1")), app: d.app, timeoutMs: 3000, regionWatch: UnchangingWatch(), settleMs: 150, since: mark)
        #expect(!ofOne.satisfied && ofOne.detail?.contains("settled") == true, "\(ofOne.detail ?? "")")
        let silent = await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 300, regionWatch: UnchangingWatch(), settleMs: 150, since: hub.events(d.app))
        #expect(!silent.satisfied, "an app that reported nothing changed nothing")
    }

    @Test func aWindowThatCameIsAChangeWhateverTheWatchedPixelsShow() async {
        let d = FakeDesktop()
        let hub = WaitHub(d)
        await hub.listen(d.app)
        let mark = hub.events(d.app)
        after(30) { d.emit(.windowCreated) }
        let anywhere = await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 3000, regionWatch: UnchangingWatch(), settleMs: 150, since: mark)
        #expect(anywhere.satisfied, "\(anywhere.detail ?? "")")
        let ofOneElement = await hub.wait(.regionChanged(Target(ref: "e1")), app: d.app, timeoutMs: 3000, regionWatch: UnchangingWatch(), settleMs: 150, since: mark)
        #expect(!ofOneElement.satisfied, "a new window is no change of the element that was named")
        let later = hub.events(d.app)
        d.emit(.focusedWindowChanged)
        let focusOnly = await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 3000, regionWatch: UnchangingWatch(), settleMs: 150, since: later)
        #expect(!focusOnly.satisfied, "a change of the focused window follows from delivering the input")
        let before = hub.events(d.app)
        after(30) { d.emit(.windowResized) }
        let resized = await hub.wait(.regionChanged(nil), app: d.app, timeoutMs: 3000, regionWatch: UnchangingWatch(), settleMs: 150, since: before)
        #expect(resized.satisfied, "a window that changed its size shows something else than before")
    }
}
