import ArgumentParser
import Darwin
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

struct MCP: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "mcp", abstract: "Run as an MCP stdio server (used by Claude Code and Codex).")
    @Flag(name: .customLong("no-structured"), help: "Omit structuredContent when text already carries the result.") var noStructured = false

    func run() async throws {
        PrivateCopy.relaunch()
        Lifecycle.install()
        let env = ProcessInfo.processInfo.environment
        var combinedEnv = Secrets.loadConfig(environment: env)
        for (k, v) in env { combinedEnv[k] = v }
        let mergedEnv = combinedEnv
        let privacyCeiling = PrivacyPolicy.fromEnvironment(mergedEnv)
        Models.configure(ceiling: privacyCeiling)
        StageHub.shared.setDisclosure(privacyCeiling.disclosure)
        let structured = !noStructured && mergedEnv["RCU_STRUCTURED"] != "0"

        let transport = StdioTransport()
        let boot = HotReload.consumeBootHandoff(environment: env)
        let pid = ProcessInfo.processInfo.processIdentifier

        let kernelPref = mergedEnv["RCU_KERNEL"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "portable"
        let attentionCeiling = AttentionPolicy.fromEnvironment(mergedEnv)
        Models.configure(attention: attentionCeiling)
        let noRemoteImages = mergedEnv["RCU_NO_REMOTE_IMAGES"] == "1"
        let serverReq = PeerAuthenticator.serverCodeSigningRequirement(environment: mergedEnv)
        let backend: any ToolBackend
        let usingXPC: Bool
        if kernelPref != "portable", let serverReq,
           await XPCKernelBackend.probe(timeoutMs: 150, codeSigningRequirement: serverReq) {
            backend = XPCKernelBackend(
                codeSigningRequirement: serverReq,
                constraints: XPCConstraints(privacy: privacyCeiling, attention: attentionCeiling, noRemoteImages: noRemoteImages),
                readFile: Models.readFile
            )
            usingXPC = true
        } else {
            if kernelPref == "app" {
                if serverReq == nil {
                    serverLog("RCU.app XPC disabled: unsigned/ad-hoc build requires signing or RCU_ALLOW_ADHOC_IPC=1; falling back to portable backend")
                } else {
                    serverLog("RCU.app XPC service (\(RCUKernelConstants.machServiceName)) unreachable; falling back to portable backend")
                }
            }
            backend = RCUBackend()
            usingXPC = false
        }

        if boot.reloaded {
            let slotLabel = PrivateCopy.currentSlotIndex.map { "slot-\($0)" } ?? "direct"
            serverLog("hot-reloaded (pid \(pid), \(slotLabel), restored \(boot.restoredApps) app(s))")
            if boot.toolsChanged {
                MCPServer.sendToolsListChanged(over: transport)
            }
        } else {
            serverLog("ready (pid \(pid), backend \(usingXPC ? "RCU.app/xpc" : "portable"))")
        }

        let server = MCPServer(
            backend: backend,
            transport: transport,
            policy: HandOffPolicy(ceilingMs: HandOffPolicy.ceilingMs(environment: mergedEnv), graceMs: TaskEngine.budgetGraceMs),
            structured: structured,
            shutdownMs: Lifecycle.quiesceMs,
            onIdle: {
                if !usingXPC {
                    await HotReload.attemptIfNeeded(transport: transport, environment: mergedEnv)
                }
            }
        )
        if boot.reloaded {
            await server.warmUp()
        }
        let watcher = PrivateCopy.startSourceWatcher(environment: mergedEnv) {
            Task { await server.checkIdleNow() }
        }
        defer { watcher?.stop() }
        await server.run()
    }
}
