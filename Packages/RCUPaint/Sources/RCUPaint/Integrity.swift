import Foundation

public struct IntegrityIssue: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// A file layer embeds an external image instead of painted pixels.
        case fileLayer
        /// A clone layer mirrors another layer.
        case cloneLayer
        /// A paint layer holds (almost) exactly the reference pixels.
        case referenceCopy
        /// The reference image was opened in the app.
        case referenceOpened
        /// A layer could not be decoded, so it could not be verified.
        case unreadableLayer
    }

    public var kind: Kind
    public var layer: String?
    public var detail: String
}

public enum Integrity {
    /// Fraction of pixels that must match for a layer to count as a reference copy.
    public static let copyMatchFraction = 0.98
    /// Per-channel tolerance (composited over white) for a matching pixel.
    public static let copyTolerance = 3

    public static func check(document: KraDocument, reference: RGBAImage, referencePath: String? = nil,
                             recentDocuments: [String] = []) -> [IntegrityIssue] {
        var issues: [IntegrityIssue] = []
        for layer in document.layers {
            switch layer.nodeType {
            case "filelayer":
                issues.append(IntegrityIssue(kind: .fileLayer, layer: layer.name, detail: "file layer \(layer.filename)"))
            case "clonelayer":
                issues.append(IntegrityIssue(kind: .cloneLayer, layer: layer.name, detail: "clone layer"))
            case "paintlayer":
                do {
                    let image = try document.layerImage(layer)
                    let fraction = matchFraction(image, reference)
                    if fraction >= copyMatchFraction {
                        issues.append(IntegrityIssue(kind: .referenceCopy, layer: layer.name,
                                                     detail: String(format: "%.1f%% of pixels equal the reference", fraction * 100)))
                    }
                } catch {
                    issues.append(IntegrityIssue(kind: .unreadableLayer, layer: layer.name, detail: "\(error)"))
                }
            default:
                break
            }
        }
        if let referencePath {
            let target = canonical(referencePath)
            if recentDocuments.contains(where: { canonical($0) == target }) {
                issues.append(IntegrityIssue(kind: .referenceOpened, layer: nil,
                                             detail: "reference listed in recent documents: \(referencePath)"))
            }
        }
        return issues
    }

    /// Share of reference foreground-or-layer pixels that match, compared over white (0 when sizes differ or the
    /// layer is empty).
    static func matchFraction(_ layer: RGBAImage, _ reference: RGBAImage) -> Double {
        guard layer.width == reference.width, layer.height == reference.height else { return 0 }
        let a = layer.composited(over: .white), b = reference.composited(over: .white)
        var considered = 0, matching = 0, painted = 0
        for i in 0..<layer.pixelCount where layer.pixels[i * 4 + 3] > 0 || reference.pixels[i * 4 + 3] > 0 {
            considered += 1
            if layer.pixels[i * 4 + 3] > 0 { painted += 1 }
            var same = true
            for c in 0..<3 where abs(Int(a.pixels[i * 4 + c]) - Int(b.pixels[i * 4 + c])) > copyTolerance { same = false }
            if same { matching += 1 }
        }
        guard considered > 0, painted > 0 else { return 0 }
        return Double(matching) / Double(considered)
    }

    static func canonical(_ path: String) -> String {
        var value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("file://"), let url = URL(string: value) { value = url.path }
        value = (value as NSString).expandingTildeInPath
        return URL(fileURLWithPath: value).standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
    }
}
