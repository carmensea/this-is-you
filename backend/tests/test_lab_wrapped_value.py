"""A value cell that wraps onto a second line in a drawn table. Every name and word here is invented."""
from __future__ import annotations

from datetime import date

from this_is_you.extraction.lab_rows import parse_lab_rows
from this_is_you.extraction.runner import Limits, extract

from . import pdfs

TODAY = date(2026, 11, 1)
HEAD = ["Fictional Family Health Portal", "Collected on Mar 5, 2024 9:12 AM", "Component Results", "Component | Value | Reference Range | Flag | Lab"]
OTHER = "UA Other   neg   —   —   Lab"
GRAVITY = "UA Gravity   1.005   —   —   Lab"
SALT = "UA Salt   neg   mg/dL   —   Lab"
WRAPPED = "UA Fictional Test   wordone   —   —   Lab"


def rows(*lines):
    return {r.name: r for r in parse_lab_rows([(1, "\n".join(HEAD + list(lines)))], TODAY)}


def test_a_two_word_value_that_wraps_is_one_value():
    found = rows(OTHER, WRAPPED, "                   wordtwo", GRAVITY, SALT)
    row = found["UA Fictional Test"]
    assert row.value == "wordone wordtwo"
    assert row.confidence == "low" and any("word rather than a number" in i for i in row.issues)
    assert "wordtwo" in row.source and "wordone" in row.source
    assert set(found) == {"UA Other", "UA Fictional Test", "UA Gravity", "UA Salt"}


def test_a_value_wrapped_over_three_lines():
    found = rows(WRAPPED, "wordtwo", "wordthree", SALT)
    assert found["UA Fictional Test"].value == "wordone wordtwo wordthree"
    assert found["UA Salt"].value == "neg"


def test_the_row_after_a_wrapped_value_is_not_swallowed():
    found = rows(WRAPPED, "wordtwo", OTHER, SALT)
    assert found["UA Fictional Test"].value == "wordone wordtwo"
    assert (found["UA Other"].value, found["UA Salt"].value) == ("neg", "neg")
    assert len(found) == 3


def test_a_capitalised_name_line_after_a_row_is_not_a_continuation():
    found = rows(WRAPPED, "Another Name", "Glucose 92 mg/dL 70-99")
    assert found["UA Fictional Test"].value == "wordone"
    assert found["Glucose"].value == "92"


def test_a_comment_line_after_a_row_is_left_alone():
    found = rows(WRAPPED, "Comment: fictional note about the sample", "wordtwo")
    assert found["UA Fictional Test"].value == "wordone"
    found = rows(WRAPPED, "Comment:", OTHER)
    assert found["UA Fictional Test"].value == "wordone"
    assert found["UA Other"].value == "neg"


def test_a_lowercase_line_not_under_a_word_row_is_ignored():
    found = rows("Glucose 92 mg/dL 70-99", "wordtwo")
    assert set(found) == {"Glucose"} and found["Glucose"].value == "92"


def test_piped_wrapped_value():
    found = rows("UA Fictional Test | wordone | — | — | ABC", "wordtwo")
    assert found["UA Fictional Test"].value == "wordone wordtwo"


def test_wrapped_value_in_a_real_pdf():
    table = [[(40, "Component"), (200, "Value"), (320, "Reference Range"), (460, "Flag"), (520, "Lab")],
             [(40, "UA Other"), (200, "neg"), (320, "-"), (460, "-"), (520, "Lab")],
             [(40, "UA Fictional Test"), (200, "wordone"), (320, "-"), (460, "-"), (520, "Lab")],
             [(200, "wordtwo")],
             [(40, "UA Salt"), (200, "neg"), (320, "mg/dL"), (460, "-"), (520, "Lab")]]
    import tempfile
    from pathlib import Path
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "report.pdf"
        path.write_bytes(pdfs.columns_pdf(table, ["Collected on Mar 5, 2024 9:12 AM", "Component Results"]))
        found = {r["name"]: r for r in extract(path, Limits(), TODAY).lab_rows}
    assert found["UA Fictional Test"]["value"] == "wordone wordtwo"
    assert found["UA Other"]["value"] == "neg" and found["UA Salt"]["value"] == "neg"


def test_a_numeric_row_with_dash_placeholders_reads():
    row = rows(GRAVITY)["UA Gravity"]
    assert (row.value, row.reference, row.flag, row.unit) == ("1.005", None, None, None)
    row = rows("UA Salt   5   mg/dL   —   Lab")["UA Salt"]
    assert (row.value, row.unit, row.reference, row.flag) == ("5", "mg/dL", None, None)
    row = rows("UA Gravity | 1.005 | — | — | ABC")["UA Gravity"]
    assert row.value == "1.005"


def test_a_numeric_row_with_a_real_reference_and_flag_is_unchanged():
    row = rows("Glucose 92 mg/dL 70-99 H — Lab")["Glucose"]
    assert (row.value, row.unit, row.reference, row.flag) == ("92", "mg/dL", "70-99", "H")


def test_a_numeric_row_right_after_a_wrapped_word_value():
    found = rows(WRAPPED, "wordtwo", GRAVITY, SALT)
    assert found["UA Fictional Test"].value == "wordone wordtwo"
    assert found["UA Gravity"].value == "1.005"
    assert found["UA Salt"].value == "neg"
