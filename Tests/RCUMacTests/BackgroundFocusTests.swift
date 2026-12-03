import CoreGraphics
import Foundation
import Testing
@testable import RCUMac

/// A background app is told it is active for the engine's input and told the truth again afterwards.
@Suite struct BackgroundFocusTests {
    /// An app as the hold sees it, with a record of what it was sent.
    final class App: @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [String] = []
        private var _active = false
        private var _frontmost = false
        private var _focused: CGWindowID = 10
        private var _unlisted: Set<CGWindowID> = []
        /// Whether the app takes in what it is sent (an app that hangs does not).
        var responsive = true
        /// Runs once the app took a window for key (its window then repaints in the key look).
        var tookKey: (@Sendable () -> Void)?

        private var _restated: [String] = []
        var sent: [String] { lock.withLock { _sent } }
        /// What had been sent each time the modifier keys were stated.
        var restatedAfter: [String] { lock.withLock { _restated } }
        var active: Bool { lock.withLock { _active } }
        func set(active: Bool? = nil, frontmost: Bool? = nil, unlisted: Set<CGWindowID>? = nil) {
            lock.withLock {
                if let active { _active = active }
                if let frontmost { _frontmost = frontmost }
                if let unlisted { _unlisted = unlisted }
            }
        }

        var wiring: BackgroundFocus.Wiring {
            BackgroundFocus.Wiring(
                available: { true },
                isFrontmost: { _ in self.lock.withLock { self._frontmost } },
                reportsActive: { _ in self.lock.withLock { self._active } },
                focusedWindow: { _ in self.lock.withLock { self._focused } },
                unlistedWindows: { _ in self.lock.withLock { self._unlisted } },
                activate: { _, w in
                    self.lock.withLock { self._sent.append("activate \(w)"); if self.responsive { self._active = true; self._focused = w } }
                    if self.responsive { self.tookKey?() }
                },
                makeKey: { _, w in
                    self.lock.withLock { self._sent.append("key \(w)"); if self.responsive { self._focused = w } }
                    if self.responsive { self.tookKey?() }
                },
                deactivate: { _, w in self.lock.withLock { self._sent.append("deactivate \(w)"); self._active = false } },
                restateModifiers: { _ in self.lock.withLock { self._restated.append(self._sent.last ?? "") } })
        }
    }

    @Test func anInactiveAppIsToldOnceAndToldTheTruthAtTheEnd() async {
        let app = App()
        let focus = BackgroundFocus(wiring: app.wiring)
        await focus.engage(pid: 1, window: 10)
        await focus.engage(pid: 1, window: 10)
        await focus.engage(pid: 1, window: 10, wait: false)
        #expect(app.sent == ["activate 10"] && app.active)
        focus.settle(pid: 1)
        #expect(app.sent == ["activate 10", "deactivate 10"] && focus.holds.isEmpty)
        focus.settle(pid: 1)
        #expect(app.sent.count == 2, "nothing is sent for an app that is not held")
    }

    @Test func anotherWindowOfAnAppAlreadyHeldIsOnlyMadeKey() async {
        let app = App()
        let focus = BackgroundFocus(wiring: app.wiring)
        await focus.engage(pid: 1, window: 10)
        await focus.engage(pid: 1, window: 11)
        #expect(app.sent == ["activate 10", "key 11"])
        focus.settle(pid: 1)
        #expect(app.sent.last == "deactivate 11")
    }

    @Test func theModifierKeysAreStatedRightAfterEveryCommandClickThatMakesAWindowKey() async {
        let app = App()
        let focus = BackgroundFocus(wiring: app.wiring)
        await focus.engage(pid: 1, window: 10)
        await focus.engage(pid: 1, window: 10)
        await focus.engage(pid: 1, window: 11, wait: false)
        #expect(app.restatedAfter == ["activate 10", "key 11"], "nothing sent, nothing to correct: \(app.restatedAfter)")
        focus.settle(pid: 1)
        #expect(app.restatedAfter.count == 2, "telling the app the truth clicks nothing")
    }

    @Test func theAppInFrontIsNeverTold() async {
        let app = App()
        app.set(active: true, frontmost: true)
        let focus = BackgroundFocus(wiring: app.wiring)
        await focus.engage(pid: 1, window: 10)
        focus.settle(pid: 1)
        #expect(app.sent.isEmpty)
    }

    @Test func anAppThePersonBroughtToTheFrontMeanwhileStaysActive() async {
        let app = App()
        let focus = BackgroundFocus(wiring: app.wiring)
        await focus.engage(pid: 1, window: 10)
        app.set(frontmost: true)
        focus.settle(pid: 1)
        #expect(app.sent == ["activate 10"] && app.active && focus.holds.isEmpty)
    }

    @Test func anAppShowingAMenuOrPopoverIsLeftActiveUntilItIsGone() async {
        let app = App()
        app.set(unlisted: [77])
        let focus = BackgroundFocus(wiring: app.wiring)
        await focus.engage(pid: 1, window: 10)
        // The window that was there before counts for nothing; one that opened since would close with the app's focus.
        app.set(unlisted: [77, 90])
        focus.settle(pid: 1)
        #expect(app.sent == ["activate 10"] && focus.holds == [1])
        app.set(unlisted: [77])
        focus.settle(pid: 1)
        #expect(app.sent == ["activate 10", "deactivate 10"])
    }

    @Test func anAppLeftActiveByAnEarlierProcessIsTakenOverAndSettled() async {
        let app = App()
        app.set(active: true, unlisted: [90])
        let focus = BackgroundFocus(wiring: app.wiring)
        await focus.engage(pid: 1, window: 10)
        #expect(app.sent.isEmpty, "it already takes the window for key")
        focus.settle(pid: 1)
        #expect(app.sent.isEmpty && focus.holds == [1], "its popover is still open")
        app.set(unlisted: [])
        focus.settle(pid: 1)
        #expect(app.sent == ["deactivate 10"])
    }

    @Test func anAppThatDoesNotAnswerHoldsTheActionUpOnlyBriefly() async {
        let app = App()
        app.responsive = false
        let focus = BackgroundFocus(wiring: app.wiring)
        let start = DispatchTime.now()
        await focus.engage(pid: 1, window: 10)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        #expect(ms >= Double(BackgroundFocus.patienceMs) * 0.8 && ms < 1500, "\(ms) ms")
        // It never became active as far as it says: there is nothing to take back.
        focus.settle(pid: 1)
        #expect(app.sent == ["activate 10"] && focus.holds.isEmpty)
    }

    /// A window's pixels. Once its app took it for key it repaints in the key look, which shows within the next
    /// interval anyone watches it (or once the test lets time pass).
    final class Window: @unchecked Sendable {
        private let lock = NSLock()
        private var _frame = 0
        private var pending = false
        private var _quietChecks = 0
        var frame: Int { lock.withLock { _frame } }
        var quietChecks: Int { lock.withLock { _quietChecks } }
        func tookKey() { lock.withLock { pending = true } }
        func letTimePass() { lock.withLock { if pending { pending = false; _frame += 1 } } }
        /// Whether the window showed no change for `ms`.
        func quiet(_ ms: Int) async -> Bool {
            let repainted = lock.withLock { () -> Bool in
                _quietChecks += 1
                guard pending else { return false }
                pending = false
                _frame += 1
                return true
            }
            if !repainted { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) }
            return !repainted
        }
    }

    @Test func theEffectBaselineIsTakenOnlyOnceTheWindowShowsItsKeyLook() async {
        let app = App()
        let window = Window()
        app.tookKey = { window.tookKey() }
        let focus = BackgroundFocus(wiring: app.wiring)
        let baseline = await focus.engage(pid: 1, window: 10, baseline: { window.frame }, quiet: window.quiet)
        // Input that does nothing: the window must look as it did when the baseline was taken.
        window.letTimePass()
        #expect(app.sent == ["activate 10"])
        #expect(window.frame == 1 && baseline == 1, "the activation's own repaint would count as the input's effect")
    }

    @Test func anotherWindowMadeKeyIsAlsoJudgedAfterItsRepaint() async {
        let app = App()
        let window = Window()
        let focus = BackgroundFocus(wiring: app.wiring)
        await focus.engage(pid: 1, window: 10)
        app.tookKey = { window.tookKey() }
        let baseline = await focus.engage(pid: 1, window: 11, baseline: { window.frame }, quiet: window.quiet)
        window.letTimePass()
        #expect(app.sent == ["activate 10", "key 11"] && window.frame == 1 && baseline == 1)
    }

    @Test func aWindowAlreadyKeyIsJudgedAtOnce() async {
        let app = App()
        let window = Window()
        let focus = BackgroundFocus(wiring: app.wiring)
        #expect(await focus.engage(pid: 1, window: 10))
        #expect(!(await focus.engage(pid: 1, window: 10)), "nothing was sent")
        _ = await focus.engage(pid: 1, window: 10, baseline: { window.frame }, quiet: window.quiet)
        #expect(window.quietChecks == 0, "a window already key is not waited for")
        app.set(frontmost: true)
        _ = await focus.engage(pid: 1, window: 10, baseline: { window.frame }, quiet: window.quiet)
        #expect(window.quietChecks == 0 && app.sent == ["activate 10"], "the app in front is neither told nor waited for")
    }

    @Test func aWindowThatNeverStopsChangingHoldsTheInputUpOnlyBriefly() async {
        let app = App()
        let focus = BackgroundFocus(wiring: app.wiring)
        let start = DispatchTime.now()
        _ = await focus.engage(pid: 1, window: 10, baseline: { 0 }, quiet: { ms in
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            return false
        })
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        #expect(ms >= Double(BackgroundFocus.repaintCeilingMs) * 0.8 && ms < Double(BackgroundFocus.repaintCeilingMs) + 1000, "\(ms) ms")
    }
}
