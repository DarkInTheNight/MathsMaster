"""Card and course threads (DESIGN.md §5.3): one resumable session per thread.

POST /v1/threads/{id} starts a *run* and streams its events over SSE. The run
itself is a background task writing into an in-memory event buffer, so a
dropped connection (an iPad going to sleep) doesn't kill the reply: the app can
re-attach with GET /v1/threads/{id}/runs/{runId}/events?after=N, or just read
the finished message from GET /v1/threads/{id}.

Threads use the lean chat prompt (no 15.5 KB card-generation guidelines) and
parse proposed card edits inline (`<!-- mm:proposals [...] -->`) with fallback
to `runs/<runId>/out/proposals.json`. When routed to `agy`, threads reuse a
lazy idle-evicting warm `stream-json` process so follow-up turns skip startup.
"""

from __future__ import annotations

import asyncio
import json
import logging
import shutil
import time
import uuid
from dataclasses import dataclass, field

from ..config import Settings
from ..util import atomic_write_json, new_id, now_iso, read_json, valid_id
from . import prompts
from .jobs import RunFailed
from .runner import ClaudeRunner, RunRequest, RunnerRouter
from .validate import additions_only, lint_html
from .workspace import ClaudeRequestError, Workspaces, save_attachments

log = logging.getLogger("mathsmaster.threads")
RUN_KEEP_S = 3600


@dataclass
class Run:
    id: str
    thread_id: str
    events: list[dict] = field(default_factory=list)
    done: bool = False
    finished_at: float | None = None
    cond: asyncio.Condition = field(default_factory=asyncio.Condition)

    async def emit(self, type_: str, data: dict) -> None:
        async with self.cond:
            self.events.append({"seq": len(self.events), "type": type_, "data": data})
            if type_ in ("done", "error"):
                self.done = True
                self.finished_at = time.time()
            self.cond.notify_all()

    async def follow(self, after: int = -1, heartbeat_s: float = 15.0):
        """Yield events with seq > after, live, until the run is done. None = heartbeat."""
        i = after + 1
        while True:
            async with self.cond:
                while i >= len(self.events) and not self.done:
                    try:
                        await asyncio.wait_for(self.cond.wait(), timeout=heartbeat_s)
                    except asyncio.TimeoutError:
                        break
                batch = self.events[i:]
                finished = self.done
            if not batch and not finished:
                yield None
                continue
            for ev in batch:
                yield ev
            i += len(batch)
            if finished and i >= len(self.events):
                return


class ThreadManager:
    def __init__(self, settings: Settings, workspaces: Workspaces, runner: ClaudeRunner | RunnerRouter):
        self.settings = settings
        self.workspaces = workspaces
        self.router = runner if isinstance(runner, RunnerRouter) else RunnerRouter(settings, override=runner)
        self.dir = settings.data_dir / "threads"
        self.dir.mkdir(parents=True, exist_ok=True)
        self.runs: dict[str, Run] = {}
        self._busy: dict[str, str] = {}  # thread id -> run id
        self._sem = asyncio.Semaphore(settings.thread_concurrency)
        self._tasks: set[asyncio.Task] = set()

    async def stop(self) -> None:
        for t in list(self._tasks):
            t.cancel()
        await asyncio.gather(*self._tasks, return_exceptions=True)

    # ------------------------------------------------------------- state
    def _path(self, thread_id: str):
        return self.dir / f"{thread_id}.json"

    def load(self, thread_id: str) -> dict | None:
        return read_json(self._path(thread_id), None)

    def _save(self, state: dict) -> None:
        atomic_write_json(self._path(state["id"]), state)

    def public(self, state: dict) -> dict:
        return {
            "id": state["id"],
            "courseId": state["courseId"],
            "cardId": state.get("cardId"),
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

    # ------------------------------------------------------------- start a run
    async def start(
        self,
        thread_id: str,
        *,
        course_id: str,
        card_id: str | None,
        message: str,
        intent: str,
        card: dict | None,
        deck_context: dict | None = None,
        attachments: list[dict],
        device: str | None,
    ) -> Run:
        if not valid_id(thread_id):
            raise ClaudeRequestError(400, "bad_thread_id", "thread id has invalid characters")
        if intent not in prompts.INTENTS:
            raise ClaudeRequestError(400, "bad_intent", f"intent must be one of {', '.join(prompts.INTENTS)}")
        if not message.strip() and not attachments and intent == "chat":
            raise ClaudeRequestError(400, "empty_message", "send some text or an attachment")
        if intent == "check_attempt" and not attachments:
            raise ClaudeRequestError(400, "attachment_required", "check_attempt needs the attempt as an image")
        if thread_id in self._busy:
            raise ClaudeRequestError(409, "thread_busy", "a reply is still being written in this thread")
        self._gc_runs()

        run = Run(new_id("run"), thread_id)
        # Reserve the thread before awaiting thread-pool disk/base64 work so concurrent POSTs get 409.
        self._busy[thread_id] = run.id
        staged = self.settings.data_dir / "uploads" / run.id
        try:
            def _prepare_start() -> tuple[dict, list[str]]:
                self.workspaces.check(course_id)
                state = self.load(thread_id)
                if state and state["courseId"] != course_id:
                    raise ClaudeRequestError(409, "course_mismatch", "this thread belongs to another course")
                if not state:
                    state = {
                        "id": thread_id,
                        "courseId": course_id,
                        "cardId": card_id,
                        "sessionId": str(uuid.uuid4()),
                        "sessionStarted": False,
                        "provider": None,
                        "contextHash": None,
                        "createdAt": now_iso(),
                        "updatedAt": now_iso(),
                        "messages": [],
                    }
                # Attachments are decoded now, so a bad one fails the request rather than the stream.
                names = save_attachments(attachments, staged) if attachments else []
                state["messages"].append(
                    {"id": run.id + "-u", "role": "user", "text": message, "intent": intent,
                     "attachments": names, "at": now_iso(), "runId": run.id, "device": device}
                )
                state["updatedAt"] = now_iso()
                self._save(state)
                return state, names

            state, names = await asyncio.to_thread(_prepare_start)
        except BaseException:
            self._busy.pop(thread_id, None)
            await asyncio.to_thread(shutil.rmtree, staged, True)
            raise

        self.runs[run.id] = run
        task = asyncio.create_task(self._execute(state, run, message, intent, card, deck_context, card_id, names))
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)
        return run

    async def _execute(self, state, run: Run, message, intent, card, deck_context, card_id, names) -> None:
        reply_parts: list[str] = []
        staged = self.settings.data_dir / "uploads" / run.id
        run_dir = None
        try:
            await run.emit("run", {"runId": run.id, "threadId": state["id"], "sessionId": state["sessionId"]})
            async with self._sem:
                await run.emit("status", {"text": "Syncing the course files"})
                ws = await asyncio.to_thread(self.workspaces.prepare, state["courseId"])
                run_dir = ws.root / "runs" / run.id
                att_dir, out_dir = ws.run_dirs(run.id)
                if names:
                    def _copy_atts() -> None:
                        for name in names:
                            shutil.copy2(staged / name, att_dir / name)
                    await asyncio.to_thread(_copy_atts)
                cards = await asyncio.to_thread(ws.cards)
                current = card or (cards.get(card_id) if card_id else None)
                ctx_hash = prompts.chat_context_hash(ws)
                lane = self.router.resolve("threads")

                # If the thread previously ran on a different provider, start a fresh session with its history.
                prev_provider = state.get("provider")
                provider_switched = bool(prev_provider and prev_provider != lane.provider and state["sessionStarted"])
                if provider_switched:
                    state["sessionId"] = str(uuid.uuid4())
                    state["sessionStarted"] = False

                async def attempt(history: list[dict] | None) -> dict:
                    include = not state["sessionStarted"] or state.get("contextHash") != ctx_hash
                    prompt = prompts.thread_prompt(
                        ws=ws, run_id=run.id, include_context=include, intent=intent, message=message,
                        card=current, card_id=card_id, deck_context=deck_context, attachments=names, history=history,
                    )
                    req = RunRequest(
                        prompt=prompt,
                        cwd=ws.root,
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
                    state["contextHash"] = ctx_hash
                    return result

                try:
                    result = await attempt(state["messages"][:-1] if provider_switched else None)
                except RunFailed as exc:
                    if exc.code == "session_not_found":
                        # The session is gone (e.g. moved servers): start a new one with the history.
                        await run.emit("status", {"text": "Starting a fresh session"})
                        state["sessionId"] = str(uuid.uuid4())
                        state["sessionStarted"] = False
                        reply_parts.clear()
                        result = await attempt(state["messages"][:-1])
                    else:
                        fb = self.router.fallback_for("threads", lane, exc.code)
                        if fb is None:
                            raise
                        log.warning("thread %s: %s failed (%s); falling back to %s", state["id"], lane.provider, exc.code, fb.provider)
                        lane = fb
                        await run.emit("status", {"text": "Antigravity unavailable; falling back to Claude"})
                        state["sessionId"] = str(uuid.uuid4())
                        state["sessionStarted"] = False
                        reply_parts.clear()
                        result = await attempt(state["messages"][:-1])

                raw_text = result.get("text") or "".join(reply_parts)
                text, inline_raw = prompts.extract_inline_proposals(raw_text)
                proposals = self._proposals(out_dir, inline_raw, cards, card, card_id)
                msg = {
                    "id": run.id + "-a", "role": "assistant", "text": text, "at": now_iso(), "runId": run.id,
                    "proposals": proposals, "lint": lint_html(text),
                }
                state["messages"].append(msg)
                state["updatedAt"] = now_iso()
                await asyncio.to_thread(self._save, state)
                await asyncio.to_thread(shutil.rmtree, staged, True)
                if run_dir is not None:
                    await asyncio.to_thread(shutil.rmtree, run_dir, True)
                await run.emit("done", {"runId": run.id, "message": msg,
                                        "usage": {k: result.get(k) for k in ("costUsd", "durationMs", "numTurns")}})
        except RunFailed as exc:
            await self._fail(state, run, exc.code, exc.message)
        except ClaudeRequestError as exc:
            await self._fail(state, run, exc.code, exc.message)
        except asyncio.CancelledError:
            await self._fail(state, run, "cancelled", "the server is shutting down")
            raise
        except Exception as exc:  # pragma: no cover - defensive
            log.exception("thread run %s crashed", run.id)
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
            {"id": run.id + "-a", "role": "assistant", "text": "", "at": now_iso(), "runId": run.id,
             "error": {"code": code, "message": message}}
        )
        state["updatedAt"] = now_iso()
        self._save(state)
        await run.emit("error", {"runId": run.id, "code": code, "message": message})

    @staticmethod
    def _proposals(out_dir, inline_raw: list[dict] | None, cards: dict, card: dict | None, card_id: str | None) -> list[dict]:
        raw = inline_raw
        if raw is None:
            path = out_dir / "proposals.json"
            if not path.is_file():
                return []
            try:
                loaded = json.loads(path.read_text("utf-8"))
            except (json.JSONDecodeError, UnicodeDecodeError):
                return [{"error": "proposals.json was not valid JSON"}]
            raw = loaded.get("proposals", [loaded]) if isinstance(loaded, dict) else loaded
        if isinstance(raw, list) and len(raw) == 1 and isinstance(raw[0], dict) and "error" in raw[0] and "cardId" not in raw[0] and "action" not in raw[0]:
            return raw
        out = []
        for i, p in enumerate(raw if isinstance(raw, list) else []):
            if not isinstance(p, dict):
                continue
            raw_action = p.get("action")
            action_norm = raw_action.strip().lower() if isinstance(raw_action, str) else ""
            raw_target = p.get("cardId") or p.get("card_id")
            if action_norm == "delete":
                action = "delete"
                target = raw_target or card_id
            elif action_norm == "deck":
                action = "deck"
                target = None
            elif action_norm == "create" or (action_norm == "" and not raw_target):
                action = "create"
                target = None
            else:
                action = "edit"
                target = raw_target or card_id
            if target and card and target == card_id:
                orig = card  # the app sent the card as it is now (may not be synced yet)
            else:
                orig = cards.get(target) or {}
            kind = p.get("kind") if isinstance(p.get("kind"), str) and p.get("kind").strip() else None
            label = p.get("label") if isinstance(p.get("label"), str) and p.get("label").strip() else None
            effective_kind = kind or label

            def _str_list(*keys: str) -> list[str] | None:
                for k in keys:
                    v = p.get(k)
                    if isinstance(v, list):
                        return [str(t).strip() for t in v if isinstance(t, (str, int, float)) and str(t).strip()]
                return None

            def _opt_str(*keys: str) -> str | None:
                for k in keys:
                    v = p.get(k)
                    if isinstance(v, str) and v.strip():
                        return v.strip()
                return None

            def _opt_int(*keys: str, min_val: int | None = None) -> int | None:
                for k in keys:
                    v = p.get(k)
                    if isinstance(v, int) and not isinstance(v, bool):
                        if min_val is None or v >= min_val:
                            return v
                return None

            def _opt_bool(*keys: str) -> bool | None:
                for k in keys:
                    v = p.get(k)
                    if isinstance(v, bool):
                        return v
                return None

            tags = _str_list("tags") or []
            reason = _opt_str("reason")
            summary = _opt_str("summary")
            effective_reason = reason or summary or ""
            prop = {
                "id": f"{out_dir.parent.name}-p{i + 1}",
                "action": action,
                "cardId": target,
                "front": p.get("front"),
                "back": p.get("back"),
                "kind": effective_kind,
                "label": effective_kind,
                "tags": tags,
                "reason": effective_reason,
                "summary": effective_reason,
                "lint": [],
                "checks": {},
            }

            # v0.34: Pass through normalized unified mutation fields when present.
            passthrough = {
                "setTags": _str_list("setTags", "set_tags"),
                "addTags": _str_list("addTags", "add_tags"),
                "removeTags": _str_list("removeTags", "remove_tags"),
                "lecture": _opt_int("lecture", "lecture_number", min_val=0),
                "clearLecture": _opt_bool("clearLecture", "clear_lecture"),
                "sourcePage": _opt_int("sourcePage", "source_page", min_val=1),
                "section": _opt_str("section"),
                "sourceDocument": _opt_str("sourceDocument", "source_document"),
                "clearSource": _opt_bool("clearSource", "clear_source"),
                "starred": _opt_bool("starred"),
                "flagged": _opt_bool("flagged"),
                "poolTier": _opt_str("poolTier", "pool_tier"),
                "courseOrder": _opt_int("courseOrder", "course_order", min_val=1),
                "insertAfterCardId": _opt_str("insertAfterCardId", "insert_after_card_id"),
                "insertBeforeCardId": _opt_str("insertBeforeCardId", "insert_before_card_id"),
                "moveBeforeCardId": _opt_str("moveBeforeCardId", "move_before_card_id"),
                "moveAfterCardId": _opt_str("moveAfterCardId", "move_after_card_id"),
                "targetCourseId": _opt_str("targetCourseId", "target_course_id"),
                "targetCourseName": _opt_str("targetCourseName", "target_course_name"),
                "spotRepeatDays": _opt_int("spotRepeatDays", "spot_repeat_days", min_val=1),
                "spotRepeatDate": _opt_str("spotRepeatDate", "spot_repeat_date"),
                "clearSpotRepeat": _opt_bool("clearSpotRepeat", "clear_spot_repeat"),
                "passClearance": _opt_str("passClearance", "pass_clearance"),
                "courseId": _opt_str("courseId", "course_id"),
                "applyGlobally": _opt_bool("applyGlobally", "apply_globally"),
                "markInitialised": _opt_bool("markInitialised", "mark_initialised"),
                "targetPasses": _opt_int("targetPasses", "target_passes", min_val=1),
                "targetDate": _opt_str("targetDate", "target_date"),
                "currentPass": _opt_int("currentPass", "current_pass", min_val=1),
                "resetCurrentPass": _opt_bool("resetCurrentPass", "reset_current_pass"),
                "resetPasses": _opt_bool("resetPasses", "reset_passes"),
            }
            for k, v in passthrough.items():
                if v is not None:
                    prop[k] = v

            ok = True
            for fld in ("front", "back"):
                if isinstance(p.get(fld), str):
                    prop["lint"] += [f"{fld}: {x}" for x in lint_html(p[fld])]
                    if action == "edit" and target:
                        res = additions_only(orig.get(fld, ""), p[fld])
                        prop["checks"][fld] = res
                        ok = ok and res["additionsOnly"]
            prop["additionsOnly"] = ok if (action == "edit" and target) else None
            if action == "edit" and target:
                prop["original"] = {k: orig.get(k) for k in ("front", "back")}
            out.append(prop)
        return out
