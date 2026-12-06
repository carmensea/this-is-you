"""One PDF, one process, then exit. Run by runner.py: python -I -m this_is_you.extraction.worker LIMITS TODAY < PDF

The document is standard input, already open, so this process needs no path to it or to the archive. Prints a JSON summary and nothing else. The full text never leaves this process, and errors are reduced
to a status word so that document content cannot reach a log through a traceback.
"""
from __future__ import annotations

import hashlib
import io
import json
import os
import re
import resource
import socket
import sys
import threading
import time
from collections.abc import Callable
from datetime import date

EXIT_MEMORY = 71
EXIT_TIMEOUT = 72
MIN_TEXT_CHARS = 20  # Fewer than this on a page counts as no text: scans often carry a stray mark or two.


# What the watchdog needs to know. While scanned pages are being recognized, "fallback" holds a finished reading of
# everything else, so a limit hit there costs only the scanned pages.
GUARD: dict = {"fallback": None, "done": False, "wall_deadline": None, "cpu_limit": None}


def resident_bytes() -> Callable[[], int]:
    """How much memory this reader holds, for the watchdog.

    Linux keeps a process's peak memory across exec, so a reader started by a service that once used a lot reads as
    already over its limit before it has done anything. On Linux the watchdog reads what is resident now instead, from a
    file opened here, before the file limits apply. Without /proc (inside bubblewrap) only a peak this reader set itself
    counts; the address-space limit, which Linux enforces, still bounds it. macOS starts every process's peak afresh.
    """
    peak = lambda: resource.getrusage(resource.RUSAGE_SELF).ru_maxrss  # noqa: E731  Bytes on macOS, kilobytes on Linux.
    if sys.platform != "linux":
        return peak
    try:
        statm, page = os.open("/proc/self/statm", os.O_RDONLY), os.sysconf("SC_PAGE_SIZE")
        return lambda: int(os.pread(statm, 128, 0).split()[1]) * page
    except (OSError, ValueError):
        inherited = peak() * 1024
        return lambda: now if (now := peak() * 1024) > inherited else 0


def _stop(code: int, reason: str) -> None:
    """Ends the process. If a text-only reading is ready, that is the answer, with the reason scanned pages were not read."""
    fallback = GUARD["fallback"]
    if fallback is not None and not GUARD["done"]:
        GUARD["done"] = True
        data = json.dumps({**fallback, "ocr_note": reason}).encode()
        try:
            while data:
                data = data[os.write(1, data):]
        except OSError:
            pass
        os._exit(0)
    os._exit(code)


def apply_limits(limits: dict) -> None:
    """Called before touching the file. Limits that this OS does not enforce are backstopped elsewhere."""
    seconds, memory = limits["cpu_seconds"], limits["memory_bytes"]
    ocr = limits.get("ocr_pages", 0) > 0
    # Recognizing scanned pages gets its own allowance, on top of the ordinary one. The watchdog holds the ordinary
    # part to its own number until recognizing starts, and the operating system holds the whole to the total.
    total = seconds + (limits.get("ocr_cpu_seconds", 0) if ocr else 0)
    address = max(memory, limits.get("ocr_address_bytes", 0)) if ocr else memory  # onnxruntime reserves far more than it uses.
    resource.setrlimit(resource.RLIMIT_CPU, (total, total + 2))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))  # A core dump would hold document text.
    resource.setrlimit(resource.RLIMIT_FSIZE, (0, 0))  # May not write to any file.
    try:
        resource.setrlimit(resource.RLIMIT_AS, (address, address))
    except (ValueError, OSError):
        pass  # macOS does not support this limit, so the watchdog below covers it.

    resident = resident_bytes()
    if ocr:
        GUARD["cpu_limit"] = seconds
    if limits.get("wall_seconds"):
        GUARD["wall_deadline"] = time.monotonic() + limits["wall_seconds"]

    def watchdog() -> None:
        while True:
            if not GUARD["done"]:
                if resident() > memory:
                    _stop(EXIT_MEMORY, "Text recognition stopped at the memory limit, so scanned pages were not read.")
                if GUARD["wall_deadline"] is not None and time.monotonic() > GUARD["wall_deadline"]:
                    _stop(EXIT_TIMEOUT, "Text recognition stopped at the time limit, so some scanned pages were not read.")
                if GUARD["cpu_limit"] is not None and time.process_time() > GUARD["cpu_limit"]:
                    _stop(EXIT_TIMEOUT, "Text recognition stopped at the processor time limit, so some scanned pages were not read.")
            time.sleep(0.05)

    threading.Thread(target=watchdog, daemon=True).start()
    resource.setrlimit(resource.RLIMIT_NOFILE, (32, 32))  # Python's own imports fit. Opening many files does not.
    try:
        resource.setrlimit(resource.RLIMIT_NPROC, (0, 0))  # After the thread above: no more processes or threads.
    except (ValueError, OSError):
        pass


def forbid_network() -> None:
    """Nothing here needs the network. This makes that a guarantee for Python code, not an assumption."""

    def refuse(*_args, **_kwargs):
        raise OSError("network access is disabled in the document reader")

    socket.socket = refuse  # type: ignore[assignment,misc]
    socket.create_connection = refuse  # type: ignore[assignment]
    socket.getaddrinfo = refuse  # type: ignore[assignment]


def _has_image(page) -> bool:
    """True if the page can carry a picture: a top-level image, any Form XObject (it may hold one), or an inline image.
    Checks resources and operators without decoding any image data."""
    try:
        objects = page.get("/Resources", {}).get_object().get("/XObject", {}).get_object()
        if any(objects[name].get_object().get("/Subtype") in ("/Image", "/Form") for name in objects):
            return True
    except Exception:
        pass
    try:
        contents = page.get_contents()
        return contents is not None and re.search(rb"(?<![\w/])BI(?=[\s/])", contents.get_data()) is not None
    except Exception:
        return False


def _has_marks(page) -> bool:
    """False for a page with no drawing instructions at all, which is cheaply known to be empty without drawing it."""
    try:
        contents = page.get_contents()
        return contents is not None and len(contents.get_data().strip()) > 0
    except Exception:
        return True  # Unknown: let the bounded render decide.


def read_pdf(source, limits: dict, today: date) -> dict:
    from pypdf import PdfReader

    summary: dict = {"status": "failed", "page_count": None, "pages_read": 0, "pages_with_text": 0, "pages_failed": 0, "truncated": False, "text_sha256": None, "proposals": [], "lab_rows": [], "patient": None, "ocr_pages": [], "ocr_note": None}
    data = source.read()
    try:
        reader = PdfReader(io.BytesIO(data), strict=False)
        if reader.is_encrypted:
            return {**summary, "status": "encrypted"}
        page_count = len(reader.pages)
    except Exception:
        return summary
    summary["page_count"] = page_count
    if page_count == 0:
        return summary

    pages: list[tuple[int, str]] = []
    scanned: list[int] = []  # Pages with no usable text layer that may be a picture, in order.
    has_image: set[int] = set()
    chars, failed = 0, 0
    to_read = min(page_count, limits["max_pages"])
    truncated = page_count > to_read
    for number in range(to_read):
        try:
            page = reader.pages[number]
            text = page.extract_text() or ""
        except Exception:
            failed += 1
            continue
        if len(text.strip()) >= MIN_TEXT_CHARS:
            room = limits["max_chars"] - chars
            if room <= 0:
                truncated = True
                break
            text = text[:room]
            truncated = truncated or len(text) == room
            chars += len(text)
            pages.append((number + 1, text))
        else:
            # Below the usable-text threshold, a page that can carry a picture (top-level, in a Form XObject or inline) may be a
            # scan, and a short label ("Page 1") does not make it text. So may a page with no text at all but some drawing.
            # A page with a little text and no picture is not a scan. Pages drawing nothing are skipped here, flat renders below.
            image = _has_image(page)
            if image:
                has_image.add(number + 1)
            if image or (not text.strip() and _has_marks(page)):
                scanned.append(number + 1)

    summary.update(pages_read=to_read, pages_failed=failed, truncated=truncated)
    wanted = limits.get("ocr_pages", 0)
    note = None
    if scanned and wanted > 0:
        # Everything that has text is finished first, so that a limit hit while recognizing costs only the scanned pages.
        GUARD["fallback"] = _finish(dict(summary), reader, pages, [], len(scanned), today)
        found, note, blank = _recognize(data, scanned, wanted, limits, chars)
        GUARD["fallback"] = None
        # A blank page with no picture on it is just an empty page, not an unread scan.
        scanned = [n for n in scanned if n not in blank or n in has_image]
        pages = sorted(pages + found)
        ocr_numbers = [n for n, _ in found]
        failed += len(scanned) - len(found)
        summary.update(pages_failed=failed)
    else:
        ocr_numbers = []
        note = None if not scanned else "Text recognition is turned off, so scanned pages were not read."
    base = dict(summary)
    result = _finish(summary, reader, pages, ocr_numbers, len(scanned), today)
    # A scanned document nothing could be made of stays "not read", with the reason, and its original is untouched.
    patient = result["patient"] or {}
    # Judged on what the scanned pages themselves gave, so fields found in the text layer do not vouch for them.
    on_scan = any(item.get("page") in ocr_numbers for item in [*result["proposals"], *result["lab_rows"], *patient.get("names", []), *patient.get("births", [])])
    if ocr_numbers and not on_scan:
        # Drop only the OCR result: the pages that have a text layer keep their own summary.
        layer = [(n, t) for n, t in pages if n not in ocr_numbers]
        base.update(pages_failed=base["pages_failed"] + len(ocr_numbers))
        result = _finish(base, reader, layer, [], len(scanned), today)
        result["ocr_note"] = "Text recognition found text on the scanned pages but nothing it could recognize as a report."
    elif note or (scanned and not ocr_numbers):
        result["ocr_note"] = note or "Text recognition found no readable text on the scanned pages."
    return result


def _recognize(data: bytes, scanned: list[int], wanted: int, limits: dict, chars: int) -> tuple[list[tuple[int, str]], str | None, set[int]]:
    """Reads the scanned pages with the local recognizer. Returns the pages it could read, and why it stopped early, if it did."""
    from . import ocr

    found: list[tuple[int, str]] = []
    blank: set[int] = set()
    note = None
    started = time.monotonic()
    # From here the time and processor allowances are the scanned-page ones, counted from now.
    GUARD["wall_deadline"] = started + limits.get("ocr_seconds", 60)
    if GUARD["cpu_limit"] is not None:
        GUARD["cpu_limit"] = time.process_time() + limits.get("ocr_cpu_seconds", 60)
    try:
        recognizer = ocr.Recognizer(data)
    except ocr.OcrUnavailable as problem:
        return [], str(problem), blank
    except Exception:
        return [], "Text recognition could not start.", blank
    todo = scanned[:wanted]
    if len(scanned) > wanted:
        note = f"Only the first {wanted} of {len(scanned)} scanned pages were read by text recognition."
    for number in todo:
        if time.monotonic() - started > limits.get("ocr_seconds", 60) * 0.9:
            note = "Text recognition ran out of time before it reached every scanned page."
            break
        try:
            text, score = recognizer.read_page(number - 1, limits.get("ocr_dpi", 150))
        except MemoryError:
            note = "Text recognition ran out of memory on a scanned page."
            break
        except ocr.PageTooLarge:
            note = "A scanned page is too large to read by text recognition, so it was left unread."
            continue
        except Exception:
            continue
        if score == ocr.BLANK_SCORE:
            blank.add(number)
            continue
        room = limits["max_chars"] - chars - sum(len(t) for _, t in found)
        usable = sum(c.isalnum() for c in text) >= MIN_TEXT_CHARS and score >= ocr.MIN_PAGE_SCORE
        if usable and room > 0:
            found.append((number, text[:room]))
    return found, note, blank


def _finish(summary: dict, reader, pages: list[tuple[int, str]], ocr_numbers: list[int], scanned_count: int, today: date) -> dict:
    """Everything that is worked out from the text: proposals, results, the patient, and the status."""
    from . import ocr
    from .lab_rows import has_results_table, parse_lab_rows
    from .rules import find_patient, propose_all

    summary.update(pages_with_text=len(pages) - len(ocr_numbers), ocr_pages=ocr_numbers)
    if not pages:
        summary["status"] = "image_only" if scanned_count else ("failed" if summary["pages_failed"] == summary["pages_read"] else "no_text")
        return summary
    skipped = scanned_count - len(ocr_numbers)
    summary["status"] = "partial" if summary["truncated"] or summary["pages_failed"] or skipped or len(pages) < summary["pages_read"] else "extracted"
    # Only the text layer counts toward recognizing a file saved twice: a scan is read slightly differently every time.
    layer = [text for number, text in pages if number not in ocr_numbers]
    normalized = " ".join(" ".join(layer).lower().split())
    if len(normalized) >= 100:
        summary["text_sha256"] = hashlib.sha256(normalized.encode("utf-8", "ignore")).hexdigest()
    try:
        embedded = reader.metadata.title if reader.metadata else None
    except Exception:
        embedded = None
    proposals = [p.as_dict() for p in propose_all(pages, embedded if isinstance(embedded, str) else None, today)]
    rows = parse_lab_rows(pages, today)
    if not rows or has_results_table(pages):
        # Tables often come out as separate lines in the default mode. Layout mode keeps columns together.
        try:
            texts = dict(pages)
            laid_out = [(number, texts[number] if number in ocr_numbers else reader.pages[number - 1].extract_text(extraction_mode="layout") or "") for number, _ in pages]
            other = parse_lab_rows(laid_out, today)
            if len([r for r in other if r.value]) > len([r for r in rows if r.value]):
                rows = other
        except Exception:
            pass
    lab_rows = [r.as_dict() for r in rows]
    for p in proposals:
        if p["page"] in ocr_numbers:
            p.update(confidence="low", reason=f"{ocr.OCR_REASON} {p['reason']}".strip())
    for r in lab_rows:
        if r["page"] in ocr_numbers:
            r.update(confidence="low", issues=[ocr.OCR_ISSUE, *r["issues"]])
    summary.update(proposals=proposals, lab_rows=lab_rows, patient=find_patient(pages, today))
    return summary


def main() -> None:
    limits, today = json.loads(sys.argv[1]), date.fromisoformat(sys.argv[2])
    import pypdf  # noqa: F401  Loaded before limits apply, so its own size does not count against them.
    from . import lab_rows, rules  # noqa: F401  Likewise, and they cannot be imported once file limits apply.

    if limits.get("ocr_pages", 0) > 0:
        # Before numpy loads: the reader may not start threads once its limits apply, so recognition runs on one.
        from . import ocr

        ocr.limit_threads()
        import ssl  # noqa: F401  Libraries the recognizer loads subclass its socket, which is replaced below. Never used.
    apply_limits(limits)
    forbid_network()
    sys.setrecursionlimit(limits.get("recursion", 2000))
    try:
        result = read_pdf(sys.stdin.buffer, limits, today)
    except (MemoryError, RecursionError):
        result = {"status": "too_complex"}
    except Exception:
        result = {"status": "failed"}
    sys.stdout.write(json.dumps(result))
    sys.stdout.flush()
    os._exit(0)  # Skips interpreter teardown, which can be slow after a hostile file.


if __name__ == "__main__":
    main()
