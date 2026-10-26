import Foundation

public enum TrialStoreError: Error, Equatable, CustomStringConvertible {
    case missingAttemptId
    case invalidIdentifier(String)
    case alreadyExists(path: String)
    case duplicateAttemptId(String, existing: String)
    case io(path: String, message: String)
    case unreadable(path: String, message: String)

    public var description: String {
        switch self {
        case .missingAttemptId: return "record NOT stored: it has no attempt identity"
        case .invalidIdentifier(let s): return "record NOT stored: \"\(s)\" is not a safe identifier (letters, digits, . _ -)"
        case .alreadyExists(let path): return "record NOT stored: \(path) already exists and is never replaced; retry with a new attempt id"
        case .duplicateAttemptId(let id, let existing): return "record NOT stored: attempt id \(id) is already used by \(existing); retry with a new attempt id"
        case .io(let path, let message): return "record NOT stored: \(path): \(message)"
        case .unreadable(let path, let message): return "\(path) is not a readable trial record: \(message)"
        }
    }
}

/// A record together with where it was found. `id` is the attempt identity, or the record's path relative to the
/// suite root for schema 1 records (their trial numbers are not unique: `results/plugin/G7-5.json` and
/// `history/build-G-protocol/G7-5.json` are different attempts).
public struct StoredTrial: Sendable, Equatable {
    public var id: String
    public var path: String
    public var record: TrialRecord

    public init(id: String, path: String, record: TrialRecord) {
        self.id = id; self.path = path; self.record = record
    }
}

/// Append-only storage of attempts under a suite root: `results/<arm>/<attempt id>.json`, artifacts copied to
/// `artifacts/<attempt id>/`, reset markers in `sandbox/.resets/`. Nothing here replaces an existing file.
public struct TrialStore: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public static func encode(_ record: TrialRecord) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(record)
    }

    public static func decode(_ data: Data) throws -> TrialRecord {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(TrialRecord.self, from: data)
    }

    /// Writes a new attempt. Fails without touching any existing file when the identity is taken.
    @discardableResult
    public func write(_ record: TrialRecord) throws -> URL {
        guard let id = record.attemptId else { throw TrialStoreError.missingAttemptId }
        guard TrialRecorder.isValidIdentifier(record.task) else { throw TrialStoreError.invalidIdentifier(record.task) }
        try checkAvailable(attemptId: id, arm: record.arm)
        let dir = root.appendingPathComponent("results").appendingPathComponent(record.arm)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            throw TrialStoreError.io(path: dir.path, message: error.localizedDescription)
        }
        let data: Data
        do { data = try Self.encode(record) } catch { throw TrialStoreError.io(path: dir.path, message: "encoding failed: \(error)") }
        let target = dir.appendingPathComponent(id + ".json")
        try Self.createExclusively(target, data: data)
        return target
    }

    /// Fails when the identity is unsafe or already used by a stored attempt (in any arm or history folder).
    public func checkAvailable(attemptId id: String, arm: String) throws {
        for s in [id, arm] where !TrialRecorder.isValidIdentifier(s) { throw TrialStoreError.invalidIdentifier(s) }
        let own = "results/\(arm)/\(id).json"
        if FileManager.default.fileExists(atPath: root.appendingPathComponent(own).path) {
            throw TrialStoreError.alreadyExists(path: root.appendingPathComponent(own).path)
        }
        if let existing = existingFile(named: id + ".json", except: own) { throw TrialStoreError.duplicateAttemptId(id, existing: existing) }
    }

    /// Creates a new file with the given bytes, refusing to replace an existing one.
    public static func writeNew(_ data: Data, to url: URL) throws { try createExclusively(url, data: data) }

    /// Copies each artifact into `artifacts/<attempt id>/` and returns the copies' paths relative to the root.
    public func retain(artifacts: [URL], attemptId: String) throws -> [String] {
        guard TrialRecorder.isValidIdentifier(attemptId) else { throw TrialStoreError.invalidIdentifier(attemptId) }
        let parent = root.appendingPathComponent("artifacts")
        let dir = parent.appendingPathComponent(attemptId)
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {
            throw TrialStoreError.alreadyExists(path: dir.path)
        } catch {
            if FileManager.default.fileExists(atPath: dir.path) { throw TrialStoreError.alreadyExists(path: dir.path) }
            throw TrialStoreError.io(path: dir.path, message: error.localizedDescription)
        }
        var kept: [String] = []
        for source in artifacts {
            let data: Data
            do { data = try Data(contentsOf: source) } catch { throw TrialStoreError.io(path: source.path, message: error.localizedDescription) }
            let target = dir.appendingPathComponent(source.lastPathComponent)
            try Self.createExclusively(target, data: data)
            kept.append("artifacts/\(attemptId)/\(source.lastPathComponent)")
        }
        return kept
    }

    public func markReset(task: String, at date: Date) throws {
        guard TrialRecorder.isValidIdentifier(task) else { throw TrialStoreError.invalidIdentifier(task) }
        let dir = root.appendingPathComponent("sandbox/.resets")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        try enc.encode(["task": task, "resetAt": ISO8601DateFormatter().string(from: date)])
            .write(to: dir.appendingPathComponent(task + ".json"), options: .atomic)
    }

    public func lastReset(task: String) -> Date? {
        guard TrialRecorder.isValidIdentifier(task),
              let data = try? Data(contentsOf: root.appendingPathComponent("sandbox/.resets/\(task).json")),
              let object = try? JSONDecoder().decode([String: String].self, from: data), let at = object["resetAt"] else { return nil }
        return ISO8601DateFormatter().date(from: at)
    }

    /// Every `.json` record under the given directories, in path order.
    public static func load(from directories: [URL], relativeTo root: URL) throws -> [StoredTrial] {
        let fm = FileManager.default
        var files: [URL] = []
        for dir in directories {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir) else { continue }
            if !isDir.boolValue { files.append(dir); continue }
            let names = fm.enumerator(atPath: dir.path)?.compactMap { $0 as? String } ?? []
            files += names.filter { $0.hasSuffix(".json") && !$0.split(separator: "/").contains { $0.hasPrefix(".") } }
                .map { dir.appendingPathComponent($0) }
        }
        let base = root.standardizedFileURL.path + "/"
        return try files.map(\.standardizedFileURL).sorted { $0.path < $1.path }.map { url in
            let record: TrialRecord
            do { record = try decode(Data(contentsOf: url)) } catch {
                throw TrialStoreError.unreadable(path: url.path, message: String(describing: error))
            }
            let relative = url.path.hasPrefix(base) ? String(url.path.dropFirst(base.count)) : url.path
            return StoredTrial(id: record.attemptId ?? relative, path: relative, record: record)
        }
    }

    /// An attempt file of the same name elsewhere in the results or history (the own path is left to `link`).
    private func existingFile(named name: String, except own: String) -> String? {
        let fm = FileManager.default
        for top in ["results", "history"] {
            var isDir: ObjCBool = false
            let dir = root.appendingPathComponent(top)
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue, let files = fm.enumerator(atPath: dir.path) else { continue }
            for case let relative as String in files where (relative as NSString).lastPathComponent == name && top + "/" + relative != own {
                return top + "/" + relative
            }
        }
        return nil
    }

    /// Writes the bytes to a temporary sibling and hard-links it into place: `link` fails when the target exists, so
    /// an existing file is never replaced and a reader never sees a partial record.
    private static func createExclusively(_ target: URL, data: Data) throws {
        let dir = target.deletingLastPathComponent()
        let temp = dir.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        do { try data.write(to: temp, options: .withoutOverwriting) } catch {
            throw TrialStoreError.io(path: dir.path, message: error.localizedDescription)
        }
        defer { unlink(temp.path) }
        guard link(temp.path, target.path) == 0 else {
            let code = errno
            if code == EEXIST { throw TrialStoreError.alreadyExists(path: target.path) }
            throw TrialStoreError.io(path: target.path, message: String(cString: strerror(code)))
        }
    }
}
