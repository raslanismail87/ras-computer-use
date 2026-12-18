import AppKit
@preconcurrency import ApplicationServices
import Darwin
import Foundation
import RCUCore

/// Tracks per-PID assistive accessibility attributes (`AXManualAccessibility` / `AXEnhancedUserInterface`)
/// enabled by RCU vs. already enabled externally (e.g. VoiceOver or another assistive tool).
///
/// On Chromium/Electron, enables ONLY `AXManualAccessibility = true` initially and escalates to
/// `AXEnhancedUserInterface = true` only when `hollowContent` persists after 1,200 ms.
/// VoiceOver-safe cleanup unsets ONLY RCU-owned attributes and never touches anything while VoiceOver is active.
///
/// When `lockDirectory` is configured, coordinates multiple RCU processes on the same target PID incarnation using two
/// lock files (`assistive-<pid>-<startUs>.admin` and `.readers`) plus a `.json` set of RCU-owned attribute names.
/// Never upgrades `LOCK_SH` to `LOCK_EX` in place on the same descriptor (which releases the lock first on Darwin).
final class AssistiveClientTracker: @unchecked Sendable {
    enum Attribute: String, Hashable, Sendable, CaseIterable, Codable {
        case manualAccessibility = "AXManualAccessibility"
        case enhancedUserInterface = "AXEnhancedUserInterface"
    }

    enum ReadState: Equatable, Sendable {
        case value(Bool)
        case absent
        case unreadable
        case permissionDenied
    }

    struct Record: Equatable, Sendable {
        var externallyOwned: Set<Attribute> = []
        var rcuOwned: Set<Attribute> = []
        var lastActiveNs: UInt64 = 0
        var startMicros: Int64 = 0
    }

    struct Wiring: Sendable {
        var readState: @Sendable (pid_t, String) -> ReadState
        var writeBool: @Sendable (pid_t, String, Bool) -> Bool
        var isVoiceOverEnabled: @Sendable () -> Bool
        var nowNs: @Sendable () -> UInt64
        var isProcessAlive: @Sendable (pid_t) -> Bool
        var processStartMicros: @Sendable (pid_t) -> Int64

        init(
            readState: @escaping @Sendable (pid_t, String) -> ReadState = Wiring.liveReadState,
            writeBool: @escaping @Sendable (pid_t, String, Bool) -> Bool = Wiring.liveWriteBool,
            isVoiceOverEnabled: @escaping @Sendable () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled },
            nowNs: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
            isProcessAlive: @escaping @Sendable (pid_t) -> Bool = { pid in pid > 0 && kill(pid, 0) == 0 },
            processStartMicros: @escaping @Sendable (pid_t) -> Int64 = Wiring.liveProcessStartMicros
        ) {
            self.readState = readState
            self.writeBool = writeBool
            self.isVoiceOverEnabled = isVoiceOverEnabled
            self.nowNs = nowNs
            self.isProcessAlive = isProcessAlive
            self.processStartMicros = processStartMicros
        }

        /// Convenience initializer for legacy unit tests providing `Bool?` reads and void writes.
        init(
            readBool: @escaping @Sendable (pid_t, String) -> Bool?,
            writeBool: @escaping @Sendable (pid_t, String, Bool) -> Void,
            isVoiceOverEnabled: @escaping @Sendable () -> Bool = { NSWorkspace.shared.isVoiceOverEnabled },
            nowNs: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
            isProcessAlive: @escaping @Sendable (pid_t) -> Bool = { pid in pid > 0 && kill(pid, 0) == 0 },
            processStartMicros: @escaping @Sendable (pid_t) -> Int64 = { _ in 0 }
        ) {
            self.readState = { pid, attr in
                if let b = readBool(pid, attr) { return .value(b) }
                return .absent
            }
            self.writeBool = { pid, attr, val in
                writeBool(pid, attr, val)
                return true
            }
            self.isVoiceOverEnabled = isVoiceOverEnabled
            self.nowNs = nowNs
            self.isProcessAlive = isProcessAlive
            self.processStartMicros = processStartMicros
        }

        static func liveReadState(_ pid: pid_t, _ attr: String) -> ReadState {
            switch AX.attributeResult(AX.app(pid), attr) {
            case .value(let v):
                if let b = AX.boolValue(v) { return .value(b) }
                return .unreadable
            case .absent:
                return .absent
            case .permissionDenied:
                return .permissionDenied
            case .error:
                return .unreadable
            }
        }

        static func liveWriteBool(_ pid: pid_t, _ attr: String, _ value: Bool) -> Bool {
            AX.set(AX.app(pid), attr, value ? kCFBooleanTrue : kCFBooleanFalse) == .success
        }

        static func liveProcessStartMicros(_ pid: pid_t) -> Int64 {
            guard pid > 0 else { return 0 }
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return 0 }
            let tv = info.kp_proc.p_starttime
            return Int64(tv.tv_sec) * 1_000_000 + Int64(tv.tv_usec)
        }
    }

    static var defaultLockDirectory: String {
        if let override = ProcessInfo.processInfo.environment["RCU_LOCKS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        return NSHomeDirectory() + "/Library/Application Support/ras-computer-use/locks"
    }

    private struct SharedMeta: Codable {
        var rcuOwned: Set<String>
    }

    private let wiring: Wiring
    private let lockDirectory: String?
    private let lock = NSLock()
    private let announceLock = NSLock()
    private var records: [pid_t: Record] = [:]
    private var readerFDs: [pid_t: (fd: Int32, startMicros: Int64)] = [:]

    init(wiring: Wiring = Wiring(), lockDirectory: String? = nil) {
        self.wiring = wiring
        self.lockDirectory = lockDirectory
    }

    deinit {
        let fds = lock.withLock { () -> [Int32] in
            defer { readerFDs.removeAll() }
            return readerFDs.values.map(\.fd)
        }
        for fd in fds where fd >= 0 { close(fd) }
    }

    var hasRCUOwned: Bool {
        lock.withLock { records.values.contains { !$0.rcuOwned.isEmpty } }
    }

    func record(for pid: pid_t) -> Record? {
        lock.withLock { records[pid] }
    }

    func touch(pid: pid_t) {
        let now = wiring.nowNs()
        lock.withLock {
            if records[pid] != nil {
                records[pid]?.lastActiveNs = now
            }
        }
    }

    func evict(pid: pid_t) {
        let fd = lock.withLock { () -> Int32? in
            records.removeValue(forKey: pid)
            return readerFDs.removeValue(forKey: pid)?.fd
        }
        if let fd, fd >= 0 { close(fd) }
    }

    /// Announces assistive access once per PID. Returns true iff RCU newly set (or joined as an RCU owner of) at least
    /// one attribute. Serialized across concurrent callers via `announceLock` and across processes via `.admin` lock.
    @discardableResult
    func announce(pid: pid_t, toolkit: String) -> Bool {
        let now = wiring.nowNs()
        let alreadyTracked = lock.withLock { () -> Bool in
            if records[pid] != nil {
                records[pid]?.lastActiveNs = now
                return true
            }
            return false
        }
        if alreadyTracked { return false }

        return announceLock.withLock {
            let recheckNow = wiring.nowNs()
            let tracked = lock.withLock { () -> Bool in
                if records[pid] != nil {
                    records[pid]?.lastActiveNs = recheckNow
                    return true
                }
                return false
            }
            if tracked { return false }

            let startUs = wiring.processStartMicros(pid)
            return withAdminLock(pid: pid, startMicros: startUs) {
                var rec = Record(lastActiveNs: recheckNow, startMicros: startUs)
                var shared = loadSharedMeta(pid: pid, startMicros: startUs)
                let previouslyShared = shared
                var newlyEnabled = false
                let isChromiumFamily = (toolkit == "chromium" || toolkit == "electron")

                if acquireAttribute(.manualAccessibility, pid: pid, record: &rec, shared: &shared) {
                    newlyEnabled = true
                }
                if isChromiumFamily {
                    if case .value(true) = wiring.readState(pid, Attribute.enhancedUserInterface.rawValue) {
                        if shared.contains(Attribute.enhancedUserInterface.rawValue) {
                            rec.rcuOwned.insert(.enhancedUserInterface)
                        } else {
                            rec.externallyOwned.insert(.enhancedUserInterface)
                        }
                    }
                } else {
                    if acquireAttribute(.enhancedUserInterface, pid: pid, record: &rec, shared: &shared) {
                        newlyEnabled = true
                    }
                }

                if !rec.rcuOwned.isEmpty {
                    guard ensureReaderLock(pid: pid, startMicros: startUs) else {
                        // Roll back only attributes we newly enabled (not ones already shared with another reader).
                        for attr in rec.rcuOwned where !previouslyShared.contains(attr.rawValue) {
                            _ = wiring.writeBool(pid, attr.rawValue, false)
                        }
                        return false
                    }
                    saveSharedMeta(shared, pid: pid, startMicros: startUs)
                }

                lock.withLock {
                    if records[pid] == nil {
                        records[pid] = rec
                    }
                }
                return newlyEnabled
            } ?? false
        }
    }

    /// Escalates a Chromium/Electron process to `AXEnhancedUserInterface = true` if `hollowContent` persists after
    /// 1,200 ms. Still respects externally owned attributes, unreadable states, and concurrent RCU readers.
    @discardableResult
    func escalateIfHollow(pid: pid_t, toolkit: String) -> Bool {
        guard toolkit == "chromium" || toolkit == "electron" else { return false }
        let now = wiring.nowNs()
        let alreadyHandled = lock.withLock { () -> Bool in
            guard let rec = records[pid] else { return false }
            return rec.externallyOwned.contains(.enhancedUserInterface) || rec.rcuOwned.contains(.enhancedUserInterface)
        }
        if alreadyHandled { return false }

        return announceLock.withLock {
            let existing = lock.withLock { records[pid] }
            if let existing, existing.externallyOwned.contains(.enhancedUserInterface) || existing.rcuOwned.contains(.enhancedUserInterface) {
                return false
            }
            let startUs = existing?.startMicros ?? wiring.processStartMicros(pid)
            return withAdminLock(pid: pid, startMicros: startUs) {
                var rec = existing ?? Record(lastActiveNs: now, startMicros: startUs)
                var shared = loadSharedMeta(pid: pid, startMicros: startUs)
                let enabled = acquireAttribute(.enhancedUserInterface, pid: pid, record: &rec, shared: &shared)
                if !rec.rcuOwned.isEmpty {
                    guard ensureReaderLock(pid: pid, startMicros: startUs) else {
                        if enabled {
                            _ = wiring.writeBool(pid, Attribute.enhancedUserInterface.rawValue, false)
                        }
                        return false
                    }
                    saveSharedMeta(shared, pid: pid, startMicros: startUs)
                }
                rec.lastActiveNs = now
                lock.withLock { records[pid] = rec }
                return enabled
            } ?? false
        }
    }

    /// Unsets RCU-owned attributes (never externally owned ones), guarded by `!isVoiceOverEnabled()` and (when
    /// cross-process locking is enabled) only when no other RCU reader holds a shared lock on the target incarnation.
    func cleanup(idleOnly: Bool = false, idleTTLSeconds: Double = 60.0) {
        guard !wiring.isVoiceOverEnabled() else { return }
        let now = wiring.nowNs()
        let ttlNs = UInt64(max(0, idleTTLSeconds) * 1_000_000_000)

        announceLock.withLock {
            let candidatesList: [(pid: pid_t, rec: Record, alive: Bool)] = lock.withLock {
                var out: [(pid: pid_t, rec: Record, alive: Bool)] = []
                for (pid, rec) in records {
                    let alive = wiring.isProcessAlive(pid)
                    if !alive {
                        out.append((pid, rec, false))
                        continue
                    }
                    if idleOnly, now >= rec.lastActiveNs, (now - rec.lastActiveNs) < ttlNs {
                        continue
                    }
                    out.append((pid, rec, true))
                }
                return out
            }

            for item in candidatesList {
                let pid = item.pid
                let rec = item.rec
                let cleaned = withAdminLock(pid: pid, startMicros: rec.startMicros) { () -> Bool in
                    let checkNow = wiring.nowNs()
                    let removed: Record? = lock.withLock {
                        guard let current = records[pid], current.startMicros == rec.startMicros else { return nil }
                        // Preserve any record touched concurrently after candidate selection (R2-12).
                        if current.lastActiveNs != rec.lastActiveNs { return nil }
                        if idleOnly, wiring.isProcessAlive(pid),
                           (checkNow <= current.lastActiveNs || (checkNow - current.lastActiveNs) < ttlNs) {
                            return nil
                        }
                        return records.removeValue(forKey: pid)
                    }
                    guard let removed else { return false }

                    let ownReaderFD: Int32? = lock.withLock {
                        guard let entry = readerFDs[pid], entry.startMicros == removed.startMicros else { return nil }
                        readerFDs.removeValue(forKey: pid)
                        return entry.fd
                    }
                    if let ownReaderFD, ownReaderFD >= 0 { close(ownReaderFD) }

                    guard !removed.rcuOwned.isEmpty else { return true }
                    let sameIncarnation = item.alive
                        && wiring.isProcessAlive(pid)
                        && wiring.processStartMicros(pid) == removed.startMicros
                    if let dir = lockDirectory {
                        guard let dirFD = openVerifiedDirectory(dir, createIfMissing: false) else { return true }
                        defer { close(dirFD) }
                        guard let probeFD = openLockFile(readersLockName(pid: pid, startMicros: removed.startMicros), in: dirFD) else { return true }
                        defer { close(probeFD) }
                        guard flock(probeFD, LOCK_EX | LOCK_NB) == 0 else { return true }
                        let shared = loadSharedMeta(pid: pid, startMicros: removed.startMicros)
                        let candidates = shared.union(removed.rcuOwned.map(\.rawValue))
                            .subtracting(removed.externallyOwned.map(\.rawValue))
                            .filter { Attribute(rawValue: $0) != nil }
                        if sameIncarnation && !wiring.isVoiceOverEnabled() {
                            for attr in candidates.sorted() {
                                _ = wiring.writeBool(pid, attr, false)
                            }
                        }
                        _ = unlinkat(dirFD, metaFileName(pid: pid, startMicros: removed.startMicros), 0)
                    } else if sameIncarnation && !wiring.isVoiceOverEnabled() {
                        for attr in removed.rcuOwned where !removed.externallyOwned.contains(attr) {
                            _ = wiring.writeBool(pid, attr.rawValue, false)
                        }
                    }
                    return true
                }
                if cleaned == nil && !item.alive {
                    let leakedFD: Int32? = lock.withLock {
                        if records[pid]?.startMicros == rec.startMicros {
                            records.removeValue(forKey: pid)
                        }
                        if let entry = readerFDs[pid], entry.startMicros == rec.startMicros {
                            readerFDs.removeValue(forKey: pid)
                            return entry.fd
                        }
                        return nil
                    }
                    if let leakedFD, leakedFD >= 0 { close(leakedFD) }
                }
            }
        }
    }

    /// Reads, enables (with write-success + readback confirmation), and classifies one attribute.
    /// Returns true iff RCU newly set the attribute to `true` in this call.
    private func acquireAttribute(_ attr: Attribute, pid: pid_t, record: inout Record, shared: inout Set<String>) -> Bool {
        switch wiring.readState(pid, attr.rawValue) {
        case .value(true):
            if shared.contains(attr.rawValue) {
                record.rcuOwned.insert(attr)
            } else {
                record.externallyOwned.insert(attr)
            }
            return false
        case .value(false), .absent:
            guard wiring.writeBool(pid, attr.rawValue, true) else { return false }
            guard case .value(true) = wiring.readState(pid, attr.rawValue) else { return false }
            record.rcuOwned.insert(attr)
            shared.insert(attr.rawValue)
            return true
        case .unreadable, .permissionDenied:
            return false
        }
    }

    // MARK: - Two-file cross-process lock helpers

    private func adminLockName(pid: pid_t, startMicros: Int64) -> String {
        "assistive-\(pid)-\(startMicros).admin"
    }

    private func readersLockName(pid: pid_t, startMicros: Int64) -> String {
        "assistive-\(pid)-\(startMicros).readers"
    }

    private func metaFileName(pid: pid_t, startMicros: Int64) -> String {
        "assistive-\(pid)-\(startMicros).json"
    }

    private func openVerifiedDirectory(_ dir: String, createIfMissing: Bool) -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var dirFD = open(dir, flags)
        if dirFD < 0 && errno == ENOENT && createIfMissing {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            dirFD = open(dir, flags)
        }
        guard dirFD >= 0 else { return nil }
        var st = stat()
        guard fstat(dirFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid(),
              (st.st_mode & 0o022) == 0 else {
            close(dirFD)
            return nil
        }
        if createIfMissing && (st.st_mode & 0o077) != 0 && fchmod(dirFD, 0o700) != 0 {
            close(dirFD)
            return nil
        }
        return dirFD
    }

    private func openLockFile(_ name: String, in dirFD: Int32) -> Int32? {
        let fd = openat(dirFD, name, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else {
            close(fd)
            return nil
        }
        return fd
    }

    /// Bounded non-blocking `flock` using kernel `kqueue` (`EVFILT_VNODE` / `NOTE_FUNLOCK`) instead of fixed-delay `usleep`.
    private func flockBounded(fd: Int32, operation: Int32, timeoutMs: Int = 500) -> Bool {
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(10, timeoutMs)) * 1_000_000
        while true {
            if flock(fd, operation | LOCK_NB) == 0 { return true }
            let err = errno
            if err == EINTR { continue }
            guard err == EWOULDBLOCK || err == EAGAIN else { return false }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            guard nowNs < deadlineNs else { return false }
            let remNs = min(deadlineNs - nowNs, 100_000_000)
            let kq = kqueue()
            guard kq >= 0 else { return false }
            defer { close(kq) }
            var ev = kevent(
                ident: UInt(fd),
                filter: Int16(EVFILT_VNODE),
                flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
                fflags: UInt32(NOTE_FUNLOCK | NOTE_DELETE | NOTE_RENAME),
                data: 0,
                udata: nil
            )
            var out = kevent()
            var ts = timespec(tv_sec: Int(remNs / 1_000_000_000), tv_nsec: Int(remNs % 1_000_000_000))
            _ = kevent(kq, &ev, 1, &out, 1, &ts)
        }
    }

    @discardableResult
    private func withAdminLock<T>(pid: pid_t, startMicros: Int64, _ body: () -> T) -> T? {
        guard let dir = lockDirectory else { return body() }
        guard let dirFD = openVerifiedDirectory(dir, createIfMissing: true) else { return nil }
        defer { close(dirFD) }
        guard let fd = openLockFile(adminLockName(pid: pid, startMicros: startMicros), in: dirFD) else { return nil }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        guard flockBounded(fd: fd, operation: LOCK_EX, timeoutMs: 500) else { return nil }
        return body()
    }

    @discardableResult
    private func ensureReaderLock(pid: pid_t, startMicros: Int64) -> Bool {
        guard let dir = lockDirectory else { return true }
        let staleFD: Int32? = lock.withLock {
            guard let existing = readerFDs[pid] else { return nil }
            if existing.startMicros == startMicros { return -1 }
            readerFDs.removeValue(forKey: pid)
            return existing.fd
        }
        if let staleFD {
            if staleFD == -1 { return true }
            if staleFD >= 0 { close(staleFD) }
        }
        guard let dirFD = openVerifiedDirectory(dir, createIfMissing: true) else { return false }
        defer { close(dirFD) }
        guard let fd = openLockFile(readersLockName(pid: pid, startMicros: startMicros), in: dirFD) else { return false }
        guard flockBounded(fd: fd, operation: LOCK_SH, timeoutMs: 500) else {
            close(fd)
            return false
        }
        let closeFD: Int32? = lock.withLock {
            if let existing = readerFDs[pid] {
                if existing.startMicros == startMicros { return fd }
                readerFDs[pid] = (fd, startMicros)
                return existing.fd
            }
            readerFDs[pid] = (fd, startMicros)
            return nil
        }
        if let closeFD, closeFD >= 0 { close(closeFD) }
        return true
    }

    private func loadSharedMeta(pid: pid_t, startMicros: Int64) -> Set<String> {
        guard let dir = lockDirectory,
              let dirFD = openVerifiedDirectory(dir, createIfMissing: false) else { return [] }
        defer { close(dirFD) }
        let fd = openat(dirFD, metaFileName(pid: pid, startMicros: startMicros), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              st.st_size >= 0,
              st.st_size <= 4_096 else {
            return []
        }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 512)
        while data.count <= 4_096 {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                return []
            }
            if n == 0 { break }
            data.append(contentsOf: buf.prefix(n))
        }
        guard data.count <= 4_096,
              let decoded = try? JSONDecoder().decode(SharedMeta.self, from: data) else {
            return []
        }
        return Set(decoded.rcuOwned.filter { Attribute(rawValue: $0) != nil })
    }

    private func saveSharedMeta(_ attrs: Set<String>, pid: pid_t, startMicros: Int64) {
        let filtered = Set(attrs.filter { Attribute(rawValue: $0) != nil })
        guard let dir = lockDirectory,
              let dirFD = openVerifiedDirectory(dir, createIfMissing: true),
              let data = try? JSONEncoder().encode(SharedMeta(rcuOwned: filtered)) else { return }
        defer { close(dirFD) }
        let targetName = metaFileName(pid: pid, startMicros: startMicros)
        let tmpName = "\(targetName).tmp.\(getpid()).\(UUID().uuidString.prefix(8))"
        let fd = openat(dirFD, tmpName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, base.advanced(by: off), raw.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                off += n
            }
            return true
        }
        _ = fchmod(fd, 0o600)
        close(fd)
        if !ok || renameat(dirFD, tmpName, dirFD, targetName) != 0 {
            _ = unlinkat(dirFD, tmpName, 0)
        }
    }
}
