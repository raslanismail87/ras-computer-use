import RCUBench
import RCUCore
import Testing

@Suite struct ControlTrialTests {
    private func event(_ kind: BenchEvent.Kind, _ p: ScreenPoint, _ time: Double) -> BenchEvent {
        BenchEvent(kind: kind, t: time, x: p.x, y: p.y, button: 0)
    }

    @Test(arguments: [ControlTrial.Task.native, .visual])
    func mustTrackAfterPickup(_ task: ControlTrial.Task) throws {
        for seed in UInt64(1)...10 {
            var trial = ControlTrial(seed: seed)
            let start = try #require(trial.starts[task])
            let old = try #require(trial.target(task))
            trial.receive(event(.down, start, 0))
            #expect(trial.target(task) == old)
            trial.receive(event(.drag, .init(x: start.x + 17, y: start.y), 0.1))
            let current = try #require(trial.target(task))
            #expect(current != old)
            var guess = trial
            guess.receive(event(.drag, old, 0.2))
            guess.receive(event(.up, old, 0.3))
            #expect(guess.results[task]?.passed == false)
            trial.receive(event(.drag, current, 0.2))
            trial.receive(event(.up, current, 0.3))
            #expect(trial.results[task]?.passed == true)
        }
    }

    @Test func edgeScrollingOnlyWhileHeld() throws {
        var trial = ControlTrial(seed: 2)
        let src = try #require(trial.starts[.reveal])
        trial.receive(event(.down, src, 0))
        trial.advanceEdge()
        #expect(trial.edgeOffset == 0)
        trial.receive(event(.drag, .init(x: 200, y: 350), 0.25))
        for _ in 0..<10 { trial.advanceEdge() }
        let goal = ScreenPoint(x: trial.pane.center.x, y: trial.revealY)
        trial.receive(event(.drag, goal, 1.4))
        trial.receive(event(.up, goal, 1.5))
        #expect(trial.results[.reveal]?.passed == true)
        #expect(!trial.overEdge)
    }

    @Test func outerPaneAndMenuExcursionsFailEvenWithCorrectLastClick() {
        var trial = ControlTrial(seed: 1)
        trial.wheel(.init(x: 444, y: 272), dy: 7, time: 0)
        trial.wheel(trial.scrollPane.center, dy: Double(trial.wantedRow) * 38, time: 0.1)
        let p = ScreenPoint(x: 512, y: trial.scrollY)
        trial.receive(event(.down, p, 0.2))
        trial.receive(event(.up, p, 0.3))
        #expect(trial.results[.scroll]?.passed == false)
        trial.hover(trial.parent.center, time: 1)
        trial.hover(trial.parent.center, time: 1.24)
        #expect(trial.opened)
        var wrong = trial
        wrong.hover(.init(x: 531, y: 486), time: 1.26)
        wrong.receive(event(.down, trial.item.center, 1.3))
        wrong.receive(event(.up, trial.item.center, 1.4))
        #expect(wrong.results[.menu]?.passed == false)
        trial.hover(.init(x: 628, y: 460), time: 1.3)
        trial.receive(event(.down, trial.item.center, 1.4))
        trial.receive(event(.up, trial.item.center, 1.5))
        #expect(trial.results[.menu]?.passed == true)
    }

    @Test func cannotWinByJumpingThroughTurnPoints() {
        var trial = ControlTrial(seed: 7)
        trial.receive(event(.down, trial.turns[0], 0))
        for i in 1...3 { trial.receive(event(.drag, trial.turns[i], Double(i))) }
        trial.receive(event(.up, trial.turns[3], 4))
        #expect(trial.results[.stroke]?.passed == false)
    }
}
