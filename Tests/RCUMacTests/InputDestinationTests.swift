import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

/// Events with where they were sent, and other steps in the order they happened.
final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    private var events: [(type: CGEventType, target: String)] = []

    func add(_ s: String) { lock.withLock { entries.append(s) } }
    func sink(_ e: CGEvent, _ t: EventPoster.Target) {
        let target: String
        switch t {
        case .hid: target = "hid"
        case .process(let pid): target = "process \(pid)"
        case .window(let pid, let id): target = "window \(pid) \(id)"
        }
        lock.withLock {
            entries.append("event")
            events.append((e.type, target))
        }
    }
    var all: [String] { lock.withLock { entries } }
    var targets: [String] { lock.withLock { events.map(\.target) } }
    var types: [CGEventType] { lock.withLock { events.map(\.type) } }
}

@Suite struct HeldKeyReleaseTests {
    static func poster(_ log: OrderLog, _ label: String) -> EventPoster {
        let poster = EventPoster(sink: { log.sink($0, $1) }, label: label)
        poster.modifierHeldByPerson = { false }
        return poster
    }

    @Test func aHeldModifierIsReleasedWhereItWasPressed() async throws {
        let log = OrderLog()
        let signal = OperationSignal()
        let poster = Self.poster(log, "test.release.modifier")
        try await poster.run(signal: signal) { try $0.key(KeyCombo(key: "shift"), target: .hid, phase: .down) }
        // By release time the app is no longer in front, so the caller's fallback names the process.
        try await poster.releaseKey(KeyCombo(key: "shift"), fallback: .process(42))
        #expect(log.types == [.flagsChanged, .flagsChanged])
        #expect(log.targets == ["hid", "hid"])
    }

    @Test func aKeyThatIsNotHeldIsReleasedThroughTheFallback() async throws {
        let log = OrderLog()
        try await Self.poster(log, "test.release.fallback").releaseKey(KeyCombo(key: "option"), fallback: .process(42))
        #expect(log.targets == ["process 42"])
    }
}

@Suite struct ScrollRangeTests {
    @Test func aScrollDistanceBeyondTheEventRangeIsClampedInsteadOfTrapping() async throws {
        #expect(EventPoster.wheelDelta(-1e12) == -1_000_000)
        #expect(EventPoster.wheelDelta(4e9) == 1_000_000)
        #expect(EventPoster.wheelDelta(-120.4) == -120)
        let log = OrderLog()
        let poster = HeldKeyReleaseTests.poster(log, "test.scroll.huge")
        try await poster.run(signal: OperationSignal()) {
            try $0.scroll(ScreenPoint(x: 5, y: 5), dx: 0, dy: 99_999_999 * 40, target: .process(0))
        }
        #expect(log.types.contains(.scrollWheel))
    }

    @Test func aScrollDistanceThatIsNotANumberSendsNothing() async {
        let log = OrderLog()
        let poster = HeldKeyReleaseTests.poster(log, "test.scroll.nan")
        await #expect(throws: DesktopError.self) {
            try await poster.run(signal: OperationSignal()) {
                try $0.scroll(ScreenPoint(x: 5, y: 5), dx: .nan, dy: .infinity, target: .process(0))
            }
        }
        #expect(log.types.isEmpty)
    }
}

@Suite struct KeyAimTests {
    static let app = AppRef(name: "Doc", bundleId: "com.example.doc", pid: 100)
    /// Distinct elements standing for the app's fields.
    struct Element: @unchecked Sendable { let ax: AXUIElement }
    static var field: AXUIElement { AXUIElementCreateApplication(901) }
    static var other: AXUIElement { AXUIElementCreateApplication(902) }
    static var password: AXUIElement { AXUIElementCreateApplication(903) }

    static func facts(focused element: AXUIElement?) -> MacDesktop.WindowFacts {
        let focused = element.map(Element.init)
        var f = MacDesktop.WindowFacts()
        f.frontmostPid = { 100 }
        f.focusedWindow = { _ in 1 }
        f.focusedElement = { _ in focused?.ax }
        f.isSecure = { CFEqual($0, KeyAimTests.password) }
        return f
    }

    @Test func keysAreWithheldWhenFocusMovedToAnotherElementDuringTheWait() {
        let aim = MacDesktop.KeyAim(element: Self.field, text: false, sameElement: true)
        #expect(throws: DesktopError.self) { try MacDesktop.validateKeys(app: Self.app, window: nil, aim: aim, facts: Self.facts(focused: Self.other)) }
        #expect(throws: Never.self) { try MacDesktop.validateKeys(app: Self.app, window: nil, aim: aim, facts: Self.facts(focused: Self.field)) }
        // An element that cannot be read proves nothing either way.
        #expect(throws: Never.self) { try MacDesktop.validateKeys(app: Self.app, window: nil, aim: aim, facts: Self.facts(focused: nil)) }
    }

    @Test func afterActivationTheFocusMayMoveButTextStillNeverReachesASecureField() {
        let moved = MacDesktop.KeyAim(element: Self.field, text: true, sameElement: false)
        #expect(throws: Never.self) { try MacDesktop.validateKeys(app: Self.app, window: nil, aim: moved, facts: Self.facts(focused: Self.other)) }
        do {
            try MacDesktop.validateKeys(app: Self.app, window: nil, aim: moved, facts: Self.facts(focused: Self.password))
            Issue.record("text was allowed into a secure field")
        } catch DesktopError.refused {
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test func aKeyThatCarriesNoTextMayGoToASecureField() {
        let aim = MacDesktop.KeyAim(element: Self.password, text: false, sameElement: true)
        #expect(throws: Never.self) { try MacDesktop.validateKeys(app: Self.app, window: nil, aim: aim, facts: Self.facts(focused: Self.password)) }
    }
}

@Suite struct ForegroundPointerTests {
    static let app = AppRef(name: "Doc", bundleId: "com.example.doc", pid: 100)

    static func facts(onScreen: Bool, top: (CGWindowID, pid_t)?) -> MacDesktop.WindowFacts {
        var f = MacDesktop.WindowFacts()
        f.frontmostPid = { 100 }
        f.focusedWindow = { _ in 2 }
        f.owner = { _ in 100 }
        f.onScreen = { _ in onScreen }
        f.topWindow = { _ in top.map { (id: $0.0, pid: $0.1) } }
        return f
    }

    @Test func pointerInputIsWithheldWhenTheObservedWindowNeverCameOnScreen() {
        let p = [ScreenPoint(x: 10, y: 10)]
        // Nothing ordinary under the point (the desktop), or another window of the same app there.
        #expect(throws: DesktopError.self) { try MacDesktop.validatePointer(p, app: Self.app, window: 1, facts: Self.facts(onScreen: false, top: nil)) }
        #expect(throws: DesktopError.self) { try MacDesktop.validatePointer(p, app: Self.app, window: 1, facts: Self.facts(onScreen: false, top: (2, 100))) }
        #expect(throws: Never.self) { try MacDesktop.validatePointer(p, app: Self.app, window: 1, facts: Self.facts(onScreen: true, top: (1, 100))) }
        // Without an observed window (a menu-bar target) there is nothing to be on screen.
        #expect(throws: Never.self) { try MacDesktop.validatePointer(p, app: Self.app, window: nil, facts: Self.facts(onScreen: false, top: nil)) }
    }
}

@Suite struct PasteTests {
    static func loan(_ log: OrderLog, lends: Bool = true) -> PasteLoan<Int> {
        PasteLoan<Int>(lend: { _ in
                           log.add("lend")
                           guard lends else { throw DesktopError.failed("the pasteboard did not take the text") }
                           return 7
                       },
                       settle: { log.add("settle \($0)") },
                       mark: { log.add("mark"); return nil })
    }

    @Test func thePasteboardIsLentOnlyAfterTheDestinationChecksAndRightBeforeTheKey() async throws {
        let log = OrderLog()
        let loan = Self.loan(log)
        let poster = HeldKeyReleaseTests.poster(log, "test.paste.order")
        await #expect(throws: DesktopError.self) {
            try await poster.run(signal: OperationSignal(), validate: { log.add("validate"); throw DesktopError.destinationChanged("another app is in front") }) {
                try MacDesktop.pasteBatch("secret", loan: loan)($0, .process(0), { log.add("recheck") })
            }
        }
        #expect(log.all == ["validate"], "a refused paste never touches the pasteboard")
        #expect(!loan.isLent && loan.mark == nil)

        try await poster.run(signal: OperationSignal(), validate: { log.add("validate") }) {
            try MacDesktop.pasteBatch("secret", loan: loan)($0, .process(0), { log.add("recheck") })
        }
        let accepted = Array(log.all.dropFirst())
        #expect(Array(accepted.prefix(4)) == ["validate", "mark", "lend", "recheck"], "the destination is checked again after the lend")
        #expect(accepted.dropFirst(4).allSatisfy { $0 == "event" } && accepted.count > 4)
        #expect(loan.isLent && loan.mark != nil)
        loan.settle()
        loan.settle()
        #expect(log.all.filter { $0.hasPrefix("settle") } == ["settle 7"], "the pasteboard is given back once")
    }

    @Test func aDestinationThatChangesDuringTheLendSendsNoKeyAndGivesThePasteboardBack() async {
        let log = OrderLog()
        let loan = Self.loan(log)
        await #expect(throws: DesktopError.self) {
            try await HeldKeyReleaseTests.poster(log, "test.paste.recheck").run(signal: OperationSignal()) {
                try MacDesktop.pasteBatch("x", loan: loan)($0, .process(0), { throw DesktopError.destinationChanged("focus moved") })
            }
        }
        #expect(!log.all.contains("event"))
        loan.settle()
        #expect(log.all.contains("settle 7"))
    }

    @Test func aPasteboardThatRefusesTheTextSendsNoKey() async {
        let log = OrderLog()
        let loan = Self.loan(log, lends: false)
        await #expect(throws: DesktopError.self) {
            try await HeldKeyReleaseTests.poster(log, "test.paste.refused").run(signal: OperationSignal()) {
                try MacDesktop.pasteBatch("x", loan: loan)($0, .process(0), {})
            }
        }
        #expect(!log.all.contains("event") && !loan.isLent)
    }

    final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        let values: [PasteFocus?]
        init(_ values: [PasteFocus?]) { self.values = values }
        func next() -> PasteFocus? { lock.withLock { defer { n += 1 }; return values[min(n, values.count - 1)] } }
    }

    static var field: AXUIElement { AXUIElementCreateApplication(911) }
    static var other: AXUIElement { AXUIElementCreateApplication(912) }

    @Test func onlyThePastedTextInTheSameElementCountsAsThePaste() {
        let before = PasteFocus(location: 3, length: 0, characters: 10, element: Self.field)
        #expect(PasteFocus(location: 9, length: 0, characters: 16, element: Self.field).showsPaste(after: before, inserted: 6))
        // A click still being handled moves the caret but changes no text.
        #expect(!PasteFocus(location: 0, length: 0, characters: 10, element: Self.field).showsPaste(after: before, inserted: 6))
        #expect(!PasteFocus(location: 3, length: 4, characters: 10, element: Self.field).showsPaste(after: before, inserted: 6))
        // The focus went to another element: its text says nothing about the paste.
        #expect(!PasteFocus(location: 9, length: 0, characters: 16, element: Self.other).showsPaste(after: before, inserted: 6))
        // Text replacing a selection of the same length leaves the length as it was and the caret after the text.
        let selected = PasteFocus(location: 3, length: 6, characters: 10, element: Self.field)
        #expect(PasteFocus(location: 9, length: 0, characters: 10, element: Self.field).showsPaste(after: selected, inserted: 6))
        #expect(!PasteFocus(location: 4, length: 0, characters: 10, element: Self.field).showsPaste(after: selected, inserted: 6))
        // Without a length, only the caret right after the text counts.
        let caretOnly = PasteFocus(location: 3, length: 0, characters: nil)
        #expect(PasteFocus(location: 9, length: 0, characters: nil).showsPaste(after: caretOnly, inserted: 6))
        #expect(!PasteFocus(location: 5, length: 0, characters: nil).showsPaste(after: caretOnly, inserted: 6))
    }

    @Test func aPasteCountsAsTakenOnceTheFocusedTextShowsIt() async {
        let before = PasteFocus(location: 3, length: 0, characters: 10)
        let reads = Reads([before, PasteFocus(location: 0, length: 0, characters: 10), PasteFocus(location: 9, length: 0, characters: 16)])
        let taken = await MacDesktop.pasteTaken(after: before, inserted: 6, read: { reads.next() }, timeoutMs: 2000, revoked: { false })
        #expect(taken)
    }

    @Test func aPasteWithoutEvidenceIsNotTakenOnATimer() async {
        let before = PasteFocus(location: 3, length: 2, characters: 10)
        let start = DispatchTime.now()
        let taken = await MacDesktop.pasteTaken(after: before, inserted: 4, read: { before }, timeoutMs: 120, revoked: { false })
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        #expect(!taken)
        #expect(ms >= 100 && ms < 10_000, "\(ms) ms")
        let unreadable = await MacDesktop.pasteTaken(after: nil, inserted: 4, read: { nil }, timeoutMs: 60, revoked: { false })
        #expect(!unreadable)
    }

    @Test func theWaitForThePasteEndsWhenTheOperationLosesItsPermission() async {
        let signal = OperationSignal()
        signal.revoke("the time budget ran out")
        let start = DispatchTime.now()
        let taken = await MacDesktop.pasteTaken(after: nil, inserted: 1, read: { nil }, timeoutMs: 60_000, revoked: { signal.isRevoked })
        #expect(!taken)
        #expect(Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 < 5_000)
    }

    @Test func aLoanGivesBackWhatTheBoardHeldUnlessSomeoneWroteSince() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("rcu.tests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("mine", forType: .string)
        let loan = try #require(Pasteboard.lend("lent", board: board))
        #expect(board.string(forType: .string) == "lent")
        Pasteboard.settle(loan, board: board)
        #expect(board.string(forType: .string) == "mine")

        let second = try #require(Pasteboard.lend("lent", board: board))
        board.clearContents()
        board.setString("copied meanwhile", forType: .string)
        Pasteboard.settle(second, board: board)
        #expect(board.string(forType: .string) == "copied meanwhile")
    }

    @Test func aBoardCopiedToAfterItWasReadIsNotLent() {
        let board = NSPasteboard(name: NSPasteboard.Name("rcu.tests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("mine", forType: .string)
        let saved = Pasteboard.save(board: board)
        board.clearContents()
        board.setString("copied during the wait", forType: .string)
        #expect(throws: DesktopError.self) { try Pasteboard.lend("lent", over: saved, board: board) }
        #expect(board.string(forType: .string) == "copied during the wait")
    }
}

/// Seconds since the person's last input, one reading per call (the last one repeats).
final class Readings: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    let values: [Double]
    init(_ values: [Double]) { self.values = values }
    func next() -> Double { lock.withLock { defer { n += 1 }; return values[min(n, values.count - 1)] } }
}

@Suite struct IdleWaitTests {
    @Test func onlyAWaitForThePersonReportsThatItWaited() async {
        let idle = await UserPresence.idleWait(minIdle: 1, timeout: 1, enabled: true, sinceInput: { 5 })
        #expect(idle.idle && !idle.waited)
        let readings = Readings([0, 2])
        let paused = await UserPresence.idleWait(minIdle: 1, timeout: 5, enabled: true, sinceInput: { readings.next() })
        #expect(paused.idle && paused.waited)
        let stillBusy = await UserPresence.idleWait(minIdle: 1, timeout: 0.15, enabled: true, sinceInput: { 0 })
        #expect(!stillBusy.idle && stillBusy.waited)
    }

    @Test func focusMayMoveWithRcusOwnInputWhenNobodyWasWaitedFor() {
        let el = AXUIElementCreateApplication(921)
        #expect(!MacDesktop.keyAim(element: el, text: true, waited: false, activated: false).sameElement)
        #expect(MacDesktop.keyAim(element: el, text: true, waited: true, activated: false).sameElement)
        #expect(!MacDesktop.keyAim(element: el, text: true, waited: true, activated: true).sameElement)
        #expect(MacDesktop.keyAim(element: el, text: true, waited: false, activated: false).text)
    }
}

@Suite struct ShortcutLayoutTests {
    /// A layout like Russian: its plain and Shift states give Cyrillic letters, its Command states Latin ones.
    static func translate(_ code: UInt16, _ state: UInt32) -> Character? {
        let cyrillic: [Character] = ["ф", "и", "с"], latin: [Character] = ["a", "b", "c"]
        guard code < 3 else { return nil }
        let shift = KeyMap.typingStates[1].0, cmd = KeyMap.commandStates[0].0, cmdShift = KeyMap.commandStates[1].0
        switch state {
        case 0: return cyrillic[Int(code)]
        case shift: return Character(cyrillic[Int(code)].uppercased())
        case cmd: return latin[Int(code)]
        case cmdShift: return Character(latin[Int(code)].uppercased())
        default: return nil
        }
    }

    @Test func aLatinShortcutFindsItsKeyOnALayoutWithoutLatinLetters() {
        let chars = KeyMap.table(states: KeyMap.typingStates, translate: Self.translate)
        let command = KeyMap.table(states: KeyMap.commandStates, translate: Self.translate)
        let ascii = [Character("c"): KeyMap.Stroke(keyCode: 9, modifiers: []), Character("v"): KeyMap.Stroke(keyCode: 9, modifiers: [])]
        let cuts = KeyMap.shortcutTable(characters: chars, command: command, ascii: ascii)
        func stroke(_ key: String, _ mods: [Modifier] = []) -> KeyMap.Stroke? {
            KeyMap.stroke(for: KeyCombo(key: key, modifiers: mods), characters: chars, shortcuts: cuts)
        }
        #expect(stroke("c", [.command]) == KeyMap.Stroke(keyCode: 2, modifiers: [.command]), "the layout's own Command state wins")
        #expect(stroke("V", [.command]) == KeyMap.Stroke(keyCode: 9, modifiers: [.command]), "the ASCII layout fills what is still missing")
        #expect(stroke("a", [.control]) == KeyMap.Stroke(keyCode: 0, modifiers: [.control]))
        // Without Command or Control that key types the layout's own letter: the character is typed as Unicode instead.
        #expect(stroke("c") == nil)
        #expect(stroke("c", [.shift]) == nil)
        #expect(stroke("с") == KeyMap.Stroke(keyCode: 2, modifiers: []))
    }

    /// A layout like "Dvorak - QWERTY ⌘": key 0 types "i" but reads Command combos as "c", key 1 types "c" but reads "j".
    static func dvorakQwerty(_ code: UInt16, _ state: UInt32) -> Character? {
        let typing: [Character] = ["i", "c", "x"], command: [Character] = ["c", "j", "x"]
        guard code < 3 else { return nil }
        switch state {
        case 0: return typing[Int(code)]
        case KeyMap.commandStates[0].0: return command[Int(code)]
        default: return nil
        }
    }

    @Test func aCommandComboTakesTheKeyTheLayoutReadsUnderCommand() {
        let chars = KeyMap.table(states: KeyMap.typingStates, translate: Self.dvorakQwerty)
        let remapped = KeyMap.commandKeys(characters: chars, translate: Self.dvorakQwerty)
        func stroke(_ key: String, _ mods: [Modifier]) -> KeyMap.Stroke? {
            KeyMap.stroke(for: KeyCombo(key: key, modifiers: mods), characters: chars, shortcuts: [:], commandKeys: remapped)
        }
        #expect(stroke("c", [.command]) == KeyMap.Stroke(keyCode: 0, modifiers: [.command]))
        #expect(stroke("x", [.command]) == KeyMap.Stroke(keyCode: 2, modifiers: [.command]), "a key that agrees keeps its typing key")
        #expect(stroke("c", [.control]) == KeyMap.Stroke(keyCode: 1, modifiers: [.control]), "Control combos read the typing state")
        #expect(stroke("c", []) == KeyMap.Stroke(keyCode: 1, modifiers: []))
        // Latin letters missing from the typing state (Russian above) are the shortcut table's, not remaps.
        let russian = KeyMap.table(states: KeyMap.typingStates, translate: Self.translate)
        #expect(KeyMap.commandKeys(characters: russian, translate: Self.translate).isEmpty)
    }
}

@Suite struct DeliveryRouteTests {
    @Test func backgroundRoutingNeverDependsOnEarlierDeliveries() {
        #expect(MacDesktop.pointerRoute(preference: .backgroundFirst, canAddressWindows: true, hover: false, windowShown: true) == .background)
        #expect(MacDesktop.pointerRoute(preference: .foreground, canAddressWindows: true, hover: false, windowShown: true) == .activate)
        #expect(MacDesktop.pointerRoute(preference: .backgroundFirst, canAddressWindows: true, hover: true, windowShown: true) == .activate)
        #expect(MacDesktop.pointerRoute(preference: .backgroundFirst, canAddressWindows: false, hover: false, windowShown: true) == .activate)
        #expect(MacDesktop.pointerRoute(preference: .backgroundFirst, canAddressWindows: true, hover: false, windowShown: false) == .activate)
        for preference in [DeliveryPreference.backgroundFirst, .foreground] {
            #expect(MacDesktop.keyRoute(preference: preference, available: true, frontmost: true, windowShown: true) == .frontmostHID)
        }
        #expect(MacDesktop.keyRoute(preference: .backgroundFirst, available: true, frontmost: false, windowShown: true) == .background)
        #expect(MacDesktop.keyRoute(preference: .backgroundFirst, available: false, frontmost: false, windowShown: true) == .activate)
        #expect(MacDesktop.keyRoute(preference: .backgroundFirst, available: true, frontmost: false, windowShown: false) == .activate)
        #expect(MacDesktop.keyRoute(preference: .foreground, available: true, frontmost: false, windowShown: true) == .activate)
    }

    @Test func textIsNotDeliveredOnlyWhenOneKeyWentOutInTheBackgroundAndNothingShowed() {
        func notDelivered(_ e: DesktopError) -> Bool { if case .notDelivered = e { return true }; return false }
        func failed(_ e: DesktopError) -> Bool { if case .failed = e { return true }; return false }
        #expect(notDelivered(MacDesktop.unreceived("x", mode: .background, sawEffect: false, oneKey: true)))
        #expect(failed(MacDesktop.unreceived("x", mode: .background, sawEffect: false, oneKey: false)))
        #expect(failed(MacDesktop.unreceived("x", mode: .background, sawEffect: true, oneKey: true)))
        #expect(failed(MacDesktop.unreceived("x", mode: .foreground, sawEffect: false, oneKey: true)))
        #expect(failed(MacDesktop.unreceived("x", mode: .accessibility, sawEffect: false, oneKey: true)))
    }

    @Test func unaddressedEventsAreNamed() {
        #expect(MacDesktop.unaddressedNote(0) == nil)
        #expect(MacDesktop.unaddressedNote(3)?.contains("3 pointer event(s)") == true)
    }
}

extension ForegroundPointerTests {
    @Test func pointerRejectsRegularSiblingButAllowsOverlays() {
        let p = [ScreenPoint(x: 10, y: 10)]
        var facts = Self.facts(onScreen: true, top: (2, 100))
        facts.layer = { _ in 0 }
        #expect(throws: DesktopError.self) { try MacDesktop.validatePointer(p, app: Self.app, window: 1, facts: facts) }
        #expect(throws: Never.self) { try MacDesktop.validatePointer(p, app: Self.app, window: 2, facts: facts) }
        #expect(throws: Never.self) { try MacDesktop.validatePointer(p, app: Self.app, window: nil, facts: facts) }
        facts.layer = { _ in 3 }
        #expect(throws: Never.self) { try MacDesktop.validatePointer(p, app: Self.app, window: 1, facts: facts) }
    }

    @Test func windowHeaderRequiresUsableAXAnswer() {
        for answer in [AX.Answer.stalled, .gone, .permissionDenied, .values([]), .values([nil, nil, nil, nil, nil]),
                       .values(["" as CFString, nil, nil, nil, nil]), .values(["AXUnknown" as CFString, nil, nil, nil, nil])] {
            #expect(MacDesktop.windowHeader(answer) == nil)
        }
        #expect(MacDesktop.windowHeader(.values(["AXWindow" as CFString, nil, nil, nil, nil]))?.isDialog == false)
        #expect(MacDesktop.windowHeader(.values(["AXWindow" as CFString, nil, kCFBooleanTrue, nil, nil]))?.isDialog == true)
        #expect(MacDesktop.windowHeader(.values(["AXSheet" as CFString, nil, nil, nil, nil]))?.isDialog == true)
    }

    @Test func popupOpenerStopsOnUncertainOrAlreadyOpen() throws {
        for result in [AXError.cannotComplete, .success, .actionUnsupported] {
            var attempts = 0
            let click = try MacDesktop.needsPopupClick(openers: [
                { attempts += 1; return result },
                { attempts += 1; return .actionUnsupported }
            ], isOpen: { false })
            #expect(attempts == (result == .actionUnsupported ? 2 : 1))
            #expect(click == (result == .actionUnsupported))
        }
        var attempts = 0
        let click = try MacDesktop.needsPopupClick(openers: [{ attempts += 1; return .success }], isOpen: { true })
        #expect(!click && attempts == 0)
    }
}
