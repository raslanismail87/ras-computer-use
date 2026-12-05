import Foundation
import Testing
@testable import RCUCore
@testable import RCUModels

private func darkModeCanvas(width: Int = 200, height: Int = 120, button: ScreenRect = ScreenRect(x: 60, y: 40, width: 44, height: 26)) -> CapturedImage {
    // Dark-mode UI: #303030 button over #1d1d1d background (Δluma ≈ 19, below legacy fixed >60 Sobel cutoff).
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let inside = x >= Int(button.minX) && x < Int(button.maxX) && y >= Int(button.minY) && y < Int(button.maxY)
            let v: UInt8 = inside ? 0x30 : 0x1D
            let i = (y * width + x) * 4
            pixels[i] = v
            pixels[i + 1] = v
            pixels[i + 2] = v
            pixels[i + 3] = 255
        }
    }
    return CapturedImage(width: width, height: height, pixels: pixels, origin: ScreenPoint(x: 0, y: 0), scale: 1)
}

@Suite(.serialized) struct RCU2ModelsTests {
    // MARK: - Dark-mode adaptive MarkOverlay detection

    @Test func markOverlayDetectsDarkModeControlOverDarkBackground() {
        let target = ScreenRect(x: 60, y: 40, width: 44, height: 26)
        let image = darkModeCanvas(button: target)
        let found = MarkOverlay.candidates(in: image)
        #expect(!found.isEmpty, "adaptive dark-mode gradient must detect #303030 control on #1d1d1d background")
        let matchesTarget = found.contains { rect in
            guard let inter = rect.intersection(target) else { return false }
            return inter.area >= 0.7 * target.area
        }
        #expect(matchesTarget, "detected mark should cover the synthetic #303030 control (got \(found))")
    }

    // MARK: - config.toml & config.env parsing and precedence

    @Test func secretsParsesConfigTomlAndConfigEnvAndExcludesSecretKeys() throws {
        let dir = NSTemporaryDirectory() + "rcu-config-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let cfgDir = dir + "/.config/ras-computer-use"
        try FileManager.default.createDirectory(atPath: cfgDir, withIntermediateDirectories: true)

        let envContent = """
        # Comment
        export RCU_PLANNER_MODEL="from-env-file"
        RCU_HANDOFF_MS=42000
        OPENROUTER_API_KEY=must-be-ignored
        """
        let tomlContent = """
        [planner]
        planner_model = "from-toml-file"
        local_base_url = "http://127.0.0.1:11434/v1" # trailing comment
        INCEPTION_API_KEY = "also-ignored"
        """
        let parsedEnv = Secrets.parseConfigEnv(envContent)
        #expect(parsedEnv["RCU_PLANNER_MODEL"] == "from-env-file")
        #expect(parsedEnv["RCU_HANDOFF_MS"] == "42000")
        #expect(parsedEnv["OPENROUTER_API_KEY"] == nil, "secrets must stay exclusively in .env")

        let parsedToml = Secrets.parseConfigToml(tomlContent)
        #expect(parsedToml["RCU_PLANNER_MODEL"] == "from-toml-file")
        #expect(parsedToml["RCU_LOCAL_BASE_URL"] == "http://127.0.0.1:11434/v1")
        #expect(parsedToml["INCEPTION_API_KEY"] == nil)

        FileManager.default.createFile(atPath: cfgDir + "/config.env", contents: Data(envContent.utf8), attributes: [.posixPermissions: 0o600])
        FileManager.default.createFile(atPath: cfgDir + "/config.toml", contents: Data(tomlContent.utf8), attributes: [.posixPermissions: 0o600])

        // config.toml overrides config.env; environment variable overrides both.
        let loaded = Secrets.loadConfig(environment: [:], home: dir)
        #expect(loaded["RCU_PLANNER_MODEL"] == "from-toml-file")
        #expect(loaded["RCU_HANDOFF_MS"] == "42000")
        #expect(loaded["RCU_LOCAL_BASE_URL"] == "http://127.0.0.1:11434/v1")

        #expect(Secrets.setting("RCU_PLANNER_MODEL", environment: [:], home: dir) == "from-toml-file")
        #expect(Secrets.setting("RCU_PLANNER_MODEL", environment: ["RCU_PLANNER_MODEL": "from-process-env"], home: dir) == "from-process-env")
    }

    // MARK: - Local OpenAI-compatible URL config without OPENROUTER_API_KEY

    @Test func localLoopbackBaseURLWorksWithoutOpenRouterKey() throws {
        let dir = NSTemporaryDirectory() + "rcu-local-url-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let cfgDir = dir + "/.config/ras-computer-use"
        try FileManager.default.createDirectory(atPath: cfgDir, withIntermediateDirectories: true)

        #expect(OpenRouterClient.isLoopback(URL(string: "http://127.0.0.1:11434/v1")!))
        #expect(OpenRouterClient.isLoopback(URL(string: "http://localhost:1234/v1")!))
        #expect(!OpenRouterClient.isLoopback(URL(string: "https://api.example.com/v1")!))

        // 1. Env var RCU_LOCAL_BASE_URL on loopback succeeds with no OPENROUTER_API_KEY.
        let clientEnv = try OpenRouterClient.fromEnvironment(
            environment: ["RCU_LOCAL_BASE_URL": "http://127.0.0.1:11434/v1"],
            home: dir,
            devRoot: nil
        )
        #expect(clientEnv.isLocalOpenAI)

        // 2. config.toml planner_base_url on localhost succeeds with no OPENROUTER_API_KEY.
        let toml = "planner_base_url = \"http://localhost:8080/v1\"\n"
        FileManager.default.createFile(atPath: cfgDir + "/config.toml", contents: Data(toml.utf8), attributes: [.posixPermissions: 0o600])
        let resolved = OpenRouterClient.resolveLocalBaseURL(environment: [:], home: dir)
        #expect(resolved?.absoluteString == "http://localhost:8080/v1")
        let clientToml = try OpenRouterClient.fromEnvironment(environment: [:], home: dir, devRoot: nil)
        #expect(clientToml.isLocalOpenAI)

        // 3. Non-loopback custom base URL still requires an API key.
        #expect(throws: ModelError.self) {
            _ = try OpenRouterClient.fromEnvironment(
                environment: ["RCU_LOCAL_BASE_URL": "https://remote.example.com/v1"],
                home: dir,
                devRoot: nil
            )
        }
    }
}
