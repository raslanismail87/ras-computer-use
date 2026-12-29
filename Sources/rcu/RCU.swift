import ApplicationServices
import Darwin
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

@main
struct RCU {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args == ["mcp"] || args == ["mcp", "--no-structured"] || args == ["session"] else {
            if args == ["doctor"] {
                let checks = [("Accessibility",AXIsProcessTrusted()),("Screen recording",CGPreflightScreenCaptureAccess()),
                              ("Input monitoring",CGPreflightListenEventAccess()),("Post events",CGPreflightPostEventAccess())]
                for (name, ready) in checks { print("\(name)  \(ready ? "ready" : "missing")") }
                if checks.contains(where: { !$0.1 }) { exit(1) }
                return
            }
            print("rcu mcp      MCP stdio server\nrcu session  one JSON turn per line, wait for the reply\nrcu doctor   check macOS permissions")
            if !args.isEmpty && args != ["--help"] { exit(64) }
            return
        }
        PrivateCopy.relaunch()
        signal(SIGPIPE, SIG_IGN)
        let server = MCPServer(driver: MacDesktop(), policy: Secrets.policy(), session: args == ["session"]) { message in
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            guard var data = try? encoder.encode(message) else { return }
            data.append(10)
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
        let (lines, writer) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
            source.setEventHandler { Task { await server.shutdown(); exit(128 + number) } }
            source.resume()
            return source
        }
        defer { signals.forEach { $0.cancel() } }
        DispatchQueue.global(qos: .userInitiated).async {
            defer { writer.finish() }
            while let line = readLine() {
                if line.isEmpty { continue }
                if line.utf8.count > 1_048_576 { break }
                guard case .enqueued = writer.yield(Data(line.utf8)) else { break }
            }
        }
        for await line in lines { await server.handle(line) }
        await server.shutdown()
    }
}
