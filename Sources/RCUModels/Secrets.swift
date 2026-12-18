import Foundation
import RCUCore

/// Resolves model credentials without ever exposing them. Files must be regular, owned by the user, not symlinks and not
/// readable or writable by group/others.
public enum Secrets {
    public struct Resolution: Sendable {
        public var key: String?
        public var source: String?
        public var searched: [String]
        public var warnings: [String]
    }

    public static let variable = "OPENROUTER_API_KEY"
    public static let inceptionVariable = "INCEPTION_API_KEY"
    public static let geminiVariable = "GEMINI_API_KEY"
    public static let googleVariable = "GOOGLE_API_KEY"

    /// The repository checkout this binary was built from (development fallback only).
    public static let devCheckoutRoot: String = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() }
        return url.path
    }()

    public static func userConfigDir(environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) -> String {
        let base = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.config"
        return base + "/ras-computer-use"
    }

    public static func userEnvPath(environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) -> String {
        userConfigDir(environment: environment, home: home) + "/.env"
    }

    public static func userConfigTomlPath(environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) -> String {
        userConfigDir(environment: environment, home: home) + "/config.toml"
    }

    public static func userConfigEnvPath(environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) -> String {
        userConfigDir(environment: environment, home: home) + "/config.env"
    }

    /// Canonical non-secret setting keys supported in `config.toml` and `config.env` (giving hosts like Codex
    /// full configuration parity even when plugin env vars are stripped). Secrets remain exclusively in `.env` files.
    private static let configAliases: [String: String] = [
        "local_base_url": "RCU_LOCAL_BASE_URL",
        "planner_base_url": "RCU_PLANNER_BASE_URL",
        "planner_model": "RCU_PLANNER_MODEL",
        "handoff_ms": "RCU_HANDOFF_MS",
        "structured": "RCU_STRUCTURED",
        "no_remote_images": "RCU_NO_REMOTE_IMAGES",
        "skills_dir": "RCU_SKILLS_DIR",
        "pilot_mode": "RCU_PILOT_MODE",
        "pilot_provider": "RCU_PILOT_PROVIDER",
        "pilot_model": "RCU_PILOT_MODEL",
        "gemini_live_model": "RCU_GEMINI_LIVE_MODEL",
        "gemini_thinking_level": "RCU_GEMINI_THINKING_LEVEL",
        "judge_provider": "RCU_JUDGE_PROVIDER",
        "gemini_decision_model": "RCU_GEMINI_DECISION_MODEL",
        "gemini_decision_resolution": "RCU_GEMINI_DECISION_RESOLUTION",
    ]

    private static let secretKeys: Set<String> = [variable, inceptionVariable, geminiVariable, googleVariable]

    /// Parses non-secret `KEY = "VALUE"` / `key = value` settings from a simple TOML file (ignoring `[sections]` and `#` comments).
    public static func parseConfigToml(_ text: String) -> [String: String] {
        parseConfigLines(text, allowExport: false)
    }

    /// Parses non-secret `KEY=VALUE` / `export KEY="VALUE"` settings from a `.env`-style config file.
    public static func parseConfigEnv(_ text: String) -> [String: String] {
        parseConfigLines(text, allowExport: true)
    }

    private static func parseConfigLines(_ text: String, allowExport: Bool) -> [String: String] {
        var out: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("[") { continue }
            if allowExport, line.hasPrefix("export ") {
                line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let rawKey = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard !rawKey.isEmpty else { continue }
            let canonical = configAliases[rawKey.lowercased()] ?? rawKey
            guard !secretKeys.contains(canonical) else { continue }
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let f = value.first, f == "\"" || f == "'", let close = value.dropFirst().firstIndex(of: f) {
                value = String(value[value.index(after: value.startIndex)..<close])
            } else if let hash = value.range(of: " #") {
                value = String(value[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            if !value.isEmpty { out[canonical] = value }
        }
        return out
    }

    /// Loads optional non-secret settings from `~/.config/ras-computer-use/config.env` and `config.toml`
    /// (`config.toml` overrides `config.env`). Symlinks, directories and files owned by another user are ignored.
    public static func loadConfig(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  home: String = NSHomeDirectory()) -> [String: String] {
        func readSafe(_ path: String) -> String? {
            try? SafeFile.readUTF8(at: path, maxBytes: 1 << 20, requirePrivateMode: false, allowEnvFile: true)
        }
        var merged: [String: String] = [:]
        if let envText = readSafe(userConfigEnvPath(environment: environment, home: home)) {
            merged.merge(parseConfigEnv(envText)) { _, new in new }
        }
        if let tomlText = readSafe(userConfigTomlPath(environment: environment, home: home)) {
            merged.merge(parseConfigToml(tomlText)) { _, new in new }
        }
        return merged
    }

    /// Resolves a non-secret setting from the environment first, then `config.toml` / `config.env`.
    public static func setting(_ key: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                               home: String = NSHomeDirectory()) -> String? {
        if let v = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return v }
        return loadConfig(environment: environment, home: home)[key]
    }

    public static func userInceptionEnvPath(environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) -> String {
        userEnvPath(environment: environment, home: home) + ".inception"
    }

    public static func userGeminiEnvPath(environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory()) -> String {
        userEnvPath(environment: environment, home: home) + ".gemini"
    }

    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment,
                               home: String = NSHomeDirectory(), devRoot: String? = devCheckoutRoot) -> Resolution {
        resolve(variable: variable, overrideVariable: "RCU_ENV_FILE", filename: ".env",
                userPath: userEnvPath(environment: environment, home: home), environment: environment, devRoot: devRoot)
    }

    public static func resolveInception(environment: [String: String] = ProcessInfo.processInfo.environment,
                                        home: String = NSHomeDirectory(), devRoot: String? = devCheckoutRoot) -> Resolution {
        resolve(variable: inceptionVariable, overrideVariable: "RCU_INCEPTION_ENV_FILE", filename: ".env.inception",
                userPath: userInceptionEnvPath(environment: environment, home: home), environment: environment, devRoot: devRoot)
    }

    /// Resolves `GEMINI_API_KEY` (falling back to `GOOGLE_API_KEY` only if unset), searching environment, then
    /// `chmod 600` `.env.gemini` (`RCU_GEMINI_ENV_FILE`), then `chmod 600` `.env` (`RCU_ENV_FILE`).
    public static func resolveGemini(environment: [String: String] = ProcessInfo.processInfo.environment,
                                     home: String = NSHomeDirectory(), devRoot: String? = devCheckoutRoot) -> Resolution {
        let attempts: [(variable: String, overrideVar: String, filename: String, userPath: String)] = [
            (geminiVariable, "RCU_GEMINI_ENV_FILE", ".env.gemini", userGeminiEnvPath(environment: environment, home: home)),
            (geminiVariable, "RCU_ENV_FILE", ".env", userEnvPath(environment: environment, home: home)),
            (googleVariable, "RCU_GEMINI_ENV_FILE", ".env.gemini", userGeminiEnvPath(environment: environment, home: home)),
            (googleVariable, "RCU_ENV_FILE", ".env", userEnvPath(environment: environment, home: home)),
        ]
        var searched: [String] = []
        var seenSearched: Set<String> = []
        var warnings: [String] = []
        var seenWarnings: Set<String> = []
        for a in attempts {
            let res = resolve(variable: a.variable, overrideVariable: a.overrideVar, filename: a.filename,
                              userPath: a.userPath, environment: environment, devRoot: devRoot)
            for s in res.searched where seenSearched.insert(s).inserted { searched.append(s) }
            for w in res.warnings where seenWarnings.insert(w).inserted { warnings.append(w) }
            if let found = res.key {
                return Resolution(key: found, source: res.source, searched: searched, warnings: warnings)
            }
        }
        return Resolution(key: nil, source: nil, searched: searched, warnings: warnings)
    }

    /// Every file any key may be read from, in the order searched. The list is what callers refuse to read as
    /// anything else (a program file, an input value), so a new place for a key is added here and nowhere else.
    public static func keyFiles(environment: [String: String] = ProcessInfo.processInfo.environment,
                                home: String = NSHomeDirectory(), devRoot: String? = devCheckoutRoot) -> [String] {
        candidates(overrideVariable: "RCU_ENV_FILE", filename: ".env", userPath: userEnvPath(environment: environment, home: home),
                   environment: environment, devRoot: devRoot)
            + candidates(overrideVariable: "RCU_INCEPTION_ENV_FILE", filename: ".env.inception",
                         userPath: userInceptionEnvPath(environment: environment, home: home), environment: environment, devRoot: devRoot)
            + candidates(overrideVariable: "RCU_GEMINI_ENV_FILE", filename: ".env.gemini",
                         userPath: userGeminiEnvPath(environment: environment, home: home), environment: environment, devRoot: devRoot)
    }

    private static func candidates(overrideVariable: String, filename: String, userPath: String, environment: [String: String],
                                   devRoot: String?) -> [String] {
        var files: [String] = []
        if let explicit = environment[overrideVariable], !explicit.isEmpty { files.append((explicit as NSString).expandingTildeInPath) }
        files.append(userPath)
        // Plugin data directories are only trusted when they belong to this plugin (a session may export another plugin's).
        for data in [environment["PLUGIN_DATA"], environment["CLAUDE_PLUGIN_DATA"]].compactMap({ $0 })
            where !data.isEmpty && data.lowercased().contains("ras-computer-use") {
            files.append(data + "/" + filename)
        }
        if let project = environment["CLAUDE_PROJECT_DIR"], !project.isEmpty { files.append(project + "/" + filename) }
        if let devRoot { files.append(devRoot + "/" + filename) }
        return files
    }

    private static func resolve(variable: String, overrideVariable: String, filename: String,
                                userPath: String, environment: [String: String], devRoot: String?) -> Resolution {
        var searched: [String] = []
        var warnings: [String] = []
        searched.append("$\(variable)")
        if let v = environment[variable]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            return Resolution(key: v, source: "environment", searched: searched, warnings: warnings)
        }
        let files = candidates(overrideVariable: overrideVariable, filename: filename, userPath: userPath, environment: environment, devRoot: devRoot)
        for path in files {
            searched.append(path)
            guard FileManager.default.fileExists(atPath: path) || isSymlink(path) else { continue }
            do {
                let text = try SafeFile.readUTF8(at: path, maxBytes: 1 << 20, requirePrivateMode: true, allowEnvFile: true)
                if let value = parse(text: text, key: variable) {
                    return Resolution(key: value, source: path, searched: searched, warnings: warnings)
                }
            } catch let err as SafeFileError {
                warnings.append("ignored \(path): \(safeFileWarning(err))")
            } catch {
                warnings.append("ignored \(path): cannot read")
            }
        }
        return Resolution(key: nil, source: nil, searched: searched, warnings: warnings)
    }

    private static func safeFileWarning(_ error: SafeFileError) -> String {
        switch error {
        case .symlink: return "is a symlink"
        case .notRegularFile: return "not a regular file"
        case .wrongOwner: return "not owned by the current user"
        case .insecurePermissions: return "accessible by group or others (chmod 600)"
        case .statFailed, .notFound, .openFailed, .emptyPath: return "cannot stat"
        case .tooLarge: return "file too large"
        case .invalidUTF8: return "not UTF-8 text"
        case .environmentFile, .holdsKeys: return "refused"
        }
    }

    static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    /// Nil when the file is safe to read.
    static func unsafeReason(_ path: String) -> String? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return "cannot stat" }
        if (st.st_mode & S_IFMT) == S_IFLNK { return "is a symlink" }
        if (st.st_mode & S_IFMT) != S_IFREG { return "not a regular file" }
        if st.st_uid != getuid() { return "not owned by the current user" }
        if st.st_mode & 0o077 != 0 { return "accessible by group or others (chmod 600)" }
        return nil
    }

    static func parse(path: String, key: String, requirePrivateMode: Bool = false) -> String? {
        guard let text = try? SafeFile.readUTF8(at: path, maxBytes: 1 << 20, requirePrivateMode: requirePrivateMode, allowEnvFile: true) else {
            return nil
        }
        return parse(text: text, key: key)
    }

    private static func parse(text: String, key: String) -> String? {
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.isEmpty { continue }
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard let eq = line.firstIndex(of: "="), line[..<eq].trimmingCharacters(in: .whitespaces) == key else { continue }
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let f = value.first, f == "\"" || f == "'", let close = value.dropFirst().firstIndex(of: f) {
                value = String(value[value.index(after: value.startIndex)..<close])
            } else if let hash = value.range(of: " #") {
                value = String(value[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// Copies the key from `source` into the per-user env file (0600, directory 0700) atomically via `rename`.
    @discardableResult
    public static func installUserEnv(from source: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                                      home: String = NSHomeDirectory()) throws -> String {
        let src = (source as NSString).expandingTildeInPath
        let srcText: String
        do {
            srcText = try SafeFile.readUTF8(at: src, maxBytes: 1 << 20, requirePrivateMode: false, allowEnvFile: true)
        } catch let err as SafeFileError {
            throw ModelSetupError("refusing to read \(src): \(safeFileWarning(err))")
        }
        guard let value = parse(text: srcText, key: variable) else { throw ModelSetupError("\(variable) not found in \(src)") }
        let dest = userEnvPath(environment: environment, home: home)
        let dir = (dest as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = dir + "/.env.\(UUID().uuidString).tmp"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw ModelSetupError("failed to create temp env file: \(String(cString: strerror(errno)))")
        }
        let payload = Data("\(variable)=\(value)\n".utf8)
        let wrote: Bool = payload.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return true }
            var remaining = buf.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(fd, base.advanced(by: offset), remaining)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                offset += n
                remaining -= n
            }
            return true
        }
        let closed = close(fd) == 0
        guard wrote && closed else {
            unlink(tmp)
            throw ModelSetupError("failed to write temp env file")
        }
        guard Darwin.rename(tmp, dest) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(tmp)
            throw ModelSetupError("failed to install \(dest): \(reason)")
        }
        return dest
    }

    /// Removes anything that looks like the key from text that may reach logs or tool results.
    public static func redact(_ text: String, key: String?) -> String {
        var out = text
        if let key, key.count > 8 { out = out.replacingOccurrences(of: key, with: "‹redacted›") }
        return out.replacingOccurrences(of: #"(?:sk-or-v1-|sk_)[A-Za-z0-9]{8,}"#, with: "‹redacted›", options: .regularExpression)
    }
}

public struct ModelSetupError: Error, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}
