"""AI natural-language supervision manager, SSRF-safe .ical fetcher, and Google Calendar .ics feed.

* `POST /v1/schedule/apply-natural` (`ScheduleAssistant.apply_natural`):
  Fast-lane (`agy` `gemini-4-hydrogen-low` + `--json-schema`, `auto` fallback to `claude`)
  parser for natural-language supervision additions, swaps, reschedules, and cancellations.
* `POST /v1/schedule/fetch-ical` (`fetch_ical_url`):
  HTTPS-only, SSRF-protected `.ical` URL fetcher (`httpx`, 20 s timeout, 5 MB cap).
* `PUT /v1/calendar/supervisions`, `GET /v1/calendar/supervisions-feed-info`,
  `GET /v1/calendar/supervisions.ics?token=...` (`SupervisionsStore`):
  Persists the user's supervision events and serves a valid RFC 5545 `.ics` feed with
  stable UIDs and incrementing `SEQUENCE` numbers for Google Calendar auto-sync.
"""

from __future__ import annotations

import asyncio
import hashlib
import ipaddress
import logging
import re
import secrets
import socket
import tempfile
import threading
import time
import urllib.parse
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Callable
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

import httpx

from .claude.jobs import RunFailed, run_claude
from .claude.runner import RunRequest, RunnerRouter
from .config import Settings
from .util import atomic_write_bytes, atomic_write_json, now_iso, parse_json_payload, read_json

log = logging.getLogger("mathsmaster.schedule")

MAX_ICAL_BYTES = 5 * 1024 * 1024
ICAL_TIMEOUT_S = 20.0
MAX_ICAL_REDIRECTS = 5
MAX_SUPERVISIONS = 2000
CALENDAR_TOKEN_PREFIX = "cal_"

VALID_OPS = ("add", "update", "delete")

APPLY_NATURAL_SCHEMA = {
    "type": "object",
    "properties": {
        "summary": {"type": "string"},
        "operations": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "op": {"type": "string", "enum": ["add", "update", "delete"]},
                    "eventId": {"type": ["string", "null"]},
                    "title": {"type": "string"},
                    "courseId": {"type": ["string", "null"]},
                    "start": {"type": "string"},
                    "end": {"type": "string"},
                    "location": {"type": ["string", "null"]},
                    "notes": {"type": ["string", "null"]},
                    "handInDeadline": {"type": ["string", "null"]},
                },
                "required": ["op", "title", "start", "end"],
            },
        },
    },
    "required": ["summary", "operations"],
}


class ScheduleError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


# ----------------------------------------------------------------------------- time helpers

def _resolve_tz(tz_name: str | None) -> tuple[str, Any]:
    name = (tz_name or "Europe/London").strip() or "Europe/London"
    try:
        return name, ZoneInfo(name)
    except (ZoneInfoNotFoundError, KeyError, ValueError):
        return "UTC", timezone.utc


def parse_iso_datetime(raw: str, default_tz: Any = timezone.utc) -> datetime | None:
    if not isinstance(raw, str) or not raw.strip():
        return None
    text = raw.strip()
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=default_tz)
    return dt


def format_iso_datetime(dt: datetime) -> str:
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    if dt.utcoffset() == timedelta(0):
        return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return dt.isoformat(timespec="seconds")


def format_ics_utc(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


# ----------------------------------------------------------------------------- AI natural-language manager

def apply_natural_prompt(
    *,
    instruction: str,
    now_dt: datetime,
    tz_name: str,
    tz_obj: Any,
    courses: list[dict],
    existing_supervisions: list[dict],
) -> str:
    local_now = now_dt.astimezone(tz_obj)
    calendar_ref = "\n".join(
        f"  - {(local_now + timedelta(days=offset)).strftime('%A %Y-%m-%d')}"
        + (" (TODAY)" if offset == 0 else " (TOMORROW)" if offset == 1 else "")
        for offset in range(15)
    )

    if courses:
        course_lines = "\n".join(
            f"- id={str(c.get('id') or '').strip()} | name={str(c.get('name') or '').strip()}"
            for c in courses[:100]
            if c.get("id") and c.get("name")
        )
    else:
        course_lines = "(none provided)"

    if existing_supervisions:
        supo_lines = []
        for s in existing_supervisions[:200]:
            sid = str(s.get("id") or "").strip()
            title = str(s.get("title") or "").strip()
            cid = str(s.get("courseId") or "").strip() or "null"
            start = str(s.get("start") or "").strip()
            end = str(s.get("end") or "").strip()
            loc = str(s.get("location") or "").strip() or "null"
            notes = str(s.get("notes") or "").strip()
            dt_start = parse_iso_datetime(start, tz_obj)
            day_hint = f" [{dt_start.astimezone(tz_obj).strftime('%a %d %b %H:%M')}]" if dt_start else ""
            extra = f" | notes={notes[:200]}" if notes else ""
            hand_in = str(s.get("handInDeadline") or "").strip()
            if hand_in:
                dt_hi = parse_iso_datetime(hand_in, tz_obj)
                hi_hint = f" [{dt_hi.astimezone(tz_obj).strftime('%a %d %b %H:%M')}]" if dt_hi else ""
                extra += f" | handInDeadline={hand_in}{hi_hint}"
            supo_lines.append(
                f"- eventId={sid} | title={title} | courseId={cid} | start={start}{day_hint} | end={end} | location={loc}{extra}"
            )
        existing_block = "\n".join(supo_lines)
    else:
        existing_block = "(no existing supervisions)"

    return "\n\n".join(
        [
            "# Task: translate natural-language supervision schedule instruction into structured operations",
            (
                "You are a scheduling assistant for a Cambridge mathematics student managing ONLY their "
                "supervisions (often called 'supo' / 'supos'). Translate the user's instruction into "
                "exact add / update / delete operations."
            ),
            (
                f"Current local time ({tz_name}): {local_now.isoformat(timespec='seconds')} "
                f"({local_now.strftime('%A, %d %B %Y %H:%M')})\n"
                f"Reference dates (next 14 days in {tz_name}):\n{calendar_ref}"
            ),
            f"Courses:\n{course_lines}",
            f"Existing supervisions:\n{existing_block}",
            f"User instruction:\n{instruction.strip()}",
            (
                "STRICT RULES:\n"
                "1. Every operation has `op`: `\"add\"`, `\"update\"`, or `\"delete\"`.\n"
                "2. For `\"update\"` and `\"delete\"`, you MUST copy `eventId` VERBATIM from Existing supervisions above. Never invent an `eventId`.\n"
                "3. For `\"add\"`, set `eventId` to `null` (or omit it). Default supervision duration to 1 hour if no end time or duration is given.\n"
                "4. For a swap between two existing supervisions, emit TWO `\"update\"` operations exchanging their `start`/`end` times (and preserving their `title`, `courseId`, and `location` unless the instruction changes them).\n"
                "5. Resolve relative days ('Tuesday 2pm', 'tomorrow 11am', 'next Thursday 4pm') using the Reference dates table above in the user's timezone (`"
                + tz_name
                + "`), and output `start` and `end` as full ISO 8601 strings with explicit timezone offset or `Z`.\n"
                "6. Match `courseId` verbatim to one of the Courses above whenever a course matches, else `null`.\n"
                "7. Write a concise, clear one-sentence `summary` describing the changes.\n"
                "8. HAND-IN DEADLINES: a supervision may have a linked work hand-in deadline (`handInDeadline`, a full ISO 8601 "
                "string, `null` if none). When the instruction mentions a hand-in / deadline / due time "
                "('Add Analysis supo Thursday 2pm, hand-in Tuesday 5pm'), set BOTH `start`/`end` (the supervision) AND "
                "`handInDeadline` (Tuesday 5pm) on the same `\"add\"` operation. For 'Move my Algebra hand-in to "
                "Wednesday 4pm', emit ONE `\"update\"` for the matching existing supervision (copy its `eventId`, "
                "`title`, `start`, `end` unchanged) with the new `handInDeadline` only. Never move the supervision "
                "itself when only the hand-in changes, and never move the hand-in when only the supervision moves. "
                "If the instruction says to remove/clear a hand-in, `\"update\"` with `handInDeadline: \"\"` (empty string). "
                "Otherwise copy `handInDeadline` from Existing supervisions (or use `null` when there is none). "
                "The hand-in is normally BEFORE the supervision; resolve it relative to the same Reference dates, "
                "in the user's timezone, with an explicit offset or `Z`. Do NOT create a separate supervision for a hand-in.\n"
                "9. Do not call any tools. Return ONLY valid JSON matching the schema:\n"
                '{"summary": "...", "operations": [{"op": "add|update|delete", "eventId": "...|null", "title": "...", "courseId": "...|null", "start": "ISO8601", "end": "ISO8601", "location": "...|null", "notes": "...|null", "handInDeadline": "ISO8601|null"}]}'
            ),
        ]
    )


class ScheduleAssistant:
    """Fast-lane natural-language supervision manager."""

    def __init__(self, settings: Settings, router: RunnerRouter):
        self.settings = settings
        self.router = router
        self._sem = asyncio.Semaphore(settings.fast_concurrency)

    async def apply_natural(
        self,
        *,
        instruction: str,
        now_iso_str: str | None = None,
        timezone_name: str = "Europe/London",
        courses: list[dict] | None = None,
        existing_supervisions: list[dict] | None = None,
    ) -> dict:
        if not instruction or not instruction.strip():
            raise ScheduleError(400, "bad_request", "instruction must not be empty")

        tz_name, tz_obj = _resolve_tz(timezone_name)
        if now_iso_str and now_iso_str.strip():
            now_dt = parse_iso_datetime(now_iso_str, tz_obj)
            if now_dt is None:
                raise ScheduleError(400, "bad_timestamp", "nowISO must be a valid ISO 8601 timestamp")
        else:
            now_dt = datetime.now(timezone.utc)

        courses_list = courses or []
        existing_list = existing_supervisions or []

        lane = self.router.resolve("fast")
        if not self.router.available_for("fast"):
            raise ScheduleError(503, "ai_unavailable", f"AI runner ({lane.provider}) is not available on this server")

        started = time.monotonic()
        prompt = apply_natural_prompt(
            instruction=instruction,
            now_dt=now_dt,
            tz_name=tz_name,
            tz_obj=tz_obj,
            courses=courses_list,
            existing_supervisions=existing_list,
        )

        async with self._sem:
            with tempfile.TemporaryDirectory(prefix="mm-schedule-") as tmp:
                root = Path(tmp)
                while True:
                    req = RunRequest(
                        prompt=prompt,
                        cwd=root,
                        session_id=str(uuid.uuid4()),
                        resume=False,
                        model=lane.model,
                        tools="",
                        effort=lane.effort,
                        timeout_s=self.settings.study_timeout_s,
                        extra_args=lane.extra_args,
                        no_session_persistence=True,
                        disable_auto_memory=True,
                        json_schema=APPLY_NATURAL_SCHEMA,
                        warm=False,
                    )
                    try:
                        result = await run_claude(lane.runner, req, lambda _ev: None)
                        break
                    except RunFailed as exc:
                        fb = self.router.fallback_for("fast", lane, exc.code)
                        if fb is not None:
                            log.warning(
                                "schedule apply-natural: %s failed (%s); falling back to %s",
                                lane.provider,
                                exc.code,
                                fb.provider,
                            )
                            lane = fb
                            continue
                        status = {
                            "claude_auth": 503,
                            "claude_missing": 503,
                            "claude_limit": 429,
                            "timeout": 504,
                        }.get(exc.code, 502)
                        raise ScheduleError(status, exc.code, exc.message) from exc

        payload = parse_json_payload(result)
        if payload is None:
            raise ScheduleError(502, "bad_output", "AI did not return a valid JSON object")

        raw_ops = payload.get("operations")
        if not isinstance(raw_ops, list):
            raise ScheduleError(502, "bad_output", "AI response missing operations array")

        valid_course_ids = {
            str(c["id"]).strip()
            for c in courses_list
            if isinstance(c, dict) and isinstance(c.get("id"), str) and c["id"].strip()
        }
        existing_by_id = {
            str(s["id"]).strip(): s
            for s in existing_list
            if isinstance(s, dict) and isinstance(s.get("id"), str) and s["id"].strip()
        }

        operations: list[dict] = []
        for item in raw_ops:
            if not isinstance(item, dict):
                continue
            op = str(item.get("op") or "").strip().lower()
            if op not in VALID_OPS:
                continue

            raw_eid = item.get("eventId")
            event_id = str(raw_eid).strip() if isinstance(raw_eid, str) and raw_eid.strip() else None

            existing = None
            if op in ("update", "delete"):
                if not event_id or event_id not in existing_by_id:
                    continue
                existing = existing_by_id[event_id]
            else:
                event_id = None

            title = str(item.get("title") or "").strip()
            if not title and existing is not None:
                title = str(existing.get("title") or "").strip()
            if not title:
                title = "Supervision"

            raw_cid = item.get("courseId")
            course_id = str(raw_cid).strip() if isinstance(raw_cid, str) and raw_cid.strip() else None
            if course_id is None and existing is not None:
                ex_cid = existing.get("courseId")
                course_id = str(ex_cid).strip() if isinstance(ex_cid, str) and ex_cid.strip() else None
            if valid_course_ids and course_id is not None and course_id not in valid_course_ids:
                course_id = None

            raw_start = item.get("start")
            raw_end = item.get("end")
            if not raw_start and existing is not None:
                raw_start = existing.get("start")
            if not raw_end and existing is not None:
                raw_end = existing.get("end")

            start_dt = parse_iso_datetime(str(raw_start or ""), tz_obj)
            if start_dt is None:
                continue
            end_dt = parse_iso_datetime(str(raw_end or ""), tz_obj)
            if end_dt is None or end_dt <= start_dt:
                end_dt = start_dt + timedelta(hours=1)

            raw_loc = item.get("location")
            if isinstance(raw_loc, str) and raw_loc.strip():
                location: str | None = raw_loc.strip()[:300]
            elif op == "delete" and existing is not None and isinstance(existing.get("location"), str) and existing["location"].strip():
                location = existing["location"].strip()[:300]
            else:
                location = None

            raw_notes = item.get("notes")
            if isinstance(raw_notes, str) and raw_notes.strip():
                notes: str | None = raw_notes.strip()[:2000]
            elif op == "delete" and existing is not None and isinstance(existing.get("notes"), str) and existing["notes"].strip():
                notes = existing["notes"].strip()[:2000]
            else:
                notes = None

            hand_in: str | None = None
            raw_hi = item.get("handInDeadline")
            if isinstance(raw_hi, str) and raw_hi.strip():
                hi_dt = parse_iso_datetime(raw_hi, tz_obj)
                if hi_dt is not None:
                    hand_in = format_iso_datetime(hi_dt)
            if hand_in is None and existing is not None and not (isinstance(raw_hi, str) and not raw_hi.strip()):
                # Operations carry the full resulting state: keep the existing deadline unless the AI
                # changed it (an explicit empty string clears it).
                hi_dt = parse_iso_datetime(str(existing.get("handInDeadline") or ""), tz_obj)
                if hi_dt is not None:
                    hand_in = format_iso_datetime(hi_dt)

            operations.append(
                {
                    "op": op,
                    "eventId": event_id,
                    "title": title[:300],
                    "courseId": course_id,
                    "start": format_iso_datetime(start_dt),
                    "end": format_iso_datetime(end_dt),
                    "location": location,
                    "notes": notes,
                    "handInDeadline": hand_in,
                }
            )

        summary = str(payload.get("summary") or "").strip()
        if not summary:
            summary = f"Prepared {len(operations)} supervision update(s)."

        return {
            "provider": lane.provider,
            "model": lane.model,
            "durationMs": int((time.monotonic() - started) * 1000),
            "summary": summary[:1000],
            "operations": operations,
        }


# ----------------------------------------------------------------------------- SSRF-safe .ical URL fetcher

def _is_public_ip(raw_ip: str) -> bool:
    try:
        ip = ipaddress.ip_address(raw_ip)
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    if (
        ip.is_private
        or ip.is_loopback
        or ip.is_link_local
        or ip.is_multicast
        or ip.is_reserved
        or ip.is_unspecified
    ):
        return False
    return bool(ip.is_global)


def validate_public_https_url(
    raw_url: str,
    *,
    resolver: Callable[..., list[Any]] | None = None,
) -> str:
    """Validate that `raw_url` is https:// and resolves ONLY to globally routable public IPs."""
    if not isinstance(raw_url, str) or not raw_url.strip():
        raise ScheduleError(400, "bad_url", "url must not be empty")
    url = raw_url.strip()
    if len(url) > 2048:
        raise ScheduleError(400, "bad_url", "url is too long")
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme.lower() != "https":
        raise ScheduleError(400, "bad_url", "only https:// URLs are allowed")
    if parsed.username or parsed.password:
        raise ScheduleError(400, "bad_url", "credentials in URL are not allowed")
    host = (parsed.hostname or "").strip().lower()
    if not host:
        raise ScheduleError(400, "bad_url", "url must include a hostname")
    if host == "localhost" or host.endswith(".localhost") or host.endswith(".local"):
        raise ScheduleError(400, "blocked_url", "private or loopback hostnames are not allowed")
    try:
        port = parsed.port or 443
    except ValueError as exc:
        raise ScheduleError(400, "bad_url", "invalid port in URL") from exc
    if port < 1 or port > 65535:
        raise ScheduleError(400, "bad_url", "invalid port in URL")

    # Direct IP literal check first.
    try:
        ipaddress.ip_address(host)
        is_literal = True
    except ValueError:
        is_literal = False

    if is_literal:
        if not _is_public_ip(host):
            raise ScheduleError(400, "blocked_url", "private, loopback, or non-public IP addresses are blocked")
        return url

    getaddrinfo = resolver or socket.getaddrinfo
    try:
        infos = getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except OSError as exc:
        raise ScheduleError(502, "fetch_failed", f"could not resolve host {host!r}") from exc

    resolved_ips: list[str] = []
    for info in infos:
        sockaddr = info[4]
        if sockaddr:
            resolved_ips.append(str(sockaddr[0]))
    if not resolved_ips:
        raise ScheduleError(502, "fetch_failed", f"host {host!r} resolved to no addresses")
    for ip_str in resolved_ips:
        if not _is_public_ip(ip_str):
            raise ScheduleError(400, "blocked_url", "private, loopback, or non-public IP addresses are blocked")
    return url


async def fetch_ical_url(
    url: str,
    *,
    resolver: Callable[..., list[Any]] | None = None,
    http_client_factory: Callable[[], httpx.AsyncClient] | None = None,
) -> dict:
    current = await asyncio.to_thread(validate_public_https_url, url, resolver=resolver)

    def _make_client() -> httpx.AsyncClient:
        if http_client_factory is not None:
            return http_client_factory()
        return httpx.AsyncClient(
            timeout=httpx.Timeout(ICAL_TIMEOUT_S),
            follow_redirects=False,
            headers={"User-Agent": "MathsMasterServer/0.16 (iCalendar fetcher)"},
        )

    try:
        async with _make_client() as client:
            for hop in range(MAX_ICAL_REDIRECTS + 1):
                async with client.stream("GET", current) as resp:
                    if resp.status_code in (301, 302, 303, 307, 308):
                        location = resp.headers.get("location")
                        if not location:
                            raise ScheduleError(502, "fetch_failed", f"redirect ({resp.status_code}) missing Location header")
                        if hop >= MAX_ICAL_REDIRECTS:
                            raise ScheduleError(502, "fetch_failed", "too many redirects while fetching calendar")
                        next_url = urllib.parse.urljoin(current, location)
                        current = await asyncio.to_thread(validate_public_https_url, next_url, resolver=resolver)
                        continue

                    if resp.status_code < 200 or resp.status_code >= 300:
                        raise ScheduleError(502, "fetch_failed", f"calendar server returned HTTP {resp.status_code}")

                    cl = resp.headers.get("content-length")
                    if cl:
                        try:
                            if int(cl) > MAX_ICAL_BYTES:
                                raise ScheduleError(413, "too_large", "calendar feed exceeds 5 MB limit")
                        except ValueError:
                            pass

                    buf = bytearray()
                    async for chunk in resp.aiter_bytes(65536):
                        buf.extend(chunk)
                        if len(buf) > MAX_ICAL_BYTES:
                            raise ScheduleError(413, "too_large", "calendar feed exceeds 5 MB limit")

                    raw = bytes(buf)
                    if not raw.strip():
                        raise ScheduleError(502, "fetch_failed", "calendar server returned an empty body")
                    try:
                        text = raw.decode("utf-8-sig")
                    except UnicodeDecodeError:
                        text = raw.decode("latin-1")
                    return {"ical": text, "bytes": len(raw)}
    except ScheduleError:
        raise
    except httpx.TimeoutException as exc:
        raise ScheduleError(504, "timeout", f"timed out fetching calendar after {int(ICAL_TIMEOUT_S)}s") from exc
    except httpx.HTTPError as exc:
        raise ScheduleError(502, "fetch_failed", f"failed to fetch calendar: {exc}") from exc

    raise ScheduleError(502, "fetch_failed", "failed to fetch calendar")


# ----------------------------------------------------------------------------- RFC 5545 .ics renderer & store

_UID_SAFE = re.compile(r"[^A-Za-z0-9._-]+")


def _ics_uid(event_id: str) -> str:
    cleaned = _UID_SAFE.sub("-", event_id.strip()).strip("-")
    if not cleaned or len(cleaned) > 120:
        cleaned = hashlib.sha256(event_id.encode("utf-8")).hexdigest()[:32]
    return f"{cleaned}@supervisions.mathsmaster.local"


def escape_ics_text(text: str) -> str:
    s = text.replace("\\", "\\\\")
    s = s.replace("\r\n", "\n").replace("\r", "\n")
    s = s.replace(";", r"\;").replace(",", r"\,")
    s = s.replace("\n", r"\n")
    return s


def fold_ics_line(line: str, max_octets: int = 75) -> str:
    """Fold a single RFC 5545 content line at `max_octets` UTF-8 bytes without splitting characters."""
    if len(line.encode("utf-8")) <= max_octets:
        return line
    out: list[str] = []
    cur: list[str] = []
    cur_bytes = 0
    limit = max_octets
    for ch in line:
        ch_bytes = len(ch.encode("utf-8"))
        if cur and cur_bytes + ch_bytes > limit:
            out.append("".join(cur))
            cur = [ch]
            cur_bytes = ch_bytes
            limit = max_octets - 1  # account for leading space on continuation lines
        else:
            cur.append(ch)
            cur_bytes += ch_bytes
    if cur:
        out.append("".join(cur))
    return "\r\n ".join(out)


HANDIN_SUFFIX = "-handin"
HANDIN_DURATION = timedelta(minutes=15)
CAL_TZ_NAME = "Europe/London"


def parse_hand_in(raw: Any) -> datetime | None:
    """A supervision's optional `handInDeadline` as an aware datetime (None if unset/invalid)."""
    return parse_iso_datetime(raw) if isinstance(raw, str) and raw.strip() else None


def hand_in_line(deadline: datetime) -> str:
    """e.g. `Hand-in deadline: Tue 15 Dec 17:00` (UK local time)."""
    return "Hand-in deadline: " + deadline.astimezone(ZoneInfo(CAL_TZ_NAME)).strftime("%a %d %b %H:%M")


def supervision_description(notes: Any, deadline: datetime | None) -> str:
    """Event description: the notes plus the hand-in deadline line, if any."""
    parts = [str(notes or "").strip()]
    if deadline is not None:
        parts.append(hand_in_line(deadline))
    return "\n".join(p for p in parts if p)


def hand_in_event(ev: dict, deadline: datetime) -> dict:
    """The linked 15-minute `Hand-in: <title>` event, keyed `<id>-handin`."""
    title = str(ev.get("title") or "Supervision").strip() or "Supervision"
    out = {
        **ev,
        "id": f"{ev.get('id')}{HANDIN_SUFFIX}",
        "title": f"Hand-in: {title}",
        "start": format_iso_datetime(deadline),
        "end": format_iso_datetime(deadline + HANDIN_DURATION),
        "location": None,
        "notes": f"Hand-in for supervision: {title}",
    }
    out.pop("handInDeadline", None)
    return out


def render_supervisions_ics(events: list[dict], *, dtstamp_dt: datetime | None = None) -> str:
    stamp = format_ics_utc(dtstamp_dt or datetime.now(timezone.utc))
    lines = [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//MathsMaster//Supervisions//EN",
        "CALSCALE:GREGORIAN",
        "METHOD:PUBLISH",
        "X-WR-CALNAME:MathsMaster Supervisions",
        "X-WR-TIMEZONE:Europe/London",
        "REFRESH-INTERVAL;VALUE=DURATION:PT1H",
        "X-PUBLISHED-TTL:PT1H",
    ]
    expanded: list[dict] = []
    for ev in events:
        deadline = parse_hand_in(ev.get("handInDeadline"))
        if deadline is None:
            expanded.append(ev)
            continue
        expanded.append({**ev, "notes": supervision_description(ev.get("notes"), deadline)})
        expanded.append(hand_in_event(ev, deadline))
    for ev in expanded:
        start_dt = parse_iso_datetime(str(ev.get("start") or ""))
        end_dt = parse_iso_datetime(str(ev.get("end") or ""))
        if start_dt is None:
            continue
        if end_dt is None or end_dt < start_dt:
            end_dt = start_dt + timedelta(hours=1)
        eid = str(ev.get("id") or "")
        title = str(ev.get("title") or "Supervision").strip() or "Supervision"
        seq = max(0, int(ev.get("sequence") or 0))
        ev_stamp = stamp
        if ev.get("updatedAt"):
            parsed_upd = parse_iso_datetime(str(ev["updatedAt"]))
            if parsed_upd is not None:
                ev_stamp = format_ics_utc(parsed_upd)

        lines.append("BEGIN:VEVENT")
        lines.append(f"UID:{_ics_uid(eid)}")
        lines.append(f"DTSTAMP:{ev_stamp}")
        lines.append(f"DTSTART:{format_ics_utc(start_dt)}")
        lines.append(f"DTEND:{format_ics_utc(end_dt)}")
        lines.append(f"SEQUENCE:{seq}")
        lines.append("STATUS:CONFIRMED")
        lines.append(f"SUMMARY:{escape_ics_text(title)}")
        loc = str(ev.get("location") or "").strip()
        if loc:
            lines.append(f"LOCATION:{escape_ics_text(loc)}")
        notes = str(ev.get("notes") or "").strip()
        if notes:
            lines.append(f"DESCRIPTION:{escape_ics_text(notes)}")
        lines.append("END:VEVENT")

    lines.append("END:VCALENDAR")
    return "\r\n".join(fold_ics_line(line) for line in lines) + "\r\n"


def _event_fingerprint(ev: dict) -> tuple[str, ...]:
    return (
        str(ev.get("title") or ""),
        str(ev.get("start") or ""),
        str(ev.get("end") or ""),
        str(ev.get("location") or ""),
        str(ev.get("notes") or ""),
        str(ev.get("handInDeadline") or ""),
    )


class SupervisionsStore:
    """Persists supervision events and the secret calendar feed token."""

    def __init__(self, supervisions_path: Path, token_path: Path):
        self.supervisions_path = supervisions_path
        self.token_path = token_path
        self._lock = threading.Lock()

    def _read_token_unlocked(self) -> str | None:
        try:
            tok = self.token_path.read_text("utf-8").strip()
            return tok or None
        except FileNotFoundError:
            return None

    def _ensure_token_unlocked(self) -> str:
        tok = self._read_token_unlocked()
        if tok:
            return tok
        tok = CALENDAR_TOKEN_PREFIX + secrets.token_urlsafe(32)
        atomic_write_bytes(self.token_path, (tok + "\n").encode("utf-8"))
        try:
            self.token_path.chmod(0o600)
        except OSError:
            pass
        return tok

    def _load_state_unlocked(self) -> dict:
        data = read_json(self.supervisions_path, None)
        if not isinstance(data, dict):
            return {"schemaVersion": 1, "updatedAt": None, "sequences": {}, "events": []}
        data.setdefault("schemaVersion", 1)
        data.setdefault("updatedAt", None)
        data.setdefault("sequences", {})
        data.setdefault("events", [])
        return data

    def verify_token(self, token: str | None) -> bool:
        if not token or not isinstance(token, str) or len(token) > 256:
            return False
        with self._lock:
            expected = self._read_token_unlocked()
        if not expected:
            return False
        return secrets.compare_digest(expected, token.strip())

    def feed_info(self) -> dict:
        with self._lock:
            tok = self._ensure_token_unlocked()
            state = self._load_state_unlocked()
            events = state.get("events") or []
            return {
                "feedPath": f"/v1/calendar/supervisions.ics?token={tok}",
                "eventCount": len(events),
                "updatedAt": state.get("updatedAt"),
            }

    def save_events(self, raw_events: list[dict]) -> dict:
        if not isinstance(raw_events, list):
            raise ScheduleError(400, "bad_request", "events must be a list")
        if len(raw_events) > MAX_SUPERVISIONS:
            raise ScheduleError(400, "too_many_events", f"at most {MAX_SUPERVISIONS} supervision events allowed")

        normalized_by_id: dict[str, dict] = {}
        for idx, item in enumerate(raw_events):
            if not isinstance(item, dict):
                raise ScheduleError(400, "bad_event", f"event[{idx}] must be an object")
            eid = str(item.get("id") or "").strip()
            if not eid or len(eid) > 128:
                raise ScheduleError(400, "bad_event", f"event[{idx}] must have a non-empty id (<= 128 chars)")
            title = str(item.get("title") or "").strip()
            if not title:
                raise ScheduleError(400, "bad_event", f"event {eid!r} must have a non-empty title")
            start_dt = parse_iso_datetime(str(item.get("start") or ""))
            if start_dt is None:
                raise ScheduleError(400, "bad_event", f"event {eid!r} has invalid ISO 8601 start timestamp")
            end_dt = parse_iso_datetime(str(item.get("end") or ""))
            if end_dt is None:
                raise ScheduleError(400, "bad_event", f"event {eid!r} has invalid ISO 8601 end timestamp")
            if end_dt < start_dt:
                end_dt = start_dt + timedelta(hours=1)

            cid = item.get("courseId")
            course_id = str(cid).strip()[:128] if isinstance(cid, str) and cid.strip() else None
            loc = item.get("location")
            location = str(loc).strip()[:300] if isinstance(loc, str) and loc.strip() else None
            notes_raw = item.get("notes")
            notes = str(notes_raw).strip()[:2000] if isinstance(notes_raw, str) and notes_raw.strip() else None

            raw_hi = item.get("handInDeadline")
            hand_in_dt = parse_hand_in(raw_hi)
            if isinstance(raw_hi, str) and raw_hi.strip() and hand_in_dt is None:
                raise ScheduleError(400, "bad_event", f"event {eid!r} has invalid ISO 8601 handInDeadline")

            normalized_by_id[eid] = {
                "id": eid,
                "title": title[:300],
                "courseId": course_id,
                "start": format_iso_datetime(start_dt.astimezone(timezone.utc)),
                "end": format_iso_datetime(end_dt.astimezone(timezone.utc)),
                "location": location,
                "notes": notes,
                "handInDeadline": format_iso_datetime(hand_in_dt.astimezone(timezone.utc)) if hand_in_dt else None,
            }

        now = now_iso()
        with self._lock:
            tok = self._ensure_token_unlocked()
            prev = self._load_state_unlocked()
            prev_events = {
                str(e.get("id")): e
                for e in (prev.get("events") or [])
                if isinstance(e, dict) and e.get("id")
            }
            sequences: dict[str, int] = {
                str(k): int(v)
                for k, v in (prev.get("sequences") or {}).items()
                if isinstance(k, str)
            }

            saved_events: list[dict] = []
            for eid, ev in normalized_by_id.items():
                old = prev_events.get(eid)
                if old is not None:
                    old_seq = max(0, int(old.get("sequence") or sequences.get(eid, 0)))
                    if _event_fingerprint(old) == _event_fingerprint(ev):
                        seq = old_seq
                        ev_updated = old.get("updatedAt") or now
                    else:
                        seq = old_seq + 1
                        ev_updated = now
                elif eid in sequences:
                    # Previously deleted event re-added with same UID: bump SEQUENCE so Google Calendar accepts it.
                    seq = max(0, sequences[eid]) + 1
                    ev_updated = now
                else:
                    seq = 0
                    ev_updated = now

                sequences[eid] = seq
                saved_events.append({**ev, "sequence": seq, "updatedAt": ev_updated})

            saved_events.sort(key=lambda e: (e["start"], e["id"]))
            state = {
                "schemaVersion": 1,
                "updatedAt": now,
                "sequences": sequences,
                "events": saved_events,
            }
            atomic_write_json(self.supervisions_path, state)
            return {
                "saved": len(saved_events),
                "eventCount": len(saved_events),
                "feedPath": f"/v1/calendar/supervisions.ics?token={tok}",
                "updatedAt": now,
            }

    def render_ics(self) -> str:
        with self._lock:
            state = self._load_state_unlocked()
            events = list(state.get("events") or [])
        return render_supervisions_ics(events)
