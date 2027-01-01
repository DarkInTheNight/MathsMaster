"""Prompt building for jobs and thread turns.

* Batch card-generation/enhancement jobs carry the app adapter, the owner's
  `AI/card-guidelines.md` verbatim, course `ai-instructions.md` and the course
  file inventory.
* Per-card chat threads and fast-lane one-shot helpers (`check_attempt`,
  `transcribe`, `explain`) use a lean prompt (~1 KB) without dumping the 15.5 KB
  batch card-generation guidelines, and return proposed edits inline so they
  avoid extra file-write tool round-trips.
"""

from __future__ import annotations

import json
import re
from importlib import resources

from ..solutions import PREPARE_SOLUTIONS_SCHEMA, prepare_solutions_prompt
from . import lecture_range
from .workspace import Workspace

JOB_KINDS = ("generate_cards", "enhance_cards", "explain", "check_attempt", "transcribe", "prepare_solutions")
FAST_JOB_KINDS = ("explain", "check_attempt", "transcribe")
BATCH_JOB_KINDS = ("generate_cards", "enhance_cards", "prepare_solutions")
INTENTS = ("chat", "explain", "check_attempt")

# Flashcard checks only flag genuinely important gaps; thorough mistake logging belongs to
# example sheets / exam practice.
FLASHCARD_MAX_WEAKNESSES = 2

FLASHCARD_WEAKNESS_RULES = (
    "- `detectedWeaknesses` is PRACTICAL and SELECTIVE for flashcards. Flashcards are dense: students "
    "often write shorthand or skip trivial details they already know. DO NOT log minor omissions, "
    "shorthand notation, or small skipped steps as `detectedWeaknesses` (if helpful, mention them "
    "gently in the prose `html` feedback only). ONLY log a weakness for a major conceptual error, a "
    "wrong mathematical claim, a fundamental proof gap, or a clearly recurring pattern: at most "
    f"{FLASHCARD_MAX_WEAKNESSES} per attempt, and `[]` for minor slips. Full, thorough mistake logging "
    "belongs to example sheets and exam practice, not to flashcard checks. Each entry is "
    '`{"category": "<e.g. missing_hypothesis|quantifier_error|sign_error|edge_case|proof_structure|definition_gap>", '
    '"concept": "<topic/concept>", "summary": "<concise description of the slip>"}`.'
)

SHEET_WEAKNESS_RULES = (
    "- Also include `detectedWeaknesses`: an array of 0–5 concise weakness entries "
    '`{"category": "<e.g. missing_hypothesis|quantifier_error|sign_error|edge_case|proof_structure|definition_gap>", '
    '"concept": "<topic/concept>", "summary": "<concise description of the recurring slip>"}` '
    "(use `[]` if the attempt shows no weaknesses). Example sheets and exam practice deserve thorough "
    "mistake logging, but still skip pure typos."
)

THREAD_SELECTIVE_NOTE = (
    "Be practical, not nit-picky: flashcards are dense and students write shorthand or skip trivial "
    "details they already know. Mention minor omissions or notation shortcuts gently in passing (or not "
    "at all); only dwell on a major conceptual error, a wrong mathematical claim, or a fundamental proof "
    "gap. Never present a minor slip as a weakness or a pattern of mistakes."
)


def is_flashcard_check(params: dict) -> bool:
    """A check_attempt on a single flashcard (not a sheet/past-paper question)."""
    if params.get("filename") or params.get("sheetHash") or params.get("questionText"):
        return False
    return bool(params.get("card") or params.get("cardId"))

_INLINE_PROPOSALS = re.compile(r"<!--\s*mm:proposals\s*(\[[\s\S]*?\]|\{[\s\S]*?\})\s*-->", re.M)

_CHAT_RULES = (
    "# MathsMaster tutor\n\n"
    "You are helping one Cambridge Part IB maths student inside **MathsMaster**, their iPad study app.\n\n"
    "Formatting rules:\n"
    "- Conversational reply prose: clean Markdown (`**bold**`, `*italic*`, `- ` bullet lists, blank-line paragraphs) with MathJax `\\( … \\)` / `\\[ … \\]`. NEVER emit raw HTML tags (`<ul>`, `<li>`, `<p>`, `<br>`, `<b>`) in reply prose.\n"
    "- Card HTML subset (`<b> <i> <br> <ul> <li>` plus inline `<svg>` with `stroke=\"currentColor\"` / `fill=\"currentColor\"`) is ONLY for card `front`/`back` fields inside proposals.\n"
    "- Never use `$` or `$$`, and write `&lt;` / `&gt;` for less-than / greater-than inside card HTML.\n"
    "- Every card must stand alone: never use theorem/lemma/equation numbers or refer to other cards.\n"
    "- Edits to existing cards should preserve existing wording when possible (additions only) unless the student asks for a rewrite, correction, or condensation.\n"
    "- Full AI card & deck editing power: you can propose edits to content, kind/label (`Definition`/`Theorem`/`Practice`/`Synthesis`/`Other`/`Bookwork`/`Rider`), tags (`setTags`/`addTags`/`removeTags`), lecture & source links (`lecture`, `sourcePage`, `section`, `sourceDocument`), `starred`/`flagged`, creating/splitting cards at exact slots (`insertAfterCardId`/`insertBeforeCardId`/`courseOrder`), soft-deleting duplicates (`action: \"delete\"`), moving cards across courses (`targetCourseId`/`targetCourseName`), reordering (`courseOrder`/`moveBeforeCardId`/`moveAfterCardId`), Two-Phase pool tier (`poolTier`: `main_pool` | `full_course_only` | `uninitialised`), spot-repeats (`spotRepeatDays`/`spotRepeatDate`/`clearSpotRepeat`), pass clearance (`passClearance`: `clear` | `unclear`), and deck goals (`action: \"deck\"`).\n"
    "- Proactive proposals & clear communication: emit structured proposals whenever the student explicitly asks OR when an error, omission, split, metadata fix, pool-tier change, or schedule change is truly, obviously super helpful from what the student just said (e.g. typo/missing hypothesis, card already known cold, card too dense, needs a spot-repeat tomorrow). Stay quiet on normal Explain questions where nothing on the card needs changing. Whenever you emit proposals, clearly explain in your reply prose what changes you are proposing and why.\n"
    "- Respect valid alternative proof methods: check the student's own approach first rather than forcing a single reference proof.\n"
    "- Keep replies focused and direct. Do not call file tools unless the student explicitly asks about a readable text file or attaches an image you need to read (never open scanned/photo PDFs over 18 MB)."
)


def adapter_text() -> str:
    return resources.files(__package__).joinpath("prompts/app-adapter.md").read_text("utf-8")


def marker(kind: str, out_rel: str) -> str:
    return f"<!-- mm:kind={kind} out={out_rel} -->"


def context_block(ws: Workspace) -> str:
    cards = ws.cards()
    inventory = "\n".join(f"- {line}" for line in ws.inventory()) or "- (no files yet)"
    return "\n\n".join(
        [
            adapter_text().strip(),
            "# The owner's card guidelines (AI/card-guidelines.md, verbatim)\n\n" + ws.guidelines.strip(),
            "# Extra instructions for this course (course/ai-instructions.md)\n\n"
            + (ws.instructions.strip() or "(none)"),
            f"# The course: {ws.course.name}\n\n"
            f"`course/` is a copy of the library folder `{ws.course.folder}`. "
            f"The existing deck is `course/cards.json` ({len(cards)} cards). Files:\n\n{inventory}",
        ]
    )


def chat_context_block(ws: Workspace) -> str:
    """Lean context for interactive chat and fast-lane jobs (no 15.5 KB batch guidelines)."""
    parts = [_CHAT_RULES]
    if ws.instructions.strip():
        parts.append("# Course instructions (course/ai-instructions.md)\n\n" + ws.instructions.strip())
    files = ws.inventory(limit=40)
    inventory = "\n".join(f"- {line}" for line in files) or "- (no files yet)"
    parts.append(
        f"# Course: {ws.course.name}\n\n"
        f"Read-only course files under `course/` (existing deck: `course/cards.json`):\n{inventory}"
    )
    return "\n\n".join(parts)


def chat_context_hash(ws: Workspace) -> str:
    return ws.context_hash(_CHAT_RULES, include_guidelines=False)


def _card_block(card: dict | None, card_id: str | None) -> str:
    if not card:
        return f"(card {card_id} not found in course/cards.json)" if card_id else ""
    keys = (
        "id", "courseId", "courseName", "courseOrder", "front", "back",
        "label", "isBookwork", "isRider", "lecture", "sourcePage", "section",
        "sourceDocument", "tags", "starred", "flagged", "poolTier",
        "clearedCurrentPass", "spotRepeatDue", "source",
    )
    shown = {k: card.get(k) for k in keys if k in card}
    return "```json\n" + json.dumps(shown, ensure_ascii=False, indent=1) + "\n```"


def _deck_context_block(deck_context: dict | None) -> str:
    if not isinstance(deck_context, dict) or not deck_context:
        return ""
    lines: list[str] = []
    if deck_context.get("today"):
        lines.append(f"Today (study day): {deck_context['today']}")
    course = deck_context.get("course")
    if isinstance(course, dict):
        lines.append("Course Exam Mastery state: " + json.dumps(course, ensure_ascii=False))
    other = deck_context.get("otherCourses")
    if isinstance(other, list) and other:
        lines.append("Other courses (for cross-course moves): " + ", ".join(
            f"{c.get('name')} ({c.get('id')})" for c in other[:40] if isinstance(c, dict)
        ))
    docs = deck_context.get("documents")
    if isinstance(docs, list) and docs:
        lines.append("Course documents (for sourceDocument): " + ", ".join(str(d) for d in docs[:40]))
    outline = deck_context.get("deckOutline")
    if isinstance(outline, list) and outline:
        outline_lines = []
        for item in outline[:1200]:
            if not isinstance(item, dict):
                continue
            bits = [f"id={item.get('id')}"]
            if item.get("order") is not None:
                bits.append(f"#{item['order']}")
            if item.get("lecture") is not None:
                bits.append(f"L{item['lecture']}")
            if item.get("label"):
                bits.append(str(item["label"]))
            if item.get("pool"):
                bits.append(str(item["pool"]))
            if item.get("starred"):
                bits.append("★")
            front = str(item.get("front") or "")[:110]
            outline_lines.append(f"- [{' | '.join(bits)}] {front}")
        lines.append(f"Live deck outline ({len(outline)} cards):\n" + "\n".join(outline_lines))
    return "\n\n".join(lines)


def _attachments_block(run_id: str, names: list[str]) -> str:
    if not names:
        return ""
    return "Attached with this request (open them with Read / read_file):\n" + "\n".join(
        f"- runs/{run_id}/attachments/{n}" for n in names
    )


def job_output_schema(kind: str) -> dict | None:
    """JSON schema for structured output on `agy --json-schema`."""
    report_schema = {
        "type": "object",
        "properties": {
            "summary": {"type": "string"},
            "possibleErrors": {"type": "array", "items": {"type": "object"}},
            "unclear": {"type": "array", "items": {"type": "object"}},
            "notDone": {"type": "array", "items": {"type": "string"}},
        },
        "required": ["summary", "possibleErrors", "unclear", "notDone"],
    }
    if kind == "generate_cards":
        return {
            "type": "object",
            "properties": {
                "cards": {
                    "type": "array",
                    "items": {
                        "type": "object",
                        "properties": {
                            "front": {"type": "string"},
                            "back": {"type": "string"},
                            "label": {"type": "string", "enum": ["Definition", "Theorem", "Practice", "Synthesis", "Other"]},
                            "lecture": {"type": ["integer", "null"]},
                            "source": {"type": ["object", "null"]},
                            "tags": {"type": "array", "items": {"type": "string"}},
                            "status": {"type": "string"},
                        },
                        "required": ["front", "back", "label"],
                    },
                },
                "report": report_schema,
                "handoff": {
                    "type": "object",
                    "properties": {
                        "definitionsAndNotation": {"type": "array", "items": {"type": "string"}},
                        "completedSpillovers": {"type": "array", "items": {"type": "string"}},
                    },
                },
            },
            "required": ["cards", "report"],
        }
    if kind == "enhance_cards":
        return {
            "type": "object",
            "properties": {
                "changes": {
                    "type": "array",
                    "items": {
                        "type": "object",
                        "properties": {
                            "cardId": {"type": "string"},
                            "front": {"type": "string"},
                            "back": {"type": "string"},
                            "summary": {"type": "string"},
                        },
                        "required": ["cardId", "summary"],
                    },
                },
                "report": report_schema,
            },
            "required": ["changes", "report"],
        }
    if kind == "explain":
        return {
            "type": "object",
            "properties": {"html": {"type": "string"}},
            "required": ["html"],
        }
    if kind == "transcribe":
        return {
            "type": "object",
            "properties": {
                "html": {"type": "string"},
                "unclear": {"type": "array", "items": {"type": "string"}},
            },
            "required": ["html", "unclear"],
        }
    if kind == "check_attempt":
        return {
            "type": "object",
            "properties": {
                "verdict": {"type": "string", "enum": ["correct", "minor_issues", "incomplete", "incorrect"]},
                "summary": {"type": "string"},
                "html": {"type": "string"},
                "issues": {
                    "type": "array",
                    "items": {
                        "type": "object",
                        "properties": {
                            "quote": {"type": "string"},
                            "problem": {"type": "string"},
                            "suggestion": {"type": "string"},
                        },
                    },
                },
                "detectedWeaknesses": {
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
            "required": ["verdict", "summary", "html", "issues"],
        }
    if kind == "prepare_solutions":
        return PREPARE_SOLUTIONS_SCHEMA
    return None


def _cached_solution_block(cached_solution: dict | None) -> str:
    if not cached_solution:
        return ""
    sol = (cached_solution.get("solution") or "").strip()
    theorems = [t for t in (cached_solution.get("keyTheorems") or []) if isinstance(t, str) and t.strip()]
    if not sol and not theorems:
        return ""
    lines = [
        "# Cached AI reference solution (SANITY CHECK ONLY — NOT a rigid script)",
        "Multiple valid proof methods exist. NEVER penalise or redirect the student merely because their "
        "method differs from this reference. Verify the student's own approach on its mathematical merits first, "
        "and NEVER reveal or copy this reference solution into your feedback.",
    ]
    if theorems:
        lines.append("Key theorems from reference: " + ", ".join(theorems))
    if sol:
        lines.append(f"Reference solution (private sanity check only):\n{sol}")
    return "\n\n".join(lines)


def _range_section(params: dict) -> str:
    block = lecture_range.range_block(params)
    return f"\n\n{block}" if block else ""


def job_task(
    kind: str,
    params: dict,
    ws: Workspace,
    run_id: str,
    attachments: list[str],
    *,
    cached_solution: dict | None = None,
) -> str:
    out = f"runs/{run_id}/out/result.json"
    cards = ws.cards()
    extra = (params.get("instructions") or "").strip()
    extra_block = f"\n\nThe student adds: {extra}" if extra else ""
    att = _attachments_block(run_id, attachments)

    if kind == "generate_cards":
        docs = "these documents: " + ", ".join(ws.doc_display_path(d) for d in params["documents"]) if params.get("documents") else ""
        if params.get("lectures"):
            scope = f"lectures {params['lectures']}" + (f", in {docs}" if docs else "")
        else:
            scope = docs or "the whole course"
        return (
            f"# Task: generate cards for {ws.course.name}, {scope}\n\n"
            "Follow the guidelines' workflow end to end: read all the relevant material first, chunk it, "
            "plan and write the cards cleanly. Don't duplicate cards already in `course/cards.json`; "
            "if an existing card covers something, leave it. Do not grep or re-read `result.json` after writing it."
            f"{extra_block}{_range_section(params)}\n\n{att}\n\n"
            f"# Output\n\nWrite `{out}` (or return the JSON directly when schema-constrained):\n"
            '{"cards": [{"front": "...", "back": "...", "label": "Theorem", "lecture": 14, '
            '"source": {"document": "Lecture notes/LA notes.pdf", "page": 61}, "tags": ["..."], "status": "new"}], '
            '"report": {"summary": "...", "possibleErrors": [], "unclear": [], "notDone": []}}'
        )
    if kind == "enhance_cards":
        ids = params.get("cardIds") or []
        which = (
            "these cards: " + ", ".join(ids) if ids else f"the whole deck ({len(cards)} cards)"
        )
        return (
            f"# Task: enhance existing cards in {ws.course.name}: {which}\n\n"
            "Apply the guidelines' rules for existing cards. Edits are additions only: keep every character "
            "of the original, only insert. Only list cards you actually change. Do not grep `result.json` after writing."
            f"{extra_block}\n\n{att}\n\n"
            f"# Output\n\nWrite `{out}`:\n"
            '{"changes": [{"cardId": "<id from cards.json>", "front": "<full new front, or omit if unchanged>", '
            '"back": "<full new back, or omit>", "summary": "what you added and why"}], '
            '"report": {"summary": "...", "possibleErrors": [], "unclear": [], "notDone": []}}'
        )
    card_id = params.get("cardId")
    card = params.get("card") or (cards.get(card_id) if card_id else None)
    if kind == "explain":
        q = (params.get("question") or "").strip()
        return (
            f"# Task: explain a card from {ws.course.name}\n\n{_card_block(card, card_id)}\n\n"
            + (f"The student asks: {q}\n\n" if q else "Explain the card's content so it makes sense: the idea, why each step holds, and how it connects to the rest of the course.\n\n")
            + f"{att}\n\n# Output\n\nWrite `{out}`: " + '{"html": "<the explanation, card HTML subset + MathJax>"}'
        )
    if kind == "check_attempt":
        ref_parts: list[str] = []
        if card or card_id:
            ref_parts.append(_card_block(card, card_id))
        if params.get("filename"):
            q_label = f", question {params['questionNumber']}" if params.get("questionNumber") else ""
            ref_parts.append(f"Sheet / past paper: `{params['filename']}`{q_label}")
        if params.get("questionText"):
            ref_parts.append(f"Question text:\n{str(params['questionText']).strip()}")
        ref_sol = _cached_solution_block(cached_solution)
        if ref_sol:
            ref_parts.append(ref_sol)
        ref_section = "\n\n".join(p for p in ref_parts if p)
        return (
            f"# Task: check the student's handwritten attempt from {ws.course.name}\n\n"
            f"{ref_section}\n\n{att}\n\n"
            "Pedagogy & checking rules (STRICT):\n"
            "- Multiple valid proof methods exist. Any reference card back or cached AI solution is ONLY one "
            "sanity-check reference, NEVER a rigid script.\n"
            "- Read and evaluate the student's handwritten working and thought process FIRST on its own "
            "mathematical merits.\n"
            "- If the student uses a valid alternative proof or salvageable method, respect and guide THEIR "
            "method rather than forcing them onto the reference approach.\n"
            "- Be precise, kind, and deeply Socratic: say clearly what is right, pinpoint any logical slip or "
            "missing hypothesis, and in `suggestion` give the minimum guiding question or concept nudge needed "
            "without writing out or spoiling the rest of the proof. Do not grade for them.\n"
            + (FLASHCARD_WEAKNESS_RULES if is_flashcard_check(params) else SHEET_WEAKNESS_RULES)
            + "\n"
            f"{extra_block}\n\n# Output\n\nWrite `{out}`: "
            '{"verdict": "correct|minor_issues|incomplete|incorrect", "summary": "one line", '
            '"html": "<feedback, card HTML subset + MathJax>", '
            '"issues": [{"quote": "what they wrote", "problem": "...", "suggestion": "..."}], '
            '"detectedWeaknesses": [{"category": "...", "concept": "...", "summary": "..."}]}'
        )
    if kind == "prepare_solutions":
        filename = str(params.get("filename") or params.get("documentPath") or "sheet.pdf")
        doc_rel = f"course/{params['documentPath']}" if params.get("documentPath") else None
        q_nums = params.get("questionNumbers") if isinstance(params.get("questionNumbers"), list) else None
        return prepare_solutions_prompt(
            filename=filename,
            run_id=run_id,
            document_rel=doc_rel,
            question_text=params.get("questionText"),
            attachments=attachments,
            question_numbers=[int(n) for n in q_nums if isinstance(n, int) and n >= 1] if q_nums else None,
        )
    if kind == "transcribe":
        mode = params.get("mode", "card")
        what = {
            "math": "a single MathJax expression (no surrounding prose)",
            "text": "prose with inline MathJax",
            "card": "card-ready HTML subset + MathJax, keeping the structure (lists, display maths)",
        }.get(mode, "card-ready HTML subset + MathJax")
        return (
            f"# Task: transcribe handwriting from {ws.course.name}\n\n{att}\n\n"
            f"Transcribe the attached handwriting into {what}. Use the course's notation. "
            "Mark genuinely unreadable parts as [unclear: read as …].\n\n"
            f"# Output\n\nWrite `{out}`: " + '{"html": "...", "unclear": ["..."]}'
        )
    raise ValueError(kind)


def job_prompt(
    kind: str,
    params: dict,
    ws: Workspace,
    run_id: str,
    attachments: list[str],
    task: str | None = None,
    *,
    cached_solution: dict | None = None,
) -> str:
    if kind == "prepare_solutions":
        return task if task is not None else job_task(kind, params, ws, run_id, attachments)
    ctx = chat_context_block(ws) if kind in FAST_JOB_KINDS else context_block(ws)
    return "\n\n".join(
        [
            marker(kind, f"runs/{run_id}/out"),
            "# MathsMaster request",
            ctx,
            task if task is not None else job_task(kind, params, ws, run_id, attachments, cached_solution=cached_solution),
        ]
    )


def text_documents_task(params: dict, ws: Workspace, run_id: str, documents: list[str]) -> str:
    """generate_cards over the documents Claude can read itself (text PDFs, other files), when scanned PDFs are handled separately."""
    return job_task("generate_cards", {**params, "documents": documents}, ws, run_id, [])


def pages_task(
    params: dict,
    ws: Workspace,
    run_id: str,
    *,
    document: str,
    first: int,
    last: int,
    total_pages: int,
    pages_dir: str,
    context_page: int | None,
    chunk: int,
    chunks: int,
    earlier_fronts: list[str],
    lookahead_pages: list[int] | None = None,
    glossary: list[str] | None = None,
    previous_spillovers: list[str] | None = None,
) -> str:
    """One chunk of a scanned/handwritten PDF: the model reads the rendered page images, not the PDF."""
    out = f"runs/{run_id}/out/result.json"
    extra = (params.get("instructions") or "").strip()
    extra_block = f"\n\nThe student adds: {extra}" if extra else ""
    lectures = f"\n\nOnly make cards for lectures {params['lectures']} (the notes' headings or dates tell you which lecture a page belongs to); skip pages outside that range." if params.get("lectures") else ""
    names = f"{pages_dir}/page-{first:04d}.jpg" + (f" … {pages_dir}/page-{last:04d}.jpg" if last > first else "")
    la = [p for p in (lookahead_pages or []) if p > last]
    boundary_lines: list[str] = []
    if la:
        la_range = f"{la[0]}–{la[-1]}" if len(la) > 1 else str(la[0])
        la_files = ", ".join(f"`{pages_dir}/page-{p:04d}.jpg`" for p in la)
        boundary_lines.append(
            f"Pages {first}–{last} are your primary pages. Pages {la_range} ({la_files}) are read-only look-ahead context: "
            "if a theorem, definition, or proof STARTS on your primary pages and continues onto the look-ahead pages, "
            "FINISH it completely here (and list it under `handoff.completedSpillovers` so the next chunk skips it). "
            "Do NOT start new cards for content that begins on the look-ahead pages."
        )
    else:
        boundary_lines.append(f"Pages {first}–{last} are your primary pages (this is the final part of the document).")
    if context_page:
        boundary_lines.append(
            f"Conversely, if something started on a previous chunk's pages and only finishes on your first page(s), "
            "SKIP it (the previous chunk already finished it). "
            f"`{pages_dir}/page-{context_page:04d}.jpg` (page {context_page}) is read-only look-behind context so you can "
            "see where earlier items began; do not make cards for content that started on it."
        )
    boundary_block = "\n\n# Boundary ownership rule\n\n" + "\n\n".join(boundary_lines)

    spillovers_block = ""
    if previous_spillovers:
        shown_sp = "\n".join(f"- {s}" for s in previous_spillovers)
        spillovers_block = (
            "\n\n# Already completed across the previous boundary (SKIP these)\n\n"
            "The previous chunk already finished these spillover items using its look-ahead pages — do NOT repeat them:\n"
            f"{shown_sp}"
        )

    glossary_block = ""
    if glossary:
        shown_gl = "\n".join(f"- {g}" for g in glossary)
        glossary_block = (
            "\n\n# Running course glossary & notation (from earlier pages)\n\n"
            "Keep symbols, definitions, and conventions consistent with these earlier items:\n"
            f"{shown_gl}"
        )

    earlier = ""
    if earlier_fronts:
        shown = "\n".join(f"- {f}" for f in earlier_fronts)
        earlier = (
            "\n\nCards already made from the earlier pages of this document (fronts only; don't repeat any of them, and don't "
            f"write a second card for something they already cover):\n{shown}"
        )
    return (
        f"# Task: generate cards for {ws.course.name} from pages {first}–{last} of `{document}` (part {chunk} of {chunks}; the document has {total_pages} pages)\n\n"
        f"`{ws.doc_display_path(document)}` is a scanned, handwritten notebook: every page is a photo with no text layer, and the file is far too large "
        "for a PDF reader. **Don't open the PDF.** The server rendered the pages of this part to images for you "
        f"(long edge about 1600 px): primary pages {names}. The number in each file name is the page number in the PDF.\n\n"
        f"Open every primary page image from {first} to {last} with Read / read_file, in order, and read it carefully (open look-ahead/look-behind "
        "context images whenever an item crosses a boundary): it is handwriting, so apply the "
        "guidelines' rules for handwritten notes in full (transcribe faithfully, keep the author's notation, and where a word or symbol "
        "can't be read with confidence write `[unclear in notes: read as …]` and list it in the report's `unclear`). Zero omission "
        "still applies to every primary page of this part: skipping a page means writing it under `notDone`. Write clean cards directly; "
        f"do NOT grep or re-read `result.json` afterwards (the server checks it automatically).{boundary_block}{spillovers_block}{glossary_block}{earlier}{lectures}{extra_block}{_range_section(params)}\n\n"
        f"Each card's `source` is `{{\"document\": \"{document}\", \"page\": <the PDF page number, as in the file name>}}`.\n\n"
        "Also include a compact `handoff` object for the next chunk:\n"
        "- `handoff.definitionsAndNotation`: key new definitions, symbols, and notation introduced on your primary pages "
        '(e.g. `"G_X(s) = E[s^X] (p. 4)"`, `"Branching process Z_n (p. 12)"`).\n'
        "- `handoff.completedSpillovers`: theorems, definitions, or proofs that started on your primary pages and were finished "
        'using the look-ahead pages (e.g. `"Proof of Extinction Theorem (p. 55–56)"`), or `[]` if none.\n\n'
        f"# Output\n\nWrite `{out}` (or return the JSON directly when schema-constrained):\n"
        '{"cards": [{"front": "...", "back": "...", "label": "Theorem", "lecture": 14, '
        f'"source": {{"document": "{document}", "page": {first}}}, "tags": ["..."], "status": "new"}}], '
        '"report": {"summary": "...", "possibleErrors": [], "unclear": [], "notDone": []}, '
        '"handoff": {"definitionsAndNotation": ["..."], "completedSpillovers": []}}'
    )


def fix_prompt(kind: str, run_id: str, errors: list[str]) -> str:
    listed = "\n".join(f"- {e}" for e in errors[:80])
    more = f"\n- … and {len(errors) - 80} more" if len(errors) > 80 else ""
    return (
        f"{marker(kind, f'runs/{run_id}/out')}\n\n"
        f"The server's checks found problems in `runs/{run_id}/out/result.json`:\n\n{listed}{more}\n\n"
        f"Read `runs/{run_id}/out/result.json`, fix every listed problem (keeping the rest of your work), "
        "and write the complete file again (or return the corrected JSON directly when schema-constrained)."
    )


def extract_inline_proposals(text: str) -> tuple[str, list[dict] | None]:
    """Strip any trailing `<!-- mm:proposals [...] -->` block from reply text and parse it.

    Returns (cleaned_text, parsed_proposals_or_None). If the block is present but invalid JSON,
    returns (cleaned_text, [{"error": "inline proposals block was not valid JSON"}]).
    """
    matches = list(_INLINE_PROPOSALS.finditer(text))
    if not matches:
        return text, None
    raw_json = matches[-1].group(1)
    cleaned = _INLINE_PROPOSALS.sub("", text).strip()
    try:
        parsed = json.loads(raw_json)
    except json.JSONDecodeError:
        return cleaned, [{"error": "inline proposals block was not valid JSON"}]
    if isinstance(parsed, dict):
        parsed = parsed.get("proposals", [parsed])
    return cleaned, parsed if isinstance(parsed, list) else []


def thread_prompt(
    *,
    ws: Workspace,
    run_id: str,
    include_context: bool,
    intent: str,
    message: str,
    card: dict | None,
    card_id: str | None,
    deck_context: dict | None = None,
    attachments: list[str],
    history: list[dict] | None = None,
) -> str:
    parts = [marker("thread", f"runs/{run_id}/out")]
    if include_context:
        parts += ["# MathsMaster conversation", chat_context_block(ws)]
        if card_id:
            parts.append(
                "# This conversation\n\nIt is the thread for one card. You have full editing power to propose "
                "changes to this card, other cards in the deck, new/split cards, soft-deletes, reordering, "
                "pool tier, spot-repeats, pass clearance, or deck goals; the student applies or undoes them in 1 tap."
            )
        else:
            parts.append(f"# This conversation\n\nIt is the general thread for the course {ws.course.name}.")
        if history:
            lines = [f"**{m['role']}:** {m.get('text', '')}" for m in history[-20:] if m.get("text")]
            if lines:
                parts.append("# Earlier messages in this thread (the previous session was lost)\n\n" + "\n\n".join(lines))
    if card_id or card:
        parts.append("# The card as it is now\n\n" + _card_block(card, card_id))
    dc = _deck_context_block(deck_context)
    if dc:
        parts.append("# Live deck & Exam Mastery context\n\n" + dc)
    if intent == "explain":
        parts.append("The student pressed **Explain**: explain this card clearly so the intuition and every step make sense.")
    elif intent == "check_attempt":
        parts.append(
            "The student pressed **Check my attempt**: read their handwritten working (attached) FIRST on its "
            "own mathematical merits. Multiple valid proof methods exist — treat the card back as one reference "
            "only, never a rigid script. Respect valid alternative proofs, say clearly what is right, pinpoint "
            "any missing step or logical slip, and guide them Socratically with the minimum nudge without "
            "spoiling the rest of the proof, before they grade.\n\n" + THREAD_SELECTIVE_NOTE
        )
    att = _attachments_block(run_id, attachments)
    if att:
        parts.append(att)
    if message.strip():
        parts.append("# The student says\n\n" + message.strip())
    parts.append(
        "# How to answer\n\nReply directly in clean Markdown with MathJax (`- ` bullets, never raw `<ul>`/`<li>`/`<p>` HTML tags, no $); card HTML is only for proposal front/back. "
        "Do not write any files. Propose changes whenever asked OR when an error, omission, split, metadata fix, pool change, or schedule change is obvious from the student's message "
        "(stay quiet on normal Explain questions where nothing needs changing). Whenever proposing changes, clearly communicate in your prose what changes and why, and append a single block at the very end:\n"
        '<!-- mm:proposals [{"action": "edit", "cardId": "<uuid or omit for current card>", '
        '"front": "<full new front or omit>", "back": "<full new back or omit>", '
        '"kind": "Definition|Theorem|Practice|Synthesis|Other|Bookwork|Rider", '
        '"setTags": ["..."], "addTags": ["..."], "removeTags": ["..."], '
        '"lecture": 8, "clearLecture": false, "sourcePage": 42, "section": "3.2", "sourceDocument": "...", "clearSource": false, '
        '"starred": true, "flagged": false, "poolTier": "main_pool|full_course_only|uninitialised", '
        '"courseOrder": 12, "moveBeforeCardId": "<uuid>", "moveAfterCardId": "<uuid>", "targetCourseId": "<uuid>", '
        '"spotRepeatDays": 1, "spotRepeatDate": "YYYY-MM-DD", "clearSpotRepeat": false, "passClearance": "clear|unclear", '
        '"reason": "what changes and why"}, '
        '{"action": "create", "front": "<standalone front>", "back": "<card HTML + MathJax back>", '
        '"kind": "Definition|Theorem|Practice|Synthesis|Other", "tags": ["topic-tag"], "lecture": 8, "starred": false, '
        '"poolTier": "main_pool", "insertAfterCardId": "<uuid>", "insertBeforeCardId": "<uuid>", "courseOrder": 12, "reason": "..."}, '
        '{"action": "delete", "cardId": "<uuid>", "reason": "duplicate of #31"}, '
        '{"action": "deck", "courseId": "<uuid or omit>", "applyGlobally": false, "markInitialised": true, '
        '"targetPasses": 3, "targetDate": "YYYY-MM-DD", "currentPass": 1, "resetCurrentPass": false, "resetPasses": false, "reason": "..."}] -->\n'
        "Use `resetCurrentPass: true` to restart the current pass from #1 without losing prior pass history; use `resetPasses: true` only for a full pass-cycle reset; use `passClearance: \"unclear\"` to unmark specific cards. "
        "Omit unchanged optional keys from each proposal object, and omit the block entirely if you are not proposing anything."
    )
    return "\n\n".join(parts)
