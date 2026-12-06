import Darwin
import Foundation

/// On-disk metadata used to detect external cross-process writes to a JSON store file.
struct DiskFileStamp: Equatable, Sendable {
    var modified: Date?
    var size: Int?
    var inode: Int?
}

/// Advisory `flock`-locked, atomic-rename JSON persistence with per-key on-disk stamp caching.
/// Shared by `SkillMemory` and `AppAtlas` so concurrent host processes never clobber updates.
final class LockedJSONStore<Value: Codable & Sendable>: @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()
    private var cache: [String: (value: Value, stamp: DiskFileStamp?)] = [:]

    init(directory: String) {
        self.directory = URL(fileURLWithPath: directory)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    func fileURL(for key: String) -> URL {
        directory.appendingPathComponent(key + ".json")
    }

    private func stamp(at url: URL) -> DiskFileStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return DiskFileStamp(
            modified: attrs[.modificationDate] as? Date,
            size: (attrs[.size] as? NSNumber)?.intValue,
            inode: (attrs[.systemFileNumber] as? NSNumber)?.intValue
        )
    }

    private func exclusiveUnlocked<T>(_ key: String, _ body: () -> T) -> T {
        let lockURL = directory.appendingPathComponent("." + key + ".lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        var locked = false
        if fd >= 0 {
            var r: Int32
            repeat { r = flock(fd, LOCK_EX) } while r != 0 && errno == EINTR
            locked = r == 0
        }
        defer {
            if locked { flock(fd, LOCK_UN) }
            if fd >= 0 { close(fd) }
        }
        return body()
    }

    private func loadUnlocked(_ key: String, defaultValue: () -> Value, sanitize: ((Value) -> Value)?) -> Value {
        let url = fileURL(for: key)
        let current = stamp(at: url)
        if let cached = cache[key], cached.stamp == current { return cached.value }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let decoded = (try? Data(contentsOf: url)).flatMap { try? dec.decode(Value.self, from: $0) }
        let raw = decoded ?? defaultValue()
        let value = sanitize?(raw) ?? raw
        cache[key] = (value, current)
        return value
    }

    private func storeUnlocked(_ key: String, _ rawValue: Value, sanitize: ((Value) -> Value)?) {
        let value = sanitize?(rawValue) ?? rawValue
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Read the stamp from the temp file before renaming (rename preserves inode, size and mtime).
        let temp = directory.appendingPathComponent(".\(key).\(UUID().uuidString).tmp")
        guard let data = try? enc.encode(value), (try? data.write(to: temp)) != nil else {
            cache[key] = nil
            return
        }
        let written = stamp(at: temp)
        guard rename(temp.path, fileURL(for: key).path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            cache[key] = nil
            return
        }
        cache[key] = (value, written)
    }

    func load(_ key: String, defaultValue: () -> Value, sanitize: ((Value) -> Value)? = nil) -> Value {
        lock.withLock { loadUnlocked(key, defaultValue: defaultValue, sanitize: sanitize) }
    }

    @discardableResult
    func modify<R>(
        _ key: String,
        defaultValue: () -> Value,
        sanitize: ((Value) -> Value)? = nil,
        _ body: (inout Value) -> (save: Bool, result: R)
    ) -> R {
        lock.withLock {
            exclusiveUnlocked(key) {
                var value = loadUnlocked(key, defaultValue: defaultValue, sanitize: sanitize)
                let (shouldSave, result) = body(&value)
                if shouldSave { storeUnlocked(key, value, sanitize: sanitize) }
                return result
            }
        }
    }

    func listKeys() -> [String] {
        lock.withLock {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            return files.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }
        }
    }
}
