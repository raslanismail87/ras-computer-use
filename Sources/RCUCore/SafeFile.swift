import Darwin
import Foundation

/// Typed errors returned by `SafeFile` when refusing or failing to read a local file.
public enum SafeFileError: Error, Sendable, Equatable {
    case emptyPath
    case environmentFile(String)
    case symlink(String)
    case notFound(String)
    case openFailed(String, String)
    case statFailed(String)
    case notRegularFile(String)
    case wrongOwner(String)
    case insecurePermissions(String)
    case holdsKeys(String)
    case tooLarge(String, Int)
    case invalidUTF8(String)
}

/// Safe local file reading using `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` and `fstat(fd)` so
/// every security check runs on the opened descriptor rather than a TOCTOU-vulnerable path.
public enum SafeFile {
    /// Expands `~` and standardizes `.` / `..` / redundant `/` segments for consistent path keys.
    public static func standardize(_ path: String) -> String {
        ((path as NSString).expandingTildeInPath as NSString).standardizingPath
    }

    /// Reads raw bytes from a regular file owned by the current user, refusing symlinks, special files,
    /// files above `maxBytes`, and (unless `allowEnvFile` is true) environment/key files.
    public static func readData(
        at path: String,
        maxBytes: Int,
        keyFiles: [String] = [],
        requirePrivateMode: Bool = false,
        allowEnvFile: Bool = false
    ) throws -> Data {
        let expanded = (path as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { throw SafeFileError.emptyPath }
        if !allowEnvFile {
            let name = (expanded as NSString).lastPathComponent.lowercased()
            if name == ".env" || name.hasPrefix(".env.") {
                throw SafeFileError.environmentFile(path)
            }
        }
        let fd = open(expanded, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ELOOP { throw SafeFileError.symlink(path) }
            if code == ENOENT { throw SafeFileError.notFound(path) }
            throw SafeFileError.openFailed(path, String(cString: strerror(code)))
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw SafeFileError.statFailed(path) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw SafeFileError.notRegularFile(path) }
        guard info.st_uid == getuid() else { throw SafeFileError.wrongOwner(path) }
        if requirePrivateMode, (info.st_mode & 0o077) != 0 {
            throw SafeFileError.insecurePermissions(path)
        }
        if !keyFiles.isEmpty {
            let holdsKeys = keyFiles.contains { keyFile in
                var key = stat()
                return stat((keyFile as NSString).expandingTildeInPath, &key) == 0
                    && key.st_dev == info.st_dev
                    && key.st_ino == info.st_ino
            }
            if holdsKeys { throw SafeFileError.holdsKeys(path) }
        }
        guard info.st_size <= maxBytes else { throw SafeFileError.tooLarge(path, maxBytes) }
        let data = (try? handle.read(upToCount: maxBytes + 1)) ?? Data()
        guard data.count <= maxBytes else { throw SafeFileError.tooLarge(path, maxBytes) }
        return data
    }

    /// Reads UTF-8 text via `readData` and strips any leading UTF-8 BOM (`\u{FEFF}`).
    public static func readUTF8(
        at path: String,
        maxBytes: Int,
        keyFiles: [String] = [],
        requirePrivateMode: Bool = false,
        allowEnvFile: Bool = false
    ) throws -> String {
        let data = try readData(
            at: path,
            maxBytes: maxBytes,
            keyFiles: keyFiles,
            requirePrivateMode: requirePrivateMode,
            allowEnvFile: allowEnvFile
        )
        guard let text = String(data: data, encoding: .utf8) else {
            throw SafeFileError.invalidUTF8(path)
        }
        return text.unicodeScalars.first == "\u{FEFF}"
            ? String(String.UnicodeScalarView(text.unicodeScalars.dropFirst()))
            : text
    }
}
