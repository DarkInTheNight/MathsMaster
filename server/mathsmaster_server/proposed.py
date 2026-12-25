"""Shared `proposed_cards` helpers (no dependencies on the study/coaching modules)."""

from __future__ import annotations

import re
from typing import Any

MAX_PROPOSED = 30

CARD_FORMAT_RULES = (
    "Card format: Anki-compatible HTML (`<b>`, `<i>`, `<br>`, `<ul>`, `<li>`) with MathJax `\\( … \\)` for inline and "
    "`\\[ … \\]` for display maths. NEVER use `$` or `$$` and never Markdown (`**`, `#`). Each card tests ONE "
    "idea; the front is a precise question or cloze-style prompt, the back is a concise complete answer."
)

PROPOSED_CARDS_INSTRUCTION = (
    "Only if the student asks to create/add a flashcard (e.g. 'add a flashcard about this', 'make a card for that "
    "lemma'), include a `proposed_cards` array of Anki-HTML+MathJax cards "
    '`[{"front": "...", "back": "...", "tags": ["..."], "source_ref": "...", "course_order": 12}]` (`source_ref` = where it came from, or null; `course_order` = optional 1-indexed position in the course deck, only when the student asks for a specific place). '
    "Otherwise omit `proposed_cards` or return `[]`. " + CARD_FORMAT_RULES
)

_CARD_ITEM = {
    "type": "object",
    "properties": {
        "front": {"type": "string"},
        "back": {"type": "string"},
        "tags": {"type": "array", "items": {"type": "string"}},
        "source_ref": {"type": ["string", "null"]},
        "course_order": {"type": ["integer", "null"], "minimum": 1},
    },
    "required": ["front", "back"],
}
PROPOSED_CARDS_PROP = {"type": "array", "items": _CARD_ITEM}


def with_proposed_cards(schema: dict) -> dict:
    """Copy of a JSON schema with the optional `proposed_cards` property added."""
    out = dict(schema)
    out["properties"] = {**schema["properties"], "proposed_cards": PROPOSED_CARDS_PROP}
    return out


def pos_int(v: Any) -> int | None:
    """Positive int (integral floats accepted, clamped to >= 1) or None."""
    if isinstance(v, bool):
        return None
    if isinstance(v, float) and v.is_integer():
        v = int(v)
    return max(1, v) if isinstance(v, int) else None


def _s(v: Any, limit: int = 4000) -> str:
    return v.strip()[:limit] if isinstance(v, str) else ""


def _tags(v: Any) -> list[str]:
    out: list[str] = []
    for t in v if isinstance(v, list) else []:
        t = _s(t, 60)
        if t and t not in out:
            out.append(t)
        if len(out) >= 8:
            break
    return out


def _fold(s: str) -> str:
    return re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", s)).strip().lower()


def normalize_proposed_cards(raw: Any, existing_fronts: list[str] | None = None, limit: int = MAX_PROPOSED) -> list[dict]:
    seen = {_fold(f) for f in existing_fronts or []}
    out: list[dict] = []
    for item in raw if isinstance(raw, list) else []:
        if not isinstance(item, dict):
            continue
        front, back = _s(item.get("front")), _s(item.get("back"))
        key = _fold(front)
        if not front or not back or key in seen:
            continue
        seen.add(key)
        ref = _s(item.get("source_ref"), 300) or None
        card = {"front": front, "back": back, "tags": _tags(item.get("tags")), "source_ref": ref}
        order = pos_int(item.get("course_order"))
        if order is not None:
            card["course_order"] = order
        out.append(card)
        if len(out) >= limit:
            break
    return out


