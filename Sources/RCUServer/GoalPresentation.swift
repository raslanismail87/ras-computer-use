import Foundation
import RCUCore

/// How a goal's result is returned to the host: the compact text, the same facts as data, and whether a picture of
/// the app belongs with it.
public enum GoalPresentation {
    /// Said with `completed`: a caller-written program that names no outcome has none to verify.
    public static let completedNote = "every step ran and its own checks held; the program named no outcome (no `done:`), so the outcome was not checked"

    public static func note(_ r: GoalResult) -> String? { r.status == .completed ? completedNote : nil }

    public static func text(_ r: GoalResult) -> String {
        statusText(r) + (r.strokeResidual.map { "\n" + $0.summaryLine } ?? "")
    }

    private static func statusText(_ r: GoalResult) -> String {
        if r.reportsAfter == true {
            if isCleanAfterReport(r) {
                let count = r.steps.count
                let totalMs = r.timing.totalMs.isFinite ? Int(r.timing.totalMs.rounded()) : 0
                let label = r.status == .succeeded ? "verified" : "ok"
                let header = "status: \(r.status.rawValue): \(label) \(count)/\(count) steps (\(totalMs) ms)"
                if let obs = r.observation, !obs.isEmpty { return "\(header)\n\(obs)" }
                return header
            }
            return r.briefText
        }
        guard let note = note(r) else { return r.compactText }
        var lines = r.compactText.components(separatedBy: "\n")
        lines.insert("note: \(note)", at: min(1, lines.count))
        return lines.joined(separator: "\n")
    }

    private static func isCleanAfterReport(_ r: GoalResult) -> Bool {
        guard r.reportsAfter == true else { return false }
        guard r.status == .completed || r.status == .succeeded else { return false }
        guard r.pending == nil, r.cancellation == nil else { return false }
        guard r.verification != .answerShown else { return false }
        guard !r.steps.isEmpty else { return false }
        return r.steps.allSatisfy { $0.outcome == "ok" }
    }

    /// A run that stopped short gets a picture of what the app shows, so the host can see why. A run that finished
    /// (verified or not asked to verify) and one waiting for the user's approval need none.
    /// A caller's program that reports the app's state after it says in words what the app shows: its caller asks
    /// for the picture when it wants one.
    public static func wantsScreenshot(_ r: GoalResult) -> Bool { (r.status == .failed || r.status == .needsHelp) && r.reportsAfter != true }

    /// The app whose window a result's picture shows: the one the caller named, as named (a pid or a bundle id tells
    /// two apps of one name apart, and the result carries only the name), else the one the run worked in.
    public static func pictureApp(requested: String?, result: GoalResult) -> String? {
        if let requested, !requested.isEmpty { return requested }
        return result.app
    }

    /// The state a job holding this result ends in.
    public static func outcome(_ r: GoalResult) -> String {
        r.cancellation != nil ? JobManager.State.cancelled.rawValue : r.status.rawValue
    }

    public static func structured(_ r: GoalResult, visualDiff: VisualDiffSummary? = nil) -> JSONValue {
        // A number that is not finite cannot be written as JSON and would cost the whole response.
        func ms(_ value: Double) -> JSONValue { .number(value.isFinite ? value.rounded() : 0) }
        func finite(_ value: Double) -> JSONValue { .number(value.isFinite ? value : 0) }
        func rectJSON(_ rect: ScreenRect) -> JSONValue {
            ["x": finite(rect.x), "y": finite(rect.y), "width": finite(rect.width), "height": finite(rect.height)]
        }
        var o: [String: JSONValue] = ["status": .string(r.status.rawValue), "summary": .string(r.summary)]
        if let note = note(r) { o["note"] = .string(note) }
        if let v = r.verification { o["verification"] = .string(v.rawValue) }
        if let u = r.unresolved, !u.isEmpty { o["unresolved"] = .array(u.map { .string($0) }) }
        if let p = r.pending { o["pending"] = .string(p) }
        if let c = r.cancellation { o["cancelled"] = .string(c) }
        if let app = r.app { o["app"] = .string(app) }
        if let s = r.skill { o["skill"] = ["template": .string(s.template), "replayed": .bool(s.replayed), "learned": .bool(s.learned)] }
        o["steps"] = .array(r.steps.map { s in
            var step: [String: JSONValue] = ["id": .number(Double(s.id)), "description": .string(s.description), "outcome": .string(s.outcome),
                                             "ms": ms(s.ms)]
            if let m = s.mode { step["mode"] = .string(m.rawValue) }
            if let via = s.resolvedVia { step["resolved_via"] = .string(via) }
            return .object(step)
        })
        let t = r.timing
        var timing: [String: JSONValue] = [
            "total_ms": ms(t.totalMs), "plan_ms": ms(t.planMs), "judge_ms": ms(t.judgeMs), "action_ms": ms(t.actionMs), "wait_ms": ms(t.waitMs),
            "observe_ms": ms(t.observeMs), "engine_ms": ms(t.engineMs), "planning_rounds": .number(Double(t.planningRounds)),
            "requests": .number(Double(t.requests)), "model_cost": .number(t.modelCost.isFinite ? t.modelCost : 0), "cost_complete": .bool(t.costComplete),
        ]
        let failures = t.requestOutcomes.filter { $0.key != "ok" }
        if !failures.isEmpty { timing["request_failures"] = .object(failures.mapValues { .number(Double($0)) }) }
        o["timing"] = .object(timing)
        if let obs = r.observation { o["observation"] = .string(obs) }
        if let mark = r.strokeResidual {
            var fields: [String: JSONValue] = [
                "status": .string(mark.status.rawValue), "changed_pixels": .number(Double(mark.changedPixels)),
                "coverage": finite(mark.coverage), "overspill": finite(mark.overspill), "confidence": finite(mark.confidence),
            ]
            fields["start_error_pt"] = mark.startErrorPt.map(finite)
            fields["end_error_pt"] = mark.endErrorPt.map(finite)
            if let d = mark.endDelta { fields["end_delta"] = ["dx": finite(d.x), "dy": finite(d.y)] }
            fields["median_cross_track_pt"] = mark.medianCrossTrackPt.map(finite)
            fields["p95_cross_track_pt"] = mark.p95CrossTrackPt.map(finite)
            fields["observed_width_pt"] = mark.observedWidthPt.map(finite)
            fields["expected_width_pt"] = mark.expectedWidthPt.map(finite)
            o["stroke_residual"] = .object(fields)
        }
        if let diff = visualDiff {
            var d: [String: JSONValue] = [
                "measured": .bool(diff.measured),
                "omitted_image": .bool(diff.omittedImage),
                "cropped": .bool(diff.cropped),
                "summary": .string(diff.summaryLine),
            ]
            if diff.measured {
                d["changed_fraction"] = finite(diff.changedFraction)
                d["changed_pixels"] = .number(Double(diff.changedPixels))
                d["mean_delta_e"] = finite(diff.meanDeltaE)
            }
            if let wb = diff.windowBox { d["window_box"] = rectJSON(wb) }
            if let cb = diff.canvasBox { d["canvas_box"] = rectJSON(cb) }
            o["visual_diff"] = .object(d)
        }
        if !r.steps.isEmpty || visualDiff != nil {
            o["narrative"] = .string(BehaviorNarrative.distill(steps: r.steps, visualDiff: visualDiff, outcome: outcome(r)))
        }
        return .object(o)
    }

    /// `image` is a JPEG of the app's focused window (or cropped diff/canvas/ROI), when one belongs with the result.
    /// When `visualDiff.omittedImage` is true, the image payload is omitted (0 vision tokens) while keeping the 1-line
    /// `visual_diff:` summary in text and structured output. A result with a picture carries no structured content.
    public static func toolResult(_ r: GoalResult, image: Data? = nil, visualDiff: VisualDiffSummary? = nil) -> ToolResult {
        var body = text(r)
        if let visualDiff {
            body += "\n" + visualDiffLine(visualDiff)
        }
        if r.reportsAfter == true, !r.steps.isEmpty || visualDiff != nil {
            body += "\n" + narrativeLine(r, visualDiff: visualDiff)
        }
        if let criticNote = r.criticNote, !criticNote.isEmpty {
            body += "\n" + criticNote
        }
        let attachedImage = (visualDiff?.omittedImage == true) ? nil : image
        var blocks: [ContentBlock] = [.text(body)]
        if let attachedImage { blocks.append(.image(attachedImage, mimeType: "image/jpeg")) }
        return ToolResult(blocks, isError: r.status == .failed, outcome: outcome(r), structured: structured(r, visualDiff: visualDiff))
    }

    /// Compact Agent S3-style `action -> verified effect` narrative line for `act` results.
    public static func narrativeLine(_ r: GoalResult, visualDiff: VisualDiffSummary? = nil) -> String {
        "narrative: " + BehaviorNarrative.distill(steps: r.steps, visualDiff: visualDiff, outcome: outcome(r))
    }

    /// Concise 1-line `visual_diff:` summary for `act` output.
    public static func visualDiffLine(_ diff: VisualDiffSummary) -> String {
        diff.summaryLine
    }

    /// Concise 1-line `probe:` summaries for `look(probe: ...)` output (0 vision tokens).
    public static func probeLines(_ results: [ColorProbeResult]) -> [String] {
        results.map(\.summaryLine)
    }

    /// Concise 1-line `compare:` summary for `look(compare: ...)` output.
    public static func compareLine(_ comparison: VisualComparison) -> String {
        comparison.summaryLine
    }

    /// Compact `r# seed=...`, `gaps:`, and `preview_fill:` lines for `look(topology: ...)` output.
    public static func topologyLines(_ topology: CanvasTopologyResult) -> [String] {
        var lines: [String] = []
        for region in topology.regions {
            let sx = String(format: "%.3f", region.interiorSeed.x)
            let sy = String(format: "%.3f", region.interiorSeed.y)
            let area = String(format: "%.1f%%", region.areaFraction * 100.0)
            var parts = ["\(region.id) seed=canvas@(\(sx),\(sy)) area=\(area)"]
            if region.clearancePx > 0 {
                parts.append(String(format: "clear=%.0fpx", region.clearancePx))
            }
            let b = region.normalizedRect
            parts.append(String(format: "box=%.2f,%.2f,%.2f,%.2f", b.x, b.y, b.width, b.height))
            if !region.avgRGB.isEmpty { parts.append(region.avgRGB) }
            lines.append(parts.joined(separator: " "))
        }
        if !topology.gaps.isEmpty {
            let formatted = topology.gaps.map { g -> String in
                let gx = String(format: "%.3f", g.point.x)
                let gy = String(format: "%.3f", g.point.y)
                let w = String(format: "%.0fpx", g.widthPx)
                let leak = g.leaksTo.map { " leaks_to=\($0)" } ?? ""
                let repair = g.repair.isEmpty ? "" : " repair=\"\(g.repair)\""
                return "\(g.id)@canvas@(\(gx),\(gy)) width=\(w)\(leak)\(repair)"
            }
            lines.append("gaps: " + formatted.joined(separator: "; "))
        } else if !topology.regions.isEmpty || topology.previewEnclosed != nil {
            lines.append("gaps: none")
        }
        if topology.previewEnclosed != nil || topology.previewLeaksTo != nil || topology.previewAreaFraction != nil || topology.previewSeed != nil {
            var parts: [String] = []
            if let enc = topology.previewEnclosed { parts.append("enclosed=\(enc)") }
            if let leak = topology.previewLeaksTo { parts.append("leaks_to=\(leak)") }
            if let area = topology.previewAreaFraction { parts.append(String(format: "area=%.1f%%", area * 100.0)) }
            if let seed = topology.previewSeed {
                parts.append(String(format: "seed=canvas@(%.3f,%.3f)", seed.x, seed.y))
            }
            if !topology.previewGapIds.isEmpty {
                parts.append("gaps=[\(topology.previewGapIds.joined(separator: ","))]")
            }
            lines.append("preview_fill: " + parts.joined(separator: " "))
        }
        return lines
    }

    /// Compact unzoomed coordinate header for `look(region:, zoom:)` Retina crops.
    public static func zoomRegionHeader(windowRect: ScreenRect, canvasRect: ScreenRect?, zoom: Int?) -> String {
        func fmt(_ r: ScreenRect) -> String {
            String(format: "(%.3f,%.3f,%.3f,%.3f)", r.x, r.y, r.width, r.height)
        }
        var parts: [String] = []
        if let zoom { parts.append("zoom=\(zoom)x") }
        if let canvasRect { parts.append("canvas=\(fmt(canvasRect))") }
        parts.append("win=\(fmt(windowRect))")
        parts.append("coords=unzoomed")
        return "crop: " + parts.joined(separator: " ")
    }

    /// A call that could not start (the desktop was not available, the call was cancelled while it waited).
    public static func notStarted(_ error: Error) -> ToolResult {
        let summary = "not started: \(error)"
        return ToolResult([.text("status: failed\nsummary: \(summary)")], isError: true, outcome: JobManager.State.failed.rawValue,
                          structured: ["status": "failed", "summary": .string(summary)])
    }

    /// Actionable response when macOS Accessibility or Screen Recording permission is missing.
    public static func permissionMissing(detail: String, hostName: String, hostBundlePath: String?,
                                         missingAccessibility: Bool, missingScreenRecording: Bool,
                                         openedPane: String?) -> ToolResult {
        var missing: [String] = []
        if missingAccessibility { missing.append("Accessibility") }
        if missingScreenRecording { missing.append("Screen Recording") }
        if missing.isEmpty { missing.append(detail) }
        let hostLabel = hostBundlePath.map { "\(hostName) (\($0))" } ?? hostName
        var panes: [String] = []
        if missingAccessibility { panes.append("Privacy & Security › Accessibility") }
        if missingScreenRecording { panes.append("Privacy & Security › Screen & System Audio Recording") }
        var lines = [
            "status: needs_permission",
            "missing: \(missing.joined(separator: ", "))",
            "host: \(hostLabel)",
        ]
        if let openedPane {
            lines.append("settings: opened System Settings › \(openedPane)")
        } else if !panes.isEmpty {
            lines.append("settings: System Settings › \(panes.joined(separator: " and "))")
        }
        var action = "Enable \"\(hostName)\" in System Settings › \(panes.isEmpty ? "Privacy & Security" : panes.joined(separator: " & "))."
        if missingScreenRecording {
            action += " Note: after enabling Screen Recording, quit and restart \(hostName) so macOS applies it."
        }
        action += " Or run `rcu doctor --fix --wait`."
        lines.append("action: \(action)")

        var structured: [String: JSONValue] = [
            "status": "needs_permission",
            "missing": .array(missing.map { .string($0) }),
            "host": .string(hostName),
            "detail": .string(detail),
            "action": .string(action),
        ]
        if let hostBundlePath { structured["host_bundle_path"] = .string(hostBundlePath) }
        if let openedPane { structured["opened_settings_pane"] = .string(openedPane) }
        if missingScreenRecording { structured["requires_restart_for_screen_recording"] = true }
        return ToolResult([.text(lines.joined(separator: "\n"))], isError: true, outcome: "needs_permission", structured: .object(structured))
    }
}
