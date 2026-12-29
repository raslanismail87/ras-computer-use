#!/usr/bin/env python3
"""Calls one tool of the computer-use server behind the bridge.

usage: cu.py <socket> <tool> [<json args> | @<file> | -]
Prints the tool's text result; a picture is saved to a file whose path is printed last. CU_TAG names the task the
call belongs to in the bridge's log.
"""
import json
import os
import socket
import sys


def main():
    sock_path, tool = sys.argv[1], sys.argv[2]
    raw = sys.argv[3] if len(sys.argv) > 3 else "{}"
    if raw == "-":
        raw = sys.stdin.read()
    elif raw.startswith("@"):
        with open(raw[1:]) as f:
            raw = f.read()
    try:
        args = json.loads(raw)
    except ValueError as e:
        print(f"the arguments are not valid JSON: {e}")
        sys.exit(2)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(45)
        try:
            s.connect(sock_path)
            with s.makefile("rwb") as f:
                f.write((json.dumps({"tool": tool, "args": args, "tag": os.environ.get("CU_TAG", "")}) + "\n").encode())
                f.flush()
                r = json.loads(f.readline())
        except (OSError, ValueError) as e:
            sys.exit(f"Bridge unavailable ({e}). Stop. Input may be partial, do not replay.")
    if tool == "__tools__":
        print(json.dumps(r, indent=1))
        return
    print(r.get("text", ""))
    for path in r.get("images", []):
        print(f"[picture saved: {path}]")
    if r.get("halted") or r.get("refused"):
        sys.exit(3)


if __name__ == "__main__":
    main()
