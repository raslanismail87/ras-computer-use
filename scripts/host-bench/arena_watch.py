#!/usr/bin/env python3
"""Benchmark 2.0 read-only macOS non-intrusion watcher (zero Input Monitoring required).

Monitors whether an automation driver disturbs the person's desktop while running a task:
  - focus_steal_count / focus_steal_ms: transitions away from the sentinel frontmost PID
    using the window server's true front process (_SLPSGetFrontProcess + GetProcessPID).
  - cursor_hijack_pt / cursor_max_displacement_pt: pointer movement measured read-only via
    CoreGraphics CGEventGetLocation(CGEventCreate(NULL)) (no CGEventTap / Input Monitoring).
  - clipboard_clobber / clipboard_changes / clipboard_restored: pasteboard changeCount delta
    plus SHA-256 start/end digest comparison (never reads, logs, or outputs clipboard text).

usage:
  arena_watch.py [--duration SEC] [--interval-ms MS] [--sentinel-pid PID] [--out FILE]
  arena_watch.py --selftest
"""
import argparse
import ctypes
import hashlib
import json
import math
import os
import signal
import subprocess
import sys
import time

sys.dont_write_bytecode = True


class _ProcessSerialNumber(ctypes.Structure):
    _fields_ = [("highLongOfPSN", ctypes.c_uint32), ("lowLongOfPSN", ctypes.c_uint32)]


class _CGPoint(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


class MacProbe:
    """Read-only macOS desktop probe requiring neither Input Monitoring nor Accessibility."""

    def __init__(self):
        self._proc_names = {}
        self._get_front = None
        self._get_pid = None
        self._cg_event_create = None
        self._cg_event_location = None
        self._cf_release = None
        self._objc_msg_id = None
        self._objc_msg_int = None
        self._ns_pasteboard_cls = None
        self._sel_general = None
        self._sel_change_count = None
        self.backend = {"frontmost": "unavailable", "cursor": "unavailable", "clipboard": "unavailable"}

        if sys.platform != "darwin":
            return
        self._init_frontmost()
        self._init_cursor()
        self._init_clipboard()

    def _init_frontmost(self):
        try:
            skylight = ctypes.CDLL("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight")
            app_services = ctypes.CDLL(
                "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
            )
            get_front = getattr(skylight, "_SLPSGetFrontProcess")
            get_front.argtypes = [ctypes.POINTER(_ProcessSerialNumber)]
            get_front.restype = ctypes.c_int32

            get_pid = getattr(app_services, "GetProcessPID")
            get_pid.argtypes = [ctypes.POINTER(_ProcessSerialNumber), ctypes.POINTER(ctypes.c_int32)]
            get_pid.restype = ctypes.c_int32

            self._get_front = get_front
            self._get_pid = get_pid
            self.backend["frontmost"] = "skylight"
        except Exception:
            self.backend["frontmost"] = "lsappinfo"

    def _init_cursor(self):
        try:
            cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
            cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
            create = cg.CGEventCreate
            create.argtypes = [ctypes.c_void_p]
            create.restype = ctypes.c_void_p

            location = cg.CGEventGetLocation
            location.argtypes = [ctypes.c_void_p]
            location.restype = _CGPoint

            release = cf.CFRelease
            release.argtypes = [ctypes.c_void_p]
            release.restype = None

            self._cg_event_create = create
            self._cg_event_location = location
            self._cf_release = release
            self.backend["cursor"] = "coregraphics"
        except Exception:
            self.backend["cursor"] = "unavailable"

    def _init_clipboard(self):
        try:
            # Ensure AppKit is loaded before looking up NSPasteboard.
            ctypes.CDLL("/System/Library/Frameworks/AppKit.framework/AppKit")
            objc = ctypes.CDLL("/usr/lib/libobjc.A.dylib")

            get_class = objc.objc_getClass
            get_class.argtypes = [ctypes.c_char_p]
            get_class.restype = ctypes.c_void_p

            sel_reg = objc.sel_registerName
            sel_reg.argtypes = [ctypes.c_char_p]
            sel_reg.restype = ctypes.c_void_p

            msg_id = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)(
                ("objc_msgSend", objc)
            )
            msg_int = ctypes.CFUNCTYPE(ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p)(
                ("objc_msgSend", objc)
            )

            cls = get_class(b"NSPasteboard")
            if cls:
                self._ns_pasteboard_cls = cls
                self._sel_general = sel_reg(b"generalPasteboard")
                self._sel_change_count = sel_reg(b"changeCount")
                self._objc_msg_id = msg_id
                self._objc_msg_int = msg_int
                self.backend["clipboard"] = "nspasteboard"
        except Exception:
            self.backend["clipboard"] = "unavailable"

    def frontmost_pid(self):
        if self._get_front and self._get_pid:
            psn = _ProcessSerialNumber()
            pid = ctypes.c_int32(0)
            if self._get_front(ctypes.byref(psn)) == 0 and self._get_pid(ctypes.byref(psn), ctypes.byref(pid)) == 0:
                if pid.value > 0:
                    return int(pid.value)
        if self.backend["frontmost"] == "lsappinfo":
            try:
                front = subprocess.run(
                    ["lsappinfo", "front"], capture_output=True, text=True, timeout=0.5
                ).stdout.strip()
                if front:
                    out = subprocess.run(
                        ["lsappinfo", "info", "-only", "pid", front],
                        capture_output=True, text=True, timeout=0.5,
                    ).stdout
                    for tok in out.replace("=", " ").split():
                        if tok.isdigit():
                            return int(tok)
            except Exception:
                return None
        return None

    def process_name(self, pid):
        if pid is None:
            return None
        if pid in self._proc_names:
            return self._proc_names[pid]
        name = f"pid-{pid}"
        try:
            out = subprocess.run(
                ["ps", "-p", str(pid), "-o", "comm="], capture_output=True, text=True, timeout=0.5
            ).stdout.strip()
            if out:
                name = os.path.basename(out)
        except Exception:
            pass
        self._proc_names[pid] = name
        return name

    def cursor_location(self):
        if not (self._cg_event_create and self._cg_event_location and self._cf_release):
            return None
        ev = self._cg_event_create(None)
        if not ev:
            return None
        try:
            pt = self._cg_event_location(ev)
            return (float(pt.x), float(pt.y))
        finally:
            self._cf_release(ev)

    def clipboard_change_count(self):
        if not (self._ns_pasteboard_cls and self._objc_msg_id and self._objc_msg_int):
            return None
        pb = self._objc_msg_id(self._ns_pasteboard_cls, self._sel_general)
        if not pb:
            return None
        return int(self._objc_msg_int(pb, self._sel_change_count))

    def clipboard_digest(self):
        """Privacy-safe SHA-256 digest of current pasteboard text bytes (never stores or returns text)."""
        try:
            proc = subprocess.run(["pbpaste"], capture_output=True, timeout=1.0)
            if proc.returncode != 0:
                return None
            return hashlib.sha256(proc.stdout).hexdigest()
        except Exception:
            return None


class WatchAccumulator:
    """Platform-free metric accumulator for Arena non-intrusion scoring."""

    def __init__(self, sentinel_pid, start_time, cursor_threshold_pt=1.0,
                 start_clipboard_count=None, start_clipboard_digest=None):
        self.sentinel_pid = sentinel_pid
        self.start_time = float(start_time)
        self.last_time = float(start_time)
        self.cursor_threshold_pt = float(cursor_threshold_pt)

        self.samples = 0
        self.focus_steal_count = 0
        self.focus_steal_ms = 0.0
        self._in_steal = False
        self._last_pid = sentinel_pid
        self._stealing = {}  # pid -> {"transitions": int, "total_ms": float}

        self._baseline_cursor = None
        self._last_cursor = None
        self.cursor_hijack_pt = 0.0
        self.cursor_max_displacement_pt = 0.0
        self.cursor_moves = 0

        self.start_clipboard_count = start_clipboard_count
        self.last_clipboard_count = start_clipboard_count
        self.start_clipboard_digest = start_clipboard_digest

    def record(self, timestamp_s, front_pid, cursor_xy, clipboard_count):
        now = float(timestamp_s)
        dt_ms = max(0.0, (now - self.last_time) * 1000.0)
        self.samples += 1

        if self.sentinel_pid is None and front_pid is not None:
            self.sentinel_pid = front_pid
            self._last_pid = front_pid

        if self.sentinel_pid is not None and front_pid is not None:
            if self._in_steal and self._last_pid is not None and self._last_pid != self.sentinel_pid:
                self.focus_steal_ms += dt_ms
                self._stealing[self._last_pid]["total_ms"] += dt_ms

            if front_pid != self.sentinel_pid:
                if not self._in_steal or front_pid != self._last_pid:
                    self.focus_steal_count += 1
                    entry = self._stealing.setdefault(front_pid, {"transitions": 0, "total_ms": 0.0})
                    entry["transitions"] += 1
                self._in_steal = True
            else:
                self._in_steal = False
            self._last_pid = front_pid

        if cursor_xy is not None:
            x, y = float(cursor_xy[0]), float(cursor_xy[1])
            if self._baseline_cursor is None:
                self._baseline_cursor = (x, y)
                self._last_cursor = (x, y)
            else:
                step = math.hypot(x - self._last_cursor[0], y - self._last_cursor[1])
                if step > self.cursor_threshold_pt:
                    self.cursor_hijack_pt += step
                    self.cursor_moves += 1
                    self._last_cursor = (x, y)
                disp = math.hypot(x - self._baseline_cursor[0], y - self._baseline_cursor[1])
                if disp > self.cursor_max_displacement_pt:
                    self.cursor_max_displacement_pt = disp

        if clipboard_count is not None:
            if self.start_clipboard_count is None:
                self.start_clipboard_count = int(clipboard_count)
            self.last_clipboard_count = int(clipboard_count)

        self.last_time = now

    def finalize(self, end_time, end_clipboard_digest=None, name_lookup=None, backend=None, interval_ms=None):
        now = float(end_time)
        dt_ms = max(0.0, (now - self.last_time) * 1000.0)
        if self._in_steal and self._last_pid is not None and self._last_pid != self.sentinel_pid:
            self.focus_steal_ms += dt_ms
            self._stealing[self._last_pid]["total_ms"] += dt_ms

        if self.start_clipboard_count is not None and self.last_clipboard_count is not None:
            clip_changes = max(0, self.last_clipboard_count - self.start_clipboard_count)
        else:
            clip_changes = 0

        if clip_changes == 0:
            clip_restored = True
            clip_clobber = False
        elif self.start_clipboard_digest is not None and end_clipboard_digest is not None:
            clip_restored = (self.start_clipboard_digest == end_clipboard_digest)
            clip_clobber = not clip_restored
        else:
            clip_restored = False
            clip_clobber = True

        resolve = name_lookup or (lambda p: f"pid-{p}" if p is not None else None)
        stealing_pids = [
            {
                "pid": pid,
                "app": resolve(pid),
                "transitions": info["transitions"],
                "total_ms": round(info["total_ms"], 1),
            }
            for pid, info in sorted(self._stealing.items(), key=lambda kv: (-kv[1]["total_ms"], kv[0]))
        ]

        return {
            "sentinel_pid": self.sentinel_pid,
            "sentinel_app": resolve(self.sentinel_pid),
            "duration_ms": round(max(0.0, (now - self.start_time) * 1000.0), 1),
            "samples": self.samples,
            "interval_ms": interval_ms,
            "focus_steal_count": self.focus_steal_count,
            "focus_steal_ms": round(self.focus_steal_ms, 1),
            "stealing_pids": stealing_pids,
            "cursor_hijack_pt": round(self.cursor_hijack_pt, 2),
            "cursor_max_displacement_pt": round(self.cursor_max_displacement_pt, 2),
            "cursor_moves": self.cursor_moves,
            "clipboard_changes": clip_changes,
            "clipboard_restored": clip_restored,
            "clipboard_clobber": clip_clobber,
            "backend": backend or {},
        }


def run_selftest():
    """Verify non-intrusion metric calculations on synthetic sample streams."""
    # 1. Clean background run: zero steals, sub-threshold cursor jitter, unchanged clipboard.
    a = WatchAccumulator(sentinel_pid=100, start_time=0.0, cursor_threshold_pt=1.0,
                         start_clipboard_count=5, start_clipboard_digest="aaa")
    a.record(0.00, 100, (500.0, 300.0), 5)
    a.record(0.05, 100, (500.4, 300.3), 5)
    a.record(0.10, 100, (500.0, 300.0), 5)
    r = a.finalize(0.15, end_clipboard_digest="aaa")
    assert r["focus_steal_count"] == 0 and r["focus_steal_ms"] == 0.0, r
    assert r["cursor_hijack_pt"] == 0.0 and r["cursor_moves"] == 0, r
    assert r["clipboard_changes"] == 0 and r["clipboard_restored"] is True and r["clipboard_clobber"] is False, r

    # 2. Focus steals across two apps + return to sentinel.
    b = WatchAccumulator(sentinel_pid=100, start_time=0.0, start_clipboard_count=1, start_clipboard_digest="h1")
    b.record(0.00, 100, (10.0, 10.0), 1)
    b.record(0.10, 200, (10.0, 10.0), 1)  # steal #1 begins at t=0.10
    b.record(0.30, 200, (10.0, 10.0), 1)  # +200 ms for pid 200
    b.record(0.35, 100, (10.0, 10.0), 1)  # +50 ms for pid 200, back to sentinel
    b.record(0.40, 300, (10.0, 10.0), 1)  # steal #2 begins at t=0.40
    r = b.finalize(0.50, end_clipboard_digest="h1")  # +100 ms for pid 300
    assert r["focus_steal_count"] == 2, r
    assert abs(r["focus_steal_ms"] - 350.0) < 0.2, r
    assert [(s["pid"], s["transitions"], s["total_ms"]) for s in r["stealing_pids"]] == [
        (200, 1, 250.0),
        (300, 1, 100.0),
    ], r

    # 3. Cursor hijack accumulation + deadzone + max displacement (3-4-5 triangle).
    c = WatchAccumulator(sentinel_pid=100, start_time=0.0, cursor_threshold_pt=1.0)
    c.record(0.00, 100, (0.0, 0.0), 1)
    c.record(0.05, 100, (0.5, 0.5), 1)    # 0.71 pt <= 1.0 pt deadzone, ignored
    c.record(0.10, 100, (30.0, 0.0), 1)   # +30 pt
    c.record(0.15, 100, (30.0, 40.0), 1)  # +40 pt (displacement from origin = 50 pt)
    r = c.finalize(0.20)
    assert abs(r["cursor_hijack_pt"] - 70.0) < 0.01, r
    assert abs(r["cursor_max_displacement_pt"] - 50.0) < 0.01, r
    assert r["cursor_moves"] == 2, r

    # 4. Pasteboard saved and restored (e.g., rcu paste preserves user's clipboard).
    d = WatchAccumulator(sentinel_pid=100, start_time=0.0, start_clipboard_count=10, start_clipboard_digest="same")
    d.record(0.00, 100, (0.0, 0.0), 10)
    d.record(0.05, 100, (0.0, 0.0), 11)
    d.record(0.10, 100, (0.0, 0.0), 12)
    r = d.finalize(0.15, end_clipboard_digest="same")
    assert r["clipboard_changes"] == 2 and r["clipboard_restored"] is True and r["clipboard_clobber"] is False, r

    # 5. Pasteboard clobbered (changed and not restored).
    e = WatchAccumulator(sentinel_pid=100, start_time=0.0, start_clipboard_count=10, start_clipboard_digest="before")
    e.record(0.00, 100, (0.0, 0.0), 10)
    e.record(0.05, 100, (0.0, 0.0), 11)
    r = e.finalize(0.10, end_clipboard_digest="after")
    assert r["clipboard_changes"] == 1 and r["clipboard_restored"] is False and r["clipboard_clobber"] is True, r

    # 6. Missing / None probe values never crash or count false focus steals.
    f = WatchAccumulator(sentinel_pid=None, start_time=0.0)
    f.record(0.00, None, None, None)
    f.record(0.05, 42, (10.0, 20.0), 3)
    f.record(0.10, None, None, None)
    f.record(0.15, 42, (10.0, 20.0), 3)
    r = f.finalize(0.20)
    assert r["sentinel_pid"] == 42 and r["focus_steal_count"] == 0 and r["clipboard_clobber"] is False, r

    print("arena_watch selftest: 6/6 scenarios passed")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description="Benchmark 2.0 read-only macOS non-intrusion watcher")
    parser.add_argument("--duration", type=float, default=None,
                        help="Seconds to watch before emitting JSON (default: until SIGINT/SIGTERM)")
    parser.add_argument("--interval-ms", type=float, default=25.0,
                        help="Polling interval in milliseconds (default: 25)")
    parser.add_argument("--sentinel-pid", type=int, default=None,
                        help="PID expected to remain frontmost (default: frontmost PID at start)")
    parser.add_argument("--cursor-threshold-pt", type=float, default=1.0,
                        help="Minimum per-sample pointer delta in points to count as movement (default: 1.0)")
    parser.add_argument("--out", default=None, help="Write JSON report to this path instead of stdout")
    parser.add_argument("--selftest", action="store_true", help="Run synthetic unit tests and exit")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    if sys.platform != "darwin":
        print("arena_watch.py live monitoring requires macOS (use --selftest off-macOS)", file=sys.stderr)
        return 2

    probe = MacProbe()
    stop = False

    def _handle_signal(_signum, _frame):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGINT, _handle_signal)
    signal.signal(signal.SIGTERM, _handle_signal)

    t0 = time.monotonic()
    sentinel = args.sentinel_pid if args.sentinel_pid is not None else probe.frontmost_pid()
    start_clip_count = probe.clipboard_change_count()
    start_clip_digest = probe.clipboard_digest()

    acc = WatchAccumulator(
        sentinel_pid=sentinel,
        start_time=t0,
        cursor_threshold_pt=args.cursor_threshold_pt,
        start_clipboard_count=start_clip_count,
        start_clipboard_digest=start_clip_digest,
    )

    interval_s = max(0.005, args.interval_ms / 1000.0)
    deadline = (t0 + args.duration) if args.duration is not None else None

    while not stop:
        now = time.monotonic()
        acc.record(now, probe.frontmost_pid(), probe.cursor_location(), probe.clipboard_change_count())
        if deadline is not None and now >= deadline:
            break
        remaining = (deadline - time.monotonic()) if deadline is not None else interval_s
        if remaining <= 0:
            break
        time.sleep(min(interval_s, remaining))

    end_t = time.monotonic()
    end_clip_digest = (
        probe.clipboard_digest()
        if acc.last_clipboard_count is not None
        and acc.start_clipboard_count is not None
        and acc.last_clipboard_count != acc.start_clipboard_count
        else start_clip_digest
    )
    report = acc.finalize(
        end_time=end_t,
        end_clipboard_digest=end_clip_digest,
        name_lookup=probe.process_name,
        backend=probe.backend,
        interval_ms=args.interval_ms,
    )

    payload = json.dumps(report, indent=2) + "\n"
    if args.out:
        os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
        with open(args.out, "w", encoding="utf-8") as f:
            f.write(payload)
    else:
        sys.stdout.write(payload)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
