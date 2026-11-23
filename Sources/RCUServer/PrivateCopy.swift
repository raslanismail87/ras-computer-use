import Darwin
import Foundation

/// ScreenCaptureKit's daemon (replayd) takes the processes of one executable path for one client. When one of them
/// ends while another holds a capture connection, it refuses that path from then on: the survivor's framework retries
/// its connection nonstop, and every capture by any process of that path times out, until the survivor ends too. Each
/// session keeps a server of this binary running beside other sessions' servers and command-line runs, so a server runs
/// from a clone of its own (an APFS clone shares the binary's data): no other process has its path.
public enum PrivateCopy {
    /// Set in the clone's environment to its own path.
    static let variable = "RCU_PRIVATE_COPY"
    static let prefix = "rcu-"

    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ras-computer-use/servers", isDirectory: true)
    }

    nonisolated(unsafe) private static var ownPath: String?

    /// Runs this process on from a private clone of its binary: the same pid, arguments and standard streams, so the host
    /// notices nothing. In the clone, its file is removed when the process exits. Returns when the process stays where
    /// it is: it is the clone already, or no clone could be made (it then runs as before).
    public static func relaunch() {
        if let own = ProcessInfo.processInfo.environment[variable] {
            // The file must stay while the process runs: macOS checks it on disk before allowing screen capture.
            ownPath = own
            atexit { if let path = PrivateCopy.ownPath { unlink(path) } }
            return
        }
        guard let source = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { return }
        let dir = directory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            serverLog("runs from \(source): no folder for a private copy (\(error.localizedDescription))")
            return
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in stale(names, alive: isRunning) { unlink(dir.appendingPathComponent(name).path) }
        let target = dir.appendingPathComponent(name(for: getpid())).path
        unlink(target)
        guard clonefile(source, target, 0) == 0 || (try? FileManager.default.copyItem(atPath: source, toPath: target)) != nil else {
            serverLog("runs from \(source): its binary could not be copied to \(target)")
            return
        }
        setenv(variable, target, 1)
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
