import ArgumentParser
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

enum Models {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: OpenRouterClient?
    nonisolated(unsafe) private static var ceiling: PrivacyPolicy?
    nonisolated(unsafe) private static var attentionCeiling: AttentionPolicy?
    nonisolated(unsafe) private static var warmedAt = Date.distantPast
    /// An idle connection is closed by the far end after about this long; a call after that pays a new handshake.
    static let warmSeconds: TimeInterval = 25

    /// Sets the process-wide privacy ceiling before any model client is created or warmed.
    /// Tightening to `.localOnly` or changing disclosure drops any previously cached client.
    static func configure(ceiling policy: PrivacyPolicy) {
        lock.withLock {
            ceiling = policy
            if !policy.allowsRemoteInference || cached?.disclosure != policy.disclosure {
                cached = nil
                warmedAt = Date.distantPast
            }
        }
    }

    /// Sets the process-wide attention ceiling (merged from `config.toml` and environment).
    static func configure(attention policy: AttentionPolicy) {
        lock.withLock { attentionCeiling = policy }
    }

    /// Merges persistent `config.toml` settings with the live process environment (process env wins).
    static func mergedEnvironment() -> [String: String] {
        let env = ProcessInfo.processInfo.environment
        var combined = Secrets.loadConfig(environment: env)
        for (k, v) in env { combined[k] = v }
        return combined
    }

    static var currentCeiling: PrivacyPolicy {
        lock.withLock { ceiling } ?? PrivacyPolicy.fromEnvironment(mergedEnvironment())
    }

    static var currentAttentionCeiling: AttentionPolicy {
        lock.withLock { attentionCeiling } ?? AttentionPolicy.fromEnvironment(mergedEnvironment())
    }

    /// One client per process: its connections stay open between calls. Calls may arrive in parallel, so the first
    /// use is serialised.
    static func client() throws -> OpenRouterClient {
        let merged = mergedEnvironment()
        return try lock.withLock {
            let policy = ceiling ?? PrivacyPolicy.fromEnvironment(merged)
            if let cached {
                let localityOK = policy.allowsRemoteInference || (cached.isLocalOpenAI && !cached.hasInceptionFallback)
                let disclosureOK = cached.disclosure == policy.disclosure
                if localityOK && disclosureOK {
                    return cached
                }
                self.cached = nil
            }
            let c = try OpenRouterClient.fromEnvironment(environment: merged, privacy: policy)
            cached = c
            return c
        }
    }

    /// Returns the configured client (including validated loopback clients under `local_only`) without triggering warmup.
    static func clientOrNil() -> OpenRouterClient? {
        try? client()
    }

    /// Every file a model key may be kept in (the places `Secrets` searches). They are told apart from other files
    /// by what file they are, not by their names, and are never opened here.
    static func keyFiles(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        // The resolver's own list, and the same file names in every plugin or project folder the session names: a
        // folder the resolver does not trust for a key may still hold one.
        let folders = ["PLUGIN_DATA", "CLAUDE_PLUGIN_DATA", "CLAUDE_PROJECT_DIR"].compactMap { environment[$0] }.filter { !$0.isEmpty }
        return Secrets.keyFiles(environment: environment) + folders.flatMap { ["\($0)/.env", "\($0)/.env.inception", "\($0)/.env.gemini"] }
    }

    /// Reads a program or an input value from the file a caller named, never from a key file.
    static func readFile(_ path: String) throws -> String { try ProgramFile.read(path, keyFiles: keyFiles()) }

    /// Opens the connection to the model route again when it has probably gone cold, so that a call's first model
    /// request does not wait for a handshake. Costs nothing while calls follow each other closely.
    static func keepWarm(now: Date = Date()) {
        guard currentCeiling.allowsRemoteInference else { return }
        let due: Bool = lock.withLock {
            guard cached != nil, now.timeIntervalSince(warmedAt) >= warmSeconds else { return false }
            warmedAt = now
            return true
        }
        if due { (try? client())?.warmUp() }
    }

    /// The client with its first connection opening (nil when no key is configured or blocked by privacy policy).
    static func warmClient() -> OpenRouterClient? {
        guard currentCeiling.allowsRemoteInference else { return nil }
        guard let c = try? client() else { return nil }
        lock.withLock { warmedAt = Date() }
        c.warmUp()
        return c
    }
}

struct Setup: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Install OPENROUTER_API_KEY into the per-user config (for hosts that do not forward env vars).")
    @Option(help: "A .env file containing OPENROUTER_API_KEY.") var from: String

    func run() async throws {
        let dest = try Secrets.installUserEnv(from: from)
        print("installed OPENROUTER_API_KEY into \(dest) (mode 600)")
    }
}

struct Ask: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Ask typed questions about an app's window (one judge request).")
    @Option var app: String?
    @Option(name: .customLong("yes"), help: "A yes/no question (repeatable).") var yesNo: [String] = []
    @Option(help: "A choice question 'question|opt1,opt2,…' (repeatable).") var choice: [String] = []
    @Option var maxSide = 1024

    func run() async throws {
        if Models.currentCeiling.disclosure == .structural {
            throw ValidationError("ask is disabled under structural disclosure policy (screenshots cannot be sent to a model judge)")
        }
        let client = try? Models.client()
        let activeJudge = JudgeFactory.makeConfiguredJudge(remoteClient: client)
        guard let activeJudge else {
            throw ValidationError("no visual judge available: set OPENROUTER_API_KEY or enable RCU_LOCAL_JUDGE=1 on macOS 27+")
        }
        let isLocalJudge = activeJudge is LocalFoundationJudge
        if !isLocalJudge && DecisionScreenChecker.remoteImagesDisabled {
            throw ValidationError("remote images are disabled by RCU_NO_REMOTE_IMAGES (enable RCU_LOCAL_JUDGE=1 on macOS 27+ for offline local evaluation)")
        }
        let target = try await desktop.resolveApp(app)
        if let refusal = AppAccess.refusal(target, safety: SafetyGate()) { throw ValidationError(refusal.text) }
        let t0 = DispatchTime.now()
        let cap = try await desktop.capture(.window(target, windowId: await focusedWindowId(target)))
        let jpeg = try desktop.encodeJPEG(cap, maxSide: maxSide, quality: 0.8)
        let captureMs = ms(since: t0)
        var questions: [Question] = []
        for (i, q) in yesNo.enumerated() { questions.append(.yesNo("q\(i + 1)", q)) }
        for (i, c) in choice.enumerated() {
            let parts = c.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw ValidationError("choice must be 'question|a,b,c'") }
            let opts = Dictionary(
                parts[1].split(separator: ",").map { (String($0).trimmingCharacters(in: .whitespaces), String($0).trimmingCharacters(in: .whitespaces)) },
                uniquingKeysWith: { a, _ in a }
            )
            questions.append(.choice("c\(i + 1)", parts[0], opts))
        }
        guard !questions.isEmpty else { throw ValidationError("give at least one --yes or --choice") }
        let sessionId = (try? Models.client().sessionId) ?? UUID().uuidString
        let verdict = try await activeJudge.decide(state: [.text("Screenshot of the \(target.name) window."), .jpeg(jpeg)],
                                                   questions: questions, sessionId: sessionId)
        for q in questions {
            switch verdict.answers[q.name] {
            case .yesNo(let p): print("\(q.instructions) → \(p >= 0.5 ? "yes" : "no") (p(yes)=\(String(format: "%.2f", p)))")
            case .choice(let c, let probs, _): print("\(q.instructions) → \(c) (p=\(String(format: "%.2f", probs[c] ?? 0)))")
            case .score(let s, _, _): print("\(q.instructions) → \(s)")
            case nil: print("\(q.instructions) → no answer")
            }
        }
        print(String(format: "(capture+encode %.0f ms, %@ %.0f ms, %d input tokens, %d questions)", captureMs,
                     verdict.usage.model, verdict.usage.latencyMs, verdict.usage.inputTokens, questions.count))
    }
}
