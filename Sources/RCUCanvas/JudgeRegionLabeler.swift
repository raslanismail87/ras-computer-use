import Foundation
import ImageIO
import UniformTypeIdentifiers
import RCUCore
import RCUPaint

/// Names colour groups by what they depict, asking the visual judge one choice question per group (all in one request).
public struct JudgeRegionLabeler: RegionLabeler {
    let judge: Judge
    let sessionId: String
    let batchSize: Int

    public init(judge: Judge, sessionId: String, batchSize: Int = 12) {
        self.judge = judge
        self.sessionId = sessionId
        self.batchSize = batchSize
    }

    public func label(groups: [ColorGroupInfo], thumbnailPNG: Data, taxonomy: [String]) async throws -> [RegionLabel] {
        var options: [String: String] = [:]
        for t in taxonomy { options[t] = t }
        var labels: [RegionLabel] = []
        for batchStart in stride(from: 0, to: groups.count, by: batchSize) {
            let batch = Array(groups[batchStart..<min(groups.count, batchStart + batchSize)])
            // One request per batch: the full reference plus one highlighted image per group (top-level images only).
            var state: [JudgeItem] = [.text("Reference illustration:"), .jpeg(try jpeg(thumbnailPNG))]
            var questions: [Question] = []
            for g in batch {
                state.append(.text("Group \(g.index): the coloured areas in this image (everything else is dimmed), colour \(g.color.hex):"))
                state.append(.jpeg(try jpeg(g.highlightPNG)))
                questions.append(.choice("g\(g.index)", "Which part of the illustration do the coloured (non-dimmed) areas of group \(g.index) mostly show?", options))
            }
            let verdict = try await judge.decide(state: state, questions: questions, sessionId: sessionId)
            for g in batch {
                if case .choice(let c, let probs, _) = verdict.answers["g\(g.index)"] {
                    labels.append(RegionLabel(index: g.index, label: c, probability: probs[c] ?? 0))
                }
            }
        }
        return labels
    }

    /// The judge accepts PNG too, but JPEG keeps requests small.
    private func jpeg(_ png: Data) throws -> Data {
        let image = try RGBAImage.load(data: png).composited(over: SRGB8(255, 255, 255))
        return try ImageCoding.jpeg(image.cgImage(), quality: 0.85)
    }
}

public enum ImageCoding {
    public static func jpeg(_ cg: CGImage, quality: Double) throws -> Data {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { throw CanvasError.encoding }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CanvasError.encoding }
        return out as Data
    }
}

public enum CanvasError: Error, CustomStringConvertible {
    case encoding
    case calibration(String)
    case execution(String)
    case capability(String)
    /// A probe painted in another colour than the one the app confirmed (the wrong colour control was used).
    case wrongInk
    /// A checkpoint exists that cannot be resumed safely (another plan, document or painting order).
    case checkpoint(String)

    public var description: String {
        switch self {
        case .encoding: return "image encoding failed"
        case .calibration(let s): return "canvas calibration failed: \(s)"
        case .execution(let s): return "painting failed: \(s)"
        case .capability(let s): return "the app lacks a needed capability: \(s)"
        case .wrongInk: return "the brush painted another colour than the one that was set (the wrong colour control was used)"
        case .checkpoint(let s): return "cannot resume: \(s)"
        }
    }
}
