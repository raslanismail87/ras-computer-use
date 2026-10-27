import ArgumentParser
import Foundation
import RCUCore
import RCUMac
import RCUModels

@main
struct RCU: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rcu",
        abstract: "Fast macOS computer use for Claude Code and Codex.",
        subcommands: [MCP.self, Doctor.self, Setup.self, Launch.self, Look.self, Ask.self, Do.self, Act.self, Skills.self, MenuCmd.self, CaptureCmd.self, OCRCmd.self, EventsCmd.self, Harness.self,
                      Bench.self, Dev.self])
}

let desktop = MacDesktop()

func printJSON<T: Encodable>(_ value: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    if let data = try? enc.encode(value), let s = String(data: data, encoding: .utf8) { print(s) }
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((p * Double(sorted.count - 1)).rounded()))]
}

func ms(since start: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6 }

func parseRect(_ s: String) throws -> ScreenRect {
    let parts = s.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "x" }).compactMap { Double($0) }
    guard parts.count == 4 else { throw ValidationError("rect must be x,y,w,h") }
    return ScreenRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
}

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check permissions and environment.")
    @Flag var json = false

    func run() async throws {
        let report = Permissions.report()
        if json { printJSON(report); return }
        print("host app:            \(report.host)")
        print("accessibility:       \(report.accessibility ? "granted" : "MISSING")")
        print("screen recording:    \(report.screenRecording ? "granted" : "MISSING")")
        print("background delivery: \(report.backgroundDelivery ? "available" : "unavailable (foreground only)")")
        let key = Secrets.resolve()
        print("openrouter key:      \(key.key != nil ? "found in \(key.source ?? "environment")" : "MISSING")")
        var rejected = false
        if key.key != nil, let client = try? Models.client() {
            switch await client.keyStatus() {
            case .accepted(let credit):
                print("openrouter accepts:  yes\(credit.map { String(format: " (credit left: $%.2f)", $0) } ?? "")")
            case .rejected(let status):
                rejected = true
                print("openrouter accepts:  NO (HTTP \(status): the key is invalid, revoked, expired or out of credits)")
            case .unreachable(let reason):
                print("openrouter accepts:  not checked (\(reason))")
            }
        }
        let inception = Secrets.resolveInception()
        print("inception fallback:  \(inception.key != nil ? "found in \(inception.source ?? "environment")" : "not configured")")
        print("skills:              \(SkillMemory.defaultDirectory)")
        print("model log:           \(Telemetry.defaultPath)")
        for g in report.guidance { print("→ \(g)") }
        for w in key.warnings { print("→ \(w)") }
        for w in inception.warnings { print("→ \(w)") }
        if key.key == nil { print("→ Run `rcu setup --from <path to .env>` to store OPENROUTER_API_KEY for every host.") }
        if rejected { print("→ Without an accepted key, planning uses the Inception fallback (if configured) and visual checks are off. Store a working key with `rcu setup --from <path to .env>`.") }
    }
}

struct Look: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show an app as compact text (accessibility + menu).")
    @Option(help: "App name, bundle id or pid (default: frontmost).") var app: String?
    @Flag(help: "Only the focused window.") var focusedOnly = false
    @Flag(help: "Include the menu command index.") var menu = false
    @Option(help: "Token budget for the text rendering.") var budget = 3000
    @Option(help: "Write a JPEG of the app window to this path.") var image: String?
    @Option(help: "Repeat the snapshot N times and report latency.") var runs = 1
    @Flag var json = false

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        var times: [Double] = []
        var snap: Snapshot?
        for _ in 0..<max(1, runs) {
            let s = try await desktop.snapshot(target, options: SnapshotOptions(allWindows: !focusedOnly))
            times.append(s.durationMs)
            snap = s
        }
        guard let snap else { return }
        if json { printJSON(snap); return }
        let commands = menu ? try await desktop.menuIndex(target) : []
        print(ObservationRenderer(tokenBudget: budget).render(snap, menu: commands))
        if runs > 1 {
            print(String(format: "snapshot: %d elements, p50 %.1f ms, p95 %.1f ms over %d runs", snap.elements.count,
                         percentile(times, 0.5), percentile(times, 0.95), runs))
        } else {
            print(String(format: "(snapshot %d elements in %.1f ms)", snap.elements.count, snap.durationMs))
        }
        if let image {
            let cap = try await desktop.capture(.window(target, windowId: snap.windows.first?.windowId))
            try desktop.encodeJPEG(cap, maxSide: 1600, quality: 0.85).write(to: URL(fileURLWithPath: image))
            print("image: \(image) (\(cap.width)×\(cap.height) px)")
        }
    }
}

struct MenuCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "menu", abstract: "List or press an app's menu commands.")
    @Option var app: String?
    @Option(help: "Filter commands containing this text.") var grep: String?
    @Option(help: "Press the command at this path, e.g. 'Ebene>Neu>Malebene hinzufügen'.") var press: String?

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        if let press {
            let path = press.split(whereSeparator: { $0 == ">" || $0 == "›" }).map { $0.trimmingCharacters(in: .whitespaces) }
            let outcome = try await desktop.perform(.menu(path), on: target, preference: .backgroundFirst)
            print("pressed \(outcome.note ?? press) via \(outcome.mode.rawValue) in \(String(format: "%.1f", outcome.durationMs)) ms")
            return
        }
        let start = DispatchTime.now()
        let commands = try await desktop.menuIndex(target)
        let took = ms(since: start)
        for c in commands where grep.map({ c.displayPath.localizedCaseInsensitiveContains($0) }) ?? true {
            print(c.displayPath + (c.shortcut.map { "  (\($0))" } ?? "") + (c.enabled ? "" : "  [disabled]") + (c.alternate ? "  [alternate]" : ""))
        }
        print(String(format: "(%d commands indexed in %.1f ms)", commands.count, took))
    }
}

struct CaptureCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "capture", abstract: "Capture the screen, a rect or an app window.")
    @Option var app: String?
    @Option(help: "x,y,w,h in points") var rect: String?
    @Option var out: String
    @Option var maxSide = 4096

    func run() async throws {
        let target: CaptureTarget
        if let rect { target = .rect(try parseRect(rect)) } else if let app { target = .window(try await desktop.resolveApp(app), windowId: nil) } else { target = .display }
        let start = DispatchTime.now()
        let cap = try await desktop.capture(target)
        let took = ms(since: start)
        if out.hasSuffix(".png") {
            try PNGWriter.write(cap, to: out)
        } else {
            try desktop.encodeJPEG(cap, maxSide: maxSide, quality: 0.85).write(to: URL(fileURLWithPath: out))
        }
        print(String(format: "%d×%d px (scale %.1f) origin %.1f,%.1f in %.1f ms → %@", cap.width, cap.height, cap.scale, cap.origin.x, cap.origin.y, took, out))
    }
}

struct OCRCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ocr", abstract: "Recognize text in a screen rect.")
    @Option(help: "x,y,w,h in points") var rect: String
    @Option(help: "Capture this app's window (works when covered).") var app: String?

    func run() async throws {
        let target = try await app.asyncMap { try await desktop.resolveApp($0) }
        let start = DispatchTime.now()
        let boxes = try await desktop.ocr(try parseRect(rect), in: target)
        for b in boxes { print("\"\(b.text)\" @\(b.frame.compact) conf \(String(format: "%.2f", b.confidence))") }
        print(String(format: "(%d boxes in %.1f ms)", boxes.count, ms(since: start)))
    }
}

struct EventsCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "events", abstract: "Print an app's accessibility notifications.")
    @Option var app: String?
    @Option var seconds = 10.0

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        let stream = await desktop.events(for: target)
        let deadline = Date().addingTimeInterval(seconds)
        print("listening to \(target.name) for \(seconds) s …")
        let task = Task {
            for await e in stream {
                let lag = Date().timeIntervalSince(e.timestamp) * 1000
                print("\(String(format: "%.3f", e.timestamp.timeIntervalSince1970)) +\(String(format: "%.2f", lag)) ms \(e.kind.rawValue) \(e.role ?? "") \(e.title ?? "")")
            }
        }
        while Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        task.cancel()
    }
}

extension Optional {
    func asyncMap<T>(_ f: (Wrapped) async throws -> T) async rethrows -> T? {
        switch self { case .some(let w): return try await f(w); case .none: return nil }
    }
}

struct Launch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Launch (or find) an app without activating it and wait until it is ready.")
    @Argument var app: String

    func run() async throws {
        let before = await desktop.frontmostApp()
        let start = DispatchTime.now()
        let target = try await desktop.launch(app)
        let after = await desktop.frontmostApp()
        print(String(format: "%@ (pid %d) ready in %.0f ms; frontmost before %@, after %@", target.name, target.pid, ms(since: start),
                     before?.name ?? "-", after?.name ?? "-"))
    }
}
