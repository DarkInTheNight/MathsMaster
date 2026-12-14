"""AI Coaching & Blind Targeted Practice (#8).

* `POST /v1/coaching/blind-practice` (`CoachingAssistant.blind_practice`):
  Generates a fresh, self-contained Cambridge Tripos-style practice question targeting 1–2 of
  the student's active weaknesses WITHOUT naming, mentioning, or hinting at the weakness in
  `questionMarkdown`. Runs on the reasoning/jobs lane (`agy` `gemini-4-neon-medium` with `auto`
  fallback to `claude`) + `--json-schema`.
* `POST /v1/coaching/evaluate-practice` (`CoachingAssistant.evaluate_practice`):
  Evaluates a handwritten (`attemptImage`) and/or typed (`attemptText`) attempt strictly obeying
  the Socratic multi-method pedagogy rule (respects any valid proof method; evaluates the student's
  working honestly), returning `verdict`, `feedbackMarkdown`, `resolvedWeaknessIds`, and any
  `newWeaknesses`.
"""

from __future__ import annotations

import asyncio
import logging
import tempfile
import time
import uuid
from pathlib import Path
from typing import Any

from .claude.jobs import RunFailed, run_claude
from .claude.runner import LaneConfig, RunRequest, RunnerRouter
from .config import Settings
from .proposed import PROPOSED_CARDS_INSTRUCTION, normalize_proposed_cards, with_proposed_cards
from .study import StudyError, decode_attempt_image
from .util import new_id, parse_json_payload

log = logging.getLogger("mathsmaster.coaching")

MAX_WEAKNESSES = 100
MAX_RECENT_SNIPPETS = 30
VALID_DIFFICULTIES = ("standard", "tripos_rider")
VALID_VERDICTS = ("correct", "minor_issues", "incorrect")

BLIND_PRACTICE_SCHEMA = {
    "type": "object",
    "properties": {
        "questionMarkdown": {"type": "string"},
        "targetWeaknessIds": {
            "type": "array",
            "items": {"type": "string"},
            "minItems": 1,
            "maxItems": 2,
        },
        "hiddenTrapNote": {"type": "string"},
        "hints": {
            "type": "array",
            "items": {"type": "string"},
            "minItems": 1,
            "maxItems": 3,
        },
    },
    "required": ["questionMarkdown", "targetWeaknessIds", "hiddenTrapNote", "hints"],
}

EVALUATE_PRACTICE_SCHEMA = {
    "type": "object",
    "properties": {
        "verdict": {"type": "string", "enum": ["correct", "minor_issues", "incorrect"]},
        "feedbackMarkdown": {"type": "string"},
        "resolvedWeaknessIds": {
            "type": "array",
            "items": {"type": "string"},
        },
        "newWeaknesses": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "category": {"type": "string"},
                    "concept": {"type": "string"},
                    "summary": {"type": "string"},
                },
                "required": ["category", "concept", "summary"],
            },
        },
    },
    "required": ["verdict", "feedbackMarkdown", "resolvedWeaknessIds", "newWeaknesses"],
}


class CoachingError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


def normalize_weaknesses(raw: Any, *, limit: int = 10) -> list[dict[str, str]]:
    """Normalize a list of `{category, concept, summary}` weakness entries."""
    if not isinstance(raw, list):
        return []
    out: list[dict[str, str]] = []
    seen: set[tuple[str, str, str]] = set()
    for item in raw:
        if not isinstance(item, dict):
            continue
        cat = str(item.get("category") or "").strip()[:100]
        concept = str(item.get("concept") or "").strip()[:200]
        summary = str(item.get("summary") or "").strip()[:1000]
        if not (cat and concept and summary):
            continue
        key = (cat.lower(), concept.lower(), summary.lower())
        if key in seen:
            continue
        seen.add(key)
        out.append({"category": cat, "concept": concept, "summary": summary})
        if len(out) >= limit:
            break
    return out


def blind_practice_prompt(
    *,
    course_name: str,
    weaknesses: list[dict],
    recent_question_snippets: list[str],
    difficulty: str,
) -> str:
    sorted_w = sorted(
        weaknesses,
        key=lambda w: (-int(w.get("count") or 1), str(w.get("id") or "")),
    )
    w_lines = []
    for w in sorted_w[:40]:
        wid = str(w.get("id") or "").strip()
        cat = str(w.get("category") or "").strip()
        concept = str(w.get("concept") or "").strip()
        summary = str(w.get("summary") or "").strip()
        count = int(w.get("count") or 1)
        w_lines.append(f"- id={wid} | count={count} | category={cat} | concept={concept} | {summary}")
    weakness_block = "\n".join(w_lines)

    difficulty_note = (
        "Difficulty: **tripos_rider** — Cambridge Mathematical Tripos Part IB/II Section II rider level: "
        "a multi-part or subtle proof question with a non-obvious edge case, hypothesis check, or extension."
        if difficulty == "tripos_rider"
        else "Difficulty: **standard** — Cambridge Mathematical Tripos Part IB supervision / Section I–II level: "
        "clean, crisp, self-contained proof or calculation question."
    )

    sections = [
        f"# Task: generate a blind targeted practice question for {course_name.strip()}",
        (
            "You are a Cambridge Mathematical Tripos supervisor designing ONE fresh, self-contained "
            "practice question to quietly test whether a student has overcome 1–2 of their active weaknesses."
        ),
        difficulty_note,
        "Student's active weaknesses (prioritise higher-count weaknesses when choosing 1–2 to target):\n"
        + weakness_block,
    ]
    snippets = [s.strip() for s in (recent_question_snippets or []) if isinstance(s, str) and s.strip()][:MAX_RECENT_SNIPPETS]
    if snippets:
        sections.append(
            "Recent questions already seen by this student (DO NOT repeat or trivially rephrase these):\n"
            + "\n".join(f"- {s[:300]}" for s in snippets)
        )
    sections.append(
        "STRICT RULES:\n"
        "1. BLIND TARGETING (CRITICAL): `questionMarkdown` MUST NOT name, mention, allude to, or warn about "
        "the targeted weakness, error category, or hidden trap! Write it exactly as a natural Cambridge "
        "Tripos exam question so the student must spot the subtlety unaided.\n"
        "2. Select 1 or 2 weakness IDs verbatim from the list above in `targetWeaknessIds` (never invent IDs).\n"
        "3. `hiddenTrapNote`: concise private supervisor note (kept hidden while the student works) explaining "
        "the exact subtlety/trap this question tests and what a rigorous solution must check.\n"
        "4. `hints`: EXACTLY 3 progressive deeply Socratic hints (`Level 1`, `Level 2`, `Level 3`) respecting "
        "multiple valid proof methods, giving the minimum possible nudge without spoiling the full solution.\n"
        "5. Format all mathematics using MathJax `\\( … \\)` / `\\[ … \\]` delimiters (never `$` or `$$`).\n"
        "6. Do not call any tools. Return ONLY valid JSON matching the schema:\n"
        '{"questionMarkdown": "...", "targetWeaknessIds": ["..."], "hiddenTrapNote": "...", '
        '"hints": ["Level 1: ...", "Level 2: ...", "Level 3: ..."]}'
    )
    return "\n\n".join(sections)


def evaluate_practice_prompt(
    *,
    course_name: str,
    question_markdown: str,
    target_weakness_ids: list[str],
    hidden_trap_note: str,
    attempt_file: str | None,
    attempt_text: str | None,
) -> str:
    sections = [
        f"# Task: evaluate a student's blind practice attempt for {course_name.strip()}",
        (
            "You are a Cambridge Mathematical Tripos supervisor evaluating a student's attempt at a blind "
            "targeted practice question.\n\n"
            "CRITICAL SOCRATIC MULTI-METHOD PEDAGOGY RULES (MUST OBEY):\n"
            "1. Multiple valid proof methods exist. Inspect and evaluate the student's working FIRST on its "
            "own mathematical merits.\n"
            "2. Respect ANY valid proof method: NEVER penalise a rigorous alternative approach merely because "
            "it differs from the hidden trap note or a standard reference proof.\n"
            "3. Be honest, precise, and kind: clearly acknowledge what is mathematically right, pinpoint any "
            "logical slip, missing hypothesis, quantifier error, or edge case, and guide Socratically without "
            "dumping an unsolicited full solution when the student still has work to fix.\n"
            "4. Only mark a target weakness ID in `resolvedWeaknessIds` if the student genuinely demonstrated "
            "mastery over that trap/concept in this attempt (if `verdict` is `incorrect` or they fell into the "
            "trap, leave `resolvedWeaknessIds` empty or exclude any unresolved ID).\n"
            "5. ONLY output IDs in `resolvedWeaknessIds` that appear verbatim in `targetWeaknessIds` below."
        ),
        f"Practice question:\n{question_markdown.strip()}",
    ]
    if target_weakness_ids:
        sections.append("Target weakness IDs tested by this question: " + ", ".join(target_weakness_ids))
    if hidden_trap_note and hidden_trap_note.strip():
        sections.append(
            "Private supervisor trap note (sanity check only — valid alternative proofs are equally valid):\n"
            + hidden_trap_note.strip()
        )
    if attempt_file:
        sections.append(
            f"Student's handwritten attempt (OPEN AND INSPECT THIS FIRST with Read / read_file):\n- {attempt_file}"
        )
    if attempt_text and attempt_text.strip():
        sections.append(f"Student's written attempt:\n{attempt_text.strip()}")

    sections.append(
        "Output rules:\n"
        "- `verdict`: one of `\"correct\"`, `\"minor_issues\"`, `\"incorrect\"`.\n"
        "- `feedbackMarkdown`: clear Socratic feedback using MathJax `\\( … \\)` / `\\[ … \\]` (never `$` or `$$`).\n"
        "- `resolvedWeaknessIds`: subset of the target weakness IDs above that the student cleanly overcame.\n"
        "- `newWeaknesses`: 0–5 newly observed mathematical weaknesses "
        '`[{"category": "...", "concept": "...", "summary": "..."}]` (`[]` if none).\n'
        "  Blind practice is where thorough mistake logging belongs (unlike flashcard checks, which only flag "
        "major gaps): log genuine conceptual errors, wrong claims and proof gaps, but not pure typos or "
        "harmless shorthand.\n"
        "- Return ONLY valid JSON matching the schema:\n"
        '{"verdict": "correct|minor_issues|incorrect", "feedbackMarkdown": "...", '
        '"resolvedWeaknessIds": ["..."], "newWeaknesses": [{"category": "...", "concept": "...", "summary": "..."}], '
        '"proposed_cards": [...] (optional)}\n'
        "- " + PROPOSED_CARDS_INSTRUCTION
    )
    return "\n\n".join(sections)


class CoachingAssistant:
    """Blind targeted practice generator & multi-method Socratic evaluator."""

    def __init__(self, settings: Settings, router: RunnerRouter):
        self.settings = settings
        self.router = router
        self._sem = asyncio.Semaphore(settings.fast_concurrency)

    async def _run_reasoning_json(
        self,
        prompt: str,
        cwd: Path,
        *,
        tools: str,
        schema: dict,
    ) -> tuple[LaneConfig, dict]:
        lane_name = "jobs"
        lane = self.router.resolve(lane_name)
        if not self.router.available_for(lane_name):
            raise CoachingError(503, "ai_unavailable", f"AI runner ({lane.provider}) is not available on this server")
        timeout_s = max(self.settings.study_timeout_s, self.settings.reasoning_timeout_s)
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
                        log.warning(
                            "coaching: %s failed (%s); falling back to %s",
                            lane.provider,
                            exc.code,
                            fb.provider,
                        )
                        lane = fb
                        continue
                    status = {
                        "claude_auth": 503,
                        "claude_missing": 503,
                        "claude_limit": 429,
                        "timeout": 504,
                    }.get(exc.code, 502)
                    raise CoachingError(status, exc.code, exc.message) from exc

        payload = parse_json_payload(result)
        if payload is None:
            raise CoachingError(502, "bad_output", "AI did not return a valid JSON object")
        return lane, payload

    async def blind_practice(
        self,
        *,
        course_name: str,
        weaknesses: list[dict],
        recent_question_snippets: list[str] | None = None,
        difficulty: str = "standard",
    ) -> dict:
        if not course_name or not course_name.strip():
            raise CoachingError(400, "bad_request", "courseName must not be empty")
        if not weaknesses:
            raise CoachingError(400, "empty_weaknesses", "provide at least one active weakness")
        if len(weaknesses) > MAX_WEAKNESSES:
            raise CoachingError(400, "too_many_weaknesses", f"at most {MAX_WEAKNESSES} weaknesses per request")
        if difficulty not in VALID_DIFFICULTIES:
            raise CoachingError(400, "bad_difficulty", "difficulty must be 'standard' or 'tripos_rider'")

        valid_ids = {str(w["id"]).strip() for w in weaknesses if isinstance(w.get("id"), str) and w["id"].strip()}
        if not valid_ids:
            raise CoachingError(400, "empty_weaknesses", "each weakness must have a non-empty id")

        started = time.monotonic()
        with tempfile.TemporaryDirectory(prefix="mm-coach-gen-") as tmp:
            prompt = blind_practice_prompt(
                course_name=course_name,
                weaknesses=weaknesses,
                recent_question_snippets=recent_question_snippets or [],
                difficulty=difficulty,
            )
            lane, payload = await self._run_reasoning_json(
                prompt,
                Path(tmp),
                tools="",
                schema=BLIND_PRACTICE_SCHEMA,
            )

        question_md = str(payload.get("questionMarkdown") or "").strip()
        if not question_md:
            raise CoachingError(502, "bad_output", "AI response missing non-empty questionMarkdown")

        raw_targets = payload.get("targetWeaknessIds")
        targets: list[str] = []
        seen_t: set[str] = set()
        if isinstance(raw_targets, list):
            for item in raw_targets:
                if isinstance(item, str) and item.strip() in valid_ids and item.strip() not in seen_t:
                    seen_t.add(item.strip())
                    targets.append(item.strip())
                    if len(targets) >= 2:
                        break
        if not targets:
            # Fallback to the highest-count weakness ID so callers always receive a valid target.
            top = max(weaknesses, key=lambda w: int(w.get("count") or 1))
            targets = [str(top["id"]).strip()]

        hidden_trap = str(payload.get("hiddenTrapNote") or "").strip()
        raw_hints = payload.get("hints")
        hints: list[str] = []
        if isinstance(raw_hints, list):
            for h in raw_hints[:3]:
                if isinstance(h, str) and h.strip():
                    hints.append(h.strip())

        duration_ms = int(round((time.monotonic() - started) * 1000))
        return {
            "provider": lane.provider,
            "model": lane.model,
            "durationMs": duration_ms,
            "practiceId": new_id("prac"),
            "questionMarkdown": question_md,
            "targetWeaknessIds": targets,
            "hiddenTrapNote": hidden_trap,
            "hints": hints,
        }

    async def evaluate_practice(
        self,
        *,
        course_name: str,
        question_markdown: str,
        target_weakness_ids: list[str],
        hidden_trap_note: str = "",
        attempt_image: str | None = None,
        attempt_media_type: str | None = None,
        attempt_text: str | None = None,
    ) -> dict:
        if not course_name or not course_name.strip():
            raise CoachingError(400, "bad_request", "courseName must not be empty")
        if not question_markdown or not question_markdown.strip():
            raise CoachingError(400, "empty_question", "questionMarkdown must not be empty")
        has_img = bool(attempt_image and attempt_image.strip())
        has_txt = bool(attempt_text and attempt_text.strip())
        if not has_img and not has_txt:
            raise CoachingError(400, "empty_attempt", "provide attemptImage or attemptText")

        decoded_attempt: tuple[str, bytes] | None = None
        if has_img and attempt_image is not None:
            try:
                decoded_attempt = await asyncio.to_thread(decode_attempt_image, attempt_image, attempt_media_type)
            except StudyError as exc:
                raise CoachingError(exc.status, exc.code, exc.message) from exc

        clean_targets: list[str] = []
        seen_t: set[str] = set()
        for tid in target_weakness_ids or []:
            if isinstance(tid, str) and tid.strip() and tid.strip() not in seen_t:
                seen_t.add(tid.strip())
                clean_targets.append(tid.strip())
        valid_targets = set(clean_targets)

        started = time.monotonic()
        with tempfile.TemporaryDirectory(prefix="mm-coach-eval-") as tmp:
            root = Path(tmp)
            attempt_filename: str | None = None
            if decoded_attempt is not None:
                ext, raw = decoded_attempt
                attempt_filename = f"attempt{ext}"
                await asyncio.to_thread((root / attempt_filename).write_bytes, raw)

            prompt = evaluate_practice_prompt(
                course_name=course_name,
                question_markdown=question_markdown,
                target_weakness_ids=clean_targets,
                hidden_trap_note=hidden_trap_note or "",
                attempt_file=attempt_filename,
                attempt_text=attempt_text,
            )
            lane, payload = await self._run_reasoning_json(
                prompt,
                root,
                tools="Read" if attempt_filename else "",
                schema=with_proposed_cards(EVALUATE_PRACTICE_SCHEMA),
            )

        verdict = str(payload.get("verdict") or "").strip()
        if verdict not in VALID_VERDICTS:
            raise CoachingError(502, "bad_output", f"AI returned invalid verdict {verdict!r}")
        feedback = str(payload.get("feedbackMarkdown") or "").strip()
        if not feedback:
            raise CoachingError(502, "bad_output", "AI response missing non-empty feedbackMarkdown")

        resolved: list[str] = []
        seen_r: set[str] = set()
        raw_resolved = payload.get("resolvedWeaknessIds")
        if isinstance(raw_resolved, list) and verdict != "incorrect":
            for item in raw_resolved:
                if isinstance(item, str) and item.strip() in valid_targets and item.strip() not in seen_r:
                    seen_r.add(item.strip())
                    resolved.append(item.strip())

        new_weaknesses = normalize_weaknesses(payload.get("newWeaknesses"), limit=10)
        duration_ms = int(round((time.monotonic() - started) * 1000))
        return {
            "provider": lane.provider,
            "model": lane.model,
            "durationMs": duration_ms,
            "verdict": verdict,
            "feedbackMarkdown": feedback,
            "resolvedWeaknessIds": resolved,
            "newWeaknesses": new_weaknesses,
            "proposed_cards": normalize_proposed_cards(payload.get("proposed_cards")),
        }
