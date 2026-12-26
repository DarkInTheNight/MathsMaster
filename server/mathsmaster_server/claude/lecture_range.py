"""Incremental lecture-range card generation (v0.25).

A `generate_cards` job may carry `lecture_number`, `lecture_title`, `page_start`, `page_end` (1-indexed,
inclusive, pages of the unified course PDF) and `existing_card_fronts`. The server then:

* slices every in-scope PDF to just those pages (`pypdf`), so the AI only reads the new lecture(s);
* tells the AI to report pages relative to the excerpt, and afterwards shifts every card's
  `source.page` by `page_start - 1` so it matches the full PDF, restoring the real document name;
* tags every card with `lectureNumber` (and `lecture`).

Both snake_case and camelCase param spellings are accepted; they are normalised to camelCase.
"""

from __future__ import annotations

import re
from pathlib import Path

from ..util import BadPath, resolve_under

MAX_EXISTING_FRONTS = 300
MAX_FRONT_CHARS = 140
MAX_FRONTS_BLOCK_CHARS = 30_000
RANGE_DIR = "_range"

_ALIASES = {
    "lectureNumber": ("lecture_number", "lectureNumber"),
    "lectureTitle": ("lecture_title", "lectureTitle"),
    "pageStart": ("page_start", "pageStart"),
    "pageEnd": ("page_end", "pageEnd"),
    "existingCardFronts": ("existing_card_fronts", "existingCardFronts"),
}
_TAG = re.compile(r"<[^>]*>")


class RangeError(ValueError):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code, self.message = code, message


def _int(v, name: str) -> int | None:
    if v is None or v == "":
        return None
    if isinstance(v, bool) or not isinstance(v, (int, float, str)):
        raise RangeError("bad_range", f"{name} must be an integer")
    try:
        f = float(v)
    except ValueError:
        raise RangeError("bad_range", f"{name} must be an integer") from None
    if f != int(f):
        raise RangeError("bad_range", f"{name} must be an integer")
    return int(f)


def normalize_params(params: dict) -> dict:
    """Return params with the range fields normalised to camelCase (snake_case removed). Raises RangeError."""
    out = dict(params)
    got: dict = {}
    for canon, names in _ALIASES.items():
        for n in names:
            if n in out:
                v = out.pop(n)
                if got.get(canon) is None:
                    got[canon] = v
    ln = _int(got.get("lectureNumber"), "lecture_number")
    ps = _int(got.get("pageStart"), "page_start")
    pe = _int(got.get("pageEnd"), "page_end")
    if ln is not None:
        out["lectureNumber"] = ln
    title = got.get("lectureTitle")
    if isinstance(title, str) and title.strip():
        out["lectureTitle"] = title.strip()[:200]
    if ps is None and pe is not None:
        ps = 1  # a lone page_end means "from the start"
    if ps is not None:
        if ps < 1:
            raise RangeError("bad_range", "page_start must be >= 1")
        if pe is not None and pe < ps:
            raise RangeError("bad_range", "page_end must be >= page_start")
        out["pageStart"] = ps
        if pe is not None:
            out["pageEnd"] = pe
    fronts = got.get("existingCardFronts")
    if fronts is not None:
        if not isinstance(fronts, list):
            raise RangeError("bad_range", "existing_card_fronts must be a list of strings")
        out["existingCardFronts"] = [str(f) for f in fronts if isinstance(f, (str, int, float))][:5000]
    return out


def has_range(params: dict) -> bool:
    return isinstance(params.get("pageStart"), int)


def compact_fronts(fronts: list[str]) -> list[str]:
    """Plain-text, de-duplicated, truncated fronts; keeps the most recent MAX_EXISTING_FRONTS within a size budget."""
    seen: set[str] = set()
    cleaned: list[str] = []
    for f in fronts:
        t = " ".join(_TAG.sub(" ", str(f)).split())
        if not t or t in seen:
            continue
        seen.add(t)
        cleaned.append(t[:MAX_FRONT_CHARS] + ("…" if len(t) > MAX_FRONT_CHARS else ""))
    cleaned = cleaned[-MAX_EXISTING_FRONTS:]
    while cleaned and sum(len(c) + 3 for c in cleaned) > MAX_FRONTS_BLOCK_CHARS:
        cleaned.pop(0)
    return cleaned


def range_block(params: dict) -> str:
    """Prompt section for a lecture-range job ('' for ordinary jobs)."""
    ln, title = params.get("lectureNumber"), params.get("lectureTitle")
    if not (has_range(params) or ln is not None or params.get("existingCardFronts")):
        return ""
    lines = ["# Incremental lecture range"]
    if ln is not None or title:
        name = " ".join(x for x in (f"Lecture {ln}" if ln is not None else "", f"— {title}" if title else "") if x)
        lines.append(f"Generate cards ONLY for the newly added lecture: {name}.")
    if has_range(params):
        ps, pe = params["pageStart"], params.get("pageEnd")
        span = f"pages {ps}–{pe}" if pe else f"pages {ps} onwards"
        if params.get("rangeSlices"):
            lines.append(
                f"The documents listed are EXCERPTS holding only {span} of the full course PDF. Report every "
                "`source.page` RELATIVE TO THE EXCERPT (its first page is page 1); the server shifts them to full-PDF "
                f"numbers (+{ps - 1}). Do not make cards from anything outside the excerpt."
            )
        else:
            lines.append(f"Only make cards from {span} of the notes.")
    if ln is not None:
        lines.append(f"Every card's `lecture` must be {ln}.")
    lines.append("Output cards in strict chronological order, following the order of the notes (earliest page first).")
    fronts = compact_fronts(params.get("existingCardFronts") or [])
    if fronts:
        lines.append(
            "Cards that ALREADY exist for this course (do NOT duplicate or re-word any of these; skip topics they cover):\n"
            + "\n".join(f"- {f}" for f in fronts)
        )
    return "\n\n".join(lines)


def slice_documents(course_dir: Path, params: dict, job_id: str, *, ws_root: Path | None = None) -> dict:
    """Write page-range excerpts of the in-scope PDFs; return params updated with `documents` and `rangeSlices`.

    Slices are staged under `<ws_root>/runs/<job_id>/range/` (isolated per run so concurrent
    `workspaces.prepare()` calls cannot delete them under a running job, and cleaned up with the run dir).
    Raises RangeError when nothing in scope has pages in the range.
    """
    from pypdf import PdfReader, PdfWriter  # required dependency

    ps, pe = params["pageStart"], params.get("pageEnd")
    original = params.get("rangeDocuments") or params.get("documents") or []
    if original:
        cands = [d for d in original if isinstance(d, str)]
    else:
        cands = sorted(
            p.relative_to(course_dir).as_posix() for p in course_dir.rglob("*")
            if p.suffix.lower() == ".pdf" and p.is_file()
            and not any(part.startswith((".", "_")) for part in p.relative_to(course_dir).parts)
        )
    if ws_root is not None:
        out_dir = ws_root / "runs" / job_id / "range"
        rel_prefix = f"runs/{job_id}/range"
    else:
        out_dir = course_dir / RANGE_DIR
        rel_prefix = RANGE_DIR
    out_dir.mkdir(parents=True, exist_ok=True)
    slices: dict[str, dict] = {}
    for rel in cands:
        if not rel.lower().endswith(".pdf"):
            continue
        try:
            src = resolve_under(course_dir, rel)
        except BadPath:
            continue
        if not src.is_file():
            continue
        try:
            reader = PdfReader(str(src))
            total = len(reader.pages)
            end = min(pe or total, total)
            if ps > total or end < ps:
                continue
            w = PdfWriter()
            for i in range(ps - 1, end):
                w.add_page(reader.pages[i])
            filename = f"{job_id}-{len(slices)}-p{ps}-{end}.pdf"
            dest_rel = f"{rel_prefix}/{filename}"
            with open(out_dir / filename, "wb") as fh:
                w.write(fh)
        except Exception as exc:  # unreadable/encrypted PDF
            raise RangeError("pdf_unreadable", f"couldn't slice {rel}: {exc}") from exc
        slices[dest_rel] = {"document": rel, "offset": ps - 1, "pages": end - ps + 1}
    if not slices:
        raise RangeError("bad_range", f"no PDF in scope has pages {ps}–{pe or 'end'}")
    return {**params, "rangeDocuments": original or [v["document"] for v in slices.values()],
            "documents": list(slices), "rangeSlices": slices}


def apply_range_to_cards(cards: list, params: dict) -> None:
    """Shift excerpt page numbers to full-PDF numbers, restore document names, tag lectureNumber."""
    slices = params.get("rangeSlices") or {}
    ln = params.get("lectureNumber")
    for card in cards:
        if not isinstance(card, dict):
            continue
        src = card.get("source")
        if isinstance(src, dict) and slices:
            info = slices.get(src.get("document"))
            if info is None and len(slices) == 1:
                info = next(iter(slices.values()))
            if info is not None:
                src["document"] = info["document"]
                page = src.get("page")
                if isinstance(page, (int, float)) and not isinstance(page, bool):
                    p = max(1, min(int(page), info["pages"])) + info["offset"]
                    src["page"] = p
                    card["sourcePage"] = p
        if ln is not None:
            card["lectureNumber"] = ln
            card["lecture"] = ln
