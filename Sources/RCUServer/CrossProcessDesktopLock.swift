import Darwin
import Dispatch
import Foundation
import RCUCore

/// Cross-process exclusive desktop lock backed by `flock(2)` on a user-owned lock file under
/// `~/Library/Application Support/ras-computer-use/locks/` (outside `Caches`, so cache eviction cannot split inodes).
///
/// Uses `DispatchSource.FileSystemEvent.funlock` with an immediate post-arm `LOCK_NB` retry to close the missed-wakeup
/// window, plus `.rename`/`.delete` inode tracking, `OperationSignal` revocation wakeup, and a bounded reconciliation
/// timer. Writes an advisory `desktop.owner.json` containing only process/operation metadata (never user content).
public final class CrossProcessDesktopLock: SystemDesktopLock, @unchecked Sendable {
    public struct OwnerRecord: Codable, Equatable, Sendable {
        public var pid: Int32
        public var operationId: String
        public var generation: UInt64
        public var startedAt: TimeInterval

        public init(pid: Int32, operationId: String, generation: UInt64, startedAt: TimeInterval) {
            self.pid = pid
            self.operationId = operationId
            self.generation = generation
            self.startedAt = startedAt
        }
    }

    public static var defaultDirectory: String {
        if let override = ProcessInfo.processInfo.environment["RCU_LOCKS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return NSHomeDirectory() + "/Library/Application Support/ras-computer-use/locks"
    }

    public static let shared = CrossProcessDesktopLock()
    private static let lockFileName = "desktop.lock"
    private static let ownerFileName = "desktop.owner.json"
    private static let maxOwnerBytes = 16_384

    private enum WaitOutcome {
        case acquired
        case retry
        case reopen
        case cancelled(String)
        case failed(Int32)
    }

    public let directory: String
    private let lock = NSLock()
    private let waitQueue = DispatchQueue(label: "rcu.desktop-lock", qos: .userInitiated)
    private var heldFD: Int32 = -1
    private var heldOperationId: String?

    public init(directory: String = CrossProcessDesktopLock.defaultDirectory) {
        self.directory = directory
    }

    deinit {
        let fd = lock.withLock { () -> Int32 in
            defer { heldFD = -1; heldOperationId = nil }
            return heldFD
        }
        if fd >= 0 {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
    }

    /// Reads the latest advisory owner metadata from a verified private directory without following symlinks or
    /// blocking on FIFOs, or returns `nil` when unlocked/unreadable.
    public static func currentOwner(directory: String = defaultDirectory) -> OwnerRecord? {
        guard let dirFD = try? openVerifiedDirectory(directory, createIfMissing: false) else { return nil }
        defer { close(dirFD) }
        return readOwner(in: dirFD)
    }

    /// Monotonic mutation generation recorded when the desktop lock is acquired (`0` if never recorded).
    public static func currentMutationGeneration(directory: String = defaultDirectory) -> UInt64 {
        currentOwner(directory: directory)?.generation ?? 0
    }

    public func acquire(operationId: String, signal: OperationSignal) async throws {
        try signal.check()
        try Task.checkCancellation()
        let dirFD = try Self.openVerifiedDirectory(directory, createIfMissing: true)
        defer { close(dirFD) }

        var fd = try openVerifiedLockFile(in: dirFD)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                if verifyStillCanonical(fd: fd, in: dirFD) {
                    recordHeld(fd: fd, in: dirFD, operationId: operationId)
                    return
                }
                _ = flock(fd, LOCK_UN)
                close(fd)
                fd = try openVerifiedLockFile(in: dirFD)
                continue
            }
            let err = errno
            if err == EINTR { continue }
            guard err == EWOULDBLOCK || err == EAGAIN else {
                close(fd)
                throw DesktopError.failed("desktop lock failed: \(String(cString: strerror(err)))")
            }

            let outcome = await waitForUnlock(fd: fd, signal: signal)
            switch outcome {
            case .acquired:
                if verifyStillCanonical(fd: fd, in: dirFD) {
                    recordHeld(fd: fd, in: dirFD, operationId: operationId)
                    return
                }
                _ = flock(fd, LOCK_UN)
                close(fd)
                fd = try openVerifiedLockFile(in: dirFD)
            case .retry:
                continue
            case .reopen:
                close(fd)
                fd = try openVerifiedLockFile(in: dirFD)
            case .cancelled(let reason):
                close(fd)
                if signal.isRevoked {
                    throw DesktopError.cancelled(reason)
                }
                throw CancellationError()
            case .failed(let code):
                close(fd)
                throw DesktopError.failed("desktop lock wait failed: \(String(cString: strerror(code)))")
            }
        }
    }

    public func release(operationId: String) async {
        let fd: Int32 = lock.withLock {
            guard heldFD >= 0, heldOperationId == operationId else { return -1 }
            let current = heldFD
            heldFD = -1
            heldOperationId = nil
            return current
        }
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
    }

    private func recordHeld(fd: Int32, in dirFD: Int32, operationId: String) {
        let prevGen = Self.readOwner(in: dirFD)?.generation ?? 0
        let record = OwnerRecord(
            pid: getpid(),
            operationId: operationId,
            generation: prevGen &+ 1,
            startedAt: Date().timeIntervalSince1970
        )
        if let data = try? JSONEncoder().encode(record) {
            let tmpName = "\(Self.ownerFileName).tmp.\(getpid()).\(UUID().uuidString.prefix(8))"
            let tmpFD = openat(dirFD, tmpName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if tmpFD >= 0 {
                let written = Self.writeAll(fd: tmpFD, data: data)
                _ = fchmod(tmpFD, 0o600)
                close(tmpFD)
                if written {
                    if renameat(dirFD, tmpName, dirFD, Self.ownerFileName) != 0 {
                        _ = unlinkat(dirFD, tmpName, 0)
                    }
                } else {
                    _ = unlinkat(dirFD, tmpName, 0)
                }
            }
        }
        lock.withLock {
            heldFD = fd
            heldOperationId = operationId
        }
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
    }

    private static func openVerifiedDirectory(_ path: String, createIfMissing: Bool) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var dirFD = open(path, flags)
        if dirFD < 0 && errno == ENOENT && createIfMissing {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            dirFD = open(path, flags)
        }
        guard dirFD >= 0 else {
            throw DesktopError.failed("cannot open desktop lock directory: \(String(cString: strerror(errno)))")
        }
        var st = stat()
        guard fstat(dirFD, &st) == 0 else {
            let code = errno
            close(dirFD)
            throw DesktopError.failed("cannot stat desktop lock directory: \(String(cString: strerror(code)))")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
            close(dirFD)
            throw DesktopError.failed("desktop lock directory has unexpected file type or owner")
        }
        guard (st.st_mode & 0o022) == 0 else {
            close(dirFD)
            throw DesktopError.failed("desktop lock directory is group- or world-writable")
        }
        if createIfMissing && (st.st_mode & 0o077) != 0 {
            if fchmod(dirFD, 0o700) != 0 {
                let code = errno
                close(dirFD)
                throw DesktopError.failed("cannot tighten desktop lock directory permissions: \(String(cString: strerror(code)))")
            }
        }
        return dirFD
    }

    private static func readOwner(in dirFD: Int32) -> OwnerRecord? {
        let fd = openat(dirFD, ownerFileName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              st.st_size >= 0,
              st.st_size <= maxOwnerBytes else {
            return nil
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count <= maxOwnerBytes {
            let n = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            data.append(contentsOf: buffer.prefix(n))
        }
        guard data.count <= maxOwnerBytes else { return nil }
        return try? JSONDecoder().decode(OwnerRecord.self, from: data)
    }

    private func openVerifiedLockFile(in dirFD: Int32) throws -> Int32 {
        let fd = openat(dirFD, Self.lockFileName, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw DesktopError.failed("cannot open desktop lock: \(String(cString: strerror(errno)))")
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let code = errno
            close(fd)
            throw DesktopError.failed("cannot stat desktop lock: \(String(cString: strerror(code)))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else {
            close(fd)
            throw DesktopError.failed("desktop lock has unexpected file type or owner")
        }
        return fd
    }

    private func verifyStillCanonical(fd: Int32, in dirFD: Int32) -> Bool {
        var fdStat = stat()
        var pathStat = stat()
        guard fstat(fd, &fdStat) == 0,
              fstatat(dirFD, Self.lockFileName, &pathStat, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        return fdStat.st_dev == pathStat.st_dev && fdStat.st_ino == pathStat.st_ino
    }

    private func waitForUnlock(fd: Int32, signal: OperationSignal) async -> WaitOutcome {
        final class WaitState: @unchecked Sendable {
            private enum Phase {
                case pending
                case waiting(CheckedContinuation<WaitOutcome, Never>)
                case resolved(WaitOutcome)
            }

            private let lock = NSLock()
            private var phase: Phase = .pending
            private var source: (any DispatchSourceFileSystemObject)?
            private var timer: DispatchWorkItem?
            private var revocationToken: UUID?

            func install(_ continuation: CheckedContinuation<WaitOutcome, Never>) -> Bool {
                let early: WaitOutcome? = lock.withLock {
                    switch phase {
                    case .pending:
                        phase = .waiting(continuation)
                        return nil
                    case .resolved(let outcome):
                        return outcome
                    case .waiting:
                        return nil
                    }
                }
                if let early {
                    continuation.resume(returning: early)
                    return false
                }
                return true
            }

            func attach(source src: any DispatchSourceFileSystemObject, timer t: DispatchWorkItem) -> Bool {
                let active: Bool = lock.withLock {
                    guard case .waiting = phase else { return false }
                    self.source = src
                    self.timer = t
                    return true
                }
                if !active {
                    t.cancel()
                    src.cancel()
                }
                return active
            }

            func attach(revocationToken token: UUID?, signal: OperationSignal) {
                guard let token else { return }
                let active: Bool = lock.withLock {
                    guard case .waiting = phase else { return false }
                    self.revocationToken = token
                    return true
                }
                if !active {
                    signal.removeRevocationWaiter(token)
                }
            }

            func finish(_ outcome: WaitOutcome, signal: OperationSignal) {
                let (c, src, t, tok): (CheckedContinuation<WaitOutcome, Never>?, (any DispatchSourceFileSystemObject)?, DispatchWorkItem?, UUID?) = lock.withLock {
                    let cont: CheckedContinuation<WaitOutcome, Never>?
                    switch phase {
                    case .pending:
                        cont = nil
                        phase = .resolved(outcome)
                    case .waiting(let existing):
                        cont = existing
                        phase = .resolved(outcome)
                    case .resolved:
                        return (nil, nil, nil, nil)
                    }
                    defer { source = nil; timer = nil; revocationToken = nil }
                    return (cont, source, timer, revocationToken)
                }
                t?.cancel()
                src?.cancel()
                signal.removeRevocationWaiter(tok)
                c?.resume(returning: outcome)
            }
        }

        let state = WaitState()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<WaitOutcome, Never>) in
                guard state.install(c) else { return }

                if let reason = signal.revocationReason {
                    state.finish(.cancelled(reason), signal: signal)
                    return
                }
                if Task.isCancelled {
                    state.finish(.cancelled("cancelled"), signal: signal)
                    return
                }

                let dupFd = fcntl(fd, F_DUPFD_CLOEXEC, 0)
                guard dupFd >= 0 else {
                    state.finish(.failed(errno), signal: signal)
                    return
                }
                let src = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: dupFd,
                    eventMask: [.funlock, .rename, .delete],
                    queue: waitQueue
                )
                src.setEventHandler {
                    let flags = src.data
                    if flags.contains(.delete) || flags.contains(.rename) {
                        state.finish(.reopen, signal: signal)
                    } else {
                        state.finish(.retry, signal: signal)
                    }
                }
                // The dispatch source owns its duplicated descriptor and closes it only after cancellation completes,
                // avoiding FD-reuse races when the caller closes/replaces `fd` right after this wait resumes (R2-06).
                src.setCancelHandler {
                    close(dupFd)
                }
                let timer = DispatchWorkItem {
                    state.finish(.retry, signal: signal)
                }
                // Activate before attaching so every created source is balanced and `src.cancel()` always invokes
                // the cancel handler even when `attach` rejects an already-resolved wait state.
                src.resume()
                guard state.attach(source: src, timer: timer) else { return }

                let token = signal.addRevocationWaiter {
                    state.finish(.cancelled(signal.revocationReason ?? "cancelled"), signal: signal)
                }
                state.attach(revocationToken: token, signal: signal)

                waitQueue.asyncAfter(deadline: .now() + .milliseconds(250), execute: timer)

                // Immediate retry after arming closes the missed-wakeup race between initial LOCK_NB and resume().
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    state.finish(.acquired, signal: signal)
                } else if errno != EWOULDBLOCK && errno != EAGAIN && errno != EINTR {
                    state.finish(.failed(errno), signal: signal)
                }
            }
        } onCancel: {
            state.finish(.cancelled("cancelled"), signal: signal)
        }
    }
}
