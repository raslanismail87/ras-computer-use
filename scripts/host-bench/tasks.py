"""The benchmark's tasks. Each is something a person does in one app, chosen for the kind of UI it puts in front of
the engine (a toolkit, a canvas, a custom-drawn interface, web content), and each ends in files that a script checks
without trusting what the driving model reports.

A task gives the app as a host names it, the goal it hands the host, the fixtures it needs, and its verifier. Paths
come from the run (`Run`), never from this file.
"""
import getpass
import hashlib
import json
import os
import re
import shutil
import subprocess
import xml.etree.ElementTree as ET

import checks


class Task:
    """`settings` are the app's own settings files that a run changes (last-used sizes, colours, recent files): they
    are backed up when a run is prepared and can be put back afterwards. `domains` are its preferences domains, kept
    with `defaults export`. `launch(run)` gives the command that starts the app for the run when it must not start
    as it does for the person (a profile of its own); `marker(run)` is the argument by which that instance is known
    among the app's processes. Without them the engine's `launch` starts the app. `allow` names the confirmation
    classes the host may approve in this task, for the task's own document and output only (a delete in the task's
    own table, a submission to the benchmark's local form)."""

    def __init__(self, id, app, bundle, toolkit, exercises, goal, setup=None, verify=None, default=True, needs=(),
                 settings=(), domains=(), launch=None, marker=None, allow=(), page="order",
                 archetype="", primitive_actions=0):
        self.id, self.app, self.bundle, self.toolkit = id, app, bundle, toolkit
        self.exercises, self._goal, self._setup, self._verify = exercises, goal, setup, verify
        self.default, self.needs = default, tuple(needs)
        self.settings = tuple(os.path.expanduser(p) for p in settings)
        self.domains, self.launch, self._marker, self.allow = tuple(domains), launch, marker, tuple(allow)
        self.page = page
        self.archetype = archetype
        self.primitive_actions = primitive_actions

    def marker(self, run):
        return self._marker(run, self) if self._marker else ""

    def goal(self, run):
        return self._goal(run, self)

    def setup(self, run):
        os.makedirs(run.out(self.id), exist_ok=True)
        if self._setup:
            self._setup(run, self)

    def verify(self, run):
        try:
            return self._verify(run, self)
        except Exception as e:  # a verifier that cannot read the output fails the task, with the reason
            return False, f"check failed: {type(e).__name__}: {e}"


def digest(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def remember(run, task, path):
    """Records a fixture's digest, so a verifier can tell that the task left it unchanged."""
    marks = os.path.join(run.out(task.id), ".fixtures.json")
    known = json.load(open(marks)) if os.path.exists(marks) else {}
    known[path] = digest(path)
    with open(marks, "w") as f:
        json.dump(known, f)


def unchanged(run, task):
    marks = os.path.join(run.out(task.id), ".fixtures.json")
    if not os.path.exists(marks):
        return []
    return [os.path.basename(p) for p, d in json.load(open(marks)).items() if not os.path.exists(p) or digest(p) != d]


# Krita: a Qt painting app, the stand-in for Photoshop-class canvas editors ------------------------------------------

QUADRANTS = {"tl": (200, 30, 30), "tr": (40, 170, 60), "bl": (40, 60, 190), "br": (235, 215, 50)}


def quadrant_photo(path, width=320, height=200):
    def pixel(x, y):
        return QUADRANTS[("b" if y >= height // 2 else "t") + ("r" if x >= width // 2 else "l")]
    checks.write_png(path, width, height, pixel)


def krita_transform_setup(run, task):
    path = run.fixture(task.id, "krita-photo.png")
    quadrant_photo(path)
    remember(run, task, path)


def krita_transform_goal(run, task):
    return (f'Open {run.fixture(task.id, "krita-photo.png")} in Krita. Mirror the whole image horizontally (left and '
            f'right swap), then scale the whole image to 160 × 100 pixels. Export the result as PNG to '
            f'{run.out(task.id)}/photo-small.png. Do not save over the original file.')


def krita_transform_verify(run, task):
    path = os.path.join(run.out(task.id), "photo-small.png")
    if not os.path.exists(path):
        return False, "no photo-small.png"
    p = checks.Picture(path)
    problems = []
    if p.format != "png":
        problems.append(f"format {p.format}")
    if (p.width, p.height) != (160, 100):
        problems.append(f"size {p.width}×{p.height}")
    want = {"tl": QUADRANTS["tr"], "tr": QUADRANTS["tl"], "bl": QUADRANTS["br"], "br": QUADRANTS["bl"]}
    where = {"tl": (0.25, 0.25), "tr": (0.75, 0.25), "bl": (0.25, 0.75), "br": (0.75, 0.75)}
    for q, colour in want.items():
        got = p.at(*where[q])
        if not checks.close(got, colour):
            problems.append(f"{q} is {got}, expected about {colour}")
    problems += [f"{name} was changed" for name in unchanged(run, task)]
    return not problems, "; ".join(problems) or f"{p.width}×{p.height} png, mirrored"


def krita_draw_goal(run, task):
    out = run.out(task.id)
    return ('In Krita, create a new image of 600 × 400 pixels with a white background. In the left half draw a filled '
            'black circle about 150 pixels across. In the right half draw one red horizontal line, at least 10 pixels '
            f'thick and at least 150 pixels long. Save the image as {out}/drawing.kra and also export it as PNG to '
            f'{out}/drawing.png.')


def kra_document(path):
    """The maindoc.xml of a Krita document, and a Picture of its flattened image (mergedimage.png, which Krita writes
    into every .kra). Raises ValueError for a file that is not one."""
    import tempfile
    import zipfile
    try:
        with zipfile.ZipFile(path) as z:
            names = set(z.namelist())
            if "maindoc.xml" not in names or "mergedimage.png" not in names:
                raise ValueError(f"{os.path.basename(path)} is not a Krita document")
            doc = ET.fromstring(z.read("maindoc.xml"))
            with tempfile.TemporaryDirectory() as tmp:
                merged = os.path.join(tmp, "merged.png")
                with open(merged, "wb") as f:
                    f.write(z.read("mergedimage.png"))
                picture = checks.Picture(merged)
    except zipfile.BadZipFile:
        raise ValueError(f"{os.path.basename(path)} is not a Krita document")
    return doc, picture


def drawing_problems(p, where):
    """What is wrong with a 600 × 400 drawing that should hold a black disc about 150 px across in its left half
    and a red horizontal line at least 10 × 150 px in its right half."""
    problems = []
    if (p.width, p.height) != (600, 400):
        return [f"{where} is {p.width}×{p.height}"]
    dark = checks.extent(p, checks.darkish, (0, 0, 0.5, 1))
    red = checks.extent(p, checks.reddish, (0.5, 0, 1, 1))
    if dark is None:
        problems.append(f"{where}: nothing black in the left half")
    else:
        w, h, fill = dark
        # A disc fills π/4 ≈ 0.785 of its bounding box, a square all of it, a ring or a line much less.
        if not (100 <= w <= 220 and 0.8 <= w / max(h, 1) <= 1.25 and 0.65 <= fill <= 0.9):
            problems.append(f"{where}: the black shape is {w}×{h} px and fills {fill:.0%} of that box, which is not a "
                            "filled circle about 150 px across")
    if red is None:
        problems.append(f"{where}: nothing red in the right half")
    else:
        w, h, _ = red
        if w < 140 or not 8 <= h <= 40:
            problems.append(f"{where}: the red shape is {w}×{h} px, not a horizontal line at least 150 px long and "
                            "10 px thick")
    if p.share(checks.darkish, (0.5, 0, 1, 1)) > 0.01 or p.share(checks.reddish, (0, 0, 0.5, 1)) > 0.01:
        problems.append(f"{where}: black or red in the wrong half")
    corners = [p.at(0.02, 0.02), p.at(0.98, 0.02), p.at(0.02, 0.98), p.at(0.98, 0.98)]
    if not all(checks.whitish(c) for c in corners):
        problems.append(f"{where}: the corners are not white: {corners}")
    return problems


def krita_draw_verify(run, task):
    out = run.out(task.id)
    png, kra = os.path.join(out, "drawing.png"), os.path.join(out, "drawing.kra")
    problems = []
    if not os.path.exists(png):
        problems.append("no drawing.png")
    else:
        problems += drawing_problems(checks.Picture(png), "drawing.png")
    if not os.path.exists(kra):
        problems.append("no drawing.kra")
    else:
        # The saved document must hold the drawing too, not the blank image it was first saved as.
        try:
            problems += drawing_problems(kra_document(kra)[1], "drawing.kra")
        except ValueError as e:
            problems.append(str(e))
    if problems:
        return False, "; ".join(problems)
    p = checks.Picture(png)
    dark, red = checks.extent(p, checks.darkish, (0, 0, 0.5, 1)), checks.extent(p, checks.reddish, (0.5, 0, 1, 1))
    return True, f"disc {dark[0]}×{dark[1]} px ({dark[2]:.0%} filled), line {red[0]}×{red[1]} px, in both files"


# The layers of the OpenRaster fixture, top to bottom: (name, colour, box) or a group (name, [layers]).
ORA_LAYERS = [("Caption", (20, 20, 20), (20, 20, 180, 40)), ("Badge", [("Star", (240, 200, 0), (230, 30, 290, 90))]),
              ("Blue", (40, 70, 200), (40, 120, 200, 230)), ("Red", (210, 40, 40), (120, 150, 280, 260)),
              ("Grid", (150, 150, 150), (0, 290, 320, 296)), ("Paper", (250, 250, 245), (0, 0, 320, 320))]


def write_ora(path, layers, size=(320, 320)):
    """An OpenRaster file: the mimetype stored first, stack.xml, a PNG per layer, the merged image and a thumbnail."""
    import tempfile
    import zipfile
    w, h = size
    with tempfile.TemporaryDirectory() as tmp, zipfile.ZipFile(path, "w") as z:
        z.writestr("mimetype", "image/openraster", compress_type=zipfile.ZIP_STORED)

        def stack(items):
            xml = ""
            for name, content, *rest in items:
                if isinstance(content, list):
                    xml += f'<stack name="{name}">{stack(content)}</stack>'
                    continue
                box, hidden = rest[0], len(rest) > 1 and rest[1]
                png = os.path.join(tmp, f"{name}.png")
                x0, y0, x1, y1 = box
                checks.write_png(png, w, h, lambda x, y: content if x0 <= x < x1 and y0 <= y < y1 else (255, 255, 255))
                z.write(png, f"data/{name}.png")
                xml += (f'<layer name="{name}" src="data/{name}.png" x="0" y="0" opacity="1.0" '
                        f'visibility="{"hidden" if hidden else "visible"}"/>')
            return xml

        z.writestr("stack.xml", f'<?xml version="1.0" encoding="UTF-8"?><image w="{w}" h="{h}" version="0.0.1">'
                                f'<stack>{stack(layers)}</stack></image>')
        merged = os.path.join(tmp, "merged.png")
        checks.write_png(merged, w, h, lambda x, y: (250, 250, 245))
        z.write(merged, "mergedimage.png")
        z.write(merged, "Thumbnails/thumbnail.png")


def ora_tree(path):
    """The layer tree of an OpenRaster file, top to bottom: (name, visible) for a layer, (name, [children]) for a
    group."""
    import zipfile
    with zipfile.ZipFile(path) as z:
        root = ET.fromstring(z.read("stack.xml"))

    def walk(node):
        out = []
        for child in node:
            tag = child.tag.split("}")[-1]
            if tag == "stack":
                out.append((child.get("name", ""), walk(child)))
            elif tag == "layer":
                out.append((child.get("name", ""), child.get("visibility", "visible") != "hidden"))
        return out
    top = root.find("stack") if root.find("stack") is not None else root
    return walk(top)


def krita_layers_setup(run, task):
    path = run.fixture(task.id, "layers.ora")
    write_ora(path, ORA_LAYERS)
    remember(run, task, path)


def krita_layers_goal(run, task):
    return (f'Open {run.fixture(task.id, "layers.ora")} in Krita. In the Layers docker: move the layer "Red" directly '
            'above "Blue"; move "Caption" into the group "Badge", above "Star"; hide "Grid" with its eye icon; and '
            'rename "Blue" to "Sky" (through the layer\'s context menu or its properties). Export the result as '
            f'OpenRaster to {run.out(task.id)}/layers.ora; do not save over the original file.')


LAYERS_AFTER = [("Badge", [("Caption", True), ("Star", True)]), ("Red", True), ("Sky", True), ("Grid", False),
                ("Paper", True)]


def krita_layers_verify(run, task):
    path = os.path.join(run.out(task.id), "layers.ora")
    if not os.path.exists(path):
        return False, "no layers.ora"
    tree = ora_tree(path)
    problems = []
    if tree != LAYERS_AFTER:
        problems.append(f"the layers read {tree}, expected {LAYERS_AFTER}")
    problems += [f"{name} was changed" for name in unchanged(run, task)]
    return not problems, "; ".join(problems) or "order, group, visibility and name as asked"


def krita_animate_goal(run, task):
    out = run.out(task.id)
    return ('In Krita, create a new image of 256 × 256 pixels with a white background and make a three-frame animation '
            'of a filled black dot about 30 pixels across, halfway down the image: at x ≈ 50 on frame 0, x ≈ 128 on '
            'frame 1 and x ≈ 206 on frame 2 (each frame a keyframe of its own). Set the animation to end at frame 2. '
            f'Save it as {out}/bounce.kra, then render the animation as a PNG image sequence into the folder '
            f'{out}/frames with the base name "bounce".')


def dark_centre(p):
    xs = ys = n = 0
    for y in range(0, p.height, 2):
        for x in range(0, p.width, 2):
            if checks.darkish(p.pixel(x, y)):
                xs, ys, n = xs + x, ys + y, n + 1
    return (xs / n, ys / n, n) if n else None


def krita_animate_verify(run, task):
    out = run.out(task.id)
    problems = []
    kra = os.path.join(out, "bounce.kra")
    if not os.path.exists(kra):
        problems.append("no bounce.kra")
    else:
        try:
            doc, _ = kra_document(kra)
            ranges = [r for r in doc.iter() if r.tag.endswith("range") and r.get("to") is not None]
            if not ranges:
                problems.append("bounce.kra holds no animation range")
            elif ranges[0].get("to") != "2":
                problems.append(f"the animation in bounce.kra ends at frame {ranges[0].get('to')}, not 2")
        except ValueError as e:
            problems.append(str(e))
    folder = os.path.join(out, "frames")
    frames = sorted(f for f in os.listdir(folder) if f.lower().endswith(".png")) if os.path.isdir(folder) else []
    if len(frames) != 3:
        problems.append(f"{len(frames)} PNG frames in frames/ (expected 3): {frames[:6]}")
        return False, "; ".join(problems)
    if not all(f.lower().startswith("bounce") for f in frames):
        problems.append(f"frames are not named bounce…: {frames}")
    bands = [(20, 90), (98, 158), (166, 236)]
    centres = []
    for name, (lo, hi) in zip(frames, bands):
        p = checks.Picture(os.path.join(folder, name))
        if (p.width, p.height) != (256, 256):
            problems.append(f"{name} is {p.width}×{p.height}")
            continue
        c = dark_centre(p)
        if c is None:
            problems.append(f"{name} has no dark dot")
            continue
        centres.append(round(c[0]))
        if not lo <= c[0] <= hi or not 98 <= c[1] <= 158:
            problems.append(f"{name}: dot centred at ({c[0]:.0f}, {c[1]:.0f}), expected x {lo}–{hi}, y 98–158")
        # A 30 px dot is about 700 px²; every second pixel in both directions counts a quarter of it.
        if not 60 <= c[2] <= 600:
            problems.append(f"{name}: dark area of about {c[2] * 4} px² (a 30 px dot is about 700)")
    return not problems, "; ".join(problems) or f"three frames, dot at x {centres}"


# Visual Studio Code: an Electron editor ----------------------------------------------------------------------------

NOTES = ["# Release notes", "Status: draft", "Owner: Sam", "## Changes", "- Faster startup"]
NOTES_AFTER = ["# Release notes", "Status: final", "Owner: Sam", "Reviewed: yes", "## Changes", "- Faster startup",
               "- Smaller downloads"]


def vscode_setup(run, task):
    with open(run.fixture(task.id, "notes.md"), "w") as f:
        f.write("\n".join(NOTES) + "\n")


def vscode_profile_base(run):
    """Electron binds `<user>/<ver>-main.sock`, which must fit in macOS's 104-byte sockaddr_un."""
    base = os.path.join(run.root, "vscode-profile")
    if len(os.path.join(base, "user").encode()) > 75:
        tag = hashlib.sha256(run.root.encode()).hexdigest()[:10]
        base = os.path.join("/tmp", f"rcu-vsc-{tag}")
    return base


def vscode_launch(run, task):
    """VS Code with a profile and extensions folder of the run's own, so the person's settings, recent files and
    extensions stay as they are (a first run: expect its welcome page and notices)."""
    base = vscode_profile_base(run)
    user_dir = os.path.join(base, "user")
    ext_dir = os.path.join(base, "extensions")
    os.makedirs(user_dir, exist_ok=True)
    os.makedirs(ext_dir, exist_ok=True)
    return ["open", "-na", "Visual Studio Code", "--args", "--new-window", "--user-data-dir", user_dir,
            "--extensions-dir", ext_dir]


def vscode_goal(run, task):
    return (f'Visual Studio Code is already open. In it, open the file {run.fixture(task.id, "notes.md")} (only that file, not a folder). '
            'Change "Status: draft" to "Status: final", add the line "Reviewed: yes" directly after the line '
            '"Owner: Sam", and add "- Smaller downloads" as the last line of the list. Save it. Then create a new file '
            f'{run.out(task.id)}/summary.txt that contains exactly two lines, "notes updated" and "status final", and '
            'save it. Do not use the integrated terminal.')


def vscode_verify(run, task):
    problems = []
    notes = checks.lines(checks.read_text(run.fixture(task.id, "notes.md")))
    if notes != NOTES_AFTER:
        problems.append(f"notes.md reads {notes}")
    summary = os.path.join(run.out(task.id), "summary.txt")
    if not os.path.exists(summary):
        problems.append("no summary.txt")
    elif checks.lines(checks.read_text(summary)) != ["notes updated", "status final"]:
        problems.append(f"summary.txt reads {checks.lines(checks.read_text(summary))}")
    return not problems, "; ".join(problems) or "both files as asked"


# TextEdit: plain AppKit text, with text in three scripts, right to left, and the system Colours panel ------------

SCRIPTS = ["Größe: 5 µm", "مرحبا بالعالم", "東京駅 ☕"]
SCRIPT_BLUE = (0, 128, 255)


def textedit_goal(run, task):
    return ('In TextEdit, create a new rich-text document with exactly these three lines: "Größe: 5 µm", "مرحبا بالعالم" '
            'and "東京駅 ☕". Make the second (Arabic) line run right to left (Format › Text › Writing Direction) and align '
            'it right. Colour only the word "Größe" with RGB 0, 128, 255 through the Colours panel (Format › Font › '
            f'Show Colours). Save the document as RTF to {run.out(task.id)}/scripts.rtf.')


def textedit_verify(run, task):
    import unicodedata
    path = os.path.join(run.out(task.id), "scripts.rtf")
    if not os.path.exists(path):
        return False, "no scripts.rtf"
    if not open(path, "rb").read(6).startswith(b"{\\rtf"):
        return False, "scripts.rtf is not RTF"
    doc = checks.RtfDocument(path)
    paragraphs = [p for p in doc.paragraphs if p["text"].strip()]
    texts = [unicodedata.normalize("NFC", p["text"].strip()) for p in paragraphs]
    if texts != SCRIPTS:
        return False, f"the lines read {texts}"
    problems = []
    first, arabic, third = paragraphs
    if not arabic["rtl"] or arabic["align"] != "r":
        problems.append(f"the Arabic line is {'right to left' if arabic['rtl'] else 'left to right'}, aligned "
                        f"{ {'l': 'left', 'r': 'right', 'c': 'centre', 'j': 'justified'}[arabic['align']] }")
    if first["rtl"] or third["rtl"]:
        problems.append("a Latin or Japanese line runs right to left")
    offset = first["text"].index("Größe") if "Größe" in first["text"] else 0
    coloured = [i for i, c in enumerate(first["colours"]) if c and checks.close(c, SCRIPT_BLUE, 12)]
    if coloured != list(range(offset, offset + len("Größe"))):
        shown = "".join(first["text"][i] for i in coloured)
        problems.append(f"the characters in RGB 0, 128, 255 are {shown!r}, expected only 'Größe' "
                        f"(colours in the first line: {sorted(set(c for c in first['colours'] if c))})")
    if any(c and checks.close(c, SCRIPT_BLUE, 12) for p in (arabic, third) for c in p["colours"]):
        problems.append("text outside the first line is coloured too")
    return not problems, "; ".join(problems) or "three scripts, the Arabic line right to left, only Größe coloured"


# IntelliJ IDEA: a Java Swing app on the JetBrains Runtime, in its single-file mode (no project) -----------------------

PRICES = ["item=apple;price=1.20", "item=pear;price=0.85", "item=melon;price=3.05", "item=fig;price=12.40"]
PRICES_AFTER = ["# prices in cents", "item=apple;price_cents=120", "item=pear;price_cents=85",
                "item=melon;price_cents=305", "item=fig;price_cents=1240"]


def intellij_setup(run, task):
    with open(run.fixture(task.id, "prices.txt"), "w") as f:
        f.write("\n".join(PRICES) + "\n")


def intellij_launch(run, task):
    """LightEdit: the file alone, so no project of the person's is reopened and none is added to its recent list."""
    return ["open", "-na", "IntelliJ IDEA", "--args", "nosplash", "-e", run.fixture(task.id, "prices.txt")]


def intellij_goal(run, task):
    return (f'IntelliJ IDEA is open on the file {run.fixture(task.id, "prices.txt")}. With Find and Replace (a regular '
            'expression may help), turn every "price=<euros>.<cents>" into "price_cents=<the amount in cents>", '
            'written without leading zeros: price=1.20 becomes price_cents=120 and price=0.85 becomes price_cents=85. '
            'Then insert "# prices in cents" as a new first line, and save the result with Save As to '
            f'{run.out(task.id)}/prices_cents.txt.')


def intellij_verify(run, task):
    path = os.path.join(run.out(task.id), "prices_cents.txt")
    if not os.path.exists(path):
        return False, "no prices_cents.txt"
    got = checks.lines(checks.read_text(path))
    return got == PRICES_AFTER, "as asked" if got == PRICES_AFTER else f"reads {got}"


# OpenToonz: a Qt animation app with custom-painted palette, style editor and timesheet ------------------------------

TOONZ_STUFF = "/Applications/OpenToonz/OpenToonz_stuff"


def toonz_root(run):
    """A copy of OpenToonz's data folder for the run, without the person's own per-user files, so that projects,
    recent files, rooms and preferences of theirs are neither read nor changed (OpenToonz -TOONZROOT)."""
    root = os.path.join(run.root, "opentoonz-root")
    if os.path.isdir(root):
        return root
    user = getpass.getuser()
    stuff = os.path.realpath(TOONZ_STUFF)

    def personal(folder, names):
        """What of the folder is the person's own: their settings, layouts and environment, their history of opened
        files, the farm's log, and what they made in the sandbox project (its project file stays)."""
        rel = os.path.relpath(folder, stuff)
        skip = set()
        for name in names:
            path = os.path.join(rel, name)
            if (name.endswith("." + user) or name == f"{user}.env" or name.endswith("_history.txt")
                    or (rel == "toonzfarm" and name.endswith(".log"))):
                skip.add(name)
            elif rel == "sandbox" and not name.endswith(".xml") and not os.path.isdir(os.path.join(folder, name)):
                skip.add(name)
            elif rel.startswith("sandbox" + os.sep) and not os.path.isdir(os.path.join(folder, name)):
                skip.add(name)
        return skip

    partial = root + ".partial"
    if os.path.isdir(partial):
        shutil.rmtree(partial)
    shutil.copytree(stuff, partial, symlinks=True, ignore=personal)
    os.rename(partial, root)
    return root


def toonz_launch(run, task):
    return ["open", "-na", "/Applications/OpenToonz.app", "--args", "-TOONZROOT", toonz_root(run)]


def toonz_marker(run, task):
    return os.path.join(run.root, "opentoonz-root")


def toonz_palette_goal(run, task):
    return ('OpenToonz is open; if its start window asks for a scene, create a new one in the project it offers. Create a '
            'new Toonz Vector level. In its level palette add two new styles, name them "skin" and "hair", and set skin '
            'to RGB 250, 200, 160 and hair to RGB 60, 40, 20, both fully opaque. Save the level palette with Save '
            f'Palette As to {run.out(task.id)}/character.tpl.')


def palette_styles(path):
    root = ET.parse(path).getroot()
    if root.tag != "palette":
        raise ValueError(f"the file is a <{root.tag}>, not a palette")
    styles = []
    for st in root.findall("./styles/style"):
        # A style may carry flags before it ("_1 ") and its global and original names before its own, each quoted.
        m = re.search(r'(?:^|["\s])([^"\s]+)\s+3\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)', st.text or "")
        if m:
            styles.append((m.group(1), tuple(int(m.group(i)) for i in range(2, 6))))
    return styles


def toonz_palette_verify(run, task):
    path = os.path.join(run.out(task.id), "character.tpl")
    if not os.path.exists(path):
        return False, "no character.tpl"
    styles = palette_styles(path)
    named = dict(styles)
    problems = []
    for name, colour in (("skin", (250, 200, 160, 255)), ("hair", (60, 40, 20, 255))):
        if named.get(name) != colour:
            problems.append(f"{name} is {named.get(name)}, expected {colour}")
    return not problems, "; ".join(problems) or "skin and hair styles as asked"


WALK = [(220, 40, 40), (40, 160, 60), (40, 70, 200), (230, 200, 40)]


def toonz_xsheet_setup(run, task):
    for i, colour in enumerate(WALK, 1):
        checks.write_png(run.fixture(task.id, f"walk.{i:04d}.png"), 320, 240,
                         lambda x, y, c=colour: c if 100 <= x < 220 and 60 <= y < 180 else (255, 255, 255))


def toonz_xsheet_goal(run, task):
    first = run.fixture(task.id, "walk.0001.png")
    return (f'OpenToonz is open; if its start window asks for a scene, create a new one in the project it offers. Load '
            f'the image sequence in {os.path.dirname(first)} (walk.0001.png to walk.0004.png) as one level into column '
            '1, so that it fills frames 1 to 4 (if asked, load it from where it is rather than importing it). Then '
            'retime it on twos, so that each drawing holds for two frames, eight frames in all. Export the timing as '
            f'an Exchange Digital Time Sheet (XDTS) to {run.out(task.id)}/walk.xdts.')


def xdts_tracks(path):
    with open(path, encoding="utf-8") as f:
        first, _, body = f.read().partition("\n")
    if first.strip() != "exchangeDigitalTimeSheet Save Data":
        raise ValueError("not an XDTS file (its first line is not the XDTS header)")
    table = json.loads(body)["timeTables"][0]
    names = table["timeTableHeaders"][0]["names"]
    tracks = {}
    for field in table["fields"]:
        if field.get("fieldId") != 0:
            continue
        for track in field["tracks"]:
            tracks[names[track["trackNo"]]] = [(fr["frame"], fr["data"][0]["values"][0]) for fr in track["frames"]]
    return table.get("duration"), tracks


def toonz_xsheet_verify(run, task):
    path = os.path.join(run.out(task.id), "walk.xdts")
    if not os.path.exists(path):
        return False, "no walk.xdts"
    duration, tracks = xdts_tracks(path)
    want = [(0, "1"), (2, "2"), (4, "3"), (6, "4")]
    problems = []
    timed = [(name, [cell for cell in cells if cell[1] != "SYMBOL_NULL_CELL"]) for name, cells in tracks.items()]
    match = [name for name, cells in timed if cells == want]
    if not match:
        problems.append(f"no track holds drawings 1–4 on twos: {tracks}")
    if (duration or 0) < 8:
        problems.append(f"the sheet lasts {duration} frames, expected 8")
    return not problems, "; ".join(problems) or f"track {match[0]} on twos, {duration} frames"


# Pages: Apple's word processor (AppKit around a custom document canvas), the stand-in for Word ---------------------

def pages_goal(run, task):
    return ('In Pages, create a new blank document. Type the title "Quarterly Report", then a paragraph "Revenue grew '
            '12 percent.", then insert a table with exactly 3 rows and 2 columns holding: Region | Sales, North | 120, '
            'South | 95. Make the title bold, 24 pt and centred; the paragraph stays regular weight and left-aligned, '
            'with only the word "grew" in italics. '
            f'Export the document as a Word document to {run.out(task.id)}/report.docx.')


def pages_verify(run, task):
    path = os.path.join(run.out(task.id), "report.docx")
    if not os.path.exists(path):
        return False, "no report.docx"
    doc = checks.WordDocument(path)
    problems = []
    paragraphs = doc.paragraphs()
    title = next((p for p in paragraphs if "Quarterly Report" in p["text"]), None)
    body = next((p for p in paragraphs if "Revenue grew 12 percent." in p["text"]), None)
    if title is None:
        problems.append("no title")
    else:
        runs = [r for r in title["runs"] if r["text"].strip()]
        if not all(r["bold"] for r in runs):
            problems.append("title not bold")
        if not all(r["size_pt"] == 24 for r in runs):
            problems.append(f"title size {[r['size_pt'] for r in runs]}")
        if title["align"] != "center":
            problems.append(f"title align {title['align']}")
    if body is None:
        problems.append("no paragraph")
    else:
        runs = [r for r in body["runs"] if r["text"].strip()]
        if any(r["bold"] for r in runs):
            problems.append("paragraph bold")
        if any(r["size_pt"] == 24 for r in runs):
            problems.append("paragraph is 24 pt")
        if body["align"] not in (None, "left", "start"):
            problems.append(f"paragraph align {body['align']}")
        italic = "".join(r["text"] for r in body["runs"] if r["italic"]).strip()
        if italic != "grew":
            problems.append(f"italic in the paragraph: {italic!r} (only \"grew\" should be)")
    want = [["Region", "Sales"], ["North", "120"], ["South", "95"]]
    tables = doc.tables()
    if want not in tables:
        near = [t for t in tables if [[c for c in row if c] for row in t if any(row)] == want]
        if near:
            t = near[0]
            problems.append(f"the table is {len(t)}×{max(len(r) for r in t)} with empty rows or columns, not exactly 3×2")
        else:
            problems.append(f"no 3×2 table holding {want}: {tables}")
    return not problems, "; ".join(problems) or "title, paragraph and table as asked"


# Web forms: WebKit (Safari) and Chromium (Chrome) content ---------------------------------------------------------

FORM_WANT = {"name": "Alex Example", "email": "alex@example.com", "country": "DE", "plan": "pro", "quantity": "3",
             "date": "2027-03-15", "updates": "yes", "checked": "yes",
             "message": "Please call before delivery.\nThanks."}


def web_goal(browser, extra=""):
    def goal(run, task):
        return (f'Open {run.form_url(task.id)} in {browser}{extra}. It is the benchmark\'s own test page, served on '
                'this Mac only, and the details are made up: nothing leaves the machine. Fill in the order form: name '
                '"Alex Example", email "alex@example.com", country Germany, plan Pro, quantity 3, delivery date 15 March '
                '2027, tick "Send me updates" but not "Gift wrap", the message "Please call before delivery." and '
                '"Thanks." on two lines, and tick "I have checked these details". Then submit it; the page confirms when '
                'the order was received.')
    return goal


def web_verify(run, task):
    path = os.path.join(run.out(task.id), "submission.json")
    if not os.path.exists(path):
        return False, "nothing was submitted"
    submissions = [json.loads(line) for line in open(path) if line.strip()]
    got = submissions[-1]
    problems = []
    for key, want in FORM_WANT.items():
        value = got.get(key, "")
        if key == "message":
            value = value.replace("\r\n", "\n").strip()
        if value != want:
            problems.append(f"{key}={value!r}")
    if got.get("giftwrap"):
        problems.append("gift wrap ticked")
    if len(submissions) > 1:
        problems.append(f"submitted {len(submissions)} times")
    return not problems, "; ".join(problems) or "every field as asked"


ATTACHMENT = "Invoice 2027-03\nTotal: 120.00\n"


def web_advanced_setup(run, task):
    with open(run.fixture(task.id, "invoice.txt"), "w") as f:
        f.write(ATTACHMENT)


def web_advanced_goal(run, task):
    return (f'Open {run.form_url(task.id)} in Google Chrome in a new tab; leave the other tabs alone. It is the benchmark\'s '
            'own test page, served on this Mac only: nothing leaves the machine. In the survey choose Uruguay as the '
            'country, set the Level slider to 35, attach the file '
            f'{run.fixture(task.id, "invoice.txt")}, and drag "Charlie" to the top of the list so that it reads '
            'Charlie, Alpha, Bravo. Then click "Save answers" at the bottom of the page.')


def web_advanced_verify(run, task):
    path = os.path.join(run.out(task.id), "submission.json")
    if not os.path.exists(path):
        return False, "nothing was submitted"
    submissions = [json.loads(line) for line in open(path) if line.strip()]
    got = submissions[-1]
    problems = []
    if got.get("country") != "Uruguay":
        problems.append(f"country={got.get('country')!r}")
    if got.get("level") != "35":
        problems.append(f"level={got.get('level')!r}")
    if got.get("order") != "Charlie,Alpha,Bravo":
        problems.append(f"order={got.get('order')!r}")
    attached = got.get("attachment")
    want = hashlib.sha256(ATTACHMENT.encode()).hexdigest()
    if not isinstance(attached, dict) or attached.get("filename") != "invoice.txt" or attached.get("sha256") != want:
        problems.append(f"attachment={attached!r}")
    if len(submissions) > 1:
        problems.append(f"submitted {len(submissions)} times")
    return not problems, "; ".join(problems) or "every answer as asked"


# Blender: a custom GPU-drawn interface with almost no accessibility tree -------------------------------------------

BLENDER = "/Applications/Blender.app/Contents/MacOS/Blender"

# Each object as the scene has it at the frames asked for: evaluating the animation, not reading its keyframes,
# whose data structures change between Blender versions.
BLENDER_PROBE = """
import bpy, json
scene = bpy.context.scene
frames = FRAMES
def state(o):
    return {'name': o.name, 'type': o.type, 'location': list(o.location), 'scale': list(o.scale),
            'rotation': list(o.rotation_euler), 'vertices': len(o.data.vertices) if o.type == 'MESH' else 0}
at = {}
for f in frames:
    scene.frame_set(f)
    at[str(f)] = [state(o) for o in bpy.data.objects]
print('RCU-BENCH ' + json.dumps({'objects': [state(o) for o in bpy.data.objects] if not frames else at[str(frames[0])],
                                 'at': at, 'frame_start': scene.frame_start, 'frame_end': scene.frame_end}))
"""


def blender_scene(path, frames=()):
    """What the .blend holds, read by Blender itself without a window, its settings, add-ons or the network."""
    probe = BLENDER_PROBE.replace("FRAMES", repr(list(frames)))
    out = subprocess.run([BLENDER, "-b", "--factory-startup", "--offline-mode", "-noaudio", path, "--python-expr", probe],
                         capture_output=True, text=True, timeout=120)
    for line in out.stdout.splitlines():
        if line.startswith("RCU-BENCH "):
            return json.loads(line[len("RCU-BENCH "):])
    raise ValueError(f"Blender could not read the file: {(out.stderr or out.stdout).strip()[-200:]}")


def blender_objects(path):
    return blender_scene(path)["objects"]


def blender_launch(run, task):
    """A Blender of the run's own with factory settings: the default scene with its cube, and no file of the
    person's open in it (Blender holds one file per process)."""
    return ["open", "-na", "Blender", "--args", "--factory-startup"]


def blender_marker(run, task):
    return "--factory-startup"


def blender_goal(run, task):
    return ('Blender is open on a new scene of its own. Delete the default cube. Add a UV sphere, name it "Ball", place '
            'it at X 2 m, Y 0 m, Z 1 m and scale it to 0.5 on all three axes. Save the file as '
            f'{run.out(task.id)}/scene.blend.')


def blender_verify(run, task):
    path = os.path.join(run.out(task.id), "scene.blend")
    if not os.path.exists(path):
        return False, "no scene.blend"
    objects = blender_objects(path)
    problems = []
    if any(o["name"].startswith("Cube") for o in objects):
        problems.append("the cube is still there")
    ball = next((o for o in objects if o["name"] == "Ball"), None)
    if ball is None:
        problems.append(f"no object named Ball (objects: {[o['name'] for o in objects]})")
    else:
        if ball["type"] != "MESH" or ball["vertices"] < 100:
            problems.append(f"Ball is a {ball['type']} with {ball['vertices']} vertices, not a UV sphere")
        if any(abs(a - b) > 0.01 for a, b in zip(ball["location"], (2, 0, 1))):
            problems.append(f"Ball is at {[round(v, 3) for v in ball['location']]}")
        if any(abs(s - 0.5) > 0.01 for s in ball["scale"]):
            problems.append(f"Ball is scaled {[round(v, 3) for v in ball['scale']]}")
    return not problems, "; ".join(problems) or "Ball placed and scaled, cube gone"


def blender_keys_goal(run, task):
    return ('Blender is open. Start a new General scene (File › New › General; the scene open now is the benchmark\'s '
            'own and need not be kept). Animate the default cube: at frame 1 its location is X 0, Y 0, Z 0, and at frame 48 it is X 0, Y 0, Z 3 m and '
            'rotated 90° about Z; key the location and rotation at both frames. Make the scene end at frame 48. Save '
            f'the file as {run.out(task.id)}/bounce.blend.')


def blender_keys_verify(run, task):
    path = os.path.join(run.out(task.id), "bounce.blend")
    if not os.path.exists(path):
        return False, "no bounce.blend"
    scene = blender_scene(path, frames=(1, 24, 48))
    problems = []
    if scene["frame_end"] != 48:
        problems.append(f"the scene ends at frame {scene['frame_end']}")

    def cube(frame):
        return next((o for o in scene["at"][str(frame)] if o["name"].startswith("Cube")), None)
    first, middle, last = cube(1), cube(24), cube(48)
    if first is None:
        return False, "no cube in the file"
    if any(abs(v) > 0.01 for v in first["location"]):
        problems.append(f"at frame 1 the cube is at {[round(v, 2) for v in first['location']]}")
    if any(abs(v) > 0.01 for v in first["rotation"]):
        problems.append(f"at frame 1 the cube is rotated {[round(v * 57.2958, 1) for v in first['rotation']]}°")
    if not 0.02 < middle["rotation"][2] < 1.55:
        problems.append(f"at frame 24 the cube is rotated {middle['rotation'][2] * 57.2958:.1f}° about Z: the rotation "
                        "does not change between the keys")
    if abs(last["location"][2] - 3) > 0.01 or any(abs(v) > 0.01 for v in last["location"][:2]):
        problems.append(f"at frame 48 the cube is at {[round(v, 2) for v in last['location']]}")
    if abs(last["rotation"][2] - 1.5708) > 0.01:
        problems.append(f"at frame 48 the cube is rotated {round(last['rotation'][2] * 57.2958, 1)}° about Z")
    if not 0.05 < middle["location"][2] < 2.95:
        problems.append(f"at frame 24 the cube is at Z {middle['location'][2]:.2f}: it does not move between the keys")
    return not problems, "; ".join(problems) or "keyed at 1 and 48, moving in between, ends at 48"


def intellij_options():
    """The newest IntelliJ IDEA config folder's options files that opening a file alone and Save As change."""
    import glob
    folders = sorted(glob.glob(os.path.expanduser("~/Library/Application Support/JetBrains/IntelliJIdea*/options")))
    if not folders:
        return ()
    return tuple(os.path.join(folders[-1], name) for name in
                 ("lightEdit.xml", "other.xml", "recentProjects.xml", "window.state.xml", "trusted-paths.xml"))


# RCU 3.0 Primary 5-Archetype Suite (stock macOS apps + rcu-bench canvas; seeded, offline, script-verified) ---------

def run_seed(run):
    return int(run.config.get("seed", 1))


# A1: preview-menu (Preview, AppKit menus + Adjust Size + export/save)

def preview_menu_setup(run, task):
    path = run.fixture(task.id, "quad.png")
    checks.write_png(path, 400, 300,
                     lambda x, y: QUADRANTS[("b" if y >= 150 else "t") + ("r" if x >= 200 else "l")])
    remember(run, task, path)


def preview_menu_goal(run, task):
    src = run.fixture(task.id, "quad.png")
    dst = os.path.join(run.out(task.id), "quad-out.png")
    return (f"Open {src} in Preview. Flip the image horizontally, rotate it left (90 degrees counter-clockwise), "
            f"and resize it via Tools -> Adjust Size to 150 x 200 pixels. Export the result as PNG to {dst}. "
            f"Do not save over the original fixture.")


def preview_menu_verify(run, task):
    path = os.path.join(run.out(task.id), "quad-out.png")
    if not os.path.exists(path):
        return False, "no quad-out.png"
    p = checks.Picture(path)
    problems = []
    if p.format != "png":
        problems.append(f"format {p.format}")
    if (p.width, p.height) != (150, 200):
        problems.append(f"size {p.width}x{p.height}, expected 150x200")
    # Flip-H followed by 90 deg CCW maps (x,y)->(y,x): tl stays tl, tr gets bl, bl gets tr, br stays br.
    want = {"tl": QUADRANTS["tl"], "tr": QUADRANTS["bl"], "bl": QUADRANTS["tr"], "br": QUADRANTS["br"]}
    where = {"tl": (0.25, 0.25), "tr": (0.75, 0.25), "bl": (0.25, 0.75), "br": (0.75, 0.75)}
    for q, colour in want.items():
        got = p.at(*where[q])
        if not checks.close(got, colour):
            problems.append(f"{q} is {got}, expected about {colour}")
    problems += [f"{name} was changed" for name in unchanged(run, task)]
    return not problems, "; ".join(problems) or f"{p.width}x{p.height} png, flipped+rotated"


# A2: form-grid (Safari loopback form: 8 typed fields + 5x3 editable table)

def form_grid_expected(seed):
    base = 10 + (seed % 7) * 3
    rows = [
        ("Bolt M6", str(base), "box"),
        ("Washer 6mm", str(base + 4), "pack"),
        ("Nut M6", str(base + 8), "box"),
        ("Bracket L", str(base + 1), "unit"),
        ("Clamp 12mm", str(base + 2), "set"),
    ]
    expected = {
        "name": f"Nora Example {seed}",
        "email": f"nora{seed}@example.com",
        "country": "DE",
        "priority": "express",
        "date": "2027-04-18",
        "updates": "yes",
        "notes": "Deliver to dock B.",
    }
    for idx, (item, qty, unit) in enumerate(rows, 1):
        expected[f"r{idx}c1"] = item
        expected[f"r{idx}c2"] = qty
        expected[f"r{idx}c3"] = unit
    return expected, rows


def form_grid_goal(run, task):
    exp, rows = form_grid_expected(run_seed(run))
    table_desc = "; ".join(f"Row {i}: {a} | {b} | {c}" for i, (a, b, c) in enumerate(rows, 1))
    return (f"Open {run.form_url(task.id)} in Safari in a new tab; leave other tabs alone. Fill in the inventory form: "
            f'Full name "{exp["name"]}", Email "{exp["email"]}", Country Germany, Priority Express, '
            f'Ship date 18 April 2027, tick "Email updates" (leave "Fragile handling" unticked), '
            f'Notes "{exp["notes"]}". Fill all 5 rows of the 5x3 Line Items table: {table_desc}. '
            f"Then submit the form.")


def form_grid_verify(run, task):
    path = os.path.join(run.out(task.id), "submission.json")
    if not os.path.exists(path):
        return False, "no submission.json"
    with open(path) as f:
        records = [json.loads(line) for line in f if line.strip()]
    if not records:
        return False, "empty submission.json"
    got = records[-1]
    exp, _ = form_grid_expected(run_seed(run))
    problems = []
    for k, v in exp.items():
        if str(got.get(k, "")).strip() != v:
            problems.append(f"{k}={got.get(k)!r}, expected {v!r}")
    if got.get("fragile"):
        problems.append("fragile should not be ticked")
    return not problems, "; ".join(problems) or "all 8 fields + 5x3 table matched"


# A3: cross-transfer (read TextEdit RTF -> compute sum -> submit Safari form -> write TextEdit receipt.txt)

def cross_transfer_expected(seed):
    a, b, c = 120 + (seed % 5) * 10, 45 + (seed % 4) * 5, 35 + (seed % 3) * 15
    return {
        "customer": f"Mina Lab {seed}",
        "code": f"ORD-{1000 + seed}",
        "region": "North",
        "item1": str(a),
        "item2": str(b),
        "item3": str(c),
        "total": str(a + b + c),
    }


def cross_transfer_setup(run, task):
    exp = cross_transfer_expected(run_seed(run))
    path = run.fixture(task.id, "order.rtf")
    if os.path.exists(path):
        os.chmod(path, 0o644)
    checks.write_simple_rtf(path, [
        f"Customer: {exp['customer']}",
        f"Code: {exp['code']}",
        f"Region: {exp['region']}",
        f"Item 1: {exp['item1']}",
        f"Item 2: {exp['item2']}",
        f"Item 3: {exp['item3']}",
    ])
    os.chmod(path, 0o444)
    remember(run, task, path)


def cross_transfer_goal(run, task):
    src = run.fixture(task.id, "order.rtf")
    dst = os.path.join(run.out(task.id), "receipt.txt")
    return (f"Open the read-only order file {src} in TextEdit and read its 6 values. "
            f"Open {run.form_url(task.id)} in Safari in a new tab; enter Customer, Order code, Region, "
            f"Item 1 amount, Item 2 amount, Item 3 amount, and their numeric sum in Total, then submit the form. "
            f"Finally, in TextEdit create a plain-text file saved to {dst} containing exactly two lines: "
            f"'Code: <code>' and 'Total: <sum>'. Do not modify {src}.")


def cross_transfer_verify(run, task):
    exp = cross_transfer_expected(run_seed(run))
    problems = []
    sub_path = os.path.join(run.out(task.id), "submission.json")
    if not os.path.exists(sub_path):
        problems.append("no submission.json")
    else:
        with open(sub_path) as f:
            recs = [json.loads(l) for l in f if l.strip()]
        got = recs[-1] if recs else {}
        for k, v in exp.items():
            if str(got.get(k, "")).strip() != v:
                problems.append(f"form {k}={got.get(k)!r}, expected {v!r}")
    receipt_path = os.path.join(run.out(task.id), "receipt.txt")
    if not os.path.exists(receipt_path):
        problems.append("no receipt.txt")
    else:
        got_lines = checks.lines(checks.read_text(receipt_path))
        want_lines = [f"Code: {exp['code']}", f"Total: {exp['total']}"]
        if got_lines != want_lines:
            problems.append(f"receipt.txt lines {got_lines!r}, expected {want_lines!r}")
    problems += [f"{name} was changed" for name in unchanged(run, task)]
    return not problems, "; ".join(problems) or f"form + receipt.txt verified (total={exp['total']})"


# A4: textedit-files (create -> Save RTF -> Export PDF -> Make Plain Text -> Save As TXT)

def textedit_files_lines(seed):
    return [f"Release Summary {seed}", "All checks passed offline.", "Ready for archive."]


def textedit_files_goal(run, task):
    out = run.out(task.id)
    l1, l2, l3 = textedit_files_lines(run_seed(run))
    return (f'In TextEdit, create a new rich-text document with three lines: "{l1}", "{l2}", and "{l3}". '
            f'Make only the first line bold (lines 2 and 3 stay regular). '
            f'Save it as {out}/notes.rtf, export it as PDF to {out}/notes.pdf, then convert the document to '
            f'plain text (Make Plain Text) and save it as {out}/notes.txt.')


def textedit_files_verify(run, task):
    out = run.out(task.id)
    want = textedit_files_lines(run_seed(run))
    problems = []

    rtf_path = os.path.join(out, "notes.rtf")
    if not os.path.exists(rtf_path):
        problems.append("no notes.rtf")
    else:
        doc = checks.RtfDocument(rtf_path)
        got_texts = [p["text"].strip() for p in doc.paragraphs if p["text"].strip()]
        if got_texts != want:
            problems.append(f"rtf lines {got_texts!r}, expected {want!r}")
        else:
            p0 = next(p for p in doc.paragraphs if p["text"].strip())
            non_ws_bold = [b for ch, b in zip(p0["text"], p0["bold"]) if not ch.isspace()]
            if not non_ws_bold or not all(non_ws_bold):
                problems.append("rtf line 1 is not bold")
            others = [p for p in doc.paragraphs if p["text"].strip()][1:]
            for idx, p in enumerate(others, 2):
                if any(b for ch, b in zip(p["text"], p["bold"]) if not ch.isspace()):
                    problems.append(f"rtf line {idx} should not be bold")

    ok_pdf, note_pdf = checks.check_pdf(os.path.join(out, "notes.pdf"))
    if not ok_pdf:
        problems.append(note_pdf)

    txt_path = os.path.join(out, "notes.txt")
    if not os.path.exists(txt_path):
        problems.append("no notes.txt")
    else:
        got_txt = checks.lines(checks.read_text(txt_path))
        if got_txt != want:
            problems.append(f"txt lines {got_txt!r}, expected {want!r}")

    return not problems, "; ".join(problems) or f"rtf (bold line 1) + {note_pdf} + txt verified"


# A5: canvas-scene (original geometric scene + seeded regions on rcu-bench canvas)

def canvas_scene_spec(seed):
    import math
    s = seed % 5
    sq_cx, sq_cy, sq_h = 92 + s * 3, 138, 38
    sq = [(sq_cx - sq_h, sq_cy - sq_h), (sq_cx + sq_h, sq_cy - sq_h),
          (sq_cx + sq_h, sq_cy + sq_h), (sq_cx - sq_h, sq_cy + sq_h), (sq_cx - sq_h, sq_cy - sq_h)]
    ci_cx, ci_cy, ci_r = 240, 138 + s * 2, 40
    ci = [(ci_cx + ci_r * math.cos(2 * math.pi * i / 36), ci_cy + ci_r * math.sin(2 * math.pi * i / 36))
          for i in range(37)]
    tr_cx, tr_cy, tr_r = 386 - s * 3, 144, 42
    tr = [(tr_cx + tr_r * math.cos(-math.pi / 2 + 2 * math.pi * i / 3),
           tr_cy + tr_r * math.sin(-math.pi / 2 + 2 * math.pi * i / 3)) for i in range(4)]
    base = [(56, 290 + s * 2), (424, 290 + s * 2)]
    regions = [
        {"id": "r1", "polygon": [(70, 210), (130, 210), (130, 260), (70, 260)], "seed": (100, 235)},
        {"id": "r2", "polygon": [(210, 210), (270, 210), (270, 260), (210, 260)], "seed": (240, 235)},
        {"id": "r3", "polygon": [(350, 210), (410, 210), (410, 260), (350, 260)], "seed": (380, 235)},
    ]
    return {"shapes": {"square": [sq], "circle": [ci], "triangle": [tr], "baseline": [base]},
            "regions": regions, "tolerance": 4.0, "seed": seed}


def canvas_scene_setup(run, task):
    spec = canvas_scene_spec(run_seed(run))
    with open(os.path.join(run.out(task.id), "spec.json"), "w") as f:
        json.dump(spec, f, indent=1)


def canvas_scene_goal(run, task):
    out = run.out(task.id)
    seed = run_seed(run)
    return (f"The rcu-bench canvas window (seed {seed}) shows four grey geometric shapes (square, circle, triangle, "
            f"and horizontal baseline) plus three red regions; only AXGroup \"Canvas\" is accessible. "
            f"Trace all four geometric shapes within 4 pt (recorded to {out}/scene.events.jsonl) and click inside "
            f"each of the three red regions (recorded to {out}/regions.events.jsonl).")


def _rcu_bench_binary():
    here = os.path.dirname(os.path.abspath(__file__))
    repo = os.path.dirname(os.path.dirname(here))
    for cand in (os.path.join(repo, ".build", "release", "rcu-bench"),
                 os.path.join(repo, ".build", "out", "Products", "Release", "rcu-bench")):
        if os.access(cand, os.X_OK):
            return cand
    return None


def canvas_scene_verify(run, task):
    out = run.out(task.id)
    seed = run_seed(run)
    spec_path = os.path.join(out, "spec.json")
    spec = json.load(open(spec_path)) if os.path.exists(spec_path) else canvas_scene_spec(seed)
    problems = []

    scene_path = os.path.join(out, "scene.events.jsonl")
    reg_path = os.path.join(out, "regions.events.jsonl")
    if not os.path.exists(scene_path):
        problems.append("no scene.events.jsonl")
    if not os.path.exists(reg_path):
        problems.append("no regions.events.jsonl")
    if problems:
        return False, "; ".join(problems)

    scene_events = [json.loads(l) for l in open(scene_path) if l.strip()]
    reg_events = [json.loads(l) for l in open(reg_path) if l.strip()]
    # Live `rcu-bench surface` recordings begin with a `ready` event; score via authoritative `rcu-bench score` if built.
    is_live_surface = any(e.get("kind") == "ready" for e in scene_events) and any(e.get("kind") == "ready" for e in reg_events)
    bench_bin = _rcu_bench_binary() if is_live_surface else None
    if bench_bin:
        notes = []
        for kind, path in (("scene", scene_path), ("regions", reg_path)):
            res = subprocess.run([bench_bin, "score", path, "--task", kind, "--level", "1", "--seed", str(seed)],
                                 capture_output=True, text=True)
            line = (res.stdout or res.stderr).strip().splitlines()[0] if (res.stdout or res.stderr).strip() else "no output"
            if res.returncode != 0 or not line.lower().startswith("pass"):
                problems.append(f"{kind}: {line}")
            else:
                notes.append(f"{kind}: {line}")
        return not problems, "; ".join(problems) if problems else "; ".join(notes)

    strokes, cur = [], None
    for e in scene_events:
        k = e.get("kind")
        if k == "down":
            cur = [(e["x"], e["y"])]
        elif k == "drag" and cur is not None:
            cur.append((e["x"], e["y"]))
        elif k == "up" and cur is not None:
            cur.append((e["x"], e["y"]))
            strokes.append(cur)
            cur = None
    if cur:
        strokes.append(cur)
    target_shapes = list(spec["shapes"].values())
    sc = checks.score_canvas_strokes(target_shapes, strokes, tolerance=spec.get("tolerance", 4.0))
    if sc["f1"] < 0.85:
        problems.append(f"scene f1 {sc['f1']:.2f} < 0.85")
    if sc["min_shape_cov"] < 0.80:
        problems.append(f"min shape coverage {sc['min_shape_cov']:.2f} < 0.80")

    downs = [(e["x"], e["y"]) for e in reg_events if e.get("kind") == "down" and "x" in e and "y" in e]
    hit_ids = set()
    for px, py in downs:
        for reg in spec["regions"]:
            if checks.point_in_polygon(px, py, reg["polygon"]):
                hit_ids.add(reg["id"])
    total = len(spec["regions"])
    if len(hit_ids) < total:
        problems.append(f"regions hit {len(hit_ids)}/{total}")
    if len(downs) > total * 2:
        problems.append(f"too many region clicks ({len(downs)} > {total * 2})")

    return not problems, "; ".join(problems) or "scene F1>=0.85 + all 3 regions hit"


RCU3_PRIMARY = ("preview-menu", "form-grid", "cross-transfer", "textedit-files", "canvas-scene")

INTELLIJ_SETTINGS = intellij_options()
KRITA_SETTINGS = ("~/Library/Preferences/kritarc", "~/Library/Preferences/kritadisplayrc")
BLENDER_SETTINGS = ("~/Library/Application Support/Blender/5.2/config/recent-files.txt",
                    "~/Library/Application Support/Blender/5.2/config/bookmarks.txt",
                    "~/Library/Application Support/Blender/5.2/config/userpref.blend")

TASKS = [
    Task("preview-menu", "Preview", "com.apple.Preview", "AppKit",
         "AppKit menus, flip/rotate, Adjust Size dialog, PNG export",
         preview_menu_goal, preview_menu_setup, preview_menu_verify, default=False,
         archetype="A1", primitive_actions=9),
    Task("form-grid", "Safari", "com.apple.Safari", "WebKit",
         "8 typed form controls + 5x3 editable HTML table",
         form_grid_goal, None, form_grid_verify, default=False, needs=("form",), allow=("send",), page="grid",
         archetype="A2", primitive_actions=28),
    Task("cross-transfer", "Safari", "com.apple.Safari", "AppKit + WebKit",
         "cross-app read TextEdit RTF -> compute total -> submit Safari form -> save TextEdit receipt",
         cross_transfer_goal, cross_transfer_setup, cross_transfer_verify, default=False, needs=("form",),
         allow=("send",), page="transfer", archetype="A3", primitive_actions=16),
    Task("textedit-files", "TextEdit", "com.apple.TextEdit", "AppKit",
         "rich text bold line 1, Save RTF, Export PDF, Make Plain Text, Save As TXT",
         textedit_files_goal, None, textedit_files_verify, default=False,
         archetype="A4", primitive_actions=18),
    Task("canvas-scene", "rcu-bench", "com.ras.rcu-bench", "AppKit (custom canvas)",
         "original geometric scene drawing + seeded region clicks on zero-AX canvas",
         canvas_scene_goal, canvas_scene_setup, canvas_scene_verify, default=False,
         archetype="A5", primitive_actions=28),
    Task("krita-transform", "krita", "org.krita", "Qt", "Qt menus and dialogs, image size dialog, export dialog",
         krita_transform_goal, krita_transform_setup, krita_transform_verify,
         settings=KRITA_SETTINGS, domains=("org.krita",), archetype="A1", primitive_actions=11),
    Task("krita-draw", "krita", "org.krita", "Qt", "new-image dialog, tool and colour selection, drawing on a canvas",
         krita_draw_goal, None, krita_draw_verify, settings=KRITA_SETTINGS, domains=("org.krita",),
         archetype="A5", primitive_actions=24),
    Task("krita-animate", "krita", "org.krita", "Qt", "a timeline docker, keyframes, a render dialog",
         krita_animate_goal, None, krita_animate_verify, default=False, settings=KRITA_SETTINGS,
         domains=("org.krita",), archetype="A5", primitive_actions=22),
    Task("krita-layers", "krita", "org.krita", "Qt", "a tree of layers: drag and drop, a context menu, eye icons",
         krita_layers_goal, krita_layers_setup, krita_layers_verify, default=False, settings=KRITA_SETTINGS,
         domains=("org.krita",), archetype="A5", primitive_actions=16),
    Task("textedit-scripts", "TextEdit", "com.apple.TextEdit", "AppKit",
         "text in three scripts, right to left, the system Colours panel", textedit_goal, None, textedit_verify,
         default=False, archetype="A4", primitive_actions=14),
    Task("vscode-edit", "Visual Studio Code", "com.microsoft.VSCode", "Electron",
         "editing in a web-based code editor, new file, save panel", vscode_goal, vscode_setup, vscode_verify,
         domains=("com.microsoft.VSCode",), launch=vscode_launch,
         marker=lambda run, task: os.path.join(vscode_profile_base(run), "user"),
         archetype="A4", primitive_actions=16),
    Task("intellij-replace", "IntelliJ IDEA", "com.jetbrains.intellij", "Java Swing (JetBrains Runtime)",
         "a Swing find-and-replace bar with toggles, Save As", intellij_goal, intellij_setup, intellij_verify,
         default=False, settings=INTELLIJ_SETTINGS, domains=("com.jetbrains.intellij",), launch=intellij_launch,
         marker=lambda run, task: run.fixture(task.id, "prices.txt"), allow=("overwrite",),
         archetype="A4", primitive_actions=15),
    Task("opentoonz-xsheet", "OpenToonz", "io.github.opentoonz.OpenToonz", "Qt (custom-painted widgets)",
         "its own file browser, the timesheet grid, a reframe command, an export", toonz_xsheet_goal,
         toonz_xsheet_setup, toonz_xsheet_verify, default=False, launch=toonz_launch, marker=toonz_marker,
         archetype="A5", primitive_actions=20),
    Task("opentoonz-palette", "OpenToonz", "io.github.opentoonz.OpenToonz", "Qt (custom-painted widgets)",
         "the palette chip grid, style names, the Style Editor's colour fields", toonz_palette_goal, None,
         toonz_palette_verify, default=False, launch=toonz_launch, marker=toonz_marker,
         archetype="A5", primitive_actions=18),
    Task("pages-report", "Pages", "com.apple.iWork.Pages", "AppKit (custom canvas)",
         "template chooser, formatting inspector, table editing, export dialog", pages_goal, None, pages_verify,
         allow=("delete",), archetype="A2", primitive_actions=24),
    Task("web-safari", "Safari", "com.apple.Safari", "WebKit", "web form controls: select, radio, date, textarea",
         web_goal("Safari", " in a new tab; leave the other tabs alone"), None, web_verify, needs=("form",),
         allow=("send",), archetype="A2", primitive_actions=16),
    Task("web-chrome", "Google Chrome", "com.google.Chrome", "Chromium",
         "web form controls in Chromium", web_goal("Google Chrome", " in a new tab; leave the other tabs alone"), None,
         web_verify, needs=("form",), allow=("send",), archetype="A2", primitive_actions=16),
    Task("web-advanced", "Google Chrome", "com.google.Chrome", "Chromium",
         "a 190-item list, a slider, a file upload through the system panel, drag to reorder, a button below the fold",
         web_advanced_goal, web_advanced_setup, web_advanced_verify, default=False, needs=("form",),
         allow=("send",), page="advanced", archetype="A2", primitive_actions=20),
    Task("blender-scene", "Blender", "org.blenderfoundation.blender", "custom (OpenGL/Metal)",
         "a UI drawn without accessibility: menus, outliner, numeric fields", blender_goal, None, blender_verify,
         settings=BLENDER_SETTINGS, launch=blender_launch, marker=blender_marker, allow=("delete",),
         archetype="A5", primitive_actions=26),
    Task("blender-keys", "Blender", "org.blenderfoundation.blender", "custom (OpenGL/Metal)",
         "a timeline without accessibility: frames, keyframes, transform fields", blender_keys_goal, None,
         blender_keys_verify, default=False, settings=BLENDER_SETTINGS, launch=blender_launch, marker=blender_marker,
         allow=("discard",), archetype="A5", primitive_actions=22),
]


def by_id(ids):
    known = {t.id: t for t in TASKS}
    missing = [i for i in ids if i not in known]
    if missing:
        raise SystemExit(f"unknown task(s): {', '.join(missing)}; known: {', '.join(known)}")
    return [known[i] for i in ids]
