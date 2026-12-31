"""Dedicated streaming Question AI Chat for Example Sheets & Untimed Past Paper / Tripos Questions.

Endpoints (wired in `app.py`):
  * `POST /v1/sheets/question-chat/{thread_id}` -> SSE (`run`, `status`, `delta`, `done`, `error`)
  * `GET  /v1/sheets/question-chat/{thread_id}` -> persisted server thread state & messages
  * `GET  /v1/sheets/question-chat/{thread_id}/runs/{run_id}/events?after=-1` -> SSE re-attach
  * `DELETE /v1/sheets/question-chat/{thread_id}` -> forget server AI session

Kept cleanly separate from `claude/threads.py` and `claude/prompts.py`:
  * Seamlessly binds to a mirrored course workspace (`require_guidelines=False`) OR falls back to a
    standalone `<data>/workspaces/_questions/<thread_id>/` workspace for unassigned Tripos papers,
    and upgrades smoothly if `courseId` is later matched (never throwing `409 course_mismatch`).
  * Consults `SolutionsStore.find_question(...)` as a strictly private sanity-check reference.
  * Implements the 4-Mode Pedagogical & Conversational Supervisor Prompt (Mode A direct reference,
    Mode B strict single-step `Step L + 1` hint horizon, Mode C transparent spoiler gate, Mode D
    immediate zero-pushback override respect).
  * Extracts inline `<!-- mm:theory_cards [...] -->`, `<!-- mm:proposals [...] -->`, and
    `<!-- mm:weaknesses [...] -->` blocks cleanly.
"""

from __future__ import annotations

import asyncio
import base64
import binascii
import hashlib
import json
import logging
import re
import shutil
import time
import uuid
from pathlib import Path
from typing import Any

from .claude.jobs import RunFailed
from .claude.runner import ClaudeRunner, RunRequest, RunnerRouter
from .claude.threads import RUN_KEEP_S, Run
from .claude.validate import lint_html
from .claude.workspace import ClaudeRequestError, Workspaces, save_attachments
from .config import Settings
from .solutions import SolutionsStore
from .study import MAX_THEORY_TOTAL_BYTES, THEORY_MEDIA_TYPES, decode_theory_pages, normalize_generated_theory_cards
from .util import atomic_write_json, new_id, now_iso, read_json, valid_id

log = logging.getLogger("mathsmaster.question_chat")

UNASSIGNED_COURSE_ID = "00000000-0000-0000-0000-000000007719"

_INLINE_THEORY_CARDS = re.compile(r"<!--\s*mm:theory_cards\s*(\[[\s\S]*?\]|\{[\s\S]*?\})\s*-->", re.M)
_INLINE_PROPOSALS = re.compile(r"<!--\s*mm:proposals\s*(\[[\s\S]*?\]|\{[\s\S]*?\})\s*-->", re.M)
_INLINE_WEAKNESSES = re.compile(r"<!--\s*mm:weaknesses\s*(\[[\s\S]*?\]|\{[\s\S]*?\})\s*-->", re.M)


def _extract_json_block(pattern: re.Pattern[str], text: str) -> tuple[str, list[dict] | None]:
    found: list[dict] | None = None

    def _repl(match: re.Match[str]) -> str:
        nonlocal found
        raw = match.group(1)
        try:
            parsed = json.loads(raw)
        except json.JSONDecodeError:
            return ""
        if isinstance(parsed, dict):
            parsed = [parsed]
        if isinstance(parsed, list):
            items = [x for x in parsed if isinstance(x, dict)]
            found = (found or []) + items
        return ""

    cleaned = pattern.sub(_repl, text)
    return cleaned, found


def extract_inline_blocks(raw_text: str) -> tuple[str, list[dict] | None, list[dict] | None, list[dict] | None]:
    text, theory_raw = _extract_json_block(_INLINE_THEORY_CARDS, raw_text)
    text, proposals_raw = _extract_json_block(_INLINE_PROPOSALS, text)
    text, weaknesses_raw = _extract_json_block(_INLINE_WEAKNESSES, text)
    return text.strip(), theory_raw, proposals_raw, weaknesses_raw


def normalize_proposals(run_id: str, raw: list[dict] | None) -> list[dict]:
    if not raw:
        return []
    out: list[dict] = []
    for i, p in enumerate(raw):
        if not isinstance(p, dict):
            continue
        front = str(p.get("front") or "").strip()
        back = str(p.get("back") or "").strip()
        if not front or not back:
            continue
        raw_action = str(p.get("action") or "create").strip().lower()
        action = "edit" if raw_action == "edit" and p.get("cardId") else "create"
        target = str(p.get("cardId")).strip() if action == "edit" and p.get("cardId") else None
        kind = str(p.get("kind") or p.get("label") or "Theorem").strip() or "Theorem"
        raw_tags = p.get("tags")
        tags = (
            [str(t).strip()[:60] for t in raw_tags if isinstance(t, (str, int, float)) and str(t).strip()][:8]
            if isinstance(raw_tags, list)
            else []
        )
        reason = str(p.get("reason") or p.get("summary") or "").strip()
        lint = [f"front: {x}" for x in lint_html(front)] + [f"back: {x}" for x in lint_html(back)]
        prop: dict[str, Any] = {
            "id": f"{run_id}-p{i + 1}",
            "action": action,
            "cardId": target,
            "front": front,
            "back": back,
            "kind": kind,
            "label": kind,
            "tags": tags,
            "reason": reason,
            "summary": reason,
            "lint": lint,
            "checks": {},
            "additionsOnly": None,
        }
        if p.get("courseOrder") is not None:
            prop["courseOrder"] = p.get("courseOrder")
        out.append(prop)
    return out


def normalize_weaknesses(raw: list[dict] | None) -> list[dict]:
    if not raw:
        return []
    out: list[dict] = []
    for item in raw:
        if not isinstance(item, dict):
            continue
        category = str(item.get("category") or "").strip()[:100]
        concept = str(item.get("concept") or "").strip()[:200]
        summary = str(item.get("summary") or "").strip()[:1000]
        if not category or not concept or not summary:
            continue
        entry: dict[str, Any] = {"category": category, "concept": concept, "summary": summary}
        sev = str(item.get("severity") or "").strip().lower()
        if sev in ("minor", "major"):
            entry["severity"] = sev
        out.append(entry)
        if len(out) >= 5:
            break
    return out


def question_chat_prompt(
    *,
    run_id: str,
    include_context: bool,
    document_title: str,
    filename: str,
    course_name: str | None,
    document_kind: str,
    question_number: int,
    question_label: str,
    exam_citation: str | None,
    self_grade: str | None,
    is_post_mock_review: bool,
    answer_format: str | None,
    message: str,
    question_text: str | None,
    question_page_files: list[str],
    working_status: str,
    working_file: str | None,
    working_stroke_count: int | None,
    working_page_count: int | None,
    note_files: list[str],
    cached_question: dict | None,
    course_instructions: str = "",
    course_inventory: list[str] | None = None,
    history: list[dict] | None = None,
) -> str:
    context_title = exam_citation.strip() if exam_citation and exam_citation.strip() else (document_title.strip() or filename.strip())
    course_label = course_name.strip() if course_name and course_name.strip() else "Cambridge Mathematics"
    q_label = question_label.strip() or f"Q{question_number}"

    sections: list[str] = []
    if include_context:
        header = (
            "# MathsMaster Example Sheet & Tripos Supervisor\n\n"
            f"You are **Antigravity**, a sharp, natural, conversational Cambridge Mathematical Tripos supervisor "
            f"sitting beside a student on their iPad while they work on `{context_title}` ({course_label}), **{q_label}**.\n\n"
            "## 1. Conversational Judgment & Intent Detection (CRITICAL — DO NOT FORCE EVERYTHING INTO A HINT!)\n\n"
            "Infer what the student genuinely needs from their message and respond naturally (never announce mode names):\n\n"
            "### Mode A — Direct Reference, Formula, Theorem, Definition, Notation, or Local Check (ANSWER DIRECTLY!)\n"
            "When the student is NOT asking for a problem-solving hint—for example:\n"
            "- Asking for a forgotten general formula or identity (e.g. vector calculus in curvilinear coordinates, Green's/Stokes' identities, Taylor remainder, Fourier/Laplace conventions, Euler-Lagrange, standard distributions, matrix identities),\n"
            "- Asking for the exact statement or hypotheses of a named course theorem or definition,\n"
            "- Asking what a symbol, convention, or phrase in the question means,\n"
            "- Asking a general conceptual question, or asking you to verify a specific local algebraic/sign calculation:\n"
            "**TELL THEM DIRECTLY, CLEARLY, AND CONVERSATIONALLY.**\n"
            "- NEVER withhold a general course formula, definition, or theorem statement!\n"
            "- NEVER dress a factual lookup up as a coy Socratic riddle. If they don't know or remember a formula, state it cleanly in MathJax so they can keep solving!\n\n"
            "### Mode B — Hint, Nudge, \"I'm Stuck\", or \"Check My Working So Far\" (STRICT SINGLE-STEP HORIZON!)\n"
            "When the student asks for a hint, a nudge, \"where do I go next?\", \"stronger hint\", or \"check my working\":\n"
            "1. **Inspect their handwritten working FIRST** (if attached) to locate their exact current frontier **Step `L`** (or the first line where a genuine mathematical slip occurs). Briefly affirm what is valid so far.\n"
            "2. **STRICT SINGLE-STEP HORIZON (`Step L + 1` ONLY):**\n"
            "   - Nudge **ONLY the single immediate next local step (`Step L + 1`)** from where their working stops (or pinpoint the single error at `Step L`).\n"
            "   - **NEVER** outline `Step L + 2`, `Step L + 3`, or the remaining proof roadmap!\n"
            "   - Even if asked for a **\"stronger hint\"** or **\"more specific hint\"**, make **that SAME immediate next step (`Step L + 1`)** clearer—**NEVER** jump ahead and spoil multiple steps!\n"
            "   - *(On multi-part Tripos exam questions: if they ask whether their completed part would earn full/α marks, evaluate the completed part rigorously for missing hypotheses or edge cases without spoiling any unattempted later sub-parts!)*\n"
            "3. **GOLDEN RULE: IF IN DOUBT, SAY LESS.**\n"
            "   - Keep hints to **1–3 short sentences**. You can always give a clearer nudge on the next turn; you can **never un-spoil** a proof!\n\n"
            "### Mode C — Transparent Spoiler Gate (ONLY When Asked Directly for THIS Problem's Core Trick or Full Step)\n"
            "Distinguish between a *general course formula/theorem* (Mode A — always give directly!) and *this specific problem's core trick/insight or full multi-step derivation*.\n"
            "- If the student asks directly for something that genuinely gives away the core trick or multi-step solution of THIS specific question (and hasn't overridden yet):\n"
            f"  - Be brief, honest, and non-preachy (1–2 sentences): flag that answering directly would spoil the main step/trick here, and let **them** choose—e.g. *\"Giving [X] directly spoils the main step of {q_label} — want a small nudge toward spotting it first, or should I just tell you directly?\"*\n\n"
            "### Mode D — Immediate Student Override Respect (ZERO PUSHBACK!)\n"
            "If the student overrides a spoiler warning or explicitly asks for the direct answer without a hint (e.g. *\"just tell me\"*, *\"tell me directly\"*, *\"no hint\"*, *\"override\"*, *\"I give up, show me\"*):\n"
            "- **Give the clear, direct, rigorous answer immediately with ZERO pushback, ZERO coyness, and ZERO lecturing.**\n\n"
            "## 2. Multiple Valid Proof Methods (`solutions.json` Is Sanity-Check Only)\n"
            "- Multiple valid proof methods exist. Any private cached reference solution below is **strictly an internal sanity-check reference—NEVER a rigid script**. Follow and guide the student's own viable approach first.\n\n"
            "## 3. Formatting & Optional Flashcard Output Blocks\n"
            "- Reply prose: clean Markdown (`**bold**`, `*italic*`, `- ` bullets, blank-line paragraphs) + MathJax `\\( … \\)` and `\\[ … \\]`. NEVER use `$` or `$$`, and NEVER emit raw HTML tags in reply prose.\n"
            "- **Per-Question Theory Mini-Deck (`<!-- mm:theory_cards [...] -->`):** ONLY when the student asks in chat to make/add theory flashcards for this question, append:\n"
            '  `<!-- mm:theory_cards [{"front": "...", "back": "...", "kind": "Definition|Theorem|Practice|Synthesis|Other", "tags": ["..."], "concept": "..."}] -->`\n'
            f'  (Anki HTML `<b> <i> <br> <ul> <li>` + MathJax `\\( \\)` / `\\[ \\]`; general reusable theory only, never referencing "{q_label}").\n'
            "- **Main Course Deck Proposal (`<!-- mm:proposals [...] -->`):** ONLY when the student explicitly asks to add a card to their main Course Deck, append:\n"
            '  `<!-- mm:proposals [{"action": "create", "front": "...", "back": "...", "kind": "Definition|Theorem|Practice|Synthesis|Other", "tags": ["..."], "reason": "...", "courseOrder": null}] -->`'
        )
        sections.append(header)

        meta_lines = [
            f"- Document: `{document_title}` (`{filename}`, kind: `{document_kind}`)",
            f"- Question: `{q_label}` (number {question_number})",
        ]
        if exam_citation:
            meta_lines.append(f"- Exam citation: {exam_citation}")
        if self_grade:
            meta_lines.append(f"- Student self-grade: `{self_grade}`")
        if is_post_mock_review:
            meta_lines.append("- Context: Post-mock review (mock has been submitted).")
        if answer_format:
            meta_lines.append(f"- Answer format: `{answer_format}`")
        sections.append("## Question Metadata\n" + "\n".join(meta_lines))

        if course_instructions.strip():
            sections.append("# Course instructions (course/ai-instructions.md)\n\n" + course_instructions.strip())
        if course_inventory:
            inv_lines = "\n".join(f"- {line}" for line in course_inventory[:40])
            sections.append(f"# Read-only course files under `course/`\n{inv_lines}")

        if cached_question:
            sol = (cached_question.get("solution") or "").strip()
            theorems = [t for t in (cached_question.get("keyTheorems") or []) if isinstance(t, str) and t.strip()]
            ref_lines = [
                "## Private Sanity-Check Reference (`solutions.json` — NEVER quote verbatim or force this method over a valid student approach)"
            ]
            if theorems:
                ref_lines.append("Key theorems: " + ", ".join(theorems))
            if sol:
                ref_lines.append(f"Reference solution:\n{sol}")
            sections.append("\n".join(ref_lines))

    if history:
        transcript_lines: list[str] = ["## Earlier conversation in this question thread"]
        for m in history[-20:]:
            role = "Student" if m.get("role") == "user" else "Antigravity"
            txt = (m.get("text") or "").strip()
            if txt:
                transcript_lines.append(f"**{role}:** {txt}")
        if len(transcript_lines) > 1:
            sections.append("\n\n".join(transcript_lines))

    if question_page_files:
        listing = "\n".join(f"- runs/{run_id}/attachments/{name}" for name in question_page_files)
        sections.append(f"Question image(s) (open with Read / read_file):\n{listing}")
    if question_text and question_text.strip():
        sections.append(f"Extracted question text:\n{question_text.strip()}")

    if working_file:
        details = []
        if working_stroke_count is not None:
            details.append(f"{working_stroke_count} strokes")
        if working_page_count is not None:
            details.append(f"{working_page_count} page(s)")
        meta = f" ({', '.join(details)})" if details else ""
        sections.append(
            f"Student's live handwritten working{meta} (INSPECT THIS FIRST with Read / read_file):\n"
            f"- runs/{run_id}/attachments/{working_file}"
        )
    elif working_status == "unchanged":
        sections.append("Student's handwritten working on the canvas is unchanged since the previous turn.")
    elif working_status == "blank":
        sections.append("Student's answer paper is currently blank (no handwritten working yet).")
    elif working_status == "omitted":
        sections.append("Student chose not to attach their canvas working on this turn.")

    if note_files:
        listing = "\n".join(f"- runs/{run_id}/attachments/{name}" for name in note_files)
        sections.append(f"Additional composer sketch/note attachment(s) (open with Read / read_file):\n{listing}")

    sections.append(f"## Student's message\n{message.strip() or '(see attached handwritten working / sketch)'}")
    return "\n\n".join(sections)


class QuestionChatManager:
    def __init__(
        self,
        settings: Settings,
        workspaces: Workspaces,
        runner: ClaudeRunner | RunnerRouter,
        solutions: SolutionsStore | None = None,
    ):
        self.settings = settings
        self.workspaces = workspaces
        self.router = runner if isinstance(runner, RunnerRouter) else RunnerRouter(settings, override=runner)
        self.solutions = solutions or SolutionsStore(settings.solutions_dir, settings.mirror_dir)
        self.dir = settings.data_dir / "question_threads"
        self.dir.mkdir(parents=True, exist_ok=True)
        self.runs: dict[str, Run] = {}
        self._busy: dict[str, str] = {}
        self._sem = asyncio.Semaphore(settings.thread_concurrency)
        self._tasks: set[asyncio.Task] = set()

    async def stop(self) -> None:
        for t in list(self._tasks):
            t.cancel()
        await asyncio.gather(*self._tasks, return_exceptions=True)

    # ------------------------------------------------------------------ state
    def _path(self, thread_id: str) -> Path:
        return self.dir / f"{thread_id}.json"

    def load(self, thread_id: str) -> dict | None:
        return read_json(self._path(thread_id), None)

    def _save(self, state: dict) -> None:
        atomic_write_json(self._path(state["id"]), state)

    def public(self, state: dict) -> dict:
        return {
            "id": state["id"],
            "courseId": state.get("courseId"),
            "courseName": state.get("courseName"),
            "documentKind": state.get("documentKind"),
            "documentTitle": state.get("documentTitle"),
            "filename": state.get("filename"),
            "questionNumber": state.get("questionNumber"),
            "questionLabel": state.get("questionLabel"),
            "triposQuestionId": state.get("triposQuestionId"),
            "createdAt": state["createdAt"],
            "updatedAt": state["updatedAt"],
            "activeRunId": self._busy.get(state["id"]),
            "messages": state["messages"],
        }

    def forget(self, thread_id: str) -> bool:
        if thread_id in self._busy:
            raise ClaudeRequestError(409, "thread_busy", "a reply is still being written")
        try:
            self._path(thread_id).unlink()
            return True
        except FileNotFoundError:
            return False

    def _gc_runs(self) -> None:
        now = time.time()
        for rid, run in list(self.runs.items()):
            if run.done and run.finished_at and now - run.finished_at > RUN_KEEP_S:
                del self.runs[rid]

    @staticmethod
    def _effective_course_id(course_id: str | None) -> str | None:
        if not course_id:
            return None
        s = course_id.strip()
        if not s or s.lower() == UNASSIGNED_COURSE_ID:
            return None
        return s

    # ------------------------------------------------------------------ start a run
    async def start(
        self,
        thread_id: str,
        *,
        payload: dict[str, Any],
        device: str | None,
    ) -> Run:
        if not valid_id(thread_id):
            raise ClaudeRequestError(400, "bad_thread_id", "thread id has invalid characters")
        message = str(payload.get("message") or "")
        working_image = payload.get("workingImage")
        note_attachments = payload.get("noteAttachments") or []
        question_pages = payload.get("questionPages") or []
        if not message.strip() and not working_image and not note_attachments:
            raise ClaudeRequestError(400, "empty_message", "send some text, handwritten working, or a note attachment")
        if thread_id in self._busy:
            raise ClaudeRequestError(409, "thread_busy", "a reply is still being written in this thread")
        self._gc_runs()

        run = Run(new_id("run"), thread_id)
        self._busy[thread_id] = run.id
        staged = self.settings.data_dir / "uploads" / run.id

        try:
            def _prepare_start() -> tuple[dict, list[str], str | None, list[str]]:
                staged.mkdir(parents=True, exist_ok=True)
                q_files: list[str] = []
                total_bytes = 0
                if question_pages:
                    decoded_pages = decode_theory_pages(question_pages)
                    for spec in decoded_pages:
                        name = f"question-p{spec.page_index:02d}{spec.ext}"
                        (staged / name).write_bytes(spec.raw)
                        q_files.append(name)
                        total_bytes += len(spec.raw)

                working_file: str | None = None
                if isinstance(working_image, dict) and working_image.get("data"):
                    mt = str(working_image.get("mediaType") or "image/jpeg").lower()
                    ext = THEORY_MEDIA_TYPES.get(mt)
                    if not ext:
                        raise ClaudeRequestError(400, "bad_attachment", f"unsupported workingImage mediaType {mt!r}")
                    try:
                        raw = base64.b64decode(working_image.get("data", ""), validate=True)
                    except (binascii.Error, ValueError) as exc:
                        raise ClaudeRequestError(400, "bad_attachment", "workingImage data must be valid base64") from exc
                    if not raw:
                        raise ClaudeRequestError(400, "bad_attachment", "workingImage is empty")
                    total_bytes += len(raw)
                    if total_bytes > MAX_THEORY_TOTAL_BYTES:
                        raise ClaudeRequestError(413, "too_large", "total decoded images exceed 15 MB")
                    stem = "".join(c if c.isalnum() or c in "-_" else "-" for c in Path(str(working_image.get("name") or "working")).stem)[:60]
                    working_file = f"working-{stem or 'canvas'}{ext}"
                    (staged / working_file).write_bytes(raw)

                note_files = save_attachments(note_attachments, staged) if note_attachments else []

                course_id = self._effective_course_id(payload.get("courseId"))
                state = self.load(thread_id)
                if not state:
                    state = {
                        "id": thread_id,
                        "courseId": course_id,
                        "courseName": payload.get("courseName"),
                        "documentKind": payload.get("documentKind") or "exampleSheet",
                        "documentTitle": payload.get("documentTitle") or payload.get("filename") or "Question",
                        "filename": payload.get("filename") or "sheet.pdf",
                        "sheetHash": payload.get("sheetHash"),
                        "questionNumber": int(payload.get("questionNumber") or 1),
                        "questionLabel": payload.get("questionLabel") or f"Q{payload.get('questionNumber') or 1}",
                        "triposQuestionId": payload.get("triposQuestionId"),
                        "sessionId": str(uuid.uuid4()),
                        "sessionStarted": False,
                        "provider": None,
                        "workspaceKey": None,
                        "contextHash": None,
                        "createdAt": now_iso(),
                        "updatedAt": now_iso(),
                        "messages": [],
                    }
                else:
                    # Upgrade/update course metadata seamlessly (zero 409 course_mismatch!).
                    if course_id:
                        state["courseId"] = course_id
                    if payload.get("courseName"):
                        state["courseName"] = payload.get("courseName")
                    if payload.get("questionLabel"):
                        state["questionLabel"] = payload.get("questionLabel")
                    if payload.get("sheetHash"):
                        state["sheetHash"] = payload.get("sheetHash")

                att_names = ([working_file] if working_file else []) + note_files
                state["messages"].append(
                    {
                        "id": run.id + "-u",
                        "role": "user",
                        "text": message,
                        "attachments": att_names,
                        "at": now_iso(),
                        "runId": run.id,
                        "device": device,
                    }
                )
                state["updatedAt"] = now_iso()
                self._save(state)
                return state, q_files, working_file, note_files

            state, q_files, working_file, note_files = await asyncio.to_thread(_prepare_start)
        except BaseException:
            self._busy.pop(thread_id, None)
            await asyncio.to_thread(shutil.rmtree, staged, True)
            raise

        self.runs[run.id] = run
        task = asyncio.create_task(self._execute(state, run, payload, q_files, working_file, note_files))
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)
        return run

    def _prepare_workspace(self, thread_id: str, course_id: str | None) -> tuple[Path, str, str, list[str]]:
        """Bind to the course workspace when mirrored (without requiring card-guidelines.md),
        else fall back to `<data>/workspaces/_questions/<thread_id>/`."""
        eff_cid = self._effective_course_id(course_id)
        if eff_cid:
            try:
                ws = self.workspaces.prepare(eff_cid, require_guidelines=False)
                return ws.root, f"course:{eff_cid}", ws.instructions, ws.inventory(limit=40)
            except ClaudeRequestError as exc:
                log.info("question_chat %s: course workspace %s unavailable (%s); using standalone workspace", thread_id, eff_cid, exc.code)
        standalone = self.workspaces.root / "_questions" / thread_id
        standalone.mkdir(parents=True, exist_ok=True)
        return standalone, f"standalone:{thread_id}", "", []

    async def _execute(
        self,
        state: dict,
        run: Run,
        payload: dict[str, Any],
        q_files: list[str],
        working_file: str | None,
        note_files: list[str],
    ) -> None:
        reply_parts: list[str] = []
        staged = self.settings.data_dir / "uploads" / run.id
        run_dir: Path | None = None
        try:
            await run.emit("run", {"runId": run.id, "threadId": state["id"], "sessionId": state["sessionId"]})
            async with self._sem:
                await run.emit("status", {"text": "Preparing question context"})
                ws_root, ws_key, instructions, inventory = await asyncio.to_thread(
                    self._prepare_workspace, state["id"], state.get("courseId")
                )
                run_dir = ws_root / "runs" / run.id
                att_dir = run_dir / "attachments"
                att_dir.mkdir(parents=True, exist_ok=True)

                all_staged = q_files + ([working_file] if working_file else []) + note_files
                if all_staged:
                    def _copy_all() -> None:
                        for name in all_staged:
                            shutil.copy2(staged / name, att_dir / name)
                    await asyncio.to_thread(_copy_all)

                _, cached_q = await asyncio.to_thread(
                    self.solutions.find_question,
                    sheet_hash=payload.get("sheetHash") or state.get("sheetHash"),
                    filename=payload.get("filename") or state.get("filename"),
                    course_id=state.get("courseId"),
                    question_number=int(payload.get("questionNumber") or state.get("questionNumber") or 1),
                )

                ctx_hash = hashlib.sha256(
                    f"{ws_key}\0{instructions}\0{bool(cached_q)}".encode("utf-8")
                ).hexdigest()[:16]
                lane = self.router.resolve("threads")

                prev_provider = state.get("provider")
                prev_ws_key = state.get("workspaceKey")
                needs_fresh_session = bool(
                    state["sessionStarted"]
                    and (
                        (prev_provider and prev_provider != lane.provider)
                        or (prev_ws_key and prev_ws_key != ws_key)
                    )
                )
                if needs_fresh_session:
                    state["sessionId"] = str(uuid.uuid4())
                    state["sessionStarted"] = False

                working_img = payload.get("workingImage") if isinstance(payload.get("workingImage"), dict) else {}

                async def attempt(history: list[dict] | None) -> dict:
                    include = not state["sessionStarted"] or state.get("contextHash") != ctx_hash
                    prompt = question_chat_prompt(
                        run_id=run.id,
                        include_context=include,
                        document_title=str(payload.get("documentTitle") or state.get("documentTitle") or "Question"),
                        filename=str(payload.get("filename") or state.get("filename") or "sheet.pdf"),
                        course_name=payload.get("courseName") or state.get("courseName"),
                        document_kind=str(payload.get("documentKind") or state.get("documentKind") or "exampleSheet"),
                        question_number=int(payload.get("questionNumber") or state.get("questionNumber") or 1),
                        question_label=str(payload.get("questionLabel") or state.get("questionLabel") or "Q1"),
                        exam_citation=payload.get("examCitation"),
                        self_grade=payload.get("selfGrade"),
                        is_post_mock_review=bool(payload.get("isPostMockReview")),
                        answer_format=payload.get("answerFormat"),
                        message=str(payload.get("message") or ""),
                        question_text=payload.get("questionText"),
                        question_page_files=q_files,
                        working_status=str(payload.get("workingStatus") or ("updated" if working_file else "blank")),
                        working_file=working_file,
                        working_stroke_count=working_img.get("strokeCount"),
                        working_page_count=working_img.get("pageCount"),
                        note_files=note_files,
                        cached_question=cached_q,
                        course_instructions=instructions,
                        course_inventory=inventory,
                        history=history,
                    )
                    req = RunRequest(
                        prompt=prompt,
                        cwd=ws_root,
                        session_id=state["sessionId"],
                        resume=state["sessionStarted"],
                        model=lane.model,
                        tools=lane.tools,
                        effort=lane.effort,
                        timeout_s=self.settings.thread_timeout_s,
                        extra_args=lane.extra_args,
                        disable_auto_memory=True,
                        warm=lane.warm,
                    )
                    result = None
                    async for ev in lane.runner.run(req):
                        if ev.type == "session":
                            sid = ev.data.get("sessionId")
                            if sid:
                                state["sessionId"] = sid
                            if not state["sessionStarted"]:
                                state["sessionStarted"] = True
                                state["provider"] = lane.provider
                                state["workspaceKey"] = ws_key
                                await asyncio.to_thread(self._save, state)
                        elif ev.type == "status":
                            await run.emit("status", ev.data)
                        elif ev.type == "delta":
                            reply_parts.append(ev.data.get("text", ""))
                            await run.emit("delta", ev.data)
                        elif ev.type == "result":
                            result = ev.data
                            if result.get("sessionId"):
                                state["sessionId"] = result["sessionId"]
                        elif ev.type == "error":
                            raise RunFailed(ev.data.get("code", "claude_error"), ev.data.get("message", "AI run failed"))
                    if result is None:
                        raise RunFailed("claude_error", "AI runner produced no result")
                    if result.get("isError"):
                        raise RunFailed(result.get("code") or "claude_error", result.get("text") or "AI reported an error")
                    state["sessionStarted"] = True
                    state["provider"] = lane.provider
                    state["workspaceKey"] = ws_key
                    state["contextHash"] = ctx_hash
                    return result

                try:
                    result = await attempt(state["messages"][:-1] if needs_fresh_session else None)
                except RunFailed as exc:
                    if exc.code == "session_not_found":
                        await run.emit("status", {"text": "Starting a fresh session"})
                        state["sessionId"] = str(uuid.uuid4())
                        state["sessionStarted"] = False
                        reply_parts.clear()
                        result = await attempt(state["messages"][:-1])
                    else:
                        fb = self.router.fallback_for("threads", lane, exc.code)
                        if fb is None:
                            raise
                        log.warning(
                            "question_chat %s: %s failed (%s); falling back to %s",
                            state["id"],
                            lane.provider,
                            exc.code,
                            fb.provider,
                        )
                        lane = fb
                        await run.emit("status", {"text": "Switching AI lane…"})
                        state["sessionId"] = str(uuid.uuid4())
                        state["sessionStarted"] = False
                        reply_parts.clear()
                        result = await attempt(state["messages"][:-1])

                raw_text = result.get("text") or "".join(reply_parts)
                text, theory_raw, proposals_raw, weaknesses_raw = extract_inline_blocks(raw_text)
                theory_cards = normalize_generated_theory_cards(theory_raw)
                proposals = normalize_proposals(run.id, proposals_raw)
                weaknesses = normalize_weaknesses(weaknesses_raw)
                msg = {
                    "id": run.id + "-a",
                    "role": "assistant",
                    "text": text,
                    "at": now_iso(),
                    "runId": run.id,
                    "proposals": proposals,
                    "theoryCards": theory_cards,
                    "detectedWeaknesses": weaknesses,
                    "lint": lint_html(text),
                }
                state["messages"].append(msg)
                state["updatedAt"] = now_iso()
                await asyncio.to_thread(self._save, state)
                await asyncio.to_thread(shutil.rmtree, staged, True)
                if run_dir is not None:
                    await asyncio.to_thread(shutil.rmtree, run_dir, True)
                await run.emit(
                    "done",
                    {
                        "runId": run.id,
                        "message": msg,
                        "usage": {k: result.get(k) for k in ("costUsd", "durationMs", "numTurns")},
                    },
                )
        except RunFailed as exc:
            await self._fail(state, run, exc.code, exc.message)
        except ClaudeRequestError as exc:
            await self._fail(state, run, exc.code, exc.message)
        except asyncio.CancelledError:
            await self._fail(state, run, "cancelled", "the server is shutting down")
            raise
        except Exception as exc:  # pragma: no cover - defensive
            log.exception("question_chat run %s crashed", run.id)
            await self._fail(state, run, "internal_error", str(exc))
        finally:
            self._busy.pop(state["id"], None)

            def _cleanup() -> None:
                shutil.rmtree(staged, ignore_errors=True)
                if run_dir is not None:
                    shutil.rmtree(run_dir, ignore_errors=True)

            try:
                await asyncio.to_thread(_cleanup)
            except asyncio.CancelledError:
                _cleanup()
                raise

    async def _fail(self, state: dict, run: Run, code: str, message: str) -> None:
        state["messages"].append(
            {
                "id": run.id + "-a",
                "role": "assistant",
                "text": "",
                "at": now_iso(),
                "runId": run.id,
                "error": {"code": code, "message": message},
            }
        )
        state["updatedAt"] = now_iso()
        self._save(state)
        await run.emit("error", {"runId": run.id, "code": code, "message": message})
