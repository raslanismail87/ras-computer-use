import Darwin
import Foundation
import Security

/// Authenticates incoming XPC peer connections by UID, audit session ID, and anchored `SecCode` code signature.
/// Never trusts a self-reported host string (such as `"Codex"` or `"Claude"`).
public enum PeerAuthenticator {
    public struct VerifiedPeer: Equatable, Sendable {
        public var pid: pid_t
        public var uid: uid_t
        public var auditSessionId: au_asid_t
        public var signingIdentifier: String?
        public var teamIdentifier: String?
        public var isAdHoc: Bool
        public var cdHash: String?

        public init(pid: pid_t, uid: uid_t, auditSessionId: au_asid_t,
                    signingIdentifier: String? = nil, teamIdentifier: String? = nil,
                    isAdHoc: Bool = false, cdHash: String? = nil) {
            self.pid = pid
            self.uid = uid
            self.auditSessionId = auditSessionId
            self.signingIdentifier = signingIdentifier
            self.teamIdentifier = teamIdentifier
            self.isAdHoc = isAdHoc
            self.cdHash = cdHash
        }
    }

    public enum Verdict: Equatable, Sendable {
        case allowed(VerifiedPeer)
        case denied(String)
    }

    public struct Policy: Sendable {
        public static let defaultAllowedIdentifiers: Set<String> = [
            "de.raslan.rcu.bridge",
            "de.raslan.rcu",
            "ras-computer-use.rcu",
        ]

        public var allowedTeamId: String?
        public var allowedIdentifiers: Set<String>
        public var allowAdHoc: Bool
        /// Pinned lowercase hex CDHashes (`codesign -dvv`) required when `allowAdHoc == true`.
        /// An ad-hoc signing identifier alone is self-asserted and never trusted without a pinned CDHash.
        public var allowedAdHocCDHashes: Set<String>
        public var failClosed: Bool

        public init(allowedTeamId: String? = nil,
                    allowedIdentifiers: Set<String> = Policy.defaultAllowedIdentifiers,
                    allowAdHoc: Bool = false,
                    allowedAdHocCDHashes: Set<String> = [],
                    failClosed: Bool = false) {
            self.allowedTeamId = allowedTeamId
            self.allowedIdentifiers = allowedIdentifiers
            self.allowAdHoc = allowAdHoc
            self.allowedAdHocCDHashes = Set(allowedAdHocCDHashes.map { $0.lowercased() }.filter(PeerAuthenticator.isValidCDHash))
            self.failClosed = failClosed
        }

        /// Derives the default policy from the running `RCU.app` process's own signature.
        /// Fails closed whenever the app's own signature cannot be inspected.
        /// When signed with an Apple Development / Developer ID team, requires the same team ID and an exact bridge
        /// identifier. Ad-hoc IPC is disabled by default and requires explicit `RCU_ALLOW_ADHOC_IPC=1` (and not
        /// `RCU_REQUIRE_SIGNED_IPC=1`) plus an exact allowed signing identifier.
        public static func matchingSelf(environment: [String: String] = ProcessInfo.processInfo.environment) -> Policy {
            guard let own = Self.inspectSelf() else {
                return Policy(allowedTeamId: nil, allowedIdentifiers: [], allowAdHoc: false, failClosed: true)
            }
            let requireSigned = environment["RCU_REQUIRE_SIGNED_IPC"] == "1"
            let allowAdHocOptIn = environment["RCU_ALLOW_ADHOC_IPC"] == "1"
            if let team = own.teamId, !team.isEmpty, !own.isAdHoc {
                guard PeerAuthenticator.isSafeTeamIdentifier(team) else {
                    return Policy(allowedTeamId: nil, allowedIdentifiers: [], allowAdHoc: false, failClosed: true)
                }
                return Policy(allowedTeamId: team, allowedIdentifiers: defaultAllowedIdentifiers, allowAdHoc: false)
            }
            let pinned = (environment["RCU_ADHOC_CLIENT_CDHASHES"] ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter(PeerAuthenticator.isValidCDHash)
            return Policy(
                allowedTeamId: nil,
                allowedIdentifiers: defaultAllowedIdentifiers,
                allowAdHoc: !requireSigned && allowAdHocOptIn && own.isAdHoc && own.teamId == nil && !pinned.isEmpty,
                allowedAdHocCDHashes: Set(pinned)
            )
        }

        fileprivate static func inspectSelf() -> (teamId: String?, isAdHoc: Bool, identifier: String?, cdHash: String?)? {
            var code: SecCode?
            guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
            return PeerAuthenticator.signingInfo(for: code)
        }
    }

    /// Returns the `NSXPCConnection.setCodeSigningRequirement(_:)` string a bridge client must enforce on the
    /// `de.raslan.rcu.xpc` Mach service, or `nil` when the process cannot authenticate the server (fail closed).
    /// For ad-hoc builds, `RCU_ALLOW_ADHOC_IPC=1` AND a pinned `RCU_ADHOC_SERVER_CDHASH` are both required because
    /// self-asserted signing identifiers do not authenticate an ad-hoc server.
    public static func serverCodeSigningRequirement(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        serverIdentifier: String = "de.raslan.rcu"
    ) -> String? {
        guard isSafeSigningIdentifier(serverIdentifier), let own = Policy.inspectSelf() else { return nil }
        if let team = own.teamId, !team.isEmpty, !own.isAdHoc {
            guard isSafeTeamIdentifier(team) else { return nil }
            return "identifier \"\(serverIdentifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        }
        let requireSigned = environment["RCU_REQUIRE_SIGNED_IPC"] == "1"
        let allowAdHocOptIn = environment["RCU_ALLOW_ADHOC_IPC"] == "1"
        guard !requireSigned && allowAdHocOptIn && own.isAdHoc,
              let rawHash = environment["RCU_ADHOC_SERVER_CDHASH"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              isValidCDHash(rawHash) else { return nil }
        return "identifier \"\(serverIdentifier)\" and cdhash H\"\(rawHash)\""
    }

    /// Evaluates an incoming `NSXPCConnection` against `policy`.
    public static func authenticate(_ connection: NSXPCConnection, policy: Policy) -> Verdict {
        guard !policy.failClosed else {
            return .denied("peer authenticator failed closed")
        }
        let ownUID = getuid()
        guard connection.effectiveUserIdentifier == ownUID else {
            return .denied("peer UID \(connection.effectiveUserIdentifier) does not match owner UID \(ownUID)")
        }
        guard let ownASID = currentAuditSessionId() else {
            return .denied("could not determine host audit session")
        }
        guard connection.auditSessionIdentifier == ownASID else {
            return .denied("peer audit session \(connection.auditSessionIdentifier) does not match host session \(ownASID)")
        }
        guard let tokenValue = connection.value(forKey: "auditToken") as? NSValue else {
            return .denied("peer connection missing audit token")
        }
        var token = audit_token_t()
        tokenValue.getValue(&token, size: MemoryLayout<audit_token_t>.size)
        let tokenData = Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)

        let attrs: CFDictionary = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        var guestCode: SecCode?
        let copyStatus = SecCodeCopyGuestWithAttributes(nil, attrs, [], &guestCode)
        guard copyStatus == errSecSuccess, let guestCode else {
            return .denied("SecCodeCopyGuestWithAttributes failed (\(copyStatus))")
        }
        let validStatus = SecCodeCheckValidity(guestCode, [], nil)
        guard validStatus == errSecSuccess else {
            return .denied("peer code signature invalid (\(validStatus))")
        }
        guard let info = signingInfo(for: guestCode) else {
            return .denied("could not inspect peer code signing information")
        }
        let peer = VerifiedPeer(
            pid: connection.processIdentifier,
            uid: connection.effectiveUserIdentifier,
            auditSessionId: connection.auditSessionIdentifier,
            signingIdentifier: info.identifier,
            teamIdentifier: info.teamId,
            isAdHoc: info.isAdHoc,
            cdHash: info.cdHash
        )
        let verdict = evaluate(peer: peer, policy: policy)
        guard case .allowed = verdict else { return verdict }

        // Enforce explicit SecRequirement via Security.framework (anchored team for signed, pinned cdhash for ad-hoc).
        let reqString: CFString
        if let requiredTeam = policy.allowedTeamId {
            guard isSafeTeamIdentifier(requiredTeam),
                  let id = peer.signingIdentifier, isSafeSigningIdentifier(id) else {
                return .denied("peer signing identity contains unsafe characters")
            }
            reqString = "identifier \"\(id)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(requiredTeam)\"" as CFString
        } else {
            guard let id = peer.signingIdentifier, isSafeSigningIdentifier(id),
                  let hash = peer.cdHash?.lowercased(), isValidCDHash(hash) else {
                return .denied("ad-hoc peer missing valid pinned CDHash")
            }
            reqString = "identifier \"\(id)\" and cdhash H\"\(hash)\"" as CFString
        }
        var req: SecRequirement?
        guard SecRequirementCreateWithString(reqString, [], &req) == errSecSuccess, let req else {
            return .denied("could not construct code-signing requirement")
        }
        let reqStatus = SecCodeCheckValidity(guestCode, [], req)
        guard reqStatus == errSecSuccess else {
            return .denied("peer failed code-signing requirement (\(reqStatus))")
        }
        return verdict
    }

    /// Pure policy check (unit-testable without live XPC).
    public static func evaluate(peer: VerifiedPeer, policy: Policy) -> Verdict {
        if policy.failClosed {
            return .denied("peer authenticator failed closed (own signature unavailable)")
        }
        if let requiredTeam = policy.allowedTeamId {
            guard !requiredTeam.isEmpty, isSafeTeamIdentifier(requiredTeam) else {
                return .denied("invalid required team identifier")
            }
            guard !peer.isAdHoc, peer.teamIdentifier == requiredTeam else {
                return .denied("peer team identifier '\(peer.teamIdentifier ?? "none")' does not match required team")
            }
            guard !policy.allowedIdentifiers.isEmpty,
                  let id = peer.signingIdentifier, !id.isEmpty,
                  policy.allowedIdentifiers.contains(id) else {
                return .denied("peer signing identifier '\(peer.signingIdentifier ?? "none")' is not authorized")
            }
            return .allowed(peer)
        }
        guard peer.isAdHoc else {
            return .denied("signed peer rejected without a trusted team identifier")
        }
        guard policy.allowAdHoc else {
            return .denied("ad-hoc signed peer rejected (sign with Apple Development or set RCU_ALLOW_ADHOC_IPC=1)")
        }
        guard !policy.allowedIdentifiers.isEmpty,
              let id = peer.signingIdentifier, !id.isEmpty,
              policy.allowedIdentifiers.contains(id) else {
            return .denied("ad-hoc peer signing identifier '\(peer.signingIdentifier ?? "none")' is not authorized")
        }
        guard !policy.allowedAdHocCDHashes.isEmpty,
              let hash = peer.cdHash?.lowercased(), isValidCDHash(hash),
              policy.allowedAdHocCDHashes.contains(hash) else {
            return .denied("ad-hoc peer CDHash is not pinned (set RCU_ADHOC_CLIENT_CDHASHES or sign with Apple Development)")
        }
        return .allowed(peer)
    }

    public static func currentAuditSessionId() -> au_asid_t? {
        var info = auditinfo_addr_t()
        guard getaudit_addr(&info, Int32(MemoryLayout<auditinfo_addr_t>.size)) == 0 else { return nil }
        return info.ai_asid
    }

    static func signingInfo(for code: SecCode) -> (teamId: String?, isAdHoc: Bool, identifier: String?, cdHash: String?)? {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            return nil
        }
        var cfInfo: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &cfInfo) == errSecSuccess,
              let dict = cfInfo as? [String: Any] else {
            return nil
        }
        let team = dict[kSecCodeInfoTeamIdentifier as String] as? String
        let flags = (dict[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        let isAdHoc = (flags & 0x0002) != 0 // kSecCodeSignatureAdhoc
        let identifier = dict[kSecCodeInfoIdentifier as String] as? String
        let uniqueData = dict[kSecCodeInfoUnique as String] as? Data
        let cdHash = uniqueData?.map { String(format: "%02x", $0) }.joined()
        return (team, isAdHoc, identifier, cdHash)
    }

    static func isValidCDHash(_ hex: String) -> Bool {
        guard hex.count == 40 || hex.count == 64 else { return false }
        return hex.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }
    }

    static func isSafeTeamIdentifier(_ team: String) -> Bool {
        !team.isEmpty && team.count <= 32 && team.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    }

    static func isSafeSigningIdentifier(_ id: String) -> Bool {
        guard !id.isEmpty && id.count <= 256 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        return id.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
