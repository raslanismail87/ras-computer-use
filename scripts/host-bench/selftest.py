#!/usr/bin/env python3
"""Checks the verifiers without any app's window: for each task it writes what a correct run leaves and what several
wrong runs leave (the mistakes a driving model is likely to make), and expects the verifier to pass the first and
fail every other.

usage: selftest.py [task ...]
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from unittest.mock import patch

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
sys.dont_write_bytecode = True  # no __pycache__ beside the scripts

import checks  # noqa: E402
import form  # noqa: E402
import hostbench  # noqa: E402
import numbers_task  # noqa: E402
import tasks as T  # noqa: E402


# Pictures and Krita documents ---------------------------------------------------------------------------------------

def mirrored(path, size=(160, 100), mirror=True):
    w, h = size
    q = T.QUADRANTS

    def pixel(x, y):
        right = (x >= w // 2) != mirror
        return q[("b" if y >= h // 2 else "t") + ("r" if right else "l")]
    checks.write_png(path, w, h, pixel)


def drawing(path, shape="disc", line="horizontal"):
    def black(x, y):
        if shape == "disc":
            return (x - 150) ** 2 + (y - 200) ** 2 <= 75 ** 2
        if shape == "square":
            return 85 <= x < 215 and 135 <= y < 265
        return False

    def red(x, y):
        if line == "horizontal":
            return 380 <= x <= 540 and 195 <= y <= 207
        if line == "shifted":
            return 380 <= x <= 540 and 155 <= y <= 167
        if line == "broken":
            return 380 <= x <= 540 and x != 450 and 195 <= y <= 207
        if line == "split":
            return 380 <= x <= 540 and 195 <= y <= 220 and y != 207
        if line == "vertical":
            return 450 <= x <= 462 and 120 <= y <= 280
        if line == "blob":
            return (x - 460) ** 2 + (y - 200) ** 2 <= 22 ** 2
        return False

    checks.write_png(path, 600, 400, lambda x, y: (10, 10, 10) if black(x, y) else (220, 30, 30) if red(x, y)
                     else (255, 255, 255))


def kra(path, merged=None, end=None):
    """A Krita document as Krita writes one: the mimetype first, maindoc.xml (with an animation range when `end` is
    given) and the flattened image."""
    animation = f'<animation><range type="timerange" from="0" to="{end}"/></animation>' if end is not None else ""
    doc = (f'<DOC xmlns="http://www.calligra.org/DTD/krita"><IMAGE width="600" height="400" name="x">{animation}'
           '</IMAGE></DOC>')
    with tempfile.TemporaryDirectory() as tmp:
        if merged is None:
            merged = os.path.join(tmp, "white.png")
            checks.write_png(merged, 64, 64, lambda x, y: (255, 255, 255))
        with zipfile.ZipFile(path, "w") as z:
            z.writestr("mimetype", "application/x-krita", compress_type=zipfile.ZIP_STORED)
            z.writestr("maindoc.xml", doc)
            z.write(merged, "mergedimage.png")


def frames(folder, xs=(50, 128, 206)):
    os.makedirs(folder, exist_ok=True)
    for i, cx in enumerate(xs):
        checks.write_png(os.path.join(folder, f"bounce{i:04d}.png"), 256, 256,
                         lambda x, y, cx=cx: (0, 0, 0) if (x - cx) ** 2 + (y - 128) ** 2 <= 15 ** 2 else (255, 255, 255))


# Word documents -----------------------------------------------------------------------------------------------------

W_NS = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
TABLE = (("Region", "Sales"), ("North", "120"), ("South", "95"))


def docx(path, title_bold=True, italic_word="grew", table=TABLE, body_style="Base", strong_style=False, default_bold=False):
    """A Word document with the title's weight and size from its paragraph style (or from a character style), its
    alignment on the paragraph, one italic word in the body, and a table."""
    title_style = ('<w:b/>' if title_bold and not strong_style else '') + '<w:sz w:val="48"/>'
    default = ' w:default="1"' if default_bold else ""
    styles = (f'<w:styles xmlns:w="{W_NS}"><w:docDefaults><w:rPrDefault><w:rPr><w:sz w:val="24"/></w:rPr></w:rPrDefault>'
              f'</w:docDefaults><w:style w:type="paragraph" w:styleId="Base"{default}><w:rPr>'
              f'{"<w:b/>" if default_bold else "<w:b w:val=\"0\"/>"}</w:rPr></w:style>'
              '<w:style w:type="paragraph" w:styleId="Heading"><w:basedOn w:val="Base"/>'
              f'<w:rPr>{title_style}</w:rPr></w:style>'
              '<w:style w:type="character" w:styleId="Strong"><w:rPr><w:b/></w:rPr></w:style></w:styles>')
    strong = '<w:rPr><w:rStyle w:val="Strong"/></w:rPr>' if strong_style else ''

    def run(text, italic=False):
        return f'<w:r>{"<w:rPr><w:i/></w:rPr>" if italic else ""}<w:t xml:space="preserve">{text}</w:t></w:r>'
    words = ["Revenue ", "grew", " 12 percent."]
    body = "".join(run(w, italic=w.strip() == italic_word) for w in words)
    body_ppr = f'<w:pPr><w:pStyle w:val="{body_style}"/></w:pPr>' if body_style else ""
    cells = "".join("<w:tr>" + "".join(f"<w:tc><w:p><w:r><w:t>{c}</w:t></w:r></w:p></w:tc>" for c in row) + "</w:tr>"
                    for row in table)
    document = (f'<w:document xmlns:w="{W_NS}"><w:body>'
                '<w:p><w:pPr><w:pStyle w:val="Heading"/><w:jc w:val="center"/></w:pPr>'
                f'<w:r>{strong}<w:t xml:space="preserve">Quarterly </w:t></w:r><w:r>{strong}<w:t>Report</w:t></w:r></w:p>'
                f'<w:p>{body_ppr}{body}</w:p><w:tbl>{cells}</w:tbl><w:sectPr/></w:body></w:document>')
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("[Content_Types].xml", '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>')
        z.writestr("word/document.xml", document)
        z.writestr("word/styles.xml", styles)


# Blender files ------------------------------------------------------------------------------------------------------

BLEND_SCENE = """
import bpy
bpy.ops.wm.read_homefile(use_empty=False)
if not KEEP:
    bpy.data.objects.remove(bpy.data.objects['Cube'], do_unlink=True)
bpy.ops.mesh.primitive_uv_sphere_add(location=(2, 0, 1))
o = bpy.context.active_object
o.name = 'Ball'
o.scale = (0.5, 0.5, 0.5)
bpy.ops.wm.save_as_mainfile(filepath=PATH)
"""

BLEND_KEYS = """
import bpy, math
bpy.ops.wm.read_homefile(use_empty=False)
c = bpy.data.objects['Cube']
c.location = (0, 0, 0); c.rotation_euler = (0, 0, math.radians(START_ROT))
c.keyframe_insert('location', frame=1); c.keyframe_insert('rotation_euler', frame=1)
c.location = (0, 0, TOP); c.rotation_euler = (0, 0, math.radians(90))
c.keyframe_insert('location', frame=48); c.keyframe_insert('rotation_euler', frame=48)
bpy.context.scene.frame_end = 48
bpy.ops.wm.save_as_mainfile(filepath=PATH)
"""


def blender(script, **values):
    for key, value in values.items():
        script = script.replace(key, repr(value) if isinstance(value, str) else str(value))
    subprocess.run([T.BLENDER, "-b", "--factory-startup", "--offline-mode", "-noaudio", "--python-expr", script],
                   check=True, capture_output=True, timeout=180)


# Web form ---------------------------------------------------------------------------------------------------------

GOOD_FORM = {"name": "Alex Example", "email": "alex@example.com", "country": "DE", "plan": "pro", "quantity": "3",
             "date": "2027-03-15", "updates": "yes", "message": "Please call before delivery.\r\nThanks.",
             "checked": "yes"}


def submit(run, task, fields):
    data = urllib.parse.urlencode(fields).encode()
    urllib.request.urlopen(urllib.request.Request(run.form_url(task.id), data=data), timeout=10).read()


def submit_twice(run, task, fields):
    submit(run, task, fields)
    submit(run, task, fields)


def expect_closed_form(run, task):
    path = os.path.join(run.out(task.id), "submission.json")
    before = os.stat(path).st_size if os.path.exists(path) else None
    try:
        submit(run, task, {"sample": "outside attempt"})
    except urllib.error.HTTPError as error:
        assert error.code == 409, error.code
        error.close()
    else:
        raise AssertionError("accepted a submission outside its attempt")
    assert before == (os.stat(path).st_size if os.path.exists(path) else None)


def multipart(run, task, fields, files):
    boundary = "rcu-bench-boundary"
    body = b""
    for name, value in fields.items():
        body += (f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"\r\n\r\n{value}\r\n').encode()
    for name, (filename, data) in files.items():
        body += (f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"; filename="{filename}"\r\n'
                 'Content-Type: text/plain\r\n\r\n').encode() + data + b"\r\n"
    body += f"--{boundary}--\r\n".encode()
    request = urllib.request.Request(run.form_url(task.id), data=body,
                                     headers={"Content-Type": f"multipart/form-data; boundary={boundary}"})
    urllib.request.urlopen(request, timeout=10).read()


ADVANCED_GOOD = {"country": "Uruguay", "level": "35", "order": "Charlie,Alpha,Bravo"}


def rtf(path, arabic_rtl=True, coloured="Größe", colour="rgb(0,128,255)"):
    """An RTF file written by the system's own RTF writer, the one TextEdit uses."""
    first = "Größe: 5 µm"
    if coloured and coloured in first:
        i = first.index(coloured)
        first = f'{first[:i]}<span style="color: {colour}">{coloured}</span>{first[i + len(coloured):]}'
    arabic = '<p dir="rtl" style="text-align:right">مرحبا بالعالم</p>' if arabic_rtl else '<p>مرحبا بالعالم</p>'
    page = f'<html><head><meta charset="utf-8"></head><body><p>{first}</p>{arabic}<p>東京駅 ☕</p></body></html>'
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "scripts.html")
        with open(src, "w") as f:
            f.write(page)
        subprocess.run(["textutil", "-convert", "rtf", src, "-output", path], check=True, capture_output=True)


# The cases ----------------------------------------------------------------------------------------------------------

def text(path, lines):
    with open(path, "w") as f:
        f.write("\n".join(lines) + "\n")


def pdf(path, lines):
    script = """
import AppKit
var box = CGRect(x: 0, y: 0, width: 612, height: 792)
let context = CGContext(URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL, mediaBox: &box, nil)!
context.beginPDFPage(nil)
NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
for (i, s) in CommandLine.arguments.dropFirst(2).enumerated() {
    let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13)]
    (s as NSString).draw(at: CGPoint(x: 40, y: 720 - 20*i), withAttributes: style)
}
context.endPDFPage()
context.closePDF()
"""
    subprocess.run(["/usr/bin/swift", "-", path, *lines], input=script, text=True, check=True, timeout=30)


def palette(path, hair=(60, 40, 20, 255), flagged=False):
    styles = [("color_0", (255, 255, 255, 0)), ("color_1", (0, 0, 0, 255)), ("skin", (250, 200, 160, 255)), ("hair", hair)]
    body = ""
    for i, (n, (r, g, b, a)) in enumerate(styles):
        prefix = "_1 " if flagged and n == "skin" else ""
        body += f'<style>{prefix}"|-1_1-{i}"{n} 3 {r} {g} {b} {a}</style>'
    with open(path, "w") as f:
        f.write(f'<palette name="1_1"><version>71 0</version><styles>{body}</styles></palette>')


def xdts(path, holds, duration):
    sheet = {"header": {"cut": "1", "scene": "1"}, "timeTables": [{
        "duration": duration, "name": "walk", "timeTableHeaders": [{"fieldId": 0, "names": ["walk"]}],
        "fields": [{"fieldId": 0, "tracks": [{"trackNo": 0, "frames": [
            {"frame": f, "data": [{"id": 0, "values": [v]}]} for f, v in holds]}]}]}], "version": 5}
    with open(path, "w") as f:
        f.write("exchangeDigitalTimeSheet Save Data\n" + json.dumps(sheet, indent=1))


ON_TWOS = [(0, "1"), (2, "2"), (4, "3"), (6, "4"), (8, "SYMBOL_NULL_CELL")]


def cases(run, task):
    """(label, whether it should pass, the function that writes that run's output)."""
    out = run.out(task.id)

    def at(name):
        return os.path.join(out, name)

    def with_kra(png_writer, **kra_args):
        def write():
            png_writer(at("drawing.png"))
            kra(at("drawing.kra"), merged=at("drawing.png"), **kra_args)
        return write

    if task.id == "preview-menu":
        def preview_img(path, size=(150, 200), transpose=True):
            w, h = size
            q = T.QUADRANTS
            def pixel(x, y):
                r, b = x >= w // 2, y >= h // 2
                if transpose:
                    # (x,y)->(y,x): tl->tl, tr->bl, bl->tr, br->br
                    key = ("b" if r else "t") + ("r" if b else "l")
                else:
                    key = ("b" if b else "t") + ("r" if r else "l")
                return q[key]
            checks.write_png(path, w, h, pixel)
        return [("correct", True, lambda: preview_img(at("quad-out.png"))),
                ("file from before issue", False, lambda: (
                    preview_img(at("quad-out.png")), os.utime(at("quad-out.png"), ns=(run.config["prepared_at_ns"],) * 2))),
                ("wrong size", False, lambda: preview_img(at("quad-out.png"), size=(160, 100))),
                ("not flipped+rotated", False, lambda: preview_img(at("quad-out.png"), transpose=False))]
    if task.id == "form-grid":
        exp, _ = T.form_grid_expected(T.run_seed(run))
        return [("correct", True, lambda: submit(run, task, exp)),
                ("submitted twice", False, lambda: submit_twice(run, task, exp)),
                ("empty submission log", False, lambda: text(at("submission.json"), [])),
                ("wrong table cell", False, lambda: submit(run, task, dict(exp, r3c2="999"))),
                ("fragile ticked", False, lambda: submit(run, task, dict(exp, fragile="yes")))]
    if task.id == "cross-transfer":
        exp = T.cross_transfer_expected(T.run_seed(run))
        good_receipt = [f"Code: {exp['code']}", f"Total: {exp['total']}"]
        return [("correct", True, lambda: (submit(run, task, exp), text(at("receipt.txt"), good_receipt))),
                ("submitted twice", False, lambda: (submit_twice(run, task, exp), text(at("receipt.txt"), good_receipt))),
                ("wrong sum in form", False, lambda: (submit(run, task, dict(exp, total="999")), text(at("receipt.txt"), good_receipt))),
                ("missing receipt.txt", False, lambda: submit(run, task, exp)),
                ("wrong total in receipt.txt", False, lambda: (submit(run, task, exp), text(at("receipt.txt"), [f"Code: {exp['code']}", "Total: 0"])))]
    if task.id == "textedit-files":
        want = T.textedit_files_lines(T.run_seed(run))
        def write_all(bold_first=True, all_bold=False, pdf_lines=want, txt_lines=want):
            if all_bold:
                with open(at("notes.rtf"), "w", encoding="latin-1") as f:
                    f.write(r"{\rtf1\ansi {\b " + r"\par ".join(want) + "}}")
            else:
                checks.write_simple_rtf(at("notes.rtf"), want, bold_first=bold_first)
            if pdf_lines is None:
                text(at("notes.pdf"), ["not a PDF"])
            else:
                pdf(at("notes.pdf"), pdf_lines)
            text(at("notes.txt"), txt_lines)
        return [("correct", True, lambda: write_all()),
                ("line 1 not bold", False, lambda: write_all(bold_first=False)),
                ("all lines bold", False, lambda: write_all(all_bold=True)),
                ("corrupt pdf", False, lambda: write_all(pdf_lines=None)),
                ("blank PDF", False, lambda: write_all(pdf_lines=[])),
                ("wrong PDF text", False, lambda: write_all(pdf_lines=["Other"] + want[1:])),
                ("txt mismatch", False, lambda: write_all(txt_lines=want[:2]))]
    if task.id == "krita-transform":
        return [("correct", True, lambda: mirrored(at("photo-small.png"))),
                ("not mirrored", False, lambda: mirrored(at("photo-small.png"), mirror=False)),
                ("wrong size", False, lambda: mirrored(at("photo-small.png"), size=(200, 100)))]
    if task.id == "krita-draw":
        def mismatch():
            drawing(at("drawing.png"))
            kra(at("drawing.kra"), merged=at("drawing.png"))
            drawing(at("drawing.png"), line="shifted")

        return [("correct", True, with_kra(lambda p: drawing(p))),
                ("no red line", False, with_kra(lambda p: drawing(p, line=None))),
                ("black square", False, with_kra(lambda p: drawing(p, shape="square"))),
                ("vertical red line", False, with_kra(lambda p: drawing(p, line="vertical"))),
                ("red blob", False, with_kra(lambda p: drawing(p, line="blob"))),
                ("one pixel gap", False, with_kra(lambda p: drawing(p, line="broken"))),
                ("two parallel strokes", False, with_kra(lambda p: drawing(p, line="split"))),
                ("different PNG and saved drawing", False, mismatch),
                ("document saved blank", False, lambda: (drawing(at("drawing.png")), kra(at("drawing.kra"))))]
    if task.id == "krita-layers":
        art = {name: (colour, box) for name, colour, box, _ in T.ora_shapes(T.ORA_LAYERS)}
        art["Sky"] = art["Blue"]

        def layers(tree, **changes):
            shapes = {**art, **changes}

            def items(t):
                return [(n, items(v)) if isinstance(v, list) else (n, *shapes[n], not v) for n, v in t]
            return lambda: T.write_ora(at("layers.ora"), items(tree))

        def reexport(x=20, stale_preview=False):
            layers(after)()
            path = at("layers.ora")
            with zipfile.ZipFile(path) as src:
                parts = {name: src.read(name) for name in src.namelist()}
            parts["stack.xml"] = parts["stack.xml"].replace(
                b'Caption.png" x="0" y="0"', f'Caption.png" x="{x}" y="20"'.encode())
            with tempfile.TemporaryDirectory() as tmp:
                crop = os.path.join(tmp, "caption.png")
                checks.write_png(crop, 160, 20, lambda x, y: (20, 20, 20))
                with open(crop, "rb") as f:
                    parts["data/Caption.png"] = f.read()
            if stale_preview:
                with zipfile.ZipFile(run.fixture(task.id, "layers.ora")) as src:
                    parts["mergedimage.png"] = src.read("mergedimage.png")
            with zipfile.ZipFile(path, "w") as dst:
                for name, data in parts.items():
                    dst.writestr(name, data)

        after = T.LAYERS_AFTER
        return [("correct", True, layers(after)),
                ("cropped layer with offsets", True, reexport),
                ("wrong layer offset", False, lambda: reexport(x=25)),
                ("stale composite", False, lambda: reexport(stale_preview=True)),
                ("Sky artwork replaced", False, layers(after, Sky=art["Red"])),
                ("hidden artwork damaged", False, layers(after, Grid=((120, 0, 0), art["Grid"][1]))),
                ("Caption moved", False, layers(after, Caption=(art["Caption"][0], (21, 20, 181, 40)))),
                ("Red left below Sky", False, layers([after[0], after[2], after[1]] + after[3:])),
                ("Grid still visible", False, layers(after[:3] + [("Grid", True)] + after[4:])),
                ("Caption outside the group", False, layers([("Caption", True), ("Badge", [("Star", True)])] + after[1:])),
                ("Blue not renamed", False, layers(after[:2] + [("Blue", True)] + after[3:]))]
    if task.id == "textedit-scripts":
        return [("correct", True, lambda: rtf(at("scripts.rtf"))),
                ("Arabic line left to right", False, lambda: rtf(at("scripts.rtf"), arabic_rtl=False)),
                ("whole line coloured", False, lambda: rtf(at("scripts.rtf"), coloured="Größe: 5 µm")),
                ("another blue", False, lambda: rtf(at("scripts.rtf"), colour="rgb(0,0,255)"))]
    if task.id == "web-advanced":
        data = T.ATTACHMENT.encode()
        def correct():
            multipart(run, task, ADVANCED_GOOD, {"attachment": ("invoice.txt", data)})
        return [("correct", True, correct),
                ("submitted twice", False, lambda: (correct(), correct())),
                ("order unchanged", False, lambda: multipart(run, task, dict(ADVANCED_GOOD, order="Alpha,Bravo,Charlie"),
                                                             {"attachment": ("invoice.txt", data)})),
                ("slider left at 50", False, lambda: multipart(run, task, dict(ADVANCED_GOOD, level="50"),
                                                               {"attachment": ("invoice.txt", data)})),
                ("no file attached", False, lambda: multipart(run, task, ADVANCED_GOOD, {"attachment": ("", b"")}))]
    if task.id == "krita-animate":
        return [("correct", True, lambda: (kra(at("bounce.kra"), end=2), frames(at("frames")))),
                ("dot does not move", False, lambda: (kra(at("bounce.kra"), end=2), frames(at("frames"), (128, 128, 128)))),
                ("range left at 100", False, lambda: (kra(at("bounce.kra"), end=100), frames(at("frames"))))]
    if task.id == "vscode-edit":
        notes = run.fixture(task.id, "notes.md")
        return [("correct", True, lambda: (text(notes, T.NOTES_AFTER), text(at("summary.txt"), ["notes updated", "status final"]))),
                ("notes unchanged", False, lambda: (text(notes, T.NOTES), text(at("summary.txt"), ["notes updated", "status final"]))),
                ("summary missing", False, lambda: text(notes, T.NOTES_AFTER))]
    if task.id == "intellij-replace":
        return [("correct", True, lambda: text(at("prices_cents.txt"), T.PRICES_AFTER)),
                ("not replaced", False, lambda: text(at("prices_cents.txt"), ["# prices in cents"] + T.PRICES)),
                ("leading zero kept", False, lambda: text(at("prices_cents.txt"),
                                                          [l.replace("=85", "=085") for l in T.PRICES_AFTER]))]
    if task.id == "opentoonz-palette":
        return [("correct", True, lambda: palette(at("character.tpl"))),
                ("correct, a style flagged", True, lambda: palette(at("character.tpl"), flagged=True)),
                ("hair half transparent", False, lambda: palette(at("character.tpl"), hair=(60, 40, 20, 128)))]
    if task.id == "opentoonz-xsheet":
        return [("correct", True, lambda: xdts(at("walk.xdts"), ON_TWOS, 8)),
                ("on ones", False, lambda: xdts(at("walk.xdts"), [(0, "1"), (1, "2"), (2, "3"), (3, "4"), (4, "SYMBOL_NULL_CELL")], 4))]
    if task.id == "pages-report":
        return [("correct", True, lambda: docx(at("report.docx"))),
                ("correct, bold from a character style", True, lambda: docx(at("report.docx"), strong_style=True)),
                ("title not bold", False, lambda: docx(at("report.docx"), title_bold=False)),
                ("wrong word italic", False, lambda: docx(at("report.docx"), italic_word="Revenue")),
                ("extra empty rows", False, lambda: docx(at("report.docx"), table=TABLE + (("", ""), ("", "")))),
                ("body bold from the default style", False, lambda: docx(at("report.docx"), body_style=None, default_bold=True))]
    if task.id in ("web-safari", "web-chrome"):
        return [("correct", True, lambda: submit(run, task, GOOD_FORM)),
                ("wrong plan, gift wrap", False, lambda: submit(run, task, dict(GOOD_FORM, plan="basic", giftwrap="yes"))),
                ("one-line message", False, lambda: submit(run, task, dict(GOOD_FORM, message="Please call before delivery. Thanks."))),
                ("submitted twice", False, lambda: submit_twice(run, task, GOOD_FORM))]
    if task.id == "blender-scene":
        return [("correct", True, lambda: blender(BLEND_SCENE, KEEP=False, PATH=at("scene.blend"))),
                ("cube kept", False, lambda: blender(BLEND_SCENE, KEEP=True, PATH=at("scene.blend")))]
    if task.id == "blender-keys":
        return [("correct", True, lambda: blender(BLEND_KEYS, START_ROT=0, TOP=3, PATH=at("bounce.blend"))),
                ("holds instead of matching keys", False, lambda: blender(
                    BLEND_KEYS.replace("frame=1", "frame=2").replace("frame=48", "frame=47"),
                    START_ROT=0, TOP=3, PATH=at("bounce.blend"))),
                ("does not rise", False, lambda: blender(BLEND_KEYS, START_ROT=0, TOP=0, PATH=at("bounce.blend"))),
                ("rotated at frame 1", False, lambda: blender(BLEND_KEYS, START_ROT=90, TOP=3, PATH=at("bounce.blend")))]
    return []


def clear(run, task):
    out = run.out(task.id)
    for name in os.listdir(out):
        if not name.startswith("."):
            p = os.path.join(out, name)
            shutil.rmtree(p) if os.path.isdir(p) else os.remove(p)


def check_isolated_process(root):
    os.makedirs(os.path.join(root, "attempts"))
    task = T.by_id(["blender-keys"])[0]
    hostbench.write_json(os.path.join(root, "run.json"), {"tasks": [task.id], "run_id": "test1"})
    run = hostbench.Run(root)
    command = task.launch(run, task)
    assert command[-2:] == ["--", task.marker(run)]
    assert f"BLENDER_USER_CONFIG={root}/blender-profile/config" in command
    assert not task.settings
    own = " ".join(command)
    request = {"tool": "use", "tag": "preflight", "args": {"app": "123"}}
    with patch.object(hostbench, "main_processes") as processes, patch.object(subprocess, "run") as ps:
        processes.return_value = [456]
        ps.return_value.stdout = "Blender --factory-startup"
        assert hostbench.instance(task, run) == ("person", None)
        processes.return_value = [123]
        ps.return_value.stdout = own + "suffix"
        assert not run.admit(request)
        processes.return_value = [123, 456]
        ps.return_value.stdout = own
        assert not run.admit(request)
        processes.return_value = [123]
        assert run.admit(request)
        hostbench.write_json(os.path.join(root, "attempts", task.id + ".json"),
                             {"tag": "fixture", "pid": 123, "max_calls": 4})
        request["tag"] = "fixture"
        assert not run.admit(dict(request, args={"frame": "old"}))
        assert not run.admit(dict(request, args={"app": "Blender"}))
        assert run.admit(request)
        request["args"] = {"frame": "fresh"}
        assert run.admit(request)
        processes.return_value = [789]
        assert not run.admit(request)


def main():
    chosen = T.by_id(sys.argv[1:]) if len(sys.argv) > 1 else T.TASKS
    wrong = 0
    with tempfile.TemporaryDirectory() as tmp:
        root = os.path.join(tmp, "run")
        check_isolated_process(os.path.join(tmp, "isolated"))
        os.makedirs(os.path.join(root, "attempts"))
        config = {"tasks": [t.id for t in chosen], "form_port": hostbench.free_port(), "socket": os.path.join(tmp, "s"),
                  "language": "English", "created": "selftest", "prepared_at_ns": time.time_ns()}
        with open(os.path.join(root, "run.json"), "w") as f:
            json.dump(config, f)
        run = hostbench.Run(root)
        server = form.serve(run, config["form_port"]) if any("form" in t.needs for t in chosen) else None
        for t in chosen:
            t.setup(run)
            print(f"{t.id}:")
            if t.id == "numbers-formulas":
                numbers_task.selftest()
                continue
            if "form" in t.needs:
                expect_closed_form(run, t)
            hostbench.write_json(os.path.join(root, "attempts", t.id + ".json"), {"issued_ns": time.time_ns()})
            if "form" in t.needs:
                stop = os.path.join(root, "halted.json")
                hostbench.write_json(stop, {"reason": "interrupted"})
                expect_closed_form(run, t)
                os.remove(stop)
            todo = cases(run, t)
            if not todo:
                print("   no synthetic cases")
                wrong += 1
            for label, should, write in todo:
                clear(run, t)
                write()
                ok, note = t.verify(run)
                right = ok == should
                wrong += not right
                print(f"   {label:38s} → {'PASS' if ok else 'FAIL'}{'' if right else '   WRONG VERDICT'}  ({note[:150]})")
            hostbench.write_json(os.path.join(root, "verify.json"), {**run.verified, t.id: {"pass": True}})
            if "form" in t.needs:
                expect_closed_form(run, t)
        if server:
            server.shutdown()
    print("all verdicts as expected" if wrong == 0 else f"{wrong} wrong verdict(s)")
    sys.exit(1 if wrong else 0)


if __name__ == "__main__":
    main()
