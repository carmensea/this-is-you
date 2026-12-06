"""Local text recognition for scanned pages. Runs only inside the reader process, which has no network.

pypdfium2 draws a page that has no text layer, and RapidOCR (ONNX models that ship inside its wheel, run by
onnxruntime on the CPU) reads the picture. Nothing is downloaded at any time: the models are files in site-packages,
and the reader could not reach a network if it tried. This module is imported lazily, so a document with a text layer
never pays for it.

What comes out is a guess at what a page says. It is always marked as read by OCR, and always low confidence.
"""
from __future__ import annotations

import os

# Shown on every result read this way. The review screen looks for this start, so keep them together.
OCR_ISSUE = "Read by OCR from a scanned page. Check every character against the original."
OCR_REASON = "Read by OCR from a scanned page."
OCR_PREFIX = "Read by OCR"

MAX_DPI = 200  # Whatever a caller asks for.
MAX_SIDE_PIXELS = 2400
MAX_PIXELS = 6_000_000  # About a US Letter page at 200 dpi, which is 3.74 million, with room to spare.
MIN_LINE_SCORE = 0.5  # RapidOCR drops lines it scores lower than this.
BLANK_SCORE = -1.0  # Returned for a page that draws as one flat colour, so no recognition was run.
MIN_PAGE_SCORE = 0.7  # A page whose lines average lower is more likely noise than text.


class PageTooLarge(ValueError):
    """The page claims a size that cannot be drawn within the pixel limits."""


class OcrUnavailable(Exception):
    """The recognizer or its models are not installed here."""


def limit_threads() -> None:
    """Must run before numpy is imported. The reader may not start threads after its limits apply."""
    for name in ("OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "MKL_NUM_THREADS", "NUMEXPR_NUM_THREADS", "VECLIB_MAXIMUM_THREADS"):
        os.environ[name] = "1"


def render_scale(width: float, height: float, dpi: int) -> float:
    """Pixels per point, from the dpi asked for, never more than the limits allow whatever size the page claims to be."""
    if not (width > 0 and height > 0):
        raise ValueError("page has no size")
    scale = min(max(dpi, 36), MAX_DPI) / 72
    scale = min(scale, MAX_SIDE_PIXELS / max(width, height), (MAX_PIXELS / (width * height)) ** 0.5)
    if min(width, height) * scale < 1:
        raise PageTooLarge("page is too large to draw within the pixel limits")
    return scale


def lines_from(boxes, texts, scores) -> tuple[list[str], float]:
    """Text boxes become lines of text. Boxes on the same visual row are joined left to right, as a table row reads."""
    items = []
    for box, text, score in zip(boxes, texts, scores):
        ys = [float(p[1]) for p in box]
        xs = [float(p[0]) for p in box]
        items.append(((min(ys) + max(ys)) / 2, min(xs), max(ys) - min(ys), str(text).strip(), float(score)))
    items.sort(key=lambda i: i[0])
    rows: list[dict] = []
    for centre, x, height, text, _score in items:
        if not text:
            continue
        if rows and abs(centre - rows[-1]["centre"]) <= 0.5 * max(height, rows[-1]["height"]):
            row = rows[-1]
            row["cells"].append((x, text))
            row["centre"] = (row["centre"] + centre) / 2
            row["height"] = max(row["height"], height)
        else:
            rows.append({"centre": centre, "height": height, "cells": [(x, text)]})
    lines = ["  ".join(text for _, text in sorted(row["cells"])) for row in rows]
    scored = [i[4] for i in items if i[3]]
    return lines, (sum(scored) / len(scored) if scored else 0.0)


class Recognizer:
    def __init__(self, data: bytes) -> None:
        try:
            import pypdfium2
            from rapidocr import RapidOCR
        except Exception as problem:  # ImportError, or a missing shared library.
            raise OcrUnavailable("Text recognition is not installed in the reader.") from problem
        self._engine_class = RapidOCR
        self._engine = None
        self._document = pypdfium2.PdfDocument(data)

    def _load(self):
        try:
            # One thread: the reader may not start more, and one keeps its memory and its time predictable.
            return self._engine_class(params={
                "Global.log_level": "error", "Global.text_score": MIN_LINE_SCORE,
                "EngineConfig.onnxruntime.intra_op_num_threads": 1, "EngineConfig.onnxruntime.inter_op_num_threads": 1,
            })
        except Exception as problem:
            raise OcrUnavailable("The text recognition models could not be loaded.") from problem

    def read_page(self, index: int, dpi: int) -> tuple[str, float]:
        """Text and average score for one page, counted from zero. Raises if the page cannot be drawn."""
        page = self._document[index]
        try:
            width, height = page.get_size()
            bitmap = page.render(scale=render_scale(width, height, dpi))
            try:
                picture = bitmap.to_numpy()
            finally:
                bitmap.close()
        finally:
            page.close()
        if float(picture.std()) < 1.0:
            return "", BLANK_SCORE  # One flat colour: a blank page, and not worth loading the models for.
        if self._engine is None:
            self._engine = self._load()
        result = self._engine(picture)
        del picture
        if result is None or result.txts is None or result.boxes is None:
            return "", 0.0
        lines, score = lines_from(result.boxes, result.txts, result.scores)
        return "\n".join(lines), score
