import Darwin
import Foundation

public enum Secrets {
    private static let policies = ["RCU_PRIVACY_CEILING", "RCU_ATTENTION"]

    public static func policy(environment: [String: String] = ProcessInfo.processInfo.environment,
                              home: String = NSHomeDirectory()) -> [String: String] {
        let root = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? home + "/.config"
        var settings = [String: String]()
        for name in ["config.env", "config.toml"] {
            let fd = open(root + "/ras-computer-use/" + name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { continue }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
                  st.st_mode & 0o022 == 0, st.st_size <= 1 << 20,
                  let bytes = try? file.read(upToCount: 1 << 20), let raw = String(data: bytes, encoding: .utf8) else { continue }
            for line in raw.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                var key = parts[0].trimmingCharacters(in: .whitespaces)
                if key.hasPrefix("export ") { key = String(key.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
                if policies.contains(key) {
                    settings[key] = parts[1].prefix { $0 != "#" }.trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t"))
                }
            }
        }
        for key in policies where environment[key] != nil { settings[key] = environment[key] }
        return settings
    }
}
