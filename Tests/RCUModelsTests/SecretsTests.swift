import Foundation
import Testing
@testable import RCUModels
@testable import RCUCore

@Suite(.serialized) struct SecretsTests {
    let dir: String

    init() throws {
        dir = NSTemporaryDirectory() + "rcu-secrets-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    func write(_ name: String, _ content: String, mode: Int = 0o600) -> String {
        let path = dir + "/" + name
        FileManager.default.createFile(atPath: path, contents: Data(content.utf8), attributes: [.posixPermissions: mode])
        return path
    }

    @Test func environmentWinsOverFiles() {
        let project = dir + "/proj"
        try? FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        _ = write("proj/.env", "OPENROUTER_API_KEY=from-project\n")
        let r = Secrets.resolve(environment: ["OPENROUTER_API_KEY": "from-env", "CLAUDE_PROJECT_DIR": project], home: dir, devRoot: nil)
        #expect(r.key == "from-env" && r.source == "environment")
    }

    @Test func resolutionOrderOfFiles() throws {
        let explicit = write("explicit.env", "OPENROUTER_API_KEY=explicit\n")
        try FileManager.default.createDirectory(atPath: dir + "/.config/ras-computer-use", withIntermediateDirectories: true)
        _ = write(".config/ras-computer-use/.env", "export OPENROUTER_API_KEY=\"user\"\n")
        try FileManager.default.createDirectory(atPath: dir + "/ras-computer-use-data", withIntermediateDirectories: true)
        _ = write("ras-computer-use-data/.env", "OPENROUTER_API_KEY=plugin-data\n")
        try FileManager.default.createDirectory(atPath: dir + "/proj", withIntermediateDirectories: true)
        _ = write("proj/.env", "# comment\nOTHER=1\nOPENROUTER_API_KEY='project' # trailing\n")
        let env = ["RCU_ENV_FILE": explicit, "CLAUDE_PLUGIN_DATA": dir + "/ras-computer-use-data", "CLAUDE_PROJECT_DIR": dir + "/proj"]
        #expect(Secrets.resolve(environment: env, home: dir, devRoot: nil).key == "explicit")
        var e2 = env; e2["RCU_ENV_FILE"] = nil
        #expect(Secrets.resolve(environment: e2, home: dir, devRoot: nil).key == "user")
        try FileManager.default.removeItem(atPath: dir + "/.config/ras-computer-use/.env")
        #expect(Secrets.resolve(environment: e2, home: dir, devRoot: nil).key == "plugin-data")
        try FileManager.default.removeItem(atPath: dir + "/ras-computer-use-data/.env")
        #expect(Secrets.resolve(environment: e2, home: dir, devRoot: nil).key == "project")
        var foreign = e2
        foreign["CLAUDE_PLUGIN_DATA"] = dir + "/other-plugin"
        try FileManager.default.createDirectory(atPath: dir + "/other-plugin", withIntermediateDirectories: true)
        _ = write("other-plugin/.env", "OPENROUTER_API_KEY=foreign\n")
        #expect(Secrets.resolve(environment: foreign, home: dir, devRoot: nil).key == "project")
    }

    @Test func unsafeFilesAreSkippedWithWarning() throws {
        try FileManager.default.createDirectory(atPath: dir + "/proj", withIntermediateDirectories: true)
        _ = write("proj/.env", "OPENROUTER_API_KEY=leaky\n", mode: 0o644)
        let real = write("real.env", "OPENROUTER_API_KEY=linked\n")
        try FileManager.default.createDirectory(atPath: dir + "/ras-computer-use", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: dir + "/ras-computer-use/.env", withDestinationPath: real)
        let r = Secrets.resolve(environment: ["CLAUDE_PROJECT_DIR": dir + "/proj", "PLUGIN_DATA": dir + "/ras-computer-use"], home: dir, devRoot: nil)
        #expect(r.key == nil)
        #expect(r.warnings.contains { $0.contains("symlink") })
        #expect(r.warnings.contains { $0.contains("group or others") })
        #expect(!r.warnings.joined().contains("leaky") && !r.warnings.joined().contains("linked"))
    }

    @Test func missingKeyListsSearchedLocations() {
        let r = Secrets.resolve(environment: [:], home: dir, devRoot: nil)
        #expect(r.key == nil)
        #expect(r.searched.contains("$OPENROUTER_API_KEY"))
        #expect(r.searched.contains { $0.hasSuffix("/.config/ras-computer-use/.env") })
        #expect(ModelError.keyMissing(r.searched).description.contains("searched"))
    }

    @Test func installUserEnvWritesOwnerOnlyFile() throws {
        let src = write("src.env", "OPENROUTER_API_KEY=sk-or-v1-TESTONLY0000000000000001\n")
        let dest = try Secrets.installUserEnv(from: src, environment: [:], home: dir)
        let attrs = try FileManager.default.attributesOfItem(atPath: dest)
        #expect((attrs[.posixPermissions] as? Int) == 0o600)
        #expect(Secrets.resolve(environment: [:], home: dir, devRoot: nil).key == "sk-or-v1-TESTONLY0000000000000001")
    }

    @Test func inceptionEnvironmentWinsAndIsIndependentFromOpenRouter() {
        let explicit = write("inception.env", "INCEPTION_API_KEY=from-file\n")
        let environment = ["INCEPTION_API_KEY": " from-env\n", "OPENROUTER_API_KEY": "router-key", "RCU_INCEPTION_ENV_FILE": explicit]
        let resolution = Secrets.resolveInception(environment: environment, home: dir, devRoot: nil)
        #expect(resolution.key == "from-env")
        #expect(resolution.source == "environment")
        #expect(resolution.searched == ["$INCEPTION_API_KEY"])
        #expect(Secrets.resolve(environment: environment, home: dir, devRoot: nil).key == "router-key")
    }

    @Test func inceptionResolutionPrecedenceRespectsXDGAndEligiblePluginData() throws {
        let names = ["explicit.env", "config/ras-computer-use/.env.inception", "ras-computer-use-data/.env.inception",
                     "ras-computer-use-claude/.env.inception", "project/.env.inception", "dev/.env.inception"]
        for name in names {
            try FileManager.default.createDirectory(atPath: ((dir + "/" + name) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            _ = write(name, "export INCEPTION_API_KEY='\(name)' # trailing\n")
        }
        let environment = ["INCEPTION_API_KEY": " \n", "RCU_INCEPTION_ENV_FILE": dir + "/explicit.env",
                           "XDG_CONFIG_HOME": dir + "/config", "PLUGIN_DATA": dir + "/ras-computer-use-data",
                           "CLAUDE_PLUGIN_DATA": dir + "/ras-computer-use-claude", "CLAUDE_PROJECT_DIR": dir + "/project"]
        #expect(Secrets.userInceptionEnvPath(environment: environment, home: dir) == dir + "/config/ras-computer-use/.env.inception")
        for name in names {
            let resolution = Secrets.resolveInception(environment: environment, home: dir, devRoot: dir + "/dev")
            #expect(resolution.key == name)
            #expect(resolution.source == dir + "/" + name)
            try FileManager.default.removeItem(atPath: dir + "/" + name)
        }
        try FileManager.default.createDirectory(atPath: dir + "/other-plugin", withIntermediateDirectories: true)
        _ = write("other-plugin/.env.inception", "INCEPTION_API_KEY=foreign\n")
        #expect(Secrets.resolveInception(environment: ["PLUGIN_DATA": dir + "/other-plugin"], home: dir, devRoot: nil).key == nil)
    }

    @Test func inceptionUnsafeFilesAreSkippedWithSafeFallback() throws {
        let explicit = write("explicit.env", "INCEPTION_API_KEY=leaky\n", mode: 0o644)
        let real = write("real.env", "INCEPTION_API_KEY=linked\n")
        try FileManager.default.createDirectory(atPath: dir + "/.config/ras-computer-use", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: Secrets.userInceptionEnvPath(environment: [:], home: dir), withDestinationPath: real)
        try FileManager.default.createDirectory(atPath: dir + "/ras-computer-use-data/.env.inception", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: dir + "/project", withIntermediateDirectories: true)
        _ = write("project/.env.inception", "INCEPTION_API_KEY=safe\n")
        let resolution = Secrets.resolveInception(environment: ["RCU_INCEPTION_ENV_FILE": explicit, "PLUGIN_DATA": dir + "/ras-computer-use-data",
                                                               "CLAUDE_PROJECT_DIR": dir + "/project"], home: dir, devRoot: nil)
        #expect(resolution.key == "safe")
        #expect(resolution.warnings.contains { $0.contains("group or others") })
        #expect(resolution.warnings.contains { $0.contains("symlink") })
        #expect(resolution.warnings.contains { $0.contains("not a regular file") })
        #expect(!resolution.warnings.joined().contains("leaky") && !resolution.warnings.joined().contains("linked"))
    }

    @Test func inceptionMissingKeyDoesNotReadOpenRouterFiles() {
        let routerFile = write("router.env", "INCEPTION_API_KEY=wrong-file\n")
        _ = write(".env", "INCEPTION_API_KEY=wrong-file\n")
        let resolution = Secrets.resolveInception(environment: ["OPENROUTER_API_KEY": "router-key", "RCU_ENV_FILE": routerFile], home: dir, devRoot: dir)
        #expect(resolution.key == nil)
        #expect(resolution.searched == ["$INCEPTION_API_KEY", dir + "/.config/ras-computer-use/.env.inception", dir + "/.env.inception"])
        #expect(resolution.warnings.isEmpty)
    }

    @Test func redactionRemovesKeys() {
        let key = "sk-or-v1-TESTONLY0000000000000002"
        let text = "Authorization: Bearer \(key) failed"
        #expect(!Secrets.redact(text, key: key).contains(key))
        #expect(!Secrets.redact("token sk-or-v1-zzzzzzzzzzzz here", key: nil).contains("zzzzzzzzzzzz"))
        #expect(Secrets.redact("token sk_0123456789abcdef here", key: nil) == "token ‹redacted› here")
    }
}
