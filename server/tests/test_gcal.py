"""Instant Google Calendar push sync (apps_script + service_account), httpx mocked."""

from __future__ import annotations

import json
from pathlib import Path

import httpx
import pytest
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from fastapi.testclient import TestClient

from mathsmaster_server.app import create_app
from mathsmaster_server.auth import TokenStore
from mathsmaster_server.config import Settings

SUPS = [
    {"id": "a", "title": "Algebra", "start": "2026-12-14T10:00:00Z", "end": "2026-12-14T11:00:00Z", "location": "Room 1", "notes": "n"},
    {"id": "b", "title": "Analysis", "start": "2026-12-15T10:00:00+00:00", "end": "2026-12-15T11:00:00Z"},
]


def make(tmp_path, transport, **kw):
    s = Settings(data_dir=tmp_path / "data", **kw)
    _d, tok = TokenStore(s.tokens_path).add("iPad")
    app = create_app(s)
    app.state.gcal.transport = transport
    return app, {"Authorization": f"Bearer {tok}"}, s


def test_unconfigured(tmp_path):
    app, h, _ = make(tmp_path, None)
    with TestClient(app) as c:
        assert c.get("/v1/calendar/gcal-status", headers=h).json() == {
            "configured": False, "mode": "none", "calendarName": "MathsMaster Supervisions"}
        r = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": SUPS})
        assert r.status_code == 200
        assert r.json() == {"ok": False, "configured": False, "mode": "none",
                            "error": "Google Calendar push sync is not configured on the VPS yet."}
        assert c.get("/v1/calendar/gcal-status").status_code == 401
        assert c.post("/v1/calendar/gcal-sync", json={}).status_code == 401


def test_apps_script_follows_redirect(tmp_path):
    seen = []

    def handler(req: httpx.Request) -> httpx.Response:
        seen.append(req)
        if req.url.host == "script.google.com":
            return httpx.Response(302, headers={"location": "https://script.googleusercontent.com/echo?x=1"})
        return httpx.Response(200, json={"ok": True, "created": 1, "updated": 0, "deleted": 0, "unchanged": 4})

    app, h, _ = make(tmp_path, httpx.MockTransport(handler),
                     gcal_webhook_url="https://script.google.com/macros/s/X/exec", gcal_webhook_secret="sek")
    with TestClient(app) as c:
        assert c.get("/v1/calendar/gcal-status", headers=h).json()["mode"] == "apps_script"
        r = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": SUPS})
    body = r.json()
    assert r.status_code == 200 and body["ok"] and body["mode"] == "apps_script"
    assert (body["created"], body["unchanged"]) == (1, 4) and body["syncedAt"].endswith("Z")
    sent = json.loads(seen[0].content)
    assert sent["secret"] == "sek" and sent["calendarName"] == "MathsMaster Supervisions"
    assert [e["id"] for e in sent["supervisions"]] == ["a", "b"]
    assert sent["supervisions"][1]["start"] == "2026-12-15T10:00:00Z"


@pytest.mark.parametrize("resp", [
    httpx.Response(200, json={"ok": False, "error": "unauthorized"}),
    httpx.Response(200, text="<html>login</html>"),
    httpx.Response(500, text="boom"),
])
def test_apps_script_errors(tmp_path, resp):
    app, h, _ = make(tmp_path, httpx.MockTransport(lambda r: resp),
                     gcal_webhook_url="https://script.google.com/x", gcal_webhook_secret="s")
    with TestClient(app) as c:
        r = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": SUPS})
    assert r.status_code == 502 and r.json()["error"]["code"] == "gcal_webhook_failed"


def test_apps_script_timeout_and_fallback_to_backup(tmp_path):
    calls = []

    def handler(req):
        calls.append(json.loads(req.content))
        raise httpx.ReadTimeout("slow")

    app, h, s = make(tmp_path, httpx.MockTransport(handler),
                     gcal_webhook_url="https://script.google.com/x", gcal_webhook_secret="s")
    s.mirror_dir.mkdir(parents=True, exist_ok=True)
    (s.mirror_dir / "schedule.json").write_text(json.dumps({"events": [
        {"id": "u1", "kind": "supervision", "title": "S", "start": "2026-12-14T10:00:00Z", "end": "2026-12-14T11:00:00Z"},
        {"id": "u2", "kind": "lecture", "title": "L", "start": "2026-12-14T10:00:00Z", "end": "2026-12-14T11:00:00Z"},
    ]}))
    with TestClient(app) as c:
        r = c.post("/v1/calendar/gcal-sync", headers=h)
    assert r.status_code == 504
    assert [e["id"] for e in calls[0]["supervisions"]] == ["u1"]


def test_gcal_sync_refuses_empty_fallback_when_schedule_missing_or_corrupt(tmp_path):
    calls = []

    def handler(req):
        calls.append(req)
        return httpx.Response(200, json={"ok": True})

    app, h, s = make(tmp_path, httpx.MockTransport(handler),
                     gcal_webhook_url="https://script.google.com/x", gcal_webhook_secret="s")
    with TestClient(app) as c:
        # Missing mirror/schedule.json -> 409 schedule_not_mirrored, never calls gcal.sync([]).
        r1 = c.post("/v1/calendar/gcal-sync", headers=h)
        assert r1.status_code == 409 and r1.json()["error"]["code"] == "schedule_not_mirrored"
        r2 = c.post("/v1/calendar/gcal-sync", headers=h, json={})
        assert r2.status_code == 409 and r2.json()["error"]["code"] == "schedule_not_mirrored"

        # Corrupt JSON -> 409 schedule_not_mirrored.
        s.mirror_dir.mkdir(parents=True, exist_ok=True)
        (s.mirror_dir / "schedule.json").write_text("{not valid json")
        r3 = c.post("/v1/calendar/gcal-sync", headers=h)
        assert r3.status_code == 409 and r3.json()["error"]["code"] == "schedule_not_mirrored"

        # Missing events list -> 409 schedule_not_mirrored.
        (s.mirror_dir / "schedule.json").write_text(json.dumps({"version": 1}))
        r4 = c.post("/v1/calendar/gcal-sync", headers=h)
        assert r4.status_code == 409 and r4.json()["error"]["code"] == "schedule_not_mirrored"

        assert calls == []

        # Explicit empty supervisions list is still allowed when intentionally requested.
        r5 = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": []})
        assert r5.status_code == 200 and len(calls) == 1


# ------------------------------------------------------------------ service account

class FakeCalendar:
    def __init__(self, items=None):
        self.items = {i["id"]: i for i in (items or [])}
        self.token_calls = 0
        self.log = []
        self.n = 0

    def __call__(self, req: httpx.Request) -> httpx.Response:
        if req.url.host == "oauth2.googleapis.com":
            self.token_calls += 1
            assert b"assertion=" in req.content
            return httpx.Response(200, json={"access_token": "tok", "expires_in": 3600})
        assert req.headers["authorization"] == "Bearer tok"
        assert "/calendars/cal%40group.calendar.google.com/events" in str(req.url)
        path = req.url.path.rsplit("/events", 1)[1].strip("/")
        self.log.append((req.method, path))
        if req.method == "GET":
            return httpx.Response(200, json={"items": list(self.items.values())})
        if req.method == "POST":
            self.n += 1
            body = json.loads(req.content)
            self.items[f"g{self.n}"] = {**body, "id": f"g{self.n}"}
            return httpx.Response(200, json={})
        if req.method == "PATCH":
            self.items[path].update(json.loads(req.content))
            return httpx.Response(200, json={})
        if req.method == "DELETE":
            self.items.pop(path)
            return httpx.Response(204)
        return httpx.Response(400)


@pytest.fixture
def keyfile(tmp_path) -> Path:
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    pem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                            serialization.NoEncryption()).decode()
    p = tmp_path / "sa.json"
    p.write_text(json.dumps({"client_email": "bot@x.iam.gserviceaccount.com", "private_key": pem}))
    return p


def sa_app(tmp_path, keyfile, fake):
    return make(tmp_path, httpx.MockTransport(fake), gcal_service_account_file=str(keyfile),
                gcal_calendar_id="cal@group.calendar.google.com",
                gcal_webhook_url="https://x", gcal_webhook_secret="s")


def test_service_account_reconcile_and_idempotent(tmp_path, keyfile):
    stale = {"id": "old", "summary": "gone", "extendedProperties": {"private": {"mathsmaster_id": "zzz"}},
             "start": {"dateTime": "2026-12-20T10:00:00Z"}, "end": {"dateTime": "2026-12-20T11:00:00Z"}}
    foreign = {"id": "f", "summary": "mine", "start": {"dateTime": "2026-12-20T10:00:00Z"}}
    changed = {"id": "ga", "summary": "Old title", "extendedProperties": {"private": {"mathsmaster_id": "a"}},
               "start": {"dateTime": "2026-12-14T10:00:00Z"}, "end": {"dateTime": "2026-12-14T11:00:00Z"}}
    fake = FakeCalendar([stale, foreign, changed])
    app, h, _ = sa_app(tmp_path, keyfile, fake)
    with TestClient(app) as c:
        assert c.get("/v1/calendar/gcal-status", headers=h).json()["mode"] == "service_account"
        r1 = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": SUPS}).json()
        assert (r1["created"], r1["updated"], r1["deleted"], r1["unchanged"]) == (1, 1, 1, 0)
        assert "f" in fake.items and "old" not in fake.items
        r2 = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": SUPS}).json()
        assert (r2["created"], r2["updated"], r2["deleted"], r2["unchanged"]) == (0, 0, 0, 2)
        r3 = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": []}).json()
        assert r3["deleted"] == 2 and set(fake.items) == {"f"}
    assert fake.token_calls == 1  # cached


def test_service_account_api_error_and_bad_key(tmp_path, keyfile):
    def deny(req):
        if req.url.host == "oauth2.googleapis.com":
            return httpx.Response(200, json={"access_token": "t", "expires_in": 3600})
        return httpx.Response(403, json={})

    app, h, _ = sa_app(tmp_path, keyfile, deny)
    with TestClient(app) as c:
        r = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": SUPS})
        assert r.status_code == 502 and r.json()["error"]["code"] == "gcal_api_failed"
    keyfile.write_text("not json")
    app, h, _ = sa_app(tmp_path / "2", keyfile, FakeCalendar())
    with TestClient(app) as c:
        r = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": SUPS})
        assert r.status_code == 500 and r.json()["error"]["code"] == "gcal_bad_key"


def test_jwt_is_valid_rs256(keyfile):
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import padding
    import base64
    from mathsmaster_server.gcal import GcalSync

    info = json.loads(keyfile.read_text())
    jwt = GcalSync(Settings(data_dir=Path("/tmp/x")))._sign_jwt(info)
    h, p, sig = jwt.split(".")
    pad = lambda x: x + "=" * (-len(x) % 4)
    claims = json.loads(base64.urlsafe_b64decode(pad(p)))
    assert claims["scope"].endswith("calendar.events") and claims["iss"] == info["client_email"]
    key = serialization.load_pem_private_key(info["private_key"].encode(), None)
    key.public_key().verify(base64.urlsafe_b64decode(pad(sig)), f"{h}.{p}".encode(), padding.PKCS1v15(), hashes.SHA256())
