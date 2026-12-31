"""AI study helpers: topic card gathering, solve-first/cached theory matching, and Socratic hints.

* `POST /v1/cards/gather-topic` (`StudyAssistant.gather_topic`): given a topic name and up to
  1,000 compact card summaries, selects the relevant cards in study order and identifies missing
  concepts not yet covered by the deck. Runs on the fast lane (`gemini-4-hydrogen-low` / Claude).
* `POST /v1/sheets/theory-cards` (`StudyAssistant.sheet_theory_cards`):
  - If cached `solutions.json` exists for the sheet/question, uses its `keyTheorems` on the fast
    lane (`gemini-4-hydrogen-low`) for ~2 s theory-card matching.
  - Otherwise runs on the reasoning/jobs lane (`gemini-4-neon-medium` with `auto` fallback to
    `claude`) and instructs the model to internally work out a complete solution / proof outline
    first in its private reasoning (without spoiling it in `summary`) so it catches every
    non-obvious lemma, theorem, and trick used mid-proof.
* `POST /v1/sheets/hint` (`StudyAssistant.sheet_hint`): deeply Socratic multi-method hints
  (levels 1/2/3) that inspect the student's partial working (`attemptImage` / `studentMessage`)
  FIRST, respect and guide valid alternative proof methods, treat any cached AI solution strictly
  as a sanity-check reference (never a rigid script), and never spoil the full solution.
"""

from __future__ import annotations

import asyncio
import base64
import binascii
import logging
import re
import tempfile
import time
import uuid
from dataclasses import dataclass
from pathlib import Path

from .claude.jobs import RunFailed, run_claude
from .claude.runner import Lane, LaneConfig, RunRequest, RunnerRouter
from .config import Settings
from .proposed import PROPOSED_CARDS_INSTRUCTION, normalize_proposed_cards, with_proposed_cards
from .solutions import SolutionsStore
from .util import parse_json_payload

log = logging.getLogger("mathsmaster.study")

MAX_STUDY_CARDS = 1000
MAX_THEORY_PAGES = 8
MAX_THEORY_TOTAL_BYTES = 15 * 1024 * 1024
THEORY_MEDIA_TYPES = {
    "image/jpeg": ".jpg",
    "image/png": ".png",
    "image/webp": ".webp",
}

STUDY_CARDS_SCHEMA = {
    "type": "object",
    "properties": {
        "cardIds": {
            "type": "array",
            "items": {"type": "string"},
        },
        "summary": {"type": "string"},
        "missingConcepts": {
            "type": "array",
            "items": {"type": "string"},
        },
    },
    "required": ["cardIds", "summary", "missingConcepts"],
}

GENERATED_THEORY_CARD_SCHEMA = {
    "type": "object",
    "properties": {
        "front": {"type": "string"},
        "back": {"type": "string"},
        "label": {
            "type": "string",
            "enum": ["Definition", "Theorem", "Practice", "Synthesis", "Other"],
        },
        "tags": {
            "type": "array",
            "items": {"type": "string"},
        },
        "concept": {"type": "string"},
    },
    "required": ["front", "back", "label"],
}

STUDY_CARDS_WITH_GENERATED_SCHEMA = {
    "type": "object",
    "properties": {
        **STUDY_CARDS_SCHEMA["properties"],
        "generatedCards": {
            "type": "array",
            "items": GENERATED_THEORY_CARD_SCHEMA,
        },
    },
    "required": ["cardIds", "summary", "missingConcepts", "generatedCards"],
}

MAX_GENERATED_THEORY_CARDS = 12
_VALID_CARD_LABELS = {"Definition", "Theorem", "Practice", "Synthesis", "Other"}

HINT_SCHEMA = {
    "type": "object",
    "properties": {
        "hint": {"type": "string"},
    },
    "required": ["hint"],
}

HINT_LEVEL_GUIDANCE = {
    1: (
        "Level 1 (gentlest nudge): Locate the student's current frontier Step L and ask ONE brief "
        "guiding question or name ONE relevant concept/hypothesis for ONLY the immediate next step (Step L + 1). "
        "1–2 short sentences. NEVER outline Step L + 2 or the remaining proof roadmap. If in doubt, say less."
    ),
    2: (
        "Level 2 (structural nudge): Make that SAME immediate next step (Step L + 1) clearer — or "
        "pinpoint a subtle hypothesis/gap right at Step L — in 1–3 short sentences, WITHOUT jumping ahead to "
        "Step L + 2 or writing out algebraic manipulations. If in doubt, say less."
    ),
    3: (
        "Level 3 (concrete milestone): State that SAME immediate next milestone (Step L + 1) clearly "
        "and concretely in 1–3 short sentences, tailored to their current working, WITHOUT writing out the "
        "algebra, Step L + 2+, or the rest of the solution."
    ),
}

_HTML_TAG = re.compile(r"<[^>]+>")
_DATA_URI = re.compile(r"^data:(image/[a-zA-Z0-9.+-]+);base64,(.+)$", re.S)


class StudyError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


@dataclass
class TheoryPageSpec:
    page_index: int
    ext: str
    raw: bytes


def decode_theory_pages(pages: list[dict]) -> list[TheoryPageSpec]:
    if len(pages) > MAX_THEORY_PAGES:
        raise StudyError(400, "too_many_pages", f"at most {MAX_THEORY_PAGES} pages per request")
    total_bytes = 0
    seen_indices: set[int] = set()
    decoded: list[TheoryPageSpec] = []
    for p in pages:
        idx = int(p.get("pageIndex", 0))
        if idx in seen_indices:
            raise StudyError(400, "duplicate_page", f"duplicate pageIndex {idx}")
        seen_indices.add(idx)
        mt = (p.get("mediaType") or "image/jpeg").lower()
        ext = THEORY_MEDIA_TYPES.get(mt)
        if not ext:
            raise StudyError(400, "bad_attachment", f"unsupported page mediaType {mt!r}")
        try:
            raw = base64.b64decode(p.get("data", ""), validate=True)
        except (binascii.Error, ValueError) as exc:
            raise StudyError(400, "bad_attachment", "page image data must be valid base64") from exc
        if not raw:
            raise StudyError(400, "bad_attachment", f"page {idx} image is empty")
        total_bytes += len(raw)
        if total_bytes > MAX_THEORY_TOTAL_BYTES:
            raise StudyError(413, "too_large", "total decoded page images exceed 15 MB")
        decoded.append(TheoryPageSpec(idx, ext, raw))
    decoded.sort(key=lambda s: s.page_index)
    return decoded


def decode_attempt_image(data: str, media_type: str | None = None, *, existing_bytes: int = 0) -> tuple[str, bytes]:
    """Decode base64 PNG/JPEG/WebP attempt image (raw base64 or data URI) and infer extension."""
    s = (data or "").strip()
    inferred_mt = (media_type or "").strip().lower()
    m = _DATA_URI.match(s)
    if m:
        inferred_mt = m.group(1).lower()
        s = m.group(2).strip()
    if inferred_mt and inferred_mt not in THEORY_MEDIA_TYPES:
        raise StudyError(400, "bad_attachment", f"unsupported attemptImage mediaType {inferred_mt!r}")
    try:
        raw = base64.b64decode(s, validate=True)
    except (binascii.Error, ValueError) as exc:
        raise StudyError(400, "bad_attachment", "attemptImage must be valid base64") from exc
    if not raw:
        raise StudyError(400, "bad_attachment", "attemptImage is empty")
    if existing_bytes + len(raw) > MAX_THEORY_TOTAL_BYTES:
        raise StudyError(413, "too_large", "total decoded images exceed 15 MB")
    if inferred_mt:
        ext = THEORY_MEDIA_TYPES[inferred_mt]
    elif raw.startswith(b"\xff\xd8\xff"):
        ext = ".jpg"
    elif raw.startswith(b"RIFF") and len(raw) >= 12 and raw[8:12] == b"WEBP":
        ext = ".webp"
    else:
        ext = ".png"
    return ext, raw


def _compact_front(front: str, limit: int = 220) -> str:
    cleaned = " ".join(_HTML_TAG.sub(" ", front or "").split())
    return cleaned[:limit] + ("…" if len(cleaned) > limit else "")


def _format_cards_for_prompt(cards: list[dict]) -> str:
    if not cards:
        return "(no flashcards provided)"
    lines: list[str] = []
    for c in cards:
        cid = str(c.get("id") or "").strip()
        if not cid:
            continue
        front = _compact_front(str(c.get("front") or ""))
        tags = [str(t).strip() for t in (c.get("tags") or []) if str(t).strip()][:8]
        tag_part = f" [tags: {', '.join(tags)}]" if tags else ""
        lines.append(f"- {cid} | {front}{tag_part}")
    return "\n".join(lines) if lines else "(no flashcards provided)"


def gather_topic_prompt(topic: str, course_name: str | None, cards: list[dict]) -> str:
    course_line = f"Course context: {course_name.strip()}\n" if course_name and course_name.strip() else ""
    cards_block = _format_cards_for_prompt(cards)
    return (
        f"# Task: gather flashcards for topic `{topic.strip()}`\n\n"
        f"{course_line}"
        "You are helping a Cambridge maths student assemble a focused study pack for the topic above.\n\n"
        f"Available flashcards (`id | front [tags]`):\n{cards_block}\n\n"
        "Rules:\n"
        "- Select every flashcard from the list above that is directly relevant to mastering this topic "
        "(definitions, core theorems/proofs, key examples, and prerequisites closely tied to it).\n"
        "- Order `cardIds` from foundational definitions/theorems to applications.\n"
        "- ONLY output IDs that appear verbatim in the list above. Never invent IDs.\n"
        "- Write a concise 1–2 sentence `summary` explaining what the selected cards cover.\n"
        "- In `missingConcepts`, list important definitions, theorems, or techniques for this topic "
        "that are NOT covered by the selected cards (empty array if coverage is complete).\n"
        "- Do not call any tools. Return ONLY valid JSON matching the schema: "
        '{"cardIds": ["..."], "summary": "...", "missingConcepts": ["..."]}'
    )


def sheet_theory_prompt(
    filename: str,
    question_number: int | None,
    question_text: str | None,
    page_files: list[tuple[int, str]],
    cards: list[dict],
    *,
    cached_key_theorems: list[str] | None = None,
    solve_first: bool = True,
    generate_missing_cards: bool = False,
) -> str:
    q_part = f", question {question_number}" if question_number is not None else ""
    sections = [
        f"# Task: identify theory flashcards needed for `{filename}`{q_part}",
        "You are helping a Cambridge maths student find the definitions, theorems, lemmas, and techniques "
        "needed to solve an example sheet or past-paper question (without spoiling the full solution).",
    ]
    if cached_key_theorems:
        theorems_block = "\n".join(f"- {t}" for t in cached_key_theorems)
        sections.append(
            "Pre-computed key theorems, lemmas, and techniques needed for this question "
            "(from the hidden cached solution sidecar):\n" + theorems_block
        )
    if page_files:
        listing = "\n".join(f"- page {idx}: {name}" for idx, name in page_files)
        sections.append(f"Open each question/sheet image below with Read / read_file:\n{listing}")
    if question_text and question_text.strip():
        sections.append(f"Question text:\n{question_text.strip()}")
    sections.append(f"Available flashcards (`id | front [tags]`):\n{_format_cards_for_prompt(cards)}")

    gen_rules = ""
    schema_hint = '{"cardIds": ["..."], "summary": "...", "missingConcepts": ["..."]}'
    if generate_missing_cards:
        gen_rules = (
            f"\n- In `generatedCards`, synthesize up to {MAX_GENERATED_THEORY_CARDS} standalone, spoiler-free "
            "general-theory flashcards for every required definition, theorem, formula, or standard technique "
            "NOT already covered by `cardIds` (works even when the provided flashcard list is empty!). "
            "Each item has `{front, back, label, tags, concept}` where `label` is one of "
            "`Definition`, `Theorem`, `Practice`, `Synthesis`, `Other`. "
            "Use Anki HTML (`<b>`, `<i>`, `<br>`, `<ul>`, `<li>`) + MathJax `\\( … \\)` / `\\[ … \\]` "
            "(NEVER `$` or `$$`, never Markdown `**`, never reference this specific question number or spoil its solution)."
        )
        schema_hint = (
            '{"cardIds": ["..."], "summary": "...", "missingConcepts": ["..."], '
            '"generatedCards": [{"front": "...", "back": "...", "label": "Theorem", "tags": ["..."], "concept": "..."}]}'
        )

    if cached_key_theorems:
        rules = (
            "Rules:\n"
            "- Match the pre-computed key theorems, lemmas, and techniques above against the student's flashcards.\n"
            "- Select every relevant flashcard from the list above in `cardIds`, ordered most relevant first.\n"
            "- ONLY output IDs that appear verbatim in the list above. Never invent IDs.\n"
            "- Write a concise `summary` naming the key theory needed (NEVER spoil or write out the solution).\n"
            "- In `missingConcepts`, list required definitions/theorems/techniques from the list above that are "
            "NOT covered by the provided flashcards."
            f"{gen_rules}\n"
            "- Do not call any tools. Return ONLY valid JSON matching the schema: "
            f"{schema_hint}"
        )
    elif solve_first:
        rules = (
            "Rules (SOLVE-FIRST IN PRIVATE REASONING):\n"
            "- FIRST, internally work out a complete solution / proof outline in your private reasoning, "
            "checking every intermediate step, edge case, inequality, substitution, and construction so you "
            "catch EVERY non-obvious lemma, theorem, definition, and trick genuinely used mid-proof — not just "
            "surface keywords from the question statement.\n"
            "- NEVER write out or spoil the solution in `summary` — `summary` must only concisely name the "
            "key theory/concepts needed.\n"
            "- Select every matching flashcard from the list above in `cardIds`, ordered most relevant first.\n"
            "- ONLY output IDs that appear verbatim in the list above. Never invent IDs.\n"
            "- In `missingConcepts`, list every required definition, theorem, lemma, or mid-proof technique "
            "discovered in your solution outline that is NOT covered by the provided flashcards."
            f"{gen_rules}\n"
            "- Return ONLY valid JSON matching the schema: "
            f"{schema_hint}"
        )
    else:
        rules = (
            "Rules:\n"
            "- Identify the key definitions, theorems, propositions, and standard methods needed for this question.\n"
            "- Select the matching flashcards from the list above in `cardIds`, ordered most relevant first.\n"
            "- ONLY output IDs that appear verbatim in the list above. Never invent IDs.\n"
            "- Write a concise `summary` naming the key theory needed (do not write out the solution).\n"
            "- In `missingConcepts`, list key definitions/theorems needed that are NOT covered by the flashcards."
            f"{gen_rules}\n"
            "- Return ONLY valid JSON matching the schema: "
            f"{schema_hint}"
        )
    sections.append(rules)
    return "\n\n".join(sections)


def sheet_hint_prompt(
    *,
    filename: str,
    question_number: int,
    hint_level: int,
    question_pages: list[tuple[int, str]],
    attempt_file: str | None,
    question_text: str | None,
    student_message: str | None,
    cached_question: dict | None,
) -> str:
    sections = [
        f"# Task: give a Level {hint_level} Socratic hint for `{filename}`, question {question_number}",
        (
            "You are a Cambridge Mathematical Tripos supervisor giving a deeply Socratic hint.\n\n"
            "CRITICAL PEDAGOGY RULES (MUST OBEY):\n"
            "1. Multiple valid proof methods exist. Any cached AI reference solution below is ONLY a "
            "sanity-check reference, NEVER a rigid script!\n"
            "2. Always inspect the student's partial working (handwritten attempt image and/or message) "
            "and thought process FIRST.\n"
            "3. If the student's approach is valid or salvageable, guide them along THEIR method rather "
            "than pushing them onto the cached reference solution.\n"
            "4. STRICT SINGLE-STEP HORIZON (`Step L + 1` ONLY) — GOLDEN RULE: IF IN DOUBT, SAY LESS:\n"
            f"   - {HINT_LEVEL_GUIDANCE[hint_level]}\n"
            "5. NEVER spoil or write out the full solution, final answer, Step L + 2+, or multi-step algebraic derivation. "
            "You can always give a clearer nudge on the next turn; you can never un-spoil a proof."
        ),
    ]
    if attempt_file:
        sections.append(
            f"Student's handwritten partial working (INSPECT THIS FIRST with Read / read_file):\n- {attempt_file}"
        )
    if student_message and student_message.strip():
        sections.append(f"Student's note / question (READ THIS FIRST):\n{student_message.strip()}")
    if question_pages:
        listing = "\n".join(f"- page {idx}: {name}" for idx, name in question_pages)
        sections.append(f"Question image(s) (open with Read / read_file):\n{listing}")
    if question_text and question_text.strip():
        sections.append(f"Question text:\n{question_text.strip()}")
    if cached_question:
        sol = (cached_question.get("solution") or "").strip()
        theorems = [t for t in (cached_question.get("keyTheorems") or []) if isinstance(t, str) and t.strip()]
        ref_hints = [h for h in (cached_question.get("hints") or []) if isinstance(h, str) and h.strip()]
        ref_lines = [
            "Hidden AI reference (SANITY CHECK ONLY — NOT a rigid script; never force the student onto "
            "this method if their own method is valid or salvageable, and never copy the solution):"
        ]
        if theorems:
            ref_lines.append("Key theorems: " + ", ".join(theorems))
        if ref_hints:
            ref_lines.append("Pre-written reference hints:\n" + "\n".join(f"- {h}" for h in ref_hints))
        if sol:
            ref_lines.append(f"Reference solution (private sanity check only):\n{sol}")
        sections.append("\n".join(ref_lines))
    else:
        sections.append(
            "No cached solution exists yet: internally work out a valid solution in your private reasoning "
            "first so your hint is mathematically sound, while still prioritising the student's own method."
        )
    sections.append(
        "Output format:\n"
        "- Write `hint` as clean Markdown (`**bold**`, `- ` bullet lists, blank-line paragraphs) with MathJax "
        "`\\( … \\)` / `\\[ … \\]` delimiters (never `$` or `$$`). NEVER emit raw HTML tags (`<ul>`, `<li>`, `<p>`, `<br>`) in `hint`; "
        "HTML is only for flashcard `front`/`back` fields.\n"
        '- Return ONLY valid JSON matching the schema: {"hint": "...", "proposed_cards": [...] (optional)}\n'
        "- " + PROPOSED_CARDS_INSTRUCTION
    )
    return "\n\n".join(sections)


def normalize_study_response(payload: dict, valid_ids: set[str]) -> tuple[list[str], str, list[str]]:
    raw_ids = payload.get("cardIds")
    if not isinstance(raw_ids, list):
        raise StudyError(502, "bad_output", "AI response missing cardIds list")
    card_ids: list[str] = []
    seen_ids: set[str] = set()
    for item in raw_ids:
        if isinstance(item, str) and item in valid_ids and item not in seen_ids:
            seen_ids.add(item)
            card_ids.append(item)

    raw_summary = payload.get("summary")
    summary = str(raw_summary).strip() if isinstance(raw_summary, str) else ""

    raw_missing = payload.get("missingConcepts")
    missing: list[str] = []
    seen_missing: set[str] = set()
    if isinstance(raw_missing, list):
        for item in raw_missing:
            if isinstance(item, str):
                s = item.strip()
                if s and s.lower() not in seen_missing:
                    seen_missing.add(s.lower())
                    missing.append(s)
                    if len(missing) >= 30:
                        break
    return card_ids, summary, missing


def normalize_generated_theory_cards(
    raw: Any,
    *,
    existing_fronts: list[str] | None = None,
    limit: int = MAX_GENERATED_THEORY_CARDS,
) -> list[dict]:
    if not isinstance(raw, list):
        return []
    seen: set[str] = {
        " ".join(_HTML_TAG.sub(" ", str(f or "")).split()).lower()
        for f in (existing_fronts or [])
        if str(f or "").strip()
    }
    out: list[dict] = []
    for item in raw:
        if not isinstance(item, dict):
            continue
        front = str(item.get("front") or "").strip()[:4000]
        back = str(item.get("back") or "").strip()[:4000]
        if not front or not back:
            continue
        key = " ".join(_HTML_TAG.sub(" ", front).split()).lower()
        if not key or key in seen:
            continue
        seen.add(key)
        raw_label = str(item.get("label") or item.get("kind") or "Theorem").strip()
        label = raw_label if raw_label in _VALID_CARD_LABELS else "Other"
        raw_tags = item.get("tags")
        tags: list[str] = []
        if isinstance(raw_tags, list):
            for t in raw_tags:
                s = str(t).strip()[:60]
                if s and s not in tags:
                    tags.append(s)
                    if len(tags) >= 8:
                        break
        concept = str(item.get("concept") or "").strip()[:300] or None
        card = {"front": front, "back": back, "label": label, "tags": tags}
        if concept:
            card["concept"] = concept
        out.append(card)
        if len(out) >= limit:
            break
    return out


class StudyAssistant:
    def __init__(self, settings: Settings, router: RunnerRouter, solutions: SolutionsStore | None = None):
        self.settings = settings
        self.router = router
        self.solutions = solutions or SolutionsStore(settings.solutions_dir, settings.mirror_dir)
        self._sem = asyncio.Semaphore(settings.fast_concurrency)

    async def _run_lane_json(
        self,
        lane_name: Lane,
        prompt: str,
        cwd: Path,
        *,
        tools: str,
        schema: dict,
        timeout_s: int,
    ) -> tuple[LaneConfig, dict]:
        lane = self.router.resolve(lane_name)
        if not self.router.available_for(lane_name):
            raise StudyError(503, "ai_unavailable", f"AI runner ({lane.provider}) is not available on this server")
        async with self._sem:
            while True:
                req = RunRequest(
                    prompt=prompt,
                    cwd=cwd,
                    session_id=str(uuid.uuid4()),
                    resume=False,
                    model=lane.model,
                    tools=tools,
                    effort=lane.effort,
                    timeout_s=timeout_s,
                    extra_args=lane.extra_args,
                    no_session_persistence=True,
                    disable_auto_memory=True,
                    json_schema=schema,
                    warm=False,
                )
                try:
                    result = await run_claude(lane.runner, req, lambda _ev: None)
                    break
                except RunFailed as exc:
                    fb = self.router.fallback_for(lane_name, lane, exc.code)
                    if fb is not None:
                        log.warning("study (%s): %s failed (%s); falling back to %s", lane_name, lane.provider, exc.code, fb.provider)
                        lane = fb
                        continue
                    status = {
                        "claude_auth": 503,
                        "claude_missing": 503,
                        "claude_limit": 429,
                        "timeout": 504,
                    }.get(exc.code, 502)
                    raise StudyError(status, exc.code, exc.message) from exc

        payload = parse_json_payload(result)
        if payload is None:
            raise StudyError(502, "bad_output", "AI did not return a valid JSON object")
        return lane, payload

    async def gather_topic(self, topic: str, course_name: str | None, cards: list[dict]) -> dict:
        if not topic or not topic.strip():
            raise StudyError(400, "empty_topic", "topic must not be empty")
        if len(cards) > MAX_STUDY_CARDS:
            raise StudyError(400, "too_many_cards", f"at most {MAX_STUDY_CARDS} cards per request")
        valid_ids = {str(c["id"]) for c in cards if isinstance(c.get("id"), str)}
        started = time.monotonic()
        with tempfile.TemporaryDirectory(prefix="mm-gather-") as tmp:
            prompt = gather_topic_prompt(topic, course_name, cards)
            lane, payload = await self._run_lane_json(
                "fast",
                prompt,
                Path(tmp),
                tools="",
                schema=STUDY_CARDS_SCHEMA,
                timeout_s=self.settings.study_timeout_s,
            )
        card_ids, summary, missing = normalize_study_response(payload, valid_ids)
        duration_ms = int(round((time.monotonic() - started) * 1000))
        return {
            "provider": lane.provider,
            "model": lane.model,
            "durationMs": duration_ms,
            "cardIds": card_ids,
            "summary": summary,
            "missingConcepts": missing,
        }

    async def sheet_theory_cards(
        self,
        filename: str,
        question_number: int | None,
        question_text: str | None,
        pages: list[dict],
        cards: list[dict],
        *,
        sheet_hash: str | None = None,
        course_id: str | None = None,
        generate_missing_cards: bool = False,
    ) -> dict:
        if len(cards) > MAX_STUDY_CARDS:
            raise StudyError(400, "too_many_cards", f"at most {MAX_STUDY_CARDS} cards per request")

        _, cached_q = await asyncio.to_thread(
            self.solutions.find_question,
            sheet_hash=sheet_hash,
            filename=filename,
            course_id=course_id,
            question_number=question_number,
        )
        cached_theorems = [
            t for t in ((cached_q or {}).get("keyTheorems") or []) if isinstance(t, str) and t.strip()
        ]
        use_cache = bool(cached_theorems)

        if not use_cache and not pages and not (question_text and question_text.strip()):
            raise StudyError(400, "empty_question", "provide at least one page image or questionText")
        decoded = await asyncio.to_thread(decode_theory_pages, pages) if (pages and not use_cache) else []
        valid_ids = {str(c["id"]) for c in cards if isinstance(c.get("id"), str)}
        schema = STUDY_CARDS_WITH_GENERATED_SCHEMA if generate_missing_cards else STUDY_CARDS_SCHEMA
        started = time.monotonic()
        with tempfile.TemporaryDirectory(prefix="mm-theory-") as tmp:
            root = Path(tmp)
            staged_files: list[tuple[int, str]] = []
            if decoded:
                def _stage() -> None:
                    for spec in decoded:
                        name = f"page-{spec.page_index:02d}{spec.ext}"
                        (root / name).write_bytes(spec.raw)
                        staged_files.append((spec.page_index, name))

                await asyncio.to_thread(_stage)
            if use_cache:
                prompt = sheet_theory_prompt(
                    filename,
                    question_number,
                    question_text,
                    [],
                    cards,
                    cached_key_theorems=cached_theorems,
                    solve_first=False,
                    generate_missing_cards=generate_missing_cards,
                )
                lane, payload = await self._run_lane_json(
                    "fast",
                    prompt,
                    root,
                    tools="",
                    schema=schema,
                    timeout_s=self.settings.study_timeout_s,
                )
            else:
                prompt = sheet_theory_prompt(
                    filename,
                    question_number,
                    question_text,
                    staged_files,
                    cards,
                    cached_key_theorems=None,
                    solve_first=True,
                    generate_missing_cards=generate_missing_cards,
                )
                lane, payload = await self._run_lane_json(
                    "jobs",
                    prompt,
                    root,
                    tools="Read" if staged_files else "",
                    schema=schema,
                    timeout_s=max(self.settings.study_timeout_s, self.settings.reasoning_timeout_s),
                )
        card_ids, summary, missing = normalize_study_response(payload, valid_ids)
        duration_ms = int(round((time.monotonic() - started) * 1000))
        res: dict = {
            "provider": lane.provider,
            "model": lane.model,
            "durationMs": duration_ms,
            "cardIds": card_ids,
            "summary": summary,
            "missingConcepts": missing,
            "usedCachedSolutions": use_cache,
        }
        if generate_missing_cards:
            existing_fronts = [str(c.get("front") or "") for c in cards if str(c.get("id") or "") in set(card_ids)]
            res["generatedCards"] = normalize_generated_theory_cards(
                payload.get("generatedCards"),
                existing_fronts=existing_fronts,
            )
        return res

    async def sheet_hint(
        self,
        *,
        filename: str,
        question_number: int,
        hint_level: int,
        question_pages: list[dict],
        attempt_image: str | None = None,
        attempt_media_type: str | None = None,
        question_text: str | None = None,
        student_message: str | None = None,
        sheet_hash: str | None = None,
        course_id: str | None = None,
    ) -> dict:
        if hint_level not in (1, 2, 3):
            raise StudyError(400, "bad_hint_level", "hintLevel must be 1, 2, or 3")

        cached_sidecar, cached_q = await asyncio.to_thread(
            self.solutions.find_question,
            sheet_hash=sheet_hash,
            filename=filename,
            course_id=course_id,
            question_number=question_number,
        )
        has_attempt = bool(attempt_image and attempt_image.strip())
        has_message = bool(student_message and student_message.strip())

        if not question_pages and not (question_text and question_text.strip()) and not cached_q:
            raise StudyError(400, "empty_question", "provide questionPages, questionText, or prepare cached solutions first")

        decoded_pages = await asyncio.to_thread(decode_theory_pages, question_pages) if question_pages else []
        existing_bytes = sum(len(s.raw) for s in decoded_pages)
        decoded_attempt = (
            await asyncio.to_thread(decode_attempt_image, attempt_image, attempt_media_type, existing_bytes=existing_bytes)
            if has_attempt and attempt_image is not None
            else None
        )

        started = time.monotonic()
        # Instant cached hint shortcut ONLY when the student has not provided partial working or a message.
        if cached_q and not has_attempt and not has_message:
            cached_hints = [h.strip() for h in (cached_q.get("hints") or []) if isinstance(h, str) and h.strip()]
            if len(cached_hints) >= hint_level:
                duration_ms = int(round((time.monotonic() - started) * 1000))
                return {
                    "provider": (cached_sidecar or {}).get("provider") or "agy",
                    "model": cached_q.get("model") or (cached_sidecar or {}).get("model") or self.settings.agy_model_jobs,
                    "durationMs": duration_ms,
                    "hint": cached_hints[hint_level - 1],
                    "hintLevel": hint_level,
                    "referencedCachedSolution": True,
                }

        lane_name: Lane = "threads" if cached_q else "jobs"
        timeout_s = self.settings.study_timeout_s if cached_q else max(self.settings.study_timeout_s, self.settings.reasoning_timeout_s)

        with tempfile.TemporaryDirectory(prefix="mm-hint-") as tmp:
            root = Path(tmp)
            staged_pages: list[tuple[int, str]] = []
            attempt_filename: str | None = None

            def _stage() -> None:
                nonlocal attempt_filename
                for spec in decoded_pages:
                    name = f"page-{spec.page_index:02d}{spec.ext}"
                    (root / name).write_bytes(spec.raw)
                    staged_pages.append((spec.page_index, name))
                if decoded_attempt is not None:
                    ext, raw = decoded_attempt
                    attempt_filename = f"attempt{ext}"
                    (root / attempt_filename).write_bytes(raw)

            await asyncio.to_thread(_stage)
            prompt = sheet_hint_prompt(
                filename=filename,
                question_number=question_number,
                hint_level=hint_level,
                question_pages=staged_pages,
                attempt_file=attempt_filename,
                question_text=question_text,
                student_message=student_message,
                cached_question=cached_q,
            )
            needs_read = bool(staged_pages or attempt_filename)
            lane, payload = await self._run_lane_json(
                lane_name,
                prompt,
                root,
                tools="Read" if needs_read else "",
                schema=with_proposed_cards(HINT_SCHEMA),
                timeout_s=timeout_s,
            )

        hint_text = str(payload.get("hint") or "").strip()
        if not hint_text:
            raise StudyError(502, "bad_output", "AI response missing non-empty hint")
        duration_ms = int(round((time.monotonic() - started) * 1000))
        return {
            "provider": lane.provider,
            "model": lane.model,
            "durationMs": duration_ms,
            "hint": hint_text,
            "hintLevel": hint_level,
            "referencedCachedSolution": bool(cached_q),
            "proposed_cards": normalize_proposed_cards(payload.get("proposed_cards")),
        }
