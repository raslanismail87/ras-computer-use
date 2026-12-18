import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import RCUCore
@testable import RCUMac

@Suite struct Wave1MacTests {
    // MARK: - Helpers

    private struct TabletEventRecord: Sendable {
        var type: CGEventType
        var location: ScreenPoint
        var deltaX: Int64
        var deltaY: Int64
        var subtype: Int64
        var buttons: Int64
        var pressure: Double
        var tiltX: Double
        var tiltY: Double
        var rotation: Double
        var tabletX: Int64
        var tabletY: Int64
        var entering: Bool
    }

    private final class TabletEventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [TabletEventRecord] = []

        func record(_ e: CGEvent, _ target: EventPoster.Target) {
            let rec = TabletEventRecord(
                type: e.type,
                location: ScreenPoint(x: e.location.x, y: e.location.y),
                deltaX: e.getIntegerValueField(.mouseEventDeltaX),
                deltaY: e.getIntegerValueField(.mouseEventDeltaY),
                subtype: e.getIntegerValueField(.mouseEventSubtype),
                buttons: e.getIntegerValueField(.tabletEventPointButtons),
                pressure: e.getDoubleValueField(.tabletEventPointPressure),
                tiltX: e.getDoubleValueField(.tabletEventTiltX),
                tiltY: e.getDoubleValueField(.tabletEventTiltY),
                rotation: e.getDoubleValueField(.tabletEventRotation),
                tabletX: e.getIntegerValueField(.tabletEventPointX),
                tabletY: e.getIntegerValueField(.tabletEventPointY),
                entering: e.getIntegerValueField(.tabletProximityEventEnterProximity) == 1
            )
            lock.withLock { items.append(rec) }
        }

        var all: [TabletEventRecord] { lock.withLock { items } }
    }

    private static func testPoster(_ log: TabletEventLog, label: String) -> EventPoster {
        let poster = EventPoster(sink: { log.record($0, $1) }, label: label)
        poster.strokeFloorMicros = 1_000
        poster.modifierHeldByPerson = { false }
        return poster
    }

    // MARK: - T1.1: DrawFeedback abort logic & CGEvent tablet fields

    @Test func drawFeedbackAbortsRemainingStrokesAndWithdrawsPenWhenZeroPixelAndZeroAXDelta() async {
        let log = TabletEventLog()
        let poster = Self.testPoster(log, label: "test.wave1.draw.abort")
        let flat = [Float](repeating: 200.0, count: 256)
        let fb = EventPoster.DrawFeedback(
            samplePixels: { flat },
            uiEventCount: { 10 },
            windowTitle: { "Untitled" },
            postStrokeSettleMs: 25,
            midStrokeCheckMs: 500
        )
        let s1 = Stroke(points: [ScreenPoint(x: 100, y: 100), ScreenPoint(x: 140, y: 100)], pressures: [0.5, 0.7])
        let s2 = Stroke(points: [ScreenPoint(x: 200, y: 200), ScreenPoint(x: 260, y: 200)], pressures: [0.5, 0.7])

        do {
            try await poster.run(signal: OperationSignal()) {
                try $0.draw([s1, s2], pacingMicros: 1_000, modifiers: [], target: .process(0), feedback: fb)
            }
            Issue.record("expected DrawFeedback to fail fast when both pixel and AX deltas are 0")
        } catch DesktopError.failed(let message) {
            #expect(message.contains("foreground: true"), "got: \(message)")
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        let events = log.all
        // Stroke 1 completed with leftMouseUp, pen proximity was withdrawn, and Stroke 2 never started.
        let downs = events.filter { $0.type == .leftMouseDown }
        let ups = events.filter { $0.type == .leftMouseUp }
        #expect(downs.count == 1, "Stroke 2 must not start after Stroke 1 failed canary")
        #expect(ups.count == 1, "Stroke 1 must leave button cleanly released")
        #expect(events.first?.type == .tabletProximity && events.first?.entering == true)
        #expect(events.last?.type == .tabletProximity && events.last?.entering == false)
    }

    @Test func drawFeedbackMidStrokeCanaryAbortsLongSingleStrokeAndReleasesButton() async {
        let log = TabletEventLog()
        let poster = Self.testPoster(log, label: "test.wave1.draw.midstroke")
        poster.strokeFloorMicros = 5_000
        let flat = [Float](repeating: 128.0, count: 256)
        let fb = EventPoster.DrawFeedback(
            samplePixels: { flat },
            uiEventCount: { 0 },
            windowTitle: { "Doc" },
            postStrokeSettleMs: 20,
            midStrokeCheckMs: 20
        )
        let longPoints = (0..<40).map { ScreenPoint(x: 10 + Double($0) * 5, y: 50) }
        let stroke = Stroke(points: longPoints, pressures: Array(repeating: 0.6, count: longPoints.count))

        await #expect(throws: DesktopError.self) {
            try await poster.run(signal: OperationSignal()) {
                try $0.draw([stroke], pacingMicros: 5_000, modifiers: [], target: .process(0), feedback: fb)
            }
        }

        let drags = log.all.filter { $0.type == .leftMouseDragged }
        #expect(drags.count < longPoints.count - 5, "mid-stroke canary should abort well before all points stream (got \(drags.count))")
        #expect(log.all.contains { $0.type == .leftMouseUp })
        #expect(log.all.last?.type == .tabletProximity && log.all.last?.entering == false)
    }

    @Test func drawFeedbackProceedsWhenAXOrTitleChangesEvenWithZeroPixelDelta() async throws {
        let log = TabletEventLog()
        let poster = Self.testPoster(log, label: "test.wave1.draw.whiteonwhite")
        let flat = [Float](repeating: 255.0, count: 256)
        let axEvents = LockedInt(5)
        let fb = EventPoster.DrawFeedback(
            samplePixels: { flat },
            uiEventCount: {
                // Simulate document dirty/undo AX notification firing once Stroke 1 has started.
                if log.all.contains(where: { $0.type == .leftMouseDown }) { return axEvents.value + 1 }
                return axEvents.value
            },
            windowTitle: { "Untitled" },
            postStrokeSettleMs: 30,
            midStrokeCheckMs: 500
        )
        let s1 = Stroke(points: [ScreenPoint(x: 10, y: 10), ScreenPoint(x: 20, y: 10)])
        let s2 = Stroke(points: [ScreenPoint(x: 30, y: 30), ScreenPoint(x: 40, y: 30)])

        try await poster.run(signal: OperationSignal()) {
            try $0.draw([s1, s2], pacingMicros: 1_000, modifiers: [], target: .process(0), feedback: fb)
        }
        #expect(log.all.filter { $0.type == .leftMouseDown }.count == 2)
    }

    @Test func drawFeedbackProceedsWhenFinePixelsDiffer() async throws {
        let log = TabletEventLog()
        let poster = Self.testPoster(log, label: "test.wave1.draw.pixelpass")
        let before = [Float](repeating: 250.0, count: 256)
        var mutableAfter = before
        mutableAfter[42] = 240.0 // Thin stroke shifts one 16×16 tile mean.
        let after = mutableAfter
        let fb = EventPoster.DrawFeedback(
            samplePixels: {
                log.all.contains(where: { $0.type == .leftMouseDragged }) ? after : before
            },
            uiEventCount: { 0 },
            windowTitle: { "Canvas" },
            postStrokeSettleMs: 30,
            midStrokeCheckMs: 500
        )
        let s1 = Stroke(points: [ScreenPoint(x: 10, y: 10), ScreenPoint(x: 25, y: 10)])
        let s2 = Stroke(points: [ScreenPoint(x: 40, y: 40), ScreenPoint(x: 55, y: 40)])

        try await poster.run(signal: OperationSignal()) {
            try $0.draw([s1, s2], pacingMicros: 1_000, modifiers: [], target: .process(0), feedback: fb)
        }
        #expect(log.all.filter { $0.type == .leftMouseDown }.count == 2)
    }

    @Test func cgEventTabletFieldsPopulateButtonsTiltRotationAndMouseDeltasWithoutIntegerCoordOverwrite() async throws {
        let log = TabletEventLog()
        let poster = Self.testPoster(log, label: "test.wave1.tablet.fields")
        let pts = [
            ScreenPoint(x: 100.25, y: 200.75),
            ScreenPoint(x: 112.5, y: 206.75),
            ScreenPoint(x: 120.5, y: 216.75),
        ]
        try await poster.run(signal: OperationSignal()) {
            try $0.draw([Stroke(points: pts, pressures: [0.3, 0.8, 0.6])], pacingMicros: 1_000, modifiers: [], target: .process(0))
        }

        let down = try #require(log.all.first { $0.type == .leftMouseDown })
        let drags = log.all.filter { $0.type == .leftMouseDragged }
        let up = try #require(log.all.first { $0.type == .leftMouseUp })

        #expect(drags.count == 2)
        // Tip-down bit 1 set on down and drags (required by Qt), cleared on up.
        #expect(down.subtype == 1 && down.buttons == 1)
        #expect(drags.allSatisfy { $0.subtype == 1 && $0.buttons == 1 })
        #expect(up.subtype == 1 && up.buttons == 0)
        // Tilt & rotation fields explicitly populated.
        #expect(down.tiltX == 0.0 && down.tiltY == 0.0 && down.rotation == 0.0)
        #expect(drags.allSatisfy { $0.tiltX == 0.0 && $0.tiltY == 0.0 && $0.rotation == 0.0 })
        // Subpixel coordinates preserved on CGEvent.location; raw integer tabletEventPointX/Y not overwritten with screen coords.
        #expect(abs(down.location.x - 100.25) < 0.01 && abs(down.location.y - 200.75) < 0.01)
        #expect(down.tabletX == 0 && down.tabletY == 0)
        // Mouse deltas populated for OpenGL/Blender drag consumers.
        #expect(drags[0].deltaX == 12 && drags[0].deltaY == 6)
        #expect(drags[1].deltaX == 8 && drags[1].deltaY == 10)
    }

    @Test func fineTilesDifferDetectsSubtleStrokeDelta() {
        let base = [Float](repeating: 240.0, count: 256)
        var changed = base
        changed[100] = 238.5
        #expect(!WindowPulse.fineTilesDiffer(base, base))
        #expect(WindowPulse.fineTilesDiffer(base, changed, threshold: 0.8))
        #expect(!WindowPulse.fineTilesDiffer(base, changed, threshold: 2.0))
    }

    // MARK: - T1.2: Narrow auto-paste predicate, PasteFocus value readback & CFNumber write

    @Test func narrowAutoPastePredicateHonorsThresholdsNonASCIIAndKillSwitch() {
        let cleanEnv: [String: String] = [:]
        // Short ASCII strings (< 120 chars, including 32-char payloads) stay on CGEvent typing.
        #expect(!Pasteboard.shouldAutoPaste("", environment: cleanEnv))
        #expect(!Pasteboard.shouldAutoPaste("hello world", environment: cleanEnv))
        #expect(!Pasteboard.shouldAutoPaste(String(repeating: "a", count: 32), environment: cleanEnv))
        #expect(!Pasteboard.shouldAutoPaste(String(repeating: "a", count: 119), environment: cleanEnv))

        // Long ASCII payloads (>= 120 chars) trigger atomic PasteLoan paste.
        #expect(Pasteboard.shouldAutoPaste(String(repeating: "a", count: 120), environment: cleanEnv))
        #expect(Pasteboard.shouldAutoPaste(String(repeating: "b", count: 250), environment: cleanEnv))

        // Non-ASCII and emoji payloads trigger atomic PasteLoan paste regardless of length.
        #expect(Pasteboard.shouldAutoPaste("Größe", environment: cleanEnv))
        #expect(Pasteboard.shouldAutoPaste("café", environment: cleanEnv))
        #expect(Pasteboard.shouldAutoPaste("🎨", environment: cleanEnv))
        #expect(Pasteboard.shouldAutoPaste("日本語", environment: cleanEnv))

        // Navigation payloads (tab or single-line newline) stay on key events.
        #expect(!Pasteboard.shouldAutoPaste("Größe\tNext", environment: cleanEnv))
        #expect(!Pasteboard.shouldAutoPaste("Größe\n", navigates: true, environment: cleanEnv))

        // Kill switch `RCU_NO_AUTO_PASTE=1` disables auto-paste completely.
        let disabledEnv = ["RCU_NO_AUTO_PASTE": "1"]
        #expect(!Pasteboard.shouldAutoPaste("🎨", environment: disabledEnv))
        #expect(!Pasteboard.shouldAutoPaste("Größe", environment: disabledEnv))
        #expect(!Pasteboard.shouldAutoPaste(String(repeating: "z", count: 200), environment: disabledEnv))
    }

    @Test func pasteFocusDetectsSameLengthAXValueChangeWithoutSelectedTextRange() {
        let el = AXUIElementCreateApplication(991_201)
        let other = AXUIElementCreateApplication(991_202)
        // Qt spinbox replacing "1" with "2" without reporting AXSelectedTextRange or character length delta.
        let before = PasteFocus(location: nil, length: nil, characters: 1, value: "1", element: el)
        let afterChanged = PasteFocus(location: nil, length: nil, characters: 1, value: "2", element: el)
        let afterSame = PasteFocus(location: nil, length: nil, characters: 1, value: "1", element: el)
        let otherElement = PasteFocus(location: nil, length: nil, characters: 1, value: "2", element: other)

        #expect(afterChanged.showsPaste(after: before, inserted: 1))
        #expect(!afterSame.showsPaste(after: before, inserted: 1))
        #expect(!otherElement.showsPaste(after: before, inserted: 1))
    }

    @Test func writeValueFallsBackToCFNumberForNumericIncrementors() async throws {
        let spinbox = AXUIElementCreateApplication(991_210)
        final class NumericField: @unchecked Sendable {
            private let lock = NSLock()
            private var currentValue: String = "4,00 px"
            private var typesWritten: [String] = []

            var writtenTypes: [String] { lock.withLock { typesWritten } }

            var access: MacDesktop.ElementAccess {
                MacDesktop.ElementAccess(
                    isSecure: { _ in false },
                    role: { _ in "AXIncrementor" },
                    isSettable: { _, _ in true },
                    string: { _, _ in self.lock.withLock { self.currentValue } },
                    selection: { _ in nil },
                    set: { _, _, val in
                        self.lock.withLock {
                            if CFGetTypeID(val) == CFNumberGetTypeID() {
                                self.typesWritten.append("CFNumber")
                                let d = (val as! NSNumber).doubleValue
                                self.currentValue = String(format: "%.2f px", d).replacingOccurrences(of: ".", with: ",")
                            } else {
                                self.typesWritten.append("CFString")
                                // Simulate Qt QDoubleSpinBox ignoring string AXValue writes.
                            }
                        }
                        return .success
                    }
                )
            }
        }

        let field = NumericField()
        let honored = try await MacDesktop.writeValue("3,5", into: spinbox, access: field.access) {}
        #expect(honored == true)
        #expect(field.writtenTypes == ["CFString", "CFNumber"])
    }

    @Test func writeValueStopsAfterSingleQuantizedSliderWrite() async throws {
        let slider = AXUIElementCreateApplication(991_211)
        final class QuantizedSlider: @unchecked Sendable {
            private let lock = NSLock()
            private var currentValue: String = "0"
            private var writes = 0

            var writeCount: Int { lock.withLock { writes } }

            var access: MacDesktop.ElementAccess {
                MacDesktop.ElementAccess(
                    isSecure: { _ in false },
                    role: { _ in "AXSlider" },
                    isSettable: { _, _ in true },
                    string: { _, _ in self.lock.withLock { self.currentValue } },
                    selection: { _ in nil },
                    set: { _, _, _ in
                        self.lock.withLock {
                            self.writes += 1
                            self.currentValue = "5" // quantized from "5.3"
                        }
                        return .success
                    }
                )
            }
        }
        let s = QuantizedSlider()
        let honored = try await MacDesktop.writeValue("5.3", into: slider, access: s.access) {}
        #expect(honored == false)
        #expect(s.writeCount == 1)
    }

    @Test func writeValueDetailedDoesNotDoubleWriteDelayedSlider() async throws {
        let slider = AXUIElementCreateApplication(991_212)
        final class DelayedSlider: @unchecked Sendable {
            private let lock = NSLock()
            private var writes = 0
            var writeCount: Int { lock.withLock { writes } }
            var access: MacDesktop.ElementAccess {
                MacDesktop.ElementAccess(
                    isSecure: { _ in false },
                    role: { _ in "AXSlider" },
                    isSettable: { _, _ in true },
                    string: { _, _ in "0" }, // unchanged immediate readback (async update)
                    selection: { _ in nil },
                    set: { _, _, _ in
                        self.lock.withLock { self.writes += 1 }
                        return .success
                    }
                )
            }
        }
        let s = DelayedSlider()
        let result = try await MacDesktop.writeValueDetailed("50", into: slider, access: s.access) {}
        #expect(result == .acceptedUnconfirmed)
        #expect(s.writeCount == 1)
    }

    // MARK: - T1.3: WindowServer.windowExists, dead-window BackgroundFocus.settle & MenuIndexer.resolveFirst

    @Test func windowServerWindowExistsReturnsFalseForInvalidIDs() {
        #expect(!WindowServer.windowExists(id: 0))
        #expect(!WindowServer.windowExists(id: CGWindowID.max))
    }

    @Test func backgroundFocusSettleFallsBackToLiveWindowWhenModalClosed() async {
        final class ModalApp: @unchecked Sendable {
            private let lock = NSLock()
            private var _active = false
            private var _deactivatedWith: [CGWindowID] = []
            var deactivatedWith: [CGWindowID] { lock.withLock { _deactivatedWith } }

            var wiring: BackgroundFocus.Wiring {
                BackgroundFocus.Wiring(
                    available: { true },
                    isFrontmost: { _ in false },
                    reportsActive: { _ in self.lock.withLock { self._active } },
                    focusedWindow: { _ in 999 },
                    unlistedWindows: { _ in [] },
                    activate: { _, _ in self.lock.withLock { self._active = true } },
                    makeKey: { _, _ in },
                    deactivate: { _, w in self.lock.withLock { self._deactivatedWith.append(w); self._active = false } },
                    restateModifiers: { _ in },
                    events: { _ in nil },
                    liveWindow: { _, window in
                        // Simulate modal window 500 already closed; main window 100 is alive.
                        window == 500 ? 100 : window
                    }
                )
            }
        }

        let app = ModalApp()
        let focus = BackgroundFocus(wiring: app.wiring)
        await focus.engage(pid: 1, window: 500)
        await focus.settledAll()
        #expect(app.deactivatedWith == [100], "settle must redirect deactivate from closed modal 500 to alive window 100")
        #expect(focus.holds.isEmpty)
    }

    @Test func menuIndexerResolveFirstPicksFirstMatchingFallbackPath() {
        let el1 = AXUIElementCreateApplication(991_301)
        let el2 = AXUIElementCreateApplication(991_302)
        let cmd1 = MenuCommand(path: ["Darstellung", "Tausendertrennzeichen ausblenden"], enabled: true, shortcut: nil, checked: false)
        let cmd2 = MenuCommand(path: ["Darstellung", "Basis"], enabled: true, shortcut: nil, checked: false)
        let index = MenuIndexer.Index(
            commands: [cmd1, cmd2],
            items: [MenuIndexer.key(cmd1.path): el1, MenuIndexer.key(cmd2.path): el2],
            builtAt: Date(),
            complete: true
        )
        let hit = MenuIndexer.resolveFirst(
            paths: [
                ["Darstellung", "Tausendertrennzeichen einblenden"],
                ["Darstellung", "Tausendertrennzeichen ausblenden"],
            ],
            in: index
        )
        #expect(hit?.0.path == cmd1.path)
    }

    // MARK: - T1.4: AXEventCenter transient PID observation

    @Test func axEventCenterTransientPIDForwardsEventsToHostSubscriberAndCleansUp() async {
        let center = AXEventCenter.shared
        let hostPid: pid_t = 999_801
        let xpcPid: pid_t = 999_802
        let stream = center.stream(pid: hostPid)

        center.observeTransient(pid: xpcPid)
        #expect(center.isTransientObserved(pid: xpcPid))

        let received = LockedFlag(false)
        let reader = Task {
            for await event in stream {
                if event.kind == .elementDestroyed {
                    received.value = true
                    return
                }
            }
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
        center.note(kAXUIElementDestroyedNotification, pid: xpcPid, element: nil)
        for _ in 0..<20 where !received.value {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        reader.cancel()
        #expect(received.value, "transient XPC PID notification must wake host app stream")

        center.unobserveTransient(pid: xpcPid)
        #expect(!center.isTransientObserved(pid: xpcPid))
    }

    // MARK: - T1.6: Electron AXManualAccessibility-only, externallyOwned tracking & VoiceOver-safe cleanup

    @Test func electronAnnounceSetsManualAccessibilityOnlyAndRespectsExternallyOwnedAndVoiceOver() {
        final class FakeAXStore: @unchecked Sendable {
            private let lock = NSLock()
            var attrs: [pid_t: [String: Bool]] = [:]
            var writes: [(pid: pid_t, attr: String, value: Bool)] = []
            var voiceOverEnabled = false
            var nowNs: UInt64 = 1_000_000_000

            func wiring() -> AssistiveClientTracker.Wiring {
                AssistiveClientTracker.Wiring(
                    readBool: { pid, attr in self.lock.withLock { self.attrs[pid]?[attr] } },
                    writeBool: { pid, attr, val in
                        self.lock.withLock {
                            self.attrs[pid, default: [:]][attr] = val
                            self.writes.append((pid, attr, val))
                        }
                    },
                    isVoiceOverEnabled: { self.lock.withLock { self.voiceOverEnabled } },
                    nowNs: { self.lock.withLock { self.nowNs } },
                    isProcessAlive: { _ in true }
                )
            }
        }

        let store = FakeAXStore()
        // PID 1001: fresh Electron app (neither attribute set).
        // PID 1002: Electron app where AXManualAccessibility was ALREADY enabled externally.
        store.attrs[1002] = ["AXManualAccessibility": true]
        let tracker = AssistiveClientTracker(wiring: store.wiring())

        // 1. Fresh Electron app: sets ONLY AXManualAccessibility = true (NOT AXEnhancedUserInterface!).
        let announced1 = tracker.announce(pid: 1001, toolkit: "electron")
        #expect(announced1)
        #expect(store.attrs[1001]?["AXManualAccessibility"] == true)
        #expect(store.attrs[1001]?["AXEnhancedUserInterface"] == nil)
        #expect(tracker.record(for: 1001)?.rcuOwned == [.manualAccessibility])
        #expect(tracker.record(for: 1001)?.externallyOwned.isEmpty == true)

        // 2. Externally owned Electron app: records externallyOwned and performs ZERO writes.
        let announced2 = tracker.announce(pid: 1002, toolkit: "electron")
        #expect(!announced2)
        #expect(tracker.record(for: 1002)?.externallyOwned == [.manualAccessibility])
        #expect(tracker.record(for: 1002)?.rcuOwned.isEmpty == true)
        #expect(store.writes.filter { $0.pid == 1002 }.isEmpty)

        // 3. Persistent hollowContent escalation on PID 1001 sets AXEnhancedUserInterface = true.
        let escalated = tracker.escalateIfHollow(pid: 1001, toolkit: "electron")
        #expect(escalated)
        #expect(store.attrs[1001]?["AXEnhancedUserInterface"] == true)
        #expect(tracker.record(for: 1001)?.rcuOwned == [.manualAccessibility, .enhancedUserInterface])

        // 4. Cleanup while VoiceOver is enabled must NOT unset anything!
        store.voiceOverEnabled = true
        tracker.cleanup(idleOnly: false)
        #expect(store.attrs[1001]?["AXManualAccessibility"] == true)
        #expect(store.attrs[1001]?["AXEnhancedUserInterface"] == true)
        #expect(store.attrs[1002]?["AXManualAccessibility"] == true)

        // 5. Idle TTL cleanup skips recently active PIDs, then cleans once TTL expires (never unsetting externallyOwned!).
        store.voiceOverEnabled = false
        store.nowNs = 30_000_000_000 // 29 s elapsed (< 60 s TTL)
        tracker.cleanup(idleOnly: true, idleTTLSeconds: 60)
        #expect(store.attrs[1001]?["AXManualAccessibility"] == true)

        store.nowNs = 70_000_000_000 // 69 s elapsed (>= 60 s TTL)
        tracker.cleanup(idleOnly: true, idleTTLSeconds: 60)
        #expect(store.attrs[1001]?["AXManualAccessibility"] == false)
        #expect(store.attrs[1001]?["AXEnhancedUserInterface"] == false)
        // Externally owned PID 1002 must NEVER be unset!
        #expect(store.attrs[1002]?["AXManualAccessibility"] == true)
        #expect(store.writes.filter { $0.pid == 1002 }.isEmpty)
    }
}
