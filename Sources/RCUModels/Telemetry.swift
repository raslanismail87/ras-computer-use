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

    public static let maxInMemoryRecords = 512
    public static let shared = Telemetry()
    private let lock = NSLock()
    private var records: [Record] = []
    private let logURL: URL?
    /// Where the log lives (nil when nothing is written to disk); other content-free model state sits beside it.
    public let directory: String?
    private let queue = DispatchQueue(label: "rcu.telemetry")

    public static let defaultDirectory = ProcessInfo.processInfo.environment["RCU_LOG_DIR"] ?? (NSHomeDirectory() + "/Library/Logs/ras-computer-use")
    public static var defaultPath: String { defaultDirectory + "/models.jsonl" }

    public init(logDirectory: String? = Telemetry.defaultDirectory) {
        directory = logDirectory
        if let dir = logDirectory {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            logURL = URL(fileURLWithPath: dir).appendingPathComponent("models.jsonl")
        } else {
            logURL = nil
        }
    }

    public func record(_ r: Record) {
        lock.withLock {
            records.append(r)
            if records.count > Self.maxInMemoryRecords {
                records.removeFirst(records.count - Self.maxInMemoryRecords)
            }
        }
        guard let logURL else { return }
        queue.async {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            guard var data = try? enc.encode(r) else { return }
            data.append(0x0A)
            if let h = try? FileHandle(forWritingTo: logURL) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: logURL)
            }
        }
    }

    public func snapshot() -> [Record] { lock.withLock { records } }
}
