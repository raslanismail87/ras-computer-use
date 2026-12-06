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
        let structured = !noStructured && mergedEnv["RCU_STRUCTURED"] != "0"

        let transport = StdioTransport()
        let boot = HotReload.consumeBootHandoff(environment: env)
        let pid = ProcessInfo.processInfo.processIdentifier
        if boot.reloaded {
            let slotLabel = PrivateCopy.currentSlotIndex.map { "slot-\($0)" } ?? "direct"
            serverLog("hot-reloaded (pid \(pid), \(slotLabel), restored \(boot.restoredApps) app(s))")
            if boot.toolsChanged {
                MCPServer.sendToolsListChanged(over: transport)
            }
        } else {
            serverLog("ready (pid \(pid))")
        }

        let server = MCPServer(
            backend: RCUBackend(),
            transport: transport,
            policy: HandOffPolicy(ceilingMs: HandOffPolicy.ceilingMs(environment: mergedEnv), graceMs: TaskEngine.budgetGraceMs),
            structured: structured,
            shutdownMs: Lifecycle.quiesceMs,
            onIdle: {
                await HotReload.attemptIfNeeded(transport: transport, environment: mergedEnv)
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
