import Foundation
import RCUCore

/// Records every model call (no prompts, images or secrets) to a local JSONL log and keeps per-process aggregates.
public final class Telemetry: @unchecked Sendable {
    public struct Record: Codable, Sendable {
        public var ts: Date
        public var model: String
        public var purpose: String
        public var latencyMs: Double
        public var inputTokens: Int
        public var outputTokens: Int
        /// Nil when the provider reported no cost (unknown, not zero).
        public var cost: Double?
        public var outcome: String
        public var status: Int?
        public var reusedConnection: Bool?
        public var attempt: Int
    }

    public static let shared = Telemetry()
    private let lock = NSLock()
    private var records: [Record] = []
    private let logURL: URL?
    private let queue = DispatchQueue(label: "rcu.telemetry")

    public static let defaultDirectory = ProcessInfo.processInfo.environment["RCU_LOG_DIR"] ?? (NSHomeDirectory() + "/Library/Logs/ras-computer-use")
    public static var defaultPath: String { defaultDirectory + "/models.jsonl" }

    public init(logDirectory: String? = Telemetry.defaultDirectory) {
        if let dir = logDirectory {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            logURL = URL(fileURLWithPath: dir).appendingPathComponent("models.jsonl")
        } else {
            logURL = nil
        }
    }

    public func record(_ r: Record) {
        lock.withLock { records.append(r) }
        guard let logURL else { return }
        queue.async {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            guard var data = try? enc.encode(r) else { return }
            data.append(0x0A)
            if let h = try? FileHandle(forWritingTo: logURL) {
                h.seekToEndOfFile()
                h.write(data)
                try? h.close()
            } else {
                try? data.write(to: logURL)
            }
        }
    }

    public func snapshot() -> [Record] { lock.withLock { records } }

    public struct Summary: Codable, Sendable {
        public var model: String
        public var calls: Int
        public var p50Ms: Double
        public var p95Ms: Double
        public var totalCost: Double
        public var failures: Int
    }

    public static func summarize(_ records: [Record]) -> [Summary] {
        Dictionary(grouping: records, by: \.model).map { model, rs in
            let lat = rs.map(\.latencyMs).sorted()
            func pct(_ p: Double) -> Double { lat.isEmpty ? 0 : lat[min(lat.count - 1, Int((p * Double(lat.count - 1)).rounded()))] }
            return Summary(model: model, calls: rs.count, p50Ms: pct(0.5), p95Ms: pct(0.95), totalCost: rs.compactMap(\.cost).reduce(0, +),
                           failures: rs.filter { $0.outcome != "ok" }.count)
        }.sorted { $0.model < $1.model }
    }
}
