import ArgumentParser
import CoreGraphics
import Foundation
import RCUCore
import RCUMac

struct Dev: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Developer verification tools.", subcommands: [InputTest.self, DragTest.self, KeyCmd.self, TypeCmd.self, PressCmd.self, SetValueCmd.self, DragCmd.self, DevPlan.self, DevModels.self, DevGround.self, MenuExperiment.self])
}

/// Launches the harness window and verifies mouse, keyboard, accessibility and frame-watch behaviour end to end.
struct InputTest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "input-test", abstract: "Verify input fidelity against the harness window.")
    @Option var log = "bench/tmp/harness.jsonl"
    @Option var trials = 20

    struct Failure: Error, CustomStringConvertible { let description: String }

    func run() async throws {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        try? FileManager.default.removeItem(atPath: log)
        let process = Process()
        process.executableURL = exe
        process.arguments = ["harness", "--log", log]
        try process.run()
        defer { process.terminate() }
        let reader = LogReader(path: log)
        guard try await reader.waitFor({ $0["type"] as? String == "ready" }, timeoutMs: 8000) != nil else { throw Failure(description: "harness did not start") }
        let app = AppRef(name: "rcu", bundleId: nil, pid: process.processIdentifier)
        try await Task.sleep(nanoseconds: 300_000_000)
        let snap = try await desktop.snapshot(app, options: SnapshotOptions())
        func find(_ label: String, role: String? = nil) throws -> UIElement {
            guard let el = snap.elements.first(where: { $0.label == label && (role == nil || $0.role == role) }) else {
                print(ObservationRenderer().render(snap))
                throw Failure(description: "harness element '\(label)' not found")
            }
            return el
        }
        let canvas = try find("Canvas"), name = try find("Name", role: "AXTextField"), password = try find("Password")
        guard let cf = canvas.frame else { throw Failure(description: "canvas has no frame") }
        var results: [(String, Bool, String)] = []

        // 1. Long drag fidelity.
        reader.mark()
        var path: [ScreenPoint] = []
        for i in 0..<2000 {
            let t = Double(i) / 1999
            path.append(ScreenPoint(x: cf.minX + 20 + t * (cf.width - 40), y: cf.minY + 40 + 0.5 * (cf.height - 80) * (1 + sin(t * 12))))
        }
        try await desktop.activate(app)
        _ = try await desktop.perform(.hover(path[0], dwellMs: 150), on: app, preference: .foreground)
        let dragStart = DispatchTime.now()
        _ = try await desktop.perform(.drag(path), on: app, preference: .foreground)
        let dragMs = ms(since: dragStart)
        _ = try await reader.waitFor({ $0["type"] as? String == "up" }, timeoutMs: 3000)
        let events = reader.sinceMark()
        let drags = events.filter { $0["type"] as? String == "drag" }
        let ordered = zip(drags, drags.dropFirst()).allSatisfy { a, b in
            guard let ax = a["x"] as? Double, let bx = b["x"] as? Double else { return false }
            return bx >= ax - 0.01
        }
        let downs = events.filter { $0["type"] as? String == "down" }.count, ups = events.filter { $0["type"] as? String == "up" }.count
        results.append(("2000-point drag", drags.count >= 1990 && ordered && downs == 1 && ups == 1,
                        "\(drags.count) drag events, ordered \(ordered), down \(downs), up \(ups), \(Int(dragMs)) ms"))

        // 2. Consecutive single clicks stay single.
        reader.mark()
        let p1 = ScreenPoint(x: cf.minX + 60, y: cf.minY + 60), p2 = ScreenPoint(x: cf.minX + 64, y: cf.minY + 62)
        _ = try await desktop.perform(.click(p1), on: app, preference: .foreground)
        _ = try await desktop.perform(.click(p2), on: app, preference: .foreground)
        try await Task.sleep(nanoseconds: 200_000_000)
        let clickCounts = reader.sinceMark().filter { $0["type"] as? String == "down" }.compactMap { $0["clicks"] as? Int }
        results.append(("consecutive count-1 clicks", clickCounts == [1, 1], "clickCounts \(clickCounts)"))
        reader.mark()
        _ = try await desktop.perform(.click(p1, count: 2), on: app, preference: .foreground)
        try await Task.sleep(nanoseconds: 200_000_000)
        let dbl = reader.sinceMark().filter { $0["type"] as? String == "down" }.compactMap { $0["clicks"] as? Int }
        results.append(("explicit double-click", dbl == [1, 2], "clickCounts \(dbl)"))

        // 3. Layout-aware key combos on the canvas (first responder).
        _ = try await desktop.perform(.click(ScreenPoint(x: cf.minX + 200, y: cf.minY + 300)), on: app, preference: .foreground)
        for (combo, expect) in [("cmd+shift+a", "a"), ("cmd+z", "z"), ("[", "["), ("cmd+ä", "ä")] {
            reader.mark()
            _ = try await desktop.perform(.key(KeyCombo(parsing: combo)!), on: app, preference: .foreground)
            try await Task.sleep(nanoseconds: 150_000_000)
            let got = reader.sinceMark().filter { ["keydown", "keyequiv"].contains($0["type"] as? String ?? "") }
                .compactMap { ($0["chars"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? ($0["base"] as? String) }
            let ok = got.contains { $0.lowercased() == expect }
            results.append(("key \(combo)", ok, "received \(got)"))
        }

        // 4. Unicode typing into the Name field (focused through accessibility).
        _ = try await desktop.perform(.focus(ElementHandle(snapshotId: snap.id, ref: name.ref)), on: app, preference: .foreground)
        let text = "Grüße ÄÖÜ ß — 東京 🙂 rcu"
        _ = try await desktop.perform(.type(text), on: app, preference: .foreground)
        try await Task.sleep(nanoseconds: 300_000_000)
        let typed = try await desktop.snapshot(app, options: SnapshotOptions()).elements.first { $0.label == "Name" && $0.role == "AXTextField" }?.value
        results.append(("unicode typing", typed == text, "field value \"\(typed ?? "nil")\""))

        // 5. Accessibility value write with read-back, and press.
        let snap2 = try await desktop.snapshot(app, options: SnapshotOptions())
        let name2 = snap2.elements.first { $0.label == "Name" && $0.role == "AXTextField" }!
        let write = try await desktop.perform(.setValue(ElementHandle(snapshotId: snap2.id, ref: name2.ref), "written by AX"), on: app, preference: .backgroundFirst)
        results.append(("AX value write read-back", write.honored == true, "honored \(write.honored.map(String.init) ?? "nil")"))
        reader.mark()
        let go = snap2.elements.first { $0.label == "Go" }!
        let press = try await desktop.perform(.press(ElementHandle(snapshotId: snap2.id, ref: go.ref)), on: app, preference: .backgroundFirst)
        try await Task.sleep(nanoseconds: 150_000_000)
        let pressed = reader.sinceMark().contains { $0["type"] as? String == "button" }
        results.append(("AX press", pressed && press.mode == .accessibility, "mode \(press.mode.rawValue), logged \(pressed)"))

        // 6. Typing into a secure field is refused.
        _ = try await desktop.perform(.focus(ElementHandle(snapshotId: snap.id, ref: password.ref)), on: app, preference: .foreground)
        var refused = false
        do { _ = try await desktop.perform(.type("secret"), on: app, preference: .foreground) } catch DesktopError.refused { refused = true }
        results.append(("secure field refusal", refused, refused ? "refused" : "typed!"))

        // 7. Frame-watch change detection latency.
        var latencies: [Double] = []
        let region = ScreenRect(x: cf.minX, y: cf.minY, width: cf.width, height: cf.height)
        for i in 0..<trials {
            let watch = try await desktop.watchRegion(region)
            let p = ScreenPoint(x: cf.minX + 30 + Double(i % 10) * 34, y: cf.minY + 120 + Double(i / 10) * 40)
            reader.mark()
            _ = try await desktop.perform(.click(p), on: app, preference: .foreground)
            let seen = await watch.wait(for: .changed, quietMs: 0, timeoutMs: 1000)
            let seenAt = Double(DispatchTime.now().uptimeNanoseconds) / 1e6
            await watch.stop()
            if seen, let drawn = try await reader.waitFor({ $0["type"] as? String == "drawn" }, timeoutMs: 500, sinceMark: true),
               let t = drawn["t"] as? Double {
                latencies.append(seenAt - t)
            }
        }
        let p95 = percentile(latencies, 0.95)
        results.append(("frame-watch latency", latencies.count == trials && p95 <= 8.3 + 20,
                        String(format: "%d/%d detected, p50 %.1f ms, p95 %.1f ms after the app drew", latencies.count, trials, percentile(latencies, 0.5), p95)))

        // 8. Cancelling an operation mid-drag stops it within one event and releases the button.
        reader.mark()
        let long = (0..<1500).map { i -> ScreenPoint in
            let t = Double(i) / 1499
            return ScreenPoint(x: cf.minX + 20 + t * (cf.width - 40), y: cf.minY + 60 + t * (cf.height - 120))
        }
        let cancelled = OperationContext()
        let canceller = Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            cancelled.signal.revoke("cancelled by the test")
        }
        var stopped = false
        do {
            try await OperationContext.$current.withValue(cancelled) {
                _ = try await desktop.perform(.drag(long), on: app, preference: .foreground)
            }
        } catch DesktopError.cancelled { stopped = true }
        _ = await canceller.value
        try await Task.sleep(nanoseconds: 300_000_000)
        let afterCancel = reader.sinceMark()
        let lastUp = afterCancel.lastIndex { $0["type"] as? String == "up" }
        let dragsAfterUp = lastUp.map { i in afterCancel[(i + 1)...].filter { $0["type"] as? String == "drag" }.count } ?? -1
        let partialDrags = afterCancel.filter { $0["type"] as? String == "drag" }.count
        results.append(("cancel mid-drag", stopped && afterCancel.filter { $0["type"] as? String == "up" }.count == 1 && dragsAfterUp == 0 && partialDrags < 1400,
                        "cancelled \(stopped), \(partialDrags) of 1500 drag events, ups \(afterCancel.filter { $0["type"] as? String == "up" }.count), drags after the release \(dragsAfterUp)"))

        // 9. A request whose operation was cancelled before it ran sends nothing.
        reader.mark()
        let queued = OperationContext()
        queued.signal.revoke("cancelled before it started")
        var refusedQueued = false
        do {
            try await OperationContext.$current.withValue(queued) {
                _ = try await desktop.perform(.click(p1), on: app, preference: .foreground)
            }
        } catch DesktopError.cancelled { refusedQueued = true }
        try await Task.sleep(nanoseconds: 200_000_000)
        let queuedEvents = reader.sinceMark().filter { ["down", "up", "keydown"].contains($0["type"] as? String ?? "") }.count
        results.append(("queued cancellation", refusedQueued && queuedEvents == 0, "refused \(refusedQueued), events \(queuedEvents)"))

        // 10. A modifier held when the operation is cancelled is released (no stuck Command key afterwards).
        let held = OperationContext()
        try await OperationContext.$current.withValue(held) {
            _ = try await desktop.perform(.keyDown(KeyCombo(key: "space", modifiers: [.command])), on: app, preference: .foreground)
        }
        held.signal.revoke("cancelled while holding keys")
        _ = try await desktop.perform(.keyUp(KeyCombo(key: "space", modifiers: [.command])), on: app, preference: .foreground)
        try await Task.sleep(nanoseconds: 100_000_000)
        let flags = CGEventSource.flagsState(.combinedSessionState)
        results.append(("release after cancellation", !flags.contains(.maskCommand), "command still down: \(flags.contains(.maskCommand))"))

        // 11. Two windows of one app: keys reach only the observed window; a changed focus withholds them.
        let windows = try await desktop.snapshot(app, options: SnapshotOptions(allWindows: true))
        if let w1 = windows.windows.first(where: { $0.title == "RCU Harness" })?.windowId,
           let w2 = windows.windows.first(where: { $0.title == "RCU Harness 2" })?.windowId,
           let second = windows.elements.first(where: { $0.label == "Second" }) {
            _ = try await desktop.perform(.focus(ElementHandle(snapshotId: windows.id, ref: second.ref)), on: app, preference: .foreground)
            reader.mark()
            var withheld = false
            do { _ = try await desktop.perform(.type("wrong"), on: app, preference: .foreground, window: w1) } catch DesktopError.destinationChanged { withheld = true }
            _ = try await desktop.perform(.type("right"), on: app, preference: .foreground, window: w2)
            try await Task.sleep(nanoseconds: 300_000_000)
            let texts = reader.sinceMark().filter { $0["type"] as? String == "text" }.compactMap { $0["value"] as? String }
            results.append(("two-window routing", withheld && texts.last == "right" && !texts.contains { $0.contains("wrong") },
                            "withheld \(withheld), second field saw \(texts)"))
        } else {
            results.append(("two-window routing", false, "the second harness window was not found"))
        }

        // 12. An effect that shows only after the expectation's timeout is not repeated.
        reader.mark()
        let engine = TaskEngine(desktop: desktop, planner: nil)
        let delayed = Program(steps: [Step(id: 1, action: .press, target: Target(role: "AXButton", label: "Later"),
                                           expect: .valueEquals(Target(label: "Later count"), "Later: 1"), timeoutMs: 300)])
        let delayedResult = await engine.run(program: delayed, request: GoalRequest(app: "\(process.processIdentifier)", goal: "press later"))
        try await Task.sleep(nanoseconds: 1_200_000_000)
        let presses = reader.sinceMark().filter { $0["type"] as? String == "button" && $0["title"] as? String == "Later" }.count
        results.append(("delayed effect not repeated", presses == 1,
                        "Later pressed \(presses) time(s): " + delayedResult.steps.map { "\($0.description) → \($0.outcome) [\($0.mode?.rawValue ?? "-")]" }.joined(separator: "; ")))

        for (name, ok, detail) in results { print("\(ok ? "PASS" : "FAIL")  \(name): \(detail)") }
        if results.contains(where: { !$0.1 }) { throw ExitCode(1) }
    }
}

/// Tails a JSON-lines log written by the harness.
final class LogReader: @unchecked Sendable {
    let path: String
    private var markIndex = 0

    init(path: String) { self.path = path }

    func all() -> [[String: Any]] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }

    func mark() { markIndex = all().count }
    func sinceMark() -> [[String: Any]] { Array(all().dropFirst(markIndex)) }

    func waitFor(_ pred: ([String: Any]) -> Bool, timeoutMs: Int, sinceMark: Bool = false) async throws -> [String: Any]? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            let lines = sinceMark ? self.sinceMark() : all()
            if let hit = lines.first(where: pred) { return hit }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        return nil
    }
}

struct DragTest: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "drag-test", abstract: "Count delivered drag events per delivery path and pacing.")
    @Option var log = "bench/tmp/harness-drag.jsonl"
    @Option var points = 400

    func run() async throws {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        try? FileManager.default.removeItem(atPath: log)
        let process = Process()
        process.executableURL = exe
        process.arguments = ["harness", "--log", log]
        try process.run()
        defer { process.terminate() }
        let reader = LogReader(path: log)
        _ = try await reader.waitFor({ $0["type"] as? String == "ready" }, timeoutMs: 8000)
        let app = AppRef(name: "rcu", bundleId: nil, pid: process.processIdentifier)
        try await Task.sleep(nanoseconds: 300_000_000)
        let snap = try await desktop.snapshot(app, options: SnapshotOptions())
        guard let cf = snap.elements.first(where: { $0.label == "Canvas" })?.frame else { throw ExitCode(1) }
        for path in ["hid", "session", "pid"] {
            for pacing in [1000, 4000, MacDesktop.refreshPacingMicros] {
                var pts: [ScreenPoint] = []
                for i in 0..<points {
                    let t = Double(i) / Double(points - 1)
                    pts.append(ScreenPoint(x: cf.minX + 20 + t * (cf.width - 40), y: cf.minY + 50 + t * (cf.height - 100)))
                }
                reader.mark()
                let start = DispatchTime.now()
                try await desktop.experimentalDrag(pts, pacingMicros: pacing, path: path, app: app)
                let took = ms(since: start)
                _ = try await reader.waitFor({ $0["type"] as? String == "up" }, timeoutMs: 3000, sinceMark: true)
                let got = reader.sinceMark().filter { $0["type"] as? String == "drag" }.count
                print(String(format: "%-8@ pacing %5d us: %4d/%d drag events delivered (%.0f ms, %.0f ev/s)", path as NSString, pacing, got, points - 1, took, Double(got) / took * 1000))
            }
        }
    }
}

struct KeyCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "key", abstract: "Send a key combo (background-first).")
    @Option var app: String?
    @Option var combo: String
    @Flag var foreground = false

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        guard let k = KeyCombo(parsing: combo) else { throw ValidationError("bad combo") }
        let before = await desktop.frontmostApp()
        let o = try await desktop.perform(.key(k), on: target, preference: foreground ? .foreground : .backgroundFirst)
        let after = await desktop.frontmostApp()
        print("\(combo) → \(target.name) via \(o.mode.rawValue) in \(String(format: "%.1f", o.durationMs)) ms; frontmost before \(before?.name ?? "-"), after \(after?.name ?? "-")\(o.note.map { "; " + $0 } ?? "")")
    }
}

struct TypeCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "type", abstract: "Type text (background-first).")
    @Option var app: String?
    @Option var text: String
    @Flag var foreground = false

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        let before = await desktop.frontmostApp()
        let o = try await desktop.perform(.type(text), on: target, preference: foreground ? .foreground : .backgroundFirst)
        let after = await desktop.frontmostApp()
        print("typed into \(target.name) via \(o.mode.rawValue) in \(String(format: "%.1f", o.durationMs)) ms; frontmost before \(before?.name ?? "-"), after \(after?.name ?? "-")")
    }
}

struct PressCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "press", abstract: "AX-press the first element whose label or identifier matches.")
    @Option var app: String?
    @Option var label: String?
    @Option var subrole: String?

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        let snap = try await desktop.snapshot(target, options: SnapshotOptions())
        guard let el = snap.elements.first(where: { e in
            if let subrole { return e.subrole == subrole }
            return e.label == label || e.identifier == label
        }) else { throw ValidationError("no element '\(label ?? subrole ?? "")'") }
        let o = try await desktop.perform(.press(ElementHandle(snapshotId: snap.id, ref: el.ref)), on: target, preference: .backgroundFirst)
        print("pressed \(el.ref) \(el.role) \"\(el.label ?? "")\" via \(o.mode.rawValue) in \(String(format: "%.1f", o.durationMs)) ms")
    }
}

struct SetValueCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "set-value", abstract: "AX-write a value and report whether the app honored it.")
    @Option var app: String?
    @Option var label: String
    @Option var value: String

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        let snap = try await desktop.snapshot(target, options: SnapshotOptions())
        guard let el = snap.elements.first(where: { ($0.label == label || $0.identifier == label) && $0.role != "AXStaticText" }) else { throw ValidationError("no element '\(label)'") }
        let o = try await desktop.perform(.setValue(ElementHandle(snapshotId: snap.id, ref: el.ref), value), on: target, preference: .backgroundFirst)
        print("set \(el.ref) \(el.role) \"\(el.label ?? "")\" (was \(el.value ?? "nil")) → honored \(o.honored.map(String.init) ?? "nil") \(o.note ?? "")")
    }
}

struct DragCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "drag", abstract: "Drag along a straight line (background-first).")
    @Option var app: String?
    @Option(help: "x0,y0,x1,y1") var line: String
    @Option var steps = 40

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        let v = line.split(separator: ",").compactMap { Double($0) }
        guard v.count == 4 else { throw ValidationError("line must be x0,y0,x1,y1") }
        let pts = (0...steps).map { i -> ScreenPoint in let t = Double(i) / Double(steps); return ScreenPoint(x: v[0] + (v[2] - v[0]) * t, y: v[1] + (v[3] - v[1]) * t) }
        let before = await desktop.frontmostApp()
        let o = try await desktop.perform(.drag(pts), on: target, preference: .backgroundFirst)
        let after = await desktop.frontmostApp()
        print("drag → \(target.name) via \(o.mode.rawValue) in \(String(format: "%.1f", o.durationMs)) ms; frontmost before \(before?.name ?? "-"), after \(after?.name ?? "-")\(o.note.map { "; " + $0 } ?? "")")
    }
}

struct MenuExperiment: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "menu-experiment", abstract: "Diagnose menu presses in a background app.")
    @Option var app: String
    @Option(help: "Menu path, e.g. \"Format › Schrift › Fett\".") var path: String
    @Option(help: "none, bg (activation records) or fg (activate).") var mode = "bg"
    @Option var delayMs = 0

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        let parts = path.components(separatedBy: "›").map { $0.trimmingCharacters(in: .whitespaces) }
        for line in try await desktop.experimentalMenu(parts, app: target, mode: mode, delayMs: delayMs) { print(line) }
    }
}
