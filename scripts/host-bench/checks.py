"""What the verifiers read from the files a task wrote: pictures, Word documents and plain text. Standard library and
macOS built-ins only."""
import os
import re
import struct
import subprocess
import tempfile
import zipfile
import zlib
import xml.etree.ElementTree as ET


# Pictures ---------------------------------------------------------------------------------------------------------

def write_png(path, width, height, pixel):
    """Writes an 8-bit RGB PNG; `pixel(x, y)` gives (r, g, b)."""
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        for x in range(width):
            raw.extend(pixel(x, y))

    def chunk(kind, data):
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


SRGB = "/System/Library/ColorSync/Profiles/sRGB Profile.icc"


class Picture:
    """A picture read through `sips` (any format it reads), as RGB pixels."""

    def __init__(self, path):
        self.path = path
        self.format = image_format(path)
        with tempfile.TemporaryDirectory() as tmp:
            bmp = os.path.join(tmp, "p.bmp")
            out = subprocess.run(["sips", "-s", "format", "bmp", path, "--out", bmp], capture_output=True, text=True)
            if out.returncode != 0 or not os.path.exists(bmp):
                # sips converts a palette PNG without transparency only when it is matched to a profile first.
                out = subprocess.run(["sips", "-m", SRGB, "-s", "format", "bmp", path, "--out", bmp],
                                     capture_output=True, text=True)
            if out.returncode != 0 or not os.path.exists(bmp):
                raise ValueError(f"sips could not read {os.path.basename(path)}: {out.stderr.strip()[:200]}")
            with open(bmp, "rb") as f:
                data = f.read()
        if data[:2] != b"BM":
            raise ValueError("not a BMP")
        offset = struct.unpack("<I", data[10:14])[0]
        width, height, _, bpp, compression = struct.unpack("<iiHHI", data[18:34])
        if bpp not in (24, 32) or compression not in (0, 3):
            raise ValueError(f"unsupported BMP: {bpp} bits, compression {compression}")
        self.width, self.height = width, abs(height)
        self._top_down = height < 0
        self._data, self._offset, self._step = data, offset, bpp // 8
        self._stride = (width * self._step + 3) // 4 * 4

    def pixel(self, x, y):
        row = y if self._top_down else self.height - 1 - y
        i = self._offset + row * self._stride + x * self._step
        b, g, r = self._data[i], self._data[i + 1], self._data[i + 2]
        return r, g, b

    def at(self, fx, fy):
        """The pixel at a fraction of the width and height."""
        return self.pixel(min(self.width - 1, int(fx * self.width)), min(self.height - 1, int(fy * self.height)))

    def share(self, test, region=(0, 0, 1, 1), step=2):
        """The share of pixels in a region (fractions x0, y0, x1, y1) for which `test(rgb)` holds."""
        x0, y0, x1, y1 = (int(region[0] * self.width), int(region[1] * self.height),
                          int(region[2] * self.width), int(region[3] * self.height))
        hits = total = 0
        for y in range(y0, max(y0 + 1, y1), step):
            for x in range(x0, max(x0 + 1, x1), step):
                total += 1
                hits += bool(test(self.pixel(x, y)))
        return hits / total if total else 0.0


def extent(picture, test, region=(0, 0, 1, 1)):
    """The bounding box of the pixels in a region for which `test(rgb)` holds, as (width, height, the share of the box
    they fill), or None when there are none. Every pixel is read: a box drawn by a person is a few pixels wide."""
    p = picture
    x0, y0, x1, y1 = (int(region[0] * p.width), int(region[1] * p.height),
                      int(region[2] * p.width), int(region[3] * p.height))
    n = 0
    left = top = 1 << 30
    right = bottom = -1
    for y in range(y0, y1):
        for x in range(x0, x1):
            if test(p.pixel(x, y)):
                n += 1
                left, right, top, bottom = min(left, x), max(right, x), min(top, y), max(bottom, y)
    if n == 0:
        return None
    w, h = right - left + 1, bottom - top + 1
    return w, h, n / (w * h)


def image_format(path):
    out = subprocess.run(["sips", "-g", "format", path], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if "format:" in line:
            return line.split(":", 1)[1].strip()
    return None


def close(a, b, tolerance=40):
    return all(abs(x - y) <= tolerance for x, y in zip(a, b))


def reddish(c):
    return c[0] > 150 and c[1] < 90 and c[2] < 90


def whitish(c):
    return min(c) > 215


def darkish(c):
    return max(c) < 80


# Word documents ---------------------------------------------------------------------------------------------------

W = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"


class WordDocument:
    """The paragraphs and tables of a .docx with the formatting each run ends up with (direct formatting over the
    paragraph's style over its base styles over the document defaults)."""

    def __init__(self, path):
        with zipfile.ZipFile(path) as z:
            self.body = ET.fromstring(z.read("word/document.xml")).find(W + "body")
            names = set(z.namelist())
            self.styles = ET.fromstring(z.read("word/styles.xml")) if "word/styles.xml" in names else None
        self._style = {}
        self._default_paragraph = None
        if self.styles is not None:
            for s in self.styles.findall(W + "style"):
                self._style[s.get(W + "styleId")] = s
                if s.get(W + "type") == "paragraph" and s.get(W + "default") in ("1", "true", "on"):
                    self._default_paragraph = s.get(W + "styleId")

    def _style_chain(self, style_id):
        chain, seen = [], set()
        while style_id and style_id not in seen and style_id in self._style:
            seen.add(style_id)
            s = self._style[style_id]
            chain.append(s)
            based = s.find(W + "basedOn")
            style_id = based.get(W + "val") if based is not None else None
        return chain

    def _defaults(self, tag):
        if self.styles is None:
            return None
        d = self.styles.find(W + "docDefaults")
        if d is None:
            return None
        node = d.find(f"{W}{tag}Default/{W}{tag}")
        return node

    @staticmethod
    def _flag(rpr, name):
        if rpr is None:
            return None
        node = rpr.find(W + name)
        if node is None:
            return None
        return node.get(W + "val", "true") not in ("0", "false", "off", "none")

    def paragraphs(self, root=None):
        """Each paragraph of the document's own flow (not those inside text boxes or drawings anchored in it) as
        {text, align, runs: [{text, bold, italic, underline, size_pt}]}. A run's formatting is its own, then its
        character style's, then its paragraph style's (the default one when it names none), then the document's."""
        out = []
        for p in flow(root if root is not None else self.body, W + "p"):
            ppr = p.find(W + "pPr")
            style_id = self._default_paragraph
            if ppr is not None and ppr.find(W + "pStyle") is not None:
                style_id = ppr.find(W + "pStyle").get(W + "val")
            chain = self._style_chain(style_id)
            align = None
            for node in [ppr] + [s.find(W + "pPr") for s in chain] + [self._defaults("pPr")]:
                if node is not None and node.find(W + "jc") is not None:
                    align = node.find(W + "jc").get(W + "val")
                    break
            runs = []
            for r in flow(p, W + "r"):
                text = "".join(t.text or "" for t in r.iter(W + "t"))
                if not text:
                    continue
                own = r.find(W + "rPr")
                character = []
                if own is not None and own.find(W + "rStyle") is not None:
                    character = self._style_chain(own.find(W + "rStyle").get(W + "val"))
                layers = ([own] + [s.find(W + "rPr") for s in character] + [s.find(W + "rPr") for s in chain]
                          + [self._defaults("rPr")])

                def resolved(name):
                    for layer in layers:
                        v = self._flag(layer, name)
                        if v is not None:
                            return v
                    return False

                size = None
                for layer in layers:
                    if layer is not None and layer.find(W + "sz") is not None:
                        size = int(layer.find(W + "sz").get(W + "val")) / 2
                        break
                runs.append({"text": text, "bold": resolved("b"), "italic": resolved("i"),
                             "underline": layer_underline(layers), "size_pt": size})
            out.append({"text": "".join(r["text"] for r in runs), "align": align, "runs": runs})
        return out

    def tables(self):
        """Each table as rows of cell texts."""
        result = []
        for tbl in flow(self.body, W + "tbl"):
            rows = []
            for tr in tbl.findall(W + "tr"):
                rows.append(["".join(t.text or "" for t in tc.iter(W + "t")).strip() for tc in tr.findall(W + "tc")])
            result.append(rows)
        return result


# What a paragraph holds that is not its own text: text boxes, drawings, and the fallback copy of alternate content.
MC = "{http://schemas.openxmlformats.org/markup-compatibility/2006}"
ANCHORED = {W + "txbxContent", W + "drawing", W + "pict", MC + "Fallback", MC + "AlternateContent"}


def flow(root, tag):
    """The elements with `tag` under `root` in the document's own flow, skipping what is anchored in it."""
    found = []

    def walk(node):
        for child in node:
            if child.tag in ANCHORED:
                continue
            if child.tag == tag:
                found.append(child)
                if tag == W + "p":
                    continue
            walk(child)
    walk(root)
    return found


def layer_underline(layers):
    for layer in layers:
        if layer is not None and layer.find(W + "u") is not None:
            return layer.find(W + "u").get(W + "val", "single") != "none"
    return False


# Text -------------------------------------------------------------------------------------------------------------

def read_text(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def lines(text):
    """The text's lines with line endings and trailing spaces removed, and trailing empty lines dropped."""
    out = [line.rstrip() for line in text.replace("\r\n", "\n").split("\n")]
    while out and out[-1] == "":
        out.pop()
    return out


# Rich text --------------------------------------------------------------------------------------------------------

class RtfDocument:
    """The paragraphs of an RTF file as Cocoa writes it (TextEdit), each as {text, align, rtl, colours: one RGB per
    character, None where no colour is set}. Colours come from the extended colour table when there is one: it keeps
    the colour as chosen, where the plain table holds it converted for the display."""

    def __init__(self, path):
        with open(path, "rb") as f:
            self.source = f.read().decode("latin-1")
        self.colours = self._colour_table()
        self.paragraphs = self._read_body()

    def _group(self, keyword):
        i = self.source.find("{" + keyword)
        if i < 0:
            return None
        depth = 0
        for j in range(i, len(self.source)):
            ch = self.source[j]
            if ch == "{" or ch == "}":
                backslashes = 0
                k = j - 1
                while k >= 0 and self.source[k] == "\\":
                    backslashes += 1
                    k -= 1
                if backslashes % 2 == 0:
                    if ch == "{":
                        depth += 1
                    else:
                        depth -= 1
                        if depth == 0:
                            return self.source[i + len(keyword) + 1:j]
        return None

    def _colour_table(self):
        plain = []
        table = self._group("\\colortbl")
        if table is not None:
            for entry in table.split(";")[:-1]:
                m = re.search(r"\\red(\d+)\\green(\d+)\\blue(\d+)", entry)
                plain.append(tuple(int(v) for v in m.groups()) if m else None)
        expanded = self._group("\\*\\expandedcolortbl")
        if expanded is not None:
            for i, entry in enumerate(expanded.split(";")[:-1]):
                m = re.search(r"\\cs\w+\\c(\d+)\\c(\d+)\\c(\d+)(?!\\c)", entry)
                if m and i < len(plain):
                    plain[i] = tuple(round(int(v) * 255 / 100000) for v in m.groups())
        return plain

    def _read_body(self):
        src = self.source
        skip_groups = ("\\fonttbl", "\\colortbl", "\\*", "\\stylesheet", "\\info")
        paragraphs = []
        para = {"text": "", "align": "l", "rtl": False, "colours": [], "bold": []}
        state = {"cf": 0, "uc": 1, "b": False}
        stack = []
        pending_skip = 0
        i = 1 if src.startswith("{") else 0

        def emit(ch):
            colour = self.colours[state["cf"]] if 0 < state["cf"] < len(self.colours) else None
            para["text"] += ch
            para["colours"].append(colour)
            para["bold"].append(bool(state["b"]))

        def end_paragraph():
            nonlocal para
            paragraphs.append(para)
            para = {"text": "", "align": para["align"], "rtl": para["rtl"], "colours": [], "bold": []}

        while i < len(src):
            c = src[i]
            if c == "{":
                if any(src.startswith(g, i + 1) for g in skip_groups):
                    depth, j = 0, i
                    while j < len(src):
                        if src[j] == "\\":
                            j += 2
                            continue
                        depth += {"{": 1, "}": -1}.get(src[j], 0)
                        if depth == 0:
                            break
                        j += 1
                    i = j + 1
                    continue
                stack.append(dict(state))
                i += 1
            elif c == "}":
                if stack:
                    state = stack.pop()
                i += 1
            elif c == "\\":
                nxt = src[i + 1] if i + 1 < len(src) else ""
                if nxt == "'":
                    if pending_skip:
                        pending_skip -= 1
                    else:
                        emit(bytes([int(src[i + 2:i + 4], 16)]).decode("cp1252", errors="replace"))
                    i += 4
                elif nxt in "\\{}":
                    emit(nxt)
                    i += 2
                elif nxt in "\n\r":
                    end_paragraph()
                    i += 2
                else:
                    m = re.match(r"\\([a-zA-Z]+)(-?\d+)? ?", src[i:])
                    if not m:
                        i += 2
                        continue
                    word, arg = m.group(1), m.group(2)
                    i += m.end()
                    if word == "par":
                        end_paragraph()
                    elif word == "pard":
                        para["align"], para["rtl"] = "l", False
                    elif word in ("ql", "qr", "qc", "qj"):
                        para["align"] = word[1]
                    elif word == "rtlpar":
                        para["rtl"] = True
                    elif word == "ltrpar":
                        para["rtl"] = False
                    elif word == "cf":
                        state["cf"] = int(arg or 0)
                    elif word == "b":
                        state["b"] = (arg != "0")
                    elif word == "plain":
                        state["b"] = False
                        state["cf"] = 0
                    elif word == "uc":
                        state["uc"] = int(arg or 0)
                    elif word == "u":
                        value = int(arg)
                        emit(chr(value + 65536 if value < 0 else value))
                        pending_skip = state["uc"]
                    elif word == "tab":
                        emit("\t")
            elif c in "\r\n":
                i += 1
            else:
                if pending_skip:
                    pending_skip -= 1
                else:
                    emit(c)
                i += 1
        if para["text"]:
            paragraphs.append(para)
        # Characters outside the Basic Multilingual Plane come as a surrogate pair of \u words.
        for p in paragraphs:
            p["text"] = p["text"].encode("utf-16", "surrogatepass").decode("utf-16")
        return paragraphs


def write_simple_rtf(path, text_lines, bold_first=False):
    """Writes a minimal valid RTF document readable by Cocoa/TextEdit."""
    def esc(s):
        return s.replace("\\", "\\\\").replace("{", "\\{").replace("}", "\\}")
    parts = [r"{\rtf1\ansi\deff0{\fonttbl{\f0 Helvetica;}}\f0\fs24 "]
    for idx, line in enumerate(text_lines):
        if idx > 0:
            parts.append("\\par\n")
        if bold_first and idx == 0:
            parts.append(r"{\b " + esc(line) + "}")
        else:
            parts.append(esc(line))
    parts.append("}\n")
    with open(path, "w", encoding="latin-1") as f:
        f.write("".join(parts))


def check_pdf(path):
    """Validates basic PDF structure without external libraries: header, trailer, >=1 page."""
    if not os.path.exists(path):
        return False, f"no {os.path.basename(path)}"
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 100:
        return False, f"pdf too small ({len(data)} B)"
    if not data.startswith(b"%PDF-"):
        return False, "missing %PDF- header"
    if b"%%EOF" not in data[-256:]:
        return False, "missing %%EOF trailer"
    pages = re.findall(rb"/Type\s*/Page(?!s)\b", data)
    if not pages:
        return False, "no /Type /Page object found"
    return True, f"valid pdf ({len(data)} B, {len(pages)} page(s))"


def point_in_polygon(px, py, polygon):
    """Ray-casting point-in-polygon check (polygon = list of (x, y) tuples)."""
    if len(polygon) < 3:
        return False
    inside = False
    j = len(polygon) - 1
    for i in range(len(polygon)):
        ax, ay = polygon[i]
        bx, by = polygon[j]
        if (ay > py) != (by > py):
            x_int = (bx - ax) * (py - ay) / (by - ay) + ax
            if px < x_int:
                inside = not inside
        j = i
    return inside


def dist_to_segment(px, py, ax, ay, bx, by):
    dx, dy = bx - ax, by - ay
    d2 = dx * dx + dy * dy
    if d2 <= 1e-12:
        return ((px - ax) ** 2 + (py - ay) ** 2) ** 0.5
    t = max(0.0, min(1.0, ((px - ax) * dx + (py - ay) * dy) / d2))
    qx, qy = ax + t * dx, ay + t * dy
    return ((px - qx) ** 2 + (py - qy) ** 2) ** 0.5


def score_canvas_strokes(target_polylines, ink_strokes, tolerance=4.0):
    """Pure-Python equivalent of BenchScoring scene F1 & per-shape coverage."""
    def resample(lines, spacing=2.0):
        pts = []
        for line in lines:
            if not line:
                continue
            pts.append(line[0])
            for (ax, ay), (bx, by) in zip(line, line[1:]):
                seg = ((bx - ax) ** 2 + (by - ay) ** 2) ** 0.5
                if seg <= 0:
                    continue
                n = max(1, int(seg / spacing))
                for k in range(1, n + 1):
                    pts.append((ax + (bx - ax) * k / n, ay + (by - ay) * k / n))
        return pts

    def dist_to_lines(px, py, lines):
        best = 1e9
        for line in lines:
            if len(line) == 1:
                d = ((px - line[0][0]) ** 2 + (py - line[0][1]) ** 2) ** 0.5
                if d < best:
                    best = d
            for (ax, ay), (bx, by) in zip(line, line[1:]):
                d = dist_to_segment(px, py, ax, ay, bx, by)
                if d < best:
                    best = d
        return best

    all_target = [line for shape in target_polylines for line in shape]
    t_pts = resample(all_target)
    i_pts = resample(ink_strokes)
    if not t_pts or not i_pts:
        return {"f1": 0.0, "coverage": 0.0, "precision": 0.0, "min_shape_cov": 0.0}
    cov = sum(1 for x, y in t_pts if dist_to_lines(x, y, ink_strokes) <= tolerance) / len(t_pts)
    prec = sum(1 for x, y in i_pts if dist_to_lines(x, y, all_target) <= tolerance) / len(i_pts)
    f1 = (2 * cov * prec / (cov + prec)) if (cov + prec) > 0 else 0.0
    shape_covs = []
    for shape in target_polylines:
        sp = resample(shape)
        if not sp:
            shape_covs.append(0.0)
        else:
            shape_covs.append(sum(1 for x, y in sp if dist_to_lines(x, y, ink_strokes) <= tolerance) / len(sp))
    return {"f1": f1, "coverage": cov, "precision": prec, "min_shape_cov": min(shape_covs) if shape_covs else 0.0}
