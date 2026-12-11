"""Fast AI study helpers: topic card gathering and example-sheet theory matching.

* `POST /v1/cards/gather-topic` (`StudyAssistant.gather_topic`): given a topic name and up to
  1,000 compact card summaries, selects the relevant cards in study order and identifies missing
  concepts not yet covered by the deck.
* `POST /v1/sheets/theory-cards` (`StudyAssistant.sheet_theory_cards`): given cropped example-sheet
  question image(s) (and/or extracted question text) plus up to 1,000 compact card summaries,
  identifies the definitions/theorems/techniques needed to solve the question and matches them
  against the student's cards.

Both run on the fast AI lane (`agy` `gemini-4-hydrogen-low` + `--json-schema`, with automatic
runtime fallback to `claude` in `auto` mode).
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
from .claude.runner import LaneConfig, RunRequest, RunnerRouter
from .config import Settings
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

_HTML_TAG = re.compile(r"<[^>]+>")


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
) -> str:
    q_part = f", question {question_number}" if question_number is not None else ""
    sections = [
        f"# Task: identify theory flashcards needed for `{filename}`{q_part}",
        "You are helping a Cambridge maths student find the definitions, theorems, lemmas, and techniques "
        "needed to solve an example sheet question (without spoiling the full solution).",
    ]
    if page_files:
        listing = "\n".join(f"- page {idx}: {name}" for idx, name in page_files)
        sections.append(f"Open each question/sheet image below with Read / read_file:\n{listing}")
    if question_text and question_text.strip():
        sections.append(f"Question text:\n{question_text.strip()}")
    sections.append(f"Available flashcards (`id | front [tags]`):\n{_format_cards_for_prompt(cards)}")
    sections.append(
        "Rules:\n"
        "- Identify the key definitions, theorems, propositions, and standard methods needed for this question.\n"
        "- Select the matching flashcards from the list above in `cardIds`, ordered most relevant first.\n"
        "- ONLY output IDs that appear verbatim in the list above. Never invent IDs.\n"
        "- Write a concise `summary` naming the key theory needed (do not write out the solution to the question).\n"
        "- In `missingConcepts`, list key definitions/theorems needed for the question that are NOT covered "
        "by the provided flashcards.\n"
        "- Return ONLY valid JSON matching the schema: "
        '{"cardIds": ["..."], "summary": "...", "missingConcepts": ["..."]}'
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


class StudyAssistant:
    def __init__(self, settings: Settings, router: RunnerRouter):
        self.settings = settings
        self.router = router
        self._sem = asyncio.Semaphore(settings.fast_concurrency)

    async def _run_fast_json(self, prompt: str, cwd: Path, *, tools: str) -> tuple[LaneConfig, dict]:
        lane = self.router.resolve("fast")
        if not self.router.available_for("fast"):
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
                    timeout_s=self.settings.study_timeout_s,
                    extra_args=lane.extra_args,
                    no_session_persistence=True,
                    disable_auto_memory=True,
                    json_schema=STUDY_CARDS_SCHEMA,
                    warm=False,
                )
                try:
                    result = await run_claude(lane.runner, req, lambda _ev: None)
                    break
                except RunFailed as exc:
                    fb = self.router.fallback_for("fast", lane, exc.code)
                    if fb is not None:
                        log.warning("study: %s failed (%s); falling back to %s", lane.provider, exc.code, fb.provider)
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
        if payload is None or not isinstance(payload.get("cardIds"), list):
            raise StudyError(502, "bad_output", "AI did not return a valid study JSON object")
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
            lane, payload = await self._run_fast_json(prompt, Path(tmp), tools="")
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
    ) -> dict:
        if len(cards) > MAX_STUDY_CARDS:
            raise StudyError(400, "too_many_cards", f"at most {MAX_STUDY_CARDS} cards per request")
        if not pages and not (question_text and question_text.strip()):
            raise StudyError(400, "empty_question", "provide at least one page image or questionText")
        decoded = await asyncio.to_thread(decode_theory_pages, pages) if pages else []
        valid_ids = {str(c["id"]) for c in cards if isinstance(c.get("id"), str)}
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
            prompt = sheet_theory_prompt(filename, question_number, question_text, staged_files, cards)
            lane, payload = await self._run_fast_json(prompt, root, tools="Read" if staged_files else "")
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
