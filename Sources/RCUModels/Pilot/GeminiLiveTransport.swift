import Foundation

/// Minimal bidirectional WebSocket message abstraction for the Gemini 4 Live adapter (enables deterministic unit tests).
public enum WebSocketFrame: Equatable, Sendable {
    case text(String)
    case data(Data)
}

/// Abstract open WebSocket connection.
public protocol WebSocketConnection: Sendable {
    func send(_ frame: WebSocketFrame) async throws
    func receive() async throws -> WebSocketFrame
    func close(code: Int, reason: String?) async
}

/// Abstract WebSocket dialer.
public protocol WebSocketConnector: Sendable {
    func connect(url: URL) async throws -> any WebSocketConnection
}

/// Default `URLSessionWebSocketTask`-backed WebSocket connection.
public final class URLSessionWebSocketConnection: WebSocketConnection, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    public init(task: URLSessionWebSocketTask) {
        self.task = task
        self.task.maximumMessageSize = 16 * 1024 * 1024
        self.task.resume()
    }

    public func send(_ frame: WebSocketFrame) async throws {
        switch frame {
        case .text(let s):
            try await task.send(.string(s))
        case .data(let d):
            try await task.send(.data(d))
        }
    }

    public func receive() async throws -> WebSocketFrame {
        let msg = try await task.receive()
        switch msg {
        case .string(let s): return .text(s)
        case .data(let d): return .data(d)
        @unknown default: return .data(Data())
        }
    }

    public func close(code: Int, reason: String?) async {
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure
        task.cancel(with: closeCode, reason: reason?.data(using: .utf8))
    }
}

/// Default `URLSession`-backed WebSocket connector.
public final class URLSessionWebSocketConnector: WebSocketConnector, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.waitsForConnectivity = false
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            cfg.urlCache = nil
            self.session = URLSession(configuration: cfg)
        }
    }

    public func connect(url: URL) async throws -> any WebSocketConnection {
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        let task = session.webSocketTask(with: req)
        return URLSessionWebSocketConnection(task: task)
    }
}
