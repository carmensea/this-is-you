"""Value and Reference Range columns that hold ranges and "< OR = N" limits. Every name and number here is invented.

A row such as "11-20 < OR = 5 /HPF" once came out with the limit as the result and the range as the reference.
"""
from __future__ import annotations

from datetime import date

import pytest

from this_is_you.extraction.lab_rows import column_order, parse_lab_rows
from this_is_you.extraction.runner import Limits, extract

from . import pdfs

TODAY = date(2026, 11, 1)
HEAD = ["Fictional Family Health Portal", "Urinalysis Panel", "Collected on Mar 5, 2024 9:12 AM", "Component Results"]
HEADER = "Component | Value | Reference Range | Flag | Lab"

ONE_LINE = HEAD + [HEADER,
    "Leukocyte Count, Urine | 11-20 | < OR = 5 /HPF | A ▲ | Fictional Lab",
    "Erythrocyte Count, Urine 0-1 < OR = 2 /HPF Fictional Lab",
    "Casts, Urine 3 0-5 /HPF Fictional Lab",
    "WBC 7.2 4.0 - 10.0 x10E3/uL Fictional Lab",
]
CELLS = HEAD + ["Component", "Value", "Reference Range", "Flag", "Lab",
    "Leukocyte Count, Urine", "11-20 /HPF", "< OR = 5 /HPF", "A", "Fictional Lab",
    "Erythrocyte Count, Urine", "0-1 /HPF", "< OR = 2 /HPF", "Fictional Lab",
    "Casts, Urine", "3 /HPF", "0-5 /HPF", "Fictional Lab",
]


def rows(lines):
    return {r.name: r for r in parse_lab_rows([(1, "\n".join(lines))], TODAY)}


@pytest.mark.parametrize("lines", [ONE_LINE, CELLS], ids=["one_line", "cells"])
def test_value_range_and_limit_are_not_swapped(lines):
    found = rows(lines)
    wbc, rbc, casts = found["Leukocyte Count, Urine"], found["Erythrocyte Count, Urine"], found["Casts, Urine"]
    assert (wbc.value, wbc.unit, wbc.reference, wbc.flag) == ("11-20", "/HPF", "<=5", "A")
    assert (rbc.value, rbc.reference, rbc.flag) == ("0-1", "<=2", None)
    assert (casts.value, casts.reference, casts.flag) == ("3", "0-5", None)
    assert any("range rather than one number" in i for i in wbc.issues)


def test_an_ordinary_numeric_row_is_unchanged():
    found = rows(ONE_LINE)["WBC"]
    assert (found.value, found.unit, found.reference, found.flag, found.confidence, found.issues) == ("7.2", "x10E3/uL", "4.0-10.0", None, "high", [])


def test_flag_stays_on_the_flagged_row_only():
    assert [r.name for r in rows(ONE_LINE).values() if r.flag] == ["Leukocyte Count, Urine"]


@pytest.mark.parametrize("wording", ["< OR = 5", "<OR=5", "<= 5", "<=5", "< = 5"])
def test_limit_wording_is_recognized_spaced_or_not(wording):
    found = rows(HEAD + [HEADER, f"Leukocyte Count, Urine 11-20 {wording} /HPF"])["Leukocyte Count, Urine"]
    assert (found.value, found.reference) == ("11-20", "<=5")


def test_greater_than_or_equal_limit_is_a_reference_too():
    found = rows(HEAD + [HEADER, "Casts, Urine 1-2 > OR = 1 /HPF"])["Casts, Urine"]
    assert (found.value, found.reference) == ("1-2", ">=1")


def test_a_header_with_the_reference_first_is_followed():
    lines = HEAD + ["Component | Reference Range | Value | Flag", "Leukocyte Count, Urine < OR = 5 /HPF 11-20 /HPF A", "Casts, Urine 0-5 /HPF 3 /HPF"]
    assert column_order(lines[4]) == "range_first"
    found = rows(lines)
    assert (found["Leukocyte Count, Urine"].value, found["Leukocyte Count, Urine"].reference, found["Leukocyte Count, Urine"].flag) == ("11-20", "<=5", "A")
    assert (found["Casts, Urine"].value, found["Casts, Urine"].reference) == ("3", "0-5")


def test_a_comparator_limit_is_never_the_value_when_the_wording_says_reference():
    for lines in (ONE_LINE, CELLS):
        assert not any(r.value.startswith(("<", ">")) for r in rows(lines).values())


def test_no_heading_and_no_wording_is_kept_but_flagged_for_review():
    found = rows(["Fictional Family Health Portal", "Collected on Mar 5, 2024", "Casts, Urine 11-20 <5 /HPF"])["Casts, Urine"]
    assert found.confidence == "low"
    assert any("could not be told apart" in i and "original" in i for i in found.issues)


def test_the_wording_alone_decides_without_a_heading():
    found = rows(["Fictional Family Health Portal", "Collected on Mar 5, 2024", "Casts, Urine 11-20 < OR = 5 /HPF"])["Casts, Urine"]
    assert (found.value, found.reference) == ("11-20", "<=5")
    assert not any("could not be told apart" in i for i in found.issues)


def test_in_a_real_pdf(tmp_path):
    path = tmp_path / "report.pdf"
    path.write_bytes(pdfs.text_pdf(ONE_LINE))
    found = {r["name"]: r for r in extract(path, Limits(), TODAY).lab_rows}
    assert (found["Leukocyte Count, Urine"]["value"], found["Leukocyte Count, Urine"]["reference"], found["Leukocyte Count, Urine"]["flag"]) == ("11-20", "<=5", "A")
    assert (found["Casts, Urine"]["value"], found["Casts, Urine"]["reference"]) == ("3", "0-5")


def test_drawn_columns_in_a_real_pdf(tmp_path):
    table = [[(40, "Component"), (200, "Value"), (320, "Reference Range"), (460, "Flag"), (520, "Lab")],
             [(40, "Leukocyte Count, Urine"), (200, "11-20 /HPF"), (320, "< OR = 5 /HPF"), (460, "A"), (520, "Fictional Lab")]]
    path = tmp_path / "report.pdf"
    path.write_bytes(pdfs.columns_pdf(table, ["Urinalysis Panel", "Collected on Mar 5, 2024 9:12 AM", "Component Results"]))
    found = {r["name"]: r for r in extract(path, Limits(), TODAY).lab_rows}
    row = found["Leukocyte Count, Urine"]
    assert (row["value"], row["reference"], row["flag"]) == ("11-20", "<=5", "A")
