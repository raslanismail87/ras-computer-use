"""Issue and verify one native Computer trial without starting an RCU server."""
import json
import os
import time

DRIVER = "computer-use@openai-bundled"
METHODS = {"getApp", "getAXState", "getAXStateAndScreenshot", "getScreenshot", "click", "scroll",
           "drag", "selectText", "setValue", "performSecondaryAction", "paste", "pressKey", "typeText"}
INPUT = METHODS - {"getApp", "getAXState", "getAXStateAndScreenshot", "getScreenshot"}


def issue(run, task, max_calls, pid):
    if run.config.get("driver") != DRIVER or max_calls < 1:
        raise SystemExit("use a fresh Computer run and a positive call limit")
    with run.evaluation():
        run.check_open()
        if run.active() or run.attempt(task.id):
            raise SystemExit("another attempt is active or this task was issued already")
        if any(name != ".fixtures.json" for name in os.listdir(run.out(task.id))):
            raise SystemExit("task has existing outputs")
        issued = time.time_ns()
        attempt = {"driver": DRIVER, "tag": task.id + "." + run.config["run_id"], "issued_ns": issued,
                   "issued": issued / 1e9, "pid": pid, "max_calls": max_calls}
        with open(os.path.join(run.root, "attempts", task.id + ".json"), "x") as f:
            json.dump(attempt, f)
    return dict(attempt, task=task.id, app=task.bundle, goal=task.goal(run), out=run.out(task.id))


def check_trace(attempt, trace, now_ms):
    if not isinstance(trace, dict) or trace.get("tag") != attempt["tag"] or trace.get("driver") != DRIVER:
        return "missing or unmatched Computer trace"
    events = trace.get("events")
    if not isinstance(events, list) or not 1 <= len(events) <= attempt["max_calls"]:
        return "missing or excessive Computer events"
    last = attempt["issued_ns"] // 1_000_000
    sent = False
    for event in events:
        if not isinstance(event, dict) or set(event) != {"method", "start_ms", "end_ms", "ok"}:
            return "invalid Computer event"
        start, end = event["start_ms"], event["end_ms"]
        if (type(start) is not int or type(end) is not int or not last <= start <= end <= now_ms or
                not isinstance(event["method"], str) or event["method"] not in METHODS or type(event["ok"]) is not bool):
            return "invalid Computer method, timestamp or status"
        last = end
        sent |= event["method"] in INPUT and event["ok"]
    if trace.get("takeover") is not False:
        return "takeover or missing status"
    return None if sent else "no successful Computer input recorded"


def verify(run, task, attempt, host):
    trace = host.get("trace")
    issue = check_trace(attempt, trace, time.time_ns() // 1_000_000)
    if host.get("result", {}).get("takeover") or (isinstance(trace, dict) and trace.get("takeover")):
        path = os.path.join(run.root, "halted.json")
        if not os.path.exists(path):
            with open(path, "x") as f:
                json.dump({"tag": attempt["tag"], "reason": "takeover", "at": time.time()}, f)
    if issue or run.halted:
        return False, issue or "benchmark halted"
    return task.verify(run)
