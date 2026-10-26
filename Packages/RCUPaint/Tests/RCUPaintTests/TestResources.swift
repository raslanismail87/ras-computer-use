import Foundation

/// Local resources some tests use when a developer points at them; without them those tests are skipped.
enum TestResources {
    /// A reference picture for the full planner runs (`RCUPAINT_REFERENCE=/path/to/picture.png`).
    static let reference: String? = existing(ProcessInfo.processInfo.environment["RCUPAINT_REFERENCE"])
    /// A layered Krita document for the reader's integration test (`RCUPAINT_KRA=/path/to/document.kra`).
    static let kra: String? = existing(ProcessInfo.processInfo.environment["RCUPAINT_KRA"])
    /// Where tests write previews and debug rasters (`RCUPAINT_SCRATCH`, else a folder in the temporary directory).
    static let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["RCUPAINT_SCRATCH"]
        ?? FileManager.default.temporaryDirectory.appendingPathComponent("rcupaint-scratch").path)

    private static func existing(_ path: String?) -> String? {
        guard let path = path.map({ ($0 as NSString).expandingTildeInPath }), FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }
}
