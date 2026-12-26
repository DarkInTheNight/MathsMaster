"""Tests for AgyRunner (NDJSON, warm session reuse & eviction), RunnerRouter auto fallback,
Claude fixes (classify_error, --no-session-persistence, autoMemoryEnabled), lean chat with inline
proposals, and the dedicated fast lane for check_attempt / transcribe.
"""

import asyncio
import base64
import json
import time
import uuid
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from conftest import COURSE_ID, FAKE_CLAUDE, GUIDELINES, make_library, read_sse, wait_for
from mathsmaster_server.app import create_app
from mathsmaster_server.claude.prompts import extract_inline_proposals
from mathsmaster_server.claude.runner import (
    AgyRunner,
    CliRunner,
    RunEvent,
    RunRequest,
    RunnerRouter,
    classify_error,
    describe_tool,
)
from mathsmaster_server.config import Settings
from test_jobs import finished, ok_events, write_out

FAKE_AGY = Path(__file__).parent / "fake_agy.py"


def collect(runner, req):
    async def go():
        return [ev async for ev in runner.run(req)]
    return asyncio.run(go())


def agy_req(cwd: Path, prompt: str = "hello", **kw) -> RunRequest:
    return RunRequest(
        prompt=prompt,
        cwd=cwd,
        session_id=kw.pop("session_id", str(uuid.uuid4())),
        resume=kw.pop("resume", False),
        model=kw.pop("model", "gemini-4-neon-low"),
        tools="",
        effort=kw.pop("effort", "low"),
        **kw,
    )


# ------------------------------------------------------------------ classify_error & CLI flags

def test_classify_error_catches_5h_limit_and_usage_credits():
    assert classify_error("You've hit your 5-hour limit · resets 4:40pm (Europe/London) · out of usage credits") == "claude_limit"
    assert classify_error("out of usage credits") == "claude_limit"
    assert classify_error("5 hour limit exceeded") == "claude_limit"
    assert classify_error("quota exhausted") == "claude_limit"
    assert classify_error("authentication required: run agy login") == "claude_auth"
    assert classify_error("conversation not found") == "session_not_found"


def test_cli_runner_batch_flags_and_tool_descriptions(tmp_path):
    runner = CliRunner("claude")
    req = RunRequest(
        prompt="hi",
        cwd=tmp_path,
        session_id="sid-1",
        resume=False,
        model="claude-opus-5-5",
        tools="Read,Write",
        effort="medium",
        no_session_persistence=True,
        disable_auto_memory=True,
        json_schema={"type": "object"},
    )
    argv = runner.argv(req)
    assert "--no-session-persistence" in argv and "--session-id" not in argv
    assert "--disable-slash-commands" in argv
    assert argv[argv.index("--settings") + 1] == '{"autoMemoryEnabled":false}'
    assert argv[argv.index("--json-schema") + 1] == '{"type":"object"}'
    assert argv[argv.index("--effort") + 1] == "medium"

    # Agy tool descriptions work alongside Claude tool descriptions.
    assert describe_tool("view_file", {"AbsolutePath": "/w/course/cards.json"}, Path("/w")) == "Reading course/cards.json"
    assert describe_tool("write_to_file", {"TargetFile": "/w/runs/1/out/result.json"}, Path("/w")) == "Writing runs/1/out/result.json"
    assert describe_tool("grep_search", {"Query": "Sylow"}, Path("/w")) == "Searching for “Sylow”"


# ------------------------------------------------------------------ AgyRunner cold, errors, warm reuse & eviction

def test_agy_cold_ndjson_and_structured_output(tmp_path, monkeypatch):
    log = tmp_path / "agy.jsonl"
    monkeypatch.setenv("FAKE_AGY_LOG", str(log))
    runner = AgyRunner(str(FAKE_AGY), token_file=tmp_path / "tok")
    schema = {"type": "object", "properties": {"cards": {"type": "array"}}}
    events = collect(runner, agy_req(tmp_path, prompt="generate_cards please", json_schema=schema, warm=False))
    types = [e.type for e in events]
    assert types[0] == "session" and events[0].data["sessionId"]
    assert "status" in types and events[types.index("status")].data["text"] == "Reading course/cards.json"
    res = events[-1]
    assert res.type == "result" and not res.data["isError"]
    assert res.data["structuredOutput"]["cards"][0]["front"] == "Definition of a group"
    call = json.loads(log.read_text().splitlines()[0])
    assert "--input-format" in call["argv"] and "--output-format" in call["argv"]
    assert "--json-schema" in call["argv"] and "--disable-slash-commands" in call["argv"]
    assert "--dangerously-skip-permissions" in call["argv"]
    # Suffixed model IDs (gemini-4-neon-low) omit redundant/conflicting --effort.
    assert "--effort" not in call["argv"]


def test_agy_argv_effort_suffix_handling_and_doctor_live(tmp_path):
    runner = AgyRunner(str(FAKE_AGY), token_file=tmp_path / "tok")
    # Model with built-in effort suffix must NOT pass a conflicting --effort flag.
    argv_suffixed = runner.argv(agy_req(tmp_path, model="gemini-4-neon-medium", effort="low"))
    assert "--effort" not in argv_suffixed
    # Unsuffixed model IDs still forward --effort.
    argv_plain = runner.argv(agy_req(tmp_path, model="gemini-4-neon", effort="medium"))
    assert argv_plain[argv_plain.index("--effort") + 1] == "medium"

    # `doctor --live` with agy active (jobs=gemini-4-neon-medium) succeeds cleanly.
    import shutil
    import subprocess
    import sys

    tok = tmp_path / "agy-token"
    tok.write_text("signed-in")
    env = {
        "MM_DATA_DIR": str(tmp_path / "data"),
        "MM_AGY_BIN": str(FAKE_AGY),
        "MM_AGY_TOKEN_FILE": str(tok),
        "MM_CLAUDE_BIN": str(FAKE_CLAUDE),
        "PATH": "/usr/bin:/bin",
    }
    run = lambda *a: subprocess.run(
        [sys.executable, "-m", "mathsmaster_server", *a],
        capture_output=True, text=True, env=env, cwd=Path(__file__).parent.parent,
    )
    assert run("token", "add", "iPad").returncode == 0
    d = run("doctor", "--live")
    has_poppler = all(shutil.which(b, path="/usr/bin:/bin") for b in ("pdfinfo", "pdftotext", "pdftoppm"))
    assert d.returncode == (0 if has_poppler else 1), d.stdout + d.stderr
    assert "Antigravity CLI answered with gemini-4-neon-medium" in d.stdout
    assert "Event loop is closed" not in d.stderr


@pytest.mark.parametrize("mode,code", [("auth", "claude_auth"), ("limit", "claude_limit"), ("crash", "claude_error")])
def test_agy_error_modes(tmp_path, monkeypatch, mode, code):
    monkeypatch.setenv("FAKE_AGY_MODE", mode)
    runner = AgyRunner(str(FAKE_AGY), token_file=tmp_path / "tok")
    events = collect(runner, agy_req(tmp_path))
    last = events[-1]
    assert last.data["code"] == code


def test_agy_missing_binary_and_timeout(tmp_path, monkeypatch):
    missing = collect(AgyRunner(str(tmp_path / "no-agy"), token_file=tmp_path / "tok"), agy_req(tmp_path))
    assert missing[0].type == "error" and missing[0].data["code"] == "claude_missing"

    monkeypatch.setenv("FAKE_AGY_MODE", "hang")
    timed = collect(AgyRunner(str(FAKE_AGY), token_file=tmp_path / "tok"), agy_req(tmp_path, timeout_s=1))
    assert timed[-1].type == "error" and timed[-1].data["code"] == "timeout"


def test_agy_warm_session_reuses_pid_and_evicts_on_idle(tmp_path, monkeypatch):
    log = tmp_path / "warm.jsonl"
    monkeypatch.setenv("FAKE_AGY_LOG", str(log))

    async def scenario():
        runner = AgyRunner(str(FAKE_AGY), token_file=tmp_path / "tok", warm_idle_s=1)
        ev1 = [e async for e in runner.run(agy_req(tmp_path, prompt="turn one", warm=True))]
        sid = ev1[-1].data["sessionId"]
        assert sid and runner._warm is not None
        pid1 = runner._warm.proc.pid

        # Turn 2 resumes the exact same live process (no cold start).
        ev2 = [e async for e in runner.run(agy_req(tmp_path, prompt="turn two", session_id=sid, resume=True, warm=True))]
        assert ev2[-1].data["text"].startswith("Agy turn 2")
        assert runner._warm is not None and runner._warm.proc.pid == pid1

        # Wait past idle timeout -> warm process is automatically evicted.
        await asyncio.sleep(1.3)
        assert runner._warm is None

        # Explicit eviction works cleanly when warm is active.
        ev3 = [e async for e in runner.run(agy_req(tmp_path, prompt="turn three", session_id=sid, resume=True, warm=True))]
        assert runner._warm is not None and runner._warm.proc.pid != pid1
        assert ev3[-1].type == "result"
        await runner.evict_warm()
        assert runner._warm is None

    asyncio.run(scenario())
    rows = [json.loads(line) for line in log.read_text().splitlines()]
    assert len(rows) == 3
    assert rows[0]["pid"] == rows[1]["pid"] and rows[1]["turn"] == 2
    assert rows[2]["pid"] != rows[0]["pid"] and "--conversation" in rows[2]["argv"]


# ------------------------------------------------------------------ RunnerRouter auto fallback

def test_runner_router_auto_fallback_and_explicit_modes(tmp_path):
    tok = tmp_path / "antigravity-oauth-token"
    s = Settings(
        data_dir=tmp_path / "data",
        claude_bin=str(FAKE_CLAUDE),
        agy_bin=str(FAKE_AGY),
        agy_token_file=tok,
        jobs_runner="auto",
        threads_runner="auto",
        fast_runner="auto",
    )
    router = RunnerRouter(s)
    # Without oauth token, auto falls back cleanly to claude on every lane.
    assert router.agy.available() is False
    assert router.resolve("jobs").provider == "claude"
    assert router.resolve("threads").provider == "claude"
    assert router.resolve("fast").provider == "claude"
    assert router.status_summary()["claude"]["runner"] == "cli"
    assert router.status_summary()["sheets"] == {"aiDetect": True, "provider": "claude"}

    # Once the token file exists and is non-empty, auto switches immediately to agy.
    tok.write_text("oauth-token-bytes")
    assert router.agy.available() is True
    assert router.resolve("jobs").provider == "agy"
    assert router.resolve("jobs").model == "gemini-4-neon-medium"
    assert router.resolve("threads").provider == "agy" and router.resolve("threads").warm is True
    assert router.resolve("fast").provider == "agy" and router.resolve("fast").model == "gemini-4-hydrogen-low"
    assert router.status_summary()["claude"] == {"runner": "agy", "available": True, "model": "gemini-4-neon-medium"}
    assert router.status_summary()["sheets"] == {"aiDetect": True, "provider": "agy"}

    # Explicit claude overrides agy even when agy is authenticated.
    s.jobs_runner = "claude"
    assert router.resolve("jobs").provider == "claude"


# ------------------------------------------------------------------ End-to-end Agy warm chat + eviction before batch job

def test_agy_end_to_end_inline_proposals_and_batch_evicts_warm(tmp_path, token, monkeypatch):
    log = tmp_path / "e2e.jsonl"
    monkeypatch.setenv("FAKE_AGY_LOG", str(log))
    tok = tmp_path / "agy-token"
    tok.write_text("signed-in")
    settings = Settings(
        data_dir=tmp_path / "data",
        claude_bin=str(FAKE_CLAUDE),
        agy_bin=str(FAKE_AGY),
        agy_token_file=tok,
        jobs_runner="auto",
        threads_runner="auto",
        fast_runner="auto",
        fix_rounds=1,
    )
    make_library(settings.mirror_dir)
    auth = {"Authorization": f"Bearer {token}"}
    with TestClient(create_app(settings)) as c:
        st = c.get("/v1/status", headers=auth).json()
        assert st["claude"] == {"runner": "agy", "available": True, "model": "gemini-4-neon-medium"}
        assert st["sheets"] == {"aiDetect": True, "provider": "agy"}

        # Two turns in a card thread: inline proposals parsed & stripped, same warm PID reused.
        with c.stream("POST", "/v1/threads/card-1", json={"courseId": COURSE_ID, "cardId": "card-1",
                                                           "message": "please propose a clarification"}, headers=auth) as r:
            ev1 = read_sse(r)
        msg1 = ev1[-1][1]["message"]
        assert "<!-- mm:proposals" not in msg1["text"]
        assert msg1["proposals"][0]["cardId"] == "card-1" and msg1["proposals"][0]["additionsOnly"] is True

        with c.stream("POST", "/v1/threads/card-1", json={"courseId": COURSE_ID, "cardId": "card-1",
                                                           "message": "follow up"}, headers=auth) as r:
            ev2 = read_sse(r)
        assert ev2[-1][0] == "done"
        assert c.app.state.router.agy._warm is not None

        # Starting a generate_cards batch job evicts the warm chat process first and parses structuredOutput.
        jid = c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID}, headers=auth).json()["id"]
        job = finished(c, auth, jid)
        assert job["status"] == "succeeded" and job["result"]["cards"][0]["front"] == "Definition of a group"
        assert c.app.state.router.agy._warm is None

    rows = [json.loads(line) for line in log.read_text().splitlines()]
    assert rows[0]["pid"] == rows[1]["pid"]  # warm chat reused
    assert GUIDELINES.strip() not in rows[0]["prompt"]  # lean chat prompt
    assert GUIDELINES.strip() in rows[2]["prompt"]  # batch job still gets full guidelines


def test_extract_inline_proposals():
    raw = 'Here is an explanation.\n<!-- mm:proposals [{"cardId": "c1", "back": "new", "summary": "s"}] -->'
    clean, props = extract_inline_proposals(raw)
    assert clean == "Here is an explanation."
    assert props == [{"cardId": "c1", "back": "new", "summary": "s"}]
    assert extract_inline_proposals("plain reply") == ("plain reply", None)


# ------------------------------------------------------------------ Dedicated fast lane

def test_fast_lane_not_blocked_by_running_generate_cards(client, auth, settings, fake_runner):
    make_library(settings.mirror_dir)
    release_batch = {"go": False}

    async def handler(req):
        if "mm:kind=generate_cards" in req.prompt:
            while not release_batch["go"]:
                await asyncio.sleep(0.02)
            write_out(req, {"cards": [{"front": "Def X", "back": "Y", "label": "Definition"}],
                            "report": {"summary": "ok", "possibleErrors": [], "unclear": [], "notDone": []}})
            return ok_events(req)
        if "mm:kind=check_attempt" in req.prompt:
            write_out(req, {"verdict": "correct", "summary": "nice", "html": "Good work.", "issues": []})
            return ok_events(req)
        if "mm:kind=transcribe" in req.prompt:
            write_out(req, {"html": "\\(x^2\\)", "unclear": []})
            return ok_events(req)
        return ok_events(req)

    fake_runner.handler = handler
    batch_id = client.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID}, headers=auth).json()["id"]
    wait_for(lambda: client.get(f"/v1/jobs/{batch_id}", headers=auth).json()["status"] == "running")

    png = base64.b64encode(b"\x89PNG fake").decode()
    check_id = client.post(
        "/v1/jobs",
        json={"kind": "check_attempt", "courseId": COURSE_ID, "params": {"cardId": "card-1"},
              "attachments": [{"name": "a.png", "mediaType": "image/png", "data": png}]},
        headers=auth,
    ).json()["id"]
    trans_id = client.post(
        "/v1/jobs",
        json={"kind": "transcribe", "courseId": COURSE_ID, "params": {"mode": "math"},
              "attachments": [{"name": "t.png", "mediaType": "image/png", "data": png}]},
        headers=auth,
    ).json()["id"]

    # Both fast-lane jobs complete while the batch generate_cards job is still running!
    check_job = finished(client, auth, check_id)
    trans_job = finished(client, auth, trans_id)
    assert check_job["status"] == "succeeded" and check_job["result"]["verdict"] == "correct"
    assert trans_job["status"] == "succeeded" and trans_job["result"]["html"] == "\\(x^2\\)"
    assert client.get(f"/v1/jobs/{batch_id}", headers=auth).json()["status"] == "running"

    # Fast-lane jobs use the lean prompt (no 15.5 KB card guidelines) and fast model/effort.
    fast_reqs = [r for r in fake_runner.requests if "mm:kind=check_attempt" in r.prompt or "mm:kind=transcribe" in r.prompt]
    assert len(fast_reqs) == 2
    for r in fast_reqs:
        assert GUIDELINES.strip() not in r.prompt
        assert r.model == "claude-sonnet-5-5" and r.effort == "low"

    release_batch["go"] = True
    assert finished(client, auth, batch_id)["status"] == "succeeded"


def test_runner_router_global_ai_semaphore_caps_concurrency(tmp_path, monkeypatch):
    monkeypatch.setenv("MM_MAX_AI_PROCS", "2")
    env_s = Settings.from_env()
    assert env_s.max_ai_procs == 2

    active = 0
    peak = 0

    class CountingRunner:
        name = "counting"

        def available(self):
            return True

        async def run(self, req):
            nonlocal active, peak
            active += 1
            peak = max(peak, active)
            try:
                await asyncio.sleep(0.05)
                yield RunEvent("result", {"text": "ok", "isError": False})
            finally:
                active -= 1

    s = Settings(data_dir=tmp_path / "data", max_ai_procs=2)
    router = RunnerRouter(s, override=CountingRunner())

    async def one(lane):
        cfg = router.resolve(lane)
        return [ev async for ev in cfg.runner.run(agy_req(tmp_path))]

    async def go():
        # Launch 6 overlapping calls across all 3 lanes; peak active must never exceed 2.
        lanes = ["jobs", "threads", "fast", "fast", "threads", "fast"]
        results = await asyncio.gather(*(one(ln) for ln in lanes))
        assert len(results) == 6
        assert all(r[-1].type == "result" for r in results)

    asyncio.run(go())
    assert peak == 2 and active == 0
