"""Prompt building for jobs and thread turns.

Every first turn of a session carries the app adapter, the owner's card
guidelines verbatim, the course's extra instructions and an inventory of the
course files ("whole course plus guidelines, every time", DESIGN.md §5.1).
Resumed thread turns already have that context, so they repeat it only if the
guidelines or instructions changed since.
"""

from __future__ import annotations

import json
from importlib import resources

from .workspace import Workspace

JOB_KINDS = ("generate_cards", "enhance_cards", "explain", "check_attempt", "transcribe")
INTENTS = ("chat", "explain", "check_attempt")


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


def _card_block(card: dict | None, card_id: str | None) -> str:
    if not card:
        return f"(card {card_id} not found in course/cards.json)" if card_id else ""
    shown = {k: card.get(k) for k in ("id", "front", "back", "label", "lecture", "tags", "source") if k in card}
    return "```json\n" + json.dumps(shown, ensure_ascii=False, indent=1) + "\n```"


def _attachments_block(run_id: str, names: list[str]) -> str:
    if not names:
        return ""
    return "Attached with this request (open them with Read):\n" + "\n".join(
        f"- runs/{run_id}/attachments/{n}" for n in names
    )


def job_task(kind: str, params: dict, ws: Workspace, run_id: str, attachments: list[str]) -> str:
    out = f"runs/{run_id}/out/result.json"
    cards = ws.cards()
    extra = (params.get("instructions") or "").strip()
    extra_block = f"\n\nThe student adds: {extra}" if extra else ""
    att = _attachments_block(run_id, attachments)

    if kind == "generate_cards":
        docs = "these documents: " + ", ".join(f"course/{d}" for d in params["documents"]) if params.get("documents") else ""
        if params.get("lectures"):
            scope = f"lectures {params['lectures']}" + (f", in {docs}" if docs else "")
        else:
            scope = docs or "the whole course"
        return (
            f"# Task: generate cards for {ws.course.name}, {scope}\n\n"
            "Follow the guidelines' workflow end to end: read all the relevant material first, chunk it, "
            "plan, write the cards, then check them. Don't duplicate cards already in `course/cards.json`; "
            "if an existing card covers something, leave it."
            f"{extra_block}\n\n{att}\n\n"
            f"# Output\n\nWrite `{out}`:\n"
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
            "of the original, only insert. Only list cards you actually change."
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
            + (f"The student asks: {q}\n\n" if q else "Explain the card's content so it makes sense: the idea, why each step holds, and how it connects to the rest of the course. Use the lecture notes.\n\n")
            + f"{att}\n\n# Output\n\nWrite `{out}`: " + '{"html": "<the explanation, card HTML subset + MathJax>"}'
        )
    if kind == "check_attempt":
        return (
            f"# Task: check the student's handwritten attempt at this card from {ws.course.name}\n\n"
            f"{_card_block(card, card_id)}\n\n{att}\n\n"
            "Read the attempt (the attached image) carefully, compare it with the card and the course, and say "
            "what is right, what is missing and where the logic slips. Be precise and kind; don't grade for them."
            f"{extra_block}\n\n# Output\n\nWrite `{out}`: "
            '{"verdict": "correct|minor_issues|incomplete|incorrect", "summary": "one line", '
            '"html": "<feedback, card HTML subset + MathJax>", '
            '"issues": [{"quote": "what they wrote", "problem": "...", "suggestion": "..."}]}'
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
            f"Transcribe the attached handwriting into {what}. Use the course's notation (check the notes when a "
            "symbol is ambiguous). Mark genuinely unreadable parts as [unclear: read as …].\n\n"
            f"# Output\n\nWrite `{out}`: " + '{"html": "...", "unclear": ["..."]}'
        )
    raise ValueError(kind)


def job_prompt(kind: str, params: dict, ws: Workspace, run_id: str, attachments: list[str], task: str | None = None) -> str:
    return "\n\n".join(
        [
            marker(kind, f"runs/{run_id}/out"),
            "# MathsMaster request",
            context_block(ws),
            task if task is not None else job_task(kind, params, ws, run_id, attachments),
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
) -> str:
    """One chunk of a scanned/handwritten PDF: Claude reads the rendered page images, not the PDF."""
    out = f"runs/{run_id}/out/result.json"
    extra = (params.get("instructions") or "").strip()
    extra_block = f"\n\nThe student adds: {extra}" if extra else ""
    lectures = f"\n\nOnly make cards for lectures {params['lectures']} (the notes' headings or dates tell you which lecture a page belongs to); skip pages outside that range." if params.get("lectures") else ""
    names = f"{pages_dir}/page-{first:04d}.jpg" + (f" … {pages_dir}/page-{last:04d}.jpg" if last > first else "")
    ctx = ""
    if context_page:
        ctx = (
            f"\n\n`{pages_dir}/page-{context_page:04d}.jpg` is page {context_page}, the last page of the previous part. It is there for "
            "context only: don't make cards from content that lies wholly on it (that was done already); but if a topic starts "
            f"there and runs on into page {first}, write it up completely from both pages."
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
        f"`course/{document}` is a scanned, handwritten notebook: every page is a photo with no text layer, and the file is far too large "
        "for your PDF reader. **Don't open the PDF.** The server rendered the pages of this part to images for you "
        f"(long edge about 1600 px): {names}. The number in each file name is the page number in the PDF.\n\n"
        f"Open every page image from {first} to {last} with Read, in order, and read it carefully: it is handwriting, so apply the "
        "guidelines' rules for handwritten notes in full (transcribe faithfully, keep the author's notation, and where a word or symbol "
        "can't be read with confidence write `[unclear in notes: read as …]` and list it in the report's `unclear`). Zero omission "
        "still applies to every page of this part: skipping a page means writing it under `notDone`. Then follow the guidelines' "
        f"workflow for these pages (plan, write the cards, check them).{ctx}{earlier}{lectures}{extra_block}\n\n"
        f"Each card's `source` is `{{\"document\": \"{document}\", \"page\": <the PDF page number, as in the file name>}}`.\n\n"
        f"# Output\n\nWrite `{out}`:\n"
        '{"cards": [{"front": "...", "back": "...", "label": "Theorem", "lecture": 14, '
        f'"source": {{"document": "{document}", "page": {first}}}, "tags": ["..."], "status": "new"}}], '
        '"report": {"summary": "...", "possibleErrors": [], "unclear": [], "notDone": []}}'
    )


def fix_prompt(kind: str, run_id: str, errors: list[str]) -> str:
    listed = "\n".join(f"- {e}" for e in errors[:80])
    more = f"\n- … and {len(errors) - 80} more" if len(errors) > 80 else ""
    return (
        f"{marker(kind, f'runs/{run_id}/out')}\n\n"
        f"The server's checks found problems in `runs/{run_id}/out/result.json`:\n\n{listed}{more}\n\n"
        "Fix every one (keeping the rest of your work) and write the complete file again."
    )


def thread_prompt(
    *,
    ws: Workspace,
    run_id: str,
    include_context: bool,
    intent: str,
    message: str,
    card: dict | None,
    card_id: str | None,
    attachments: list[str],
    history: list[dict] | None = None,
) -> str:
    parts = [marker("thread", f"runs/{run_id}/out")]
    if include_context:
        parts += ["# MathsMaster conversation", context_block(ws)]
        if card_id:
            parts.append(
                "# This conversation\n\nIt is the thread for one card. You can propose edits to it (or new "
                "cards); the student applies or rejects them in the app."
            )
        else:
            parts.append(f"# This conversation\n\nIt is the general thread for the course {ws.course.name}.")
        if history:
            lines = [f"**{m['role']}:** {m.get('text', '')}" for m in history[-20:] if m.get("text")]
            if lines:
                parts.append("# Earlier messages in this thread (the previous session was lost)\n\n" + "\n\n".join(lines))
    if card_id or card:
        parts.append("# The card as it is now\n\n" + _card_block(card, card_id))
    if intent == "explain":
        parts.append("The student pressed **Explain**: explain this card so it makes sense, using the course notes.")
    elif intent == "check_attempt":
        parts.append(
            "The student pressed **Check my attempt**: read their handwritten attempt (attached) against the card "
            "and the course. Say what's right, what's missing and where the logic slips, before they grade."
        )
    att = _attachments_block(run_id, attachments)
    if att:
        parts.append(att)
    if message.strip():
        parts.append("# The student says\n\n" + message.strip())
    parts.append(
        "# How to answer\n\nReply in the card HTML subset with MathJax (no Markdown, no $). "
        f"If you propose a change to a card or a new card, also write `runs/{run_id}/out/proposals.json`: "
        '[{"cardId": "<id, or null for a new card>", "front": "<full new front, or omit>", '
        '"back": "<full new back, or omit>", "label": "...", "summary": "what changes and why"}]. '
        "Edits to existing cards must be additions only unless the student asked for a rewrite. "
        "Don't write the file if you're not proposing anything."
    )
    return "\n\n".join(parts)
