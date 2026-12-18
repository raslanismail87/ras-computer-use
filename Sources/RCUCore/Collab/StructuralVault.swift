import Foundation

/// Non-sensitive metadata describing an opaque handle stored inside `StructuralVault`.
/// Never contains the underlying raw text or table contents.
public struct StructuralHandle: Equatable, Hashable, Codable, Sendable {
    public enum Kind: String, Equatable, Hashable, Codable, Sendable {
        case value
        case table
    }

    public var kind: Kind
    /// Opaque session-scoped handle string, e.g. `$val1` or `$table2`.
    public var token: String
    /// Content/source fingerprint used to bind disclosure budgets to the underlying data source (blocking alias bypass).
    public var sourceFingerprint: String
    /// Bundle IDs permitted to receive the dereferenced payload (empty = denied everywhere unless overridden).
    public var permittedBundleIds: Set<String>
    public var allowNetworkDestinations: Bool
    public var byteLength: Int
    public var rowCount: Int?
    public var columnCount: Int?

    public init(kind: Kind, token: String, sourceFingerprint: String,
                permittedBundleIds: Set<String>, allowNetworkDestinations: Bool,
                byteLength: Int, rowCount: Int? = nil, columnCount: Int? = nil) {
        self.kind = kind
        self.token = token
        self.sourceFingerprint = sourceFingerprint
        self.permittedBundleIds = permittedBundleIds
        self.allowNetworkDestinations = allowNetworkDestinations
        self.byteLength = byteLength
        self.rowCount = rowCount
        self.columnCount = columnCount
    }
}

/// Target surface where a caller asks to materialize an opaque `StructuralHandle`.
public struct DestinationContext: Equatable, Sendable {
    private static let networkBundleHints = [
        "safari", "chrome", "firefox", "arc", "brave", "edge", "mail", "outlook",
        "messages", "slack", "discord", "telegram", "whatsapp", "teams", "zoom",
    ]
    private static let networkLabelHints = [
        "url", "address", "search web", "to:", "cc:", "bcc:", "recipient", "send message",
    ]

    public var bundleId: String?
    public var role: String?
    public var label: String?
    public var isNetworkFacing: Bool

    public init(bundleId: String?, role: String? = nil, label: String? = nil, isNetworkFacing: Bool? = nil) {
        self.bundleId = bundleId
        self.role = role
        self.label = label
        // Caller-supplied `isNetworkFacing` may tighten a destination to network-facing, never weaken a recognized one (R2-37).
        let detected = Self.looksNetworkFacing(bundleId: bundleId, role: role, label: label)
        self.isNetworkFacing = detected || (isNetworkFacing ?? false)
    }

    public static func looksNetworkFacing(bundleId: String?, role: String?, label: String?) -> Bool {
        if let role, role == "AXWebArea" { return true }
        if let bid = bundleId?.lowercased(), networkBundleHints.contains(where: bid.contains) { return true }
        if let lbl = label?.lowercased(), networkLabelHints.contains(where: lbl.contains) { return true }
        return false
    }
}

public enum StructuralError: Error, Equatable, Sendable, CustomStringConvertible {
    case unknownHandle(String)
    case destinationDenied(handle: String, reason: String)
    case disclosureBudgetExceeded(handle: String, limit: Int)

    public var description: String {
        switch self {
        case .unknownHandle(let h): return "unknown structural handle \(h)"
        case .destinationDenied(let h, let r): return "structural handle \(h) blocked at destination: \(r)"
        case .disclosureBudgetExceeded(let h, let n): return "disclosure budget (\(n)) exhausted for underlying source of \(h)"
        }
    }
}

/// Session-scoped vault for `DisclosurePolicy.structural` mode (master plan §7.4).
/// Replaces raw UI text/tables with opaque `$val#` / `$table#` handles, binds disclosure budgets to the underlying
/// data source fingerprint (preventing alias bypass), enforces destination guards (blocking exfiltration to
/// unauthorized apps or network-facing fields), and redacts vaulted strings from outbound channels.
public final class StructuralVault: @unchecked Sendable {
    private struct Entry {
        var handle: StructuralHandle
        var rawValue: String
    }

    private let lock = NSLock()
    private var nextValueIndex = 1
    private var nextTableIndex = 1
    private var entries: [String: Entry] = [:]
    /// Counts dereferences keyed by `sourceFingerprint` so multiple alias handles share one budget.
    private var sourceUses: [String: Int] = [:]
    public let defaultBudgetPerSource: Int

    public init(defaultBudgetPerSource: Int = 3) {
        self.defaultBudgetPerSource = max(0, defaultBudgetPerSource)
    }

    @discardableResult
    public func sealValue(_ raw: String, sourceTag: String = "",
                          permittedBundleIds: Set<String>,
                          allowNetworkDestinations: Bool = false) -> StructuralHandle {
        seal(raw, kind: .value, rows: nil, columns: nil, sourceTag: sourceTag,
             permittedBundleIds: permittedBundleIds, allowNetworkDestinations: allowNetworkDestinations)
    }

    @discardableResult
    public func sealTable(_ raw: String, rows: Int, columns: Int, sourceTag: String = "",
                          permittedBundleIds: Set<String>,
                          allowNetworkDestinations: Bool = false) -> StructuralHandle {
        seal(raw, kind: .table, rows: max(0, rows), columns: max(0, columns), sourceTag: sourceTag,
             permittedBundleIds: permittedBundleIds, allowNetworkDestinations: allowNetworkDestinations)
    }

    private func seal(_ raw: String, kind: StructuralHandle.Kind, rows: Int?, columns: Int?,
                      sourceTag: String, permittedBundleIds: Set<String>,
                      allowNetworkDestinations: Bool) -> StructuralHandle {
        // Fingerprint the raw secret alone so caller-supplied sourceTag aliases cannot reset the disclosure budget (P2-13).
        let fingerprint = ProcedureEligibility.sha256Hex("raw:\(raw)")
        return lock.withLock {
            let token: String
            switch kind {
            case .value:
                token = "$val\(nextValueIndex)"
                nextValueIndex += 1
            case .table:
                token = "$table\(nextTableIndex)"
                nextTableIndex += 1
            }
            let handle = StructuralHandle(
                kind: kind, token: token, sourceFingerprint: fingerprint,
                permittedBundleIds: permittedBundleIds,
                allowNetworkDestinations: allowNetworkDestinations,
                byteLength: raw.utf8.count, rowCount: rows, columnCount: columns
            )
            entries[token] = Entry(handle: handle, rawValue: raw)
            return handle
        }
    }

    public func metadata(for token: String) -> StructuralHandle? {
        lock.withLock { entries[token]?.handle }
    }

    public func remainingBudget(forSourceFingerprint fingerprint: String) -> Int {
        lock.withLock { max(0, defaultBudgetPerSource - (sourceUses[fingerprint] ?? 0)) }
    }

    /// Resolves `token` strictly if `destination` is permitted and the underlying source's disclosure budget remains.
    public func resolve(_ token: String, for destination: DestinationContext) -> Result<String, StructuralError> {
        lock.withLock {
            guard let entry = entries[token] else { return .failure(.unknownHandle(token)) }
            let h = entry.handle
            // Recompute network classification on every resolve so post-init mutation of `DestinationContext`
            // fields cannot weaken a network-facing destination (R3-26).
            let isNetwork = destination.isNetworkFacing
                || DestinationContext.looksNetworkFacing(bundleId: destination.bundleId,
                                                         role: destination.role,
                                                         label: destination.label)
            if isNetwork && !h.allowNetworkDestinations {
                return .failure(.destinationDenied(handle: token, reason: "network-facing destination is not permitted"))
            }
            guard !h.permittedBundleIds.isEmpty else {
                return .failure(.destinationDenied(handle: token, reason: "no permitted destination bundles configured"))
            }
            guard let bid = destination.bundleId, !bid.isEmpty else {
                return .failure(.destinationDenied(handle: token, reason: "destination bundle id is unknown"))
            }
            guard h.permittedBundleIds.contains(bid) else {
                return .failure(.destinationDenied(handle: token, reason: "bundle '\(bid)' is not in permitted destinations"))
            }
            let used = sourceUses[h.sourceFingerprint] ?? 0
            guard used < defaultBudgetPerSource else {
                return .failure(.disclosureBudgetExceeded(handle: token, limit: defaultBudgetPerSource))
            }
            sourceUses[h.sourceFingerprint] = used + 1
            return .success(entry.rawValue)
        }
    }

    /// Replaces every non-empty vaulted raw value appearing in `text` (longest first) with its opaque handle token.
    /// Ensures zero seeded private strings leak through outbound observations, errors, or stage badges.
    public func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let pairs: [(raw: String, token: String)] = lock.withLock {
            entries.values
                .filter { !$0.rawValue.isEmpty }
                .map { ($0.rawValue, $0.handle.token) }
                .sorted { lhs, rhs in
                    if lhs.raw.count != rhs.raw.count { return lhs.raw.count > rhs.raw.count }
                    return lhs.token < rhs.token
                }
        }
        // Single-pass non-recursive replacement over the original string so sealing e.g. `"1"` cannot rewrite `"$val1"`.
        guard !pairs.isEmpty else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var cursor = text.startIndex
        while cursor < text.endIndex {
            var matched: (raw: String, token: String)?
            for pair in pairs where text[cursor...].hasPrefix(pair.raw) {
                matched = pair
                break
            }
            if let matched {
                out.append(matched.token)
                cursor = text.index(cursor, offsetBy: matched.raw.count)
            } else {
                out.append(text[cursor])
                cursor = text.index(after: cursor)
            }
        }
        return out
    }

    public func clear() {
        lock.withLock {
            entries.removeAll()
            sourceUses.removeAll()
        }
    }
}
