"""How we talk to AI backends: one swappable interface, three implementations.

* `CliRunner` spawns headless Claude Code (`claude -p --output-format stream-json`)
  signed in with the owner's Claude subscription.
* `AgyRunner` spawns headless Antigravity CLI (`agy --input-format stream-json
  --output-format stream-json`) signed in with the owner's Google AI Pro
  subscription, with an optional lazy idle-evicting warm process for chat threads.
* `FakeRunner` runs a Python callback instead, so tests (and demo mode,
  `MM_CLAUDE_RUNNER=fake`) work with no AI login at all.

`RunnerRouter` picks the right runner/model/effort per lane (`jobs`, `threads`,
`fast`) according to `Settings`, supporting `auto` (use `agy` when installed and
authenticated, else fall back cleanly to `claude`).

Event types:
  session  {"sessionId", "model"}          CLI started (or resumed) a session
  status   {"text"}                        what the model is doing ("Reading LA notes.pdf")
  delta    {"text"}                        streamed reply text
  result   {"text", "isError", "sessionId", "costUsd", "durationMs", "numTurns", "usage", "structuredOutput?"}
  error    {"code", "message"}             the run failed (no result)
"""

from __future__ import annotations

import asyncio
import contextlib
import json
import os
import shutil
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import AsyncIterator, Awaitable, Callable, Literal, Protocol, Union

from ..config import Settings

Lane = Literal["jobs", "threads", "fast"]


@dataclass
class RunRequest:
    prompt: str
    cwd: Path
    session_id: str
    resume: bool
    model: str
    tools: str
    effort: str = ""
    timeout_s: int = 1800
    extra_args: list[str] = field(default_factory=list)
    no_session_persistence: bool = False
    disable_auto_memory: bool = False
    json_schema: dict | None = None
    warm: bool = False


@dataclass
class RunEvent:
    type: str
    data: dict


class ClaudeRunner(Protocol):
    name: str

    def run(self, req: RunRequest) -> AsyncIterator[RunEvent]: ...


def classify_error(text: str) -> str:
    t = (text or "").lower()
    if any(
        needle in t
        for needle in (
            "not logged in",
            "/login",
            "invalid api key",
            "oauth",
            "authentication",
            "not authenticated",
            "unauthenticated",
            "login required",
            "agy login",
        )
    ):
        return "claude_auth"
    if any(
        needle in t
        for needle in (
            "usage limit",
            "limit reached",
            "rate limit",
            "rate_limit",
            "429",
            "5-hour limit",
            "5 hour limit",
            "out of usage credits",
            "quota exceeded",
            "quota exhausted",
            "resource_exhausted",
            "too many requests",
        )
    ):
        return "claude_limit"
    if any(
        needle in t
        for needle in (
            "no conversation found",
            "conversation not found",
            "session not found",
        )
    ):
        return "session_not_found"
    return "claude_error"


def describe_tool(name: str, inp: dict, cwd: Path) -> str:
    def rel(p: str) -> str:
        try:
            return str(Path(p).resolve().relative_to(cwd.resolve()))
        except (ValueError, OSError):
            return Path(p).name

    path = inp.get("file_path") or inp.get("path") or inp.get("Path") or inp.get("AbsolutePath") or inp.get("TargetFile") or ""
    if name in ("Read", "read_file", "view_file"):
        extra = ""
        if inp.get("pages"):
            extra = f" pp. {inp['pages']}"
        elif inp.get("offset"):
            extra = f" from line {inp['offset']}"
        elif inp.get("StartLine"):
            extra = f" from line {inp['StartLine']}"
        return f"Reading {rel(path)}{extra}" if path else "Reading"
    if name in ("Grep", "grep_search"):
        pat = inp.get("pattern") or inp.get("Query") or ""
        return f"Searching for “{str(pat)[:60]}”"
    if name in ("Glob", "find_by_name", "list_dir"):
        pat = inp.get("pattern") or inp.get("Pattern") or "files"
        return f"Looking for {str(pat)[:60]}"
    if name in ("Write", "write_file", "write_to_file"):
        return f"Writing {rel(path)}" if path else "Writing"
    if name in ("Edit", "edit_file", "replace_file_content", "multi_replace_file_content"):
        return f"Editing {rel(path)}" if path else "Editing"
    if name in ("Task", "Agent", "invoke_subagent"):
        desc = inp.get("description") or inp.get("Role") or ""
        return f"Delegating: {str(desc)[:60]}"
    if name == "TodoWrite":
        return "Planning"
    return f"Using {name}"


# Env vars set when this server itself runs inside a Claude Code session (local
# development); passing them on would make the child think it's nested.
_STRIP_ENV = {
    "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_CHILD_SESSION",
    "CLAUDE_PID", "CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN",
    "CLAUDE_CODE_SESSION_ATTENDED", "CLAUDE_CODE_CHILD_NOTES_DIR", "CLAUDE_EFFORT", "CLAUDE_CODE_EXECPATH",
}


class CliRunner:
    name = "cli"

    def __init__(self, binary: str = "claude"):
        self.binary = binary

    def available(self) -> bool:
        return shutil.which(self.binary) is not None or Path(self.binary).is_file()

    def argv(self, req: RunRequest) -> list[str]:
        args = [
            self.binary, "-p",
            "--output-format", "stream-json", "--verbose", "--include-partial-messages",
            "--model", req.model,
        ]
        if req.tools:
            args += ["--tools", req.tools, "--allowedTools", req.tools]
        else:
            args += ["--tools", ""]
        if req.resume:
            args += ["--resume", req.session_id]
        elif req.no_session_persistence:
            args += ["--no-session-persistence"]
        else:
            args += ["--session-id", req.session_id]
        if req.effort:
            args += ["--effort", req.effort]
        if req.disable_auto_memory:
            args += ["--settings", '{"autoMemoryEnabled":false}', "--disable-slash-commands"]
        if req.json_schema is not None:
            args += ["--json-schema", json.dumps(req.json_schema, separators=(",", ":"))]
        return args + list(req.extra_args)

    async def run(self, req: RunRequest) -> AsyncIterator[RunEvent]:
        env = {k: v for k, v in os.environ.items() if k not in _STRIP_ENV}
        try:
            proc = await asyncio.create_subprocess_exec(
                *self.argv(req),
                cwd=str(req.cwd),
                env=env,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                limit=64 * 1024 * 1024,  # stream-json lines can be large
            )
        except FileNotFoundError:
            yield RunEvent("error", {"code": "claude_missing", "message": f"Claude Code binary {self.binary!r} not found"})
            return

        stderr_tail = bytearray()

        async def pump_stderr() -> None:
            assert proc.stderr
            while chunk := await proc.stderr.read(4096):
                stderr_tail.extend(chunk)
                del stderr_tail[:-8192]

        async def feed_stdin() -> None:
            assert proc.stdin
            try:
                proc.stdin.write(req.prompt.encode())
                await proc.stdin.drain()
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                proc.stdin.close()

        err_task = asyncio.create_task(pump_stderr())
        in_task = asyncio.create_task(feed_stdin())
        got_result = False
        loop = asyncio.get_running_loop()
        deadline = loop.time() + req.timeout_s
        try:
            assert proc.stdout
            while True:
                remaining = deadline - loop.time()
                if remaining <= 0:
                    raise asyncio.TimeoutError
                line = await asyncio.wait_for(proc.stdout.readline(), timeout=remaining)
                if not line:
                    break
                try:
                    msg = json.loads(line)
                except json.JSONDecodeError:
                    continue
                for ev in self._translate(msg, req.cwd):
                    if ev.type == "result":
                        got_result = True
                    yield ev
            await proc.wait()
            await err_task
            if not got_result:
                tail = stderr_tail.decode("utf-8", "replace").strip()[-2000:]
                yield RunEvent(
                    "error",
                    {"code": classify_error(tail) if tail else "claude_error",
                     "message": f"Claude Code exited with code {proc.returncode} and no result. {tail}".strip()},
                )
        except asyncio.TimeoutError:
            yield RunEvent("error", {"code": "timeout", "message": f"Claude Code ran longer than {req.timeout_s}s"})
        finally:
            if proc.returncode is None:
                proc.kill()
                try:
                    await asyncio.wait_for(proc.wait(), timeout=10)
                except asyncio.TimeoutError:
                    pass
            for t in (err_task, in_task):
                if not t.done():
                    t.cancel()

    @staticmethod
    def _translate(msg: dict, cwd: Path) -> list[RunEvent]:
        kind = msg.get("type")
        if kind == "system" and msg.get("subtype") == "init":
            return [RunEvent("session", {"sessionId": msg.get("session_id"), "model": msg.get("model")})]
        if kind == "stream_event":
            ev = msg.get("event") or {}
            delta = ev.get("delta") or {}
            if ev.get("type") == "content_block_delta" and delta.get("type") == "text_delta" and delta.get("text"):
                # Only top-level text (sub-agents have a parent_tool_use_id).
                if not msg.get("parent_tool_use_id"):
                    return [RunEvent("delta", {"text": delta["text"]})]
            return []
        if kind == "assistant":
            out = []
            for block in (msg.get("message") or {}).get("content") or []:
                if block.get("type") == "tool_use":
                    out.append(RunEvent("status", {"text": describe_tool(block.get("name", ""), block.get("input") or {}, cwd)}))
            return out
        if kind == "result":
            is_error = bool(msg.get("is_error")) or (msg.get("subtype") not in (None, "success"))
            text = msg.get("result") or ""
            data = {
                "text": text,
                "isError": is_error,
                "subtype": msg.get("subtype"),
                "sessionId": msg.get("session_id"),
                "costUsd": msg.get("total_cost_usd"),
                "durationMs": msg.get("duration_ms"),
                "numTurns": msg.get("num_turns"),
                "usage": msg.get("usage"),
            }
            if "structured_output" in msg and msg["structured_output"] is not None:
                data["structuredOutput"] = msg["structured_output"]
            if is_error:
                data["code"] = classify_error(text or str(msg.get("subtype")))
            return [RunEvent("result", data)]
        return []


@dataclass
class _WarmAgy:
    proc: asyncio.subprocess.Process
    stderr_task: asyncio.Task
    stderr_tail: bytearray
    cwd: Path
    model: str
    effort: str
    conversation_id: str | None = None
    last_used: float = field(default_factory=time.monotonic)


class AgyRunner:
    """Headless Antigravity CLI (`agy`) runner with lazy idle-evicting warm session support.

    * Cold runs (`req.warm=False`): spawn `agy --input-format stream-json --output-format stream-json`,
      write one NDJSON user message to stdin, close stdin, stream events to `result`.
    * Warm runs (`req.warm=True`, per-card chat): reuse a single persistent `agy` process while the
      same conversation continues, evicting it after `warm_idle_s` seconds of inactivity or whenever
      `evict_warm()` is called (e.g. before a batch PDF job starts, keeping droplet RAM <= ~320 MB).
    """

    name = "agy"

    def __init__(self, binary: str = "agy", token_file: Path | None = None, warm_idle_s: int = 300):
        self.binary = binary
        self.token_file = token_file or (Path.home() / ".gemini" / "antigravity-cli" / "antigravity-oauth-token")
        self.warm_idle_s = warm_idle_s
        self._warm: _WarmAgy | None = None
        self._warm_lock: asyncio.Lock | None = None
        self._idle_task: asyncio.Task | None = None

    def _lock(self) -> asyncio.Lock:
        if self._warm_lock is None:
            self._warm_lock = asyncio.Lock()
        return self._warm_lock

    def binary_available(self) -> bool:
        return shutil.which(self.binary) is not None or Path(self.binary).is_file()

    def token_present(self) -> bool:
        try:
            return self.token_file.is_file() and self.token_file.stat().st_size > 0
        except OSError:
            return False

    def available(self) -> bool:
        return self.binary_available() and self.token_present()

    _EFFORT_SUFFIXES = ("-none", "-low", "-medium", "-high", "-xhigh", "-max")

    def argv(self, req: RunRequest) -> list[str]:
        args = [
            self.binary,
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--model", req.model,
            "--disable-slash-commands",
            "--dangerously-skip-permissions",
        ]
        # `agy` model IDs already encode their reasoning tier (e.g. `gemini-4-neon-medium`),
        # and `agy` rejects `--effort` when it disagrees with the model suffix.
        if req.effort and not req.model.lower().endswith(self._EFFORT_SUFFIXES):
            args += ["--effort", req.effort]
        if req.resume and req.session_id:
            args += ["--conversation", req.session_id]
        if req.json_schema is not None:
            args += ["--json-schema", json.dumps(req.json_schema, separators=(",", ":"))]
        return args + list(req.extra_args)

    async def evict_warm(self) -> None:
        """Stop any idle warm `agy` process immediately to reclaim RAM."""
        if self._idle_task is not None:
            self._idle_task.cancel()
            self._idle_task = None
        async with self._lock():
            await self._kill_warm_locked()

    async def _kill_warm_locked(self) -> None:
        warm = self._warm
        self._warm = None
        if warm is None:
            return
        with contextlib.suppress(OSError, BrokenPipeError):
            if warm.proc.stdin and not warm.proc.stdin.is_closing():
                warm.proc.stdin.close()
        if warm.proc.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                warm.proc.terminate()
            try:
                await asyncio.wait_for(warm.proc.wait(), timeout=3)
            except asyncio.TimeoutError:
                with contextlib.suppress(ProcessLookupError):
                    warm.proc.kill()
                with contextlib.suppress(asyncio.TimeoutError):
                    await asyncio.wait_for(warm.proc.wait(), timeout=5)
        if not warm.stderr_task.done():
            warm.stderr_task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await warm.stderr_task

    def _schedule_idle_eviction(self) -> None:
        if self._idle_task is not None:
            self._idle_task.cancel()

        async def _watchdog() -> None:
            try:
                await asyncio.sleep(self.warm_idle_s)
                async with self._lock():
                    if self._warm and (time.monotonic() - self._warm.last_used) >= self.warm_idle_s - 0.05:
                        await self._kill_warm_locked()
            except asyncio.CancelledError:
                pass

        self._idle_task = asyncio.create_task(_watchdog())

    async def run(self, req: RunRequest) -> AsyncIterator[RunEvent]:
        if req.warm and req.json_schema is None:
            async for ev in self._run_warm(req):
                yield ev
        else:
            async for ev in self._run_cold(req):
                yield ev

    async def _run_cold(self, req: RunRequest) -> AsyncIterator[RunEvent]:
        env = {k: v for k, v in os.environ.items() if k not in _STRIP_ENV}
        try:
            proc = await asyncio.create_subprocess_exec(
                *self.argv(req),
                cwd=str(req.cwd),
                env=env,
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                limit=64 * 1024 * 1024,
            )
        except FileNotFoundError:
            yield RunEvent("error", {"code": "claude_missing", "message": f"Antigravity binary {self.binary!r} not found"})
            return

        stderr_tail = bytearray()

        async def pump_stderr() -> None:
            assert proc.stderr
            while chunk := await proc.stderr.read(4096):
                stderr_tail.extend(chunk)
                del stderr_tail[:-8192]

        async def feed_stdin() -> None:
            assert proc.stdin
            payload = json.dumps({"event": "user", "message": {"content": req.prompt}}, ensure_ascii=False) + "\n"
            try:
                proc.stdin.write(payload.encode("utf-8"))
                await proc.stdin.drain()
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                proc.stdin.close()

        err_task = asyncio.create_task(pump_stderr())
        in_task = asyncio.create_task(feed_stdin())
        got_result = False
        seen_tools: set[int] = set()
        loop = asyncio.get_running_loop()
        deadline = loop.time() + req.timeout_s
        try:
            assert proc.stdout
            while True:
                remaining = deadline - loop.time()
                if remaining <= 0:
                    raise asyncio.TimeoutError
                line = await asyncio.wait_for(proc.stdout.readline(), timeout=remaining)
                if not line:
                    break
                try:
                    msg = json.loads(line)
                except json.JSONDecodeError:
                    continue
                for ev in self._translate(msg, req.cwd, seen_tools):
                    if ev.type == "result":
                        got_result = True
                    yield ev
            await proc.wait()
            await err_task
            if not got_result:
                tail = stderr_tail.decode("utf-8", "replace").strip()[-2000:]
                yield RunEvent(
                    "error",
                    {"code": classify_error(tail) if tail else "claude_error",
                     "message": f"Antigravity CLI exited with code {proc.returncode} and no result. {tail}".strip()},
                )
        except asyncio.TimeoutError:
            yield RunEvent("error", {"code": "timeout", "message": f"Antigravity CLI ran longer than {req.timeout_s}s"})
        finally:
            if proc.returncode is None:
                proc.kill()
                try:
                    await asyncio.wait_for(proc.wait(), timeout=10)
                except asyncio.TimeoutError:
                    pass
            for t in (err_task, in_task):
                if not t.done():
                    t.cancel()

    async def _run_warm(self, req: RunRequest) -> AsyncIterator[RunEvent]:
        env = {k: v for k, v in os.environ.items() if k not in _STRIP_ENV}
        async with self._lock():
            if self._idle_task is not None:
                self._idle_task.cancel()
                self._idle_task = None
            can_reuse = (
                self._warm is not None
                and self._warm.proc.returncode is None
                and req.resume
                and bool(req.session_id)
                and self._warm.conversation_id == req.session_id
                and self._warm.cwd == req.cwd
                and self._warm.model == req.model
                and self._warm.effort == req.effort
            )
            if not can_reuse:
                await self._kill_warm_locked()
                try:
                    proc = await asyncio.create_subprocess_exec(
                        *self.argv(req),
                        cwd=str(req.cwd),
                        env=env,
                        stdin=asyncio.subprocess.PIPE,
                        stdout=asyncio.subprocess.PIPE,
                        stderr=asyncio.subprocess.PIPE,
                        limit=64 * 1024 * 1024,
                    )
                except FileNotFoundError:
                    yield RunEvent("error", {"code": "claude_missing", "message": f"Antigravity binary {self.binary!r} not found"})
                    return
                stderr_tail = bytearray()

                async def pump_stderr() -> None:
                    assert proc.stderr
                    while chunk := await proc.stderr.read(4096):
                        stderr_tail.extend(chunk)
                        del stderr_tail[:-8192]

                err_task = asyncio.create_task(pump_stderr())
                self._warm = _WarmAgy(
                    proc=proc,
                    stderr_task=err_task,
                    stderr_tail=stderr_tail,
                    cwd=req.cwd,
                    model=req.model,
                    effort=req.effort,
                    conversation_id=req.session_id if req.resume else None,
                )

            warm = self._warm
            assert warm is not None and warm.proc.stdin and warm.proc.stdout
            payload = json.dumps({"event": "user", "message": {"content": req.prompt}}, ensure_ascii=False) + "\n"
            got_result = False
            healthy = False
            seen_tools: set[int] = set()
            loop = asyncio.get_running_loop()
            deadline = loop.time() + req.timeout_s
            try:
                warm.proc.stdin.write(payload.encode("utf-8"))
                await warm.proc.stdin.drain()
                while True:
                    remaining = deadline - loop.time()
                    if remaining <= 0:
                        raise asyncio.TimeoutError
                    line = await asyncio.wait_for(warm.proc.stdout.readline(), timeout=remaining)
                    if not line:
                        break
                    try:
                        msg = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    for ev in self._translate(msg, req.cwd, seen_tools):
                        if ev.type == "session" and ev.data.get("sessionId"):
                            warm.conversation_id = ev.data["sessionId"]
                        if ev.type == "result":
                            if ev.data.get("sessionId"):
                                warm.conversation_id = ev.data["sessionId"]
                            got_result = True
                            healthy = not ev.data.get("isError")
                            yield ev
                            break
                        yield ev
                    if got_result:
                        break
                if not got_result:
                    await warm.proc.wait()
                    tail = warm.stderr_tail.decode("utf-8", "replace").strip()[-2000:]
                    yield RunEvent(
                        "error",
                        {"code": classify_error(tail) if tail else "claude_error",
                         "message": f"Antigravity CLI exited with code {warm.proc.returncode} and no result. {tail}".strip()},
                    )
            except asyncio.TimeoutError:
                yield RunEvent("error", {"code": "timeout", "message": f"Antigravity CLI ran longer than {req.timeout_s}s"})
            except (BrokenPipeError, ConnectionResetError) as exc:
                yield RunEvent("error", {"code": "claude_error", "message": f"Antigravity CLI pipe closed: {exc}"})
            finally:
                if healthy and warm.proc.returncode is None:
                    warm.last_used = time.monotonic()
                    self._schedule_idle_eviction()
                else:
                    await self._kill_warm_locked()

    @staticmethod
    def _translate(msg: dict, cwd: Path, seen_tools: set[int] | None = None) -> list[RunEvent]:
        event = msg.get("event")
        if event == "init":
            init = msg.get("init") or {}
            return [RunEvent("session", {"sessionId": msg.get("conversation_id") or "", "model": init.get("model")})]
        if event == "step_update":
            su = msg.get("step_update") or {}
            step_type = su.get("step_type")
            if step_type == "agent_response":
                delta = su.get("text_delta")
                if delta:
                    return [RunEvent("delta", {"text": delta})]
                return []
            if step_type == "tool":
                idx = su.get("step_index")
                if seen_tools is not None and isinstance(idx, int):
                    if idx in seen_tools:
                        return []
                    seen_tools.add(idx)
                ti = su.get("tool_info") or {}
                name = su.get("tool_name") or ti.get("name") or ""
                params = ti.get("parameters") or {}
                if name:
                    return [RunEvent("status", {"text": describe_tool(name, params, cwd)})]
            return []
        if event == "result":
            res = msg.get("result") or {}
            status = (res.get("status") or "").upper()
            err = res.get("error") or ""
            is_error = (status not in ("", "SUCCESS")) or bool(err)
            text = err if is_error else (res.get("response") or "")
            dur_s = res.get("duration_seconds")
            data = {
                "text": text,
                "isError": is_error,
                "subtype": status.lower() or "success",
                "sessionId": res.get("conversation_id") or msg.get("conversation_id") or "",
                "costUsd": 0.0,
                "durationMs": int(round(dur_s * 1000)) if isinstance(dur_s, (int, float)) else 0,
                "numTurns": res.get("num_turns") or 1,
                "usage": res.get("usage"),
            }
            if "structured_output" in res and res["structured_output"] is not None:
                data["structuredOutput"] = res["structured_output"]
            if is_error:
                data["code"] = classify_error(text or status)
            return [RunEvent("result", data)]
        return []


@dataclass(frozen=True)
class LaneConfig:
    runner: ClaudeRunner
    provider: str  # "agy" | "claude" | "fake"
    model: str
    effort: str
    tools: str
    extra_args: list[str]
    warm: bool = False


FALLBACK_CODES = frozenset({"claude_limit", "claude_auth", "claude_missing"})


class _GatedRunner:
    """Wraps a ClaudeRunner so every run() acquires the router's shared process semaphore."""

    def __init__(self, inner: ClaudeRunner, sem: asyncio.Semaphore):
        self._inner = inner
        self._sem = sem

    @property
    def name(self) -> str:
        return self._inner.name

    def available(self) -> bool:
        return getattr(self._inner, "available", lambda: True)()

    async def run(self, req: RunRequest) -> AsyncIterator[RunEvent]:
        async with self._sem:
            agen = self._inner.run(req)
            try:
                async for ev in agen:
                    yield ev
            finally:
                aclose = getattr(agen, "aclose", None)
                if aclose is not None:
                    await aclose()

    def __getattr__(self, item: str):
        return getattr(self._inner, item)


class RunnerRouter:
    """Resolves the active runner, model, and effort for each lane (`jobs`, `threads`, `fast`)."""

    def __init__(
        self,
        settings: Settings,
        *,
        override: ClaudeRunner | None = None,
        claude: CliRunner | None = None,
        agy: AgyRunner | None = None,
        agy_cooldown_s: float | None = None,
    ):
        self.settings = settings
        self.override = override
        self.claude = claude or CliRunner(settings.claude_bin)
        self.agy = agy or AgyRunner(settings.agy_bin, token_file=settings.agy_token_path, warm_idle_s=settings.agy_warm_idle_s)
        self.agy_cooldown_s = float(settings.agy_cooldown_s if agy_cooldown_s is None else agy_cooldown_s)
        self._agy_cooldown_until: float = 0.0
        self.max_ai_procs: int = max(1, int(settings.max_ai_procs))
        self._proc_sem = asyncio.Semaphore(self.max_ai_procs)

    def _gated(self, runner: ClaudeRunner) -> ClaudeRunner:
        return _GatedRunner(runner, self._proc_sem)

    def _pref(self, lane: Lane) -> str:
        s = self.settings
        return {"jobs": s.jobs_runner, "threads": s.threads_runner, "fast": s.fast_runner}[lane]

    def agy_in_cooldown(self) -> bool:
        return time.monotonic() < self._agy_cooldown_until

    def note_agy_failure(self, code: str) -> None:
        if code in FALLBACK_CODES and self.agy_cooldown_s > 0:
            self._agy_cooldown_until = time.monotonic() + self.agy_cooldown_s

    def _use_agy(self, pref: str) -> bool:
        if pref == "agy":
            return True
        if pref == "auto":
            if self.agy_in_cooldown() and self.claude.available():
                return False
            return self.agy.available()
        return False

    def resolve_claude(self, lane: Lane) -> LaneConfig:
        s = self.settings
        model = {"jobs": s.claude_model, "threads": s.claude_model_threads, "fast": s.claude_model_fast}[lane]
        effort = {"jobs": s.claude_effort_jobs, "threads": s.claude_effort_threads, "fast": s.claude_effort_fast}[lane]
        tools = s.claude_tools_threads if lane == "threads" else s.claude_tools
        return LaneConfig(
            runner=self._gated(self.claude),
            provider="claude",
            model=model,
            effort=effort,
            tools=tools,
            extra_args=s.claude_extra_args,
            warm=False,
        )

    def resolve(self, lane: Lane) -> LaneConfig:
        s = self.settings
        if self.override is not None:
            model = {"jobs": s.claude_model, "threads": s.claude_model_threads, "fast": s.claude_model_fast}[lane]
            effort = {"jobs": s.claude_effort_jobs, "threads": s.claude_effort_threads, "fast": s.claude_effort_fast}[lane]
            tools = s.claude_tools_threads if lane == "threads" else s.claude_tools
            return LaneConfig(
                runner=self._gated(self.override),
                provider=getattr(self.override, "name", "fake"),
                model=model,
                effort=effort,
                tools=tools,
                extra_args=s.claude_extra_args,
                warm=False,
            )
        pref = self._pref(lane)
        if self._use_agy(pref):
            model = {"jobs": s.agy_model_jobs, "threads": s.agy_model_threads, "fast": s.agy_model_fast}[lane]
            effort = {"jobs": s.agy_effort_jobs, "threads": s.agy_effort_threads, "fast": s.agy_effort_fast}[lane]
            return LaneConfig(
                runner=self._gated(self.agy),
                provider="agy",
                model=model,
                effort=effort,
                tools="",
                extra_args=s.agy_extra_args,
                warm=(lane == "threads"),
            )
        return self.resolve_claude(lane)

    def fallback_for(self, lane: Lane, failed_cfg: LaneConfig, error_code: str) -> LaneConfig | None:
        """When lane preference is `auto` and `agy` fails with a quota/auth/missing error,
        record a short cooldown and return the `claude` fallback LaneConfig if available."""
        if self.override is not None:
            return None
        if failed_cfg.provider != "agy" or self._pref(lane) != "auto":
            return None
        if error_code not in FALLBACK_CODES:
            return None
        if not self.claude.available():
            return None
        self.note_agy_failure(error_code)
        return self.resolve_claude(lane)

    def available_for(self, lane: Lane) -> bool:
        cfg = self.resolve(lane)
        if getattr(cfg.runner, "available", lambda: True)():
            return True
        if self.override is None and cfg.provider == "agy" and self._pref(lane) == "auto":
            return self.claude.available()
        return False

    async def evict_warm(self) -> None:
        await self.agy.evict_warm()

    def status_summary(self) -> dict:
        jobs_cfg = self.resolve("jobs")
        fast_cfg = self.resolve("fast")
        jobs_avail = self.available_for("jobs")
        fast_avail = self.available_for("fast")
        return {
            "claude": {
                "runner": jobs_cfg.runner.name,
                "available": jobs_avail,
                "model": jobs_cfg.model,
            },
            "sheets": {
                "aiDetect": fast_avail,
                "provider": fast_cfg.provider,
            },
            "aiStudy": fast_avail,
            "solutionsCache": True,
            "socraticHints": fast_avail or jobs_avail,
            "coaching": jobs_avail or fast_avail,
            "scheduleAI": fast_avail,
        }


FakeHandler = Callable[[RunRequest], Union[list[RunEvent], Awaitable[list[RunEvent]]]]


class FakeRunner:
    """Runs a Python callback instead of Claude. The callback may write files into req.cwd."""

    name = "fake"

    def __init__(self, handler: FakeHandler | None = None, delay_s: float = 0.0):
        from .fake import demo_handler

        self.handler = handler or demo_handler
        self.delay_s = delay_s
        self.requests: list[RunRequest] = []

    def available(self) -> bool:
        return True

    async def run(self, req: RunRequest) -> AsyncIterator[RunEvent]:
        self.requests.append(req)
        result = self.handler(req)
        if asyncio.iscoroutine(result):
            result = await result
        for ev in result:  # type: ignore[union-attr]
            if self.delay_s:
                await asyncio.sleep(self.delay_s)
            yield ev
