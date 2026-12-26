"""AI jobs (DESIGN.md §5.5, §7.7): queued, persisted, validated, retried.

Two independent queues keep interactive helpers snappy:
* Batch lane (`generate_cards`, `enhance_cards`): concurrency `MM_JOB_CONCURRENCY` (1),
  evicts any idle warm `agy` chat process first so droplet RAM stays low.
* Fast lane (`check_attempt`, `transcribe`, `explain`): concurrency `MM_FAST_CONCURRENCY` (2),
  uses the fast runner/model (`agy` `gemini-4-hydrogen-low` or Claude Sonnet `low`) and is
  never blocked behind a long PDF card-generation job.

Status: queued -> running -> succeeded | failed | cancelled
"""

from __future__ import annotations

import asyncio
import json
import logging
import re
import shutil
import time
import uuid
from pathlib import Path
from typing import Callable

from ..config import Settings
from ..solutions import SolutionsError, SolutionsStore, compute_sheet_hash, normalize_sheet_hash
from ..util import BadPath, atomic_write_json, new_id, now_iso, parse_json_payload, read_json, resolve_under
from . import lecture_range, prompts
from .runner import ClaudeRunner, Lane, RunEvent, RunRequest, RunnerRouter
from .scan import (
    PdfTools,
    PdfToolsMissing,
    PdfUnreadable,
    accumulate_glossary,
    chunk_window,
    extract_handoff,
    human_size,
    merge_results,
    plan_chunks,
    probe_pdf,
)
from .validate import additions_only, check_result, lint_html
from .workspace import ClaudeRequestError, Course, Workspace, Workspaces, save_attachments

log = logging.getLogger("mathsmaster.jobs")

ACTIVE = ("queued", "running")
MAX_PROGRESS = 40
# A run that failed for one of these won't get better by trying the same pages again right away.
FATAL_CODES = {"claude_auth", "claude_limit", "claude_missing", "pdf_renderer_missing"}


class RunFailed(Exception):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code, self.message = code, message


async def run_claude(runner: ClaudeRunner, req: RunRequest, on_event: Callable[[RunEvent], None]) -> dict:
    """Drive one AI runner call to its result event; raise RunFailed on error."""
    result: dict | None = None
    async for ev in runner.run(req):
        on_event(ev)
        if ev.type == "result":
            result = ev.data
        elif ev.type == "error":
            raise RunFailed(ev.data.get("code", "claude_error"), ev.data.get("message", "AI run failed"))
    if result is None:
        raise RunFailed("claude_error", "AI runner produced no result")
    if result.get("isError"):
        raise RunFailed(result.get("code") or "claude_error", result.get("text") or "AI reported an error")
    return result


def decorate_result(kind: str, data: dict, ws: Workspace, job_id: str, params: dict | None = None) -> dict:
    """Give generated cards ids/origin, and annotate edits with the additions-only check."""
    if kind == "generate_cards":
        for card in data.get("cards", []):
            if isinstance(card, dict):
                card["id"] = str(uuid.uuid4())
                card["origin"] = {"kind": "claude", "job": job_id}
                card["lint"] = lint_html(card.get("front", "")) + lint_html(card.get("back", ""))
        if params:
            lecture_range.apply_range_to_cards(data.get("cards", []), params)
    elif kind == "enhance_cards":
        existing = ws.cards()
        for ch in data.get("changes", []):
            if not isinstance(ch, dict):
                continue
            orig = existing.get(ch.get("cardId"), {})
            checks = {}
            ok = True
            for field in ("front", "back"):
                if isinstance(ch.get(field), str):
                    res = additions_only(orig.get(field, ""), ch[field])
                    checks[field] = res
                    ok = ok and res["additionsOnly"]
            ch["original"] = {k: orig.get(k) for k in ("front", "back")}
            ch["checks"] = checks
            ch["additionsOnly"] = ok
    elif kind == "check_attempt":
        if "detectedWeaknesses" in data and isinstance(data.get("detectedWeaknesses"), list):
            cleaned: list[dict] = []
            seen: set[tuple[str, str, str]] = set()
            for item in data["detectedWeaknesses"]:
                if not isinstance(item, dict):
                    continue
                cat = str(item.get("category") or "").strip()
                concept = str(item.get("concept") or "").strip()
                summary = str(item.get("summary") or "").strip()
                if not (cat and concept and summary):
                    continue
                key = (cat.lower(), concept.lower(), summary.lower())
                if key in seen:
                    continue
                seen.add(key)
                cleaned.append({"category": cat[:100], "concept": concept[:200], "summary": summary[:1000]})
                if len(cleaned) >= 10:
                    break
            if params is not None and prompts.is_flashcard_check(params):
                # Flashcards are dense/shorthand-heavy: only the few most important gaps are logged.
                cleaned = cleaned[: prompts.FLASHCARD_MAX_WEAKNESSES]
            data["detectedWeaknesses"] = cleaned
    return data


class JobManager:
    def __init__(
        self,
        settings: Settings,
        workspaces: Workspaces,
        runner: ClaudeRunner | RunnerRouter,
        pdf_tools: PdfTools | None = None,
        solutions: SolutionsStore | None = None,
    ):
        self.settings = settings
        self.pdf_tools = pdf_tools or PdfTools()
        self.workspaces = workspaces
        self.router = runner if isinstance(runner, RunnerRouter) else RunnerRouter(settings, override=runner)
        self.solutions = solutions or SolutionsStore(settings.solutions_dir, settings.mirror_dir)
        self.dir = settings.data_dir / "jobs"
        self.dir.mkdir(parents=True, exist_ok=True)
        self.uploads = settings.data_dir / "uploads"
        self._queue: asyncio.Queue[str] = asyncio.Queue()
        self._fast_queue: asyncio.Queue[str] = asyncio.Queue()
        self._jobs: dict[str, dict] = {}
        self._tasks: dict[str, asyncio.Task] = {}
        self._last_lane: dict[str, tuple[str, str]] = {}
        self._workers: list[asyncio.Task] = []
        self._loop: asyncio.AbstractEventLoop | None = None
        self._stopping: bool = False

    @staticmethod
    def _is_fast(kind: str) -> bool:
        return kind in prompts.FAST_JOB_KINDS

    def _lane_for(self, kind: str) -> Lane:
        return "fast" if self._is_fast(kind) else "jobs"

    def _queue_for(self, kind: str) -> asyncio.Queue[str]:
        return self._fast_queue if self._is_fast(kind) else self._queue

    # ------------------------------------------------------------- lifecycle
    async def start(self) -> None:
        self._loop = asyncio.get_running_loop()
        self._stopping = False
        for path in sorted(self.dir.glob("*.json")):
            job = read_json(path, None)
            if not isinstance(job, dict) or "id" not in job:
                continue
            self._jobs[job["id"]] = job
            if job["status"] in ACTIVE:
                job["status"] = "queued"
                job["attempts"] = job.get("attempts", 0)
                self._progress(job, "Re-queued after a server restart" if job.get("startedAt") else "Queued")
                self._save(job)
                await self._queue_for(job["kind"]).put(job["id"])
        for d in self.dir.glob("*.units"):  # partial results of jobs that are gone or finished
            owner = self._jobs.get(d.name.removesuffix(".units"))
            if owner is None or owner["status"] == "succeeded":
                shutil.rmtree(d, ignore_errors=True)
        for _ in range(self.settings.job_concurrency):
            self._workers.append(asyncio.create_task(self._worker(self._queue)))
        for _ in range(self.settings.fast_concurrency):
            self._workers.append(asyncio.create_task(self._worker(self._fast_queue)))

    async def stop(self) -> None:
        self._stopping = True
        for t in self._workers:
            t.cancel()
        for t in list(self._tasks.values()):
            t.cancel()
        await asyncio.gather(*self._workers, *self._tasks.values(), return_exceptions=True)
        self._workers.clear()

    # ------------------------------------------------------------- api
    def _enqueue(self, job: dict) -> None:
        q = self._queue_for(job["kind"])
        if self._loop is not None:
            self._loop.call_soon_threadsafe(q.put_nowait, job["id"])
        else:
            q.put_nowait(job["id"])

    def _resolve_prepare_sheet_hash(
        self,
        *,
        params: dict,
        course: Course | None,
    ) -> str:
        filename = str(params.get("filename") or params.get("documentPath") or "").strip()
        if not filename:
            raise ClaudeRequestError(400, "bad_request", "prepare_solutions requires params.filename or params.documentPath")
        try:
            explicit = normalize_sheet_hash(params.get("sheetHash"))
        except SolutionsError as exc:
            raise ClaudeRequestError(exc.status, exc.code, exc.message) from exc
        if explicit:
            return explicit
        doc_path = params.get("documentPath")
        pdf_bytes: bytes | None = None
        if isinstance(doc_path, str) and doc_path.strip():
            base = (self.settings.mirror_dir / course.folder) if course else self.settings.mirror_dir
            try:
                candidate = resolve_under(base, doc_path.strip())
                if candidate.is_file():
                    pdf_bytes = candidate.read_bytes()
            except (BadPath, OSError):
                pdf_bytes = None
        return compute_sheet_hash(filename, course_id=course.id if course else None, pdf_bytes=pdf_bytes)

    def find_prepare_solutions_job(
        self,
        *,
        sheet_hash: str | None = None,
        filename: str | None = None,
        course_id: str | None = None,
        active_only: bool = True,
    ) -> dict | None:
        h = normalize_sheet_hash(sheet_hash) if sheet_hash else None
        fname_norm = filename.strip().lower() if filename and filename.strip() else None
        jobs = sorted(self._jobs.values(), key=lambda j: j["createdAt"], reverse=True)
        for j in jobs:
            if j.get("kind") != "prepare_solutions":
                continue
            if active_only and j.get("status") not in ACTIVE:
                continue
            p = j.get("params") or {}
            if h and p.get("sheetHash") == h:
                return j
            if fname_norm:
                j_fname = str(p.get("filename") or "").strip().lower()
                if j_fname == fname_norm and (not course_id or j.get("courseId") == course_id):
                    return j
        return None

    def create(self, *, kind: str, course_id: str | None, params: dict, attachments: list[dict], device: str | None) -> dict:
        if kind not in prompts.JOB_KINDS:
            raise ClaudeRequestError(400, "bad_kind", f"kind must be one of {', '.join(prompts.JOB_KINDS)}")
        params = dict(params or {})
        course: Course | None = None
        if kind == "prepare_solutions":
            if course_id:
                course = self.workspaces.check(course_id, require_guidelines=False)
            filename = str(params.get("filename") or params.get("documentPath") or "").strip()
            if not filename:
                raise ClaudeRequestError(400, "bad_request", "prepare_solutions needs params.filename or params.documentPath")
            params["filename"] = filename
            has_source = bool(
                (isinstance(params.get("documentPath"), str) and params["documentPath"].strip())
                or (isinstance(params.get("questionText"), str) and params["questionText"].strip())
                or attachments
            )
            if not has_source:
                raise ClaudeRequestError(
                    400,
                    "empty_question",
                    "prepare_solutions needs documentPath, questionText, or at least one attachment",
                )
            params["sheetHash"] = self._resolve_prepare_sheet_hash(params=params, course=course)
        else:
            if not course_id:
                raise ClaudeRequestError(400, "bad_course_id", "courseId is required")
            if kind == "generate_cards":
                try:
                    params = lecture_range.normalize_params(params)
                except lecture_range.RangeError as exc:
                    raise ClaudeRequestError(400, exc.code, exc.message) from exc
                params.pop("rangeSlices", None)
                params.pop("rangeDocuments", None)
            course = self.workspaces.check(course_id)
            if kind in ("check_attempt", "transcribe") and not attachments:
                raise ClaudeRequestError(400, "attachment_required", f"{kind} needs an image attachment")
            if kind == "explain" and not (params.get("cardId") or params.get("card")):
                raise ClaudeRequestError(400, "card_required", f"{kind} needs params.cardId (or params.card)")
            if kind == "check_attempt" and not (
                params.get("cardId") or params.get("card") or params.get("filename") or params.get("sheetHash")
            ):
                raise ClaudeRequestError(400, "card_required", "check_attempt needs params.cardId, params.card, or params.filename")
        job_id = new_id("job")
        max_att = 12 if kind == "prepare_solutions" else 8
        names = save_attachments(attachments, self.uploads / job_id, max_attachments=max_att) if attachments else []
        job = {
            "id": job_id,
            "kind": kind,
            "courseId": course_id,
            "courseName": course.name if course else None,
            "params": params,
            "attachments": names,
            "status": "queued",
            "createdAt": now_iso(),
            "startedAt": None,
            "finishedAt": None,
            "attempts": 0,
            "sessionId": None,
            "progress": [],
            "result": None,
            "checks": None,
            "error": None,
            "usage": None,
            "scan": None,
            "device": device,
        }
        self._progress(job, "Queued")
        self._jobs[job_id] = job
        self._save(job)
        self._enqueue(job)
        return job

    def get(self, job_id: str) -> dict | None:
        return self._jobs.get(job_id)

    def list(self, status: str | None = None, course_id: str | None = None, limit: int = 50) -> list[dict]:
        jobs = sorted(self._jobs.values(), key=lambda j: j["createdAt"], reverse=True)
        if status:
            jobs = [j for j in jobs if j["status"] == status]
        if course_id:
            jobs = [j for j in jobs if j["courseId"] == course_id]
        return jobs[:limit]

    def queue_position(self, job_id: str) -> int | None:
        target = self._jobs.get(job_id)
        if not target or target["status"] != "queued":
            return None
        fast = self._is_fast(target["kind"])
        queued = sorted(
            (j for j in self._jobs.values() if j["status"] == "queued" and self._is_fast(j["kind"]) == fast),
            key=lambda j: j["createdAt"],
        )
        for i, j in enumerate(queued):
            if j["id"] == job_id:
                return i + 1
        return None

    def cancel(self, job_id: str) -> dict | None:
        job = self._jobs.get(job_id)
        if not job:
            return None
        if job["status"] == "queued":
            self._finish(job, "cancelled")
        elif job["status"] == "running" and job_id in self._tasks:
            self._tasks[job_id].cancel()
        return job

    def retry(self, job_id: str) -> dict | None:
        """Queue a failed or cancelled job again. A scanned-PDF job keeps the parts it already finished."""
        job = self._jobs.get(job_id)
        if not job:
            return None
        if job["status"] not in ("failed", "cancelled"):
            raise ClaudeRequestError(409, "not_retryable", "only a failed or cancelled job can be tried again")
        if job["attachments"] and not all((self.uploads / job_id / n).is_file() for n in job["attachments"]):
            raise ClaudeRequestError(409, "attachments_gone", "this job's attachments were already cleaned up; send it again")
        scan = job.get("scan")
        done = 0
        for u in (scan or {}).get("units", []):
            if u["status"] == "done":
                done += 1
            else:
                u["status"], u["error"] = "pending", None
        job.update(status="queued", finishedAt=None, error=None)
        self._progress(job, f"Trying again: {done} of {len(scan['units'])} parts are already done" if done and scan else "Trying again")
        self._save(job)
        self._enqueue(job)
        return job

    def counts(self) -> dict:
        out = {"queued": 0, "running": 0}
        for j in self._jobs.values():
            if j["status"] in out:
                out[j["status"]] += 1
        return out

    # ------------------------------------------------------------- internals
    def _save(self, job: dict) -> None:
        atomic_write_json(self.dir / f"{job['id']}.json", job)

    def _progress(self, job: dict, text: str) -> None:
        job["progress"].append({"t": now_iso(), "text": text})
        del job["progress"][:-MAX_PROGRESS]

    def _finish(self, job: dict, status: str, error: dict | None = None) -> None:
        job["status"] = status
        job["finishedAt"] = now_iso()
        job["error"] = error
        self._progress(job, {"succeeded": "Done", "failed": "Failed", "cancelled": "Cancelled"}.get(status, status))
        self._save(job)
        # Succeeded jobs no longer need their uploads or scan units.
        # Failed/cancelled jobs keep uploads until daily housekeeping (7 days) so Retry works.
        if status == "succeeded":
            shutil.rmtree(self.units_dir(job["id"]), ignore_errors=True)
            shutil.rmtree(self.uploads / job["id"], ignore_errors=True)

    def purge_uploads(self, max_age_days: int | None = None, now: float | None = None) -> int:
        """Delete staged upload directories older than max_age_days (default: min(7, trash_days))."""
        if not self.uploads.is_dir():
            return 0
        days = min(7, self.settings.trash_days) if max_age_days is None else max_age_days
        cutoff = (now if now is not None else time.time()) - days * 86400
        removed = 0
        for entry in list(self.uploads.iterdir()):
            owner = self._jobs.get(entry.name)
            if owner and owner.get("status") in ACTIVE:
                continue
            try:
                mtime = entry.stat().st_mtime
            except OSError:
                continue
            if mtime < cutoff:
                if entry.is_dir():
                    shutil.rmtree(entry, ignore_errors=True)
                else:
                    entry.unlink(missing_ok=True)
                removed += 1
        return removed

    def units_dir(self, job_id: str) -> Path:
        return self.dir / f"{job_id}.units"

    async def _worker(self, queue: asyncio.Queue[str]) -> None:
        while True:
            job_id = await queue.get()
            job = self._jobs.get(job_id)
            if not job or job["status"] != "queued":
                continue
            task = asyncio.create_task(self._run(job))
            self._tasks[job_id] = task
            try:
                await task
            except asyncio.CancelledError:
                if not self._stopping and job["status"] == "running":
                    self._finish(job, "cancelled")
                if asyncio.current_task().cancelling():  # the worker itself is stopping
                    raise
            except Exception as exc:  # never let one job kill the worker
                log.exception("job %s crashed", job_id)
                self._finish(job, "failed", {"code": "internal_error", "message": str(exc)})
            finally:
                self._tasks.pop(job_id, None)

    async def _run(self, job: dict) -> None:
        job["status"] = "running"
        job["startedAt"] = job.get("startedAt") or now_iso()
        job["attempts"] = job.get("attempts", 0) + 1
        self._progress(job, "Preparing the workspace" if job["kind"] == "prepare_solutions" and not job.get("courseId") else "Preparing the course workspace")
        self._save(job)
        # Evict any warm idle `agy` chat process before heavy batch jobs so droplet RAM stays low.
        if not self._is_fast(job["kind"]):
            await self.router.evict_warm()
        try:
            if job["kind"] == "prepare_solutions":
                if job.get("courseId"):
                    ws = await asyncio.to_thread(self.workspaces.prepare, job["courseId"], require_guidelines=False)
                else:
                    ws_root = self.settings.data_dir / "workspaces" / "_sheets"
                    (ws_root / "course").mkdir(parents=True, exist_ok=True)
                    ws = Workspace(ws_root, Course("_sheets", "Sheets", ""), "", "")
            else:
                ws = await asyncio.to_thread(self.workspaces.prepare, job["courseId"])
        except ClaudeRequestError as exc:
            self._finish(job, "failed", {"code": exc.code, "message": exc.message})
            return
        run_id = job["id"]
        run_dir = ws.root / "runs" / run_id
        try:
            att_dir, out_dir = ws.run_dirs(run_id)
            for f in out_dir.glob("*"):
                f.unlink()
            src = self.uploads / job["id"]
            for name in job["attachments"]:
                if (src / name).is_file():
                    shutil.copy2(src / name, att_dir / name)

            # For standalone prepare_solutions referencing a mirror-relative documentPath, stage it into attachments.
            prompt_params = dict(job["params"])
            staged_attachments = list(job["attachments"])
            if job["kind"] == "prepare_solutions" and not job.get("courseId") and prompt_params.get("documentPath"):
                try:
                    mirror_doc = resolve_under(self.settings.mirror_dir, str(prompt_params["documentPath"]))
                except BadPath as exc:
                    self._finish(job, "failed", {"code": "bad_path", "message": str(exc)})
                    return
                if not mirror_doc.is_file():
                    self._finish(job, "failed", {"code": "not_found", "message": f"{prompt_params['documentPath']} not in mirror"})
                    return
                staged_name = f"00-{mirror_doc.name}"
                await asyncio.to_thread(shutil.copy2, mirror_doc, att_dir / staged_name)
                staged_attachments.insert(0, staged_name)
                prompt_params.pop("documentPath", None)

            if job["kind"] == "generate_cards" and lecture_range.has_range(job["params"]):
                try:
                    job["params"] = await asyncio.to_thread(
                        lecture_range.slice_documents, ws.course_dir, job["params"], job["id"], ws_root=ws.root)
                except lecture_range.RangeError as exc:
                    self._finish(job, "failed", {"code": exc.code, "message": exc.message})
                    return
                prompt_params = dict(job["params"])
                self._save(job)

            if job["kind"] == "generate_cards":
                try:
                    scan = await asyncio.to_thread(self._plan_scan, job, ws)
                except RunFailed as exc:
                    self._finish(job, "failed", {"code": exc.code, "message": exc.message})
                    return
                if scan:
                    await self._run_scan(job, ws, run_id, out_dir)
                    return

            cached_solution: dict | None = None
            if job["kind"] == "check_attempt" and (prompt_params.get("filename") or prompt_params.get("sheetHash")):
                qnum = prompt_params.get("questionNumber")
                try:
                    qnum_int = int(qnum) if qnum is not None else None
                except (TypeError, ValueError):
                    qnum_int = None
                _, cached_solution = await asyncio.to_thread(
                    self.solutions.find_question,
                    sheet_hash=prompt_params.get("sheetHash"),
                    filename=prompt_params.get("filename"),
                    course_id=job.get("courseId"),
                    question_number=qnum_int,
                )

            prompt = prompts.job_prompt(
                job["kind"], prompt_params, ws, run_id, staged_attachments, cached_solution=cached_solution
            )
            try:
                data, errors, usage = await self._ask(job, ws, run_id, out_dir, prompt, self.settings.job_timeout_s)
            except RunFailed as exc:
                self._finish(job, "failed", {"code": exc.code, "message": exc.message})
                return
            job["usage"] = usage
            if data is None or not isinstance(data, dict):
                self._finish(job, "failed", {"code": "bad_output", "message": "; ".join(errors[:5])})
                return
            if job["kind"] == "prepare_solutions":
                provider, model = self._last_lane.get(job["id"], ("unknown", "unknown"))
                sheet_hash = str(job["params"].get("sheetHash") or compute_sheet_hash(job["params"]["filename"], course_id=job.get("courseId")))
                sidecar = await asyncio.to_thread(
                    self.solutions.save,
                    sheet_hash=sheet_hash,
                    filename=job["params"]["filename"],
                    questions=data.get("questions") or [],
                    model=model,
                    provider=provider,
                    course_id=job.get("courseId"),
                )
                # Never expose raw solutions in job["result"]; callers use GET /v1/sheets/solutions-status.
                job["result"] = {
                    "sheetHash": sidecar["sheetHash"],
                    "filename": sidecar["filename"],
                    "provider": sidecar["provider"],
                    "model": sidecar["model"],
                    "generatedAt": sidecar["generatedAt"],
                    "questionCount": len(sidecar["questions"]),
                    "questionNumbers": [q["questionNumber"] for q in sidecar["questions"]],
                }
            else:
                job["result"] = decorate_result(job["kind"], data, ws, job["id"], job.get("params") or {})
            job["checks"] = {"passed": not errors, "problems": errors}
            if errors:
                self._progress(job, f"Delivered with {len(errors)} unresolved check problem(s)")
            self._finish(job, "succeeded")
        finally:
            self._last_lane.pop(job["id"], None)
            try:
                await asyncio.to_thread(shutil.rmtree, run_dir, True)
            except asyncio.CancelledError:
                shutil.rmtree(run_dir, ignore_errors=True)
                raise

    async def _ask(
        self, job: dict, ws: Workspace, run_id: str, out_dir: Path, prompt: str, timeout_s: int, label: str = ""
    ) -> tuple[dict | None, list[str], dict]:
        """One AI job run: ask, validate runs/<id>/out/result.json (or structured output), run fix rounds.

        Returns (data, remaining problems, usage). Raises RunFailed if the AI runner itself fails.
        """
        kind = job["kind"]
        lane_name = self._lane_for(kind)
        lane = self.router.resolve(lane_name)
        session_id = str(uuid.uuid4())
        job["sessionId"] = session_id
        last_saved = [0.0]
        prefix = f"{label}: " if label else ""

        def on_event(ev: RunEvent) -> None:
            if ev.type == "status":
                self._progress(job, prefix + ev.data.get("text", ""))
                loop = asyncio.get_running_loop()
                if loop.time() - last_saved[0] > 2:
                    last_saved[0] = loop.time()
                    self._save(job)

        resume = False
        errors: list[str] = []
        data = None
        usage_total = {"costUsd": 0.0, "durationMs": 0, "numTurns": 0}
        for round_ in range(self.settings.fix_rounds + 1):
            while True:
                use_schema = lane.provider == "agy"
                no_persist = lane.provider != "agy"
                schema = prompts.job_output_schema(kind) if use_schema else None
                self._progress(job, prefix + ("Asking AI" if round_ == 0 else f"Asking AI to fix {len(errors)} problem(s)"))
                self._save(job)
                req = RunRequest(
                    prompt=prompt,
                    cwd=ws.root,
                    session_id=session_id,
                    resume=resume,
                    model=lane.model,
                    tools=lane.tools,
                    effort=lane.effort,
                    timeout_s=timeout_s,
                    extra_args=lane.extra_args,
                    no_session_persistence=no_persist,
                    disable_auto_memory=True,
                    json_schema=schema,
                    warm=False,
                )
                try:
                    result = await run_claude(lane.runner, req, on_event)
                    self._last_lane[job["id"]] = (lane.provider, lane.model)
                    break
                except RunFailed as exc:
                    fb = self.router.fallback_for(lane_name, lane, exc.code)
                    if fb is None:
                        raise
                    log.warning("job %s: %s failed (%s); falling back to %s", job["id"], lane.provider, exc.code, fb.provider)
                    lane = fb
                    session_id = str(uuid.uuid4())
                    job["sessionId"] = session_id
                    resume = False
                    self._progress(job, prefix + "Antigravity unavailable; falling back to Claude")
                    self._save(job)
            if result.get("sessionId"):
                session_id = result["sessionId"]
                job["sessionId"] = session_id
            for k in usage_total:
                v = result.get(k)
                if isinstance(v, (int, float)):
                    usage_total[k] += v
            # When Claude Code runs with --no-session-persistence, fix rounds read result.json fresh
            # instead of trying to --resume an unpersisted session.
            resume = not no_persist
            out_file = out_dir / "result.json"
            structured = result.get("structuredOutput")
            if isinstance(structured, dict):
                out_file.write_text(json.dumps(structured, ensure_ascii=False), "utf-8")
                data = structured
                errors = check_result(kind, data, ws.cards() if kind == "enhance_cards" else None)
            else:
                try:
                    data = json.loads(out_file.read_text("utf-8"))
                    errors = check_result(kind, data, ws.cards() if kind == "enhance_cards" else None)
                except FileNotFoundError:
                    parsed = parse_json_payload(result)
                    if isinstance(parsed, dict):
                        out_file.write_text(json.dumps(parsed, ensure_ascii=False), "utf-8")
                        data = parsed
                        errors = check_result(kind, data, ws.cards() if kind == "enhance_cards" else None)
                    else:
                        data, errors = None, [f"runs/{run_id}/out/result.json was not written"]
                except (json.JSONDecodeError, UnicodeDecodeError) as exc:
                    data, errors = None, [f"result.json is not valid JSON: {exc}"]
            if not errors:
                break
            prompt = prompts.fix_prompt(kind, run_id, errors)
        return data, errors, usage_total

    # ------------------------------------------------------------- scanned / handwritten PDFs
    def _plan_scan(self, job: dict, ws: Workspace) -> dict | None:
        """Decide whether this generate_cards job needs page images (see claude/scan.py); build or reuse the plan.

        Returns the plan stored in job["scan"], or None when every PDF in scope is one the model can read itself.
        """
        existing = job.get("scan")
        if existing and existing.get("units"):
            existing.setdefault("handoff", {})
            for u in existing["units"]:
                if u["status"] == "running":
                    u["status"] = "pending"
            return existing
        s = self.settings
        given = [d for d in (job["params"].get("documents") or []) if isinstance(d, str)]
        if given:
            candidates = given
        else:
            candidates = sorted(
                p.relative_to(ws.course_dir).as_posix() for p in ws.course_dir.rglob("*")
                if p.suffix.lower() == ".pdf" and p.is_file() and not any(part.startswith(".") for part in p.relative_to(ws.course_dir).parts)
            )
        pdfs = []
        for rel in candidates:
            if not rel.lower().endswith(".pdf"):
                continue
            try:
                path = ws.resolve_document(rel)
            except BadPath:
                continue
            if path.is_file():
                pdfs.append((rel, path))
        if not pdfs:
            return None
        direct_max = s.pdf_direct_max_mb * 1024 * 1024
        tools = self.pdf_tools
        probes = []
        for rel, path in pdfs:
            size = path.stat().st_size
            if not tools.available():
                if size > direct_max:
                    raise RunFailed(
                        "pdf_renderer_missing",
                        f"{rel} is {human_size(size)}, too big to send whole, and this server can't render its pages "
                        "because poppler-utils isn't installed. On the server run: sudo apt install poppler-utils",
                    )
                continue  # can't tell: leave small PDFs as before
            try:
                probes.append(probe_pdf(tools, path, rel, direct_max_bytes=direct_max))
            except PdfToolsMissing as exc:
                raise RunFailed("pdf_renderer_missing", f"The server can't read PDF pages: {exc}. Install poppler-utils.") from exc
        scanned = [p for p in probes if p.mode == "images"]
        if not scanned:
            return None
        for p in scanned:
            if not p.readable:
                raise RunFailed("pdf_unreadable", f"{p.path} is {human_size(p.size_bytes)} and the server couldn't open it as a PDF. Is the file damaged? Export it again and back up.")
        scan_paths = {p.path for p in scanned}
        if given:
            text_docs = [d for d in given if d not in scan_paths]
        else:
            text_docs = [p.path for p in probes if p.mode == "text"]
        units: list[dict] = []

        def unit(**kw) -> dict:
            return {"i": len(units), "status": "pending", "attempts": 0, "error": None, "cards": 0, "problems": [], "usage": None,
                    "durationS": None, **kw}

        if text_docs:
            units.append(unit(kind="text", documents=text_docs, first=0, last=0, pages=0))
        docs = []
        active_provider = self.router.resolve("jobs").provider
        per_chunk = s.scan_chunk_pages_agy if active_provider == "agy" else s.scan_chunk_pages
        for p in scanned:
            docs.append({"path": p.path, "pages": p.pages, "sizeBytes": p.size_bytes, "reason": p.reason})
            parts = plan_chunks(p.pages, per_chunk)
            for first, last in parts:
                ctx_page, la_pages, _, _ = chunk_window(first, last, p.pages)
                units.append(unit(
                    kind="pages",
                    document=p.path,
                    first=first,
                    last=last,
                    pages=last - first + 1,
                    lookBehind=ctx_page,
                    lookAhead=la_pages,
                    part=0,
                    parts=len(parts),
                ))
        for p in scanned:
            mine = [u for u in units if u["kind"] == "pages" and u["document"] == p.path]
            for k, u in enumerate(mine, 1):
                u["part"], u["parts"] = k, len(mine)
        first = scanned[0]
        why = (
            f"{first.path} has no text layer ({human_size(first.size_bytes)}, {first.pages} pages of photos)"
            if first.reason == "no_text_layer"
            else f"{first.path} is too big to send whole ({human_size(first.size_bytes)})"
        )
        scan = {
            "mode": "pages",
            "note": f"{why}, so the server is reading its page images instead. This can take a while "
                    f"({len(units)} part{'s' if len(units) != 1 else ''}, one after the other).",
            "documents": docs,
            "units": units,
            "handoff": {},
            "pagesTotal": sum(p.pages for p in scanned),
            "pagesDone": 0,
            "partsTotal": len(units),
            "partsDone": 0,
            "current": None,
            "etaSeconds": None,
        }
        job["scan"] = scan
        self._progress(job, scan["note"])
        return scan

    @staticmethod
    def _scan_refresh(scan: dict) -> None:
        units = scan["units"]
        scan["partsDone"] = sum(1 for u in units if u["status"] == "done")
        scan["pagesDone"] = sum(u["pages"] for u in units if u["status"] == "done")
        durations = [u["durationS"] for u in units if u["status"] == "done" and u["kind"] == "pages" and u.get("durationS")]
        remaining = sum(1 for u in units if u["status"] != "done" and u["kind"] == "pages")
        scan["etaSeconds"] = int(sum(durations) / len(durations) * remaining) if durations else None

    async def _run_scan(self, job: dict, ws: Workspace, run_id: str, out_dir: Path) -> None:
        scan, s = job["scan"], self.settings
        udir = self.units_dir(job["id"])
        udir.mkdir(parents=True, exist_ok=True)
        pages_rel = f"runs/{run_id}/pages"
        pages_abs = ws.root / pages_rel
        self._scan_refresh(scan)
        loop = asyncio.get_running_loop()
        try:
            for u in scan["units"]:
                result_file = udir / f"unit-{u['i']:03d}.json"
                if u["status"] == "done" and result_file.is_file():
                    continue
                label = "Other documents" if u["kind"] == "text" else (
                    f"Pages {u['first']}–{u['last']} of {self._doc_pages(scan, u['document'])}"
                    + (f" (part {u['part']} of {u['parts']})" if u["parts"] > 1 else ""))
                u["status"], u["error"] = "running", None
                scan["current"] = {"unit": u["i"], "label": label, "first": u.get("first"), "last": u.get("last")}
                self._progress(job, f"{label}: starting")
                self._save(job)
                started = loop.time()
                data = None
                for attempt in range(1, s.scan_chunk_retries + 2):
                    u["attempts"] += 1
                    for f in out_dir.glob("*"):
                        f.unlink()
                    try:
                        data, errors, usage = await self._scan_unit(job, ws, run_id, out_dir, u, label, pages_rel, pages_abs)
                    except RunFailed as exc:
                        if exc.code in FATAL_CODES or exc.code in ("pdf_unreadable",):
                            u["status"] = "pending"
                            raise
                        u["error"] = {"code": exc.code, "message": exc.message}
                        self._progress(job, f"{label}: failed ({exc.message[:200]})" + (", trying again" if attempt <= s.scan_chunk_retries else ""))
                        self._save(job)
                        data = None
                        continue
                    if isinstance(data, dict):
                        u["problems"], u["usage"] = errors[:20], usage
                        break
                    u["error"] = {"code": "bad_output", "message": "; ".join(errors[:3])}
                    self._progress(job, f"{label}: AI didn't deliver usable cards" + (", trying again" if attempt <= s.scan_chunk_retries else ""))
                    data = None
                if data is None:
                    u["status"] = "failed"
                    err = u["error"] or {"code": "claude_error", "message": "failed"}
                    raise RunFailed(err["code"], err["message"])
                atomic_write_json(result_file, data)
                u["status"], u["cards"], u["durationS"] = "done", len(data.get("cards") or []), round(loop.time() - started)
                if u["kind"] == "pages":
                    defs, spillovers = extract_handoff(data)
                    u["handoff"] = {"definitionsAndNotation": defs, "completedSpillovers": spillovers}
                    handoff_map = scan.setdefault("handoff", {})
                    prev_state = handoff_map.get(u["document"]) if isinstance(handoff_map.get(u["document"]), dict) else {}
                    merged_glossary = accumulate_glossary(prev_state.get("definitionsAndNotation") or [], defs)
                    handoff_map[u["document"]] = {
                        "definitionsAndNotation": merged_glossary,
                        "completedSpillovers": spillovers,
                    }
                self._scan_refresh(scan)
                done = f"{scan['pagesDone']} of {scan['pagesTotal']} pages done" if scan["pagesTotal"] else f"{scan['partsDone']} of {scan['partsTotal']} parts done"
                eta = f", about {max(1, round(scan['etaSeconds'] / 60))} min left" if scan.get("etaSeconds") else ""
                self._progress(job, f"{label}: done, {u['cards']} cards ({done}{eta})")
                self._save(job)
        except RunFailed as exc:
            scan["current"] = None
            self._scan_refresh(scan)
            bad = next((u for u in scan["units"] if u["status"] in ("failed", "pending") and u.get("kind") == "pages"), None)
            text = exc.message.strip().rstrip(".")
            if bad and exc.code not in FATAL_CODES:
                text = f"Pages {bad['first']}–{bad['last']} couldn't be read: {text}"
            kept = f" The {scan['pagesDone']} pages already read are kept." if scan["pagesDone"] else ""
            self._finish(job, "failed", {"code": exc.code, "message": f"{text}.{kept} Tap “Try again” to carry on from there."})
            return
        finally:
            shutil.rmtree(pages_abs, ignore_errors=True)
            scan["current"] = None

        parts = []
        for u in scan["units"]:
            label = "Other documents" if u["kind"] == "text" else f"Pages {u['first']}–{u['last']}"
            parts.append((label, json.loads((udir / f"unit-{u['i']:03d}.json").read_text("utf-8"))))
        merged = merge_results(parts)
        problems = [f"{('Pages %d–%d' % (u['first'], u['last'])) if u['kind'] == 'pages' else 'Other documents'}: {p}"
                    for u in scan["units"] for p in u["problems"]]
        usage = {"costUsd": 0.0, "durationMs": 0, "numTurns": 0}
        for u in scan["units"]:
            for k in usage:
                usage[k] += (u.get("usage") or {}).get(k) or 0
        job["usage"] = usage
        job["result"] = decorate_result("generate_cards", merged, ws, job["id"], job.get("params") or {})
        job["checks"] = {"passed": not problems, "problems": problems}
        if problems:
            self._progress(job, f"Delivered with {len(problems)} unresolved check problem(s)")
        self._finish(job, "succeeded")

    @staticmethod
    def _doc_pages(scan: dict, document: str) -> int:
        return next((d["pages"] for d in scan["documents"] if d["path"] == document), 0)

    def _doc_handoff_before(self, job: dict, u: dict) -> tuple[list[str], list[str]]:
        """Collect accumulated glossary and previous chunk's completedSpillovers for `u["document"]`.

        Reads from persisted unit/scan handoff state in the job JSON (falling back to unit result
        files if needed) so resuming a failed or restarted job keeps the full glossary.
        """
        scan = job.get("scan") or {}
        doc = u["document"]
        glossary: list[str] = []
        prev_spillovers: list[str] = []
        found_unit_handoff = False
        for prev in scan.get("units") or []:
            if prev["i"] >= u["i"] or prev.get("status") != "done" or prev.get("kind") != "pages" or prev.get("document") != doc:
                continue
            uh = prev.get("handoff")
            if isinstance(uh, dict):
                found_unit_handoff = True
                defs = uh.get("definitionsAndNotation") or []
                sp = uh.get("completedSpillovers") or []
            else:
                f = self.units_dir(job["id"]) / f"unit-{prev['i']:03d}.json"
                if f.is_file():
                    try:
                        defs, sp = extract_handoff(json.loads(f.read_text("utf-8")))
                    except (OSError, ValueError):
                        defs, sp = [], []
                    if defs or sp:
                        found_unit_handoff = True
                else:
                    defs, sp = [], []
            glossary = accumulate_glossary(glossary, defs)
            prev_spillovers = list(sp)
        if not found_unit_handoff:
            persisted = (scan.get("handoff") or {}).get(doc)
            if isinstance(persisted, dict):
                glossary = accumulate_glossary([], persisted.get("definitionsAndNotation") or [])
                prev_spillovers = [s for s in (persisted.get("completedSpillovers") or []) if isinstance(s, str) and s.strip()]
        return glossary, prev_spillovers

    async def _scan_unit(self, job, ws, run_id, out_dir, u, label, pages_rel, pages_abs):
        """One unit: render its pages (if any), run AI on them, delete the images."""
        if u["kind"] == "text":
            task = prompts.text_documents_task(job["params"], ws, run_id, u["documents"])
            prompt = prompts.job_prompt("generate_cards", job["params"], ws, run_id, [], task=task)
            return await self._ask(job, ws, run_id, out_dir, prompt, self.settings.job_timeout_s, label)
        s, tools = self.settings, self.pdf_tools
        first, last = u["first"], u["last"]
        total = self._doc_pages(job["scan"], u["document"])
        context, lookahead, render_first, render_last = chunk_window(first, last, total)
        shutil.rmtree(pages_abs, ignore_errors=True)
        self._progress(job, f"{label}: rendering page images")
        self._save(job)
        try:
            rendered = await asyncio.to_thread(
                tools.render, ws.resolve_document(u["document"]), render_first, render_last, pages_abs, s.scan_long_edge, s.scan_jpeg_quality)
        except PdfToolsMissing as exc:
            raise RunFailed("pdf_renderer_missing", f"The server can't render PDF pages: {exc}. Install poppler-utils.") from exc
        except PdfUnreadable as exc:
            raise RunFailed("pdf_unreadable", f"The pages couldn't be rendered: {exc}") from exc
        got = {p for p, _ in rendered}
        missing = [p for p in range(first, last + 1) if p not in got]
        if missing:
            raise RunFailed("pdf_unreadable", f"pages {missing[0]}–{missing[-1]} of {u['document']} couldn't be rendered")
        actual_lookahead = [p for p in lookahead if p in got]
        actual_context = context if (context is not None and context in got) else None
        # Fronts of what the earlier parts of this document produced, so this part doesn't repeat them.
        earlier: list[str] = []
        for prev in job["scan"]["units"]:
            f = self.units_dir(job["id"]) / f"unit-{prev['i']:03d}.json"
            if prev["i"] < u["i"] and prev["status"] == "done" and prev.get("document") == u["document"] and f.is_file():
                try:
                    cards = json.loads(f.read_text("utf-8")).get("cards") or []
                except (OSError, ValueError):
                    cards = []
                earlier += [c.get("front", "") for c in cards if isinstance(c, dict)]
        shown = []
        for front in earlier[-40:]:
            text = " ".join(re.sub(r"<[^>]*>", " ", front).split())
            shown.append(text[:140])
        glossary, prev_spillovers = self._doc_handoff_before(job, u)
        task = prompts.pages_task(
            job["params"], ws, run_id, document=u["document"], first=first, last=last, total_pages=total, pages_dir=pages_rel,
            context_page=actual_context, chunk=u["part"], chunks=u["parts"], earlier_fronts=shown,
            lookahead_pages=actual_lookahead, glossary=glossary, previous_spillovers=prev_spillovers)
        prompt = prompts.job_prompt("generate_cards", job["params"], ws, run_id, [], task=task)
        try:
            return await self._ask(job, ws, run_id, out_dir, prompt, s.scan_chunk_timeout_s, label)
        finally:
            shutil.rmtree(pages_abs, ignore_errors=True)
