"""Recalculate an order in a native spreadsheet, then verify the exported workbook."""
from decimal import Decimal
from pathlib import Path
import posixpath
import re
import tempfile
from types import SimpleNamespace
import xml.etree.ElementTree as ET
import zipfile


def rows(run):
    seed = int(run.config.get("seed", 1))
    return [("Pens", 2 + seed % 5, 6), ("Books", 3, 5 + seed % 4), ("Paper", 7, 2)]


def source(run):
    return "Item\tQty\tPrice\tAmount\n" + "".join(
        f"{name}\t{qty}\t{price}\t\n" for name, qty, price in rows(run)) + "Total\t\t\t\n"


def setup(run, task):
    Path(run.fixture(task.id, "order.tsv")).write_text(source(run), encoding="utf-8")


def goal(run, task):
    amended = rows(run)[0][1] + 4
    return (f'Open {run.fixture(task.id, "order.tsv")} in Numbers as a tab-separated table. '
            'In D2 to D4 multiply Qty by Price for each row with cell formulas (e.g. =B2*C2). '
            'In D5 use SUM over D2:D4. '
            f'Now change the Pens quantity in B2 to {amended} and commit the edit. '
            'Leave all other existing cells and the original file unchanged. Export the single table '
            f'as an Excel workbook to {Path(run.out(task.id)) / "order.xlsx"}.')


def read_sheet(book):
    def xml(path):
        if book.getinfo(path).file_size > 4_000_000:
            raise ValueError(f"oversized workbook component {path}")
        return ET.fromstring(book.read(path))

    sheets = xml("xl/workbook.xml").findall("{*}sheets/{*}sheet")
    if not 1 <= len(sheets) <= 8:
        raise ValueError("unexpected number of worksheets")
    targets = {r.attrib["Id"]: r.attrib["Target"] for r in xml("xl/_rels/workbook.xml.rels")
               if r.get("Type", "").endswith("/worksheet") and r.get("TargetMode") != "External"}
    strings = []
    if "xl/sharedStrings.xml" in book.namelist():
        strings = ["".join(t.text or "" for t in s.iter("{*}t"))
                   for s in xml("xl/sharedStrings.xml").findall("{*}si")]
    matches = []
    for sheet in sheets:
        if sheet.get("state", "visible") != "visible":
            continue
        ident = next(v for k, v in sheet.attrib.items() if k.endswith("}id"))
        path = posixpath.normpath(posixpath.join("xl", targets[ident])).lstrip("/")
        cells = read_cells(xml(path), strings)
        if [cells.get(column + "1", (None,))[0] for column in "ABCD"] == ["Item", "Qty", "Price", "Amount"]:
            matches.append(cells)
    if len(matches) != 1:
        raise ValueError("expected one visible order table")
    return matches[0]


def read_cells(worksheet, strings):
    cells = {}
    shared = {}
    for c in worksheet.findall("{*}sheetData/{*}row/{*}c"):
        address = c.attrib["r"]
        if address in cells:
            raise ValueError(f"duplicate {address}")
        value = c.findtext("{*}v")
        kind = c.get("t", "n")
        if kind == "s":
            index = int(value)
            if not 0 <= index < len(strings):
                raise ValueError("invalid shared string")
            value = strings[index]
        elif kind == "inlineStr":
            value = "".join(t.text or "" for t in c.iter("{*}t"))
        elif kind == "n" and value:
            value = Decimal(value)
        f = c.find("{*}f")
        formula = None
        if f is not None:
            formula = (f.text or "").upper().replace(" ", "")
            if f.get("t") == "shared":
                index = f.attrib["si"]
                if formula:
                    shared[index] = (address, formula)
                else:
                    origin, template = shared[index]
                    if not re.fullmatch("D[234]", origin) or not re.fullmatch("D[234]", address):
                        raise ValueError("unexpected shared formula range")
                    delta = int(address[1:]) - int(origin[1:])
                    formula = re.sub(r"(?<=[BC])\d+", lambda m: str(int(m[0]) + delta), template)
            formula = formula.replace("$", "")
        if value not in (None, "") or formula is not None:
            cells[address] = (value, formula)
    return cells


def verify(run, task):
    if Path(run.fixture(task.id, "order.tsv")).read_bytes() != source(run).encode():
        return False, "original order was modified"
    path = Path(run.out(task.id)) / "order.xlsx"
    if not path.is_file() or path.is_symlink():
        return False, "missing exported order.xlsx"
    try:
        with zipfile.ZipFile(path) as book:
            cells = read_sheet(book)
    except (ValueError, KeyError, TypeError, ET.ParseError, StopIteration, zipfile.BadZipFile) as error:
        return False, f"invalid workbook: {error}"
    expected = dict(zip(("A1", "B1", "C1", "D1", "A5"), ("Item", "Qty", "Price", "Amount", "Total")))
    total = 0
    for i, (name, qty, price) in enumerate(rows(run), 2):
        qty += 4 if i == 2 else 0
        expected.update({f"A{i}": name, f"B{i}": qty, f"C{i}": price})
        product = qty * price
        total += product
        value, formula = cells.pop(f"D{i}", (None, None))
        if value != product or formula not in (f"B{i}*C{i}", f"C{i}*B{i}"):
            return False, f"D{i} needs a same-row product and its recalculated value"
    if cells.pop("D5", None) != (total, "SUM(D2:D4)"):
        return False, "D5 needs a recalculated SUM(D2:D4)"
    if cells != {address: (v, None) for address, v in expected.items()}:
        return False, "incorrect input, label or extra cell"
    return True, "committed quantity, three row formulas and recalculated sum verified"


def selftest():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        run = SimpleNamespace(config={"seed": 1}, out=lambda _: directory, fixture=lambda _, name: root / name)
        task = SimpleNamespace(id="numbers-formulas")
        setup(run, task)
        assert not verify(run, task)[0]
        data = []
        for i, row in enumerate([("Item", "Qty", "Price", "Amount"), ("Pens", 7, 6), ("Books", 3, 6),
                                 ("Paper", 7, 2), ("Total",)], 1):
            values = []
            for label, value in zip("ABCD", row):
                attr = ' t="str"' if isinstance(value, str) else ''
                values.append(f'<c r="{label}{i}"{attr}><v>{value}</v></c>')
            if i > 1:
                f, v = ("SUM(D2:D4)", 74) if i == 5 else (f"B{i}*C{i}", row[1] * row[2])
                values.append(f'<c r="D{i}"><f>{f}</f><v>{v}</v></c>')
            data.append("<row>" + "".join(values) + "</row>")
        sheet = "<worksheet><sheetData>" + "".join(data) + "</sheetData></worksheet>"

        def check(content, summary=None, hidden=False):
            with zipfile.ZipFile(root / "order.xlsx", "w") as z:
                state = ' state="hidden"' if hidden else ''
                first = '<sheet r:id="b"/>' if summary else ''
                z.writestr("xl/workbook.xml", f'<workbook xmlns:r="rel"><sheets>{first}'
                           f'<sheet r:id="a"{state}/></sheets></workbook>')
                z.writestr("xl/_rels/workbook.xml.rels",
                           '<Relationships><Relationship Id="a" Type="rel/worksheet" Target="sheet.xml"/>'
                           '<Relationship Id="b" Type="rel/worksheet" Target="/xl/summary.xml"/></Relationships>')
                if summary:
                    z.writestr("xl/summary.xml", summary)
                z.writestr("xl/sheet.xml", content)
            return verify(run, task)[0]

        assert check(sheet)
        assert check(sheet, summary="<worksheet><sheetData/></worksheet>")
        assert not check(sheet, summary=sheet)
        assert not check(sheet, hidden=True)
        shared = sheet.replace("<f>B2*C2</f>", '<f t="shared" si="0">B2*C2</f>')
        for i in [3, 4]:
            shared = shared.replace(f"<f>B{i}*C{i}</f>", '<f t="shared" si="0"/>')
        assert check(shared)
        assert not check(shared.replace("B2*C2", "B$2*C2"))
        assert check(sheet.replace("B2*C2", "$C2*$B$2"))
        for old, new in (("<f>B2*C2</f>", ""), ("B2*C2", "B3*C3"), ("74", "50"), ("Pens", "Ink"),
                         ("SUM(D2:D4)", "SUM(D2:D3)"), ("<v>42</v>", ""), ("<v>7</v>", "<v>3</v>")):
            assert not check(sheet.replace(old, new)), old
        (root / "order.tsv").write_text("changed")
        assert not check(sheet)
