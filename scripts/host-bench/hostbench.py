#!/usr/bin/env python3
"""Host-driven benchmark: a model drives real apps through one `rcu mcp` server, and scripts check on disk what each
task produced. See "Host-driven tasks" in docs/benchmark.md.

usage:
  hostbench.py tasks                                  list the tasks
  hostbench.py prepare [--tasks a,b | --all]          make a run: fixtures, output folders, settings
  hostbench.py serve [--rcu PATH]                     run the bridge (and the local form) until stopped
  hostbench.py stop                                   stop the bridge
  hostbench.py preflight [--launch]                   check the apps; --launch opens each one and lists its windows
  hostbench.py workflow-args                          the arguments for workflow.js
  hostbench.py verify [task ...]                      check what the tasks wrote
  hostbench.py report [--host FILE]                   calls, time, text and results per task
  hostbench.py restore-settings                       put back the apps' settings as they were before the run

Every command but `tasks` and `prepare` works on the newest run (bench/host/latest) unless --run names another.
Runs live under bench/host/ in the repository, which git ignores.
"""
import argparse
import datetime
import json
import os
import shutil
import socket
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True  # no __pycache__ beside the scripts
REPO = os.path.dirname(os.path.dirname(HERE))
RUNS = os.path.join(REPO, "bench", "host")
SKILL = os.path.join(REPO, "plugin", "ras-computer-use", "skills", "computer-use", "SKILL.md")

import tasks as T  # noqa: E402


class Run:
    def __init__(self, root):
        self.root = os.path.abspath(root)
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
    """The command lines of the app's own processes (its executable in Contents/MacOS, not its helpers)."""
    path = app_path(bundle)
    if path is None:
        return []
    prefix = path.rstrip("/") + "/Contents/MacOS/"
    out = subprocess.run(["ps", "-axww", "-o", "args="], capture_output=True, text=True).stdout
    return [line.strip() for line in out.splitlines() if line.strip().startswith(prefix)]


def running(bundle):
    out = subprocess.run(["lsappinfo", "info", "-only", "bundleid", "-app", bundle], capture_output=True, text=True)
    return bundle in out.stdout or bool(main_processes(bundle))


def instance(task, run):
    """For a task whose app runs with a profile of the run's own: 'run' when such an instance is running, 'person'
    when the app runs only without it, 'none' when it does not run."""
    lines = main_processes(task.bundle)
    if not lines:
        return "none"
    marker = task.marker(run)
    return "run" if any(marker in line for line in lines) else "person"


def can_see_apps():
    """lsappinfo answers nothing, rather than failing, where it cannot reach the session's apps (over SSH, in some
    sandboxes): Finder always runs, so an empty answer about it means that nothing about the others can be told."""
    out = subprocess.run(["lsappinfo", "info", "-only", "bundleid", "-app", "com.apple.finder"], capture_output=True, text=True)
    return "com.apple.finder" in out.stdout


def call(run, tool, args, tag="preflight", timeout=120):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    s.connect(run.sock)
    f = s.makefile("rwb")
    f.write((json.dumps({"tool": tool, "args": args, "tag": tag}) + "\n").encode())
    f.flush()
    reply = json.loads(f.readline())
    s.close()
    return reply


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
    chosen = [t.id for t in T.TASKS] if args.all else (args.tasks.split(",") if args.tasks else
                                                         [t.id for t in T.TASKS if t.default])
    T.by_id(chosen)
    root = os.path.abspath(args.run or os.path.join(RUNS, datetime.datetime.now().strftime("%Y-%m-%d-%H%M%S")))
    if os.path.exists(os.path.join(root, "run.json")):
        raise SystemExit(f"{root} is already a run; name another with --run")
    pending = unrestored_runs(exclude=root)
    if pending and not args.keep_earlier:
        raise SystemExit("an earlier run's settings were not put back, so a backup taken now would hold what it left: "
                         f"run `hostbench.py restore-settings --run {pending[-1]}` first (or pass --keep-earlier "
                         "if those settings are to stay as they are now)")
    os.makedirs(os.path.join(root, "logs"), exist_ok=True)
    sock = os.path.join(root, "bridge.sock")
    if len(sock.encode()) > 100:  # a unix socket path must fit in sockaddr_un
        sock = os.path.join("/tmp", f"rcu-host-bench-{os.getpid()}.sock")
    config = {"tasks": chosen, "form_port": free_port(), "socket": sock, "language": ui_language(),
              "created": datetime.datetime.now().isoformat(timespec="seconds")}
    with open(os.path.join(root, "run.json"), "w") as f:
        json.dump(config, f, indent=1)
    run = Run(root)
    for t in run.tasks:
        t.setup(run)
    manifest = backup_settings(run)
    os.makedirs(RUNS, exist_ok=True)
    link = os.path.join(RUNS, "latest")
    if os.path.islink(link):
        os.unlink(link)
    if root.startswith(RUNS + os.sep):
        os.symlink(os.path.relpath(root, RUNS), link)
    print(f"run: {root}")
    for t in run.tasks:
        print(f"  {t.id:16s} {t.app} ({t.toolkit})")
    kept = [p for p, v in manifest["files"].items() if v["copy"]] + list(manifest["domains"])
    if kept:
        print(f"backed up {len(kept)} settings file(s) and domain(s) of the apps; `restore-settings` puts them back")
    print("next: hostbench.py serve (in the background), then preflight")


def cmd_serve(args):
    import bridge
    import form
    run = Run(args.run or latest())
    if bridge_up(run):
        raise SystemExit(f"a bridge already serves this run ({run.sock}); stop it first with `hostbench.py stop`")
    rcu = os.path.abspath(args.rcu or os.path.join(REPO, ".build", "release", "rcu"))
    if not os.access(rcu, os.X_OK):
        raise SystemExit(f"no rcu binary at {rcu}; build it with `swift build -c release` or pass --rcu")
    if any("form" in t.needs for t in run.tasks):
        form.serve(run, run.config["form_port"])
    # Learned skills would replay earlier runs' steps: every run starts without them.
    skills = os.path.join(run.root, "skills-empty")
    os.makedirs(skills, exist_ok=True)
    os.environ["RCU_SKILLS_DIR"] = skills

    def ready(instructions, tools):
        doc = ["# Computer-use server", "", "## Server instructions", instructions or "", "", "## Tools", ""]
        for tool in tools:
            doc += [f"### {tool['name']}", tool.get("description", ""), "", "Arguments (JSON schema properties):",
                    "```json", json.dumps(tool.get("inputSchema", {}).get("properties", {}), indent=1, ensure_ascii=False),
                    "```", ""]
        with open(SKILL) as f:
            doc += ["## Skill guidance shipped with the plugin", f.read()]
        with open(run.host_doc, "w") as f:
            f.write("\n".join(doc))
        run.config["rcu"] = rcu
        with open(os.path.join(run.root, "run.json"), "w") as f:
            json.dump(run.config, f, indent=1)

    bridge.run_bridge(run.sock, run.root, [rcu, "mcp"], ready=ready)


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
    print(f"interface language: {run.config['language']}")
    up = bridge_up(run)
    ready = run.config.setdefault("ready", {})
    for t in run.tasks:
        path = app_path(t.bundle)
        if path is None:
            print(f"{t.id:18s} {t.app:20s} not installed")
            ready[t.id] = False
            continue
        state = instance(t, run) if t.launch else ("running" if running(t.bundle) else "installed")
        label = {"run": "running with the run's own profile", "person": "running with the person's own profile",
                 "none": "installed"}.get(state, state)
        print(f"{t.id:18s} {t.app:20s} {label}")
        if t.launch and state == "person":
            print(f"    quit {t.app} first: the task needs an instance of its own, and the person's would be changed")
            ready[t.id] = False
            continue
        ready[t.id] = not t.launch or state == "run"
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
                    if instance(t, run) == "run":
                        break
                    subprocess.run(["sleep", "0.5"])
                ready[t.id] = instance(t, run) == "run"
                print("    started with a profile of the run's own" if ready[t.id] else "    started, but no instance with the run's profile appeared")
            elif not t.launch and state != "running":
                r = call(run, "act", {"app": t.app, "program": f'launch "{t.app}"', "time_budget_ms": 60000, "observe": "none"})
                print("    launch: " + r["text"].splitlines()[0][:120])
            r = call(run, "look", {"app": t.app, "budget": 800})
            for line in [l.strip() for l in r["text"].splitlines() if l.startswith("window")][:8]:
                print("    " + line[:140])
        except OSError as e:
            print(f"    the bridge did not answer: {e}")
    with open(os.path.join(run.root, "run.json"), "w") as f:
        json.dump(run.config, f, indent=1)
    if not args.launch:
        print("with --launch (and the bridge running) each app is started as its task needs it and its windows are "
              "listed, so that splash screens, welcome pages and first-run dialogs are found before a task meets them")


def cmd_workflow_args(args):
    run = Run(args.run or latest())
    if not os.path.exists(run.host_doc):
        raise SystemExit("no host-doc.md yet: start the bridge with `hostbench.py serve` first")
    ready = run.config.get("ready", {})
    chosen, skipped = [], []
    for t in run.tasks:
        if t.launch and not (ready.get(t.id) and instance(t, run) == "run"):
            skipped.append(t.id)
        else:
            chosen.append(t)
    if skipped and not args.skip_unready:
        raise SystemExit(f"not ready (their app must run with the run's own profile; run `preflight --launch`): "
                         f"{', '.join(skipped)}; or pass --skip-unready to leave them out")
    body = {"run": run.root, "sock": run.sock, "cu": os.path.join(HERE, "cu.py"), "doc": run.host_doc,
            "language": run.config["language"], "maxCalls": args.max_calls,
            "results": os.path.join(run.root, "host-results.json"),
            "tasks": [{"id": t.id, "app": t.app, "goal": t.goal(run), "out": run.out(t.id), "allow": list(t.allow),
                       "ownInstance": bool(t.launch)} for t in chosen]}
    if skipped:
        print(f"left out: {', '.join(skipped)}", file=sys.stderr)
    print(json.dumps(body, ensure_ascii=False, indent=1))


def cmd_verify(args):
    run = Run(args.run or latest())
    chosen = T.by_id(args.task) if args.task else run.tasks
    results = {}
    path = os.path.join(run.root, "verify.json")
    if os.path.exists(path):
        with open(path) as f:
            results = json.load(f)
    for t in chosen:
        ok, note = t.verify(run)
        results[t.id] = {"pass": ok, "note": note, "at": datetime.datetime.now().isoformat(timespec="seconds")}
        print(f"{t.id:16s} {'PASS' if ok else 'FAIL'}  {note}")
    with open(path, "w") as f:
        json.dump(results, f, indent=1)


def cmd_report(args):
    run = Run(args.run or latest())
    calls = []
    log = os.path.join(run.root, "logs", "calls.jsonl")
    if os.path.exists(log):
        with open(log) as f:
            calls = [json.loads(line) for line in f if line.strip()]
    verified = {}
    if os.path.exists(os.path.join(run.root, "verify.json")):
        with open(os.path.join(run.root, "verify.json")) as f:
            verified = json.load(f)
    host = {}
    host_file = args.host or os.path.join(run.root, "host-results.json")
    if os.path.exists(host_file):
        with open(host_file) as f:
            for item in json.load(f):
                host[item.get("task") or item.get("id")] = item.get("result") or {}
    print("| Task | App (toolkit) | Calls | Time | Server | Text | Pictures | Verified | Host said |")
    print("| --- | --- | --- | --- | --- | --- | --- | --- | --- |")
    for t in run.tasks:
        mine = [c for c in calls if c.get("tag") == t.id]
        if mine:
            wall = mine[-1]["ts"] + mine[-1]["ms"] / 1000 - mine[0]["ts"]
            stats = (f"{len(mine)} | {wall:.0f} s | {sum(c['ms'] for c in mine) / 1000:.1f} s | "
                     f"{sum(c['text_chars'] for c in mine) / 1000:.1f}k | {sum(c['images'] for c in mine)}")
        else:
            stats = "0 | – | – | – | –"
        v = verified.get(t.id)
        verdict = "–" if v is None else ("pass" if v["pass"] else "FAIL: " + v["note"][:80])
        h = host.get(t.id, {})
        said = "–" if not h else ("blocked: " + h.get("blocked_reason", "")[:60] if h.get("blocked")
                                  else ("done" if h.get("claimed_success") else "not done"))
        print(f"| {t.id} | {t.app} ({t.toolkit}) | {stats} | {verdict} | {said} |")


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
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="command", required=True)
    sub.add_parser("tasks").set_defaults(fn=cmd_tasks)
    sp = sub.add_parser("prepare")
    sp.add_argument("--run")
    sp.add_argument("--tasks", help="comma-separated task ids (default: the default tasks)")
    sp.add_argument("--all", action="store_true", help="every task, the optional ones too")
    sp.add_argument("--keep-earlier", action="store_true",
                    help="prepare although an earlier run's settings were not put back")
    sp.set_defaults(fn=cmd_prepare)
    sp = sub.add_parser("serve")
    sp.add_argument("--run")
    sp.add_argument("--rcu", help="the rcu binary (default: .build/release/rcu)")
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
