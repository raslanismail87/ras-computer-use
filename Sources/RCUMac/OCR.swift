import CoreGraphics
import Foundation
import RCUCore
import Vision

/// On-device text recognition for regions whose accessibility tree exposes no text.
enum OCR {
    static func recognize(_ image: CapturedImage, accurate: Bool = false) throws -> [TextBox] {
        guard let cg = Capture.cgImage(image) else { throw DesktopError.failed("ocr image") }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = accurate
        let preferred = Locale.preferredLanguages.map { String($0.prefix(2)) }
        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        let langs = preferred.compactMap { p in supported.first { $0.hasPrefix(p) } }
        request.recognitionLanguages = langs.isEmpty ? ["en-US"] : Array(NSOrderedSet(array: langs + ["en-US"]).array as! [String])
        try VNImageRequestHandler(cgImage: cg).perform([request])
        let frame = image.frame
        return (request.results ?? []).compactMap { obs in
            guard let candidate = obs.topCandidates(1).first else { return nil }
            let b = obs.boundingBox
            let rect = ScreenRect(x: frame.minX + b.minX * frame.width,
                                  y: frame.minY + (1 - b.maxY) * frame.height,
                                  width: b.width * frame.width, height: b.height * frame.height)
            return TextBox(text: candidate.string, frame: rect, confidence: Double(candidate.confidence))
        }
    }
}
