"""`POST /v1/cards/link-notes`: map existing flashcards onto the lecture/page/section they came from.

Read-only with respect to the cards: only a `{links: [...]}` mapping comes back; card fronts/backs and review
history are never touched. Cards go to the AI in chunks of `CHUNK_SIZE` (so a big deck never overflows the prompt),
each chunk alongside the same compact page index. The model's JSON is sanitised: unknown ids dropped, every input
card id kept, `source_page` snapped to a real page, the lecture taken from that page, confidence clamped, and
`suggested_order` recomputed globally in lecture/page order. Chunks the model garbles fall back to a word-overlap
heuristic (low confidence).
"""

from __future__ import annotations

import json
import logging
import math
import re
import time
from pathlib import Path
import tempfile

from .study import StudyAssistant, StudyError

log = logging.getLogger("mathsmaster.linking")

CHUNK_SIZE = 40
MAX_CARDS = 1000
MAX_PAGES = 2000
EXCERPT_CHARS = 220
CARD_SIDE_CHARS = 200
PAGE_INDEX_BUDGET = 90_000

LINK_SCHEMA = {
    "type": "object",
    "properties": {
        "links": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "card_id": {"type": "string"},
                    "lecture_number": {"type": ["integer", "null"]},
                    "lecture_title": {"type": ["string", "null"]},
                    "source_page": {"type": ["integer", "null"]},
                    "section": {"type": ["string", "null"]},
                    "confidence": {"type": "number"},
                    "suggested_order": {"type": ["integer", "null"]},
                },
                "required": ["card_id", "source_page", "confidence"],
            },
        }
    },
    "required": ["links"],
}

_TAG = re.compile(r"<[^>]*>")
_MATH = re.compile(r"\\\(|\\\)|\\\[|\\\]")
_HEADING = re.compile(
    r"^(?:(?:\d+(?:\.\d+)*\.?\s+\S.*)|(?:(?:Theorem|Lemma|Proposition|Corollary|Definition|Example|Remark|Proof|Claim)\b.*))$",
    re.I,
)
_WORD = re.compile(r"[A-Za-z]{4,}")


def plain(text: str, limit: int = CARD_SIDE_CHARS) -> str:
    t = " ".join(_MATH.sub(" ", _TAG.sub(" ", text or "")).split())
    return t[:limit] + ("…" if len(t) > limit else "")


def page_headings(text: str, limit: int = 3) -> list[str]:
    out: list[str] = []
    for line in (text or "").splitlines():
        line = " ".join(line.split())
        if 3 <= len(line) <= 90 and _HEADING.match(line):
            out.append(line)
            if len(out) >= limit:
                break
    return out


def format_page_index(pages: list[dict]) -> str:
    excerpt = EXCERPT_CHARS
    while True:
        lines = []
        for p in pages:
            lec = ""
            if p.get("lecture_number") is not None:
                lec = f"L{p['lecture_number']}"
            if p.get("lecture_title"):
                lec = (lec + " " if lec else "") + f"“{str(p['lecture_title'])[:80]}”"
            heads = "; ".join(page_headings(p.get("text", "")))
            body = plain(p.get("text", ""), excerpt)
            lines.append(f"p{p['page']} | {lec or '-'} | {heads or '-'} | {body}")
        text = "\n".join(lines)
        if len(text) <= PAGE_INDEX_BUDGET or excerpt <= 40:
            return text
        excerpt = max(40, excerpt // 2)


def format_cards(cards: list[dict]) -> str:
    return "\n".join(f"- {c['id']} | Q: {plain(c.get('front', ''))} | A: {plain(c.get('back', ''), 120)}" for c in cards)


def chunked(items: list, size: int = CHUNK_SIZE) -> list[list]:
    return [items[i:i + size] for i in range(0, len(items), size)] or [[]]


def link_prompt(course_name: str, page_index: str, cards: list[dict]) -> str:
    return (
        f"# Task: link existing flashcards to lecture notes — {course_name}\n\n"
        "You are matching a Cambridge maths student's EXISTING flashcards to the page of the lecture notes they come from.\n\n"
        f"Page index (`page | lecture | headings | excerpt`; `page` is the 1-indexed page of the unified course PDF):\n{page_index}\n\n"
        f"Cards (`id | Q front | A back`):\n{format_cards(cards)}\n\n"
        "Rules:\n"
        "- For EVERY card, return one entry with the page where its definition/theorem/proof/example appears, using the page index.\n"
        "- `source_page` must be a page number from the index; `lecture_number`/`lecture_title` those of that page.\n"
        "- `section` is a short theorem/topic heading (e.g. `Commutators`); `confidence` is 0.0–1.0 "
        "(use a low value when unsure; use null `source_page` and 0 confidence if nothing matches).\n"
        "- `suggested_order` is the card's 1..N position if this chunk's cards were studied in the notes' lecture/page order.\n"
        "- ONLY use `card_id`s from the list; never invent ids. NEVER rewrite, correct or comment on card text.\n"
        "- Do not call any tools. Return ONLY JSON: "
        '{"links": [{"card_id": "...", "lecture_number": 3, "lecture_title": "...", "source_page": 14, '
        '"section": "...", "confidence": 0.9, "suggested_order": 1}]}'
    )


def _words(text: str) -> set[str]:
    return {w.lower() for w in _WORD.findall(text or "")}


def heuristic_links(cards: list[dict], pages: list[dict]) -> dict[str, dict]:
    page_words = [(p, _words(p.get("text", ""))) for p in pages]
    out: dict[str, dict] = {}
    for c in cards:
        cw = _words(plain(c.get("front", ""), 600) + " " + plain(c.get("back", ""), 600))
        if not cw:
            continue
        best, score = None, 0
        for p, pw in page_words:
            s = len(cw & pw)
            if s > score:
                best, score = p, s
        if best is not None and score >= 2:
            out[c["id"]] = {"page": best, "confidence": round(min(0.3, score / (len(cw) + 1)), 3), "section": None}
    return out


def _num(v, lo: float, hi: float, default: float) -> float:
    if isinstance(v, bool) or not isinstance(v, (int, float)) or math.isnan(v) or math.isinf(v):
        return default
    return max(lo, min(hi, float(v)))


def _get(d: dict, *names):
    for n in names:
        if n in d:
            return d[n]
    return None


def sanitize_chunk(payload, cards: list[dict], pages_by_no: dict[int, dict]) -> dict[str, dict] | None:
    """Validated {card_id: {page, section, confidence, model_order}}; None when the payload is unusable."""
    raw = payload.get("links") if isinstance(payload, dict) else None
    if not isinstance(raw, list):
        return None
    ids = {c["id"] for c in cards}
    page_nos = sorted(pages_by_no)
    out: dict[str, dict] = {}
    for idx, item in enumerate(raw):
        if not isinstance(item, dict):
            continue
        cid = _get(item, "card_id", "cardId", "id")
        if not isinstance(cid, str) or cid not in ids or cid in out:
            continue
        pg = _get(item, "source_page", "sourcePage", "page")
        conf = _num(item.get("confidence"), 0.0, 1.0, 0.0)
        if isinstance(pg, bool) or not isinstance(pg, (int, float)) or pg != pg or not page_nos:
            continue  # unmatched; treated as no link
        pg = int(pg)
        if pg not in pages_by_no:
            pg = min(page_nos, key=lambda n: (abs(n - pg), n))
            conf = min(conf, 0.5)
        sec = item.get("section")
        order = _get(item, "suggested_order", "suggestedOrder")
        out[cid] = {
            "page": pages_by_no[pg],
            "section": " ".join(sec.split())[:120] if isinstance(sec, str) and sec.strip() else None,
            "confidence": round(conf, 3),
            "model_order": order if isinstance(order, (int, float)) and not isinstance(order, bool) else idx,
        }
    return out


def assemble(cards: list[dict], found: dict[str, dict]) -> list[dict]:
    """One entry per input card (input order kept for ties), with suggested_order 1..N in lecture/page order."""
    def key(i_c):
        i, c = i_c
        f = found.get(c["id"])
        if f is None:
            return (1, 0, 0, i)
        return (0, f["page"]["page"], f["model_order"], i)

    ranked = sorted(enumerate(cards), key=key)
    order = {c["id"]: n for n, (_, c) in enumerate(ranked, start=1)}
    links = []
    for c in cards:
        f = found.get(c["id"])
        p = f["page"] if f else None
        title = p.get("lecture_title") if p else None
        links.append({
            "card_id": c["id"],
            "lecture_number": p.get("lecture_number") if p else None,
            "lecture_title": title if isinstance(title, str) and title else (f"Lecture {p['lecture_number']}" if p and p.get("lecture_number") is not None else None),
            "source_page": p["page"] if p else None,
            "section": f["section"] if f else None,
            "confidence": f["confidence"] if f else 0.0,
            "suggested_order": order[c["id"]],
        })
    return links


async def link_notes(study: StudyAssistant, course_name: str, cards: list[dict], pages: list[dict]) -> dict:
    if len(cards) > MAX_CARDS:
        raise StudyError(400, "too_many_cards", f"at most {MAX_CARDS} cards per request")
    if len(pages) > MAX_PAGES:
        raise StudyError(400, "too_many_pages", f"at most {MAX_PAGES} pages per request")
    seen: set[str] = set()
    cards = [c for c in cards if c["id"] not in seen and not seen.add(c["id"])]
    pages = sorted(pages, key=lambda p: p["page"])
    pages_by_no = {p["page"]: p for p in pages}
    started = time.monotonic()
    found: dict[str, dict] = {}
    provider = model = None
    fallbacks = 0
    if cards and pages:
        index = format_page_index(pages)
        for chunk in chunked(cards):
            with tempfile.TemporaryDirectory(prefix="mm-link-") as tmp:
                try:
                    lane, payload = await study._run_lane_json(
                        "fast", link_prompt(course_name, index, chunk), Path(tmp), tools="", schema=LINK_SCHEMA,
                        timeout_s=study.settings.study_timeout_s,
                    )
                    provider, model = lane.provider, lane.model
                except StudyError as exc:
                    if exc.code != "bad_output":
                        raise
                    payload = None
            part = sanitize_chunk(payload, chunk, pages_by_no)
            if part is None:
                log.warning("link-notes: malformed AI output; using heuristic for %d cards", len(chunk))
                fallbacks += 1
                part = {cid: {**h, "page": pages_by_no[h["page"]["page"]], "model_order": h["page"]["page"]}
                        for cid, h in heuristic_links(chunk, pages).items()}
            found.update(part)
    return {
        "provider": provider,
        "model": model,
        "durationMs": int(round((time.monotonic() - started) * 1000)),
        "heuristicChunks": fallbacks,
        "links": assemble(cards, found),
    }
