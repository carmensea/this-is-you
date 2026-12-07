"""Word results in a table that continues on a later page, and lines that name a laboratory. Every name here is invented."""
from __future__ import annotations

import tempfile
from datetime import date
from pathlib import Path

import pytest

from this_is_you.extraction.lab_rows import parse_lab_rows
from this_is_you.extraction.runner import Limits, extract

from . import pdfs

TODAY = date(2026, 11, 1)
PAGE_ONE = ["Fictional Family Health Portal", "Collected on Mar 5, 2024 9:12 AM", "Component Results",
            "Component | Value | Reference Range | Flag | Lab", "WBC | 7.2 | 4.0 - 10.0 | | ABC"]
QUAL = [
    "ORGANISM ONE, DNA | Not Detected | Not Detected | — | ABC",
    "ORGANISM TWO, DNA | Not Detected | Not Detected | — | ABC",
    "ORGANISM THREE, DNA | Not Detected | Not Detected | — | XYZ",
    "FICTIONAL VIRUS, DNA | Not Detected | Not Detected | — | ABC",
]
PAGE_TWO = ["Labs - (continued)"] + QUAL
ORGANISATIONS = ["Quest Diagnostics", "Acme Reference Laboratory", "Northside Medical Center", "Example Health Clinic Lab"]


def _pages(*pages):
    return [(n, "\n".join(lines)) for n, lines in enumerate(pages, 1)]


def test_continuation_page_word_rows_are_text_results():
    found = parse_lab_rows(_pages(PAGE_ONE, PAGE_TWO), TODAY)
    words = [r for r in found if r.name != "WBC"]
    assert [r.name for r in words] == ["ORGANISM ONE, DNA", "ORGANISM TWO, DNA", "ORGANISM THREE, DNA", "FICTIONAL VIRUS, DNA"]
    for r in words:
        assert (r.value, r.unit, r.flag, r.page) == ("Not Detected", None, None, 2)
        assert r.reference == "Not Detected"
        assert r.confidence == "low" and any("word rather than a number" in i for i in r.issues)
    assert [r.name for r in found if r.name == "WBC"] == ["WBC"]


def test_continuation_page_in_a_real_pdf():
    with tempfile.TemporaryDirectory() as folder:
        file = Path(folder) / "labs.pdf"
        file.write_bytes(pdfs.text_pdf(PAGE_ONE, PAGE_TWO))
        rows = extract(file, Limits(), TODAY).lab_rows
    assert sorted(r["name"] for r in rows if r["value"] == "Not Detected") == sorted(l.split(" |")[0] for l in QUAL)
    assert {r["name"] for r in rows} == {"WBC", *(l.split(" |")[0] for l in QUAL)}


@pytest.mark.parametrize("name", ORGANISATIONS)
def test_a_laboratory_name_is_never_proposed(name):
    for tail in ([], ["H"], ["Fictional Lab"], ["Normal"], ["3"], ["0-2/HPF0-5/HPF"]):
        lines = PAGE_ONE + [name, *tail]
        assert [r.name for r in parse_lab_rows(_pages(lines), TODAY)] == ["WBC"], (name, tail)
    assert [r.name for r in parse_lab_rows(_pages(PAGE_ONE + [f"{name} | Not Detected | | |"]), TODAY)] == ["WBC"]


def test_ordinary_numeric_row_still_reads():
    (row,) = parse_lab_rows(_pages(["Collected on Mar 5, 2024", "Glucose 92 mg/dL 70-99"]), TODAY)
    assert (row.name, row.value, row.unit, row.reference) == ("Glucose", "92", "mg/dL", "70-99")
