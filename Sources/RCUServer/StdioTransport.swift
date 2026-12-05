import Darwin
import Foundation

/// Newline-delimited JSON-RPC over stdin/stdout. Stdout carries protocol messages only; logs go to stderr.
public protocol MessageTransport: Sendable {
    func messages() -> AsyncStream<Data>
    func send(_ data: Data)
}

public final class StdioTransport: MessageTransport, @unchecked Sendable {
    public enum PauseResult: Sendable, Equatable {
        /// The stdin reader is parked with no unread userspace or kernel bytes; safe to `execv`.
        case paused
        /// Unread bytes or pipelined messages are waiting (or stdin reached EOF); abort reload and keep serving.
        case hasBufferedData
    }

    private enum ReaderState {
        case notStarted
        case running
        case pausing
        case paused
        case finished
    }

    private let writeLock = NSLock()
    private let input: FileHandle
    private let output: FileHandle
    private let inputFD: Int32
    private let ctrlReadFD: Int32
    private let ctrlWriteFD: Int32

    private let condition = NSCondition()
    private var state: ReaderState = .notStarted
    private var readerStarted = false
    private var buffer = Data()
    private var pendingMessages: [Data] = []
    private var messageWaiter: CheckedContinuation<Data?, Never>?
    private var trackDelivery = false
    private var inFlightDelivery = 0

    public init(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) {
        self.input = input
        self.output = output
        self.inputFD = input.fileDescriptor

        var fds: [Int32] = [-1, -1]
        if pipe(&fds) == 0 {
            _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
            let readFlags = fcntl(fds[0], F_GETFL)
            if readFlags >= 0 { _ = fcntl(fds[0], F_SETFL, readFlags | O_NONBLOCK) }
            let writeFlags = fcntl(fds[1], F_GETFL)
            if writeFlags >= 0 { _ = fcntl(fds[1], F_SETFL, writeFlags | O_NONBLOCK) }
            self.ctrlReadFD = fds[0]
            self.ctrlWriteFD = fds[1]
        } else {
            self.ctrlReadFD = -1
            self.ctrlWriteFD = -1
        }
    }

    deinit {
        if ctrlReadFD >= 0 { close(ctrlReadFD) }
        if ctrlWriteFD >= 0 { close(ctrlWriteFD) }
    }

    public func messages() -> AsyncStream<Data> {
        startReaderIfNeeded()
        return AsyncStream(unfolding: {
            await self.nextMessage()
        })
    }

    /// Attempts to park the stdin reader cleanly before hot-reload `execv`.
    /// Returns `.hasBufferedData` if any unread bytes exist in userspace buffers, queued lines, or the kernel pipe
    /// (or if stdin already reached EOF), ensuring zero pipelined JSON-RPC requests are ever dropped.
    public func pauseIfEmpty() -> PauseResult {
        condition.lock()
        defer { condition.unlock() }

        while state == .pausing {
            condition.wait()
        }

        if state == .finished { return .hasBufferedData }
        if hasUserspaceBufferedDataLocked() { return .hasBufferedData }

        switch state {
        case .paused:
            return hasImmediateStdinActivity() ? .hasBufferedData : .paused
        case .notStarted:
            if hasImmediateStdinActivity() { return .hasBufferedData }
            state = .paused
            return .paused
        case .running:
            guard ctrlReadFD >= 0 && ctrlWriteFD >= 0 else { return .hasBufferedData }
            state = .pausing
            wakeControlPipe()
            while state == .pausing {
                condition.wait()
            }
            return state == .paused ? .paused : .hasBufferedData
        case .pausing, .finished:
            return .hasBufferedData
        }
    }

    /// Resumes the stdin reader after an aborted hot-reload attempt. Safe to call repeatedly.
    public func resume() {
        condition.lock()
        if state == .paused {
            state = readerStarted ? .running : .notStarted
            condition.broadcast()
        }
        condition.unlock()
    }

    func enableDeliveryTracking() {
        condition.lock()
        trackDelivery = true
        condition.unlock()
    }

    func acknowledgeDelivery() {
        condition.lock()
        if inFlightDelivery > 0 { inFlightDelivery -= 1 }
        condition.unlock()
    }

    private func startReaderIfNeeded() {
        let shouldStart: Bool = condition.lockAndRun {
            guard !readerStarted else { return false }
            readerStarted = true
            if state == .notStarted { state = .running }
            return true
        }
        guard shouldStart else { return }
        let thread = Thread { [self] in
            self.readLoop()
        }
        thread.name = "rcu.mcp.stdin"
        thread.start()
    }

    private func nextMessage() async -> Data? {
        await withCheckedContinuation { continuation in
            condition.lock()
            if !pendingMessages.isEmpty {
                let message = pendingMessages.removeFirst()
                if trackDelivery { inFlightDelivery += 1 }
                condition.unlock()
                continuation.resume(returning: message)
                return
            }
            if state == .finished {
                condition.unlock()
                continuation.resume(returning: nil)
                return
            }
            messageWaiter = continuation
            condition.unlock()
        }
    }

    private func readLoop() {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            condition.lock()
            while state == .paused {
                condition.wait()
            }
            if state == .pausing {
                drainControlPipe()
                if hasUserspaceBufferedDataLocked() || hasImmediateStdinActivity() {
                    state = .running
                    condition.broadcast()
                    condition.unlock()
                } else {
                    state = .paused
                    condition.broadcast()
                    while state == .paused {
                        condition.wait()
                    }
                    condition.unlock()
                    continue
                }
            } else {
                condition.unlock()
            }

            var pfds = [
                pollfd(fd: inputFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: ctrlReadFD, events: Int16(POLLIN), revents: 0),
            ]
            let nfds: nfds_t = ctrlReadFD >= 0 ? 2 : 1
            let rc = Darwin.poll(&pfds, nfds, -1)
            if rc < 0 {
                if errno == EINTR { continue }
                break
            }
            if rc == 0 { continue }

            if nfds == 2 && (pfds[1].revents & Int16(POLLIN)) != 0 {
                drainControlPipe()
            }

            let stdinEvents = pfds[0].revents
            if (stdinEvents & Int16(POLLIN)) != 0 {
                let n = Darwin.read(inputFD, &chunk, chunk.count)
                if n > 0 {
                    ingestChunk(chunk, count: n)
                    continue
                }
                if n == 0 { break }
                if errno == EINTR || errno == EAGAIN { continue }
                break
            }
            if (stdinEvents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                break
            }
        }
        finishReading()
    }

    private func ingestChunk(_ chunk: [UInt8], count: Int) {
        var toDeliver: [(CheckedContinuation<Data?, Never>, Data)] = []
        condition.lock()
        buffer.append(contentsOf: chunk[0..<count])
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) {
                let data = Data(line)
                if let waiter = messageWaiter {
                    messageWaiter = nil
                    if trackDelivery { inFlightDelivery += 1 }
                    toDeliver.append((waiter, data))
                } else {
                    pendingMessages.append(data)
                }
            }
        }
        condition.unlock()
        for (waiter, data) in toDeliver {
            waiter.resume(returning: data)
        }
    }

    private func finishReading() {
        var resumeAction: (CheckedContinuation<Data?, Never>, Data?)?
        condition.lock()
        if !buffer.isEmpty {
            let remaining = buffer
            buffer.removeAll(keepingCapacity: false)
            if !remaining.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) {
                pendingMessages.append(remaining)
            }
        }
        state = .finished
        if let waiter = messageWaiter {
            messageWaiter = nil
            if !pendingMessages.isEmpty {
                let message = pendingMessages.removeFirst()
                if trackDelivery { inFlightDelivery += 1 }
                resumeAction = (waiter, message)
            } else {
                resumeAction = (waiter, nil)
            }
        }
        condition.broadcast()
        condition.unlock()
        if let (waiter, value) = resumeAction {
            waiter.resume(returning: value)
        }
    }

    private func hasUserspaceBufferedDataLocked() -> Bool {
        !buffer.isEmpty || !pendingMessages.isEmpty || (trackDelivery && inFlightDelivery > 0)
    }

    private func hasImmediateStdinActivity() -> Bool {
        var pfd = pollfd(fd: inputFD, events: Int16(POLLIN), revents: 0)
        while true {
            let rc = Darwin.poll(&pfd, 1, 0)
            if rc < 0 {
                if errno == EINTR { continue }
                return true
            }
            if rc == 0 { return false }
            return (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0
        }
    }

    private func wakeControlPipe() {
        guard ctrlWriteFD >= 0 else { return }
        var byte: UInt8 = 1
        _ = Darwin.write(ctrlWriteFD, &byte, 1)
    }

    private func drainControlPipe() {
        guard ctrlReadFD >= 0 else { return }
        var scratch = [UInt8](repeating: 0, count: 64)
        while Darwin.read(ctrlReadFD, &scratch, scratch.count) > 0 {}
    }

    public func send(_ data: Data) {
        var message = data
        message.append(0x0A)
        // A host that has gone away closes the pipe: the message is dropped, the server shuts down when stdin ends.
        writeLock.withLock { try? output.write(contentsOf: message) }
    }
}

private extension NSCondition {
    func lockAndRun<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

/// Writes a line of diagnostics or progress to stderr (never stdout, which belongs to the protocol). A stream whose
/// reader has gone away drops the line: with SIGPIPE ignored that write fails, and the write that cannot throw would
/// end the process in the middle of a run.
public func diagnosticLine(_ line: String, to handle: FileHandle = .standardError) {
    try? handle.write(contentsOf: Data((line + "\n").utf8))
}

public func serverLog(_ message: String) { diagnosticLine("[rcu mcp] \(message)") }
