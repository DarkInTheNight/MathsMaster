"""v0.27: example-sheet card mining, deck/schedule chat, and shared `proposed_cards` helpers.

Nothing here mutates cards: every addition, edit or schedule change is returned as a structured proposal
for the owner to approve on the iPad.
"""

from __future__ import annotations

import datetime as dt
import re
import time
from pathlib import Path
import tempfile
from typing import Any

from .proposed import CARD_FORMAT_RULES, _fold, _s, normalize_proposed_cards, pos_int
from .study import StudyAssistant, StudyError, _compact_front

MAX_SHEET_QUESTIONS = 60
MAX_MESSAGES = 30
MAX_DECK_CARDS = 4000
CATALOG_FULL_LIMIT = 400       # above this the catalog is compacted
CATALOG_COMPACT_LIMIT = 1500   # hard cap of cards listed even when compact
MAX_SCHEDULE_ACTIONS = 600
SCHEDULE_ACTIONS = (
    "set_due",
    "repeat_before",
    "pause",
    "resume",
    "full_course_only",
    "main_pool",
    "uninitialised",
    "clear_pass",
    "unclear_pass",
    "clear_spot_repeat",
    "star",
    "unstar",
)

# ------------------------------------------------------------------ example-sheet mining
MINE_SCHEMA = {
    "type": "object",
    "properties": {
        "cards": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "front": {"type": "string"},
                    "back": {"type": "string"},
                    "tags": {"type": "array", "items": {"type": "string"}},
                    "source_question": {"type": "string"},
                    "why_important": {"type": "string"},
                },
                "required": ["front", "back", "source_question", "why_important"],
            },
        },
        "summary": {"type": "string"},
    },
    "required": ["cards", "summary"],
}


def mine_prompt(course_name: str, sheet_name: str, questions: list[dict], existing_fronts: list[str], pdf_file: str | None) -> str:
    parts = [
        f"# Task: mine example sheet \"{sheet_name}\" ({course_name}) for genuinely high-value flashcards",
        "You are a Cambridge Mathematical Tripos supervisor. Below are the sheet's questions, with a reference "
        "solution where one is cached. For a question with NO solution, first work it out privately so you know "
        "what it really proves.\n\n"
        "JUDGEMENT RULES (strict common sense):\n"
        "- Extract ONLY concepts worth knowing cold for the exam: equivalent characterisations, useful criteria/tests, "
        "important theorems or lemmas proven on the sheet, key definitions, standard techniques, instructive counterexamples.\n"
        "- Purely routine calculations produce NO cards. Return `\"cards\": []` if the sheet has nothing worth memorising; "
        "return several if it proves important results. Never pad.\n"
        "- Cards must stand alone (state the setting/hypotheses on the front). Reference solutions are one valid "
        "approach only.\n"
        "- Do NOT duplicate any existing card front listed below.\n"
        "- `source_question` = the question number the idea comes from; `why_important` = ONE line on why it matters for exams.\n"
        "- `tags`: 1-4 short lowercase topic tags.\n"
        + CARD_FORMAT_RULES,
    ]
    if pdf_file:
        parts.append(f"The sheet text was not extracted: open the sheet PDF `{pdf_file}` with Read and use its questions.")
    qs = []
    for q in questions:
        block = f"## Question {q['number']}\n{q['prompt_text'] or '(see PDF)'}"
        block += f"\n\nReference solution:\n{q['solution_text']}" if q["solution_text"] else "\n\n(No cached solution: solve it first.)"
        qs.append(block)
    if qs:
        parts.append("\n\n".join(qs))
    if existing_fronts:
        parts.append("Existing card fronts (do not duplicate):\n" + "\n".join(f"- {_compact_front(f, 160)}" for f in existing_fronts[:300]))
    parts.append('Return ONLY JSON: {"cards": [{"front": "...", "back": "...", "tags": ["..."], "source_question": "3", '
                 '"why_important": "..."}], "summary": "one sentence on what you found"}')
    return "\n\n".join(parts)


# ------------------------------------------------------------------ deck chat
DECK_SCHEMA = {
    "type": "object",
    "properties": {
        "reply": {"type": "string"},
        "proposed_new_cards": {"type": "array", "items": {
            "type": "object",
            "properties": {"front": {"type": "string"}, "back": {"type": "string"},
                           "kind": {"type": ["string", "null"]},
                           "tags": {"type": "array", "items": {"type": "string"}},
                           "lecture_number": {"type": ["integer", "null"]},
                           "source_page": {"type": ["integer", "null"]},
                           "section": {"type": ["string", "null"]},
                           "source_document": {"type": ["string", "null"]},
                           "starred": {"type": ["boolean", "null"]},
                           "pool_tier": {"type": ["string", "null"]},
                           "course_order": {"type": ["integer", "null"], "minimum": 1},
                           "insert_after_card_id": {"type": ["string", "null"]},
                           "insert_before_card_id": {"type": ["string", "null"]},
                           "target_course_id": {"type": ["string", "null"]},
                           "target_course_name": {"type": ["string", "null"]}},
            "required": ["front", "back"]}},
        "proposed_reorder": {"type": "object", "properties": {
            "summary": {"type": "string"},
            "moves": {"type": "array", "items": {
                "type": "object",
                "properties": {"card_id": {"type": "string"},
                               "course_order": {"type": ["integer", "null"], "minimum": 1},
                               "before_card_id": {"type": ["string", "null"]},
                               "after_card_id": {"type": ["string", "null"]},
                               "reason": {"type": "string"}},
                "required": ["card_id"]}}},
            "required": ["summary", "moves"]},
        "proposed_edits": {"type": "array", "items": {
            "type": "object",
            "properties": {"card_id": {"type": "string"},
                           "new_front": {"type": ["string", "null"]},
                           "new_back": {"type": ["string", "null"]},
                           "kind": {"type": ["string", "null"]},
                           "set_tags": {"type": ["array", "null"], "items": {"type": "string"}},
                           "add_tags": {"type": "array", "items": {"type": "string"}},
                           "remove_tags": {"type": "array", "items": {"type": "string"}},
                           "lecture_number": {"type": ["integer", "null"]},
                           "clear_lecture": {"type": ["boolean", "null"]},
                           "source_page": {"type": ["integer", "null"]},
                           "section": {"type": ["string", "null"]},
                           "source_document": {"type": ["string", "null"]},
                           "clear_source": {"type": ["boolean", "null"]},
                           "starred": {"type": ["boolean", "null"]},
                           "flagged": {"type": ["boolean", "null"]},
                           "pool_tier": {"type": ["string", "null"]},
                           "target_course_id": {"type": ["string", "null"]},
                           "target_course_name": {"type": ["string", "null"]},
                           "reason": {"type": "string"}},
            "required": ["card_id", "reason"]}},
        "proposed_schedule": {"type": "object", "properties": {
            "summary": {"type": "string"},
            "actions": {"type": "array", "items": {
                "type": "object",
                "properties": {"card_id": {"type": "string"},
                               "action": {"type": "string", "enum": list(SCHEDULE_ACTIONS)},
                               "due_date": {"type": ["string", "null"]},
                               "target_date": {"type": ["string", "null"]},
                               "target_reps": {"type": ["integer", "null"]},
                               "reason": {"type": "string"}},
                "required": ["card_id", "action"]}}},
            "required": ["summary", "actions"]},
        "proposed_deletes": {"type": "array", "items": {
            "type": "object",
            "properties": {"card_id": {"type": "string"}, "reason": {"type": "string"}},
            "required": ["card_id"]}},
        "proposed_deck_settings": {"type": "object", "properties": {
            "summary": {"type": "string"},
            "course_id": {"type": ["string", "null"]},
            "apply_globally": {"type": ["boolean", "null"]},
            "mark_initialised": {"type": ["boolean", "null"]},
            "target_passes": {"type": ["integer", "null"], "minimum": 1, "maximum": 20},
            "target_date": {"type": ["string", "null"]},
            "current_pass": {"type": ["integer", "null"], "minimum": 1},
            "reset_current_pass": {"type": ["boolean", "null"]},
            "reset_passes": {"type": ["boolean", "null"]}}},
    },
    "required": ["reply"],
}


def format_catalog(cards: list[dict]) -> str:
    """Compact card catalogue; large decks are summarised per lecture so the prompt stays fast."""
    def line(c: dict, front_len: int) -> str:
        bits = [f"id={c['id']}"]
        if c.get("course_order") is not None:
            bits.append(f"#{c['course_order']}")
        if c.get("lecture_number") is not None:
            bits.append(f"L{c['lecture_number']}")
        if c.get("label"):
            bits.append(str(c["label"]))
        if c.get("pool_tier"):
            bits.append(str(c["pool_tier"]))
        if c.get("suspended"):
            bits.append("PAUSED")
        if c.get("starred"):
            bits.append("★")
        if c.get("flagged"):
            bits.append("FLAG")
        if c.get("cleared_current_pass"):
            bits.append("CLEARED")
        if c.get("spot_repeat_due"):
            bits.append(f"spot {c['spot_repeat_due']}")
        elif c.get("due_date"):
            bits.append(f"due {c['due_date']}")
        return f"- [{' | '.join(bits)}] {_compact_front(c.get('front') or '', front_len)}"

    if len(cards) <= CATALOG_FULL_LIMIT:
        lines = []
        for c in cards:
            lines.append(line(c, 200) + f"\n    back: {_compact_front(c.get('back') or '', 160)}")
        return "\n".join(lines)
    by_lec: dict[Any, int] = {}
    for c in cards:
        by_lec[c.get("lecture_number")] = by_lec.get(c.get("lecture_number"), 0) + 1
    summary = ", ".join(f"L{k if k is not None else '?'}: {v}" for k, v in sorted(by_lec.items(), key=lambda kv: (kv[0] is None, kv[0] or 0)))
    shown = cards[:CATALOG_COMPACT_LIMIT]
    omitted = len(cards) - len(shown)
    text = f"(Large deck of {len(cards)} cards, compacted. Cards per lecture: {summary})\n" + "\n".join(line(c, 90) for c in shown)
    if omitted:
        text += f"\n(+{omitted} more cards not listed; use only the ids shown.)"
    return text


def deck_prompt(
    course_name: str | None,
    messages: list[dict],
    cards: list[dict],
    events: list[dict],
    today: str,
    mastery_context: dict | None = None,
    other_courses: list[dict] | None = None,
) -> str:
    scope = f"the course \"{course_name}\"" if course_name else "the student's whole deck"
    convo = "\n".join(f"{m['role'].upper()}: {m['content']}" for m in messages[-MAX_MESSAGES:])
    ev = "\n".join(f"- {e['date']}: {e['title']} ({e['kind']})" for e in events[:60]) or "(none)"
    parts = [
        f"# Task: Antigravity deck & Exam Mastery assistant for {scope}. Today is {today}.",
        "You help a Cambridge Part IB student manage flashcards and Two-Phase Exam Mastery. Reply conversationally and concisely in `reply` "
        "(clean Markdown + MathJax `\\( \\)`, never `$`, NEVER raw HTML tags in `reply`; HTML is only for card front/back). You NEVER change cards yourself: you only PROPOSE, and the "
        "student approves each proposal with one tap (with full 1-tap Undo). Propose changes whenever asked OR when an error, omission, split, metadata fix, pool-tier change, or schedule change is obvious from the student's message. Clearly explain in `reply` what changes you are proposing and why.\n\n"
        "- `proposed_new_cards`: add/split cards. Optional `kind`, `lecture_number`, `source_page`, `section`, `starred`, `pool_tier`, `tags`, `course_order`, `insert_after_card_id`, `insert_before_card_id`, `target_course_id`. " + CARD_FORMAT_RULES + "\n"
        "- `proposed_reorder`: reorder/move existing cards using `course_order`, `before_card_id`, or `after_card_id`.\n"
        "- `proposed_edits`: edit content AND/OR metadata on existing cards (`new_front`/`new_back` are OPTIONAL — omit or leave null for metadata-only edits!). Supports `kind` (`Definition`/`Theorem`/`Practice`/`Synthesis`/`Other`/`Bookwork`/`Rider`), `set_tags`, `add_tags`, `remove_tags`, `lecture_number`, `clear_lecture`, `source_page`, `section`, `source_document`, `clear_source`, `starred`, `flagged`, `pool_tier` (`main_pool` | `full_course_only` | `uninitialised`), `target_course_id`/`target_course_name`.\n"
        "- `proposed_schedule`: per-card actions in `set_due | repeat_before | pause | resume | full_course_only | main_pool | uninitialised | clear_pass | unclear_pass | clear_spot_repeat | star | unstar`. (`pause` aliases `full_course_only`; `resume` aliases `main_pool`; `set_due` schedules a spot-repeat on `due_date`). All dates ISO YYYY-MM-DD.\n"
        "- `proposed_deletes`: soft-delete duplicate/obsolete cards to Trash (`card_id`, `reason`).\n"
        "- `proposed_deck_settings`: configure Two-Phase Exam Mastery lifecycle & goals (`mark_initialised`, `target_passes`, `target_date`, `current_pass`, `reset_current_pass`, `reset_passes`, `apply_globally`). Use `reset_current_pass: true` to restart the current pass from card #1 (clears current pass completion markers & unburies skipped cards without losing prior pass history). Use `reset_passes: true` (with `current_pass: 1`) ONLY for a full pass-cycle reset back to Pass 1. To unmark specific cards from the current pass, use `proposed_schedule` with `action: \"unclear_pass\"`.\n"
        "- Never invent card ids.",
    ]
    if mastery_context:
        parts.append(f"Current Exam Mastery state: {mastery_context}")
    if other_courses:
        parts.append("Other courses (for cross-course moves): " + ", ".join(f"{c['name']} ({c['id']})" for c in other_courses[:40]))
    parts += [
        f"Upcoming events:\n{ev}",
        f"Card catalogue ({len(cards)} cards):\n{format_catalog(cards)}",
        f"Conversation:\n{convo}",
        'Return ONLY JSON: {"reply": "...", "proposed_new_cards": [...], "proposed_edits": [...], '
        '"proposed_reorder": {"summary": "...", "moves": [...]}, '
        '"proposed_schedule": {"summary": "...", "actions": [...]}, '
        '"proposed_deletes": [...], "proposed_deck_settings": {...}} (omit empty proposals).',
    ]
    return "\n\n".join(parts)


def _iso(v: Any) -> str | None:
    if not isinstance(v, str):
        return None
    try:
        return dt.date.fromisoformat(v.strip()[:10]).isoformat()
    except ValueError:
        return None


def _opt_str_list(v: Any) -> list[str] | None:
    if not isinstance(v, list):
        return None
    return [str(t).strip() for t in v if isinstance(t, (str, int, float)) and str(t).strip()]


def normalize_deck_response(payload: dict, cards: list[dict]) -> dict:
    by_id = {c["id"]: c for c in cards}
    reply = _s(payload.get("reply"), 8000)

    new_cards = []
    for c in normalize_proposed_cards(payload.get("proposed_new_cards")):
        raw = next((r for r in payload["proposed_new_cards"] if isinstance(r, dict) and _s(r.get("front")) == c["front"]), {})
        ln = raw.get("lecture_number")
        sp = raw.get("source_page")
        after = raw.get("insert_after_card_id")
        before = raw.get("insert_before_card_id")
        item: dict[str, Any] = {
            "front": c["front"], "back": c["back"], "tags": c["tags"],
            "lecture_number": ln if isinstance(ln, int) and not isinstance(ln, bool) and ln > 0 else None,
            "course_order": c.get("course_order"),
            "insert_after_card_id": after if isinstance(after, str) and after in by_id else None,
        }
        if isinstance(before, str) and before in by_id:
            item["insert_before_card_id"] = before
        if isinstance(raw.get("kind"), str) and raw["kind"].strip():
            item["kind"] = raw["kind"].strip()
        if isinstance(sp, int) and not isinstance(sp, bool) and sp > 0:
            item["source_page"] = sp
        if isinstance(raw.get("section"), str) and raw["section"].strip():
            item["section"] = raw["section"].strip()
        if isinstance(raw.get("source_document"), str) and raw["source_document"].strip():
            item["source_document"] = raw["source_document"].strip()
        if isinstance(raw.get("starred"), bool):
            item["starred"] = raw["starred"]
        if isinstance(raw.get("pool_tier"), str) and raw["pool_tier"].strip():
            item["pool_tier"] = raw["pool_tier"].strip()
        if isinstance(raw.get("target_course_id"), str) and raw["target_course_id"].strip():
            item["target_course_id"] = raw["target_course_id"].strip()
        if isinstance(raw.get("target_course_name"), str) and raw["target_course_name"].strip():
            item["target_course_name"] = raw["target_course_name"].strip()
        new_cards.append(item)

    reorder = None
    rp = payload.get("proposed_reorder")
    if isinstance(rp, dict):
        moves, seen_m = [], set()
        for m in rp.get("moves") if isinstance(rp.get("moves"), list) else []:
            if not isinstance(m, dict):
                continue
            cid = m.get("card_id")
            pos = pos_int(m.get("course_order"))
            before = m.get("before_card_id") if isinstance(m.get("before_card_id"), str) and m.get("before_card_id") in by_id else None
            after = m.get("after_card_id") if isinstance(m.get("after_card_id"), str) and m.get("after_card_id") in by_id else None
            if not isinstance(cid, str) or cid not in by_id or cid in seen_m or (pos is None and before is None and after is None):
                continue
            seen_m.add(cid)
            mv: dict[str, Any] = {"card_id": cid, "course_order": pos or 0, "reason": _s(m.get("reason"), 300)}
            if before:
                mv["before_card_id"] = before
            if after:
                mv["after_card_id"] = after
            moves.append(mv)
        if moves:
            reorder = {"summary": _s(rp.get("summary"), 400) or f"Move {len(moves)} cards", "moves": moves}

    edits, seen = [], set()
    for e in payload.get("proposed_edits") if isinstance(payload.get("proposed_edits"), list) else []:
        if not isinstance(e, dict):
            continue
        cid = e.get("card_id")
        card = by_id.get(cid) if isinstance(cid, str) else None
        if card is None or cid in seen:
            continue
        nf = _s(e.get("new_front")) if isinstance(e.get("new_front"), str) else ""
        nb = _s(e.get("new_back")) if isinstance(e.get("new_back"), str) else ""
        text_changed = (bool(nf) and nf != card["front"]) or (bool(nb) and nb != card["back"])

        meta: dict[str, Any] = {}
        if isinstance(e.get("kind"), str) and e["kind"].strip():
            meta["kind"] = e["kind"].strip()
        if (st := _opt_str_list(e.get("set_tags"))) is not None:
            meta["set_tags"] = st
        if (at := _opt_str_list(e.get("add_tags"))):
            meta["add_tags"] = at
        if (rt := _opt_str_list(e.get("remove_tags"))):
            meta["remove_tags"] = rt
        if isinstance(e.get("lecture_number"), int) and not isinstance(e.get("lecture_number"), bool) and e["lecture_number"] >= 0:
            meta["lecture_number"] = e["lecture_number"]
        if isinstance(e.get("clear_lecture"), bool) and e["clear_lecture"]:
            meta["clear_lecture"] = True
        if isinstance(e.get("source_page"), int) and not isinstance(e.get("source_page"), bool) and e["source_page"] > 0:
            meta["source_page"] = e["source_page"]
        if isinstance(e.get("section"), str) and e["section"].strip():
            meta["section"] = e["section"].strip()
        if isinstance(e.get("source_document"), str) and e["source_document"].strip():
            meta["source_document"] = e["source_document"].strip()
        if isinstance(e.get("clear_source"), bool) and e["clear_source"]:
            meta["clear_source"] = True
        if isinstance(e.get("starred"), bool):
            meta["starred"] = e["starred"]
        if isinstance(e.get("flagged"), bool):
            meta["flagged"] = e["flagged"]
        if isinstance(e.get("pool_tier"), str) and e["pool_tier"].strip():
            meta["pool_tier"] = e["pool_tier"].strip()
        if isinstance(e.get("target_course_id"), str) and e["target_course_id"].strip():
            meta["target_course_id"] = e["target_course_id"].strip()
        if isinstance(e.get("target_course_name"), str) and e["target_course_name"].strip():
            meta["target_course_name"] = e["target_course_name"].strip()

        if not text_changed and not meta:
            continue
        seen.add(cid)
        item = {
            "card_id": cid,
            "old_front": card["front"],
            "new_front": nf if text_changed else "",
            "old_back": card["back"],
            "new_back": nb if text_changed else "",
            "reason": _s(e.get("reason"), 500),
        }
        item.update(meta)
        edits.append(item)

    schedule = None
    sp = payload.get("proposed_schedule")
    if isinstance(sp, dict):
        actions, seen_a = [], set()
        for a in sp.get("actions") if isinstance(sp.get("actions"), list) else []:
            if not isinstance(a, dict):
                continue
            cid, kind = a.get("card_id"), a.get("action")
            if not isinstance(cid, str) or cid not in by_id or kind not in SCHEDULE_ACTIONS or (cid, kind) in seen_a:
                continue
            due, target = _iso(a.get("due_date")), _iso(a.get("target_date"))
            reps = a.get("target_reps")
            reps = reps if isinstance(reps, int) and not isinstance(reps, bool) and 1 <= reps <= 20 else None
            if kind == "set_due" and not due:
                continue
            if kind == "repeat_before" and not (target and reps):
                continue
            seen_a.add((cid, kind))
            actions.append({"card_id": cid, "action": kind, "due_date": due, "target_date": target,
                            "target_reps": reps, "reason": _s(a.get("reason"), 300)})
            if len(actions) >= MAX_SCHEDULE_ACTIONS:
                break
        if actions:
            schedule = {"summary": _s(sp.get("summary"), 400) or f"{len(actions)} schedule changes", "actions": actions}

    deletes, seen_d = [], set()
    for d in payload.get("proposed_deletes") if isinstance(payload.get("proposed_deletes"), list) else []:
        if not isinstance(d, dict):
            continue
        cid = d.get("card_id")
        if not isinstance(cid, str) or cid not in by_id or cid in seen_d:
            continue
        seen_d.add(cid)
        deletes.append({"card_id": cid, "reason": _s(d.get("reason"), 300)})

    deck_settings = None
    ds = payload.get("proposed_deck_settings")
    if isinstance(ds, dict):
        parsed_ds: dict[str, Any] = {}
        if isinstance(ds.get("course_id"), str) and ds["course_id"].strip():
            parsed_ds["course_id"] = ds["course_id"].strip()
        if isinstance(ds.get("apply_globally"), bool):
            parsed_ds["apply_globally"] = ds["apply_globally"]
        if isinstance(ds.get("mark_initialised"), bool):
            parsed_ds["mark_initialised"] = ds["mark_initialised"]
        tp = ds.get("target_passes")
        if isinstance(tp, int) and not isinstance(tp, bool) and 1 <= tp <= 20:
            parsed_ds["target_passes"] = tp
        td = _iso(ds.get("target_date"))
        if td:
            parsed_ds["target_date"] = td
        cp = ds.get("current_pass")
        if isinstance(cp, int) and not isinstance(cp, bool) and cp >= 1:
            parsed_ds["current_pass"] = cp
        if isinstance(ds.get("reset_current_pass"), bool) and ds["reset_current_pass"]:
            parsed_ds["reset_current_pass"] = True
        if isinstance(ds.get("reset_passes"), bool) and ds["reset_passes"]:
            parsed_ds["reset_passes"] = True
        if any(k in parsed_ds for k in ("mark_initialised", "target_passes", "target_date", "current_pass", "reset_current_pass", "reset_passes")):
            parsed_ds["summary"] = _s(ds.get("summary"), 400) or "Update deck Exam Mastery settings"
            deck_settings = parsed_ds

    out: dict[str, Any] = {
        "reply": reply,
        "proposed_new_cards": new_cards,
        "proposed_edits": edits,
        "proposed_schedule": schedule,
        "proposed_reorder": reorder,
    }
    if deletes:
        out["proposed_deletes"] = deletes
    if deck_settings:
        out["proposed_deck_settings"] = deck_settings
    return out


# ------------------------------------------------------------------ assistant
async def mine_sheet(study: StudyAssistant, *, course_name: str, sheet_name: str, questions: list[dict],
                     existing_card_fronts: list[str], pdf_bytes: bytes | None = None) -> dict:
    if not questions and not pdf_bytes:
        raise StudyError(400, "empty_sheet", "provide questions or sheet_pdf_base64")
    if len(questions) > MAX_SHEET_QUESTIONS:
        raise StudyError(400, "too_many_questions", f"at most {MAX_SHEET_QUESTIONS} questions per request")
    qs = [{"number": str(q["number"]), "prompt_text": (q.get("prompt_text") or "").strip(),
           "solution_text": (q.get("solution_text") or "").strip() or None} for q in questions]
    started = time.monotonic()
    valid_numbers = {q["number"] for q in qs}
    with tempfile.TemporaryDirectory(prefix="mm-mine-") as tmp:
        root = Path(tmp)
        pdf_name = None
        if pdf_bytes:
            pdf_name = "sheet.pdf"
            (root / pdf_name).write_bytes(pdf_bytes)
        needs_solve = pdf_name is not None or any(not q["solution_text"] for q in qs)
        prompt = mine_prompt(course_name, sheet_name, qs, existing_card_fronts, pdf_name)
        lane, payload = await study._run_lane_json(
            "jobs" if needs_solve else "threads", prompt, root, tools="Read" if pdf_name else "",
            schema=MINE_SCHEMA,
            timeout_s=max(study.settings.study_timeout_s, study.settings.reasoning_timeout_s) if needs_solve else study.settings.study_timeout_s,
        )
    cards = []
    base = normalize_proposed_cards(payload.get("cards"), existing_card_fronts, limit=40)
    raws = {_fold(_s(r.get("front"))): r for r in payload.get("cards", []) if isinstance(r, dict)}
    for c in base:
        raw = raws.get(_fold(c["front"]), {})
        sq = _s(raw.get("source_question"), 40)
        if valid_numbers and sq and sq not in valid_numbers:
            m = re.search(r"\d+[a-z]?", sq)
            sq = m.group(0) if m and m.group(0) in valid_numbers else sq
        cards.append({"front": c["front"], "back": c["back"], "tags": c["tags"], "source_sheet": sheet_name,
                      "source_question": sq, "why_important": _s(raw.get("why_important"), 300)})
    summary = _s(payload.get("summary"), 600) or (f"{len(cards)} card(s) proposed" if cards else "No exam-worthy concepts to add from this sheet.")
    return {"cards": cards, "summary": summary, "provider": lane.provider, "model": lane.model,
            "durationMs": int(round((time.monotonic() - started) * 1000))}


async def deck_chat(
    study: StudyAssistant,
    *,
    course_name: str | None,
    messages: list[dict],
    cards: list[dict],
    events: list[dict],
    today: str,
    mastery_context: dict | None = None,
    other_courses: list[dict] | None = None,
) -> dict:
    if not messages or messages[-1]["role"] != "user" or not messages[-1]["content"].strip():
        raise StudyError(400, "bad_messages", "the last message must be a non-empty user message")
    if len(cards) > MAX_DECK_CARDS:
        raise StudyError(400, "too_many_cards", f"at most {MAX_DECK_CARDS} cards per request")
    iso_today = _iso(today)
    if not iso_today:
        raise StudyError(400, "bad_today", "today must be an ISO date (YYYY-MM-DD)")
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="mm-deck-") as tmp:
        lane, payload = await study._run_lane_json(
            "threads",
            deck_prompt(course_name, messages, cards, events, iso_today,
                        mastery_context=mastery_context, other_courses=other_courses),
            Path(tmp), tools="",
            schema=DECK_SCHEMA, timeout_s=study.settings.study_timeout_s,
        )
    out = normalize_deck_response(payload, cards)
    if not out["reply"]:
        raise StudyError(502, "bad_output", "AI response missing reply")
    out.update(provider=lane.provider, model=lane.model, durationMs=int(round((time.monotonic() - started) * 1000)))
    return out
