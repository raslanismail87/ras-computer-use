import Foundation

/// Evaluation fixtures record what they measured when RCU_EVAL_OUT names a folder (bench/eval/report.py
/// aggregates the lines); without it nothing is written.
enum EvalLog {
    static let lock = NSLock()

    static func record(scenario: String, condition: String, sample: Int, expected: String, met: Bool, elapsedMs: Double,
                       requests: Int, knownCost: Double?, unknownCostRequests: Int) {
        guard let dir = ProcessInfo.processInfo.environment["RCU_EVAL_OUT"] else { return }
        let line: [String: Any] = ["scenario": scenario, "condition": condition, "sample": sample, "expected": expected, "met": met,
                                   "elapsedMs": elapsedMs, "requests": requests, "knownCost": knownCost as Any, "unknownCostRequests": unknownCostRequests]
        guard let data = try? JSONSerialization.data(withJSONObject: line), let text = String(data: data, encoding: .utf8) else { return }
        lock.withLock {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("eval.jsonl")
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data((text + "\n").utf8)); try? h.close() }
        }
    }
}
