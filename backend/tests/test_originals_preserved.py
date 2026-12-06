"""Originals survive every way reading can fail: same bytes, same hash, downloadable, and listed as not read with a reason."""
from __future__ import annotations

import hashlib
import textwrap

import pytest
from sqlalchemy import select

from this_is_you import metadata
from this_is_you.extraction import runner
from this_is_you.models import Document

from . import pdfs
from .conftest import client_for, make_pdf, upload
from .test_import_recovery import killed_at, documents
from .test_imports import listing, report, send, start, summary


def sha(body: bytes) -> str:
    return hashlib.sha256(body).hexdigest()


def assert_kept(client, data_dir, body: bytes, status: str | tuple[str, ...], unread: bool = True) -> dict:
    """The one document is stored byte for byte, downloadable both ways, and says plainly that it was not read."""
    client.app.state.extraction.wait_idle()
    shown = documents(client)
    assert len(shown) == 1
    document = shown[0]
    assert document["sha256"] == sha(body) and document["byte_size"] == len(body)
    assert document["extraction_status"] in ((status,) if isinstance(status, str) else status)
    if unread:
        assert document["extraction_status"] != "extracted"
        assert document["metadata"]["service_date"]["proposal"] is None
    stored = [p for p in (data_dir / "originals").rglob("*") if p.is_file()]
    assert [p.read_bytes() for p in stored] == [body]
    for query in ("", "?download=true"):
        served = client.get(f"/api/documents/{document['id']}/content{query}")
        assert served.status_code == 200 and served.content == body
        assert "default-src 'none'" in served.headers["content-security-policy"]
    assert client.get(f"/api/documents/{document['id']}").json()["sha256"] == sha(body)
    return document


# ---- Damaged or unreadable PDFs

DAMAGED = {
    "garbage inside a PDF frame": b"%PDF-1.4\nthis is not really a pdf\n%%EOF\n",
    "binary noise inside a PDF frame": b"%PDF-1.4\n" + bytes(range(256)) * 50 + b"\n%%EOF",
    "missing page tree": b"%PDF-1.7\n1 0 obj\n<< /Type /Catalog /Pages 99 0 R >>\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF",
    "cut in the middle, end marker present": pdfs.text_pdf(pdfs.LAB_REPORT)[:300] + b"\n%%EOF\n",
    "a text file named .pdf with PDF markers": b"%PDF-1.4 just some notes I typed\nmore notes\n%%EOF",
}


@pytest.mark.parametrize("name", list(DAMAGED))
def test_a_damaged_pdf_is_kept_and_shown_as_not_read(client, data_dir, name):
    body = DAMAGED[name]
    assert upload(client, body, "damaged.pdf").status_code == 201
    document = assert_kept(client, data_dir, body, ("failed", "no_text"))
    assert document["original_filename"] == "damaged.pdf"


def test_an_encrypted_pdf_is_kept_and_shown_as_not_read(client, data_dir):
    body = pdfs.encrypted_pdf(pdfs.LAB_REPORT)
    upload(client, body, "locked.pdf")
    assert_kept(client, data_dir, body, "encrypted")


def test_a_scanned_image_only_pdf_is_kept_and_shown_as_not_read(client, data_dir):
    body = pdfs.image_only_pdf(2)
    upload(client, body, "scan.pdf")
    assert_kept(client, data_dir, body, "image_only")


def test_a_pdf_that_cannot_be_decompressed_safely_is_kept(client, data_dir):
    body = pdfs.decompression_bomb_pdf(300)
    upload(client, body, "bomb.pdf")
    assert_kept(client, data_dir, body, ("failed", "too_complex", "no_text", "partial"))


# ---- The reader failing, rather than the file

def _script(tmp_path, source: str) -> list[str]:
    import sys

    path = tmp_path / "reader.py"
    path.write_text(textwrap.dedent(source))
    return [sys.executable, str(path)]


def _reader_that(monkeypatch, command: list[str], wall: float = 20):
    """The real subprocess runner and result handling, with only the program it starts replaced."""
    def extract(path, limits):
        with path.open("rb") as document:
            return runner.run_command(command, wall, document)

    monkeypatch.setattr(metadata, "extract", extract)


@pytest.mark.parametrize("mode, status", [
    ("crash", "failed"),
    ("hang", "too_complex"),
    ("memory", "too_complex"),
    ("garbage_output", "failed"),
])
def test_a_reader_that_crashes_hangs_or_runs_out_of_memory_leaves_the_original_alone(client, data_dir, tmp_path, monkeypatch, mode, status):
    programs = {
        "crash": "import sys\nsys.stderr.write('SECRET')\nraise SystemExit(3)",
        "hang": "import time\nwhile True: time.sleep(1)",
        "memory": "import sys\nfrom this_is_you.extraction.worker import EXIT_MEMORY\nraise SystemExit(EXIT_MEMORY)",
        "garbage_output": "print('not json')",
    }
    _reader_that(monkeypatch, _script(tmp_path, programs[mode]), wall=0.5 if mode == "hang" else 20)
    body = pdfs.text_pdf(pdfs.LAB_REPORT)
    upload(client, body, "good file.pdf")
    document = assert_kept(client, data_dir, body, status)
    assert document["extraction_status"] == status


def test_a_reader_that_really_runs_out_of_memory_leaves_the_original_alone(client, data_dir, tmp_path, monkeypatch):
    command = _script(tmp_path, """
        import json, sys
        from this_is_you.extraction import worker

        def hostile(source, limits, today):
            blocks = [bytearray(b"x" * (10 * 1024 ** 2)) for _ in range(3 * limits["memory_bytes"] // (10 * 1024 ** 2))]
            return {"status": "extracted", "proposals": [], "lab_rows": []}

        worker.read_pdf = hostile
        sys.argv = ["worker", json.dumps({"cpu_seconds": 20, "memory_bytes": 200 * 1024 ** 2, "max_pages": 10, "max_chars": 1000}), "2026-11-01"]
        worker.main()
    """)
    _reader_that(monkeypatch, command)
    body = pdfs.text_pdf(pdfs.LAB_REPORT)
    upload(client, body, "big.pdf")
    assert_kept(client, data_dir, body, "too_complex")


def test_an_unreachable_reader_leaves_the_original_waiting_then_it_is_read(client, data_dir, monkeypatch):
    import time

    import this_is_you.main as main

    monkeypatch.setattr(main, "READER_RETRY_SECONDS", 0.05)
    real, calls = metadata.extract, []

    def unreachable_twice(path, limits):
        calls.append(1)
        if len(calls) <= 2:
            raise runner.ReaderUnavailable
        return real(path, limits)

    monkeypatch.setattr(metadata, "extract", unreachable_twice)
    body = pdfs.text_pdf(pdfs.LAB_REPORT)
    upload(client, body, "waiting.pdf")
    time.sleep(0.02)
    while len(calls) < 2:
        time.sleep(0.01)
    first = documents(client)[0]
    assert first["sha256"] == sha(body) and first["extraction_status"] in ("pending", "running", "extracted")
    assert client.get(f"/api/documents/{first['id']}/content").content == body  # Waiting never hides the original.
    for _ in range(200):
        if documents(client)[0]["extraction_status"] == "extracted":
            break
        time.sleep(0.05)
    assert documents(client)[0]["extraction_status"] == "extracted" and len(calls) == 3


def test_a_reader_that_fails_unexpectedly_leaves_the_original_alone(client, data_dir, monkeypatch):
    def broken(path, limits):
        raise RuntimeError("the reader fell over")

    monkeypatch.setattr(metadata, "extract", broken)
    body = pdfs.text_pdf(pdfs.LAB_REPORT)
    upload(client, body, "a.pdf")
    document = assert_kept(client, data_dir, body, ("running", "pending"))
    assert document["extraction_status"] in ("running", "pending")


def test_reading_again_after_a_failure_never_touches_the_original(client, data_dir, tmp_path, monkeypatch):
    _reader_that(monkeypatch, _script(tmp_path, "raise SystemExit(3)"))
    body = pdfs.text_pdf(pdfs.LAB_REPORT)
    upload(client, body, "a.pdf")
    assert_kept(client, data_dir, body, "failed")
    monkeypatch.undo()
    document_id = documents(client)[0]["id"]
    client.post(f"/api/documents/{document_id}/extract", headers={"x-this-is-you-client": "1"})
    assert_kept(client, data_dir, body, "extracted", unread=False)


# ---- Files that are not PDFs at all

def test_a_non_pdf_with_a_pdf_name_is_refused_with_a_reason_and_nothing_is_stored(client, data_dir):
    for body in (b"just some words", b"<html><body>hello</body></html>", b"\x89PNG\r\n\x1a\n" + b"\0" * 100):
        answer = upload(client, body, "report.pdf")
        assert answer.status_code == 415
        assert "not a readable PDF" in answer.text and "Nothing was stored" in answer.text
    assert documents(client) == []
    assert not [p for p in (data_dir / "originals").rglob("*") if p.is_file()]
    assert not list((data_dir / "incoming").iterdir())


def test_a_pdf_cut_before_its_end_is_kept_and_shown_as_not_read(client, data_dir):
    """A truncated download that still starts as a PDF is the person's original: it is kept, never refused."""
    cut = pdfs.text_pdf(pdfs.LAB_REPORT)[:200]
    assert upload(client, cut, "cut.pdf").status_code == 201
    assert_kept(client, data_dir, cut, ("failed", "no_text"))


def test_a_pdf_cut_before_its_end_is_kept_in_a_batch_too(client, data_dir):
    cut = pdfs.text_pdf(pdfs.LAB_REPORT)[:200]
    batch = start(client)
    item = listing(client, batch, {"Records/cut.pdf": cut})["Records/cut.pdf"]
    row = send(client, batch, item, cut).json()
    assert row["state"] != "rejected"
    assert_kept(client, data_dir, cut, ("failed", "no_text"))


@pytest.mark.parametrize("name, content_type", [
    ("labs.xml", "text/xml"), ("page.html", "text/html"), ("scan.png", "image/png"), ("notes.txt", "text/plain"),
])
def test_other_file_types_are_refused_visibly_in_both_import_paths(client, data_dir, name, content_type):
    body = b"fictional bytes for " + name.encode()
    answer = client.post("/api/documents", content=body, headers={"x-this-is-you-client": "1", "content-type": content_type, "x-original-filename": name})
    assert answer.status_code == 415 and "Only PDF" in answer.text and "Nothing was stored" in answer.text
    batch = start(client)
    item = listing(client, batch, {f"Folder/{name}": body})[f"Folder/{name}"]
    rows = report(client, batch)["items"]
    assert rows[0]["state"] == "unsupported" and "Only PDF" in rows[0]["message"] and "not copied" in rows[0]["message"]
    assert summary(client, batch)["counts"] == {"unsupported": 1}
    assert send(client, batch, item, body).status_code == 409  # Even if a client tries, the bytes are not taken.
    assert documents(client) == [] and not [p for p in (data_dir / "originals").rglob("*") if p.is_file()]


def test_a_non_pdf_sent_as_a_pdf_to_a_batch_is_marked_rejected_with_a_reason(client):
    batch = start(client)
    item = listing(client, batch, {"Folder/image.pdf": b"\x89PNG...."})["Folder/image.pdf"]
    row = send(client, batch, item, b"\x89PNG....").json()
    assert row["state"] == "rejected" and "not a readable PDF" in row["message"]


# ---- A crash between saving the file and recording it

@pytest.mark.parametrize("stage", ["after_file", "inside_transaction", "after_transaction"])
def test_a_crash_after_the_file_is_saved_keeps_an_unreadable_original(data_dir, tmp_path, stage):
    body = pdfs.encrypted_pdf(pdfs.LAB_REPORT)
    client = client_for(data_dir)
    batch = start(client)
    item = listing(client, batch, {"Records/locked.pdf": body})["Records/locked.pdf"]
    killed_at(stage, data_dir, tmp_path, batch, item, body)
    client = client_for(data_dir)  # The restart recovers whatever was saved.
    assert send(client, batch, item, body).json()["state"] in ("stored", "duplicate")
    assert_kept(client, data_dir, body, "encrypted")


# ---- Duplicates are told apart by hash

def test_duplicates_are_found_by_hash_within_a_batch_and_across_batches(client, data_dir):
    first, second = make_pdf("Fictional one"), pdfs.encrypted_pdf(pdfs.LAB_REPORT)
    files = {"A/one.pdf": first, "A/sub/one renamed.pdf": first, "A/locked.pdf": second, "B/locked again.PDF": second}
    batch = start(client)
    items = listing(client, batch, files)
    states = {path: send(client, batch, items[path], body).json()["state"] for path, body in files.items()}
    assert states == {"A/one.pdf": "stored", "A/sub/one renamed.pdf": "duplicate", "A/locked.pdf": "stored", "B/locked again.PDF": "duplicate"}
    assert summary(client, batch)["counts"]["duplicate"] == 2
    later = start(client, "Second folder")
    again = {"Other/x.pdf": first, "Other/y.pdf": second, "Other/z.pdf": make_pdf("Fictional new")}
    items = listing(client, later, again)
    assert [send(client, later, items[p], b).json()["state"] for p, b in again.items()] == ["duplicate", "duplicate", "stored"]
    rows = {r["path"]: r for r in report(client, later)["items"]}
    shown = {d["sha256"]: d["id"] for d in documents(client)}
    assert rows["Other/x.pdf"]["document_id"] == shown[sha(first)] and rows["Other/y.pdf"]["document_id"] == shown[sha(second)]
    assert len(shown) == 3
    assert len([p for p in (data_dir / "originals").rglob("*") if p.is_file()]) == 3
    # The single-file route agrees.
    assert upload(client, first, "again.pdf").json()["duplicate"] is True
