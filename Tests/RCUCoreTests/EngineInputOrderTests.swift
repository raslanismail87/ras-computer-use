import Foundation
import Testing
@testable import RCUCore

/// When things happened, across the fake app's reaction tasks.
final class EventTimes: @unchecked Sendable {
    private let lock = NSLock()
    private var times: [String: Date] = [:]
    func mark(_ name: String) { lock.withLock { times[name] = Date() } }
    subscript(_ name: String) -> Date? { lock.withLock { times[name] } }
}

/// An accessibility action waits for keyboard and mouse input still queued before it, unless the app has shown that it
/// handled that input.
@Suite struct EngineInputOrderTests {
    @Test func aFocusThatAlreadyHeldDoesNotShowThatTypedKeysWereHandled() async {
        let d = FakeDesktop()
        var field = el("e1", "AXTextField", "Name", value: "")
        field.focused = true
        // A menu item takes no click through the event queue: the press must wait for the keys instead.
        d.mutate { $0.elements = [field, el("e2", "AXMenuItem", "OK")] }
        let times = EventTimes()
        // The app handles the keystrokes one by one, each reported as it lands.
        d.onPerform = { action in
            switch action {
            case .type:
                times.mark("typed")
                d.emit(.valueChanged)
                Task {
                    for _ in 0..<40 {
                        try? await Task.sleep(nanoseconds: 5_000_000)
                        d.emit(.valueChanged)
                    }
                    times.mark("keys handled")
                }
            case .press: times.mark("pressed")
            default: break
            }
        }
        let program = Program(steps: [Step(id: 1, action: .type, text: "hello", expect: .focused(Target(ref: "e1"))),
                                      Step(id: 2, action: .press, target: Target(ref: "e2"))])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .completed, "\(r.compactText)")
        let typed = times["typed"], pressed = times["pressed"]
        #expect(typed != nil && pressed != nil)
        if let typed, let pressed { #expect(pressed.timeIntervalSince(typed) > 0.1, "the press went out \(pressed.timeIntervalSince(typed)) s after the keys") }
    }

    @Test func aTypedValueThatShowsInFullShowsTheKeysWereHandled() {
        let before = Snapshot(id: 1, app: FakeDesktop().app, windows: [], elements: [el("e1", "AXTextField", "Name", value: "")], focusedRef: "e1",
                              truncated: false, durationMs: 0)
        let typing = Step(id: 1, action: .type, text: "hello")
        func handled(_ e: Condition, _ step: Step = typing) -> Bool {
            TaskEngine.showsInputHandled(e, step: step, before: before, filesBefore: [:], stamp: { _ in nil })
        }
        #expect(handled(.valueEquals(Target(ref: "e1"), "hello")))
        #expect(!handled(.valueEquals(Target(ref: "e1"), "hel")), "the first keys alone do not show the last one landed")
        #expect(!handled(.focused(Target(ref: "e1"))))
        #expect(!handled(.exists(Target(ref: "e1")), Step(id: 1, action: .click, target: Target(ref: "e1"))), "it was there before the click")
        #expect(handled(.gone(Target(ref: "e1")), Step(id: 1, action: .click, target: Target(ref: "e1"))))
        #expect(!handled(.gone(Target(ref: "e1")), Step(id: 1, action: .drag, target: Target(ref: "e1"), to: Target(ref: "e2"))))
    }

    @Test func aPasteWaitsForTheClickThatGaveItsFieldTheKeyboard() async {
        let d = FakeDesktop()
        d.mutate { $0.elements = [el("e1", "AXTextArea", "Body", value: "", frame: ScreenRect(x: 10, y: 10, width: 300, height: 200))] }
        // The field refuses a focus write until it is clicked; the app handles the click a moment later.
        d.focusRefused = ["e1"]
        let times = EventTimes()
        d.onPerform = { action in
            if case .click = action { d.focusRefused = [] }
            if case .paste = action { times.mark(times["click handled"] == nil ? "pasted before the click was handled" : "pasted") }
        }
        d.react = { action, state in
            guard case .click = action else { return nil }
            state.elements[0].focused = true
            times.mark("click handled")
            return .focusedElementChanged
        }
        let program = Program(steps: [Step(id: 1, action: .paste, target: Target(ref: "e1"), text: "Item\tQty")])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(times["pasted"] != nil && times["pasted before the click was handled"] == nil, "\(r.compactText)")
    }

    @Test func aPressWaitsForTheKeyBeforeItEvenWhileEarlierTypingIsStillBeingReported() async {
        let d = FakeDesktop()
        d.toolkit = "qt"
        var field = el("e1", "AXTextField", "Colour name", value: "")
        field.focused = true
        d.mutate { $0.elements = [field, el("e2", "AXMenuItem", "OK")] }
        let times = EventTimes()
        // The typed characters are reported for a while; the Tab that follows is handled only after them.
        d.onPerform = { action in
            switch action {
            case .type:
                Task {
                    for _ in 0..<12 {
                        try? await Task.sleep(nanoseconds: 10_000_000)
                        d.emit(.valueChanged)
                    }
                    times.mark("typing handled")
                }
            case .key:
                Task {
                    while times["typing handled"] == nil { try? await Task.sleep(nanoseconds: 2_000_000) }
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    times.mark("tab handled")
                    d.emit(.focusedElementChanged)
                }
            case .press: times.mark("pressed")
            default: break
            }
        }
        let program = Program(steps: [Step(id: 1, action: .type, text: "#11aa33"), Step(id: 2, action: .key, text: "tab"),
                                      Step(id: 3, action: .press, target: Target(ref: "e2"))])
        let r = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", explicit: true))
        #expect(r.status == .completed, "\(r.compactText)")
        let tab = times["tab handled"], pressed = times["pressed"]
        #expect(tab != nil && pressed != nil)
        if let tab, let pressed { #expect(pressed >= tab, "the press went out \(tab.timeIntervalSince(pressed)) s before the Tab was handled") }
    }

    @Test func aPressBehindUnhandledKeysGoesIntoTheSameQueueAsAClick() async {
        func run(holding: Bool) async -> [String] {
            let d = FakeDesktop()
            d.toolkit = "qt"
            var field = el("e1", "AXTextField", "Colour name", value: "", frame: ScreenRect(x: 120, y: 100, width: 200, height: 24))
            field.focused = true
            d.mutate {
                $0.windows = [WindowInfo(ref: "w1", title: "Colour", role: "AXWindow", frame: ScreenRect(x: 100, y: 50, width: 400, height: 300), isMain: true, isFocused: true)]
                $0.elements = [field, el("e2", "AXButton", "OK", frame: ScreenRect(x: 380, y: 300, width: 80, height: 24))]
            }
            var steps = [Step(id: 1, action: .type, text: "#11aa33"), Step(id: 2, action: .key, text: "tab")]
            if holding { steps.append(Step(id: 3, action: .keydown, text: "shift")) }
            steps.append(Step(id: 4, action: .press, target: Target(ref: "e2")))
            if holding { steps.append(Step(id: 5, action: .keyup, text: "shift")) }
            _ = await TaskEngine(desktop: d, planner: nil).run(program: Program(steps: steps), request: GoalRequest(app: "Fake", goal: "act", explicit: true))
            return d.performed.map(FakeDesktop.name)
        }
        // The app reads its queue in order: the click is behind the Tab, wherever the app is with its work.
        #expect(await run(holding: false) == ["type", "key", "click"])
        // With a key held the click would be a modified click: the press stays a press and waits instead.
        let held = await run(holding: true)
        #expect(held.contains("press") && !held.contains("click"), "\(held)")
    }

    @Test func aDialogIsConfirmedNoSoonerThanAPersonCould() async {
        func gap(dialog: Bool) async -> Double {
            let d = FakeDesktop()
            var field = el("e1", "AXTextField", "Colour name", value: "", frame: ScreenRect(x: 120, y: 100, width: 200, height: 24))
            field.focused = true
            d.mutate {
                $0.windows = [WindowInfo(ref: "w1", title: "Colour", role: "AXWindow", subrole: dialog ? "AXDialog" : "AXStandardWindow",
                                         frame: ScreenRect(x: 100, y: 50, width: 400, height: 300), isMain: true, isFocused: true)]
                $0.elements = [field, el("e2", "AXButton", "OK", frame: ScreenRect(x: 380, y: 300, width: 80, height: 24))]
            }
            let times = EventTimes()
            // The app reports the entry at once, so nothing else holds the confirmation back.
            d.reactionDelayMs = 2
            d.react = { action, _ in if case .setValue = action { return .valueChanged }; return nil }
            d.onPerform = { action in
                switch action {
                case .setValue: times.mark("entered")
                case .press, .click: times.mark("confirmed")
                default: break
                }
            }
            let program = Program(steps: [Step(id: 1, action: .set, target: Target(ref: "e1"), text: "#11aa33"),
                                          Step(id: 2, action: .press, target: Target(ref: "e2"))])
            _ = await TaskEngine(desktop: d, planner: nil).run(program: program, request: GoalRequest(app: "Fake", goal: "act", allow: Set(RiskClass.allCases), explicit: true))
            guard let entered = times["entered"], let confirmed = times["confirmed"] else { return -1 }
            return confirmed.timeIntervalSince(entered) * 1000
        }
        let inDialog = await gap(dialog: true)
        #expect(inDialog >= TaskEngine.confirmPacingMs * 0.9, "the dialog was confirmed \(inDialog) ms after the entry")
        // A button of an ordinary window is pressed without that pause.
        let plain = await gap(dialog: false)
        #expect(plain >= 0 && plain < TaskEngine.confirmPacingMs * 0.8, "\(plain) ms")
    }

    @Test func whatEndsADialogIsToldFromTheStepAndTheScreen() {
        let dialog = snap([el("e1", "AXButton", "OK"), el("e2", "AXCheckBox", "Preview")],
                          windows: [WindowInfo(ref: "w1", title: "Colour", role: "AXWindow", subrole: "AXDialog", frame: ScreenRect(x: 0, y: 0, width: 400, height: 300), isFocused: true)])
        let plain = snap([el("e1", "AXButton", "OK")],
                         windows: [WindowInfo(ref: "w1", title: "Doc", role: "AXWindow", subrole: "AXStandardWindow", frame: ScreenRect(x: 0, y: 0, width: 400, height: 300), isFocused: true)])
        func resolved(_ ref: String, _ s: Snapshot) -> ResolvedTarget {
            let e = s.element(ref)!
            return ResolvedTarget(handle: ElementHandle(snapshotId: s.id, ref: ref), element: e, frame: e.frame, point: e.frame!.center, via: "ref")
        }
        #expect(TaskEngine.dismisses(Step(id: 1, action: .press, target: Target(ref: "e1")), resolved: resolved("e1", dialog), in: dialog))
        #expect(!TaskEngine.dismisses(Step(id: 1, action: .press, target: Target(ref: "e2")), resolved: resolved("e2", dialog), in: dialog))
        #expect(!TaskEngine.dismisses(Step(id: 1, action: .press, target: Target(ref: "e1")), resolved: resolved("e1", plain), in: plain))
        #expect(TaskEngine.dismisses(Step(id: 1, action: .key, text: "return"), resolved: nil, in: dialog))
        #expect(!TaskEngine.dismisses(Step(id: 1, action: .key, text: "return"), resolved: nil, in: plain))
        #expect(!TaskEngine.dismisses(Step(id: 1, action: .key, text: "cmd+return"), resolved: nil, in: dialog))
        #expect(TaskEngine.dismisses(Step(id: 1, action: .key, text: "cmd+s", expect: .windowGone("Save")), resolved: nil, in: plain))
    }
}
