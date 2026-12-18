import Foundation

/// Controls whether model inference may leave the local machine.
public enum InferencePolicy: String, Codable, Sendable, Equatable, CaseIterable {
    /// Use the configured model providers (including remote APIs such as OpenRouter / Gemini Live).
    case configured
    /// Permit only local/loopback inference (never construct remote API clients or send remote warmup probes).
    /// Note: loopback URLs alone do not guarantee offline privacy if the user runs a local forwarding proxy.
    case localOnly = "local_only"
}

/// Controls how much UI/screen detail may be disclosed to model providers.
public enum DisclosurePolicy: String, Codable, Sendable, Equatable, CaseIterable {
    /// Full observations (text, values, and images when requested).
    case full
    /// Structural metadata only (roles, identifiers, layout geometry).
    case structural
}

/// Independent two-dimensional privacy policy separating inference locality from observation disclosure.
/// Combine nested ceilings via `mostRestrictive(with:)` so each axis can only tighten, never loosen.
public struct PrivacyPolicy: Codable, Sendable, Equatable {
    public static let ceilingVariable = "RCU_PRIVACY_CEILING"

    public var inference: InferencePolicy
    public var disclosure: DisclosurePolicy

    public init(inference: InferencePolicy, disclosure: DisclosurePolicy) {
        self.inference = inference
        self.disclosure = disclosure
    }

    public static let full = PrivacyPolicy(inference: .configured, disclosure: .full)
    public static let structural = PrivacyPolicy(inference: .configured, disclosure: .structural)
    public static let localEngine = PrivacyPolicy(inference: .localOnly, disclosure: .structural)

    public var allowsRemoteInference: Bool { inference == .configured }

    /// Combines `self` and `other` independently along both axes, keeping the stricter setting on each.
    public func mostRestrictive(with other: PrivacyPolicy) -> PrivacyPolicy {
        PrivacyPolicy(
            inference: (inference == .localOnly || other.inference == .localOnly) ? .localOnly : .configured,
            disclosure: (disclosure == .structural || other.disclosure == .structural) ? .structural : .full
        )
    }

    /// Parses a preset name (`full`, `structural`, `local_engine`, `local_only`, `local_full`) or an explicit
    /// `<inference>:<disclosure>` pair (e.g. `local_only:full`).
    public static func parse(preset raw: String) -> PrivacyPolicy? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        switch trimmed {
        case "full":
            return .full
        case "structural":
            return .structural
        case "local", "local_engine", "local-engine", "local_only", "local-only":
            return .localEngine
        case "local_full", "local-full":
            return PrivacyPolicy(inference: .localOnly, disclosure: .full)
        default:
            let parts = trimmed.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2,
                  let inf = InferencePolicy(rawValue: parts[0].replacingOccurrences(of: "-", with: "_")),
                  let disc = DisclosurePolicy(rawValue: parts[1].replacingOccurrences(of: "-", with: "_")) else {
                return nil
            }
            return PrivacyPolicy(inference: inf, disclosure: disc)
        }
    }

    /// Resolves the active ceiling from `RCU_PRIVACY_CEILING`.
    /// An unrecognized non-empty value fails closed to `.localEngine`.
    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> PrivacyPolicy {
        guard let raw = environment[ceilingVariable]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return .full
        }
        return parse(preset: raw) ?? .localEngine
    }
}
