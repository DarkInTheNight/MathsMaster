"""One-time PDF lecture outline extractor (#7, `POST /v1/docs/extract-outline`).

Fast (<1 s), zero-AI extraction of lecture/chapter/section outlines from PDFs:
1. Reads `pypdf.PdfReader(path).outline` bookmarks first when present.
2. Falls back to scanning page text for `Lecture N`, `Chapter N`, `Section N.M`,
   and `§N` headings.
3. Also supports direct `pages` text or `outlineText` when the PDF is not yet
   in the VPS mirror.
"""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

try:
    from pypdf import PdfReader
except ImportError:  # pragma: no cover - pypdf is a required dependency
    PdfReader = None  # type: ignore[assignment]

MAX_OUTLINE_ENTRIES = 500
MAX_HEADING_LINE_CHARS = 140

_TOC_DOTTED_RE = re.compile(r"\.{3,}\s*\d+\s*$")
_TRAILING_PAGE_NUM_RE = re.compile(r"\s{3,}\d+\s*$")

_LECTURE_CHAPTER_RE = re.compile(
    r"^(Lecture|Chapter)\s+(\d+|[IVXLC]+)"
    r"(?:"
    r"\s*[:.\-–—]\s*(?P<sep_title>.+)"
    r"|\s+\((?P<paren>[^)]{1,40})\)(?:\s*[:\-–—]\s*(?P<paren_title>.+))?"
    r"|\s+(?P<bare_title>[A-Z].+)"
    r")?\s*$",
    re.IGNORECASE,
)

_SECTION_RE = re.compile(
    r"^(Section|§)\s*(\d+(?:\.\d+)*)"
    r"(?:"
    r"\s*[:\-–—]\s*(?P<sep_title>.+)"
    r"|\s+(?P<bare_title>.+)"
    r")?\s*$",
    re.IGNORECASE,
)

_PROSE_STARTERS = (
    "is ", "are ", "was ", "were ", "shows ", "show ", "proves ", "prove ",
    "gives ", "give ", "contains ", "discusses ", "introduces ", "covers ",
    "we ", "for ", "in ", "of ", "to ", "and ", "or ", "that ", "which ",
    "will ", "can ", "may ", "has ", "have ", "see ", "above", "below",
)

_BODY_NEXT_LINE_STARTERS = (
    "let ", "we ", "suppose ", "assume ", "proof", "theorem", "lemma",
    "definition", "proposition", "corollary", "example", "remark", "exercise",
    "recall ", "note ", "consider ", "if ", "for ", "since ", "then ", "hence ",
    "lecture ", "chapter ", "section ", "§",
)

_OUTLINE_PAGE_MARKER_RE = re.compile(r"^(?:---\s*)?\[?\s*Page\s+(\d+)\s*\]?(?:\s*---)?\s*:?\s*$", re.IGNORECASE)
_OUTLINE_LINE_PAGE_RE = re.compile(
    r"^(?P<title>.+?)(?:\s*\.{2,}\s*|\s{2,}|\s+p\.?\s*)(?P<page>\d+)\s*$",
    re.IGNORECASE,
)


class OutlineError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


def outline_available() -> bool:
    return PdfReader is not None


def _clean_title(text: str) -> str:
    return " ".join((text or "").split()).strip()[:200]


def _extract_bookmarks(reader: Any) -> list[dict[str, Any]]:
    try:
        outline = reader.outline
    except Exception:
        return []
    if not outline:
        return []

    entries: list[dict[str, Any]] = []

    def walk(items: list[Any], level: int) -> None:
        for item in items:
            if len(entries) >= MAX_OUTLINE_ENTRIES:
                return
            if isinstance(item, list):
                walk(item, level + 1)
                continue
            title = _clean_title(str(getattr(item, "title", "") or ""))
            if not title:
                continue
            try:
                page = reader.get_destination_page_number(item)
            except Exception:
                continue
            if not isinstance(page, int) or page < 0:
                continue
            entries.append({"title": title, "page": page, "level": level})

    if isinstance(outline, list):
        walk(outline, 0)
    return entries


def _is_standalone_title_continuation(line: str) -> bool:
    s = line.strip()
    if not s or len(s) > 80 or s.endswith("."):
        return False
    low = s.lower()
    if any(low.startswith(p) for p in _BODY_NEXT_LINE_STARTERS):
        return False
    if _TOC_DOTTED_RE.search(s):
        return False
    # Likely a heading continuation if it starts with a letter and isn't a dense equation line.
    return s[0].isalpha()


def _parse_heading_line(line: str, next_line: str | None = None) -> tuple[str, str, int] | None:
    """Parse one candidate line into (kind, title, dot_depth) or None.

    kind is 'lecture', 'chapter', or 'section'.
    """
    s = " ".join(line.split()).strip()
    if not s or len(s) > MAX_HEADING_LINE_CHARS:
        return None
    if _TOC_DOTTED_RE.search(s) or _TRAILING_PAGE_NUM_RE.search(line):
        return None

    m = _LECTURE_CHAPTER_RE.match(s)
    if m:
        kind_word = m.group(1).capitalize()
        num = m.group(2)
        if m.group("bare_title"):
            bare = m.group("bare_title").strip()
            if bare.lower().startswith(_PROSE_STARTERS):
                return None
            # Require the original match for bare_title to be capitalized (since regex has IGNORECASE).
            orig_after = s[m.start("bare_title") :]
            if not orig_after or not orig_after[0].isupper():
                return None
            title = f"{kind_word} {num}: {bare}"
        elif m.group("sep_title"):
            title = f"{kind_word} {num}: {m.group('sep_title').strip()}"
        elif m.group("paren"):
            extra = f": {m.group('paren_title').strip()}" if m.group("paren_title") else ""
            title = f"{kind_word} {num} ({m.group('paren').strip()}){extra}"
        else:
            if next_line and _is_standalone_title_continuation(next_line):
                title = f"{kind_word} {num}: {' '.join(next_line.split()).strip()}"
            else:
                title = f"{kind_word} {num}"
        return (kind_word.lower(), _clean_title(title), 0)

    ms = _SECTION_RE.match(s)
    if ms:
        prefix = "§" if ms.group(1) == "§" else "Section"
        num = ms.group(2)
        dot_depth = num.count(".")
        if ms.group("sep_title"):
            rest = ms.group("sep_title").strip()
            title = f"{prefix}{num}: {rest}" if prefix == "§" else f"Section {num}: {rest}"
        elif ms.group("bare_title"):
            bare = ms.group("bare_title").strip()
            if bare.lower().startswith(_PROSE_STARTERS):
                return None
            title = f"{prefix}{num} {bare}" if prefix == "§" else f"Section {num}: {bare}"
        else:
            title = f"{prefix}{num}" if prefix == "§" else f"Section {num}"
        return ("section", _clean_title(title), dot_depth)

    return None


def _finalize_headings(raw: list[tuple[str, str, int, int]]) -> list[dict[str, Any]]:
    """Assign hierarchical `level` values and deduplicate (title, page) pairs."""
    has_top = any(kind in ("lecture", "chapter") for kind, _, _, _ in raw)
    section_depths = [d for kind, _, _, d in raw if kind == "section"]
    min_section_depth = min(section_depths) if section_depths else 0
    entries: list[dict[str, Any]] = []
    seen: set[tuple[str, int]] = set()
    for kind, title, page, dot_depth in raw:
        if kind in ("lecture", "chapter"):
            level = 0
        else:
            rel_depth = max(0, dot_depth - min_section_depth)
            level = min(3, (1 if has_top else 0) + rel_depth)
        key = (title.lower(), page)
        if key in seen:
            continue
        seen.add(key)
        entries.append({"title": title, "page": max(0, int(page)), "level": level})
        if len(entries) >= MAX_OUTLINE_ENTRIES:
            break
    return entries


def extract_headings_from_pages(pages: list[tuple[int, str]]) -> list[dict[str, Any]]:
    """Scan `(page_index, text)` pairs for Lecture / Chapter / Section / § headings."""
    raw: list[tuple[str, str, int, int]] = []
    for page_idx, text in pages:
        if not text:
            continue
        lines = text.splitlines()
        for i, line in enumerate(lines):
            next_non_empty: str | None = None
            for nxt in lines[i + 1 : i + 3]:
                if nxt.strip():
                    next_non_empty = nxt
                    break
            parsed = _parse_heading_line(line, next_non_empty)
            if parsed is not None:
                kind, title, dot_depth = parsed
                raw.append((kind, title, page_idx, dot_depth))
    return _finalize_headings(raw)


def extract_outline_from_text(outline_text: str) -> list[dict[str, Any]]:
    """Parse pasted outline / TOC text or extracted heading text into outline entries."""
    raw: list[tuple[str, str, int, int]] = []
    current_page = 0
    for line in (outline_text or "").splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        pm = _OUTLINE_PAGE_MARKER_RE.match(stripped)
        if pm:
            current_page = max(0, int(pm.group(1)) - 1)
            continue

        page = current_page
        candidate = stripped
        lm = _OUTLINE_LINE_PAGE_RE.match(stripped)
        if lm:
            candidate = lm.group("title").strip().rstrip(".").strip()
            page = max(0, int(lm.group("page")) - 1)

        parsed = _parse_heading_line(candidate)
        if parsed is not None:
            kind, title, dot_depth = parsed
            raw.append((kind, title, page, dot_depth))

    if raw:
        return _finalize_headings(raw)

    # Fallback for plain TOC text without Lecture/Chapter/Section keywords (e.g. "1.1 Subgroups .... 4").
    fallback: list[dict[str, Any]] = []
    seen: set[tuple[str, int]] = set()
    current_page = 0
    for line in (outline_text or "").splitlines():
        if not line.strip():
            continue
        pm = _OUTLINE_PAGE_MARKER_RE.match(line.strip())
        if pm:
            current_page = max(0, int(pm.group(1)) - 1)
            continue
        indent = len(line) - len(line.lstrip(" \t"))
        lm = _OUTLINE_LINE_PAGE_RE.match(line.strip())
        if not lm:
            continue
        title = _clean_title(lm.group("title").rstrip("."))
        if not title:
            continue
        page = max(0, int(lm.group("page")) - 1)
        level = min(3, indent // 2)
        key = (title.lower(), page)
        if key in seen:
            continue
        seen.add(key)
        fallback.append({"title": title, "page": page, "level": level})
        if len(fallback) >= MAX_OUTLINE_ENTRIES:
            break
    return fallback


def extract_outline_from_pdf(pdf_path: Path) -> tuple[list[dict[str, Any]], str, int]:
    """Extract outline entries from a PDF file using pypdf bookmarks first, then heading scan."""
    if PdfReader is None:
        raise OutlineError(503, "pypdf_missing", "pypdf is not installed on this server")
    try:
        reader = PdfReader(str(pdf_path))
        page_count = len(reader.pages)
    except Exception as exc:
        raise OutlineError(400, "pdf_unreadable", f"could not open PDF: {exc}") from exc

    bookmarks = _extract_bookmarks(reader)
    if bookmarks:
        return bookmarks, "bookmarks", page_count

    pages_text: list[tuple[int, str]] = []
    for i, page in enumerate(reader.pages):
        try:
            txt = page.extract_text() or ""
        except Exception:
            txt = ""
        pages_text.append((i, txt))

    headings = extract_headings_from_pages(pages_text)
    return headings, ("headings" if headings else "none"), page_count
