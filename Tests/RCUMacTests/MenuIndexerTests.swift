import Testing
import ApplicationServices
import Foundation
@testable import RCUMac
@testable import RCUCore

@Test func shortcutStrings() {
    #expect(MenuIndexer.shortcutString(char: "S", virtualKey: nil, modifiers: 1) == "cmd+shift+s")
    #expect(MenuIndexer.shortcutString(char: nil, virtualKey: 51, modifiers: 9) == "shift+backspace")
    #expect(MenuIndexer.shortcutString(char: "N", virtualKey: nil, modifiers: 0) == "cmd+n")
    #expect(MenuIndexer.shortcutString(char: nil, virtualKey: 120, modifiers: 8) == "f2")
    #expect(MenuIndexer.shortcutString(char: nil, virtualKey: nil, modifiers: 0) == nil)
}

@Test func menuTitleNormalization() {
    #expect(MenuIndexer.normalize("Speichern unter …") == "speichern unter")
    #expect(MenuIndexer.normalize("Item hinzufügen") == "item hinzufugen")
    #expect(MenuIndexer.key(["Finder", "Empty Trash…"]) != MenuIndexer.key(["Finder", "Empty Trash"]),
            "a command and its alternate keep their own elements")
}

@Test func missingPermissionGuidanceNamesHost() {
    let report = PermissionReport(accessibility: false, screenRecording: false, host: "Codex", backgroundDelivery: true)
    #expect(report.guidance.count == 2)
    #expect(report.guidance.allSatisfy { $0.contains("Codex") })
    #expect(PermissionReport(accessibility: true, screenRecording: true, host: "Claude", backgroundDelivery: true).guidance.isEmpty)
}

@Suite struct MenuCacheTests {
    /// Stands in for the app: what it has reported, and a menu bar whose every reading is counted.
    final class App: @unchecked Sendable {
        private let lock = NSLock()
        private var _activity = AXEventCenter.Activity(events: 0, menuEvents: 0, observed: true)
        private var _builds = 0
        private var _now = Date(timeIntervalSince1970: 1_000_000)

        var builds: Int { lock.withLock { _builds } }
        var now: Date { lock.withLock { _now } }
        func pass(_ seconds: TimeInterval) { lock.withLock { _now += seconds } }
        func report(events: Int = 0, menuEvents: Int = 0) {
            lock.withLock {
                _activity.events += events + menuEvents
                _activity.menuEvents += menuEvents
            }
        }
        func unwatchable() { lock.withLock { _activity.observed = false } }
        /// The app stops answering partway through its menus.
        var stalls = false

        func cache() -> MenuCache {
            MenuCache(activity: { [self] _ in lock.withLock { _activity } }, build: { [self] _ in
                lock.withLock {
                    _builds += 1
                    return MenuIndexer.Index(commands: [MenuCommand(path: ["Edit", "Copy"], enabled: false)], items: [:], builtAt: _now,
                                             complete: !stalls)
                }
            })
        }
    }

    @Test func menusReadOnlyInPartAreReadAgainNextTime() {
        let app = App()
        app.stalls = true
        let cache = app.cache()
        #expect(cache.index(pid: 1, now: app.now).complete == false)
        #expect(cache.index(pid: 1, now: app.now).commands.count == 1, "what was read is still used")
        #expect(app.builds == 2, "a partial index is not kept")
        app.stalls = false
        _ = cache.index(pid: 1, now: app.now)
        _ = cache.index(pid: 1, now: app.now)
        #expect(app.builds == 3)
    }

    @Test func anUntouchedAppKeepsItsIndexHoweverOldItIs() {
        let app = App(), cache = app.cache()
        #expect(cache.index(pid: 1, now: app.now).commands.map(\.stale) == [false])
        app.pass(3600)
        #expect(cache.index(pid: 1, now: app.now).commands.map(\.stale) == [false])
        #expect(app.builds == 1, "age alone rebuilds nothing")
    }

    @Test func useMarksTheStatesStaleAndRebuildsOnlyOnceTheIndexIsOld() {
        let app = App(), cache = app.cache()
        _ = cache.index(pid: 1, now: app.now)
        app.report(events: 2)
        app.pass(5)
        #expect(cache.index(pid: 1, now: app.now).commands.map(\.stale) == [true], "selecting text may have enabled Copy")
        #expect(app.builds == 1)
        app.pass(MenuCache.maxAge)
        #expect(cache.index(pid: 1, now: app.now).commands.map(\.stale) == [false])
        #expect(app.builds == 2)
        app.pass(5)
        #expect(cache.index(pid: 1, now: app.now).commands.map(\.stale) == [false], "nothing happened since the rebuild")
        #expect(app.builds == 2)
    }

    @Test func aMenuNotificationRebuildsAtOnce() {
        let app = App(), cache = app.cache()
        _ = cache.index(pid: 1, now: app.now)
        app.report(menuEvents: 1)
        app.pass(1)
        #expect(cache.index(pid: 1, now: app.now).commands.map(\.stale) == [false])
        #expect(app.builds == 2)
    }

    @Test func inputThatTheAppDoesNotReportStillCountsAsUse() {
        let app = App(), cache = app.cache()
        _ = cache.index(pid: 1, now: app.now)
        cache.noteUse(1)
        #expect(cache.index(pid: 1, now: app.now).commands.map(\.stale) == [true])
        #expect(cache.index(pid: 2, now: app.now).commands.map(\.stale) == [false], "another app's index is its own")
        app.pass(MenuCache.maxAge + 1)
        _ = cache.index(pid: 1, now: app.now)
        #expect(app.builds == 3)
    }

    @Test func anAppThatCannotBeWatchedIsRebuiltByAge() {
        let app = App(), cache = app.cache()
        app.unwatchable()
        _ = cache.index(pid: 1, now: app.now)
        app.pass(10)
        #expect(cache.index(pid: 1, now: app.now).commands.map(\.stale) == [true], "nothing tells whether it was used")
        app.pass(MenuCache.maxAge)
        #expect(cache.index(pid: 1, now: app.now).commands.map(\.stale) == [false])
        #expect(app.builds == 2)
    }

    @Test func notificationsAboutMenusAreCountedApartFromOtherUse() {
        // No process has this id, and nothing is asked of one: only the counting is exercised.
        let pid: pid_t = 2_000_000_001
        let center = AXEventCenter.shared
        let before = center.activity(pid: pid, watch: false)
        center.note(kAXValueChangedNotification, pid: pid)
        center.note(kAXMenuOpenedNotification, pid: pid)
        center.note(kAXMenuClosedNotification, pid: pid)
        center.note("AXAnnouncementRequested", pid: pid)
        let after = center.activity(pid: pid, watch: false)
        #expect(after.events == before.events + 3, "a notification that is not listened for counts for nothing")
        #expect(after.menuEvents == before.menuEvents + 1, "a menu that closes had its states worked out when it opened")
        #expect(!after.observed)
    }

    @Test func onlyAMenuOfTheMenuBarCountsAsOne() {
        // Nodes are names; each is read as its role and its parent.
        let tree: [String: (role: String, parent: String?)] = [
            "bar": ("AXMenuBar", "app"), "edit": ("AXMenuBarItem", "bar"), "edit menu": ("AXMenu", "edit"),
            "find": ("AXMenuItem", "edit menu"), "find menu": ("AXMenu", "find"),
            "zoom": ("AXPopUpButton", "window"), "zoom menu": ("AXMenu", "zoom"), "window": ("AXWindow", "app"),
            "context menu": ("AXMenu", "text"), "text": ("AXTextArea", "window"), "orphan menu": ("AXMenu", nil),
        ]
        var asked: [String] = []
        func leads(_ node: String) -> Bool? {
            asked = []
            return MenuIndexer.leadsToMenuBar(node) { n in
                asked.append(n)
                if n == "busy" { return .stalled }
                return tree[n].map { .element(role: $0.role, parent: $0.parent) } ?? .gone
            }
        }
        #expect(leads("edit menu") == true && asked == ["edit menu", "edit", "bar"])
        #expect(leads("find menu") == true, "a submenu of the menu bar")
        #expect(leads("zoom menu") == false && asked == ["zoom menu", "zoom"], "a pop-up button's menu: nothing above the button is asked")
        #expect(leads("context menu") == false && leads("orphan menu") == false)
        #expect(leads("closed pop-up menu") == false, "a menu that is gone again")
        #expect(leads("busy") == nil, "an app that does not answer tells nothing")
    }

    @Test func aRequestedRefreshAlwaysRebuilds() {
        let app = App(), cache = app.cache()
        _ = cache.index(pid: 1, now: app.now)
        _ = cache.index(pid: 1, refresh: true, now: app.now)
        #expect(app.builds == 2)
    }
}
