#!/usr/bin/env python3
"""Host-driven benchmark: a model drives real apps through one `rcu mcp` server, and scripts check on disk what each
task produced. See "Host-driven tasks" in docs/benchmark.md.

usage:
  hostbench.py tasks                                  list the tasks
  hostbench.py prepare [--tasks a,b | --all]          make a run: fixtures, output folders, settings
  hostbench.py serve [--rcu PATH --skill PATH]        run the bridge (and the local form) until stopped
  hostbench.py stop                                   stop the bridge
  hostbench.py preflight [--launch]                   check the apps; --launch opens each one and lists its windows
  hostbench.py workflow-args [--task ID]              issue one task to workflow.js
  hostbench.py external --task ID                     issue one native Computer task in a separate run
  hostbench.py verify [task ...]                      check what the tasks wrote
  hostbench.py report [--host FILE]                   calls, time, text and results per task
  hostbench.py restore-settings                       put back the apps' settings as they were before the run

Every command but `tasks` and `prepare` works on the newest run (bench/host/latest) unless --run names another.
Runs live under bench/host/ in the repository, which git ignores.
"""
import argparse
from contextlib import contextmanager
import datetime
import fcntl
import hashlib
import json
import os
import secrets
import shutil
import socket
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True  # no __pycache__ beside the scripts
REPO = os.path.dirname(os.path.dirname(HERE))
RUNS = os.path.join(REPO, "bench", "host")
SKILL = os.path.join(REPO, "plugin", "ras-computer-use", "skills", "computer-use", "SKILL.md")

import tasks as T  # noqa: E402
import external


def read_json(path, default=None):
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return default


def write_json(path, data):
    temp = path + ".tmp"
    with open(temp, "w") as f:
        json.dump(data, f, indent=1)
    os.replace(temp, path)


class Run:
    def __init__(self, root):
        self.root = os.path.abspath(root)
        self.sent = {}
        path = os.path.join(self.root, "run.json")
        if not os.path.exists(path):
            raise SystemExit(f"{self.root} is not a prepared run (no run.json); run `hostbench.py prepare` first")
        with open(path) as f:
            self.config = json.load(f)

    @property
    def tasks(self):
        return T.by_id(self.config["tasks"])

    def fixture(self, task_id, name):
        folder = os.path.join(self.root, "fixtures", task_id)
        os.makedirs(folder, exist_ok=True)
        return os.path.join(folder, name)

    def out(self, task_id):
        return os.path.join(self.root, "out", task_id)

    def form_url(self, task_id):
        return f"http://127.0.0.1:{self.config['form_port']}/form/{task_id}"

    @property
    def sock(self):
        return self.config["socket"]

    @property
    def host_doc(self):
        return os.path.join(self.root, "host-doc.md")

    @property
    def halted(self):
        return read_json(os.path.join(self.root, "halted.json"))

    def check_open(self):
        if self.halted:
            raise SystemExit("this run was halted, stop all input and do not start another task")
        if not self.config.get("run_id"):
            raise SystemExit("prepare a fresh run for this version of the harness")

    @property
    def verified(self):
        return read_json(os.path.join(self.root, "verify.json"), {})

    def attempt(self, task_id):
        return read_json(os.path.join(self.root, "attempts", task_id + ".json"))

    def active(self):
        done = self.verified
        return next((t.id for t in self.tasks if t.id not in done and self.attempt(t.id)), None)

    @contextmanager
    def evaluation(self):
        # The HTTP handler and CLI verifier run in separate processes.
        with open(os.path.join(self.root, ".evaluation.lock"), "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield

    def admit(self, req):
        if self.halted or req.get("tool") != "use":
            return False
        active = self.active()
        if active:
            attempt = self.attempt(active)
            count = self.sent.get(active, 0)
            if req.get("tag") != attempt["tag"] or count >= attempt["max_calls"]:
                return False
            task = T.by_id([active])[0]
            if task.launch:
                args = req.get("args", {})
                pid = attempt.get("pid")
                if not pid or instance(task, self) != ("run", pid):
                    return False
                if (not count or "frame" not in args or "app" in args) and args != {"app": str(pid)}:
                    return False
            self.sent[active] = count + 1
            return True
        if req.get("tag") != "preflight" or self.verified:
            return False
        args = req.get("args", {})
        if set(args) != {"app"}:
            return False
        for task in self.tasks:
            if task.launch:
                _, pid = instance(task, self)
                if pid and args["app"] == str(pid):
                    return True
            elif args["app"] == task.app:
                return True
        return False


def ui_language():
    out = subprocess.run(["defaults", "read", "-g", "AppleLanguages"], capture_output=True, text=True).stdout
    code = next((part.strip().strip('",()') for part in out.split() if part.strip().strip('",()')), "en")
    names = {"de": "German", "en": "English", "fr": "French", "es": "Spanish", "it": "Italian", "ar": "Arabic",
             "nl": "Dutch", "pt": "Portuguese", "ja": "Japanese", "zh": "Chinese"}
    return names.get(code.split("-")[0], code)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def app_path(bundle):
    out = subprocess.run(["mdfind", f"kMDItemCFBundleIdentifier == '{bundle}'"], capture_output=True, text=True).stdout
    paths = [p for p in out.splitlines() if p.endswith(".app") and "/Contents/" not in p]
    for p in paths:
        if p.startswith("/Applications/") or p.startswith("/System/Applications/"):
            return p
    return paths[0] if paths else None


def main_processes(bundle):
    """Read arguments only for this app's main executable, excluding helpers."""
    path = app_path(bundle)
    if path is None:
        return []
    prefix = path.rstrip("/") + "/Contents/MacOS/"
    out = subprocess.run(["ps", "-axww", "-o", "pid=,comm="], capture_output=True, text=True, check=True).stdout
    processes = []
    for line in out.splitlines():
        fields = line.split(maxsplit=1)
        if len(fields) == 2 and fields[0].isdigit() and fields[1].startswith(prefix):
            processes.append(int(fields[0]))
    return processes


def running(bundle):
    out = subprocess.run(["lsappinfo", "info", "-only", "bundleid", "-app", bundle], capture_output=True, text=True)
    return bundle in out.stdout or bool(main_processes(bundle))


def instance(task, run):
    processes = main_processes(task.bundle)
    if not processes:
        return "none", None
    if len(processes) != 1:
        return "ambiguous", None
    pid = processes[0]
    command = subprocess.run(["ps", "-ww", "-p", str(pid), "-o", "args="],
                             capture_output=True, text=True, check=False).stdout.strip()
    marker = task.marker(run)
    if not marker or f" {marker} " not in f" {command} ":
        return "person", None
    return "run", pid


def can_see_apps():
    """lsappinfo answers nothing, rather than failing, where it cannot reach the session's apps (over SSH, in some
    sandboxes): Finder always runs, so an empty answer about it means that nothing about the others can be told."""
    out = subprocess.run(["lsappinfo", "info", "-only", "bundleid", "-app", "com.apple.finder"], capture_output=True, text=True)
    return "com.apple.finder" in out.stdout


def call(run, tool, args, tag="preflight", timeout=120):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(timeout)
        s.connect(run.sock)
        with s.makefile("rwb") as f:
            f.write((json.dumps({"tool": tool, "args": args, "tag": tag}) + "\n").encode())
            f.flush()
            return json.loads(f.readline())


def bridge_up(run):
    import bridge
    return os.path.exists(run.sock) and bridge.answering(run.sock)


def unrestored_runs(exclude=None):
    """Earlier runs whose settings backup was not put back: their backup holds the person's own settings, and a new
    backup taken now would hold what those runs left instead."""
    found = []
    if not os.path.isdir(RUNS):
        return found
    for name in sorted(os.listdir(RUNS)):
        root = os.path.join(RUNS, name)
        manifest = os.path.join(root, "settings-backup", "manifest.json")
        if name == "latest" or os.path.realpath(root) == exclude or not os.path.exists(manifest):
            continue
        with open(manifest) as f:
            m = json.load(f)
        if not m.get("restored_at") and (m["files"] or m["domains"]):
            found.append(root)
    return found


def backup_settings(run):
    """Copies the settings files and preferences domains the run's apps keep (see `Task.settings`) into the run, and
    notes which files did not exist, so that `restore-settings` can bring back exactly the state before the run."""
    folder = os.path.join(run.root, "settings-backup")
    os.makedirs(folder, exist_ok=True)
    manifest = {"files": {}, "domains": {}}
    for t in run.tasks:
        for path in t.settings:
            if path in manifest["files"]:
                continue
            copy = None
            if os.path.exists(path):
                copy = os.path.join(folder, f"file-{len(manifest['files'])}")
                shutil.copy2(path, copy)
            manifest["files"][path] = {"bundle": t.bundle, "copy": copy}
        for domain in t.domains:
            if domain in manifest["domains"]:
                continue
            copy = os.path.join(folder, f"domain-{domain}.plist")
            ok = subprocess.run(["defaults", "export", domain, copy], capture_output=True).returncode == 0
            manifest["domains"][domain] = {"bundle": t.bundle, "copy": copy if ok else None}
    with open(os.path.join(folder, "manifest.json"), "w") as f:
        json.dump(manifest, f, indent=1)
    return manifest


def latest():
    link = os.path.join(RUNS, "latest")
    if not os.path.exists(link):
        raise SystemExit("no run yet; run `hostbench.py prepare` first")
    return os.path.realpath(link)


# Commands -----------------------------------------------------------------------------------------------------------

def cmd_tasks(args):
    for t in T.TASKS:
        print(f"{t.id:18s} {t.app:20s} {t.toolkit:31s} {'default' if t.default else 'optional'}  {t.exercises}")


def cmd_prepare(args):
    if args.all:
        chosen = [t.id for t in T.TASKS]
    elif args.suite == "rcu3":
        chosen = list(T.RCU3_PRIMARY)
    elif args.tasks:
        chosen = args.tasks.split(",")
    else:
        chosen = [t.id for t in T.TASKS if t.default]
    T.by_id(chosen)
    if len(chosen) != len(set(chosen)):
        raise SystemExit("a task can run only once per prepared run, use a fresh run for repetitions")
    root = os.path.abspath(args.run or os.path.join(RUNS, datetime.datetime.now().strftime("%Y-%m-%d-%H%M%S-%f")))
    if root == os.path.join(RUNS, "latest"):
        raise SystemExit("latest is reserved for the link to the current run")
    if os.path.exists(root) and (not os.path.isdir(root) or os.listdir(root)):
        raise SystemExit(f"{root} is not empty, choose a fresh directory with --run")
    pending = unrestored_runs(exclude=root)
    if pending and not args.keep_earlier:
        raise SystemExit("an earlier run's settings were not put back, so a backup taken now would hold what it left: "
                         f"run `hostbench.py restore-settings --run {pending[-1]}` first (or pass --keep-earlier "
                         "if those settings are to stay as they are now)")
    os.makedirs(root, mode=0o700, exist_ok=True)
    for folder in ("logs", "attempts", "results"):
        os.mkdir(os.path.join(root, folder), 0o700)
    run_id = secrets.token_hex(8)
    sock = os.path.join(root, "bridge.sock")
    if len(sock.encode()) > 100:  # a unix socket path must fit in sockaddr_un
        sock = os.path.join("/tmp", f"rcu-host-bench-{run_id}.sock")
    config = {"driver": getattr(args, "driver", "rcu"), "tasks": chosen, "form_port": free_port(), "socket": sock, "language": ui_language(),
              "run_id": run_id, "prepared_at_ns": time.time_ns(), "seed": args.seed,
              "created": datetime.datetime.now().isoformat(timespec="seconds")}
    with open(os.path.join(root, "run.json"), "w") as f:
        json.dump(config, f, indent=1)
    run = Run(root)
    for t in run.tasks:
        t.setup(run)
    manifest = backup_settings(run)
    os.makedirs(RUNS, exist_ok=True)
    link = os.path.join(RUNS, "latest")
    if root.startswith(RUNS + os.sep):
        if os.path.islink(link):
            os.unlink(link)
        os.symlink(os.path.relpath(root, RUNS), link)
    print(f"run: {root}")
    for t in run.tasks:
        print(f"  {t.id:16s} {t.app} ({t.toolkit})")
    kept = [p for p, v in manifest["files"].items() if v["copy"]] + list(manifest["domains"])
    if kept:
        print(f"backed up {len(kept)} settings file(s) and domain(s) of the apps; `restore-settings` puts them back")
    if config["driver"] == external.DRIVER:
        print("next: hostbench.py external --task <task>")
    else:
        print("next: hostbench.py serve (in the background), then preflight")


def cmd_external(args):
    import form
    import bridge
    run = Run(args.run or latest())
    run.check_open()
    if run.config.get("driver") != external.DRIVER or args.task not in run.config["tasks"]:
        raise SystemExit("prepare this task with --driver " + external.DRIVER)
    if run.active() or run.attempt(args.task):
        raise SystemExit("an attempt is active or this task was issued already")
    previous = max((v["verified_at"] for v in run.verified.values()), default=None)
    if previous is not None and (reason := bridge.check_gap(previous, time.time, bridge.hid_idle_seconds)):
        write_json(os.path.join(run.root, "halted.json"), {"tag": None, "reason": reason, "at": time.time()})
        raise SystemExit("benchmark halted: " + reason)
    task = T.by_id([args.task])[0]
    if not app_path(task.bundle):
        raise SystemExit("application unavailable")
    pid = None
    if task.launch:
        state, pid = instance(task, run)
        if state == "none" and args.launch:
            subprocess.run(task.launch(run, task), check=True, capture_output=True)
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:
                state, pid = instance(task, run)
                if state != "none":
                    break
                time.sleep(0.25)
        if state != "run":
            raise SystemExit("task needs its own isolated instance")
    if "form" in task.needs:
        server = form.serve(run, run.config["form_port"])
    print(json.dumps(external.issue(run, task, args.max_calls, pid), ensure_ascii=False), flush=True)
    if "form" in task.needs:
        try:
            while not run.halted and run.active() == task.id:
                time.sleep(0.25)
        finally:
            server.shutdown()
            server.server_close()


def cmd_serve(args):
    import bridge
    import form
    run = Run(args.run or latest())
    run.check_open()
    if run.config.get("driver") == external.DRIVER:
        raise SystemExit("Computer attempts cannot use the RCU bridge")
    if bridge_up(run):
        raise SystemExit(f"a bridge already serves this run ({run.sock}); stop it first with `hostbench.py stop`")
    default_rcu = os.path.join(REPO, ".build", "release", "rcu")
    rcu = os.path.abspath(args.rcu or default_rcu)
    if not os.path.isfile(rcu) or not os.access(rcu, os.X_OK):
        raise SystemExit(f"no rcu binary at {rcu}; build it with `swift build -c release` or pass --rcu")
    if os.path.realpath(rcu) != os.path.realpath(default_rcu) and not args.skill:
        raise SystemExit("provide the matching --skill file when serving a different executable")
    skill = os.path.abspath(args.skill or SKILL)
    if not os.path.isfile(skill):
        raise SystemExit(f"no guidance file at {skill}")
    with open(skill, "rb") as f:
        guidance = f.read()
    identity = {"rcu_sha256": T.digest(rcu), "skill_sha256": hashlib.sha256(guidance).hexdigest()}
    if run.config.get("identity", identity) != identity:
        raise SystemExit("the engine or skill changed, prepare a fresh run")
    if run.verified or run.active():
        raise SystemExit("this run has issued a task, prepare a fresh run before restarting the bridge")
    if any("form" in t.needs for t in run.tasks):
        form.serve(run, run.config["form_port"])
    def ready(instructions, tools):
        doc = ["# Computer-use server", "", "## Server instructions", instructions or "", "", "## Tools", ""]
        for tool in tools:
            doc += [f"### {tool['name']}", tool.get("description", ""), "", "Arguments (JSON schema properties):",
                    "```json", json.dumps(tool.get("inputSchema", {}).get("properties", {}), indent=1, ensure_ascii=False),
                    "```", ""]
        doc += ["## Guidance", guidance.decode("utf-8")]
        with open(run.host_doc, "w") as f:
            f.write("\n".join(doc))
        run.config.update(rcu=rcu, skill=skill, identity=identity)
        write_json(os.path.join(run.root, "run.json"), run.config)

    bridge.run_bridge(run.sock, run.root, [rcu, "mcp"], ready=ready, admit=run.admit)


def cmd_stop(args):
    run = Run(args.run or latest())
    try:
        call(run, "__stop__", {}, timeout=10)
        print("stopped")
    except OSError as e:
        print(f"no bridge answered: {e}")


def cmd_preflight(args):
    """Checks each task's app; with --launch, starts it as the task needs it and lists its windows. A task whose app
    must run with a profile of the run's own is ready only once such an instance runs (recorded in run.json, which
    workflow-args reads)."""
    run = Run(args.run or latest())
    run.check_open()
    if run.active() or run.verified:
        raise SystemExit("finish preflight before issuing any tasks")
    print(f"interface language: {run.config['language']}")
    up = bridge_up(run)
    ready = run.config.setdefault("ready", {})
    pids = run.config.setdefault("profile_pids", {})
    for t in run.tasks:
        run.check_open()
        pids.pop(t.id, None)
        path = app_path(t.bundle)
        if path is None:
            print(f"{t.id:18s} {t.app:20s} not installed")
            ready[t.id] = False
            continue
        state, pid = instance(t, run) if t.launch else ("running" if running(t.bundle) else "installed", None)
        label = {"run": "running with the run's own profile", "person": "running with the person's own profile",
                 "none": "installed", "ambiguous": "multiple instances"}.get(state, state)
        print(f"{t.id:18s} {t.app:20s} {label}")
        if t.launch and state in ("person", "ambiguous"):
            print(f"    skipping {t.app} because the run needs a unique isolated instance")
            ready[t.id] = False
            continue
        ready[t.id] = not t.launch or state == "run"
        if pid:
            pids[t.id] = pid
        if not args.launch:
            continue
        if not up:
            print("    the bridge is not running: start `hostbench.py serve` first")
            continue
        try:
            if t.launch and state == "none":
                done = subprocess.run(t.launch(run, t), capture_output=True, text=True)
                if done.returncode != 0:
                    print(f"    could not start it: {done.stderr.strip()[:160]}")
                    continue
                for _ in range(60):
                    state, pid = instance(t, run)
                    if state != "none":
                        break
                    subprocess.run(["sleep", "0.5"])
                ready[t.id] = state == "run"
                print("    started with a profile of the run's own" if ready[t.id] else "    started, but no instance with the run's profile appeared")
                if not ready[t.id]:
                    continue
            if t.launch:
                if not pid or instance(t, run) != ("run", pid):
                    ready[t.id] = False
                    continue
                pids[t.id] = pid
            r = call(run, "use", {"app": str(pid) if pid else t.app})
            print("    " + r["text"].splitlines()[0][:140])
            if r.get("halted") or r.get("refused"):
                break
        except OSError as e:
            print(f"    the bridge did not answer: {e}")
            break
    write_json(os.path.join(run.root, "run.json"), run.config)
    run.check_open()
    if not args.launch:
        print("with --launch (and the bridge running) each app is started as its task needs it and its windows are "
              "listed, so that splash screens, welcome pages and first-run dialogs are found before a task meets them")


def cmd_workflow_args(args):
    run = Run(args.run or latest())
    run.check_open()
    if run.config.get("driver") == external.DRIVER:
        raise SystemExit("issue a Computer task with external")
    if not os.path.exists(run.host_doc) or not bridge_up(run):
        raise SystemExit("start the bridge with `hostbench.py serve` first")
    if call(run, "__guard__", {}).get("ok") is not True:
        raise SystemExit("benchmark halted or input guard unavailable, stop all input and do not start another task")
    if args.max_calls < 1:
        raise SystemExit("--max-calls must be positive")
    active = run.active()
    if active:
        raise SystemExit(f"an attempt for {active} is already active, verify it before requesting another task")
    if any((item.get("result") or {}).get("takeover") for item in host_results(run, None).values()):
        raise SystemExit("host observed takeover, stop all input")
    if args.task and args.task not in run.config["tasks"]:
        raise SystemExit("task not prepared for this run")
    ready = run.config.get("ready", {})
    done = run.verified
    for t in run.tasks:
        if t.id in done or (args.task and t.id != args.task):
            continue
        pid = run.config.get("profile_pids", {}).get(t.id) if t.launch else None
        if ready.get(t.id) is False or (t.launch and (not pid or instance(t, run) != ("run", pid))):
            if not args.skip_unready:
                raise SystemExit(f"{t.id} unavailable, use --skip-unready or prepare a run with a ready profile")
            print(f"left out: {t.id}", file=sys.stderr)
            continue
        break
    else:
        raise SystemExit("no unissued ready tasks, prepare a new run for another attempt")
    if any(entry != ".fixtures.json" for entry in os.listdir(run.out(t.id))):
        raise SystemExit(f"{t.id} has existing outputs, prepare a fresh run")
    tag = f"{t.id}.{run.config['run_id']}"
    task = {"id": t.id, "tag": tag, "app": t.app, "goal": t.goal(run), "out": run.out(t.id),
            "allow": list(t.allow), "ownInstance": bool(t.launch)}
    if pid:
        task["goal"] = f'Use {{"app":"{pid}"}} for this isolated instance on every acquisition. ' + task["goal"]
    body = {"run": run.root, "sock": run.sock, "cu": os.path.join(HERE, "cu.py"), "doc": run.host_doc,
            "language": run.config["language"], "maxCalls": args.max_calls,
            "results": os.path.join(run.root, "results", t.id + ".json"), "tasks": [task]}
    with run.evaluation():
        run.check_open()
        if run.active() or t.id in run.verified:
            raise SystemExit("attempt already issued")
        issued = time.time_ns()
        with open(os.path.join(run.root, "attempts", t.id + ".json"), "x") as f:
            json.dump({"tag": tag, "issued": issued / 1e9, "issued_ns": issued,
                       "max_calls": args.max_calls, "pid": pid}, f)
    print(json.dumps(body, ensure_ascii=False, indent=1))


def task_calls(run):
    calls = {}
    log = os.path.join(run.root, "logs", "calls.jsonl")
    if os.path.exists(log):
        with open(log) as f:
            for line in f:
                if line.strip():
                    rec = json.loads(line)
                    calls.setdefault(rec["tag"], []).append(rec)
    return calls


def cmd_verify(args):
    run = Run(args.run or latest())
    if not set(args.task).issubset(run.config["tasks"]):
        raise SystemExit("cannot verify a task outside the prepared run")
    chosen = T.by_id(args.task) if args.task else run.tasks
    with run.evaluation():
        verify_attempts(run, chosen)


def verify_attempts(run, chosen):
    results = run.verified
    path = os.path.join(run.root, "verify.json")
    calls = task_calls(run)
    for t in chosen:
        attempt = run.attempt(t.id)
        if not attempt:
            print(f"{t.id:16s} unissued")
            continue
        if t.id not in results:
            start = time.monotonic()
            mine = calls.get(attempt["tag"], [])
            if run.config.get("driver") == external.DRIVER:
                if mine or attempt.get("driver") != external.DRIVER:
                    ok, note = False, "mixed driver evidence"
                elif t.launch and instance(t, run) != ("run", attempt["pid"]):
                    ok, note = False, "isolated instance changed"
                else:
                    ok, note = external.verify(run, t, attempt, host_results(run, None).get(t.id, {}))
            elif mine:
                ok, note = t.verify(run)
            else:
                ok, note = False, "no recorded calls for this attempt"
            results[t.id] = {"pass": ok, "note": note, "tag": attempt["tag"],
                             "verify_ms": round((time.monotonic() - start) * 1000), "verified_at": time.time()}
            write_json(path, results)
        v = results[t.id]
        print(f"{t.id:16s} output {'PASS' if v['pass'] else 'FAIL'}  {v['note']}")


def host_results(run, override):
    paths = [override] if override else [os.path.join(run.root, "results", t.id + ".json") for t in run.tasks]
    host = {}
    for path in paths:
        for item in read_json(path, []):
            task = item["task"]
            attempt = run.attempt(task) if task in run.config["tasks"] else None
            if not attempt or item.get("tag") != attempt["tag"] or task in host:
                raise SystemExit(f"unmatched or duplicate host result for {task} in {path}")
            host[task] = item
    return host


def outcome(run, task, attempt, verified, result):
    halted = run.halted
    if halted and attempt and halted["tag"] == attempt["tag"]:
        return halted["reason"]
    if result.get("takeover"):
        return "takeover"
    if result.get("blocked"):
        return "blocked"
    if not attempt:
        if run.config.get("ready", {}).get(task.id) is False:
            return "unavailable"
        return "unissued"
    if not verified:
        return "unverified"
    if verified["pass"]:
        return "verified"
    return "false success" if result.get("claimed_success") else "failed"


def seconds(ms):
    return "–" if ms is None else f"{ms/1000:.3f}"


def cmd_report(args):
    run = Run(args.run or latest())
    calls = task_calls(run)
    verified = run.verified
    host = host_results(run, args.host)
    if run.halted:
        print("Run halted:", run.halted["reason"])
    print("Driver:", run.config.get("driver", "rcu"))
    if run.config.get("identity"):
        print("Build and guidance:", json.dumps(run.config["identity"], sort_keys=True))
    print("| Task | App | Model | Calls | Errors | RPC s | Agent s | Issued to check s | Outcome | Output | Host said |")
    print("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
    for t in run.tasks:
        attempt = run.attempt(t.id)
        mine = calls.get(attempt["tag"], []) if attempt else []
        check = verified.get(t.id)
        item = host.get(t.id, {})
        result = item.get("result") or {}
        if run.config.get("driver") == external.DRIVER and attempt:
            trace = item.get("trace")
            if external.check_trace(attempt, trace, time.time_ns() // 1_000_000) is None:
                mine = [{"ms": e["end_ms"] - e["start_ms"], "is_error": not e["ok"]} for e in trace["events"]]
        status = outcome(run, t, attempt, check, result)
        rpc = seconds(sum(c["ms"] for c in mine)) if mine else "–"
        errors = sum(1 for c in mine if c["is_error"])
        total = seconds((check["verified_at"] - attempt["issued"]) * 1000) if check and attempt else "–"
        verdict = "–" if check is None else ("pass" if check["pass"] else "FAIL")
        said = "–" if not result else ("blocked" if result.get("blocked") else
                                       ("done" if result.get("claimed_success") else "not done"))
        print(f"| {t.id} | {t.app} | {item.get('model', '–')} | {len(mine)} | {errors} | {rpc} | "
              f"{seconds(item.get('agent_ms'))} | {total} | {status} | {verdict} | {said} |")


def cmd_restore_settings(args):
    run = Run(args.run or latest())
    path = os.path.join(run.root, "settings-backup", "manifest.json")
    if not os.path.exists(path):
        raise SystemExit("this run backed up no settings")
    with open(path) as f:
        manifest = json.load(f)
    if manifest.get("restored_at") and not args.again:
        raise SystemExit(f"already put back at {manifest['restored_at']}; pass --again to put the backup back once more")
    # An app that is still running writes its settings when it quits, over whatever is put back now. Where the app
    # list cannot be read at all, nothing is put back.
    if not can_see_apps():
        raise SystemExit("cannot tell which apps are running (lsappinfo sees none); run this in the person's session")
    busy = sorted({v["bundle"] for v in list(manifest["files"].values()) + list(manifest["domains"].values())
                   if running(v["bundle"])})
    if busy:
        raise SystemExit(f"quit these apps first, or they write their settings again when they quit: {', '.join(busy)}")
    # What the apps hold now is kept first, in a folder of its own for every restore.
    after = os.path.join(run.root, "settings-after-run-" + datetime.datetime.now().strftime("%Y%m%d-%H%M%S"))
    os.makedirs(after)
    for i, (target, v) in enumerate(manifest["files"].items()):
        if os.path.exists(target):
            shutil.copy2(target, os.path.join(after, f"file-{i}"))
        if v["copy"]:
            shutil.copy2(v["copy"], target)
            print(f"restored {target}")
        elif os.path.exists(target):
            os.remove(target)
            print(f"removed {target} (the run created it)")
    for domain, v in manifest["domains"].items():
        if not v["copy"]:
            continue
        subprocess.run(["defaults", "export", domain, os.path.join(after, f"domain-{domain}.plist")], capture_output=True)
        # `defaults import` adds to a domain: what the run added is gone only once the domain is emptied first.
        subprocess.run(["defaults", "delete", domain], capture_output=True)
        subprocess.run(["defaults", "import", domain, v["copy"]], check=True)
        print(f"restored the {domain} preferences")
    manifest["restored_at"] = datetime.datetime.now().isoformat(timespec="seconds")
    with open(path, "w") as f:
        json.dump(manifest, f, indent=1)
    print(f"what the run left is kept in {after}")


def main():
    os.umask(0o077)
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="command", required=True)
    sub.add_parser("tasks").set_defaults(fn=cmd_tasks)
    sp = sub.add_parser("prepare")
    sp.add_argument("--run")
    sp.add_argument("--driver", choices=("rcu", external.DRIVER), default="rcu")
    sp.add_argument("--tasks", help="comma-separated task ids (default: the default tasks)")
    sp.add_argument("--suite", choices=("default", "rcu3"), default="default",
                    help="rcu3 runs Preview, WebKit, app transfer, document and layer tasks")
    sp.add_argument("--seed", type=int, default=1, help="deterministic seed for task values")
    sp.add_argument("--all", action="store_true", help="every task, the optional ones too")
    sp.add_argument("--keep-earlier", action="store_true",
                    help="prepare although an earlier run's settings were not put back")
    sp.set_defaults(fn=cmd_prepare)
    sp = sub.add_parser("external")
    sp.add_argument("--run")
    sp.add_argument("--task", required=True)
    sp.add_argument("--launch", action="store_true")
    sp.add_argument("--max-calls", type=int, default=40)
    sp.set_defaults(fn=cmd_external)
    sp = sub.add_parser("serve")
    sp.add_argument("--run")
    sp.add_argument("--rcu", help="the rcu binary (default: .build/release/rcu)")
    sp.add_argument("--skill", help="guidance shipped with the selected binary (default: checkout plugin skill)")
    sp.set_defaults(fn=cmd_serve)
    for name, fn in (("stop", cmd_stop), ("report", cmd_report)):
        sp = sub.add_parser(name)
        sp.add_argument("--run")
        if name == "report":
            sp.add_argument("--host", help="the host results file (default: <run>/host-results.json)")
        sp.set_defaults(fn=fn)
    sp = sub.add_parser("preflight")
    sp.add_argument("--run")
    sp.add_argument("--launch", action="store_true")
    sp.set_defaults(fn=cmd_preflight)
    sp = sub.add_parser("workflow-args")
    sp.add_argument("--run")
    sp.add_argument("--task", help="issue this prepared task (default: first remaining task)")
    sp.add_argument("--max-calls", type=int, default=40)
    sp.add_argument("--skip-unready", action="store_true", help="leave out tasks whose app is not ready")
    sp.set_defaults(fn=cmd_workflow_args)
    sp = sub.add_parser("restore-settings")
    sp.add_argument("--run")
    sp.add_argument("--again", action="store_true", help="put the backup back although that was done before")
    sp.set_defaults(fn=cmd_restore_settings)
    sp = sub.add_parser("verify")
    sp.add_argument("--run")
    sp.add_argument("task", nargs="*")
    sp.set_defaults(fn=cmd_verify)
    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
