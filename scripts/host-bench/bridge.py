#!/usr/bin/env python3
"""Keeps one `rcu mcp` server running and serves its tools over a unix socket, so that an agent can call them from a
shell, one call per command, as a host calls them over MCP.

usage: bridge.py <socket> <run dir> -- <server command...>   (hostbench.py serve runs it for a prepared run)

A client connects, sends one JSON line {"tool": ..., "args": {...}, "tag": ...} and reads one JSON line back.
{"tool": "__tools__"} returns the server's instructions and tool list; {"tool": "__stop__"} ends the bridge.
Every call is logged to <run dir>/logs/calls.jsonl (tool, task, status word, sizes and timing) and calls-full.jsonl
(what was sent and returned); pictures go to <run dir>/logs/pictures. calls-full.jsonl and the pictures hold what the
apps showed, the person's own windows included: they are for diagnosis on this Mac, not for sharing.
"""
import base64
import json
import math
import os
import re
import signal
import socket
import subprocess
import sys
import threading
import time

REQUEST_TIMEOUT_S = 10  # a client that connects and sends nothing must not hold every other call


def answering(sock_path):
    """Whether a bridge answers on the socket (a file left by one that was killed does not)."""
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(2)
    try:
        s.connect(sock_path)
        return True
    except OSError:
        return False
    finally:
        s.close()


def status_word(text):
    """The kind of result without its content: `succeeded`, `needs_help`, ... for act and do, else the tool's own
    first word."""
    first = text.split("\n", 1)[0] if text else ""
    m = re.match(r"status:\s*([a-z_]+)", first)
    if m:
        return m.group(1)
    return first.split(":", 1)[0][:20] if first else ""


def run_bridge(sock_path, run, cmd, ready=None):
    """Serves until a client sends __stop__ or the process is told to end. `ready(instructions, tools)` runs once the
    server has listed its tools."""
    if os.path.exists(sock_path):
        if answering(sock_path):
            raise SystemExit(f"a bridge already serves {sock_path}; stop it first (hostbench.py stop)")
        os.unlink(sock_path)
    logs = os.path.join(run, "logs")
    pictures = os.path.join(logs, "pictures")
    os.makedirs(pictures, exist_ok=True)
    with open(os.path.join(logs, "server.stderr"), "a") as err_file:
        server = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=err_file, env=dict(os.environ))
    lock = threading.Lock()
    next_id = [0]

    def rpc(method, params=None, notify=False):
        with lock:
            msg = {"jsonrpc": "2.0", "method": method}
            if params is not None:
                msg["params"] = params
            if not notify:
                next_id[0] += 1
                msg["id"] = next_id[0]
            server.stdin.write((json.dumps(msg) + "\n").encode())
            server.stdin.flush()
            if notify:
                return None
            while True:
                line = server.stdout.readline()
                if not line:
                    raise RuntimeError("the server closed its output")
                try:
                    m = json.loads(line)
                except ValueError:
                    continue
                if m.get("id") == msg["id"] and ("result" in m or "error" in m):
                    return m

    def end(*_):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, end)
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        init = rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                  "clientInfo": {"name": "host-bench", "version": "1"}})
        rpc("notifications/initialized", notify=True)
        tools = rpc("tools/list", {}).get("result", {}).get("tools", [])
        listener.bind(sock_path)
        listener.listen(8)
        if ready:
            ready(init.get("result", {}).get("instructions"), tools)
        print("ready", flush=True)
        stop = False
        last_end = {}
        while not stop:
            conn, _ = listener.accept()
            try:
                conn.settimeout(REQUEST_TIMEOUT_S)
                f = conn.makefile("rwb")
                req = json.loads(f.readline())
                conn.settimeout(None)
                tool = req.get("tool")
                if tool == "__stop__":
                    stop = True
                    f.write(b'{"ok":true}\n')
                    f.flush()
                    continue
                if tool == "__tools__":
                    body = {"instructions": init.get("result", {}).get("instructions"), "tools": tools}
                    f.write((json.dumps(body) + "\n").encode())
                    f.flush()
                    continue
                reply = call_tool(rpc, req, logs, pictures, last_end)
                f.write((json.dumps(reply) + "\n").encode())
                f.flush()
            except Exception as e:  # one failed connection must not end the bridge
                try:
                    conn.sendall((json.dumps({"ms": 0, "text": f"bridge error before the call: {e}", "images": []}) + "\n").encode())
                except OSError:
                    pass
            finally:
                conn.close()
    finally:
        try:
            server.stdin.close()
            server.wait(timeout=5)
        except Exception:
            server.kill()
        listener.close()
        if os.path.exists(sock_path):
            os.unlink(sock_path)


def call_tool(rpc, req, logs, pictures, last_end=None):
    """Runs one tool call and returns the reply. Once the tool has run, its result reaches the caller whatever happens
    to the pictures and logs: an error there must not read as a call that did nothing, which a host would repeat."""
    tag = re.sub(r"[^A-Za-z0-9._-]", "_", str(req.get("tag") or "call"))[:60]
    started = time.time()
    gap_ms = round(1000 * max(0.0, started - last_end[tag])) if (last_end is not None and tag in last_end) else 0
    try:
        r = rpc("tools/call", {"name": req.get("tool"), "arguments": req.get("args", {})})
    except Exception as e:
        return {"ms": round(1000 * (time.time() - started)), "images": [],
                "text": f"bridge error during the call: {e}. The tool may have acted before it failed: look at the app "
                        "before repeating anything."}
    ended = time.time()
    if last_end is not None:
        last_end[tag] = ended
    ms = round(1000 * (ended - started))
    res = r.get("result") or {}
    blocks = res.get("content", [])
    text = "\n".join(b.get("text", "") for b in blocks if b.get("type") == "text")
    if r.get("error"):
        text = "error: " + json.dumps(r["error"])
    images, notes = [], []
    try:
        for i, b in enumerate(b for b in blocks if b.get("type") == "image"):
            ext = "jpg" if "jpeg" in b.get("mimeType", "") else "png"
            path = os.path.join(pictures, f"{tag}-{int(started * 1000)}-{i + 1}.{ext}")
            with open(path, "wb") as out:
                out.write(base64.b64decode(b["data"]))
            images.append(path)
    except Exception as e:
        notes.append(f"(bridge: the call was carried out, but its picture could not be saved: {e})")
    timing = (res.get("structuredContent") or {}).get("timing") or {}
    engine_ms = timing.get("total_ms")
    rec = {"ts": started, "tag": tag, "tool": req.get("tool"), "ms": ms, "gap_ms": gap_ms,
           "text_chars": len(text), "images": len(images),
           "is_error": bool(res.get("isError") or r.get("error")), "args_chars": len(json.dumps(req.get("args", {}))),
           "status": status_word(text)}
    if engine_ms is not None:
        rec["engine_ms"] = round(float(engine_ms), 1)
    req_ts = req.get("request_ts")
    if isinstance(req_ts, (int, float)) and not isinstance(req_ts, bool) and math.isfinite(req_ts):
        rec["request_ts"] = float(req_ts)
    try:
        with open(os.path.join(logs, "calls.jsonl"), "a") as out:
            out.write(json.dumps(rec) + "\n")
        with open(os.path.join(logs, "calls-full.jsonl"), "a") as out:
            out.write(json.dumps(dict(rec, args=req.get("args", {}), text=text, pictures=images), ensure_ascii=False) + "\n")
    except Exception as e:
        notes.append(f"(bridge: the call was carried out, but it could not be logged: {e})")
    return {"ms": ms, "text": "\n".join([text] + notes), "images": images}


if __name__ == "__main__":
    run_bridge(sys.argv[1], sys.argv[2], sys.argv[sys.argv.index("--") + 1:])
