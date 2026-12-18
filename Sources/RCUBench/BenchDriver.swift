import Foundation
import RCUCore

/// What `rcu` is given for a task: the goal for `do`, or the program for `act` that knows the task's geometry and so
/// sees perfectly. The oracle shows what input delivery and timing alone allow.
public enum BenchDriver {
    public struct PredictiveOracle: Sendable {
        public private(set) var lagSec: Double

        public init(estimatedLagSec: Double = 0.05) {
            lagSec = max(0, estimatedLagSec)
        }

        public mutating func observe(plannedAt: Double, downAt: Double) {
            let lag = downAt - plannedAt
            guard lag.isFinite, lag >= 0 else { return }
            lagSec += 0.35 * (lag - lagSec)
        }

        public func click(_ chase: BenchTask.Chase, at time: Double) -> Program {
            BenchDriver.click(at: chase.position(at: time + lagSec))
        }
    }

    public static let canvasTarget = "@AXGroup\"Canvas\""

    public struct Program: Sendable, Hashable {
        public var text: String
        public var inputs: [String: String]
    }

    public static func goal(_ task: BenchTask) -> (goal: String, criterion: String?) {
        switch task.kind {
        case .trace:
            return ("Trace the grey outline on the canvas with the mouse, following it as closely as you can.", nil)
        case .drag:
            return ("Drag the blue square on the canvas so that it ends exactly in the centre of the red ring.", nil)
        case .chase:
            let n = task.chase?.hitsWanted ?? 5
            return ("Click the moving orange dot on the canvas \(n) times.", "the window shows \"Hits: \(n) of \(n)\"")
        case .scene:
            let names = (task.scene?.shapes.map(\.name) ?? []).joined(separator: ", ")
            return ("Trace all grey geometric shapes (\(names)) on the canvas as closely as you can.", nil)
        case .regions:
            let n = task.regions?.targets.count ?? 3
            return ("Click inside each of the \(n) red geometric regions on the canvas.", "the window shows \"Hits: \(n) of \(n)\"")
        }
    }

    /// The whole oracle program, for tasks that hold still. A chase is driven one click at a time (`click(at:)`).
    public static func oracle(_ task: BenchTask) -> Program? {
        let c = BenchTask.canvas
        if let trace = task.trace {
            return Program(text: "1 draw \(canvasTarget) \"{path}\" box=\(f(c.x)),\(f(c.y)),\(f(c.width)),\(f(c.height)) fit=stretch",
                           inputs: ["path": trace.path])
        }
        if let drag = task.drag {
            return Program(text: "1 drag \(point(drag.start)) \(point(drag.target))", inputs: [:])
        }
        if let scene = task.scene {
            let combined = scene.shapes.map(\.path).joined(separator: " ")
            return Program(text: "1 draw \(canvasTarget) \"{path}\" box=\(f(c.x)),\(f(c.y)),\(f(c.width)),\(f(c.height)) fit=stretch",
                           inputs: ["path": combined])
        }
        if let regions = task.regions {
            let lines = regions.targets.enumerated().map { idx, t in "\(idx + 1) click \(point(t.seedPoint))" }
            return Program(text: lines.joined(separator: "\n"), inputs: [:])
        }
        return nil
    }

    public static func click(at p: ScreenPoint) -> Program { Program(text: "1 click \(point(p))", inputs: [:]) }

    /// A canvas point as a target: the canvas with the point as fractions of its frame.
    public static func point(_ p: ScreenPoint) -> String {
        let c = BenchTask.canvas
        let fx = min(max((p.x - c.x) / c.width, 0), 1), fy = min(max((p.y - c.y) / c.height, 0), 1)
        return canvasTarget + String(format: "@(%.6f,%.6f)", fx, fy)
    }

    static func f(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(v) }
}
