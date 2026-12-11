"""Tests for server reliability audit fixes: A8, A9, A10, and A20."""

from __future__ import annotations

import asyncio
import base64
import errno
import json
import os
import time
from pathlib import Path

from fastapi.testclient import TestClient

from conftest import COURSE_ID, FAKE_CLAUDE, make_library, read_sse, wait_for
from mathsmaster_server.app import create_app
from mathsmaster_server.claude.runner import FakeRunner, RunEvent
from mathsmaster_server.claude.workspace import Workspaces
from mathsmaster_server.config import Settings
from test_jobs import finished, ok_events, write_out

FAKE_AGY = Path(__file__).parent / "fake_agy.py"
TINY_PNG = base64.b64encode(b"\x89PNG\r\n\x1a\nfake-png").decode()
TINY_JPG = base64.b64encode(b"\xff\xd8\xff\xe0fake-jpeg").decode()


# ------------------------------------------------------------------ A8: shutdown preserves running jobs + failed uploads kept for retry

def test_server_stop_preserves_running_job_for_requeue(settings, token):
    make_library(settings.mirror_dir)
    auth = {"Authorization": f"Bearer {token}"}

    async def slow(req):
        await asyncio.sleep(30)
        return ok_events(req)

    # Boot 1: start a transcribe job with an attachment, then shut down while running.
    with TestClient(create_app(settings, runner=FakeRunner(slow))) as c1:
        r = c1.post(
            "/v1/jobs",
            json={
                "kind": "transcribe",
                "courseId": COURSE_ID,
                "params": {"mode": "math"},
                "attachments": [{"name": "attempt.png", "mediaType": "image/png", "data": TINY_PNG}],
            },
            headers=auth,
        )
        assert r.status_code == 202
        job_id = r.json()["id"]
        wait_for(lambda: c1.get(f"/v1/jobs/{job_id}", headers=auth).json()["status"] == "running")

    # On disk after shutdown: job is still "running" (NOT "cancelled"), upload is preserved, run dir cleaned up.
    persisted = json.loads((settings.data_dir / "jobs" / f"{job_id}.json").read_text())
    assert persisted["status"] == "running"
    assert persisted["finishedAt"] is None
    assert (settings.data_dir / "uploads" / job_id / "01-attempt.png").is_file()
    assert not (settings.data_dir / "workspaces" / COURSE_ID / "runs" / job_id).exists()

    # Boot 2: server re-queues the interrupted job and completes it using the preserved upload.
    def fast_ok(req):
        att_files = sorted(p.name for p in (Path(req.cwd) / "runs" / job_id / "attachments").glob("*"))
        assert att_files == ["01-attempt.png"]
        write_out(req, {"html": "\\(x^2\\)", "unclear": []})
        return ok_events(req)

    with TestClient(create_app(settings, runner=FakeRunner(fast_ok))) as c2:
        done = finished(c2, auth, job_id)
        assert done["status"] == "succeeded"
        assert done["attempts"] == 2
        assert done["result"]["html"] == "\\(x^2\\)"
        assert any("restart" in p["text"] for p in done["progress"])

    # Once succeeded, uploads and run dir are cleaned up.
    assert not (settings.data_dir / "uploads" / job_id).exists()
    assert not (settings.data_dir / "workspaces" / COURSE_ID / "runs" / job_id).exists()


def test_failed_job_keeps_uploads_so_retry_succeeds(client, auth, settings, fake_runner):
    make_library(settings.mirror_dir)
    attempt = {"n": 0}

    def handler(req):
        attempt["n"] += 1
        if attempt["n"] == 1:
            return [RunEvent("result", {"text": "temporary limit", "isError": True, "code": "claude_limit"})]
        write_out(req, {"html": "\\(a + b\\)", "unclear": []})
        return ok_events(req)

    fake_runner.handler = handler
    r = client.post(
        "/v1/jobs",
        json={
            "kind": "transcribe",
            "courseId": COURSE_ID,
            "params": {"mode": "math"},
            "attachments": [{"name": "handwriting.png", "mediaType": "image/png", "data": TINY_PNG}],
        },
        headers=auth,
    )
    job_id = r.json()["id"]
    failed = finished(client, auth, job_id)
    assert failed["status"] == "failed" and failed["error"]["code"] == "claude_limit"
    # Upload is preserved after failure so retry does not fail with 409 attachments_gone.
    assert (settings.data_dir / "uploads" / job_id / "01-handwriting.png").is_file()

    retry_resp = client.post(f"/v1/jobs/{job_id}/retry", headers=auth)
    assert retry_resp.status_code == 200, retry_resp.text
    succeeded = finished(client, auth, job_id)
    assert succeeded["status"] == "succeeded" and succeeded["result"]["html"] == "\\(a + b\\)"
    assert not (settings.data_dir / "uploads" / job_id).exists()


# ------------------------------------------------------------------ A9: runtime agy -> claude auto fallback + JSON text fallback

def test_runtime_auto_fallback_for_jobs_and_cooldown(tmp_path, token, monkeypatch):
    tok = tmp_path / "agy-token"
    tok.write_text("signed-in")
    monkeypatch.setenv("FAKE_AGY_MODE", "limit")
    settings = Settings(
        data_dir=tmp_path / "data",
        claude_bin=str(FAKE_CLAUDE),
        agy_bin=str(FAKE_AGY),
        agy_token_file=tok,
        jobs_runner="auto",
        threads_runner="auto",
        fast_runner="auto",
        agy_cooldown_s=120,
    )
    make_library(settings.mirror_dir)
    auth = {"Authorization": f"Bearer {token}"}
    with TestClient(create_app(settings)) as c:
        assert c.app.state.router.resolve("jobs").provider == "agy"
        jid = c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID}, headers=auth).json()["id"]
        job = finished(c, auth, jid)
        assert job["status"] == "succeeded", job
        assert job["result"]["cards"][0]["front"] == "Definition of a group"
        assert any("falling back to Claude" in p["text"] for p in job["progress"])
        # Cooldown is now active so subsequent resolves go straight to claude.
        assert c.app.state.router.agy_in_cooldown() is True
        assert c.app.state.router.resolve("jobs").provider == "claude"
        assert c.app.state.router.resolve("fast").provider == "claude"


def test_runtime_auto_fallback_for_threads_and_sheets(tmp_path, token, monkeypatch):
    tok = tmp_path / "agy-token"
    tok.write_text("signed-in")
    monkeypatch.setenv("FAKE_AGY_MODE", "auth")
    settings = Settings(
        data_dir=tmp_path / "data",
        claude_bin=str(FAKE_CLAUDE),
        agy_bin=str(FAKE_AGY),
        agy_token_file=tok,
        jobs_runner="auto",
        threads_runner="auto",
        fast_runner="auto",
        agy_cooldown_s=0,  # disable cooldown so both endpoints exercise runtime fallback independently
    )
    make_library(settings.mirror_dir)
    auth = {"Authorization": f"Bearer {token}"}
    with TestClient(create_app(settings)) as c:
        # Thread falls back to claude on agy auth error.
        with c.stream("POST", "/v1/threads/card-1", json={"courseId": COURSE_ID, "cardId": "card-1", "message": "help"}, headers=auth) as r:
            evs = read_sse(r)
        assert evs[-1][0] == "done"
        assert "Here is the reply" in evs[-1][1]["message"]["text"]

        # Sheet detection falls back to claude on agy auth error.
        r = c.post(
            "/v1/sheets/detect-questions",
            json={"filename": "ES1.pdf", "pages": [{"pageIndex": 0, "widthPt": 595, "heightPt": 842, "mediaType": "image/jpeg", "data": TINY_JPG}]},
            headers=auth,
        )
        assert r.status_code == 200, r.text
        assert r.json()["provider"] == "claude" and r.json()["questions"][0]["number"] == 1


def test_explicit_agy_mode_does_not_fallback_to_claude(tmp_path, token, monkeypatch):
    tok = tmp_path / "agy-token"
    tok.write_text("signed-in")
    monkeypatch.setenv("FAKE_AGY_MODE", "limit")
    settings = Settings(
        data_dir=tmp_path / "data",
        claude_bin=str(FAKE_CLAUDE),
        agy_bin=str(FAKE_AGY),
        agy_token_file=tok,
        fast_runner="agy",
    )
    auth = {"Authorization": f"Bearer {token}"}
    with TestClient(create_app(settings)) as c:
        r = c.post(
            "/v1/sheets/detect-questions",
            json={"filename": "ES1.pdf", "pages": [{"pageIndex": 0, "widthPt": 595, "heightPt": 842, "mediaType": "image/jpeg", "data": TINY_JPG}]},
            headers=auth,
        )
        assert r.status_code == 429 and r.json()["error"]["code"] == "claude_limit"


def test_jobs_ask_falls_back_to_parsing_json_from_result_text(tmp_path, token, monkeypatch):
    tok = tmp_path / "agy-token"
    tok.write_text("signed-in")
    monkeypatch.setenv("FAKE_AGY_MODE", "text_json")
    settings = Settings(
        data_dir=tmp_path / "data",
        claude_bin=str(FAKE_CLAUDE),
        agy_bin=str(FAKE_AGY),
        agy_token_file=tok,
        jobs_runner="auto",
        fix_rounds=0,
    )
    make_library(settings.mirror_dir)
    auth = {"Authorization": f"Bearer {token}"}
    with TestClient(create_app(settings)) as c:
        jid = c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID}, headers=auth).json()["id"]
        job = finished(c, auth, jid)
        assert job["status"] == "succeeded", job
        assert job["result"]["cards"][0]["front"] == "Definition of a group"


# ------------------------------------------------------------------ A10: disk hygiene (runs cleanup, hardlinks, housekeeping)

def test_runs_dir_deleted_after_job_and_thread(client, auth, settings, fake_runner):
    make_library(settings.mirror_dir)

    def handler(req):
        if "mm:kind=explain" in req.prompt:
            write_out(req, {"html": "Explained."})
            return ok_events(req)
        return [
            RunEvent("session", {"sessionId": req.session_id}),
            RunEvent("result", {"text": "Thread reply.", "isError": False, "costUsd": 0.0, "durationMs": 5, "numTurns": 1}),
        ]

    fake_runner.handler = handler
    jid = client.post("/v1/jobs", json={"kind": "explain", "courseId": COURSE_ID, "params": {"cardId": "card-1"}}, headers=auth).json()["id"]
    assert finished(client, auth, jid)["status"] == "succeeded"
    wait_for(lambda: not (settings.data_dir / "workspaces" / COURSE_ID / "runs" / jid).exists())

    with client.stream("POST", "/v1/threads/card-1", json={"courseId": COURSE_ID, "cardId": "card-1", "message": "hi"}, headers=auth) as r:
        run_id = r.headers["x-run-id"]
        evs = read_sse(r)
    assert evs[-1][0] == "done"
    wait_for(lambda: not (settings.data_dir / "workspaces" / COURSE_ID / "runs" / run_id).exists())


def test_sync_tree_hardlinks_pdfs_and_isolates_json(tmp_path, monkeypatch):
    mirror = tmp_path / "mirror"
    ws_root = tmp_path / "workspaces"
    make_library(mirror)
    workspaces = Workspaces(mirror, ws_root)
    ws = workspaces.prepare(COURSE_ID)

    src_pdf = mirror / "Courses" / "Linear Algebra" / "Lecture notes" / "notes.pdf"
    dst_pdf = ws.course_dir / "Lecture notes" / "notes.pdf"
    assert src_pdf.stat().st_ino == dst_pdf.stat().st_ino
    assert src_pdf.stat().st_dev == dst_pdf.stat().st_dev

    # JSON files are atomically copied (different inode) so stray workspace edits can't touch mirror/.
    src_cards = mirror / "Courses" / "Linear Algebra" / "cards.json"
    dst_cards = ws.course_dir / "cards.json"
    assert src_cards.stat().st_ino != dst_cards.stat().st_ino

    # Replacing PDF in mirror (atomic replace -> new inode) refreshes the workspace link cleanly.
    tmp_pdf = src_pdf.with_suffix(".new")
    tmp_pdf.write_bytes(b"%PDF-1.4 updated")
    os.replace(tmp_pdf, src_pdf)
    workspaces.prepare(COURSE_ID)
    assert src_pdf.stat().st_ino == dst_pdf.stat().st_ino
    assert dst_pdf.read_bytes() == b"%PDF-1.4 updated"

    # Cross-device link error (EXDEV) falls back cleanly to atomic copy.
    def fail_link(src, dst):
        raise OSError(errno.EXDEV, "Invalid cross-device link")

    monkeypatch.setattr(os, "link", fail_link)
    tmp_pdf2 = src_pdf.with_suffix(".new2")
    tmp_pdf2.write_bytes(b"%PDF-1.4 exdev copy")
    os.replace(tmp_pdf2, src_pdf)
    workspaces.prepare(COURSE_ID)
    assert dst_pdf.read_bytes() == b"%PDF-1.4 exdev copy"
    assert src_pdf.stat().st_ino != dst_pdf.stat().st_ino


def test_daily_housekeeping_purges_trash_old_imports_and_old_uploads(client, auth, settings):
    old_ts = time.time() - 40 * 86400
    recent_ts = time.time() - 60

    # 1. Old & recent trash
    old_trash = settings.data_dir / "trash" / "20200101T000000"
    old_trash.mkdir(parents=True)
    (old_trash / "old.txt").write_text("x")
    recent_trash = settings.data_dir / "trash" / "20990101T000000"
    recent_trash.mkdir(parents=True)
    (recent_trash / "new.txt").write_text("x")

    # 2. Old finished import, recent finished import, and active queued import
    imp_dir = settings.data_dir / "imports"
    old_imp = imp_dir / "imp_old"
    old_imp.mkdir(parents=True)
    (old_imp / "status.json").write_text(json.dumps({"id": "imp_old", "status": "succeeded"}))
    os.utime(old_imp, (old_ts, old_ts))

    recent_imp = imp_dir / "imp_recent"
    recent_imp.mkdir(parents=True)
    (recent_imp / "status.json").write_text(json.dumps({"id": "imp_recent", "status": "succeeded"}))
    os.utime(recent_imp, (recent_ts, recent_ts))

    active_imp = imp_dir / "imp_active"
    active_imp.mkdir(parents=True)
    (active_imp / "status.json").write_text(json.dumps({"id": "imp_active", "status": "running"}))
    os.utime(active_imp, (old_ts, old_ts))

    # 3. Old failed job upload, recent failed job upload, and active running job upload
    up_dir = settings.data_dir / "uploads"
    old_up = up_dir / "job_old"
    old_up.mkdir(parents=True)
    (old_up / "01-a.png").write_bytes(b"old")
    os.utime(old_up, (old_ts, old_ts))

    recent_up = up_dir / "job_recent"
    recent_up.mkdir(parents=True)
    (recent_up / "01-b.png").write_bytes(b"new")
    os.utime(recent_up, (recent_ts, recent_ts))

    active_up = up_dir / "job_active"
    active_up.mkdir(parents=True)
    (active_up / "01-c.png").write_bytes(b"active")
    os.utime(active_up, (old_ts, old_ts))
    client.app.state.jobs._jobs["job_active"] = {"id": "job_active", "status": "running"}

    counts = asyncio.run(client.app.state.run_housekeeping())
    assert counts == {"trash": 1, "imports": 1, "uploads": 1}
    assert not old_trash.exists() and recent_trash.exists()
    assert not old_imp.exists() and recent_imp.exists() and active_imp.exists()
    assert not old_up.exists() and recent_up.exists() and active_up.exists()


# ------------------------------------------------------------------ A20: JSON body-size cap middleware

def test_json_body_size_cap_middleware(client, auth):
    client.app.state.max_json_body_bytes = 512

    # Oversized JSON request is rejected with 413 too_large before Pydantic buffers it.
    big_json = {"topic": "x" * 1000, "cards": []}
    r = client.post("/v1/cards/gather-topic", json=big_json, headers=auth)
    assert r.status_code == 413 and r.json()["error"]["code"] == "too_large"

    # Streaming upload endpoints bypass the JSON body cap (they enforce max_upload_bytes instead).
    raw_file = b"A" * 2048
    r_put = client.put("/v1/files/big.bin", content=raw_file, headers=auth)
    assert r_put.status_code == 200, r_put.text
