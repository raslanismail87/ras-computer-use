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
    }

    private static let state = StateBox()

    public struct AcquiredSlot: Equatable, Sendable {
        public let index: Int
        public let binaryPath: String
        public let lockFD: Int32
        public let reused: Bool

        public init(index: Int, binaryPath: String, lockFD: Int32, reused: Bool) {
            self.index = index
            self.binaryPath = binaryPath
            self.lockFD = lockFD
            self.reused = reused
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
            let pool = directory.resolvingSymlinksInPath()
            let file = URL(fileURLWithPath: ownResolved)
            let pooled = (0..<slotCount).contains { file.lastPathComponent == slotName(for: $0) }
            let single = file.lastPathComponent == name(for: getpid())
            if currentExec == ownResolved, file.deletingLastPathComponent().path == pool.path, single || pooled {
                if pooled, let rawFD = env[slotFDVariable], let fd = Int32(rawFD), fd >= 3 {
                    // Keep the lock fd open until process exit (kernel releases flock atomically even on SIGKILL),
                    // and mark CLOEXEC so child processes release this slot automatically.
                    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                    return
                }
                guard single else { return }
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
        }
        guard let source = currentExec else { return }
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
                execv(slot.binaryPath, CommandLine.unsafeArgv)
                let reason = String(cString: strerror(errno))
                unsetenv(variable)
                unsetenv(slotFDVariable)
                unlink(slot.binaryPath + ".stamp")
                close(slot.lockFD)
                serverLog("runs from \(source): starting pooled slot \(slot.index) failed (\(reason))")
                return
            }
            close(slot.lockFD)
        }

        relaunchLegacy(source: source, in: dir)
    }

    public static func usePool(environment: [String: String]) -> Bool {
        environment[poolVariable] != "0"
    }

    public static func slotName(for index: Int) -> String { slotPrefix + String(index) }

    public static func stamp(forPath path: String) -> String? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return "\(st.st_dev):\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec)"
    }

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
                return AcquiredSlot(index: index, binaryPath: binaryPath, lockFD: fd, reused: true)
            }
            if populateSlot(source: source, binaryPath: binaryPath, stampPath: stampPath, stamp: sourceStamp, dir: dir, base: base) {
                return AcquiredSlot(index: index, binaryPath: binaryPath, lockFD: fd, reused: false)
            }
            close(fd)
            return nil
        }
        return nil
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

    private static func relaunchLegacy(source: String, in dir: URL) {
        let target = dir.appendingPathComponent(name(for: getpid())).path
        unlink(target)
        guard clonefile(source, target, 0) == 0 || (try? FileManager.default.copyItem(atPath: source, toPath: target)) != nil else {
            serverLog("runs from \(source): its binary could not be copied to \(target)")
            return
        }
        setenv(variable, target, 1)
        unsetenv(slotFDVariable)
        execv(target, CommandLine.unsafeArgv)
        let reason = String(cString: strerror(errno))
        unsetenv(variable)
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

func serverLog(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}
