import Darwin
import Dispatch
import Foundation

/// ScreenCaptureKit's daemon (replayd) takes the processes of one executable path for one client. When one of them
/// ends while another holds a capture connection, it refuses that path from then on: the survivor's framework retries
/// its connection nonstop, and every capture by any process of that path times out, until the survivor ends too. Each
/// session keeps a server of this binary running beside other sessions' servers and command-line runs, so a server runs
/// from a clone of its own (an APFS clone shares the binary's data): no other process has its path.
///
/// Cold first-exec of a fresh binary inode incurs ~280 ms of macOS code-signature trust validation, whereas re-execing
/// a previously validated path takes ~10 ms. A small reusable `flock`-locked slot pool (`slot-0`..`slot-15`) keeps each
/// concurrent session on its own exclusive path (the lock fd crosses `execv` and is released atomically by the kernel
/// even on `SIGKILL`) while reusing already-validated inodes across sequential sessions.
public enum PrivateCopy {
    /// Set in the clone's environment to its own path.
    public static let variable = "RCU_PRIVATE_COPY"
    /// Set in a pooled clone's environment to the inherited non-CLOEXEC `flock` file descriptor number.
    public static let slotFDVariable = "RCU_PRIVATE_SLOT_FD"
    /// Escape hatch: set `RCU_PRIVATE_COPY_POOL=0` to disable slot reuse and use fresh `rcu-<pid>` copies.
    public static let poolVariable = "RCU_PRIVATE_COPY_POOL"
    /// Persisted across `execv`: resolved path to the source executable that spawned this private copy.
    public static let sourceVariable = "RCU_PRIVATE_SOURCE"
    /// Persisted across `execv`: `dev:ino:size:mtime_sec:mtime_nsec` stamp of the running source binary.
    public static let sourceStampVariable = "RCU_PRIVATE_SOURCE_STAMP"
    /// Persisted across `execv`: index of the pooled slot (`0..<slotCount`) currently running.
    public static let slotIndexVariable = "RCU_PRIVATE_SLOT_INDEX"
    /// Kill switch: set `RCU_HOT_RELOAD=0` to disable automatic zero-restart hot-reload.
    public static let hotReloadVariable = "RCU_HOT_RELOAD"
    /// Set to `"1"` across a hot-reload `execv` so the new image knows it replaced a live server.
    public static let hotReloadHandoffVariable = "RCU_HOT_RELOAD_HANDOFF"
    /// Inherited non-CLOEXEC FD carrying the JSON-encoded hot-reload handoff payload.
    public static let handoffFDVariable = "RCU_HANDOFF_FD"

    static let prefix = "rcu-"
    static let slotPrefix = "slot-"
    public static let slotCount = 16

    public static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ras-computer-use/servers", isDirectory: true)
    }

    private final class StateBox: @unchecked Sendable {
        let lock = NSLock()
        var ownPath: String?
        var heldSlotFD: Int32 = -1
        var sourcePath: String?
        var sourceStamp: String?
        var slotIndex: Int?
    }

    private static let state = StateBox()

    public static var currentSourcePath: String? {
        state.lock.withLock { state.sourcePath } ?? ProcessInfo.processInfo.environment[sourceVariable]
    }

    public static var currentSourceStamp: String? {
        state.lock.withLock { state.sourceStamp } ?? ProcessInfo.processInfo.environment[sourceStampVariable]
    }

    public static var currentSlotIndex: Int? {
        state.lock.withLock { state.slotIndex } ?? ProcessInfo.processInfo.environment[slotIndexVariable].flatMap(Int.init)
    }

    public struct AcquiredSlot: Equatable, Sendable {
        public let index: Int
        public let binaryPath: String
        public let lockFD: Int32
        public let reused: Bool
        public let sourceStamp: String

        public init(index: Int, binaryPath: String, lockFD: Int32, reused: Bool, sourceStamp: String = "") {
            self.index = index
            self.binaryPath = binaryPath
            self.lockFD = lockFD
            self.reused = reused
            self.sourceStamp = sourceStamp
        }
    }

    /// Watches `dirname(sourcePath)` via `DispatchSource.makeFileSystemObjectSource` so atomic binary replacements
    /// (`mv -f`) notify the idle reload gate without polling.
    public final class SourceWatcher: @unchecked Sendable {
        private let lock = NSLock()
        private let sourcePath: String
        private let baselineStamp: String
        private var source: (any DispatchSourceFileSystemObject)?
        private var stopped = false

        public init?(sourcePath: String, baselineStamp: String, onChange: @escaping @Sendable () -> Void) {
            let dirPath = URL(fileURLWithPath: sourcePath).deletingLastPathComponent().path
            let dirFD = open(dirPath, O_EVTONLY)
            guard dirFD >= 0 else { return nil }
            _ = fcntl(dirFD, F_SETFD, FD_CLOEXEC)

            self.sourcePath = sourcePath
            self.baselineStamp = baselineStamp

            let queue = DispatchQueue(label: "rcu.mcp.source-watch", qos: .utility)
            let fsSource = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFD,
                eventMask: [.write, .rename],
                queue: queue
            )
            fsSource.setEventHandler { [weak self] in
                guard let self else { return }
                let active = self.lock.withLock { !self.stopped }
                guard active else { return }
                if PrivateCopy.hasSourceChanged(at: self.sourcePath, baselineStamp: self.baselineStamp) {
                    onChange()
                }
            }
            fsSource.setCancelHandler {
                close(dirFD)
            }
            self.source = fsSource
            fsSource.resume()

            // Catch an update that landed between `relaunch()` and watcher registration.
            if PrivateCopy.hasSourceChanged(at: sourcePath, baselineStamp: baselineStamp) {
                queue.async { onChange() }
            }
        }

        public func stop() {
            let activeSource: (any DispatchSourceFileSystemObject)? = lock.withLock {
                guard !stopped else { return nil }
                stopped = true
                let s = source
                source = nil
                return s
            }
            activeSource?.cancel()
        }

        deinit {
            stop()
        }
    }

    /// Runs this process on from a private clone of its binary: the same pid, arguments and standard streams, so the host
    /// notices nothing. Pooled slots keep their validated binary on disk and hold an exclusive kernel `flock` until exit;
    /// legacy per-PID copies remove their file on exit. Returns when the process stays where it is: it is the clone
    /// already, or no clone could be made (it then runs as before).
    public static func relaunch() {
        let env = ProcessInfo.processInfo.environment
        let currentExec = Bundle.main.executableURL?.resolvingSymlinksInPath().path
        if let own = env[variable] {
            let ownResolved = URL(fileURLWithPath: own).resolvingSymlinksInPath().path
            if currentExec == nil || currentExec == ownResolved {
                state.lock.withLock {
                    state.sourcePath = env[sourceVariable]
                    state.sourceStamp = env[sourceStampVariable]
                    state.slotIndex = env[slotIndexVariable].flatMap(Int.init)
                }
                if let rawFD = env[slotFDVariable], let fd = Int32(rawFD), fd >= 3 {
                    // Keep the lock fd open until process exit (kernel releases flock atomically even on SIGKILL),
                    // and mark CLOEXEC so child processes AND hot-reload `execv` release this slot automatically.
                    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                    state.lock.withLock { state.heldSlotFD = fd }
                    return
                }
                // Legacy per-PID copy: the file must stay while the process runs (macOS checks it on disk before allowing
                // screen capture) and is unlinked when this process exits.
                state.lock.withLock { state.ownPath = own }
                atexit {
                    if let path = PrivateCopy.state.lock.withLock({ PrivateCopy.state.ownPath }) {
                        unlink(path)
                    }
                }
                return
            }
            // Descendant process inherited parent's PrivateCopy env vars while running from another binary path:
            // clear them so we do not touch unrelated fds or unlink the parent's binary, then acquire our own slot.
            unsetenv(variable)
            unsetenv(slotFDVariable)
            unsetenv(sourceVariable)
            unsetenv(sourceStampVariable)
            unsetenv(slotIndexVariable)
        }
        guard let source = currentExec else { return }
        let sourceStamp = stamp(forPath: source)
        state.lock.withLock {
            state.sourcePath = source
            state.sourceStamp = sourceStamp
            state.slotIndex = nil
        }
        let dir = directory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            serverLog("runs from \(source): no folder for a private copy (\(error.localizedDescription))")
            return
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in stale(names, alive: isRunning) { unlink(dir.appendingPathComponent(name).path) }

        if usePool(environment: env), let slot = acquireSlot(source: source, in: dir) {
            // Clear FD_CLOEXEC so the exclusive flock survives execv into the slot binary.
            if fcntl(slot.lockFD, F_SETFD, 0) == 0 {
                setenv(variable, slot.binaryPath, 1)
                setenv(slotFDVariable, String(slot.lockFD), 1)
                setenv(sourceVariable, source, 1)
                setenv(sourceStampVariable, slot.sourceStamp, 1)
                setenv(slotIndexVariable, String(slot.index), 1)
                execv(slot.binaryPath, CommandLine.unsafeArgv)
                let reason = String(cString: strerror(errno))
                unsetenv(variable)
                unsetenv(slotFDVariable)
                unsetenv(sourceVariable)
                unsetenv(sourceStampVariable)
                unsetenv(slotIndexVariable)
                unlink(slot.binaryPath + ".stamp")
                close(slot.lockFD)
                serverLog("runs from \(source): starting pooled slot \(slot.index) failed (\(reason))")
                return
            }
            close(slot.lockFD)
        }

        relaunchLegacy(source: source, in: dir, sourceStamp: sourceStamp)
    }

    public static func usePool(environment: [String: String]) -> Bool {
        environment[poolVariable] != "0"
    }

    public static func isHotReloadEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[hotReloadVariable] != "0"
    }

    public static func slotName(for index: Int) -> String { slotPrefix + String(index) }

    /// Captures the source binary's identity (device, inode, size, mtime) so rebuilt binaries invalidate cached slot
    /// clones and trigger hot-reload immediately.
    public static func stamp(forPath path: String) -> String? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return "\(st.st_dev):\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec)"
    }

    /// Fast `stat`-based check whether `sourcePath` is executable and differs from `baselineStamp`.
    static func hasSourceChanged(at sourcePath: String, baselineStamp: String) -> Bool {
        guard access(sourcePath, X_OK) == 0, let current = stamp(forPath: sourcePath) else { return false }
        return current != baselineStamp
    }

    /// Fast `stat` helper for idle checks: returns `true` when hot-reload is enabled and the tracked source binary's
    /// stamp differs from the running image's baseline stamp.
    public static func sourceChanged(
        sourcePath: String? = nil,
        baselineStamp: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard isHotReloadEnabled(environment: environment) else { return false }
        let path = sourcePath ?? environment[sourceVariable] ?? state.lock.withLock { state.sourcePath }
        let expected = baselineStamp ?? environment[sourceStampVariable] ?? state.lock.withLock { state.sourceStamp }
        guard let path, let expected else { return false }
        return hasSourceChanged(at: path, baselineStamp: expected)
    }

    /// Starts watching `dirname(RCU_PRIVATE_SOURCE)` when hot-reload is enabled and source tracking is active.
    public static func startSourceWatcher(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        onChange: @escaping @Sendable () -> Void
    ) -> SourceWatcher? {
        guard isHotReloadEnabled(environment: environment) else { return nil }
        let path = environment[sourceVariable] ?? state.lock.withLock { state.sourcePath }
        let expected = environment[sourceStampVariable] ?? state.lock.withLock { state.sourceStamp }
        guard let path, let expected else { return nil }
        return SourceWatcher(sourcePath: path, baselineStamp: expected, onChange: onChange)
    }

    /// Acquires the lowest unlocked slot (`0..<slotCount`, skipping `excluding` when set), re-cloning `source` only if
    /// the slot binary is absent or its source stamp changed. Caller owns `lockFD` and must close it if not passed
    /// across `execv`. Passing `excluding: currentSlot` guarantees hot-reload rotates to a distinct path for `replayd`.
    public static func acquireSlot(
        source: String,
        in dir: URL = directory,
        slotCount: Int = slotCount,
        excluding excludedIndex: Int? = nil
    ) -> AcquiredSlot? {
        guard let sourceStamp = stamp(forPath: source) else { return nil }
        for index in 0..<slotCount {
            if index == excludedIndex { continue }
            let base = slotName(for: index)
            let lockPath = dir.appendingPathComponent(base + ".lock").path
            let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0 else { continue }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                continue
            }
            let binaryPath = dir.appendingPathComponent(base).path
            let stampPath = dir.appendingPathComponent(base + ".stamp").path
            if isReusableSlot(binaryPath: binaryPath, stampPath: stampPath, expectedStamp: sourceStamp) {
                return AcquiredSlot(index: index, binaryPath: binaryPath, lockFD: fd, reused: true, sourceStamp: sourceStamp)
            }
            if populateSlot(source: source, binaryPath: binaryPath, stampPath: stampPath, stamp: sourceStamp, dir: dir, base: base) {
                return AcquiredSlot(index: index, binaryPath: binaryPath, lockFD: fd, reused: false, sourceStamp: sourceStamp)
            }
            close(fd)
            return nil
        }
        return nil
    }

    /// Writes `data` into a freshly created, immediately unlinked `0600` temp file FD rewound to offset 0 with
    /// `FD_CLOEXEC` cleared so it survives `execv` and leaves no file behind on disk.
    public static func writeHandoffFD(_ data: Data) -> Int32? {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("rcu-handoff-\(getpid())-\(UUID().uuidString)")
            .path
        let fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        unlink(path)

        let wroteAll: Bool = data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return true }
            var offset = 0
            while offset < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        guard wroteAll, lseek(fd, 0, SEEK_SET) == 0, fcntl(fd, F_SETFD, 0) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    /// Reads all bytes from a hot-reload handoff FD and closes it immediately.
    public static func readAndCloseHandoffFD(_ fd: Int32, maxBytes: Int = 64 * 1024 * 1024) -> Data? {
        guard fd >= 3 else { return nil }
        defer { close(fd) }
        guard lseek(fd, 0, SEEK_SET) == 0 else { return nil }

        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            if result.count + n > maxBytes { return nil }
            result.append(contentsOf: chunk[0..<n])
        }
        return result
    }

    private static func isReusableSlot(binaryPath: String, stampPath: String, expectedStamp: String) -> Bool {
        var info = stat()
        guard lstat(binaryPath, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              access(binaryPath, X_OK) == 0 else { return false }
        guard let existing = try? String(contentsOfFile: stampPath, encoding: .utf8) else { return false }
        return existing == expectedStamp
    }

    private static func populateSlot(source: String, binaryPath: String, stampPath: String, stamp: String, dir: URL, base: String) -> Bool {
        let tmpPath = dir.appendingPathComponent("\(base).tmp.\(getpid())").path
        unlink(tmpPath)
        guard clonefile(source, tmpPath, 0) == 0 || (try? FileManager.default.copyItem(atPath: source, toPath: tmpPath)) != nil else {
            unlink(tmpPath)
            return false
        }
        guard rename(tmpPath, binaryPath) == 0 else {
            unlink(tmpPath)
            return false
        }
        do {
            try stamp.write(toFile: stampPath, atomically: true, encoding: .utf8)
        } catch {
            unlink(stampPath)
        }
        return true
    }

    private static func relaunchLegacy(source: String, in dir: URL, sourceStamp: String?) {
        let target = dir.appendingPathComponent(name(for: getpid())).path
        unlink(target)
        guard clonefile(source, target, 0) == 0 || (try? FileManager.default.copyItem(atPath: source, toPath: target)) != nil else {
            serverLog("runs from \(source): its binary could not be copied to \(target)")
            return
        }
        setenv(variable, target, 1)
        setenv(sourceVariable, source, 1)
        if let sourceStamp { setenv(sourceStampVariable, sourceStamp, 1) } else { unsetenv(sourceStampVariable) }
        unsetenv(slotFDVariable)
        unsetenv(slotIndexVariable)
        execv(target, CommandLine.unsafeArgv)
        let reason = String(cString: strerror(errno))
        unsetenv(variable)
        unsetenv(sourceVariable)
        unsetenv(sourceStampVariable)
        unlink(target)
        serverLog("runs from \(source): starting the private copy failed (\(reason))")
    }

    static func name(for pid: pid_t) -> String { prefix + String(pid) }

    /// The copies whose process has ended (killed, so it could not remove its own). A pid the system has given to
    /// another process keeps its file until that process ends.
    static func stale(_ names: [String], alive: (pid_t) -> Bool) -> [String] {
        names.filter { name in
            guard name.hasPrefix(prefix), let pid = pid_t(name.dropFirst(prefix.count)), pid > 0 else { return false }
            return !alive(pid)
        }
    }

    static func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
}
