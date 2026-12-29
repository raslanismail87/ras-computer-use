import Foundation

struct BenchConfiguration: Codable {
    var header = "system cursor"
}

final class MCPClient: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible { var description: String }

    private let process = Process()
    private let input = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var nextId = 1

    init(rcu: String, log: URL) async throws {
        process.executableURL = URL(fileURLWithPath: rcu)
        process.arguments = ["mcp"]
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        FileManager.default.createFile(atPath: log.path, contents: nil)
        process.standardError = try FileHandle(forWritingTo: log)
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                self?.failAll("rcu mcp closed its output")
            } else {
                self?.take(data)
            }
        }
        try process.run()
        _ = try await request("initialize", ["protocolVersion": "2025-06-18", "capabilities": [String: Any](),
                                             "clientInfo": ["name": "rcu-bench", "version": "1"]], timeoutMs: 15_000)
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    /// Calls a tool; returns its structured content (or the text) and how long the call took.
    func call(_ tool: String, _ arguments: [String: Any], timeoutMs: Int) async throws -> (result: [String: Any], ms: Double) {
        let start = ProcessInfo.processInfo.systemUptime
        let data = try await request("tools/call", ["name": tool, "arguments": arguments], timeoutMs: timeoutMs)
        let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
        guard let message = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure(description: "unreadable answer") }
        if let error = message["error"] as? [String: Any] { throw Failure(description: "\(error["message"] ?? error)") }
        let result = message["result"] as? [String: Any] ?? [:]
        let text = (result["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
        var answer = result["structuredContent"] as? [String: Any] ?? [:]
        if !text.isEmpty { answer["summary"] = text }
        answer["isError"] = result["isError"] as? Bool == true || answer["isError"] as? Bool == true
        return (answer, ms)
    }

    func close() {
        try? input.fileHandleForWriting.close()
    }

    private func request(_ method: String, _ params: [String: Any], timeoutMs: Int) async throws -> Data {
        let id = lock.withLock { () -> Int in
            defer { nextId += 1 }
            return nextId
        }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { pending[id] = continuation }
            do {
                try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            } catch {
                resume(id, with: .failure(error))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) { [weak self] in
                self?.resume(id, with: .failure(Failure(description: "\(method) gave no answer within \(timeoutMs) ms")))
            }
        }
    }

    private func send(_ message: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: message)
        try input.fileHandleForWriting.write(contentsOf: data + Data([0x0A]))
    }

    private func take(_ data: Data) {
        var answers: [(Int, Data)] = []
        lock.withLock {
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                if let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = message["id"] as? Int {
                    answers.append((id, line))
                }
            }
        }
        for (id, line) in answers { resume(id, with: .success(line)) }
    }

    private func resume(_ id: Int, with result: Result<Data, Error>) {
        lock.withLock { pending.removeValue(forKey: id) }?.resume(with: result)
    }

    private func failAll(_ reason: String) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Data, Error>] in
            defer { pending.removeAll() }
            return Array(pending.values)
        }
        for c in waiting { c.resume(throwing: Failure(description: reason)) }
    }
}
