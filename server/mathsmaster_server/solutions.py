"""Hidden cached solutions sidecar (`solutions/<sheetHash>.json`) for example sheets & past papers.

Solving a sheet or past paper *once* in the background (`prepare_solutions` job on the `jobs`
reasoning lane: `agy` `gemini-4-neon-medium` with `auto` fallback to `claude`) unlocks:
  * ~2 s fast-lane `POST /v1/sheets/theory-cards` matching using cached `keyTheorems`,
  * deeply Socratic multi-method hints (`POST /v1/sheets/hint`) that consult the cached solution
    ONLY as a sanity-check reference, never a rigid script, and
  * multi-method `check_attempt` verification.

Raw solutions are stored hidden on the VPS (`<data>/solutions/<sheetHash>.json`, never in the
backup mirror manifest) and are NEVER returned by API endpoints unless `includeSolution=true` is
explicitly requested.
"""

from __future__ import annotations

import hashlib
import re
import threading
from pathlib import Path
from typing import Any

from .util import atomic_write_json, now_iso, read_json

_HASH_RE = re.compile(r"^[A-Za-z0-9_-]{8,64}$")

PREPARE_SOLUTIONS_SCHEMA = {
    "type": "object",
    "properties": {
        "questions": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "questionNumber": {"type": "integer"},
                    "solution": {"type": "string"},
                    "keyTheorems": {
                        "type": "array",
                        "items": {"type": "string"},
                    },
                    "hints": {
                        "type": "array",
                        "items": {"type": "string"},
                        "minItems": 1,
                        "maxItems": 3,
                    },
                },
                "required": ["questionNumber", "solution", "keyTheorems", "hints"],
            },
        },
    },
    "required": ["questions"],
}


class SolutionsError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


def normalize_sheet_hash(raw: str | None) -> str | None:
    if raw is None:
        return None
    s = raw.strip()
    if not s:
        return None
    if not _HASH_RE.match(s):
        raise SolutionsError(400, "bad_sheet_hash", "sheetHash must be 8-64 alphanumeric, '-' or '_' characters")
    return s.lower()


def compute_sheet_hash(
    filename: str,
    *,
    sheet_hash: str | None = None,
    course_id: str | None = None,
    pdf_bytes: bytes | None = None,
) -> str:
    explicit = normalize_sheet_hash(sheet_hash)
    if explicit:
        return explicit
    if pdf_bytes:
        return hashlib.sha256(pdf_bytes).hexdigest()[:16]
    key = f"{(course_id or '').strip().lower()}::{filename.strip().lower()}"
    return hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]


def _clean_str_list(items: Any, *, limit: int = 25) -> list[str]:
    if not isinstance(items, list):
        return []
    out: list[str] = []
    seen: set[str] = set()
    for item in items:
        if not isinstance(item, str):
            continue
        s = item.strip()
        if s and s.lower() not in seen:
            seen.add(s.lower())
            out.append(s)
            if len(out) >= limit:
                break
    return out


def normalize_prepared_questions(raw_questions: Any, *, model: str, generated_at: str) -> list[dict]:
    """Validate and normalize AI-generated per-question solutions into canonical sidecar entries."""
    if not isinstance(raw_questions, list):
        return []
    by_num: dict[int, dict] = {}
    for item in raw_questions:
        if not isinstance(item, dict):
            continue
        try:
            qnum = int(item.get("questionNumber"))  # type: ignore[arg-type]
        except (TypeError, ValueError):
            continue
        if qnum < 1:
            continue
        solution = str(item.get("solution") or "").strip()
        if not solution:
            continue
        key_theorems = _clean_str_list(item.get("keyTheorems"), limit=30)
        raw_hints = item.get("hints")
        hints: list[str] = []
        if isinstance(raw_hints, list):
            for h in raw_hints[:3]:
                if isinstance(h, str) and h.strip():
                    hints.append(h.strip())
        by_num[qnum] = {
            "questionNumber": qnum,
            "solution": solution,
            "keyTheorems": key_theorems,
            "hints": hints,
            "isAIReference": True,
            "model": model,
            "generatedAt": generated_at,
        }
    return [by_num[n] for n in sorted(by_num)]


def prepare_solutions_prompt(
    *,
    filename: str,
    run_id: str | None = None,
    document_rel: str | None = None,
    question_text: str | None = None,
    attachments: list[str] | None = None,
    question_numbers: list[int] | None = None,
) -> str:
    out_block = ""
    marker_line = ""
    if run_id:
        out_path = f"runs/{run_id}/out/result.json"
        marker_line = f"<!-- mm:kind=prepare_solutions out=runs/{run_id}/out -->\n\n"
        out_block = f"Write `{out_path}` (or return the JSON directly when schema-constrained) matching:\n"
    else:
        out_block = "Return ONLY valid JSON matching:\n"

    sections = [
        f"{marker_line}# Task: prepare hidden reference solutions for `{filename}`",
        (
            "You are a Cambridge Mathematical Tripos supervisor preparing a private, hidden reference "
            "solution bank for an example sheet or past paper. This reference will NEVER be shown verbatim "
            "to the student by default; it is used to pre-index required theory flashcards and as a sanity "
            "check when giving deeply Socratic hints."
        ),
    ]
    if document_rel:
        sections.append(f"Open and read the sheet document with Read / read_file:\n- {document_rel}")
    if attachments:
        prefix = f"runs/{run_id}/attachments/" if run_id else ""
        listing = "\n".join(f"- {prefix}{name}" for name in attachments)
        sections.append(f"Open each attached sheet page/file with Read / read_file:\n{listing}")
    if question_text and question_text.strip():
        sections.append(f"Sheet / question text:\n{question_text.strip()}")
    if question_numbers:
        nums = ", ".join(str(n) for n in sorted(set(question_numbers)))
        sections.append(f"Focus specifically on question number(s): {nums}.")

    sections.append(
        "Instructions:\n"
        "- Work out a complete, rigorous mathematical solution for every numbered question on the sheet.\n"
        "- In `keyTheorems`, list EVERY definition, theorem, lemma, proposition, and non-obvious mid-proof "
        "trick or technique genuinely required to solve the question (not just keywords from the prompt).\n"
        "- In `hints`, provide EXACTLY 3 progressive Socratic hints ordered from gentlest to most specific, "
        "STRICTLY obeying a single-step `Step 1` horizon (never outlining Step 2, Step 3, or the remaining proof roadmap; "
        "if in doubt, say less — 1–3 short sentences each):\n"
        "  1. `Level 1`: a gentle guiding question or single relevant concept/hypothesis for the very first step (`Step 1`).\n"
        "  2. `Level 2`: a clearer nudge toward that SAME immediate first step (`Step 1`) or a subtle hypothesis/gap to watch for (no multi-step roadmap or algebra).\n"
        "  3. `Level 3`: a concrete, explicit statement of that SAME immediate first milestone (`Step 1`), WITHOUT writing out the algebra or spoiling Step 2+.\n"
        "- Use MathJax `\\( … \\)` / `\\[ … \\]` delimiters (never `$` or `$$`) and the allowed card HTML "
        "subset (`<b>`, `<i>`, `<br>`, `<ul>`, `<li>`) rather than Markdown.\n"
        f"- {out_block}"
        '{"questions": [{"questionNumber": 1, "solution": "...", "keyTheorems": ["..."], '
        '"hints": ["Level 1: ...", "Level 2: ...", "Level 3: ..."]}]}'
    )
    return "\n\n".join(sections)


class SolutionsStore:
    """Thread-safe persistent store for hidden `solutions/<sheetHash>.json` sidecars."""

    def __init__(self, root: Path, mirror_root: Path | None = None):
        self.root = root
        self.mirror_root = mirror_root
        self.root.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()

    @property
    def _index_path(self) -> Path:
        return self.root / "index.json"

    def _sidecar_path(self, sheet_hash: str) -> Path:
        return self.root / f"{sheet_hash}.json"

    def _read_index(self) -> dict[str, dict[str, str]]:
        data = read_json(self._index_path, None)
        if not isinstance(data, dict):
            return {"byCourseFilename": {}, "byFilename": {}}
        return {
            "byCourseFilename": dict(data.get("byCourseFilename") or {}),
            "byFilename": dict(data.get("byFilename") or {}),
        }

    def get(self, sheet_hash: str) -> dict | None:
        h = normalize_sheet_hash(sheet_hash)
        if not h:
            return None
        data = read_json(self._sidecar_path(h), None)
        if isinstance(data, dict) and isinstance(data.get("questions"), list):
            return data
        if self.mirror_root is not None:
            mirror_sidecar = self.mirror_root / "solutions" / f"{h}.json"
            mdata = read_json(mirror_sidecar, None)
            if isinstance(mdata, dict) and isinstance(mdata.get("questions"), list):
                return mdata
        return None

    def resolve_hash(
        self,
        *,
        sheet_hash: str | None = None,
        filename: str | None = None,
        course_id: str | None = None,
    ) -> str | None:
        explicit = normalize_sheet_hash(sheet_hash)
        if explicit:
            return explicit
        if not filename or not filename.strip():
            return None
        fname_norm = filename.strip().lower()
        base_norm = Path(filename.strip()).name.lower()
        cid_norm = (course_id or "").strip().lower()
        with self._lock:
            idx = self._read_index()
        if cid_norm:
            for candidate in (f"{cid_norm}::{fname_norm}", f"{cid_norm}::{base_norm}"):
                found = idx["byCourseFilename"].get(candidate)
                if found and self.get(found) is not None:
                    return found
        for candidate in (fname_norm, base_norm):
            found = idx["byFilename"].get(candidate)
            if found and self.get(found) is not None:
                return found
        for cid in ([course_id, None] if course_id else [None]):
            fallback = compute_sheet_hash(filename, course_id=cid)
            if self.get(fallback) is not None:
                return fallback
        return None

    def find(
        self,
        *,
        sheet_hash: str | None = None,
        filename: str | None = None,
        course_id: str | None = None,
    ) -> dict | None:
        resolved = self.resolve_hash(sheet_hash=sheet_hash, filename=filename, course_id=course_id)
        return self.get(resolved) if resolved else None

    def find_question(
        self,
        *,
        sheet_hash: str | None = None,
        filename: str | None = None,
        course_id: str | None = None,
        question_number: int | None = None,
    ) -> tuple[dict | None, dict | None]:
        sidecar = self.find(sheet_hash=sheet_hash, filename=filename, course_id=course_id)
        if not sidecar:
            return None, None
        questions = sidecar.get("questions") or []
        if question_number is not None:
            for q in questions:
                if isinstance(q, dict) and q.get("questionNumber") == question_number:
                    return sidecar, q
            return sidecar, None
        if len(questions) == 1 and isinstance(questions[0], dict):
            return sidecar, questions[0]
        return sidecar, None

    def save(
        self,
        *,
        sheet_hash: str,
        filename: str,
        questions: list[dict],
        model: str,
        provider: str,
        course_id: str | None = None,
        generated_at: str | None = None,
    ) -> dict:
        h = normalize_sheet_hash(sheet_hash)
        if not h:
            raise SolutionsError(400, "bad_sheet_hash", "sheetHash is required")
        ts = generated_at or now_iso()
        normalized = normalize_prepared_questions(questions, model=model, generated_at=ts)
        sidecar = {
            "schemaVersion": 1,
            "sheetHash": h,
            "filename": filename.strip(),
            "courseId": course_id,
            "provider": provider,
            "model": model,
            "generatedAt": ts,
            "questions": normalized,
        }
        fname_norm = filename.strip().lower()
        base_norm = Path(filename.strip()).name.lower()
        cid_norm = (course_id or "").strip().lower()
        with self._lock:
            atomic_write_json(self._sidecar_path(h), sidecar)
            idx = self._read_index()
            if fname_norm:
                idx["byFilename"][fname_norm] = h
            if base_norm:
                idx["byFilename"][base_norm] = h
            if cid_norm and fname_norm:
                idx["byCourseFilename"][f"{cid_norm}::{fname_norm}"] = h
            if cid_norm and base_norm:
                idx["byCourseFilename"][f"{cid_norm}::{base_norm}"] = h
            atomic_write_json(self._index_path, idx)
        return sidecar

    def public_status(
        self,
        sidecar: dict | None,
        *,
        include_solution: bool = False,
        question_number: int | None = None,
        sheet_hash: str | None = None,
        filename: str | None = None,
        active_job: dict | None = None,
    ) -> dict:
        """Build a safe status payload. Raw `solution` is NEVER included unless `include_solution=True`."""
        if sidecar is not None:
            raw_qs = sidecar.get("questions") or []
            if question_number is not None:
                raw_qs = [q for q in raw_qs if isinstance(q, dict) and q.get("questionNumber") == question_number]
            out_qs: list[dict] = []
            for q in raw_qs:
                if not isinstance(q, dict):
                    continue
                entry: dict[str, Any] = {
                    "questionNumber": q.get("questionNumber"),
                    "keyTheorems": list(q.get("keyTheorems") or []),
                    "hintCount": len(q.get("hints") or []),
                    "isAIReference": bool(q.get("isAIReference", True)),
                    "model": q.get("model") or sidecar.get("model"),
                    "generatedAt": q.get("generatedAt") or sidecar.get("generatedAt"),
                }
                if include_solution:
                    entry["solution"] = q.get("solution") or ""
                    entry["hints"] = list(q.get("hints") or [])
                out_qs.append(entry)
            return {
                "ready": True,
                "status": "ready",
                "sheetHash": sidecar.get("sheetHash"),
                "filename": sidecar.get("filename"),
                "courseId": sidecar.get("courseId"),
                "provider": sidecar.get("provider"),
                "model": sidecar.get("model"),
                "generatedAt": sidecar.get("generatedAt"),
                "jobId": active_job["id"] if active_job else None,
                "questionCount": len(sidecar.get("questions") or []),
                "questions": out_qs,
            }

        status = active_job["status"] if active_job else "missing"
        return {
            "ready": False,
            "status": status,
            "sheetHash": sheet_hash,
            "filename": filename,
            "courseId": active_job.get("courseId") if active_job else None,
            "provider": None,
            "model": None,
            "generatedAt": None,
            "jobId": active_job["id"] if active_job else None,
            "questionCount": 0,
            "questions": [],
        }
