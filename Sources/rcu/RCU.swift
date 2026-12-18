import ArgumentParser
import CoreGraphics
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

@main
struct RCU: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rcu",
        abstract: "Fast macOS computer use for Claude Code and Codex.",
        subcommands: [MCP.self, Doctor.self, Setup.self, Launch.self, Look.self, Ask.self, Do.self, Act.self, Steer.self, Skills.self,
                      MenuCmd.self, CaptureCmd.self, OCRCmd.self])
}

let desktop = MacDesktop(protectedKeyFilesProvider: { Models.keyFiles() })

/// The window the app has focused: the sheet, alert or panel in front, which need not be its largest window. Pictures
/// of "the app" show this one.
func focusedWindowId(_ app: AppRef) async -> UInt32? {
    await SharedPictureCapture.focusedWindowId(desktop: desktop, app: app)
}

func printJSON<T: Encodable>(_ value: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    if let data = try? enc.encode(value), let s = String(data: data, encoding: .utf8) { print(s) }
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
    @Flag(help: "Trigger macOS permission prompts and open the required System Settings pane.") var fix = false
    @Flag(help: "With --fix, poll up to 60 s until missing permissions are granted.") var wait = false

    func run() async throws {
        var report = Permissions.report()
        let host = Permissions.hostInfo()
        let hostLabel = host.bundlePath.map { "\(host.name) (\($0))" } ?? host.name
        if fix, (!report.accessibility || !report.screenRecording) {
            let outcome = Permissions.promptAndOpenSettings(
                missingAccessibility: !report.accessibility,
                missingScreenRecording: !report.screenRecording,
                force: true
            )
            if !json {
                if outcome.suppressed {
                    print("permission prompt:   suppressed (RCU_NO_PERMISSION_PROMPT=1 or test environment)")
                } else if let pane = outcome.openedPane {
                    print("opened settings:     System Settings › \(pane) for \(hostLabel)")
                } else {
                    print("permission prompt:   requested for \(hostLabel)")
                }
                if !report.screenRecording {
                    print("→ Note: after enabling Screen Recording, quit and restart \(host.name) for macOS to apply it.")
                }
            }
            if wait {
                if !json { print("waiting up to 60 s for missing permissions...") }
                let deadline = DispatchTime.now() + .seconds(60)
                while DispatchTime.now() < deadline {
                    report = Permissions.report()
                    if report.accessibility && report.screenRecording { break }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                report = Permissions.report()
                if !json {
                    if report.accessibility && report.screenRecording {
                        print("permissions:         all granted.")
                    } else {
                        print("permissions:         still missing after 60 s (Screen Recording may need \(host.name) restart).")
                    }
                }
            }
        }
        if json { printJSON(report); return }
        print("host app:            \(hostLabel)")
        print("accessibility:       \(report.accessibility ? "granted" : "MISSING")")
        print("screen recording:    \(report.screenRecording ? "granted" : "MISSING")")
        let monitoring = CGPreflightListenEventAccess() ? "granted" : "denied"
        print("input monitoring / interrupt tap: \(monitoring) / \(Lifecycle.interrupts.tapStatusSummary)")
        print("background delivery: \(report.backgroundDelivery ? "available" : "unavailable (foreground only)")")
        let localURL = OpenRouterClient.resolveLocalBaseURL()
        let key = Secrets.resolve()
        if let localURL {
            print("local endpoint:      \(localURL.absoluteString)\(OpenRouterClient.isLoopback(localURL) ? " (loopback; keyless allowed)" : "")")
        }
        print("openrouter key:      \(key.key != nil ? "found in \(key.source ?? "environment")" : "not configured (optional; look + act work without a key)")")
        var rejected = false
        if (key.key != nil || localURL != nil), let client = try? Models.client() {
            switch await client.keyStatus() {
            case .accepted(let credit):
                print("model route accepts: yes\(credit.map { String(format: " (credit left: $%.2f)", $0) } ?? "")")
            case .rejected(let status):
                rejected = true
                print("model route accepts: NO (HTTP \(status): the key is invalid, revoked, expired or out of credits)")
            case .unreachable(let reason):
                print("model route accepts: not checked (\(reason))")
            }
        }
        let inception = Secrets.resolveInception()
        let gemini = Secrets.resolveGemini()
        let mercury = OpenRouterClient.isMercury(ModelPlanner.model)
        let routeLabel = localURL != nil ? "local OpenAI-compatible" : (mercury ? "Inception's API, or OpenRouter where it serves it" : "OpenRouter")
        print("planner model:       \(ModelPlanner.model) (\(routeLabel))")
        print("inception key:       \(inception.key != nil ? "found in \(inception.source ?? "environment")" : "not configured")\(mercury ? "" : " (only a Mercury planner uses it)")")
        print("gemini key:          \(gemini.key != nil ? "found in \(gemini.source ?? "environment")" : "not configured (optional; powers gemini-decision-2 judge and gemini_4_live pilot)")")
        let judgePref = Secrets.setting(JudgeFactory.providerVariable)?.lowercased() ?? "auto"
        let geminiDecisionModel = Secrets.setting(GeminiDecisionJudge.modelVariable) ?? GeminiDecisionJudge.defaultModel
        if gemini.key != nil && judgePref != "openrouter" {
            print("judge models:        \(geminiDecisionModel) (Gemini Decisions API, 0 output tokens; RCU_JUDGE_PROVIDER=\(judgePref))")
        } else {
            print("judge models:        \(DecisionJudge.primaryModel), \(DecisionJudge.fallbackModel) (more than \(DecisionJudge.primaryMaxImages) images, or when the first fails; RCU_JUDGE_PROVIDER=\(judgePref))")
        }
        let env = ProcessInfo.processInfo.environment
        var mergedEnv = Secrets.loadConfig(environment: env)
        for (k, v) in env { mergedEnv[k] = v }
        let kernelPref = mergedEnv["RCU_KERNEL"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "portable"
        let serverReq = PeerAuthenticator.serverCodeSigningRequirement(environment: mergedEnv)
        let xpcState: String
        if let serverReq {
            let reachable = await XPCKernelBackend.probe(timeoutMs: 150, codeSigningRequirement: serverReq)
            xpcState = reachable ? "RCU.app/xpc: reachable" : "RCU.app/xpc: unreachable"
        } else {
            xpcState = "RCU.app/xpc: disabled (ad-hoc/unsigned)"
        }
        let cursorPref = mergedEnv["RCU_CURSOR"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "auto"
        let isHeadless = mergedEnv["RCU_BENCH"] == "1" || mergedEnv["CI"] != nil
        let glideState = (isHeadless || mergedEnv["RCU_HUMAN_GLIDE"] == "0") ? "off" : "on"
        let attention = AttentionPolicy.fromEnvironment(mergedEnv).rawValue
        let privacy = PrivacyPolicy.fromEnvironment(mergedEnv)
        let privacyLabel = "\(privacy.inference.rawValue):\(privacy.disclosure.rawValue)"
        print("kernel:              \(kernelPref) (\(xpcState))")
        print("cursor / glide:      cursor=\(cursorPref.isEmpty ? "auto" : cursorPref), glide=\(glideState), attention=\(attention), privacy=\(privacyLabel)")
        print(String(format: "display pacing:      %.0f Hz (%.2f ms/pt)", MacDesktop.displayRefreshRateHz, desktop.preferredStrokeInterval * 1000.0))
        print("skills:              \(SkillMemory.defaultDirectory)")
        print("model log:           \(Telemetry.defaultPath)")
        for g in report.guidance { print("→ \(g)") }
        var seenWarnings: Set<String> = []
        for w in key.warnings + inception.warnings + gemini.warnings where seenWarnings.insert(w).inserted {
            print("→ \(w)")
        }
        if key.key == nil && localURL == nil {
            print("→ Zero-key mode active: `look` (with on-device OCR/marks) and `act` work out of the box.")
            print("→ For optional `do` / remote `ask`, set RCU_LOCAL_BASE_URL in ~/.config/ras-computer-use/config.toml or run `rcu setup --from <path to .env>`.")
        } else if rejected {
            print("→ Model route rejected credentials. Store a working key with `rcu setup --from <path to .env>`.")
        }
        if localURL == nil, mercury, inception.key == nil { print("→ The Mercury planner needs INCEPTION_API_KEY: OpenRouter no longer serves Mercury.") }
    }
}

struct Look: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show an app as compact text (accessibility + menu).")
    @Option(help: "App name, bundle id or pid (default: frontmost).") var app: String?
    @Flag(help: "Only the focused window.") var focusedOnly = false
    @Flag(help: "List the elements of every window, not only of the window in use, dialogs and panels.") var allWindows = false
    @Flag(help: "Include the menu command index.") var menu = false
    @Option(help: "Token budget for the text rendering.") var budget = 1500
    @Option(help: "Write a JPEG of the app window to this path.") var image: String?
    @Option(help: "Compare the focused window against a local reference image path.") var compare: String?
    @Flag var json = false

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        if let refusal = AppAccess.refusal(target, safety: SafetyGate()) { throw ValidationError(refusal.text) }
        let snap = try await desktop.snapshot(target, options: SnapshotOptions(allWindows: !focusedOnly, walkAllWindows: allWindows))
        if json { printJSON(snap); return }
        let commands = menu ? try await desktop.menuIndex(target) : []
        print(ObservationRenderer.compact(tokenBudget: budget).render(snap, menu: commands))
        let focusedWinId = (snap.windows.first(where: \.isFocused) ?? snap.windows.first)?.windowId
        if let compare, let wid = focusedWinId {
            let cmp = try await desktop.compareImage(windowId: wid, normalizedRect: nil, referencePath: compare, keyFiles: Models.keyFiles())
            print(cmp.summaryLine)
        }
        if let image {
            let cap = try await desktop.capture(.window(target, windowId: focusedWinId))
            try desktop.encodeJPEG(cap, maxSide: 1600, quality: 0.85).write(to: URL(fileURLWithPath: image))
            print("image: \(image) (\(cap.width)×\(cap.height) px)")
        }
    }
}

struct MenuCmd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "menu", abstract: "List or press an app's menu commands.")
    @Option var app: String?
    @Option(help: "Filter commands containing this text.") var grep: String?
    @Option(help: "Press the command at this path, e.g. 'File > New'.") var press: String?
    @Option(help: "Allow a risky menu action (delete, overwrite, send, purchase, discard, quit, system, settings).") var allow: [String] = []

    func run() async throws {
        let target = try await desktop.resolveApp(app)
        if let refusal = AppAccess.refusal(target, safety: SafetyGate()) { throw ValidationError(refusal.text) }
        if let press {
            let path = press.split(whereSeparator: { $0 == ">" || $0 == "›" }).map { $0.trimmingCharacters(in: .whitespaces) }
            if let decision = SafetyGate.menuDecision(path) {
                let allowed = Set(allow.compactMap { RiskClass(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) })
                if !allowed.contains(decision.risk) {
                    throw ValidationError("refused risky menu action (\(decision.risk.rawValue)): \(decision.reason). Pass --allow \(decision.risk.rawValue) to proceed.")
                }
            }
            let outcome = try await Lifecycle.operation {
                do {
                    let result = try await desktop.perform(.menu(path), on: target, preference: .backgroundFirst)
                    await desktop.settle(target)
                    return result
                } catch {
                    await desktop.settle(target)
                    throw error
                }
            }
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
        if let rect {
            target = .rect(try parseRect(rect))
        } else if let app {
            let resolved = try await desktop.resolveApp(app)
            if let refusal = AppAccess.refusal(resolved, safety: SafetyGate()) { throw ValidationError(refusal.text) }
            target = .window(resolved, windowId: nil)
        } else {
            target = .display
        }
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
        if let target, let refusal = AppAccess.refusal(target, safety: SafetyGate()) { throw ValidationError(refusal.text) }
        let start = DispatchTime.now()
        let boxes = try await desktop.ocr(try parseRect(rect), in: target)
        for b in boxes { print("\"\(b.text)\" @\(b.frame.compact) conf \(String(format: "%.2f", b.confidence))") }
        print(String(format: "(%d boxes in %.1f ms)", boxes.count, ms(since: start)))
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
        let safety = SafetyGate()
        if safety.isDenied(name: app) {
            throw ValidationError("\(app) is on the deny list; drive it through the host's own tools")
        }
        if let resolved = desktop.inspectApplication(app),
           safety.isDenied(name: resolved.name) || (resolved.bundleId.map { safety.isDenied(name: $0) } ?? false) {
            throw ValidationError("\(resolved.name) is on the deny list; drive it through the host's own tools")
        }
        let before = await desktop.frontmostApp()
        let start = DispatchTime.now()
        let appName = app
        let target = try await Lifecycle.operation { try await desktop.launch(appName) }
        let after = await desktop.frontmostApp()
        print(String(format: "%@ (pid %d) ready in %.0f ms; frontmost before %@, after %@", target.name, target.pid, ms(since: start),
                     before?.name ?? "-", after?.name ?? "-"))
    }
}
