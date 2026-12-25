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
SCHEDULE_ACTIONS = ("set_due", "repeat_before", "pause", "resume")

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
                           "tags": {"type": "array", "items": {"type": "string"}},
                           "lecture_number": {"type": ["integer", "null"]},
                           "course_order": {"type": ["integer", "null"], "minimum": 1},
                           "insert_after_card_id": {"type": ["string", "null"]}},
            "required": ["front", "back"]}},
        "proposed_reorder": {"type": "object", "properties": {
            "summary": {"type": "string"},
            "moves": {"type": "array", "items": {
                "type": "object",
                "properties": {"card_id": {"type": "string"}, "course_order": {"type": "integer", "minimum": 1},
                               "reason": {"type": "string"}},
                "required": ["card_id", "course_order"]}}},
            "required": ["summary", "moves"]},
        "proposed_edits": {"type": "array", "items": {
            "type": "object",
            "properties": {"card_id": {"type": "string"}, "new_front": {"type": "string"},
                           "new_back": {"type": "string"}, "reason": {"type": "string"}},
            "required": ["card_id", "new_front", "new_back", "reason"]}},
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
        if c.get("due_date"):
            bits.append(f"due {c['due_date']}")
        if c.get("suspended"):
            bits.append("PAUSED")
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


def deck_prompt(course_name: str | None, messages: list[dict], cards: list[dict], events: list[dict], today: str) -> str:
    scope = f"the course \"{course_name}\"" if course_name else "the student's whole deck"
    convo = "\n".join(f"{m['role'].upper()}: {m['content']}" for m in messages[-MAX_MESSAGES:])
    ev = "\n".join(f"- {e['date']}: {e['title']} ({e['kind']})" for e in events[:60]) or "(none)"
    return "\n\n".join([
        f"# Task: Antigravity deck & schedule assistant for {scope}. Today is {today}.",
        "You help a Cambridge Part IB student manage flashcards. Reply conversationally and concisely in `reply` "
        "(clean Markdown + MathJax `\\( \\)`, never `$`, NEVER raw HTML tags in `reply`; HTML is only for card front/back). You NEVER change cards yourself: you only PROPOSE, and the "
        "student approves each proposal with one tap. Include a proposal field ONLY when requested or clearly useful.\n\n"
        "- `proposed_new_cards`: when asked to add cards. Never touches existing cards. Optional `lecture_number`, "
        "1-4 short lowercase `tags`. You CAN place a new card at an exact position: set `course_order` (1-indexed, the "
        "`#N` shown in the catalogue; later cards shift down) or `insert_after_card_id` (exact id from the catalogue) "
        "whenever the student asks (\"put it after card 14\") or a clear chronological slot exists in the course "
        "(e.g. right after the card for the prerequisite definition). Never claim you cannot set a card's position. " + CARD_FORMAT_RULES + "\n"
        "- `proposed_reorder`: when asked to reorder, move, sort or renumber existing cards (or to place an existing "
        "card at a position). `{\"summary\": \"...\", \"moves\": [{\"card_id\": \"<exact id>\", \"course_order\": <1-indexed "
        "target position>, \"reason\": \"...\"}]}`. Moves never change card text or review history; the app renumbers the "
        "deck to a contiguous 1..N. Only move cards that need moving.\n"
        "- `proposed_edits`: ONLY when asked to edit/improve existing cards. Use the exact `card_id` from the catalogue "
        "and give the full replacement `new_front` / `new_back` plus a short `reason`.\n"
        "- `proposed_schedule`: when asked to reschedule, prepare for an exam/supervision date, repeat lectures N times "
        "before a date, or pause/resume cards during a busy period. Give a human `summary` and concrete per-card "
        "`actions`, each with an exact `card_id` and `action` in set_due | repeat_before | pause | resume. "
        "set_due needs `due_date`; repeat_before needs `target_date` and `target_reps` (due_date = the first review); "
        "all dates ISO YYYY-MM-DD, on or after today, and resolved from the upcoming events when the student names one "
        "(e.g. \"Friday supervision\"). Only act on cards that match the request.\n"
        "- Never invent card ids.",
        f"Upcoming events:\n{ev}",
        f"Card catalogue ({len(cards)} cards):\n{format_catalog(cards)}",
        f"Conversation:\n{convo}",
        'Return ONLY JSON: {"reply": "...", "proposed_new_cards": [...], "proposed_edits": [...], '
        '"proposed_reorder": {"summary": "...", "moves": [...]}, '
        '"proposed_schedule": {"summary": "...", "actions": [...]}} (omit empty proposals).',
    ])


def _iso(v: Any) -> str | None:
    if not isinstance(v, str):
        return None
    try:
        return dt.date.fromisoformat(v.strip()[:10]).isoformat()
    except ValueError:
        return None


def normalize_deck_response(payload: dict, cards: list[dict]) -> dict:
    by_id = {c["id"]: c for c in cards}
    reply = _s(payload.get("reply"), 8000)

    new_cards = []
    for c in normalize_proposed_cards(payload.get("proposed_new_cards")):
        raw = next((r for r in payload["proposed_new_cards"] if isinstance(r, dict) and _s(r.get("front")) == c["front"]), {})
        ln = raw.get("lecture_number")
        after = raw.get("insert_after_card_id")
        new_cards.append({"front": c["front"], "back": c["back"], "tags": c["tags"],
                          "lecture_number": ln if isinstance(ln, int) and not isinstance(ln, bool) and ln > 0 else None,
                          "course_order": c.get("course_order"),
                          "insert_after_card_id": after if isinstance(after, str) and after in by_id else None})

    reorder = None
    rp = payload.get("proposed_reorder")
    if isinstance(rp, dict):
        moves, seen_m = [], set()
        for m in rp.get("moves") if isinstance(rp.get("moves"), list) else []:
            if not isinstance(m, dict):
                continue
            cid, pos = m.get("card_id"), pos_int(m.get("course_order"))
            if not isinstance(cid, str) or cid not in by_id or cid in seen_m or pos is None:
                continue
            seen_m.add(cid)
            moves.append({"card_id": cid, "course_order": pos, "reason": _s(m.get("reason"), 300)})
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
        nf, nb = _s(e.get("new_front")), _s(e.get("new_back"))
        if not nf or not nb or (nf == card["front"] and nb == card["back"]):
            continue
        seen.add(cid)
        edits.append({"card_id": cid, "old_front": card["front"], "new_front": nf, "old_back": card["back"],
                      "new_back": nb, "reason": _s(e.get("reason"), 500)})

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

    return {"reply": reply, "proposed_new_cards": new_cards, "proposed_edits": edits, "proposed_schedule": schedule,
            "proposed_reorder": reorder}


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


async def deck_chat(study: StudyAssistant, *, course_name: str | None, messages: list[dict], cards: list[dict],
                    events: list[dict], today: str) -> dict:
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
            "threads", deck_prompt(course_name, messages, cards, events, iso_today), Path(tmp), tools="",
            schema=DECK_SCHEMA, timeout_s=study.settings.study_timeout_s,
        )
    out = normalize_deck_response(payload, cards)
    if not out["reply"]:
        raise StudyError(502, "bad_output", "AI response missing reply")
    out.update(provider=lane.provider, model=lane.model, durationMs=int(round((time.monotonic() - started) * 1000)))
    return out
