import Foundation
import RCUCore
import Vision

extension Catalog {
    static func resembles(_ text: String, query: String) -> Bool {
        guard (6...48).contains(query.count) else { return false }
        let needle = Array(query.lowercased())
        let limit = min(2, needle.count / 5)
        for word in text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            guard abs(word.count - needle.count) <= limit else { continue }
            var row = Array(0...needle.count)
            for c in word {
                var diagonal = row[0]
                row[0] += 1
                for j in needle.indices {
                    let before = row[j+1]
                    row[j+1] = min(before + 1, row[j] + 1, diagonal + (needle[j] == c ? 0 : 1))
                    diagonal = before
                }
            }
            if row[needle.count] <= limit { return true }
        }
        return false
    }

    mutating func addWords(_ image: Picture, matching query: String, in scene: Scene) throws {
        guard let surface = scene.surface else { return }
        partial = true
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.minimumTextHeight = 0.003
        request.usesLanguageCorrection = false
        try OperationContext.checkLive()
        try VNImageRequestHandler(cgImage: image.image).perform([request])
        for line in request.results ?? [] {
            try OperationContext.checkLive()
            guard items.count < 90 else { break }
            guard let word = line.topCandidates(1).first else { continue }
            addLine(word.string, confidence: word.confidence, query: query, box: line.boundingBox,
                    image: image.view.bounds, visible: { point in
                (try? surface.guardPoints([point], stack: scene.stack)) != nil
            }, owns: { item, point in
                item.control?.same(try? Control.hit(point, on: surface)) == true
            }, locate: { range in
                try? word.boundingBox(for: range)?.boundingBox
            })
        }
    }

    mutating func addLine(_ text: String, confidence: Float, query: String, box: CGRect, image: ScreenRect,
                          visible: (ScreenPoint) -> Bool, owns: (Anchor, ScreenPoint) -> Bool = { _, _ in false },
                          locate: (Range<String.Index>) -> CGRect?) {
        guard !query.isEmpty, text.count <= 120, confidence >= 0.3,
              let line = Self.screenRect(box, in: image) else { return }
        let view = bounds ?? image
        var matches = [Range<String.Index>]()
        var start = text.startIndex
        while start < text.endIndex,
              let match = text.range(of: query, options: .caseInsensitive, range: start..<text.endIndex, locale: .current),
              !match.isEmpty {
            matches.append(match)
            start = match.upperBound
        }
        if matches.isEmpty || confidence < 0.5 {
            if view.contains(line.center), visible(line.center), !matches.isEmpty || Self.resembles(text, query: query) {
                hint(text)
            }
            return
        }

        var words = [Landmark]()
        for range in matches {
            let whole = range == text.startIndex..<text.endIndex
            let before = text[..<range.lowerBound].last
            let after = text[range.upperBound...].first
            if [before, after].contains(where: { $0?.isLetter == true || $0?.isNumber == true }) {
                if view.contains(line.center), visible(line.center) { hint(text) }
                continue
            }
            let region = whole ? box : locate(range)
            guard let region, let rect = Self.screenRect(region, in: image),
                  line.contains(rect.center), whole || rect.width < line.width * 0.95,
                  !words.contains(where: { $0.frame.contains(rect.center) || rect.contains($0.frame.center) }) else {
                if view.contains(line.center), visible(line.center) { hint(text) }
                return
            }
            words.append(Landmark(role: "Text", name: String(text[range]), frame: rect))
        }
        for word in words where items.count < 90 {
            guard view.contains(word.frame.center), visible(word.frame.center),
                  !items.contains(where: { $0.covers(word, owns: owns) }) else { continue }
            items.append(Anchor(landmark: word, control: nil, context: text))
        }
    }

    private static func screenRect(_ box: CGRect, in image: ScreenRect) -> ScreenRect? {
        guard box.width > 0, box.height > 0, box.minX.isFinite, box.maxX.isFinite,
              box.minY.isFinite, box.maxY.isFinite else { return nil }
        let rect = ScreenRect(x: image.minX + box.minX * image.width, y: image.minY + (1 - box.maxY) * image.height,
                              width: box.width * image.width, height: box.height * image.height)
        guard rect.area >= 16, image.contains(rect.center) else { return nil }
        return rect
    }
}

extension Anchor {
    func covers(_ word: Landmark, owns: (Anchor, ScreenPoint) -> Bool) -> Bool {
        guard landmark.frame.contains(word.frame.center),
              let overlap = landmark.frame.intersection(word.frame),
              overlap.area >= word.frame.area * 0.75 else { return false }
        if landmark.name.localizedCaseInsensitiveContains(word.name), owns(self, word.frame.center) { return true }
        return control == nil && landmark.name.localizedCaseInsensitiveCompare(word.name) == .orderedSame &&
            word.frame.contains(landmark.frame.center)
    }
}
