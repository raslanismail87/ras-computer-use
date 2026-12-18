import ArgumentParser
import Darwin
import Foundation
import RCUCore
import RCUMac
import RCUModels
import RCUServer

extension RCUBackend {
    func ask(_ a: [String: JSONValue]) async throws -> ToolResult {
        let items = a["questions"]?.array ?? []
        guard !items.isEmpty else { return .text("give at least one question", isError: true) }
        var questions: [Question] = []
        for (i, item) in items.enumerated() {
            guard let q = item["question"]?.string else { return .text("question \(i + 1) has no text", isError: true) }
            let options = (item["options"]?.array ?? []).compactMap(\.string)
            let rawKind: String
            if let kindVal = item["kind"] {
                guard let kindStr = kindVal.string else {
                    return .text("question \(i + 1) has invalid kind (expected yes_no, choice, or score)", isError: true)
                }
                rawKind = kindStr
            } else {
                rawKind = "yes_no"
            }
            switch rawKind {
            case "yes_no":
                questions.append(.yesNo("q\(i + 1)", q))
            case "choice":
                guard options.count >= 2 else { return .text("choice question \(i + 1) needs at least two options", isError: true) }
                questions.append(.choice("q\(i + 1)", q, Dictionary(options.map { ($0, $0) }, uniquingKeysWith: { a, _ in a })))
            case "score":
                guard options.count >= 2 else { return .text("score question \(i + 1) needs at least two ordered levels", isError: true) }
                questions.append(Question(name: "q\(i + 1)", instructions: q, kind: .score(options)))
            default:
                return .text("question \(i + 1) has invalid kind \"\(rawKind)\" (expected yes_no, choice, or score)", isError: true)
            }
        }
        let target = try await desktop.resolveApp(a["app"]?.string)
        if let refusal = AppAccess.refusal(target, safety: engine.safety) { return refusal }
        if Models.currentCeiling.disclosure == .structural {
            return .text("error: `ask` is disabled under structural disclosure policy (screenshots cannot be disclosed); use `look` with structural output", isError: true)
        }
        let client: OpenRouterClient?
        do {
            client = try Models.client()
        } catch ModelError.keyMissing {
            client = nil
        }
        let judge = JudgeFactory.makeConfiguredJudge(remoteClient: client)
        guard let judge else {
            // Zero-key / local-only fallback: capture the focused window locally and hand the JPEG + formatted questions back to the host.
            let jpeg = try await windowJPEG(target, maxSide: 1024)
            var lines = ["app: \(target.name) (no vision judge configured — returning window image so you can answer directly):"]
            for (i, q) in questions.enumerated() {
                switch q.kind {
                case .yesNo: lines.append("  \(i + 1). [yes/no] \(q.instructions)")
                case .choice(let opts): lines.append("  \(i + 1). [choice: \(opts.keys.sorted().joined(separator: " | "))] \(q.instructions)")
                case .score(let levels): lines.append("  \(i + 1). [score: \(levels.joined(separator: " → "))] \(q.instructions)")
                }
            }
            return ToolResult([.text(lines.joined(separator: "\n")), .image(jpeg, mimeType: "image/jpeg")])
        }
        if DecisionScreenChecker.remoteImagesDisabled && !(judge is LocalFoundationJudge) {
            return .text("error: remote images are disabled by RCU_NO_REMOTE_IMAGES; use `look` to read the app as text", isError: true)
        }
        if client != nil { Models.keepWarm() }
        let jpeg = try await windowJPEG(target, maxSide: 1024)
        let verdict = try await judge.decide(state: [.text("Screenshot of the \(target.name) window."), .jpeg(jpeg)],
                                             questions: questions, sessionId: client?.sessionId ?? "rcu")
        var lines: [String] = []
        for q in questions {
            switch verdict.answers[q.name] {
            case .yesNo(let p): lines.append("\(q.instructions) → \(p >= 0.5 ? "yes" : "no") (p(yes)=\(String(format: "%.2f", p)))")
            case .choice(let c, let probs, _): lines.append("\(q.instructions) → \(c) (p=\(String(format: "%.2f", probs[c] ?? 0)))")
            case .score(let s, _, let conf): lines.append("\(q.instructions) → \(String(format: "%.2f", s)) (confidence \(String(format: "%.2f", conf)))")
            case nil: lines.append("\(q.instructions) → no answer")
            }
        }
        lines.append("(visual answers can be wrong about fine detail; prefer `look` for text, values and formatting)")
        return .text(lines.joined(separator: "\n"))
    }

    func decomposeImage(_ a: [String: JSONValue]) async throws -> ToolResult {
        guard let path = a["path"]?.string, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .text("error: `path` is required", isError: true)
        }
        let mode: ReferenceDecomposer.Mode
        if let rawMode = a["mode"]?.string {
            guard let parsed = ReferenceDecomposer.Mode(rawValue: rawMode.lowercased()) else {
                return .text("error: `mode` must be lineart or contours", isError: true)
            }
            mode = parsed
        } else {
            mode = .lineart
        }
        let maxColors = a["max_colors"]?.int ?? 10
        let maxStrokes = a["max_strokes"]?.int ?? 120
        let minArea = a["min_area"]?.number ?? 0.002
        let keyFiles = Models.keyFiles()

        do {
            let (raw, preview) = try await Task.detached(priority: .userInitiated) {
                try ReferenceDecomposer.decompose(
                    imagePath: path,
                    mode: mode,
                    maxColors: maxColors,
                    maxStrokes: maxStrokes,
                    minArea: minArea,
                    keyFiles: keyFiles
                )
            }.value
            let id = StrokeBank.shared.store(raw)
            let stored = StrokeBank.shared.get(id) ?? raw
            var blocks: [ContentBlock] = [.text(stored.manifest)]
            if let preview {
                blocks.append(.image(preview, mimeType: "image/jpeg"))
            }
            let structured: JSONValue = [
                "id": .string(stored.id),
                "width": .number(Double(stored.width)),
                "height": .number(Double(stored.height)),
                "mode": .string(stored.mode),
                "ink_strokes": .number(Double(stored.inkStrokes.count)),
                "layers": .number(Double(stored.layers.count)),
                "manifest": .string(stored.manifest),
            ]
            return ToolResult(blocks, isError: false, structured: structured)
        } catch {
            return .text("error: decompose_image failed: \(error)", isError: true)
        }
    }

}
