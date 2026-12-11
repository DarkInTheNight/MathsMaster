"""Tests for v0.16 server features:
- Maths-aware voice transcription (`POST /v1/audio/transcribe`: Gemini REST API + fast `agy` runner)
- AI natural-language supervision manager (`POST /v1/schedule/apply-natural`)
- SSRF-safe `.ical` URL fetcher (`POST /v1/schedule/fetch-ical`)
- Google Calendar supervision `.ics` feed (`PUT /v1/calendar/supervisions`,
  `GET /v1/calendar/supervisions-feed-info`, `GET /v1/calendar/supervisions.ics`)
- `GET /v1/status` capability flags and access-log token redaction.
"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
import os
import stat
from pathlib import Path

import httpx
import pytest
from fastapi.testclient import TestClient

from mathsmaster_server.app import _RedactCalendarTokenFilter, create_app
from mathsmaster_server.audio import AudioTranscriber, MAX_AUDIO_BYTES
from mathsmaster_server.auth import TokenStore
from mathsmaster_server.claude.runner import FakeRunner, RunEvent, RunRequest
from mathsmaster_server.config import Settings
from mathsmaster_server.schedule import (
    MAX_ICAL_BYTES,
    ScheduleError,
    escape_ics_text,
    fetch_ical_url,
    fold_ics_line,
    validate_public_https_url,
)


def _ok_json(payload: dict) -> list[RunEvent]:
    return [
        RunEvent("session", {"sessionId": "sid-1", "model": "fake-fast"}),
        RunEvent(
            "result",
            {
                "text": json.dumps(payload),
                "structuredOutput": payload,
                "isError": False,
                "sessionId": "sid-1",
                "costUsd": 0.0,
                "durationMs": 42,
                "numTurns": 1,
                "usage": {},
            },
        ),
    ]


def _public_resolver(host: str, port: int, **kwargs):
    return [(2, 1, 6, "", ("93.184.216.34", port))]


# ----------------------------------------------------------------------------- /v1/status

def test_status_reports_v16_capabilities(client, auth):
    r = client.get("/v1/status", headers=auth)
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["voiceTranscribe"] is True
    assert body["scheduleAI"] is True
    assert body["supervisionsFeed"] is True


def test_status_voice_transcribe_true_with_gemini_key_even_when_cli_missing(tmp_path):
    s = Settings(
        data_dir=tmp_path / "data",
        claude_bin="/nonexistent-claude",
        agy_bin="/nonexistent-agy",
        jobs_runner="claude",
        fast_runner="claude",
        gemini_api_key="test-gemini-key",
    )
    _dev, tok = TokenStore(s.tokens_path).add("iPad")
    with TestClient(create_app(s)) as c:
        r = c.get("/v1/status", headers={"Authorization": f"Bearer {tok}"})
        assert r.status_code == 200
        body = r.json()
        assert body["voiceTranscribe"] is True
        assert body["scheduleAI"] is False
        assert body["supervisionsFeed"] is True


# ----------------------------------------------------------------------------- POST /v1/audio/transcribe

def test_audio_transcribe_requires_auth(client):
    r = client.post(
        "/v1/audio/transcribe",
        json={"mediaType": "audio/m4a", "data": base64.b64encode(b"fake-m4a").decode()},
    )
    assert r.status_code == 401


def test_audio_transcribe_fast_runner_default(tmp_path):
    captured: dict = {}

    def handler(req: RunRequest):
        staged = list(req.cwd.iterdir())
        captured["files"] = [p.name for p in staged]
        captured["bytes"] = staged[0].read_bytes() if staged else b""
        captured["prompt"] = req.prompt
        captured["tools"] = req.tools
        captured["schema"] = req.json_schema
        return _ok_json({"text": "Move my Markov Chains supo to Thursday 4pm"})

    s = Settings(data_dir=tmp_path / "data")
    _dev, tok = TokenStore(s.tokens_path).add("iPad")
    runner = FakeRunner(handler)
    raw_audio = b"RIFF\x24\x00\x00\x00WAVEfmt "

    with TestClient(create_app(s, runner=runner)) as c:
        r = c.post(
            "/v1/audio/transcribe",
            headers={"Authorization": f"Bearer {tok}"},
            json={
                "mediaType": "audio/m4a",
                "data": base64.b64encode(raw_audio).decode(),
                "contextHint": "supervision schedule",
            },
        )
        assert r.status_code == 200, r.text
        data = r.json()
        assert data["provider"] == "fake"
        assert data["text"] == "Move my Markov Chains supo to Thursday 4pm"
        assert isinstance(data["durationMs"], int)

    assert captured["files"] == ["recording.m4a"]
    assert captured["bytes"] == raw_audio
    assert captured["tools"] == "Read"
    assert captured["schema"] is None
    assert "Topological Spaces" in captured["prompt"]
    assert "Markov Chains" in captured["prompt"]
    assert "Variational Principles" in captured["prompt"]
    assert "supervision schedule" in captured["prompt"]


def test_audio_transcribe_unwraps_double_encoded_and_plain_text(tmp_path):
    s = Settings(data_dir=tmp_path / "data")
    _dev, tok = TokenStore(s.tokens_path).add("iPad")

    # Double-encoded JSON string inside `text` (observed when schema wrapper nests JSON)
    double_runner = FakeRunner(lambda _req: _ok_json({"text": json.dumps({"text": "Stokes theorem"})}))
    with TestClient(create_app(s, runner=double_runner)) as c:
        r = c.post(
            "/v1/audio/transcribe",
            headers={"Authorization": f"Bearer {tok}"},
            json={"mediaType": "audio/wav", "data": base64.b64encode(b"RIFFWAVE").decode()},
        )
        assert r.status_code == 200
        assert r.json()["text"] == "Stokes theorem"

    # Plain-text response without JSON wrapper
    plain_runner = FakeRunner(
        lambda _req: [
            RunEvent("session", {"sessionId": "sid-2", "model": "fake-fast"}),
            RunEvent(
                "result",
                {"text": "Plain speech transcript\n", "isError": False, "sessionId": "sid-2"},
            ),
        ]
    )
    with TestClient(create_app(s, runner=plain_runner)) as c:
        r = c.post(
            "/v1/audio/transcribe",
            headers={"Authorization": f"Bearer {tok}"},
            json={"mediaType": "audio/wav", "data": base64.b64encode(b"RIFFWAVE").decode()},
        )
        assert r.status_code == 200
        assert r.json()["text"] == "Plain speech transcript"


def test_audio_transcribe_gemini_priority_and_mime_normalization(tmp_path):
    seen_requests: list[dict] = []

    def mock_transport(request: httpx.Request) -> httpx.Response:
        seen_requests.append(
            {
                "url": str(request.url),
                "headers": dict(request.headers),
                "json": json.loads(request.content.decode("utf-8")),
            }
        )
        return httpx.Response(
            200,
            json={
                "candidates": [
                    {
                        "content": {
                            "parts": [
                                {"text": "internal thinking", "thought": True},
                                {"text": "Variational Principles Euler-Lagrange equation"},
                            ]
                        }
                    }
                ]
            },
        )

    s = Settings(
        data_dir=tmp_path / "data",
        gemini_api_key="gm_secret_test_key",
        gemini_transcribe_model="gemini-2.5-flash",
    )
    _dev, tok = TokenStore(s.tokens_path).add("iPad")
    runner = FakeRunner(lambda _req: _ok_json({"text": "should not be called"}))
    app = create_app(s, runner=runner)
    app.state.audio._http_client_factory = lambda: httpx.AsyncClient(
        transport=httpx.MockTransport(mock_transport)
    )

    with TestClient(app) as c:
        r = c.post(
            "/v1/audio/transcribe",
            headers={"Authorization": f"Bearer {tok}"},
            json={
                "mediaType": "audio/m4a",
                "data": base64.b64encode(b"fake-m4a-bytes").decode(),
                "contextHint": "search",
            },
        )
        assert r.status_code == 200, r.text
        body = r.json()
        assert body["provider"] == "gemini"
        assert body["model"] == "gemini-2.5-flash"
        assert body["text"] == "Variational Principles Euler-Lagrange equation"

    assert len(runner.requests) == 0
    assert len(seen_requests) == 1
    req = seen_requests[0]
    assert "gemini-2.5-flash:generateContent" in req["url"]
    assert "gm_secret_test_key" not in req["url"]  # key sent in header, not query string
    assert req["headers"]["x-goog-api-key"] == "gm_secret_test_key"
    inline = req["json"]["contents"][0]["parts"][1]["inlineData"]
    assert inline["mimeType"] == "audio/mp4"  # audio/m4a normalized to Gemini-supported audio/mp4


def test_audio_transcribe_gemini_429_falls_back_to_fast_runner(tmp_path):
    def mock_429(_request: httpx.Request) -> httpx.Response:
        return httpx.Response(429, json={"error": {"message": "quota exceeded"}})

    s = Settings(data_dir=tmp_path / "data", gemini_api_key="gm_test")
    _dev, tok = TokenStore(s.tokens_path).add("iPad")
    runner = FakeRunner(lambda _req: _ok_json({"text": "Fallback transcript"}))
    app = create_app(s, runner=runner)
    app.state.audio._http_client_factory = lambda: httpx.AsyncClient(
        transport=httpx.MockTransport(mock_429)
    )

    with TestClient(app) as c:
        r = c.post(
            "/v1/audio/transcribe",
            headers={"Authorization": f"Bearer {tok}"},
            json={"mediaType": "audio/wav", "data": base64.b64encode(b"RIFFWAVE").decode()},
        )
        assert r.status_code == 200, r.text
        body = r.json()
        assert body["provider"] == "fake"
        assert body["text"] == "Fallback transcript"


def test_audio_transcribe_validation_and_size_limit(client, auth):
    # Unsupported mediaType
    r = client.post(
        "/v1/audio/transcribe",
        headers=auth,
        json={"mediaType": "audio/ogg", "data": base64.b64encode(b"abc").decode()},
    )
    assert r.status_code == 400 and r.json()["error"]["code"] == "bad_audio"

    # Invalid base64
    r = client.post(
        "/v1/audio/transcribe",
        headers=auth,
        json={"mediaType": "audio/m4a", "data": "not-valid-base64!!!"},
    )
    assert r.status_code == 400 and r.json()["error"]["code"] == "bad_audio"

    # > 15 MB decoded rejected with 413
    oversized = base64.b64encode(b"\x00" * (MAX_AUDIO_BYTES + 1024)).decode()
    r = client.post(
        "/v1/audio/transcribe",
        headers=auth,
        json={"mediaType": "audio/wav", "data": oversized},
    )
    assert r.status_code == 413 and r.json()["error"]["code"] == "too_large"


# ----------------------------------------------------------------------------- POST /v1/schedule/apply-natural

def test_schedule_apply_natural_add_update_delete_and_sanitization(tmp_path):
    captured: dict = {}

    def handler(req: RunRequest):
        captured["prompt"] = req.prompt
        captured["tools"] = req.tools
        captured["schema"] = req.json_schema
        return _ok_json(
            {
                "summary": "Moved Probability supo to Thu 4pm, added Fluid Dynamics Mon 11am, cancelled Methods.",
                "operations": [
                    {
                        "op": "update",
                        "eventId": "supo-prob",
                        "title": "Probability Supervision",
                        "courseId": "c-prob",
                        "start": "2026-12-17T16:00:00+00:00",
                        "end": "2026-12-17T17:00:00+00:00",
                        "location": "CMS MR4",
                    },
                    {
                        "op": "add",
                        "eventId": "ignored-invented-id",
                        "title": "Fluid Dynamics Supervision",
                        "courseId": "c-fd",
                        "start": "2026-12-14T11:00:00Z",
                        "end": "2026-12-14T11:00:00Z",  # equal end -> defaults to +1h
                        "location": None,
                        "notes": "Bring sheet 2",
                    },
                    {
                        "op": "delete",
                        "eventId": "supo-methods",
                        "title": "",
                        "start": "",
                        "end": "",
                    },
                    {
                        # Unknown eventId on update must be dropped!
                        "op": "update",
                        "eventId": "supo-does-not-exist",
                        "title": "Ghost",
                        "start": "2026-12-18T10:00:00Z",
                        "end": "2026-12-18T11:00:00Z",
                    },
                    {
                        # Unknown courseId on add must be sanitized to None!
                        "op": "add",
                        "title": "Extra Supervision",
                        "courseId": "bogus-course-id",
                        "start": "2026-12-18T14:00:00Z",
                        "end": "2026-12-18T15:00:00Z",
                    },
                ],
            }
        )

    s = Settings(data_dir=tmp_path / "data")
    _dev, tok = TokenStore(s.tokens_path).add("iPad")
    runner = FakeRunner(handler)

    with TestClient(create_app(s, runner=runner)) as c:
        r = c.post(
            "/v1/schedule/apply-natural",
            headers={"Authorization": f"Bearer {tok}"},
            json={
                "instruction": "move my Probability supo to Thursday 4pm, add Fluid Dynamics Monday 11am, cancel Methods",
                "nowISO": "2026-12-11T10:00:00Z",
                "timezone": "Europe/London",
                "courses": [
                    {"id": "c-prob", "name": "Probability"},
                    {"id": "c-fd", "name": "Fluid Dynamics"},
                    {"id": "c-meth", "name": "Methods"},
                ],
                "existingSupervisions": [
                    {
                        "id": "supo-prob",
                        "title": "Probability Supervision",
                        "courseId": "c-prob",
                        "start": "2026-12-15T14:00:00Z",
                        "end": "2026-12-15T15:00:00Z",
                        "location": "CMS MR4",
                    },
                    {
                        "id": "supo-methods",
                        "title": "Methods Supervision",
                        "courseId": "c-meth",
                        "start": "2026-12-16T09:00:00Z",
                        "end": "2026-12-16T10:00:00Z",
                        "location": "Trinity K4",
                    },
                ],
            },
        )
        assert r.status_code == 200, r.text
        data = r.json()
        assert data["provider"] == "fake"
        assert "Probability" in data["summary"]
        ops = data["operations"]
        assert len(ops) == 4  # ghost update dropped

        assert ops[0]["op"] == "update"
        assert ops[0]["eventId"] == "supo-prob"
        assert ops[0]["start"] == "2026-12-17T16:00:00Z"
        assert ops[0]["end"] == "2026-12-17T17:00:00Z"

        assert ops[1]["op"] == "add"
        assert ops[1]["eventId"] is None
        assert ops[1]["courseId"] == "c-fd"
        assert ops[1]["start"] == "2026-12-14T11:00:00Z"
        assert ops[1]["end"] == "2026-12-14T12:00:00Z"  # auto +1h
        assert ops[1]["notes"] == "Bring sheet 2"

        assert ops[2]["op"] == "delete"
        assert ops[2]["eventId"] == "supo-methods"
        assert ops[2]["title"] == "Methods Supervision"  # filled from existing
        assert ops[2]["location"] == "Trinity K4"

        assert ops[3]["op"] == "add"
        assert ops[3]["courseId"] is None  # unknown courseId stripped

    assert captured["tools"] == ""
    assert "Friday 2026-12-11 (TODAY)" in captured["prompt"]
    assert "Thursday 2026-12-17" in captured["prompt"]


def test_schedule_apply_natural_bad_now_iso(client, auth):
    r = client.post(
        "/v1/schedule/apply-natural",
        headers=auth,
        json={"instruction": "add supo tomorrow 2pm", "nowISO": "not-a-date"},
    )
    assert r.status_code == 400 and r.json()["error"]["code"] == "bad_timestamp"


# ----------------------------------------------------------------------------- POST /v1/schedule/fetch-ical

@pytest.mark.parametrize(
    "bad_url,expected_code",
    [
        ("http://www.timetable.cam.ac.uk/ical/foo.ics", "bad_url"),
        ("webcal://www.timetable.cam.ac.uk/ical/foo.ics", "bad_url"),
        ("file:///etc/passwd", "bad_url"),
        ("https://user:pass@example.com/cal.ics", "bad_url"),
        ("https://localhost/cal.ics", "blocked_url"),
        ("https://127.0.0.1/cal.ics", "blocked_url"),
        ("https://[::1]/cal.ics", "blocked_url"),
        ("https://10.0.0.5/cal.ics", "blocked_url"),
        ("https://172.16.0.1/cal.ics", "blocked_url"),
        ("https://192.168.1.1/cal.ics", "blocked_url"),
        ("https://169.254.169.254/latest/meta-data/", "blocked_url"),
        ("https://100.64.0.1/cal.ics", "blocked_url"),  # CGNAT / Tailscale
        ("https://[::ffff:127.0.0.1]/cal.ics", "blocked_url"),
    ],
)
def test_fetch_ical_ssrf_and_scheme_blocking(client, auth, bad_url, expected_code):
    r = client.post("/v1/schedule/fetch-ical", headers=auth, json={"url": bad_url})
    assert r.status_code == 400, r.text
    assert r.json()["error"]["code"] == expected_code


def test_fetch_ical_blocks_dns_rebinding_to_private_ip():
    def private_resolver(host: str, port: int, **kwargs):
        return [(2, 1, 6, "", ("127.0.0.1", port))]

    with pytest.raises(ScheduleError) as exc_info:
        validate_public_https_url("https://evil.example.com/cal.ics", resolver=private_resolver)
    assert exc_info.value.status == 400
    assert exc_info.value.code == "blocked_url"


def test_fetch_ical_success_with_safe_redirect():
    sample_ics = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//Cam//Timetable//EN\r\nEND:VCALENDAR\r\n"

    def handler(request: httpx.Request) -> httpx.Response:
        if request.url.path == "/old.ics":
            return httpx.Response(302, headers={"Location": "https://timetable.example.com/new.ics"})
        return httpx.Response(200, text=sample_ics, headers={"Content-Type": "text/calendar"})

    res = asyncio.run(
        fetch_ical_url(
            "https://timetable.example.com/old.ics",
            resolver=_public_resolver,
            http_client_factory=lambda: httpx.AsyncClient(
                transport=httpx.MockTransport(handler), follow_redirects=False
            ),
        )
    )
    assert res["ical"] == sample_ics
    assert res["bytes"] == len(sample_ics.encode("utf-8"))


def test_fetch_ical_blocks_redirect_to_loopback_or_http():
    def redirect_to_loopback(_request: httpx.Request) -> httpx.Response:
        return httpx.Response(302, headers={"Location": "https://127.0.0.1/secret"})

    with pytest.raises(ScheduleError) as exc_info:
        asyncio.run(
            fetch_ical_url(
                "https://timetable.example.com/cal.ics",
                resolver=_public_resolver,
                http_client_factory=lambda: httpx.AsyncClient(
                    transport=httpx.MockTransport(redirect_to_loopback), follow_redirects=False
                ),
            )
        )
    assert exc_info.value.status == 400
    assert exc_info.value.code == "blocked_url"


def test_fetch_ical_enforces_5mb_limit():
    big_body = b"X" * (MAX_ICAL_BYTES + 1024)

    def big_handler(_request: httpx.Request) -> httpx.Response:
        return httpx.Response(200, content=big_body)

    with pytest.raises(ScheduleError) as exc_info:
        asyncio.run(
            fetch_ical_url(
                "https://timetable.example.com/huge.ics",
                resolver=_public_resolver,
                http_client_factory=lambda: httpx.AsyncClient(
                    transport=httpx.MockTransport(big_handler), follow_redirects=False
                ),
            )
        )
    assert exc_info.value.status == 413
    assert exc_info.value.code == "too_large"


# ----------------------------------------------------------------------------- Google Calendar Supervisions .ics Feed

def test_supervisions_feed_lifecycle_sequence_and_rfc5545(client, auth, settings):
    # Auth required on info & PUT
    assert client.get("/v1/calendar/supervisions-feed-info").status_code == 401
    assert client.put("/v1/calendar/supervisions", json={"events": []}).status_code == 401

    # Before token exists, public .ics returns 401
    assert client.get("/v1/calendar/supervisions.ics").status_code == 401
    assert client.get("/v1/calendar/supervisions.ics?token=wrong").status_code == 401

    # feed-info creates & persists a stable token with 0600 permissions
    info1 = client.get("/v1/calendar/supervisions-feed-info", headers=auth)
    assert info1.status_code == 200, info1.text
    feed_path = info1.json()["feedPath"]
    assert feed_path.startswith("/v1/calendar/supervisions.ics?token=cal_")
    assert info1.json()["eventCount"] == 0
    assert settings.calendar_token_path.is_file()
    mode = stat.S_IMODE(os.stat(settings.calendar_token_path).st_mode)
    assert mode == 0o600

    # Token stays stable across calls
    info2 = client.get("/v1/calendar/supervisions-feed-info", headers=auth)
    assert info2.json()["feedPath"] == feed_path

    # Save 2 supervisions (with special chars & long multi-byte Unicode note to test RFC 5545 escaping + folding)
    long_note = "Sheet 3, Q1; prove ∀ε>0 ∃δ>0 such that |f(x)-f(y)| < ε whenever |x-y| < δ.\nLine 2 \\ backslash"
    ev1 = {
        "id": "supo-prob-1",
        "title": "Probability Supervision, Part IB; Sheet 3",
        "courseId": "c-prob",
        "start": "2026-12-15T14:00:00Z",
        "end": "2026-12-15T15:00:00Z",
        "location": "CMS, MR4",
        "notes": long_note,
    }
    ev2 = {
        "id": "supo-la-1",
        "title": "Linear Algebra Supervision",
        "courseId": "c-la",
        "start": "2026-12-16T10:00:00+00:00",
        "end": "2026-12-16T11:00:00+00:00",
        "location": "Trinity K4",
    }
    put1 = client.put("/v1/calendar/supervisions", headers=auth, json={"events": [ev1, ev2]})
    assert put1.status_code == 200, put1.text
    assert put1.json()["saved"] == 2
    assert put1.json()["eventCount"] == 2
    assert put1.json()["feedPath"] == feed_path
    assert settings.supervisions_path.is_file()

    # Fetch public .ics feed (NO Authorization header needed!)
    ics_resp = client.get(feed_path)
    assert ics_resp.status_code == 200, ics_resp.text
    assert ics_resp.headers["content-type"].startswith("text/calendar")
    ics_text = ics_resp.text
    assert "\r\n" in ics_text
    assert ics_text.startswith("BEGIN:VCALENDAR\r\n")
    assert ics_text.endswith("END:VCALENDAR\r\n")

    # Every physical line must respect RFC 5545 75-octet limit
    for raw_line in ics_text.split("\r\n"):
        assert len(raw_line.encode("utf-8")) <= 75, f"line exceeds 75 octets: {raw_line!r}"

    # Unfold lines and verify VEVENT contents
    unfolded = ics_text.replace("\r\n ", "")
    assert "UID:supo-prob-1@supervisions.mathsmaster.local" in unfolded
    assert "UID:supo-la-1@supervisions.mathsmaster.local" in unfolded
    assert "DTSTART:20261215T140000Z" in unfolded
    assert "DTEND:20261215T150000Z" in unfolded
    assert "SEQUENCE:0" in unfolded
    assert r"SUMMARY:Probability Supervision\, Part IB\; Sheet 3" in unfolded
    assert r"LOCATION:CMS\, MR4" in unfolded
    assert r"Line 2 \\ backslash" in unfolded
    assert r"\nLine 2" in unfolded

    # Saving unchanged events keeps SEQUENCE:0
    put_same = client.put("/v1/calendar/supervisions", headers=auth, json={"events": [ev1, ev2]})
    assert put_same.status_code == 200
    saved_json = json.loads(settings.supervisions_path.read_text())
    seq_by_id = {e["id"]: e["sequence"] for e in saved_json["events"]}
    assert seq_by_id == {"supo-prob-1": 0, "supo-la-1": 0}

    # Moving ev1 increments its SEQUENCE to 1 while ev2 stays 0; removing ev2 removes it from feed
    ev1_moved = {**ev1, "start": "2026-12-17T16:00:00Z", "end": "2026-12-17T17:00:00Z"}
    put_moved = client.put("/v1/calendar/supervisions", headers=auth, json={"supervisions": [ev1_moved]})
    assert put_moved.status_code == 200
    assert put_moved.json()["eventCount"] == 1

    ics_moved = client.get(feed_path).text.replace("\r\n ", "")
    assert "UID:supo-prob-1@supervisions.mathsmaster.local" in ics_moved
    assert "UID:supo-la-1@supervisions.mathsmaster.local" not in ics_moved
    assert "DTSTART:20261217T160000Z" in ics_moved
    assert "SEQUENCE:1" in ics_moved

    # Re-adding previously deleted ev2 bumps its SEQUENCE to 1 so Google Calendar re-accepts it
    put_readd = client.put("/v1/calendar/supervisions", headers=auth, json={"events": [ev1_moved, ev2]})
    assert put_readd.status_code == 200
    saved_json2 = json.loads(settings.supervisions_path.read_text())
    seq_by_id2 = {e["id"]: e["sequence"] for e in saved_json2["events"]}
    assert seq_by_id2 == {"supo-prob-1": 1, "supo-la-1": 1}

    # Wrong token is rejected even after valid token exists
    assert client.get("/v1/calendar/supervisions.ics?token=cal_wrongtoken").status_code == 401


def test_access_log_filter_redacts_calendar_token():
    filt = _RedactCalendarTokenFilter()
    rec = logging.LogRecord(
        name="uvicorn.access",
        level=logging.INFO,
        pathname=__file__,
        lineno=1,
        msg='%s - "%s %s HTTP/%s" %d',
        args=("127.0.0.1:1234", "GET", "/v1/calendar/supervisions.ics?token=cal_supersecret123", "1.1", 200),
        exc_info=None,
    )
    assert filt.filter(rec) is True
    rendered = rec.getMessage()
    assert "cal_supersecret123" not in rendered
    assert "token=[REDACTED]" in rendered


def test_ics_helpers_folding_and_escaping():
    assert escape_ics_text("a,b;c\\d\ne") == r"a\,b\;c\\d\ne"
    folded = fold_ics_line("DESCRIPTION:" + "αβγδε" * 30)
    for part in folded.split("\r\n"):
        assert len(part.encode("utf-8")) <= 75
    assert folded.replace("\r\n ", "") == "DESCRIPTION:" + "αβγδε" * 30
