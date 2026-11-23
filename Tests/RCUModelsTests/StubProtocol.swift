import Foundation
import Synchronization

/// URLProtocol stub returning queued responses; records every request.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    enum Reply { case http(Int, String), httpHeaders(Int, String, [String: String]), failure(URLError.Code), pending, delayed(Double, Int, String) }
    nonisolated(unsafe) static var replies: [Reply] = []
    /// Replies for one host, used before the shared queue (to model a slow primary beside a quick direct provider).
    nonisolated(unsafe) static var hostReplies: [String: [Reply]] = [:]
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var onRequest: (@Sendable () -> Void)?
    static let lock = NSLock()

    static func reset(_ r: [Reply], hosts: [String: [Reply]] = [:], onRequest: (@Sendable () -> Void)? = nil) {
        lock.withLock { replies = r; hostReplies = hosts; requests = []; self.onRequest = onRequest }
    }
    static var count: Int { lock.withLock { requests.count } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (reply, notify): (Reply, (@Sendable () -> Void)?) = Self.lock.withLock {
            Self.requests.append(request)
            let host = request.url?.host ?? ""
            let reply: Reply
            if var queue = Self.hostReplies[host], !queue.isEmpty {
                reply = queue.count == 1 ? queue[0] : queue.removeFirst()
                Self.hostReplies[host] = queue
            } else {
                reply = Self.replies.isEmpty ? .http(500, "{}") : Self.replies.removeFirst()
            }
            return (reply, Self.onRequest)
        }
        notify?()
        switch reply {
        case .http(let status, let body):
            respond(status, body, [:])
        case .httpHeaders(let status, let body, let headers):
            respond(status, body, headers)
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .pending:
            break
        case .delayed(let ms, let status, let body):
            DispatchQueue.global().asyncAfter(deadline: .now() + ms / 1000) { [self] in
                guard !stopped.withLock({ $0 }) else { return }
                respond(status, body, [:])
            }
        }
    }

    private let stopped = Mutex(false)

    private func respond(_ status: Int, _ body: String, _ headers: [String: String]) {
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/2",
                                   headerFields: ["Content-Type": "application/json"].merging(headers) { _, h in h })!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { stopped.withLock { $0 = true } }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: config)
    }
}
