import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(type: CGEventType, revoked: Bool)] = []
    let signal: OperationSignal
    var revokeAfter: ((CGEventType, Int) -> Bool)?

    init(signal: OperationSignal) { self.signal = signal }

    func sink(_ e: CGEvent, _ t: EventPoster.Target) {
        let n: Int = lock.withLock {
            events.append((e.type, signal.isRevoked))
            return events.count
        }
        if revokeAfter?(e.type, n) == true { signal.revoke("cancelled") }
    }

    var all: [(type: CGEventType, revoked: Bool)] { lock.withLock { events } }
    /// Events posted after the revocation was observed.
    var afterRevocation: [CGEventType] { all.filter(\.revoked).map(\.type) }
}

@Suite struct InputCancellationTests {
    static let releases: Set<CGEventType> = [.leftMouseUp, .rightMouseUp, .otherMouseUp, .keyUp]

    @Test func dragStopsWithinOneEventAndReleasesTheButton() async throws {
        let signal = OperationSignal()
        let log = EventLog(signal: signal)
        log.revokeAfter = { type, _ in type == .leftMouseDragged && log.all.filter { $0.type == .leftMouseDragged }.count == 5 }
        let poster = EventPoster(sink: { log.sink($0, $1) }, label: "test.drag")
        let points = (0..<50).map { ScreenPoint(x: Double($0), y: 10) }
        await #expect(throws: DesktopError.self) {
            try await poster.run(signal: signal) { try $0.drag(points, pacingMicros: 0, button: .left, modifiers: [], target: .process(0)) }
        }
        #expect(log.all.filter { $0.type == .leftMouseDragged }.count == 5)
        #expect(log.afterRevocation == [.leftMouseUp])
    }

    @Test func aBatchQueuedAfterCancellationNeverStarts() async {
        let signal = OperationSignal()
        let log = EventLog(signal: signal)
        let poster = EventPoster(sink: { log.sink($0, $1) }, label: "test.queued")
        signal.revoke("cancelled")
        await #expect(throws: DesktopError.self) {
            try await poster.run(signal: signal) { try $0.click(ScreenPoint(x: 1, y: 1), button: .left, count: 1, modifiers: [], target: .process(0)) }
        }
        #expect(log.all.isEmpty)
    }

    @Test func typingStopsBetweenCharacters() async {
        let signal = OperationSignal()
        let log = EventLog(signal: signal)
        log.revokeAfter = { type, _ in type == .keyUp }
        let poster = EventPoster(sink: { log.sink($0, $1) }, label: "test.type")
        await #expect(throws: DesktopError.self) {
            try await poster.run(signal: signal) { try $0.type("hello", target: .process(0), perEvent: 1) }
        }
        #expect(log.all.filter { $0.type == .keyDown }.count == 1)
        #expect(log.afterRevocation.allSatisfy { Self.releases.contains($0) })
    }

    @Test func modifiersHeldWhenCancelledAreReleased() async {
        let signal = OperationSignal()
        let log = EventLog(signal: signal)
        // Revoke right after the command key goes down (a flags-changed event), before the letter.
        log.revokeAfter = { _, n in n == 1 }
        let poster = EventPoster(sink: { log.sink($0, $1) }, label: "test.mods")
        await #expect(throws: DesktopError.self) {
            try await poster.run(signal: signal) { try $0.key(KeyCombo(key: "n", modifiers: [.command]), target: .process(0)) }
        }
        #expect(log.all.first?.type == .flagsChanged)
        #expect(!log.all.contains { $0.type == .keyDown })
        // The only event after the revocation is the command key's release.
        #expect(log.afterRevocation == [.flagsChanged])
    }

    @Test func aDeliberateHoldSurvivesItsBatchAndCanBeReleasedAfterCancellation() async throws {
        let signal = OperationSignal()
        let log = EventLog(signal: signal)
        let poster = EventPoster(sink: { log.sink($0, $1) }, label: "test.hold")
        try await poster.run(signal: signal) { try $0.key(KeyCombo(key: "space"), target: .process(0), phase: .down) }
        #expect(log.all.map(\.type) == [.keyDown])
        signal.revoke("cancelled")
        try await poster.releaseKey(KeyCombo(key: "space"), fallback: .hid)
        #expect(log.all.map(\.type) == [.keyDown, .keyUp])
    }

    @Test func validationFailureSendsNothing() async {
        let signal = OperationSignal()
        let log = EventLog(signal: signal)
        let poster = EventPoster(sink: { log.sink($0, $1) }, label: "test.validate")
        await #expect(throws: DesktopError.self) {
            try await poster.run(signal: signal, validate: { throw DesktopError.destinationChanged("another app is in front") }) {
                try $0.click(ScreenPoint(x: 1, y: 1), button: .left, count: 1, modifiers: [], target: .hid)
            }
        }
        #expect(log.all.isEmpty)
        #expect(signal.activeMutations == 0)
    }

    @Test func exactInsertionAcknowledgement() {
        let all = NSRange(location: 0, length: 5)
        #expect(MacDesktop.insertionResult(before: "hello", selection: all, inserted: "hello", after: "hello") == .applied)
        #expect(MacDesktop.insertionResult(before: "hello", selection: all, inserted: "world", after: "world") == .applied)
        #expect(MacDesktop.insertionResult(before: "ab", selection: NSRange(location: 1, length: 0), inserted: "X", after: "aXb") == .applied)
        // A substring of the result is not proof of the replacement.
        #expect(MacDesktop.insertionResult(before: "hello", selection: all, inserted: "lo", after: "hello") == .unavailable)
        #expect(MacDesktop.insertionResult(before: "hello", selection: all, inserted: "world", after: "helloworld") == .mismatch("helloworld"))
        #expect(MacDesktop.insertionResult(before: "abc", selection: nil, inserted: "d", after: "abcd") == .applied)
        #expect(MacDesktop.insertionResult(before: "abc", selection: nil, inserted: "d", after: "abc") == .unavailable)
    }
}

@Suite struct DestinationTests {
    static let app = AppRef(name: "Doc", bundleId: "com.example.doc", pid: 100)

    static func facts(front: pid_t?, focused: CGWindowID?, top: (CGWindowID, pid_t)? = nil, owners: [CGWindowID: pid_t] = [:]) -> MacDesktop.WindowFacts {
        var f = MacDesktop.WindowFacts()
        f.frontmostPid = { front }
        f.focusedWindow = { _ in focused }
        f.owner = { owners[$0] }
        f.topWindow = { _ in top.map { (id: $0.0, pid: $0.1) } }
        f.onScreen = { _ in true }
        f.focusedElement = { _ in nil }
        return f
    }

    @Test func keysAreWithheldWhenAnotherAppBecameFrontmostDuringTheWait() {
        #expect(throws: DesktopError.self) { try MacDesktop.validateKeys(app: Self.app, window: nil, facts: Self.facts(front: 200, focused: 1)) }
        #expect(throws: Never.self) { try MacDesktop.validateKeys(app: Self.app, window: nil, facts: Self.facts(front: 100, focused: 1)) }
    }

    @Test func keysAreWithheldWhenFocusMovedToAnotherDocument() {
        // The observed small document (window 1) lost focus to a larger one (window 2) of the same app.
        #expect(throws: DesktopError.self) { try MacDesktop.validateKeys(app: Self.app, window: 1, facts: Self.facts(front: 100, focused: 2)) }
        #expect(throws: Never.self) { try MacDesktop.validateKeys(app: Self.app, window: 1, facts: Self.facts(front: 100, focused: 1)) }
    }

    @Test func clicksAreWithheldWhenAnotherAppsWindowCoversThePoint() {
        let p = [ScreenPoint(x: 10, y: 10)]
        #expect(throws: DesktopError.self) {
            try MacDesktop.validatePointer(p, app: Self.app, window: 1, facts: Self.facts(front: 100, focused: 1, top: (9, 300), owners: [1: 100]))
        }
        #expect(throws: Never.self) {
            try MacDesktop.validatePointer(p, app: Self.app, window: 1, facts: Self.facts(front: 100, focused: 1, top: (1, 100), owners: [1: 100]))
        }
        // A web app's windows belong to its browser process: the observed window's owner counts as the app.
        #expect(throws: Never.self) {
            try MacDesktop.validatePointer(p, app: Self.app, window: 1, facts: Self.facts(front: 100, focused: 1, top: (1, 555), owners: [1: 555]))
        }
    }

    @Test func routingNeverPicksAWindowBySize() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let macDir = root.appendingPathComponent("Sources/RCUMac")
        let enumerator = try #require(FileManager.default.enumerator(at: macDir, includingPropertiesForKeys: nil))
        var checked = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(!text.contains("largestWindowId"), "\(url.lastPathComponent) routes input to the largest window")
            checked += 1
        }
        #expect(checked >= 10)
    }
}

/// A menu bar of fake items: File › Export › PNG.
final class FakeMenus: MenuDriver, @unchecked Sendable {
    final class Item { let title: String; var children: [Item]; var enabled = true; var open = false
        init(_ t: String, _ c: [Item] = []) { title = t; children = c } }
    let bar = Item("bar", [Item("File", [Item("Export", [Item("PNG")])])])
    var actions: [String] = []
    var onPress: ((String) -> Void)?
    /// Whether the accessibility cancel closes a menu (some apps ignore it).
    var cancelCloses = true
    /// Whether an Escape can reach the app (it is frontmost).
    var escapeReaches = true
    /// Whether one Escape ends the whole menu tracking session, as on macOS, or closes only the innermost menu.
    var escapeClosesAll = true
    private var opened: [Item] = []
    func menuBar() -> Item? { bar }
    func children(_ container: Item) -> [Item] { container.children }
    func title(_ item: Item) -> String? { item.title }
    func isEnabled(_ item: Item) -> Bool { item.enabled }
    func press(_ item: Item) {
        actions.append("press \(item.title)")
        item.open = !item.children.isEmpty
        if item.open { opened.append(item) }
        onPress?(item.title)
    }
    func openedMenu(of item: Item) -> Item? { item.open ? item : nil }
    func cancel(_ menu: Item) { actions.append("cancel \(menu.title)"); if cancelCloses { menu.open = false } }
    func isOpen(_ menu: Item) -> Bool { menu.open }
    func escape() -> Bool {
        guard escapeReaches else { return false }
        actions.append("escape")
        if escapeClosesAll { opened.forEach { $0.open = false } } else { opened.last(where: \.open)?.open = false }
        return true
    }
}

@Suite struct MenuCleanupTests {
    @Test func cancellationWithAMenuOpenSendsNothingMoreAndReportsIt() async {
        let menus = FakeMenus()
        let ctx = OperationContext()
        menus.onPress = { title in if title == "File" { ctx.signal.revoke("cancelled") } }
        var message = ""
        do {
            _ = try await OperationContext.$current.withValue(ctx) {
                try await MacDesktop.pressThroughOpenMenu(["File", "Export", "PNG"], driver: menus)
            }
        } catch DesktopError.cancelled(let m) { message = m } catch {}
        #expect(menus.actions == ["press File"], "no further press and no closing input: \(menus.actions)")
        #expect(message.contains("left open"))
    }

    @Test func aFailureBeforeCancellationClosesTheMenusItOpened() async throws {
        let menus = FakeMenus()
        menus.bar.children[0].children[0].children[0].enabled = false
        let pressed = try await MacDesktop.pressThroughOpenMenu(["File", "Export", "PNG"], driver: menus)
        #expect(!pressed)
        #expect(menus.actions == ["press File", "press Export", "cancel Export", "cancel File"], "no Escape after a cancel that worked")
    }

    @Test func nestedMenusTheCancelLeftOpenGetOneEscapeWhenItClosesThemAll() async throws {
        let menus = FakeMenus()
        menus.cancelCloses = false
        menus.bar.children[0].children[0].children[0].enabled = false
        let pressed = try await MacDesktop.pressThroughOpenMenu(["File", "Export", "PNG"], driver: menus)
        #expect(!pressed)
        #expect(menus.actions == ["press File", "press Export", "cancel Export", "cancel File", "escape"],
                "a second Escape would reach the key window")
    }

    @Test func eachEscapeIsSentOnlyWhileAMenuIsStillOpen() async throws {
        let menus = FakeMenus()
        menus.cancelCloses = false
        menus.escapeClosesAll = false
        menus.bar.children[0].children[0].children[0].enabled = false
        _ = try await MacDesktop.pressThroughOpenMenu(["File", "Export", "PNG"], driver: menus)
        #expect(menus.actions == ["press File", "press Export", "cancel Export", "cancel File", "escape", "escape"])
    }

    @Test func noEscapeIsSentToAnAppThatIsNotInFront() async throws {
        let menus = FakeMenus()
        menus.cancelCloses = false
        menus.escapeReaches = false
        menus.bar.children[0].children[0].children[0].enabled = false
        _ = try await MacDesktop.pressThroughOpenMenu(["File", "Export", "PNG"], driver: menus)
        #expect(!menus.actions.contains("escape"))
    }

    @Test func anUnsupportedKeySendsNothingAndHoldsNothing() async {
        let signal = OperationSignal()
        let log = EventLog(signal: signal)
        let poster = EventPoster(sink: { log.sink($0, $1) }, label: "test.unsupported")
        await #expect(throws: DesktopError.self) {
            try await poster.run(signal: signal) { try $0.key(KeyCombo(key: "nosuchkey", modifiers: [.command]), target: .process(0)) }
        }
        #expect(log.all.isEmpty)
        #expect(signal.activeMutations == 0)
    }
}

@Test func onlyErrorsThatProveNothingRanFallBackToAClick() {
    #expect(MacDesktop.surelyNotPerformed(.actionUnsupported))
    #expect(MacDesktop.surelyNotPerformed(.invalidUIElement))
    #expect(!MacDesktop.surelyNotPerformed(.cannotComplete), "a late answer may follow a press that happened")
    #expect(!MacDesktop.surelyNotPerformed(.failure))
}

@Suite struct IdleEventTests {
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [(type: CGEventType, flags: CGEventFlags)] = []
        func sink(_ e: CGEvent, _ t: EventPoster.Target) { lock.withLock { events.append((e.type, e.flags)) } }
        var all: [(type: CGEventType, flags: CGEventFlags)] { lock.withLock { events } }
    }

    static let modifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]

    @Test func anEventThatChangesNothingCarriesTheModifiersAsTheyAre() async throws {
        let seen = Seen()
        let poster = EventPoster(sink: { seen.sink($0, $1) }, label: "test.idle")
        try await poster.run(signal: nil) { try $0.idle(target: .process(0)) }
        #expect(seen.all.map(\.type) == [.flagsChanged])
        #expect(seen.all.first?.flags.intersection(Self.modifiers).isEmpty == true)
        // While a key is held across steps the event says so: it must not read as that key's release.
        try await poster.run(signal: nil) { try $0.key(KeyCombo(key: "shift"), target: .process(0), phase: .down) }
        try await poster.run(signal: nil) { try $0.idle(target: .process(0)) }
        #expect(seen.all.last?.type == .flagsChanged && seen.all.last?.flags.intersection(Self.modifiers) == .maskShift)
        try await poster.run(signal: nil) { try $0.key(KeyCombo(key: "shift"), target: .process(0), phase: .up) }
    }

    @Test func aCancelledCallSendsNone() async {
        let seen = Seen()
        let poster = EventPoster(sink: { seen.sink($0, $1) }, label: "test.idle.cancelled")
        let signal = OperationSignal()
        signal.revoke("cancelled")
        await #expect(throws: DesktopError.self) { try await poster.run(signal: signal) { try $0.idle(target: .process(0)) } }
        #expect(seen.all.isEmpty)
    }
}
