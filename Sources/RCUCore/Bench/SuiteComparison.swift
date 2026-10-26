import Foundation

public struct TaskComparison: Codable, Sendable, Equatable {
    public var task: String
    public var pluginMedian: Double
    public var baselineMedian: Double
    public var pluginTrials: Int
    public var baselineTrials: Int
    public var pluginFailures: Int
    public var baselineFailures: Int
    public var pluginTurnsMedian: Double
    public var baselineTurnsMedian: Double
    public var speedup: Double
}

/// Generic arithmetic over whichever records it is given: medians, speedups and the geometric mean. It is a numeric
/// diagnostic only; suite acceptance (coverage, sample counts, cohorts, protocol) is decided by `SuiteAcceptance`.
public struct SuiteComparison: Codable, Sendable, Equatable {
    public var tasks: [TaskComparison]
    public var geometricMeanSpeedup: Double
    public var minimumSpeedup: Double
    public var targetSpeedup: Double
    public var floorSpeedup: Double
    /// Whether the numbers alone reach the target and floor. Not an acceptance verdict.
    public var meetsNumericTargets: Bool
    public var environments: [String: [String: String]]
    /// Tasks with trials from only one arm (left out of the means).
    public var incomplete: [String]

    public static func median(_ xs: [Double]) -> Double {
        guard !xs.isEmpty else { return .nan }
        let s = xs.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    public static func compare(_ records: [TrialRecord], plugin: String = "plugin", baseline: String = "builtin",
                               target: Double = 5, floor: Double = 3) -> SuiteComparison {
        var tasks: [TaskComparison] = []
        var incomplete: [String] = []
        for (task, trials) in Dictionary(grouping: records, by: \.task).sorted(by: { $0.key < $1.key }) {
            let p = trials.filter { $0.arm == plugin }, b = trials.filter { $0.arm == baseline }
            guard !p.isEmpty, !b.isEmpty else { incomplete.append(task); continue }
            let pm = median(p.map(\.scoredSeconds)), bm = median(b.map(\.scoredSeconds))
            tasks.append(TaskComparison(task: task, pluginMedian: pm, baselineMedian: bm, pluginTrials: p.count, baselineTrials: b.count,
                                        pluginFailures: p.filter { !$0.verified }.count, baselineFailures: b.filter { !$0.verified }.count,
                                        pluginTurnsMedian: median(p.map { Double($0.hostTurns) }),
                                        baselineTurnsMedian: median(b.map { Double($0.hostTurns) }),
                                        speedup: bm / max(pm, 1e-9)))
        }
        let speedups = tasks.map(\.speedup)
        let geo = speedups.isEmpty ? 0 : exp(speedups.map { log($0) }.reduce(0, +) / Double(speedups.count))
        let minimum = speedups.min() ?? 0
        var values: [String: [String: Set<String>]] = [:]
        for r in records {
            for (key, value) in r.environment { values[r.arm, default: [:]][key, default: []].insert(value) }
        }
        let envs = values.mapValues { $0.mapValues { $0.sorted().joined(separator: " / ") } }
        return SuiteComparison(tasks: tasks, geometricMeanSpeedup: geo, minimumSpeedup: minimum, targetSpeedup: target, floorSpeedup: floor,
                               meetsNumericTargets: !tasks.isEmpty && incomplete.isEmpty && geo >= target && minimum >= floor,
                               environments: envs, incomplete: incomplete)
    }

    public var summaryLine: String {
        guard !tasks.isEmpty else { return "No task has trials from both arms." }
        return String(format: "Geometric-mean speedup %.2f× (target ≥ %.0f×), slowest task %.2f× (floor ≥ %.0f×) over %@: %@ the numeric targets.",
                      geometricMeanSpeedup, targetSpeedup, minimumSpeedup, floorSpeedup, tasks.map(\.task).joined(separator: ", "),
                      meetsNumericTargets ? "meets" : "misses")
    }

    public var tableLines: [String] {
        var lines = ["| Task | Plugin median s | Baseline median s | Speedup | Plugin turns | Baseline turns | Failures (plugin / baseline) |",
                     "|---|---|---|---|---|---|---|"]
        for t in tasks {
            lines.append(String(format: "| %@ | %.1f (n=%d) | %.1f (n=%d) | %.2f× | %.0f | %.0f | %d / %d |", t.task, t.pluginMedian, t.pluginTrials,
                                t.baselineMedian, t.baselineTrials, t.speedup, t.pluginTurnsMedian, t.baselineTurnsMedian,
                                t.pluginFailures, t.baselineFailures))
        }
        return lines
    }

    public var markdown: String {
        var lines = ["# Numeric speed diagnostic", "", summaryLine, ""] + tableLines
        if !incomplete.isEmpty { lines += ["", "Incomplete (one arm only, not counted): " + incomplete.joined(separator: ", ")] }
        lines += ["", "Failed trials count at the cap. Medians over trials; speedup = baseline median / plugin median."]
        for (arm, env) in environments.sorted(by: { $0.key < $1.key }) {
            lines.append("")
            lines.append("Environment (\(arm)): " + env.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }
}
