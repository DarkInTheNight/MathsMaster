"""Instant (~1s) Google Calendar push sync for supervisions.

Two zero-cost backends, auto-selected from the environment:

* ``service_account`` – Google Calendar REST API v3 directly, authenticated with a
  service-account JSON key (RS256 JWT -> OAuth2 access token, cached in memory).
  Needs ``MM_GCAL_SERVICE_ACCOUNT_FILE`` + ``MM_GCAL_CALENDAR_ID``.
* ``apps_script`` – POST the full supervision list to a Google Apps Script web app
  (``server/deploy/google-apps-script-gcal-bridge.js``) that reconciles the calendar.
  Needs ``MM_GCAL_WEBHOOK_URL`` + ``MM_GCAL_WEBHOOK_SECRET``.

Both are *full reconciliations*: the posted list is the truth; events carrying a
``mathsmaster_id`` that are no longer in it are deleted.
"""

from __future__ import annotations

import asyncio
import base64
import json
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import quote
from typing import Any

import httpx

from .config import Settings
from .schedule import (
    format_iso_datetime,
    hand_in_event,
    parse_hand_in,
    parse_iso_datetime,
    supervision_description,
)

TOKEN_URL = "https://oauth2.googleapis.com/token"
CAL_SCOPE = "https://www.googleapis.com/auth/calendar.events"
CAL_API = "https://www.googleapis.com/calendar/v3"
HTTP_TIMEOUT_S = 15.0
NOT_CONFIGURED_MSG = "Google Calendar push sync is not configured on the VPS yet."
PROP = "mathsmaster_id"


class GcalError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


def _b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _utc(raw: str) -> datetime | None:
    dt = parse_iso_datetime(raw)
    return dt.astimezone(timezone.utc) if dt else None


def normalize_supervisions(items: list[dict]) -> list[dict]:
    """Keep only valid events, UTC ISO times, de-duplicated by id.

    A supervision with a valid ``handInDeadline`` gets the deadline appended to its description and a
    linked 15-minute ``Hand-in: <title>`` event keyed ``<id>-handin`` (so updates/deletes reconcile
    like any other event; the bridge/service-account code needs no special casing).
    """
    out: dict[str, dict] = {}
    for it in items:
        if not isinstance(it, dict):
            continue
        eid = str(it.get("id") or "").strip()
        start, end = _utc(str(it.get("start") or "")), _utc(str(it.get("end") or ""))
        if not eid or not start or not end or end <= start:
            continue
        deadline = parse_hand_in(it.get("handInDeadline"))
        deadline = deadline.astimezone(timezone.utc) if deadline else None
        ev = {
            "id": eid,
            "title": str(it.get("title") or "Supervision").strip() or "Supervision",
            "start": format_iso_datetime(start),
            "end": format_iso_datetime(end),
            "location": (str(it["location"]).strip() if it.get("location") else ""),
            "notes": (str(it["notes"]).strip() if it.get("notes") else ""),
            "courseId": it.get("courseId"),
        }
        if deadline is not None:
            ev["notes"] = supervision_description(ev["notes"], deadline)
            ev["handInDeadline"] = format_iso_datetime(deadline)
            handin = hand_in_event(ev, deadline)
            handin["location"] = ""
            out[handin["id"]] = handin
        out[eid] = ev
    return sorted(out.values(), key=lambda e: (e["start"], e["id"]))


class GcalSync:
    def __init__(self, settings: Settings, transport: httpx.AsyncBaseTransport | None = None):
        self.s = settings
        self.transport = transport  # tests inject httpx.MockTransport
        self._lock = asyncio.Lock()
        self._token: str | None = None
        self._token_exp = 0.0

    # ------------------------------------------------------------------ config
    @property
    def mode(self) -> str:
        if self.s.gcal_service_account_file and self.s.gcal_calendar_id:
            return "service_account"
        if self.s.gcal_webhook_url and self.s.gcal_webhook_secret:
            return "apps_script"
        return "none"

    @property
    def calendar_name(self) -> str:
        return self.s.gcal_calendar_name or "MathsMaster Supervisions"

    def status(self) -> dict:
        m = self.mode
        return {"configured": m != "none", "mode": m, "calendarName": self.calendar_name}

    def _client(self) -> httpx.AsyncClient:
        return httpx.AsyncClient(timeout=HTTP_TIMEOUT_S, follow_redirects=True, transport=self.transport)

    # ------------------------------------------------------------------ entry point
    async def sync(self, supervisions: list[dict]) -> dict:
        mode = self.mode
        if mode == "none":
            return {"ok": False, "configured": False, "mode": "none", "error": NOT_CONFIGURED_MSG}
        events = normalize_supervisions(supervisions)
        async with self._lock:
            try:
                if mode == "apps_script":
                    counts = await self._sync_apps_script(events)
                else:
                    counts = await self._sync_service_account(events)
            except httpx.TimeoutException:
                raise GcalError(504, "gcal_timeout", "Google Calendar did not answer in time")
            except httpx.HTTPError as exc:
                raise GcalError(502, "gcal_unreachable", f"Google Calendar request failed: {type(exc).__name__}")
        return {
            "ok": True, "configured": True, "mode": mode, **counts,
            "syncedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        }

    # ------------------------------------------------------------------ apps script
    async def _sync_apps_script(self, events: list[dict]) -> dict:
        payload = {
            "secret": self.s.gcal_webhook_secret,
            "calendarName": self.calendar_name,
            "supervisions": events,
        }
        async with self._client() as c:
            r = await c.post(self.s.gcal_webhook_url, json=payload)
        if r.status_code >= 400:
            raise GcalError(502, "gcal_webhook_failed", f"Apps Script bridge returned HTTP {r.status_code}")
        try:
            data = r.json()
        except ValueError:
            raise GcalError(502, "gcal_webhook_failed",
                            "Apps Script bridge did not return JSON (is the web app deployed for 'Anyone'?)")
        if not isinstance(data, dict) or not data.get("ok"):
            msg = str(data.get("error") if isinstance(data, dict) else "") or "rejected the request"
            raise GcalError(502, "gcal_webhook_failed", f"Apps Script bridge: {msg}"[:300])
        return {k: int(data.get(k) or 0) for k in ("created", "updated", "deleted", "unchanged")}

    # ------------------------------------------------------------------ service account
    def _sign_jwt(self, info: dict) -> str:
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import padding

        now = int(time.time())
        header = {"alg": "RS256", "typ": "JWT"}
        claims = {
            "iss": info["client_email"], "scope": CAL_SCOPE,
            "aud": info.get("token_uri") or TOKEN_URL, "iat": now, "exp": now + 3600,
        }
        signing_input = (
            _b64url(json.dumps(header, separators=(",", ":")).encode())
            + "." + _b64url(json.dumps(claims, separators=(",", ":")).encode())
        )
        key = serialization.load_pem_private_key(info["private_key"].encode(), password=None)
        sig = key.sign(signing_input.encode("ascii"), padding.PKCS1v15(), hashes.SHA256())
        return signing_input + "." + _b64url(sig)

    async def _access_token(self, c: httpx.AsyncClient) -> str:
        if self._token and time.time() < self._token_exp - 60:
            return self._token
        try:
            info = json.loads(Path(self.s.gcal_service_account_file).read_text("utf-8"))
            assertion = self._sign_jwt(info)
        except (OSError, ValueError, KeyError) as exc:
            raise GcalError(500, "gcal_bad_key", f"service-account key unusable: {type(exc).__name__}")
        r = await c.post(
            info.get("token_uri") or TOKEN_URL,
            data={"grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer", "assertion": assertion},
        )
        if r.status_code != 200:
            raise GcalError(502, "gcal_auth_failed", f"Google token endpoint returned HTTP {r.status_code}")
        body = r.json()
        self._token = body["access_token"]
        self._token_exp = time.time() + float(body.get("expires_in", 3600))
        return self._token

    @staticmethod
    def _body(ev: dict) -> dict:
        return {
            "summary": ev["title"],
            "location": ev["location"],
            "description": ev["notes"],
            "start": {"dateTime": ev["start"], "timeZone": "UTC"},
            "end": {"dateTime": ev["end"], "timeZone": "UTC"},
            "extendedProperties": {"private": {PROP: ev["id"]}},
        }

    @staticmethod
    def _differs(existing: dict, ev: dict) -> bool:
        def t(x: Any) -> datetime | None:
            return _utc((x or {}).get("dateTime", "")) if isinstance(x, dict) else None

        return (
            (existing.get("summary") or "") != ev["title"]
            or (existing.get("location") or "") != ev["location"]
            or (existing.get("description") or "") != ev["notes"]
            or t(existing.get("start")) != _utc(ev["start"])
            or t(existing.get("end")) != _utc(ev["end"])
        )

    async def _sync_service_account(self, events: list[dict]) -> dict:
        cal = self.s.gcal_calendar_id
        base = f"{CAL_API}/calendars/{quote(cal, safe='')}/events"
        now = datetime.now(timezone.utc)
        lo = min([now - timedelta(days=366)] + [_utc(e["start"]) for e in events])
        hi = max([now + timedelta(days=731)] + [_utc(e["end"]) for e in events])
        counts = {"created": 0, "updated": 0, "deleted": 0, "unchanged": 0}
        async with self._client() as c:
            tok = await self._access_token(c)
            auth = {"Authorization": f"Bearer {tok}"}

            async def call(method: str, url: str, **kw) -> httpx.Response:
                r = await c.request(method, url, headers=auth, **kw)
                if r.status_code in (404, 410) and method == "DELETE":
                    return r
                if r.status_code >= 400:
                    raise GcalError(502, "gcal_api_failed", f"Google Calendar API returned HTTP {r.status_code}")
                return r

            existing: dict[str, list[dict]] = {}
            page: str | None = None
            while True:
                params = {
                    "timeMin": format_iso_datetime(lo), "timeMax": format_iso_datetime(hi),
                    "singleEvents": "false", "maxResults": "2500", "showDeleted": "false",
                }
                if page:
                    params["pageToken"] = page
                data = (await call("GET", base, params=params)).json()
                for item in data.get("items") or []:
                    mid = ((item.get("extendedProperties") or {}).get("private") or {}).get(PROP)
                    if mid and item.get("status") != "cancelled":
                        existing.setdefault(mid, []).append(item)
                page = data.get("nextPageToken")
                if not page:
                    break

            wanted = {e["id"]: e for e in events}
            for mid, items in existing.items():
                keep = items[0]
                for dup in items[1:] if mid in wanted else items:
                    await call("DELETE", f"{base}/{dup['id']}")
                    counts["deleted"] += 1
                if mid in wanted:
                    ev = wanted[mid]
                    if self._differs(keep, ev):
                        await call("PATCH", f"{base}/{keep['id']}", json=self._body(ev))
                        counts["updated"] += 1
                    else:
                        counts["unchanged"] += 1
            for mid, ev in wanted.items():
                if mid not in existing:
                    await call("POST", base, json=self._body(ev))
                    counts["created"] += 1
        return counts
