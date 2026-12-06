"""Reading scanned pages with local text recognition. Every page here is drawn from invented text, so no real record is involved."""
from __future__ import annotations

import json
import subprocess
import sys
import textwrap
from datetime import date
from pathlib import Path

import pytest
from PIL import Image

from this_is_you.extraction import ocr
from this_is_you.extraction.runner import ExtractionResult, Limits, extract

from . import pdfs
from .conftest import upload
from .test_extraction import TODAY, read

REPORT = pdfs.CBC_VALUE_UNIT_RANGE


def noise_page() -> Image.Image:
    return Image.effect_noise((1275, 1650), 90).convert("L")


def blank_page() -> Image.Image:
    return Image.new("L", (1275, 1650), 255)


@pytest.fixture(scope="module")
def scanned(tmp_path_factory) -> ExtractionResult:
    """Two scanned pages of an invented lab report, read once for the whole module."""
    path = tmp_path_factory.mktemp("scan") / "scan.pdf"
    path.write_bytes(pdfs.scanned_pdf(REPORT, REPORT))
    return extract(path, Limits(), TODAY)


def test_a_scanned_report_is_read_by_ocr(scanned):
    assert scanned.status == "extracted" and scanned.ocr_pages == [1, 2] and scanned.ocr_note is None
    assert scanned.pages_with_text == 0 and scanned.pages_failed == 0
    found = {(r["name"], r["value"], r["unit"], r["page"]) for r in scanned.lab_rows}
    assert ("Hemoglobin", "14.20", "g/dL", 1) in found and ("Platelets", "410", "x10E3/uL", 2) in found
    assert len({r["name"] for r in scanned.lab_rows}) == 7 and len(scanned.lab_rows) == 14
    fields = {p["field"]: p["value"] for p in scanned.proposals}
    assert fields["document_type"] == "lab" and fields["service_date"] == "2024-03-28" and fields["provider"] == "Northwood Diagnostics Laboratory"


def test_everything_read_by_ocr_is_low_confidence_and_says_so(scanned):
    assert scanned.lab_rows and scanned.proposals
    for row in scanned.lab_rows:
        assert row["confidence"] == "low" and row["issues"][0].startswith(ocr.OCR_PREFIX)
    for proposal in scanned.proposals:
        assert proposal["confidence"] == "low" and proposal["reason"].startswith(ocr.OCR_PREFIX)


def test_a_scan_is_not_matched_as_a_duplicate_by_its_text(scanned):
    # Two scans of one page differ in small ways, so text read by OCR never feeds the duplicate check.
    assert scanned.text_sha256 is None


def test_pages_with_a_text_layer_keep_the_text_path(tmp_path):
    from pypdf import PdfReader, PdfWriter
    import io

    writer = PdfWriter()
    for body in (pdfs.text_pdf(pdfs.CBC_VALUE_UNIT_RANGE), pdfs.scanned_pdf(["Fictional Lab", "Lipid Panel", "Collected: 01/05/2022", "LDL Cholesterol 118 mg/dL <100", "Triglycerides 142 mg/dL <150"])):
        for page in PdfReader(io.BytesIO(body)).pages:
            writer.add_page(page)
    out = io.BytesIO()
    writer.write(out)
    result = read(tmp_path, out.getvalue())
    assert result.pages_with_text == 1 and result.ocr_pages == [2]
    by_page = {}
    for row in result.lab_rows:
        by_page.setdefault(row["page"], []).append(row)
    assert {r["confidence"] for r in by_page[1]} - {"low"} and all(not r["issues"] or not r["issues"][0].startswith(ocr.OCR_PREFIX) for r in by_page[1])
    assert by_page[2] and all(r["confidence"] == "low" and r["issues"][0].startswith(ocr.OCR_PREFIX) for r in by_page[2])
    assert result.text_sha256 is None or len(result.text_sha256) == 64


def test_ocr_opens_no_sockets(tmp_path):
    """Runs the reading with an audit hook that records every socket event. There must be none, before or after the block."""
    pdf = tmp_path / "scan.pdf"
    pdf.write_bytes(pdfs.scanned_pdf(REPORT))
    script = tmp_path / "check.py"
    script.write_text(textwrap.dedent("""
        import json, sys
        events = []
        sys.addaudithook(lambda name, args: events.append(name) if name.startswith(("socket.", "ssl.")) else None)
        from datetime import date
        from this_is_you.extraction import ocr, worker
        ocr.limit_threads()
        import ssl
        events.clear()  # Importing ssl is not a socket.
        worker.forbid_network()
        result = worker.read_pdf(sys.stdin.buffer, {"max_pages": 5, "max_chars": 100000, "ocr_pages": 2, "ocr_dpi": 150, "ocr_seconds": 100, "ocr_cpu_seconds": 100}, date(2026, 11, 1))
        print(json.dumps({"events": events, "status": result["status"], "rows": len(result["lab_rows"])}))
    """))
    done = subprocess.run([sys.executable, "-I", str(script)], stdin=pdf.open("rb"), capture_output=True, text=True, env={}, timeout=120)
    assert done.returncode == 0, done.stderr[-500:]
    answer = json.loads(done.stdout.strip().splitlines()[-1])
    assert answer["status"] == "extracted" and answer["rows"] == 7
    assert answer["events"] == []


def test_the_models_are_part_of_the_install_so_nothing_is_fetched():
    import rapidocr

    folder = Path(rapidocr.__file__).parent / "models"
    assert len(list(folder.glob("*.onnx"))) >= 3


@pytest.mark.parametrize("pages", [[blank_page()], [noise_page()], [blank_page(), noise_page()]], ids=["blank", "noise", "both"])
def test_blank_or_garbage_scans_are_not_read_and_say_why(tmp_path, pages):
    result = read(tmp_path, pdfs.scanned_pdf(*pages))
    assert result.status == "image_only"
    assert result.lab_rows == [] and result.proposals == [] and result.patient is None and result.ocr_pages == []
    assert result.ocr_note


def test_text_that_is_not_a_report_is_not_taken_for_one(tmp_path):
    result = read(tmp_path, pdfs.scanned_pdf(["zzzz qqqq xxxx wwww vvvv", "kkkk jjjj hhhh gggg ffff", "mmmm nnnn bbbb cccc dddd"]))
    assert result.status == "image_only" and not result.lab_rows and not result.proposals


def test_a_scan_that_cannot_be_read_leaves_the_original_stored_and_marked_not_read(client):
    body = pdfs.scanned_pdf(blank_page(), noise_page())
    response = upload(client, body, "scan.pdf")
    assert response.status_code in (200, 201), response.text
    client.app.state.extraction.wait_idle()
    document = client.get(f"/api/documents/{response.json()['document']['id']}").json()
    assert document["extraction_status"] == "image_only" and document["pages_ocr"] == 0 and document["ocr_note"]
    assert client.get(document["content_url"]).content == body
    assert client.get("/api/observations").json()["observations"] == []


def test_ocr_results_reach_the_same_review_workflow_as_low_confidence_rows_to_check_one_by_one(client):
    body = pdfs.scanned_pdf(REPORT)
    response = upload(client, body, "scan.pdf")
    client.app.state.extraction.wait_idle()
    document = client.get(f"/api/documents/{response.json()['document']['id']}").json()
    assert document["extraction_status"] == "extracted" and document["pages_ocr"] == 1 and document["pages_with_text"] == 0
    found = client.get("/api/observations").json()["observations"]
    assert len(found) == 7
    for o in found:
        assert o["verification_status"] == "proposed" and o["confidence"] == "low"
        assert o["issues"][0].startswith(ocr.OCR_PREFIX)
        assert not o["group_eligible"] and o["source_page"] == 1 and o["source_text"]
    assert client.get(document["content_url"]).content == body


def test_pages_past_the_ocr_page_limit_are_left_unread_and_the_reading_is_partial(tmp_path):
    result = read(tmp_path, pdfs.scanned_pdf(REPORT, REPORT, REPORT), Limits(ocr_pages=2))
    assert result.status == "partial" and result.ocr_pages == [1, 2] and result.pages_failed == 1
    assert "first 2 of 3" in (result.ocr_note or "")
    assert {r["page"] for r in result.lab_rows} == {1, 2}


def test_ocr_can_be_turned_off(tmp_path):
    result = read(tmp_path, pdfs.scanned_pdf(REPORT), Limits(ocr_pages=0))
    assert result.status == "image_only" and result.lab_rows == [] and "turned off" in (result.ocr_note or "")


def test_the_time_allowance_for_scanned_pages_ends_the_reading_with_a_reason(tmp_path):
    result = read(tmp_path, pdfs.scanned_pdf(REPORT, REPORT, REPORT), Limits(ocr_seconds=1))
    assert result.status in ("image_only", "partial") and len(result.ocr_pages) < 3
    assert "time" in (result.ocr_note or "")


def test_the_processor_allowance_for_scanned_pages_ends_the_reading_with_a_reason(tmp_path):
    result = read(tmp_path, pdfs.scanned_pdf(REPORT, REPORT, REPORT), Limits(ocr_cpu_seconds=1))
    assert result.status in ("image_only", "partial") and len(result.ocr_pages) < 3
    assert "time" in (result.ocr_note or "")


def test_the_memory_limit_stops_recognition_but_keeps_what_the_text_layer_gave(tmp_path):
    from pypdf import PdfReader, PdfWriter
    import io

    writer = PdfWriter()
    for body in (pdfs.text_pdf(pdfs.CBC_VALUE_UNIT_RANGE), pdfs.scanned_pdf(REPORT)):
        for page in PdfReader(io.BytesIO(body)).pages:
            writer.add_page(page)
    out = io.BytesIO()
    writer.write(out)
    result = read(tmp_path, out.getvalue(), Limits(memory_bytes=170 * 1024 * 1024))
    assert result.status == "partial" and result.ocr_pages == [] and "memory" in (result.ocr_note or "")
    assert result.lab_rows and all(r["page"] == 1 for r in result.lab_rows)


def test_a_scanned_only_file_stopped_by_the_memory_limit_is_not_read_and_says_so(tmp_path):
    result = read(tmp_path, pdfs.scanned_pdf(REPORT), Limits(memory_bytes=170 * 1024 * 1024))
    assert result.status in ("image_only", "too_complex") and result.lab_rows == []
    assert result.status == "too_complex" or "memory" in (result.ocr_note or "")


def test_a_page_is_never_drawn_larger_than_the_limits():
    assert ocr.render_scale(612, 792, 150) == pytest.approx(150 / 72)
    assert ocr.render_scale(612, 792, 1200) == pytest.approx(200 / 72)  # The dpi is capped.
    scale = ocr.render_scale(20_000, 20_000, 150)  # A page that claims to be 278 inches square.
    assert 20_000 * scale <= ocr.MAX_SIDE_PIXELS + 1 and (20_000 * scale) ** 2 <= ocr.MAX_PIXELS + 1
    with pytest.raises(ValueError):
        ocr.render_scale(0, 792, 150)


def test_boxes_on_one_row_are_read_as_one_line_left_to_right():
    box = lambda x, y: [[x, y], [x + 80, y], [x + 80, y + 20], [x, y + 20]]  # noqa: E731
    lines, score = ocr.lines_from([box(300, 102), box(10, 100), box(10, 160)], ["14.2", "Hemoglobin", "Sodium"], [0.9, 1.0, 0.8])
    assert lines == ["Hemoglobin  14.2", "Sodium"] and score == pytest.approx(0.9)


def test_the_reader_service_takes_the_scan_limits_and_nothing_else(tmp_path):
    from this_is_you.extraction import reader_service

    limits = Limits().worker_limits()
    assert set(limits) == reader_service._LIMIT_KEYS | reader_service._OCR_KEYS
    assert all(type(v) is int for v in limits.values())
    assert set(Limits(ocr_pages=0).worker_limits()) == reader_service._LIMIT_KEYS


def test_a_huge_page_is_never_drawn_past_the_pixel_limits():
    for size in (100_000, 10_000_000):
        scale = ocr.render_scale(size, size, 150)
        assert size * scale <= ocr.MAX_SIDE_PIXELS + 1 and (size * scale) ** 2 <= ocr.MAX_PIXELS + 1
    with pytest.raises(ocr.PageTooLarge):
        ocr.render_scale(1e9, 10, 150)  # Would be under one pixel tall.


def test_a_page_too_large_to_draw_is_left_unread_with_a_reason_and_the_original_kept(tmp_path):
    import io
    from pypdf import PdfReader, PdfWriter

    writer = PdfWriter()
    for page in PdfReader(io.BytesIO(pdfs.scanned_pdf(REPORT))).pages:
        page.mediabox.upper_right = (14_000_000, 10)
        writer.add_page(page)
    out = io.BytesIO()
    writer.write(out)
    result = read(tmp_path, out.getvalue())
    assert result.status == "image_only" and result.ocr_pages == [] and "too large" in (result.ocr_note or "")


def test_unusable_ocr_on_one_page_keeps_the_text_layer_summary(tmp_path):
    import io
    from pypdf import PdfReader, PdfWriter

    writer = PdfWriter()
    for body in (pdfs.text_pdf(["A plain note about parking and the weather, with no medical report in it at all.", "It goes on for a while about the garden, the bus timetable and what to cook on Sunday evening."]), pdfs.scanned_pdf(["zzzz qqqq xxxx wwww vvvv", "kkkk jjjj hhhh gggg ffff", "mmmm nnnn bbbb cccc dddd"])):
        for page in PdfReader(io.BytesIO(body)).pages:
            writer.add_page(page)
    out = io.BytesIO()
    writer.write(out)
    result = read(tmp_path, out.getvalue())
    assert result.pages_with_text == 1 and result.ocr_pages == [] and result.status == "partial"
    assert result.text_sha256 and len(result.text_sha256) == 64
    assert result.ocr_note


@pytest.mark.parametrize("make", [pdfs.form_scan_pdf, pdfs.inline_scan_pdf], ids=["image_in_form_xobject", "inline_image"])
def test_a_scan_whose_picture_is_not_a_top_level_image_is_read_by_ocr(tmp_path, make):
    result = read(tmp_path, make(REPORT))
    assert result.ocr_pages == [1] and result.lab_rows and result.status != "image_only"


@pytest.mark.parametrize("make", [pdfs.form_scan_pdf, pdfs.inline_scan_pdf], ids=["image_in_form_xobject", "inline_image"])
def test_a_scan_carrying_a_short_text_label_is_still_read_by_ocr(tmp_path, make):
    body = make(REPORT, label="Page 1")
    assert "Page 1" in __import__("pypdf").PdfReader(__import__("io").BytesIO(body)).pages[0].extract_text()
    result = read(tmp_path, body)
    assert result.ocr_pages == [1] and result.lab_rows and result.status != "image_only"


def test_a_page_with_real_text_is_never_sent_to_ocr(tmp_path, monkeypatch):
    calls = []
    monkeypatch.setattr(ocr.Recognizer, "_load", lambda self: calls.append(1))
    assert read(tmp_path, pdfs.text_pdf(REPORT)).ocr_pages == []
    assert calls == []


def test_a_page_with_only_a_short_label_and_no_picture_yields_nothing_from_ocr(tmp_path):
    assert read(tmp_path, pdfs.text_pdf(["Page 1"])).ocr_pages == []


def test_an_empty_or_blank_page_never_starts_recognition(tmp_path, monkeypatch):
    calls = []
    monkeypatch.setattr(ocr.Recognizer, "_load", lambda self: calls.append(1))
    assert read(tmp_path, pdfs.scanned_pdf(blank_page())).ocr_pages == []
    assert read(tmp_path, pdfs.text_pdf([])).status == "no_text"
    assert calls == []
