"""Scanned and handwritten PDF notes (a Genius Scan PDF: every page a JPEG photo, no text layer).

Claude Code can't use such a file directly: its PDF reader refuses files over ~20 MB, and there
is no text to extract. So the server never sends the raw PDF. It

1. probes the PDF with poppler (`pdfinfo`, `pdftotext` on a sample of pages): page count and
   whether there is a usable text layer;
2. plans chunks of a few pages each (`plan_chunks`);
3. renders one chunk at a time to small JPEGs (`pdftoppm`, long edge ~1600 px, quality ~80) in
   the workspace, lets one Claude run read just those images, then deletes them;
4. merges the per-chunk card sets in page order and drops duplicates at the chunk boundaries
   (`merge_results`).

Everything here is plain functions plus `PdfTools`, a thin wrapper over the poppler binaries that
tests replace with a fake. Nothing here talks to Claude.
"""

from __future__ import annotations

import difflib
import math
import re
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path

PAGE_FILE = "page-{:04d}.jpg"
# A page with fewer visible characters than this has no usable text layer (page numbers, stray OCR junk).
MIN_TEXT_CHARS = 40
# Sample at most this many pages when judging the text layer: pdftotext on a 66-page photo scan is slow per page.
SAMPLE_PAGES = 12
DEFAULT_LOOK_BEHIND = 1
DEFAULT_LOOK_AHEAD = 2
MAX_GLOSSARY_ITEMS = 80
MAX_SPILLOVER_ITEMS = 20


class PdfToolsMissing(Exception):
    """poppler-utils isn't installed (no pdftoppm / pdfinfo / pdftotext)."""


class PdfUnreadable(Exception):
    """poppler couldn't open or render the file."""


@dataclass
class PdfProbe:
    path: str            # course-relative, e.g. "Lecture notes/Probability.pdf"
    size_bytes: int
    pages: int           # 0 when poppler could not read the file
    text_pages: int      # sampled pages that have a text layer
    sampled: int
    mode: str            # "text" (Claude reads the PDF itself) or "images" (render pages)
    reason: str          # "ok" | "no_text_layer" | "too_large" | "unreadable"

    @property
    def readable(self) -> bool:
        return self.pages > 0


class PdfTools:
    """poppler-utils wrapper. Every call is a short-lived subprocess, so memory stays small."""

    def __init__(self, pdfinfo: str = "pdfinfo", pdftotext: str = "pdftotext", pdftoppm: str = "pdftoppm"):
        self.pdfinfo, self.pdftotext, self.pdftoppm = pdfinfo, pdftotext, pdftoppm

    def available(self) -> bool:
        return all(shutil.which(b) for b in (self.pdfinfo, self.pdftotext, self.pdftoppm))

    def _run(self, argv: list[str], timeout: int) -> subprocess.CompletedProcess:
        try:
            return subprocess.run(argv, capture_output=True, timeout=timeout, check=False)
        except FileNotFoundError as exc:
            raise PdfToolsMissing(f"{argv[0]} is not installed") from exc
        except subprocess.TimeoutExpired as exc:
            raise PdfUnreadable(f"{Path(argv[0]).name} took longer than {timeout}s") from exc

    def page_count(self, pdf: Path) -> int:
        proc = self._run([self.pdfinfo, str(pdf)], 60)
        m = re.search(rb"^Pages:\s+(\d+)", proc.stdout, re.M)
        if proc.returncode != 0 or not m:
            raise PdfUnreadable(proc.stderr.decode("utf-8", "replace").strip()[:300] or "pdfinfo found no pages")
        return int(m.group(1))

    def text_chars(self, pdf: Path, page: int) -> int:
        """Visible (non-space) characters in the text layer of one page (1-based)."""
        proc = self._run([self.pdftotext, "-q", "-f", str(page), "-l", str(page), str(pdf), "-"], 60)
        return len(re.sub(rb"\s+", b"", proc.stdout)) if proc.returncode == 0 else 0

    def all_text(self, pdf: Path, pages: int) -> list[str]:
        """Text layer of every page (index 0 = page 1), from one pdftotext run (pages separated by form feeds)."""
        proc = self._run([self.pdftotext, "-q", "-layout", str(pdf), "-"], 120)
        if proc.returncode != 0:
            return [""] * pages
        parts = proc.stdout.decode("utf-8", "replace").split("\f")
        parts = (parts + [""] * pages)[:pages]
        return parts

    _MARKER = re.compile(r"^\W*(?:lecture|lect\.?|l)\s*(\d{1,3})\b", re.I)

    def marker_ys(self, pdf: Path, pages: list[int]) -> dict[int, dict[int, float]]:
        """{page: {lecture number: top of the "Lecture N" line as a top-down page fraction}} for typed pages.

        Uses PyMuPDF line boxes when installed, else poppler `pdftotext -bbox-layout`."""
        try:
            import fitz  # type: ignore
        except ImportError:
            return self._marker_ys_poppler(pdf, pages)
        out: dict[int, dict[int, float]] = {}
        with fitz.open(str(pdf)) as doc:
            for p in pages:
                if not 1 <= p <= doc.page_count:
                    continue
                page = doc[p - 1]
                height = page.rect.height or 1.0
                for block in page.get_text("dict").get("blocks", []):
                    for line in block.get("lines", []):
                        text = "".join(sp.get("text", "") for sp in line.get("spans", []))
                        m = self._MARKER.match(text.strip())
                        if m:
                            out.setdefault(p, {}).setdefault(int(m.group(1)), max(0.0, min(1.0, line["bbox"][1] / height)))
        return out

    def _marker_ys_poppler(self, pdf: Path, pages: list[int]) -> dict[int, dict[int, float]]:
        out: dict[int, dict[int, float]] = {}
        for p in pages:
            proc = self._run([self.pdftotext, "-q", "-bbox-layout", "-f", str(p), "-l", str(p), str(pdf), "-"], 60)
            if proc.returncode != 0:
                continue
            html = proc.stdout.decode("utf-8", "replace")
            m = re.search(r'<page width="([\d.]+)" height="([\d.]+)"', html)
            if not m:
                continue
            height = float(m.group(2)) or 1.0
            for line in re.finditer(r'<line xMin="[\d.]+" yMin="([\d.]+)"[^>]*>(.*?)</line>', html, re.S):
                text = " ".join(re.findall(r">([^<]*)</word>", line.group(2)))
                lm = self._MARKER.match(text.strip())
                if lm:
                    out.setdefault(p, {}).setdefault(int(lm.group(1)), max(0.0, min(1.0, float(line.group(1)) / height)))
        return out

    def render(self, pdf: Path, first: int, last: int, out_dir: Path, long_edge: int, quality: int) -> list[tuple[int, Path]]:
        """Render pages first..last to out_dir/page-NNNN.jpg (NNNN = the PDF page number); returns (page, file)."""
        out_dir.mkdir(parents=True, exist_ok=True)
        prefix = out_dir / "raw"
        argv = [self.pdftoppm, "-jpeg", "-jpegopt", f"quality={quality}", "-scale-to", str(long_edge),
                "-f", str(first), "-l", str(last), str(pdf), str(prefix)]
        proc = self._run(argv, 120 + 60 * (last - first + 1))
        if proc.returncode != 0:
            raise PdfUnreadable(proc.stderr.decode("utf-8", "replace").strip()[:300] or "pdftoppm failed")
        out: list[tuple[int, Path]] = []
        for f in sorted(out_dir.glob("raw-*.jpg")):
            page = int(re.search(r"-(\d+)\.jpg$", f.name).group(1))  # type: ignore[union-attr]
            target = out_dir / PAGE_FILE.format(page)
            f.replace(target)
            out.append((page, target))
        if not out:
            raise PdfUnreadable("pdftoppm produced no pages")
        return out


def probe_pdf(tools: PdfTools, pdf: Path, rel: str, *, direct_max_bytes: int) -> PdfProbe:
    """Decide whether Claude can read this PDF directly or its pages must be rendered to images.

    "images" when the file has no text layer (judged on up to SAMPLE_PAGES pages spread over the
    document) or is too large for Claude Code's PDF reader. Raises PdfToolsMissing if poppler is absent.
    """
    size = pdf.stat().st_size
    too_large = size > direct_max_bytes
    try:
        pages = tools.page_count(pdf)
    except PdfUnreadable:
        # Can't even count pages: a big file is hopeless either way; a small one we leave to Claude as before.
        return PdfProbe(rel, size, 0, 0, 0, "images" if too_large else "text", "unreadable")
    step = max(1, math.ceil(pages / SAMPLE_PAGES))
    sample = list(range(1, pages + 1, step))
    text_pages = sum(1 for p in sample if tools.text_chars(pdf, p) >= MIN_TEXT_CHARS)
    scanned = text_pages / len(sample) < 0.3
    if scanned:
        return PdfProbe(rel, size, pages, text_pages, len(sample), "images", "no_text_layer")
    if too_large:
        return PdfProbe(rel, size, pages, text_pages, len(sample), "images", "too_large")
    return PdfProbe(rel, size, pages, text_pages, len(sample), "text", "ok")


def plan_chunks(pages: int, per_chunk: int) -> list[tuple[int, int]]:
    """Split pages 1..pages into near-equal runs of at most per_chunk pages: 66 @ 8 -> 3x8 + 6x7."""
    if pages <= 0:
        return []
    n = math.ceil(pages / max(1, per_chunk))
    base, extra = divmod(pages, n)
    out, start = [], 1
    for i in range(n):
        size = base + (1 if i < extra else 0)
        out.append((start, start + size - 1))
        start += size
    return out


def chunk_window(
    first: int,
    last: int,
    total_pages: int,
    *,
    look_behind: int = DEFAULT_LOOK_BEHIND,
    look_ahead: int = DEFAULT_LOOK_AHEAD,
) -> tuple[int | None, list[int], int, int]:
    """Compute (context_page, lookahead_pages, render_first, render_last) for a primary chunk first..last.

    Stages up to `look_behind` (1) page before `first` and up to `look_ahead` (2) pages after `last`,
    clamped to 1..total_pages.
    """
    context_page = first - 1 if (look_behind > 0 and first > 1) else None
    max_page = max(last, total_pages)
    lookahead_pages = (
        list(range(last + 1, min(max_page, last + max(0, look_ahead)) + 1))
        if look_ahead > 0 and max_page > last
        else []
    )
    render_first = context_page if context_page is not None else first
    render_last = lookahead_pages[-1] if lookahead_pages else last
    return context_page, lookahead_pages, render_first, render_last


def _clean_handoff_items(raw: object, *, limit: int, max_chars: int = 220) -> list[str]:
    if not isinstance(raw, list):
        return []
    out: list[str] = []
    seen: set[str] = set()
    for item in raw:
        if not isinstance(item, str):
            continue
        text = " ".join(item.split()).strip()[:max_chars]
        if not text:
            continue
        key = text.lower()
        if key in seen:
            continue
        seen.add(key)
        out.append(text)
        if len(out) >= limit:
            break
    return out


def extract_handoff(data: dict | None) -> tuple[list[str], list[str]]:
    """Extract (definitionsAndNotation, completedSpillovers) from a chunk result's optional `handoff` object."""
    if not isinstance(data, dict):
        return [], []
    handoff = data.get("handoff")
    if not isinstance(handoff, dict):
        return [], []
    defs = _clean_handoff_items(handoff.get("definitionsAndNotation"), limit=MAX_GLOSSARY_ITEMS)
    spillovers = _clean_handoff_items(handoff.get("completedSpillovers"), limit=MAX_SPILLOVER_ITEMS)
    return defs, spillovers


def accumulate_glossary(
    existing: list[str],
    incoming: list[str],
    *,
    limit: int = MAX_GLOSSARY_ITEMS,
) -> list[str]:
    """Append new glossary/notation entries deduplicated case-insensitively and capped to `limit`.

    When a long course exceeds `limit`, keeps the earliest half (foundational course definitions)
    plus the most recent half (active chapter notation).
    """
    merged: list[str] = []
    seen: set[str] = set()
    for source in (existing or [], incoming or []):
        for item in source:
            if not isinstance(item, str):
                continue
            text = " ".join(item.split()).strip()[:220]
            if not text:
                continue
            key = text.lower()
            if key in seen:
                continue
            seen.add(key)
            merged.append(text)
    if limit <= 0:
        return []
    if len(merged) <= limit:
        return merged
    head = limit // 2
    tail = limit - head
    return merged[:head] + (merged[-tail:] if tail > 0 else [])


# ------------------------------------------------------------------ merging

_TAGS = re.compile(r"<[^>]*>")


def fingerprint(front: str) -> str:
    """A card front reduced to lower-case words: tags and spacing removed (same idea as the app's InboxLogic.fingerprint)."""
    return " ".join(_TAGS.sub(" ", front or "").lower().split())[:400]


def is_duplicate_front(a: str, b: str, threshold: float = 0.95) -> bool:
    """Same front, or a near copy of it. Short fronts must match exactly: "Definition of A" vs "…of B" are different cards."""
    if not a or not b:
        return False
    if a == b:
        return True
    if min(len(a), len(b)) < 30:
        return False
    s = difflib.SequenceMatcher(None, a, b, autojunk=False)
    return s.real_quick_ratio() >= threshold and s.quick_ratio() >= threshold and s.ratio() >= threshold


def merge_results(parts: list[tuple[str, dict]], *, boundary_window: int = 40) -> dict:
    """Merge generate_cards results (label, data) given in page order into one result.

    * Cards keep their order. A card whose front is the same as (or nearly the same as) one already
      kept is dropped: exact matches over the whole job, near matches against the last `boundary_window`
      kept cards (the previous chunk's tail, where a topic running across the page break gets carded twice).
    * report.unclear[].cardIndex is re-pointed at the merged list (None when its card was dropped).
    * report.summary lists each part's summary under its label.
    """
    cards: list[dict] = []
    prints: list[str] = []
    seen: set[str] = set()
    summaries: list[str] = []
    report = {"possibleErrors": [], "unclear": [], "notDone": []}
    dropped = 0
    for label, data in parts:
        index_map: dict[int, int] = {}
        for i, card in enumerate(data.get("cards") or []):
            if not isinstance(card, dict):
                continue
            fp = fingerprint(card.get("front", ""))
            if fp in seen or any(is_duplicate_front(fp, p) for p in prints[-boundary_window:]):
                dropped += 1
                continue
            seen.add(fp)
            prints.append(fp)
            index_map[i] = len(cards)
            cards.append(card)
        rep = data.get("report") if isinstance(data.get("report"), dict) else {}
        if isinstance(rep.get("summary"), str) and rep["summary"].strip():
            summaries.append(f"{label}: {rep['summary'].strip()}" if label else rep["summary"].strip())
        for key in ("possibleErrors", "notDone"):
            report[key] += [x for x in rep.get(key) or []]
        for item in rep.get("unclear") or []:
            if isinstance(item, dict):
                item = dict(item)
                ci = item.get("cardIndex")
                item["cardIndex"] = index_map.get(ci) if isinstance(ci, int) else None
            report["unclear"].append(item)
    summary = "\n".join(summaries)
    if dropped:
        summary += f"\n({dropped} repeated card{'s' if dropped != 1 else ''} at chunk boundaries removed.)"
    return {"cards": cards, "report": {"summary": summary.strip(), **report}}


def human_size(n: int) -> str:
    return f"{n / (1024 * 1024):.0f} MB" if n >= 10 * 1024 * 1024 else f"{n / (1024 * 1024):.1f} MB"
