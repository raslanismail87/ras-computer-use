#!/usr/bin/env python3
"""Generalisation tasks outside the benchmark suite: set up a sandbox, run one `rcu do` call, verify the outcome.

Usage: dogfood.py list | run <id>... | verify <id>
Results are appended to results.jsonl (one line per run) next to this file.
"""
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
import zipfile
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "sandbox")
RCU = os.path.join(HERE, "..", "..", "plugin", "ras-computer-use", "libexec", "rcu")


def pdf_text(path):
    data = open(path, "rb").read()
    out = []
    for m in re.finditer(rb"stream\r?\n(.*?)\r?\nendstream", data, re.S):
        raw = m.group(1)
        try:
            raw = zlib.decompress(raw)
        except zlib.error:
            pass
        out.append(raw.decode("latin-1", "ignore"))
    return "\n".join(out)


def png_bytes(width, height, pixel):
    """An 8-bit RGB PNG whose pixel(x, y) returns (r, g, b)."""
    rows = b"".join(b"\x00" + bytes(c for x in range(width) for c in pixel(x, y)) for y in range(height))
    chunk = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def png_pixels(data):
    """(width, height, rows of RGBA tuples) of an 8-bit RGB/RGBA PNG."""
    width, height, depth, kind = struct.unpack(">IIBB", data[16:26])
    assert depth == 8 and kind in (2, 6), (depth, kind)
    idat, i = b"", 8
    while i < len(data):
        n = struct.unpack(">I", data[i:i + 4])[0]
        if data[i + 4:i + 8] == b"IDAT":
            idat += data[i + 8:i + 8 + n]
        i += 12 + n
    raw, bpp = zlib.decompress(idat), (3 if kind == 2 else 4)
    stride, rows, prev = width * bpp, [], bytearray(width * bpp)
    for y in range(height):
        f, line = raw[y * (stride + 1)], bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for x in range(stride):
            a = line[x - bpp] if x >= bpp else 0
            b, c = prev[x], prev[x - bpp] if x >= bpp else 0
            if f == 1: line[x] = (line[x] + a) & 255
            elif f == 2: line[x] = (line[x] + b) & 255
            elif f == 3: line[x] = (line[x] + (a + b) // 2) & 255
            elif f == 4:
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        rows.append([tuple(line[x:x + bpp]) + ((255,) if bpp == 3 else ()) for x in range(0, stride, bpp)])
        prev = line
    return width, height, rows


def kra(path):
    """(width, height, layer names, merged image rows) of a Krita document."""
    with zipfile.ZipFile(path) as z:
        doc = ET.fromstring(z.read("maindoc.xml"))
        merged = z.read("mergedimage.png")
    image = next(e for e in doc.iter() if e.tag.endswith("IMAGE"))
    names = [e.get("name") for e in doc.iter() if e.tag.endswith("layer")]
    return int(image.get("width")), int(image.get("height")), names, png_pixels(merged)[2]


def painted(rows, region):
    """Share of pixels in region (x0, y0, x1, y1 as fractions) that differ clearly from the top-left corner pixel."""
    h, w = len(rows), len(rows[0])
    bg = rows[0][0]
    x0, y0, x1, y1 = int(region[0] * w), int(region[1] * h), int(region[2] * w), int(region[3] * h)
    px = [rows[y][x] for y in range(y0, y1) for x in range(x0, x1)]
    return sum(max(abs(p[i] - bg[i]) for i in range(4)) > 60 for p in px) / max(1, len(px))


TASKS = {
    "D1": {
        "app": "TextEdit",
        "goal": 'In TextEdit, open {root}/d1/notes.txt, replace every "fox" with "cat", and save the file.',
        "setup": {"d1/notes.txt": "The quick brown fox jumps over the lazy dog.\nA fox is quick; the fox is brown.\n"},
    },
    "D2": {
        "app": "Numbers",
        "goal": "In Numbers, create a new blank spreadsheet, enter 12, 30 and 7 in cells A1, A2 and A3, put their sum in A4 "
                "with a formula, and export the spreadsheet as CSV to {root}/d2/sum.csv.",
        "setup": {},
    },
    "D3": {
        "app": "Pages",
        "goal": 'In Pages, create a new blank document, type the heading "Quarterly Plan", make it bold, and export the '
                "document as PDF to {root}/d3/plan.pdf.",
        "setup": {},
    },
    "D4": {
        "app": "com.google.Chrome.app.dnfpoenibinnbbckgbhendmlljoobcfg",
        "goal": 'In Excalidraw, draw an ellipse labelled "Idea" and export the drawing as SVG to {root}/d4/idea.svg.',
        "setup": {},
    },
    "D5": {
        "app": "Dictionary",
        "goal": 'In Dictionary, look up the word "ephemeral" and tell me its first definition.',
        "setup": {},
    },
    "D6": {
        "app": "TextEdit",
        "goal": "In TextEdit, create a new plain text document with the three lines apples, pears and plums, and save it "
                "as {root}/d6/fruit.txt.",
        "setup": {},
    },
    "D7": {
        "app": "System Information",
        "goal": "In System Information, tell me this Mac's model name.",
        "setup": {},
    },
    "D8": {
        "app": "Activity Monitor",
        "goal": 'In Activity Monitor, find the process named "Finder" and tell me its PID.',
        "setup": {},
    },
    "D9": {
        "app": "Visual Studio Code",
        "goal": 'In Visual Studio Code, open {root}/d9/settings.py, change "DEBUG = False" to "DEBUG = True", and save the file.',
        "setup": {"d9/settings.py": "# service settings\nDEBUG = False\nPORT = 8080\n"},
    },
    "D10": {
        "app": "Grapher",
        "goal": "In Grapher, create a new 2D graph of y = sin(x) and export it as PNG to {root}/d10/sine.png.",
        "setup": {},
    },
    "D11": {
        "app": "Safari",
        "windows": ["Order form"],
        "close": "Ablage \u203a Fenster schlie\u00dfen",
        "goal": 'In Safari, open file://{root}/d11/order.html, enter "Atlas" as the product and 3 as the quantity, press Place '
                "order, and tell me the confirmation text.",
        "setup": {"d11/order.html": """<!doctype html><html><head><meta charset="utf-8"><title>Order form</title></head><body>
<h1>Order form</h1>
<form onsubmit="event.preventDefault(); document.getElementById('result').textContent =
  'Order received: ' + document.getElementById('qty').value + ' x ' + document.getElementById('product').value;">
<label for="product">Product</label> <input id="product" name="product" type="text">
<label for="qty">Quantity</label> <input id="qty" name="qty" type="number" min="1">
<button type="submit">Place order</button>
</form>
<p id="result" role="status"></p>
</body></html>
"""},
    },
    "D12": {
        "app": "Font Book",
        "goal": 'In Font Book, tell me how many styles the font family "Avenir Next" has.',
        "setup": {},
    },
    "D13": {
        "app": "TextEdit",
        "goal": 'In TextEdit, open {root}/d13/letter.rtf, make the word "urgent" bold and red (#FF0000), and save the file.',
        "setup": {"d13/letter.txt": "Please read this urgent note today.\n"},
        "rtf": ("d13/letter.txt", "d13/letter.rtf"),
    },
    "K1": {
        "app": "org.krita",
        "goal": "In Krita, create a new image 640 pixels wide and 480 pixels high and save it as {root}/k1/blank.kra.",
        "setup": {},
    },
    "K2": {
        "app": "org.krita",
        "goal": 'In Krita, create a new 500 x 500 pixel image, add a new paint layer named "Sketch", and save it as '
                "{root}/k2/layers.kra.",
        "setup": {},
    },
    "K3": {
        "app": "org.krita",
        "goal": "In Krita, open {root}/k3/photo.png, rotate the image 90 degrees clockwise, and save it as {root}/k3/rotated.kra.",
        "setup": {"k3/photo.png": png_bytes(300, 200, lambda x, y: (20, 20, 20) if x < 150 else (240, 240, 240))},
    },
    "K4": {
        "app": "org.krita",
        "goal": "In Krita, create a new 400 x 300 pixel image, set the brush size to 10 px, draw a straight horizontal line "
                "across the middle of the canvas with the brush, and save it as {root}/k4/line.kra.",
        "setup": {},
    },
    "K5": {
        "app": "org.krita",
        "goal": "In Krita, create a new 300 x 200 pixel image and export it as PNG to {root}/k5/export.png.",
        "setup": {},
    },
    "K6": {
        "app": "org.krita",
        "goal": "In Krita, open {root}/k6/size.png and tell me the image size in pixels.",
        "setup": {"k6/size.png": png_bytes(123, 77, lambda x, y: (200, 120, 40))},
    },
    "K7": {
        "app": "org.krita",
        "goal": 'In Krita, open {root}/k7/art.png, rename its layer to "Background art", and save it as {root}/k7/art.kra.',
        "setup": {"k7/art.png": png_bytes(160, 120, lambda x, y: (40, 90, 200) if (x // 20 + y // 20) % 2 else (250, 250, 250))},
    },
}


def shell(*args):
    return subprocess.run(list(args), capture_output=True, text=True).stdout


def check(tid, result):
    """(verified, detail) from the files the task must leave and the run's result."""
    r = lambda p: os.path.join(ROOT, p)
    try:
        if tid == "D1":
            t = open(r("d1/notes.txt")).read()
            return ("fox" not in t and t.count("cat") == 3, repr(t))
        if tid == "D2":
            t = open(r("d2/sum.csv"), encoding="utf-8-sig").read()
            nums = re.findall(r"-?\d+(?:\.\d+)?", t)
            return (nums[:4] == ["12", "30", "7", "49"], repr(t[:200]))
        if tid == "D3":
            p = r("d3/plan.pdf")
            ok = open(p, "rb").read(5) == b"%PDF-"
            text = subprocess.run(["swift", os.path.join(HERE, "pdftext.swift"), p], capture_output=True, text=True).stdout
            found = "Quarterly Plan" in text or "Quarterly Plan" in pdf_text(p)
            return (ok and found, f"pdf={ok} text_found={found}")
        if tid == "D4":
            t = open(r("d4/idea.svg")).read()
            return ("<svg" in t and "Idea" in t and ("ellipse" in t or "<path" in t), f"{len(t)} chars, Idea={'Idea' in t}")
        if tid == "D5":
            text = json.dumps(result or {}).lower()
            return ("lasting" in text or "short time" in text or "brief" in text or "kurz" in text or "vergänglich" in text,
                    (result or {}).get("summary", "")[:200])
        if tid in ("K1", "K2"):
            w, h, names, _ = kra(r("k1/blank.kra" if tid == "K1" else "k2/layers.kra"))
            want = (640, 480) if tid == "K1" else (500, 500)
            return ((w, h) == want and (tid == "K1" or "Sketch" in names), f"{w}x{h} layers={names}")
        if tid == "K3":
            w, h, names, rows = kra(r("k3/rotated.kra"))
            top = sum(sum(p[:3]) / 3 for p in rows[len(rows) // 4]) / len(rows[0])
            bottom = sum(sum(p[:3]) / 3 for p in rows[3 * len(rows) // 4]) / len(rows[0])
            return ((w, h) == (200, 300) and top < 60 and bottom > 200, f"{w}x{h} top={top:.0f} bottom={bottom:.0f}")
        if tid == "K4":
            w, h, names, rows = kra(r("k4/line.kra"))
            band = max(painted(rows, (0.0, y / 20, 1.0, (y + 1) / 20)) for y in range(8, 12))
            across = painted(rows, (0.1, 0.4, 0.9, 0.6))
            cols = [any(max(abs(rows[y][x][i] - rows[0][0][i]) for i in range(4)) > 60 for y in range(int(0.35 * h), int(0.65 * h)))
                    for x in range(w)]
            outside = painted(rows, (0.0, 0.0, 1.0, 0.25)) + painted(rows, (0.0, 0.75, 1.0, 1.0))
            ok = (w, h) == (400, 300) and sum(cols) / w > 0.6 and outside < 0.01 and band > 0
            return (ok, f"{w}x{h} columns={sum(cols) / w:.2f} band={band:.3f} middle={across:.3f} outside={outside:.4f}")
        if tid == "K5":
            w, h, _ = png_pixels(open(r("k5/export.png"), "rb").read())
            return ((w, h) == (300, 200), f"{w}x{h}")
        if tid == "K6":
            text = json.dumps(result or {}, ensure_ascii=False)
            found = (result or {}).get("status") == "succeeded" and re.search(r"123\s*(x|×|by|\*)\s*77", text) is not None
            return (found, (result or {}).get("summary", "")[:160])
        if tid == "K7":
            w, h, names, _ = kra(r("k7/art.kra"))
            return ((w, h) == (160, 120) and "Background art" in names, f"{w}x{h} layers={names}")
        if tid in ("D7", "D8", "D11", "D12"):
            text = json.dumps(result or {}, ensure_ascii=False)
            if tid == "D7":
                model = re.search(r"Model Name: (.+)", shell("system_profiler", "SPHardwareDataType"))
                want = model.group(1).strip() if model else "?"
            elif tid == "D8":
                want = shell("pgrep", "-x", "Finder").split()[0]
            elif tid == "D11":
                want = "Order received: 3 x Atlas"
            else:
                want = shell("swift", os.path.join(HERE, "fontstyles.swift"), "Avenir Next").strip()
            found = (result or {}).get("status") == "succeeded" and re.search(r"(?<!\d)" + re.escape(want) + r"(?!\d)", text) is not None
            return (found, f"want {want!r} in answer; {(result or {}).get('observation', '')[:160]!r}")
        if tid == "D9":
            t = open(r("d9/settings.py")).read()
            return ("DEBUG = True" in t and "DEBUG = False" not in t and "PORT = 8080" in t, repr(t))
        if tid == "D10":
            data = open(r("d10/sine.png"), "rb").read()
            return (data[:8] == b"\x89PNG\r\n\x1a\n" and len(data) > 2000, f"{len(data)} bytes")
        if tid == "D13":
            t = open(r("d13/letter.rtf"), encoding="latin-1").read()
            reds = [i + 1 for i, m in enumerate(re.findall(r"\\red(\d+)\\green(\d+)\\blue(\d+)", t))
                    if int(m[0]) >= 240 and int(m[1]) <= 20 and int(m[2]) <= 20]
            at = t.find("urgent")
            before = t[max(0, at - 120):at]
            bold = re.search(r"\\b(?![0a-z])", before) is not None and not before.rstrip().endswith("\\b0")
            colour = any(re.search(r"\\cf%d(?!\d)" % i, before) for i in reds)
            return (at >= 0 and bold and colour and "Please read this" in t, f"reds={reds} bold={bold} colour={colour}")
        if tid == "D6":
            t = open(r("d6/fruit.txt")).read()
            lines = [l.strip() for l in t.strip().splitlines()]
            return (lines == ["apples", "pears", "plums"] and not t.startswith("{\\rtf"), repr(t[:120]))
    except FileNotFoundError as e:
        return (False, f"missing {e.filename}")
    return (False, "unknown task")


def tidy(tid):
    """Closes windows still showing this task's sandbox files from an earlier run (TextEdit saves in place)."""
    names = {os.path.basename(p) for p in TASKS[tid]["setup"]} | {os.path.basename(TASKS[tid].get("rtf", ("", ""))[1])}
    names |= {n.replace(".txt", ".rtf") for n in names} | {n + ".rtf" for n in names} | set(TASKS[tid].get("windows", []))
    app = TASKS[tid]["app"]
    try:
        snap = json.loads(subprocess.run([RCU, "look", "--app", app, "--json"], capture_output=True, text=True, timeout=30).stdout or "{}")
    except (json.JSONDecodeError, subprocess.TimeoutExpired):
        return
    for w in snap.get("windows", []):
        if w.get("title") in names - {""}:
            close = TASKS[tid].get("close", "Ablage \u203a Schlie\u00dfen")
            program = f'1 menu "Fenster \u203a {w["title"]}"\n2 menu "{close}" -> gone window "{w["title"]}"'
            subprocess.run([RCU, "act", "--app", app, "--program", program], capture_output=True, text=True, timeout=60)


def setup(tid):
    tidy(tid)
    d = os.path.join(ROOT, tid.lower())
    # Emptied, not recreated: an app's file panel remembers the folder itself, and a new folder at the same path would
    # leave it pointing at the deleted one.
    os.makedirs(d, exist_ok=True)
    for name in os.listdir(d):
        path = os.path.join(d, name)
        shutil.rmtree(path) if os.path.isdir(path) and not os.path.islink(path) else os.remove(path)
    for rel, content in TASKS[tid]["setup"].items():
        with open(os.path.join(ROOT, rel), "wb" if isinstance(content, bytes) else "w") as f:
            f.write(content)
    if "rtf" in TASKS[tid]:
        src, dst = TASKS[tid]["rtf"]
        subprocess.run(["textutil", "-convert", "rtf", "-output", os.path.join(ROOT, dst), os.path.join(ROOT, src)], check=True)
        os.remove(os.path.join(ROOT, src))


def run(tid):
    t = TASKS[tid]
    setup(tid)
    goal = t["goal"].format(root=ROOT)
    started = time.time()
    p = subprocess.run([RCU, "do", "--app", t["app"], "--budget-ms", "180000", "--json", goal], capture_output=True, text=True)
    elapsed = time.time() - started
    try:
        result = json.loads(p.stdout)
    except json.JSONDecodeError:
        result = None
    ok, detail = check(tid, result)
    timing = (result or {}).get("timing", {})
    line = {"task": tid, "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(started)), "seconds": round(elapsed, 1),
            "status": (result or {}).get("status"), "verification": (result or {}).get("verification"),
            "outcome_verified": ok, "detail": detail, "engine_ms": timing.get("totalMs"),
            "planning_calls": timing.get("planningCalls"), "skill": (result or {}).get("skill"),
            "summary": (result or {}).get("summary")}
    with open(os.path.join(HERE, "results.jsonl"), "a") as f:
        f.write(json.dumps(line) + "\n")
    log = os.path.join(HERE, "logs")
    os.makedirs(log, exist_ok=True)
    stamp = line["ts"].replace(":", "")
    open(os.path.join(log, f"{tid}-{stamp}.stderr.log"), "w").write(p.stderr)
    open(os.path.join(log, f"{tid}-{stamp}.json"), "w").write(p.stdout)
    print(json.dumps(line, indent=1))


if __name__ == "__main__":
    cmd, ids = sys.argv[1], sys.argv[2:]
    if cmd == "list":
        for k, v in TASKS.items():
            print(k, v["app"], v["goal"].format(root=ROOT))
    elif cmd == "run":
        for i in ids:
            run(i)
    elif cmd == "verify":
        print(check(ids[0], None))
