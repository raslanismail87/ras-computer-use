import Foundation
import RCUCore

/// Hierarchical per-client / per-session isolation table inside `RCU.app`.
/// Every logical session owns its own immutable `incarnation`, `ShownStates`, and `StrokeBank` (never leaked across
/// clients or reused after close) and runs under a dedicated `OperationRegistry` scope so disconnecting Client A
/// cancels ONLY Client A's subtree, never Client B's.
public final class SessionManager: @unchecked Sendable {
    public struct SessionInfo: Equatable, Sendable {
        public var clientId: String
        public var sessionId: String
        public var incarnation: UUID
        public var scope: String
        public var label: String
        public var privacy: PrivacyPolicy
        public var attention: AttentionPolicy
        public var noRemoteImages: Bool
        public var createdAt: Date
        public var lastActiveAt: Date
    }

    public final class Session: @unchecked Sendable {
        public let clientId: String
        public let sessionId: String
        public let incarnation: UUID
        public let scope: String
        public let label: String
        public let shown: TaskEngine.ShownStates
        public let strokes: StrokeBank
        public let vault: StructuralVault
        public let callerViews: CallerViewRegistry
        public let privacy: PrivacyPolicy
        public let attention: AttentionPolicy
        public let noRemoteImages: Bool
        public let createdAt: Date
        private let lock = NSLock()
        private var _lastActiveAt: Date
        private var _isClosed = false

        init(clientId: String, sessionId: String, label: String,
             privacy: PrivacyPolicy, attention: AttentionPolicy, noRemoteImages: Bool) {
            let inc = UUID()
            self.clientId = clientId
            self.sessionId = sessionId
            self.incarnation = inc
            self.scope = "client:\(clientId)::session:\(sessionId)::\(inc.uuidString.prefix(8).lowercased())"
            self.label = label
            self.shown = TaskEngine.ShownStates()
            self.strokes = StrokeBank()
            self.vault = StructuralVault()
            self.callerViews = CallerViewRegistry()
            self.privacy = privacy
            self.attention = attention
            self.noRemoteImages = noRemoteImages
            let now = Date()
            self.createdAt = now
            self._lastActiveAt = now
        }

        public var lastActiveAt: Date { lock.withLock { _lastActiveAt } }
        public var isClosed: Bool { lock.withLock { _isClosed } }
        public func touch() { lock.withLock { _lastActiveAt = Date() } }
        fileprivate func markClosed() { lock.withLock { _isClosed = true } }

        public var info: SessionInfo {
            SessionInfo(clientId: clientId, sessionId: sessionId, incarnation: incarnation, scope: scope, label: label,
                        privacy: privacy, attention: attention, noRemoteImages: noRemoteImages,
                        createdAt: createdAt, lastActiveAt: lastActiveAt)
        }
    }

    private struct Key: Hashable {
        let clientId: String
        let sessionId: String
    }

    private let lock = NSLock()
    private var sessions: [Key: Session] = [:]
    private var _onSessionClosed: (@Sendable (Session) -> Void)?
    private let registry: OperationRegistry
    public let ceilingPrivacy: PrivacyPolicy
    public let ceilingAttention: AttentionPolicy

    public init(registry: OperationRegistry = .shared,
                ceilingPrivacy: PrivacyPolicy = PrivacyPolicy.fromEnvironment(),
                ceilingAttention: AttentionPolicy = AttentionPolicy.fromEnvironment()) {
        self.registry = registry
        self.ceilingPrivacy = ceilingPrivacy
        self.ceilingAttention = ceilingAttention
    }

    public var onSessionClosed: (@Sendable (Session) -> Void)? {
        get { lock.withLock { _onSessionClosed } }
        set { lock.withLock { _onSessionClosed = newValue } }
    }

    public var sessionCount: Int { lock.withLock { sessions.count } }
    public var clientCount: Int { lock.withLock { Set(sessions.keys.map(\.clientId)).count } }

    public func listSessions() -> [SessionInfo] {
        lock.withLock { sessions.values.map(\.info).sorted { $0.createdAt < $1.createdAt } }
    }

    /// Returns the existing session for `(clientId, sessionId)` or creates an isolated new one constrained by the
    /// kernel's process-wide privacy and attention ceilings.
    public func session(clientId: String, sessionId: String, label: String? = nil,
                        privacy: PrivacyPolicy = .full, attention: AttentionPolicy = .backgroundFirst,
                        noRemoteImages: Bool = false) -> Session {
        let key = Key(clientId: clientId, sessionId: sessionId)
        let effectivePrivacy = ceilingPrivacy.mostRestrictive(with: privacy)
        let effectiveAttention = ceilingAttention.mostRestrictive(with: attention)
        let session = lock.withLock { () -> Session in
            if let existing = sessions[key] { return existing }
            let created = Session(clientId: clientId, sessionId: sessionId, label: label ?? clientId,
                                  privacy: effectivePrivacy, attention: effectiveAttention,
                                  noRemoteImages: noRemoteImages)
            sessions[key] = created
            return created
        }
        session.touch()
        return session
    }

    /// Cancels all operations in one logical session without affecting other sessions or clients.
    public func cancelSession(clientId: String, sessionId: String, reason: String = "session cancelled") -> Bool {
        let key = Key(clientId: clientId, sessionId: sessionId)
        guard let s = lock.withLock({ sessions[key] }) else { return false }
        registry.revoke(scope: s.scope, reason: reason)
        return true
    }

    /// Closes one logical session, permanently fencing its incarnation scope, revoking its operations, and dropping
    /// its isolated `ShownStates` & `StrokeBank`.
    @discardableResult
    public func closeSession(clientId: String, sessionId: String, reason: String = "session closed") -> Session? {
        let key = Key(clientId: clientId, sessionId: sessionId)
        let (removed, callback): (Session?, (@Sendable (Session) -> Void)?) = lock.withLock {
            (sessions.removeValue(forKey: key), _onSessionClosed)
        }
        guard let s = removed else { return nil }
        s.markClosed()
        s.vault.clear()
        s.callerViews.invalidateAll()
        registry.revoke(scope: s.scope, reason: reason, permanent: true)
        callback?(s)
        return s
    }

    /// Disconnects a client peer, permanently fencing and revoking ONLY that client's subtree.
    @discardableResult
    public func disconnectClient(_ clientId: String, reason: String = "client disconnected") -> [Session] {
        let (doomed, callback): ([Session], (@Sendable (Session) -> Void)?) = lock.withLock {
            let matching = sessions.filter { $0.key.clientId == clientId }
            for k in matching.keys { sessions.removeValue(forKey: k) }
            return (Array(matching.values), _onSessionClosed)
        }
        for s in doomed {
            s.markClosed()
            s.vault.clear()
            s.callerViews.invalidateAll()
            registry.revoke(scope: s.scope, reason: reason, permanent: true)
            callback?(s)
        }
        return doomed
    }

    /// Revokes every active session's operations (e.g. Stop All button or `Ctrl+Opt+Esc`) without poisoning the registry.
    public func stopAllSessions(reason: String) {
        let scopes = lock.withLock { sessions.values.map(\.scope) }
        for scope in scopes {
            registry.revoke(scope: scope, reason: reason)
        }
    }
}
