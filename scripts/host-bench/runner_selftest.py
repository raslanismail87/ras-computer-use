#!/usr/bin/env python3
"""Exercise the host benchmark with a fake MCP process and scratch files only."""
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import bridge
import external
import hostbench as bench


FAKE_HOST = '''
import functools
import json
from pathlib import Path
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv.pop(1))
activity = Path(sys.argv.pop(1))
import bridge
import hostbench
bridge.run_bridge = functools.partial(bridge.run_bridge,
    clock=lambda: json.loads(activity.read_text())["now"],
    idle_seconds=lambda: json.loads(activity.read_text())["idle"])
hostbench.main()
'''


FAKE_SERVER = '''#!/usr/bin/env python3
import json
import sys
for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    if msg["method"] == "initialize":
        result = {"instructions": "synthetic server"}
    elif msg["method"] == "tools/list":
        result = {"tools": [{"name": "use"}]}
    else:
        text = msg["params"]["arguments"].get("fixture", "frame synthetic")
        result = {"isError": text.startswith("Stopped"), "content": [{"type":"text", "text":text}]}
    print(json.dumps({"jsonrpc":"2.0", "id":msg["id"], "result":result}), flush=True)
'''


def capture(fn, **args):
    with redirect_stdout(io.StringIO()) as buff:
        fn(SimpleNamespace(**args))
    return buff.getvalue()


class RunnerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.exe = self.root / "fixture"
        self.exe.write_text(FAKE_SERVER)
        self.exe.chmod(0o700)
        self.skill = self.root / "guide.md"
        self.skill.write_text("synthetic guide")
        self.activity = self.root / "activity.json"
        self.set_input(10, 9)
        self.run = self.prepare("one")

    def set_input(self, now, idle):
        bench.write_json(str(self.activity), {"now": now, "idle": idle})

    def prepare(self, name, tasks="textedit-files,textedit-scripts"):
        root = str(self.root / name)
        with patch.object(bench, "RUNS", str(self.root / "runs")), patch.object(bench, "ui_language", return_value="English"):
            capture(bench.cmd_prepare, run=root, tasks=tasks, suite="default", all=False,
                    seed=9, keep_earlier=False)
        return bench.Run(root)

    def serve(self):
        server = subprocess.Popen([sys.executable, "-I", "-c", FAKE_HOST, str(HERE), str(self.activity), "serve",
                                   "--run", self.run.root, "--rcu", str(self.exe), "--skill", str(self.skill)],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        def close():
            if server.poll() is None:
                server.terminate()
            server.communicate(timeout=5)
        self.addCleanup(close)
        self.assertTrue(select.select([server.stdout], [], [], 10)[0])
        if server.stdout.readline().strip() != "ready":
            self.fail(server.communicate(timeout=5)[1])
        return server

    def issue(self, task=None, max_calls=5):
        body = capture(bench.cmd_workflow_args, run=self.run.root, task=task,
                       skip_unready=False, max_calls=max_calls)
        return json.loads(body)

    def verify(self, task):
        return capture(bench.cmd_verify, run=self.run.root, task=[task])

    def test_computer_is_separate_and_requires_tagged_input(self):
        self.run.config["driver"] = external.DRIVER
        bench.write_json(os.path.join(self.run.root, "run.json"), self.run.config)
        task = self.run.tasks[0]
        attempt = external.issue(self.run, task, 3, None)
        with self.assertRaisesRegex(SystemExit, "cannot use"):
            capture(bench.cmd_serve, run=self.run.root)
        with self.assertRaisesRegex(SystemExit, "already|active"):
            external.issue(self.run, task, 3, None)
        now = time.time_ns() // 1_000_000
        event = {"method": "drag", "start_ms": now, "end_ms": now, "ok": True}
        trace = {"events": [event], "tag": attempt["tag"], "driver": external.DRIVER, "takeover": False}
        self.assertIsNone(external.check_trace(attempt, trace, now))
        for wrong in [None, dict(trace, tag="stale"), dict(trace, takeover=True),
                      dict(trace, events=[dict(event, method="getScreenshot")]),
                      dict(trace, events=[dict(event, end_ms=now+1)]),
                      dict(trace, events=[event]*4), dict(trace, events=[dict(event, ok=False)])]:
            self.assertIsNotNone(external.check_trace(attempt, wrong, now))
        with patch.object(task, "verify", return_value=(True, "valid")) as verify:
            self.assertFalse(external.verify(self.run, task, attempt, {})[0])
            verify.assert_not_called()
            self.assertTrue(external.verify(self.run, task, attempt, {"trace": trace})[0])
            verify.assert_called_once()
        self.assertIn("missing", self.verify(task.id))
        self.assertFalse(self.run.verified[task.id]["pass"])

    def test_computer_takeover_stops_run(self):
        self.run.config["driver"] = external.DRIVER
        task = self.run.tasks[0]
        attempt = external.issue(self.run, task, 3, None)
        ok, _ = external.verify(self.run, task, attempt, {"result": {"takeover": True}})
        self.assertFalse(ok)
        self.assertEqual(self.run.halted["tag"], attempt["tag"])
        with self.assertRaises(SystemExit):
            self.run.check_open()

    def test_isolation(self):
        two = self.prepare("two")
        self.assertNotEqual(two.config["run_id"], self.run.config["run_id"])
        self.assertNotEqual(two.out("textedit-files"), self.run.out("textedit-files"))
        with self.assertRaises(SystemExit):
            self.prepare("one")
        with self.assertRaises(SystemExit):
            self.prepare("duplicate", "textedit-files,textedit-files")
        self.serve()
        Path(self.run.out("textedit-files"), "leftover.txt").touch()
        with self.assertRaisesRegex(SystemExit, "existing outputs"):
            self.issue()

    def test_attempts_and_reports(self):
        self.serve()
        run = bench.Run(self.run.root)
        self.assertIn("synthetic guide", Path(run.host_doc).read_text())
        self.assertEqual(run.config["identity"]["skill_sha256"], bench.T.digest(self.skill))
        self.assertEqual(run.config["identity"]["rcu_sha256"], bench.T.digest(self.exe))
        body = self.issue(max_calls=1)
        self.assertEqual(len(body["tasks"]), 1)
        t = body["tasks"][0]
        self.assertIn(run.config["run_id"], t["tag"])
        with self.assertRaisesRegex(SystemExit, "already active"):
            self.issue()
        self.assertTrue(bench.call(run, "use", {}, tag="wrong")["refused"])
        self.assertIn("frame", bench.call(run, "use", {}, tag=t["tag"])["text"])
        self.assertTrue(bench.call(run, "use", {}, tag=t["tag"])["refused"])
        item = {"task": t["id"], "tag": t["tag"], "model": "fixture",
                "agent_ms": 1800, "result": {"claimed_success": True}}
        bench.write_json(body["results"], [item])
        self.assertIn("FAIL", self.verify(t["id"]))
        self.assertTrue(bench.call(run, "use", {}, tag=t["tag"])["refused"])
        with self.assertRaises(SystemExit):
            self.issue(task=t["id"])
        second = self.issue()
        self.assertNotEqual(second["results"], body["results"])
        self.assertNotEqual(second["tasks"][0]["tag"], t["tag"])
        self.assertIn("no recorded calls", self.verify(second["tasks"][0]["id"]))
        report = capture(bench.cmd_report, run=run.root, host=None)
        self.assertIn("false success", report)
        self.assertIn("1.800", report)
        self.assertIn("failed", report)
        self.assertEqual(len(bench.task_calls(run)[t["tag"]]), 1)
        bench.write_json(body["results"], [item, item])
        with self.assertRaisesRegex(SystemExit, "duplicate"):
            capture(bench.cmd_report, run=run.root, host=None)

    def test_interruption_latches(self):
        server = self.serve()
        task = self.issue()["tasks"][0]
        reply = bench.call(self.run, "use", {"fixture": "Stopped · human takeover."}, tag=task["tag"])
        self.assertEqual(reply["halted"], "takeover")
        self.assertEqual(bench.call(self.run, "use", {"app":"fixture"}, tag="preflight")["halted"], "takeover")
        self.assertEqual(len(bench.task_calls(self.run)[task["tag"]]), 1)
        self.verify(task["id"])
        with self.assertRaisesRegex(SystemExit, "halted"):
            self.issue()
        self.assertIn("takeover", capture(bench.cmd_report, run=self.run.root, host=None))
        self.assertTrue(bench.call(self.run, "__stop__", {})["ok"])
        self.assertEqual(server.wait(timeout=5), 0)
        with self.assertRaisesRegex(SystemExit, "halted"):
            capture(bench.cmd_serve, run=self.run.root, rcu=str(self.exe), skill=str(self.skill))

    def test_interruption_before_reacquisition(self):
        self.serve()
        task = self.issue()["tasks"][0]
        self.set_input(11, 10)
        self.assertIn("frame", bench.call(self.run, "use", {}, tag=task["tag"])["text"])
        self.set_input(15, 2)
        reply = bench.call(self.run, "use", {"app": "fixture"}, tag=task["tag"])
        self.assertEqual(reply["halted"], "takeover")
        self.assertEqual(self.run.halted["tag"], task["tag"])
        self.set_input(70, 60)
        self.assertEqual(bench.call(self.run, "use", {}, tag=task["tag"])["halted"], "takeover")
        self.assertEqual(len(bench.task_calls(self.run)[task["tag"]]), 1)

    def test_interruption_during_verification(self):
        self.serve()
        task = self.issue()["tasks"][0]
        self.assertIn("frame", bench.call(self.run, "use", {}, tag=task["tag"])["text"])
        self.set_input(30, 12)
        self.verify(task["id"])
        with self.assertRaisesRegex(SystemExit, "halted"):
            self.issue()
        self.assertEqual(self.run.halted["reason"], "takeover")
        self.assertIsNone(self.run.attempt("textedit-scripts"))
        self.assertEqual(len(bench.task_calls(self.run)[task["tag"]]), 1)

    def test_guard_does_not_replace_last_reply_time(self):
        self.serve()
        task = self.issue()["tasks"][0]
        self.set_input(20, 15)
        self.assertIn("frame", bench.call(self.run, "use", {}, tag=task["tag"])["text"])
        self.set_input(30, 13)
        self.assertTrue(bench.call(self.run, "__guard__", {})["ok"])
        self.set_input(33, 4)
        self.assertEqual(bench.call(self.run, "use", {}, tag=task["tag"])["halted"], "takeover")

    def test_missing_input_timer_stops_before_input(self):
        self.serve()
        task = self.issue()["tasks"][0]
        self.set_input(11, -1)
        self.assertEqual(bench.call(self.run, "use", {}, tag=task["tag"])["halted"], "monitor lost")
        self.assertEqual(bench.task_calls(self.run), {})
        self.assertEqual(self.run.halted["reason"], "monitor lost")

    def test_blocked_and_unavailable(self):
        task = self.run.tasks[0]
        self.run.config["ready"] = {task.id: False}
        self.assertEqual(bench.outcome(self.run, task, None, None, {}), "unavailable")
        self.assertEqual(bench.outcome(self.run, task, {"tag":"t"}, {"pass":False}, {"blocked":True}), "blocked")
        self.assertEqual(bench.outcome(self.run, task, {"tag":"t"}, {"pass":True}, {}), "verified")
        self.assertEqual(bridge.interruption("cancelled: input monitoring ended"), "monitor lost")
        self.assertEqual(bridge.interruption("Stopped", "external_input"), "takeover")
        self.assertEqual(bridge.interruption("Stopped", "monitor_lost"), "monitor lost")
        self.assertEqual(bridge.interruption("takeover detected (external input)"), "takeover")
        self.assertEqual(bridge.interruption("window focus lost"), "focus lost")
        self.assertEqual(bridge.interruption("window focus or input monitor lost"), "monitor lost")
        self.assertEqual(bridge.interruption("mouse or keyboard in use"), "user busy")
        self.assertIsNone(bridge.interruption("stale frame"))


if __name__ == "__main__":
    unittest.main()
