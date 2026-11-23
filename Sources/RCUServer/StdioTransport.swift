import Foundation

/// Newline-delimited JSON-RPC over stdin/stdout. Stdout carries protocol messages only; logs go to stderr.
public protocol MessageTransport: Sendable {
    func messages() -> AsyncStream<Data>
    func send(_ data: Data)
}

public final class StdioTransport: MessageTransport, @unchecked Sendable {
    private let writeLock = NSLock()
    private let input: FileHandle
    private let output: FileHandle

    public init(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) {
        self.input = input
        self.output = output
    }

    public func messages() -> AsyncStream<Data> {
        let input = self.input
        return AsyncStream { continuation in
            let thread = Thread {
                var buffer = Data()
                while true {
                    let chunk = input.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        let line = buffer[buffer.startIndex..<newline]
                        buffer.removeSubrange(buffer.startIndex...newline)
                        if !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) { continuation.yield(Data(line)) }
                    }
                }
                if !buffer.isEmpty { continuation.yield(buffer) }
                continuation.finish()
            }
            thread.name = "rcu.mcp.stdin"
            thread.start()
        }
    }

    public func send(_ data: Data) {
        var message = data
        message.append(0x0A)
        // A host that has gone away closes the pipe: the message is dropped, the server shuts down when stdin ends.
        writeLock.withLock { try? output.write(contentsOf: message) }
    }
}

/// Writes a line of diagnostics or progress to stderr (never stdout, which belongs to the protocol). A stream whose
/// reader has gone away drops the line: with SIGPIPE ignored that write fails, and the write that cannot throw would
/// end the process in the middle of a run.
public func diagnosticLine(_ line: String, to handle: FileHandle = .standardError) {
    try? handle.write(contentsOf: Data((line + "\n").utf8))
}

public func serverLog(_ message: String) { diagnosticLine("[rcu mcp] \(message)") }
