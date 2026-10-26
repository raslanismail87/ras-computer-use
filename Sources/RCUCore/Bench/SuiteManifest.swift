import Foundation

/// The declared comparison: which tasks and arms count, how many trials each needs, the per-task cap, the current
/// verifier versions and the protocol. Acceptance is judged against this, never against whichever records exist.
public struct SuiteManifest: Codable, Sendable, Equatable {
    public struct Task: Codable, Sendable, Equatable {
        public var id: String
        public var capSeconds: Double
        public var minTrialsPerArm: Int
        /// Bump when the verifier's decision rule changes; records judged by another version need rescoring.
        public var verifierVersion: String
        /// Set when the task is reported apart from the speedup arithmetic, with the reason.
        public var separateReason: String?

        public init(id: String, capSeconds: Double = 600, minTrialsPerArm: Int = 3, verifierVersion: String, separateReason: String? = nil) {
            self.id = id; self.capSeconds = capSeconds; self.minTrialsPerArm = minTrialsPerArm
            self.verifierVersion = verifierVersion; self.separateReason = separateReason
        }

        public var inSpeedup: Bool { separateReason == nil }
    }

    public var name: String
    public var version: Int
    public var pluginArm: String
    public var baselineArm: String
    public var tasks: [Task]
    public var targetGeometricMean: Double
    public var floorSpeedup: Double
    /// Every record must declare this protocol.
    public var requiredProtocol: String?
    /// Trials of a task must alternate between the arms in start order.
    public var requiresInterleaving: Bool

    public init(name: String, version: Int, pluginArm: String, baselineArm: String, tasks: [Task], targetGeometricMean: Double,
                floorSpeedup: Double, requiredProtocol: String?, requiresInterleaving: Bool) {
        self.name = name; self.version = version; self.pluginArm = pluginArm; self.baselineArm = baselineArm; self.tasks = tasks
        self.targetGeometricMean = targetGeometricMean; self.floorSpeedup = floorSpeedup; self.requiredProtocol = requiredProtocol
        self.requiresInterleaving = requiresInterleaving
    }

    public var arms: [String] { [pluginArm, baselineArm] }
    public var speedupTasks: [Task] { tasks.filter(\.inSpeedup) }
    public func task(_ id: String) -> Task? { tasks.first { $0.id == id } }

    public static let g6BaselineRestriction = "Claude Code's built-in tools cannot finish G6: computer use is read-only in Chrome windows "
        + "(Excalidraw runs as a Chrome web app) and the browser pane drops the PNG export, so there is no comparable baseline time"

    /// The short-task protocol (G1–G7, plugin against the host's built-in computer use) with G6 reported separately.
    public static let shortTasks = SuiteManifest(
        name: "rcu short-task suite", version: 1, pluginArm: "plugin", baselineArm: "builtin",
        tasks: [
            Task(id: "G1", verifierVersion: "G1-v1"),
            Task(id: "G2", verifierVersion: "G2-v1"),
            Task(id: "G3", verifierVersion: "G3-v1"),
            Task(id: "G4", verifierVersion: "G4-v1"),
            Task(id: "G5", verifierVersion: "G5-v1"),
            Task(id: "G6", verifierVersion: "G6-v1", separateReason: g6BaselineRestriction),
            Task(id: "G7", verifierVersion: "G7-v2"),
        ],
        targetGeometricMean: 5, floorSpeedup: 3, requiredProtocol: "interleaved-ABAB", requiresInterleaving: true)
}
