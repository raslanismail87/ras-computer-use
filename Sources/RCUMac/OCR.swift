import CoreGraphics
import Foundation
import RCUCore
@preconcurrency import Vision

/// On-device Apple Neural Engine text recognition for regions whose accessibility tree exposes no text.
enum OCR {
    static func recognize(_ image: CapturedImage, accurate: Bool = false) throws -> [TextBox] {
        guard let cg = Capture.cgImage(image) else { throw DesktopError.failed("ocr image") }
        return try recognize(cgImage: cg, frame: image.frame, accurate: accurate, splitTokens: true)
    }

    /// Zero-copy Vision OCR directly from a native `CGImage`, mapping Vision bottom-left normalized boxes into
    /// exact Double-precision screen points and splitting wide multi-token strips via `candidate.boundingBox(for:)`.
    static func recognize(cgImage: CGImage, frame: ScreenRect, accurate: Bool = false, splitTokens: Bool = true) throws -> [TextBox] {
        let request = makeTextRequest(accurate: accurate)
        try VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])
        return extractTextBoxes(from: request.results ?? [], frame: frame, splitTokens: splitTokens)
    }

    static func makeTextRequest(accurate: Bool) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = accurate
        request.minimumTextHeight = 0.008
        let preferred = Locale.preferredLanguages.map { String($0.prefix(2)) }
        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        let langs = preferred.compactMap { p in supported.first { $0.hasPrefix(p) } }
        request.recognitionLanguages = langs.isEmpty ? ["en-US"] : Array(NSOrderedSet(array: langs + ["en-US"]).array as! [String])
        return request
    }

    static func screenRect(fromVisionBox b: CGRect, in frame: ScreenRect) -> ScreenRect {
        ScreenRect(
            x: frame.minX + Double(b.minX) * frame.width,
            y: frame.minY + (1.0 - Double(b.maxY)) * frame.height,
            width: Double(b.width) * frame.width,
            height: Double(b.height) * frame.height
        )
    }

    static func extractTextBoxes(from observations: [VNRecognizedTextObservation], frame: ScreenRect,
                                 splitTokens: Bool = true) -> [TextBox] {
        var out: [TextBox] = []
        out.reserveCapacity(observations.count * 2)
        for obs in observations {
            guard let candidate = obs.topCandidates(1).first else { continue }
            let fullText = candidate.string
            let lineRect = screenRect(fromVisionBox: obs.boundingBox, in: frame)
            let conf = Double(candidate.confidence)
            out.append(TextBox(text: fullText, frame: lineRect, confidence: conf))

            guard splitTokens else { continue }
            // Split multi-token toolbar/header/tab lines into individual token boxes using Vision's character lattice
            // (0 extra ANE passes) so clicking a single tab or menu label hits that exact token instead of row center.
            var ranges: [Range<String.Index>] = []
            var tokenStart: String.Index?
            var idx = fullText.startIndex
            while idx < fullText.endIndex {
                let isSep = fullText[idx].isWhitespace
                if !isSep && tokenStart == nil {
                    tokenStart = idx
                } else if isSep, let start = tokenStart {
                    ranges.append(start..<idx)
                    tokenStart = nil
                }
                idx = fullText.index(after: idx)
            }
            if let start = tokenStart { ranges.append(start..<fullText.endIndex) }
            guard ranges.count >= 2 else { continue }
            for range in ranges {
                let token = String(fullText[range])
                guard !token.isEmpty, token != fullText,
                      let boxObs = try? candidate.boundingBox(for: range) else { continue }
                let tokenRect = screenRect(fromVisionBox: boxObs.boundingBox, in: frame)
                guard tokenRect.width >= 3, tokenRect.height >= 4 else { continue }
                out.append(TextBox(text: token, frame: tokenRect, confidence: conf))
            }
        }
        return out
    }
}
