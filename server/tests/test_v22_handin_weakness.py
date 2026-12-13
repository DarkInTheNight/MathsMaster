"""v0.22: supervision hand-in deadlines (apply-natural, PUT/.ics feed, gcal-sync) and selective
flashcard weakness logging."""

from __future__ import annotations

import json

import httpx
import pytest
from fastapi.testclient import TestClient

from conftest import COURSE_ID, make_library
from mathsmaster_server.app import create_app
from mathsmaster_server.auth import TokenStore
from mathsmaster_server.claude import prompts
from mathsmaster_server.claude.runner import FakeRunner, RunEvent
from mathsmaster_server.config import Settings
from test_gcal import FakeCalendar, make, sa_app, keyfile  # noqa: F401  (keyfile is a fixture)
from test_jobs import finished, ok_events, write_out
from test_v16_audio_schedule import _ok_json

TINY_PNG = ("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")

SUPO = {"id": "alg", "title": "Algebra Supervision", "start": "2026-12-17T14:00:00Z",
        "end": "2026-12-17T15:00:00Z", "notes": "Sheet 2", "handInDeadline": "2026-12-15T17:00:00Z"}
PLAIN = {"id": "ana", "title": "Analysis", "start": "2026-12-18T10:00:00Z", "end": "2026-12-18T11:00:00Z"}


def unfold(ics: str) -> str:
    return ics.replace("\r\n ", "")


# ------------------------------------------------------------------ apply-natural

def _natural(tmp_path, payload, existing=None, instruction="x"):
    captured: dict = {}

    def handler(req):
        captured["prompt"], captured["schema"] = req.prompt, req.json_schema
        return _ok_json(payload)

    s = Settings(data_dir=tmp_path / "data")
    _d, tok = TokenStore(s.tokens_path).add("iPad")
    with TestClient(create_app(s, runner=FakeRunner(handler))) as c:
        r = c.post("/v1/schedule/apply-natural", headers={"Authorization": f"Bearer {tok}"}, json={
            "instruction": instruction, "nowISO": "2026-12-11T10:00:00Z", "timezone": "Europe/London",
            "existingSupervisions": existing or []})
    assert r.status_code == 200, r.text
    return r.json(), captured


def test_apply_natural_add_sets_supo_and_hand_in(tmp_path):
    data, cap = _natural(tmp_path, {"summary": "Added", "operations": [{
        "op": "add", "title": "Analysis Supervision", "start": "2026-12-17T14:00:00Z",
        "end": "2026-12-17T15:00:00Z", "handInDeadline": "2026-12-15T17:00:00+00:00"}]},
        instruction="Add Analysis supo Thursday 2pm, hand-in Tuesday 5pm")
    op = data["operations"][0]
    assert op["start"] == "2026-12-17T14:00:00Z" and op["handInDeadline"] == "2026-12-15T17:00:00Z"
    # Prompt + schema teach the model about hand-ins.
    assert "handInDeadline" in cap["prompt"] and "hand-in Tuesday 5pm" in cap["prompt"]
    assert "Move my Algebra hand-in to Wednesday 4pm" in cap["prompt"]
    assert "handInDeadline" in cap["schema"]["properties"]["operations"]["items"]["properties"]


def test_apply_natural_update_hand_in_only_and_existing_deadline_in_prompt(tmp_path):
    data, cap = _natural(tmp_path, {"summary": "Moved", "operations": [{
        "op": "update", "eventId": "alg", "title": "Algebra Supervision", "start": "2026-12-17T14:00:00Z",
        "end": "2026-12-17T15:00:00Z", "handInDeadline": "2026-12-16T16:00:00Z"}]}, existing=[SUPO],
        instruction="Move my Algebra hand-in to Wednesday 4pm")
    assert data["operations"][0]["handInDeadline"] == "2026-12-16T16:00:00Z"
    assert "handInDeadline=2026-12-15T17:00:00Z [Tue 15 Dec 17:00]" in cap["prompt"]


def test_apply_natural_update_keeps_clears_or_drops_invalid_deadline(tmp_path):
    base = {"op": "update", "eventId": "alg", "title": "Algebra Supervision",
            "start": "2026-12-17T15:00:00Z", "end": "2026-12-17T16:00:00Z"}
    data, _ = _natural(tmp_path / "a", {"summary": "s", "operations": [
        {**base},                                    # omitted -> keep existing
        {**base, "handInDeadline": None},            # null -> keep existing
        {**base, "handInDeadline": "not a date"},    # garbage -> keep existing
        {**base, "handInDeadline": ""},              # explicit clear
    ]}, existing=[SUPO])
    got = [o["handInDeadline"] for o in data["operations"]]
    assert got == ["2026-12-15T17:00:00Z"] * 3 + [None]


def test_apply_natural_add_without_hand_in_is_null(tmp_path):
    data, _ = _natural(tmp_path, {"summary": "s", "operations": [{
        "op": "add", "title": "T", "start": "2026-12-17T14:00:00Z", "end": "2026-12-17T15:00:00Z"}]})
    assert data["operations"][0]["handInDeadline"] is None


# ------------------------------------------------------------------ PUT + .ics

def test_feed_hand_in_description_and_linked_event(client, auth):
    r = client.put("/v1/calendar/supervisions", headers=auth, json={"events": [SUPO, PLAIN]})
    assert r.status_code == 200, r.text
    feed = client.get("/v1/calendar/supervisions-feed-info", headers=auth).json()["feedPath"]
    ics = unfold(client.get(feed).text)
    assert ics.count("BEGIN:VEVENT") == 3
    assert "UID:alg@supervisions.mathsmaster.local" in ics
    assert "UID:alg-handin@supervisions.mathsmaster.local" in ics
    assert "UID:ana-handin" not in ics
    assert "DESCRIPTION:Sheet 2\\nHand-in deadline: Tue 15 Dec 17:00" in ics
    assert "SUMMARY:Hand-in: Algebra Supervision" in ics
    assert "DTSTART:20261215T170000Z\r\nDTEND:20261215T171500Z" in ics


def test_feed_hand_in_without_notes_and_clearing_removes_event(client, auth):
    solo = {**SUPO, "notes": None}
    client.put("/v1/calendar/supervisions", headers=auth, json={"events": [solo]})
    feed = client.get("/v1/calendar/supervisions-feed-info", headers=auth).json()["feedPath"]
    assert "DESCRIPTION:Hand-in deadline: Tue 15 Dec 17:00" in unfold(client.get(feed).text)
    # Clear the deadline: the linked event disappears, the supervision's SEQUENCE bumps.
    client.put("/v1/calendar/supervisions", headers=auth, json={"events": [{**solo, "handInDeadline": None}]})
    ics = unfold(client.get(feed).text)
    assert ics.count("BEGIN:VEVENT") == 1 and "handin" not in ics and "Hand-in" not in ics
    assert "SEQUENCE:1" in ics


def test_feed_hand_in_timezone_is_uk_local_and_put_validates(client, auth):
    summer = {**SUPO, "id": "s", "handInDeadline": "2026-07-01T16:00:00Z"}  # BST -> 17:00
    client.put("/v1/calendar/supervisions", headers=auth, json={"events": [summer]})
    feed = client.get("/v1/calendar/supervisions-feed-info", headers=auth).json()["feedPath"]
    assert "Hand-in deadline: Wed 01 Jul 17:00" in unfold(client.get(feed).text)
    bad = client.put("/v1/calendar/supervisions", headers=auth, json={"events": [{**SUPO, "handInDeadline": "soon"}]})
    assert bad.status_code == 400 and bad.json()["error"]["code"] == "bad_event"


def test_put_hand_in_change_bumps_sequence_and_persists(client, auth, settings):
    client.put("/v1/calendar/supervisions", headers=auth, json={"events": [SUPO]})
    client.put("/v1/calendar/supervisions", headers=auth, json={"events": [SUPO]})  # unchanged
    saved = json.loads(settings.supervisions_path.read_text())["events"][0]
    assert saved["handInDeadline"] == "2026-12-15T17:00:00Z" and saved["sequence"] == 0
    client.put("/v1/calendar/supervisions", headers=auth,
               json={"events": [{**SUPO, "handInDeadline": "2026-12-16T12:00:00Z"}]})
    assert json.loads(settings.supervisions_path.read_text())["events"][0]["sequence"] == 1


# ------------------------------------------------------------------ gcal-sync

def test_gcal_apps_script_payload_has_hand_in_event(tmp_path):
    seen = []

    def handler(req):
        seen.append(json.loads(req.content))
        return httpx.Response(200, json={"ok": True, "created": 3})

    app, h, _ = make(tmp_path, httpx.MockTransport(handler),
                     gcal_webhook_url="https://script.google.com/x", gcal_webhook_secret="s")
    with TestClient(app) as c:
        assert c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": [SUPO, PLAIN]}).json()["ok"]
    by_id = {e["id"]: e for e in seen[0]["supervisions"]}
    assert set(by_id) == {"alg", "alg-handin", "ana"}
    assert by_id["alg"]["notes"] == "Sheet 2\nHand-in deadline: Tue 15 Dec 17:00"
    assert by_id["alg"]["handInDeadline"] == "2026-12-15T17:00:00Z"
    hi = by_id["alg-handin"]
    assert hi["title"] == "Hand-in: Algebra Supervision"
    assert (hi["start"], hi["end"]) == ("2026-12-15T17:00:00Z", "2026-12-15T17:15:00Z")


def test_gcal_service_account_creates_updates_and_deletes_hand_in(tmp_path, keyfile):  # noqa: F811
    fake = FakeCalendar()
    app, h, _ = sa_app(tmp_path, keyfile, fake)
    with TestClient(app) as c:
        r1 = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": [SUPO]}).json()
        assert r1["created"] == 2
        ids = {v["extendedProperties"]["private"]["mathsmaster_id"]: v for v in fake.items.values()}
        assert set(ids) == {"alg", "alg-handin"}
        assert ids["alg"]["description"] == "Sheet 2\nHand-in deadline: Tue 15 Dec 17:00"
        assert ids["alg-handin"]["summary"] == "Hand-in: Algebra Supervision"
        assert ids["alg-handin"]["end"]["dateTime"] == "2026-12-15T17:15:00Z"
        # Idempotent
        r2 = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": [SUPO]}).json()
        assert (r2["created"], r2["updated"], r2["deleted"], r2["unchanged"]) == (0, 0, 0, 2)
        # Move the deadline: both the description and the linked event update in place.
        moved = {**SUPO, "handInDeadline": "2026-12-16T16:00:00Z"}
        r3 = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": [moved]}).json()
        assert (r3["created"], r3["updated"], r3["deleted"]) == (0, 2, 0)
        # Clear it: the linked event is deleted, the supervision's description drops the line.
        cleared = {**SUPO, "handInDeadline": None}
        r4 = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": [cleared]}).json()
        assert (r4["created"], r4["updated"], r4["deleted"]) == (0, 1, 1)
        assert [v["extendedProperties"]["private"]["mathsmaster_id"] for v in fake.items.values()] == ["alg"]
        # Deleting the supervision removes everything; with a deadline, both events go.
        c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": [SUPO]})
        r5 = c.post("/v1/calendar/gcal-sync", headers=h, json={"supervisions": []}).json()
        assert r5["deleted"] == 2 and not fake.items


def test_gcal_backup_fallback_passes_hand_in(tmp_path):
    seen = []
    app, h, s = make(tmp_path, httpx.MockTransport(lambda r: (seen.append(json.loads(r.content)),
                                                              httpx.Response(200, json={"ok": True}))[1]),
                     gcal_webhook_url="https://script.google.com/x", gcal_webhook_secret="s")
    s.mirror_dir.mkdir(parents=True, exist_ok=True)
    (s.mirror_dir / "schedule.json").write_text(json.dumps({"events": [{**SUPO, "kind": "supervision"}]}))
    with TestClient(app) as c:
        c.post("/v1/calendar/gcal-sync", headers=h)
    assert {e["id"] for e in seen[0]["supervisions"]} == {"alg", "alg-handin"}


# ------------------------------------------------------------------ selective weakness logging

def test_flashcard_check_prompt_is_selective_but_sheet_prompt_is_thorough(client, auth, settings, fake_runner):
    make_library(settings.mirror_dir)
    prompts_seen = {}

    def handler(req):
        prompts_seen[len(prompts_seen)] = req.prompt
        write_out(req, {"verdict": "minor_issues", "summary": "ok", "html": "fine", "issues": [],
                        "detectedWeaknesses": [
                            {"category": f"c{i}", "concept": f"k{i}", "summary": f"s{i}"} for i in range(4)]})
        return ok_events(req)

    fake_runner.handler = handler
    att = [{"name": "attempt.png", "mediaType": "image/png", "data": TINY_PNG}]
    card_job = client.post("/v1/jobs", headers=auth, json={
        "kind": "check_attempt", "courseId": COURSE_ID, "params": {"cardId": "card-1"}, "attachments": att}).json()
    sheet_job = client.post("/v1/jobs", headers=auth, json={
        "kind": "check_attempt", "courseId": COURSE_ID,
        "params": {"filename": "LA ES1.pdf", "questionNumber": 1}, "attachments": att}).json()
    card = finished(client, auth, card_job["id"])
    sheet = finished(client, auth, sheet_job["id"])
    card_prompt, sheet_prompt = prompts_seen[0], prompts_seen[1]

    assert "PRACTICAL and SELECTIVE" in card_prompt
    assert "shorthand" in card_prompt and "DO NOT log minor omissions" in card_prompt
    assert "major conceptual error" in card_prompt and "`[]` for minor slips" in card_prompt
    assert "belongs to example sheets and exam practice" in card_prompt
    assert "PRACTICAL and SELECTIVE" not in sheet_prompt and "0–5 concise weakness entries" in sheet_prompt

    # Server-side cap: at most 2 for a flashcard, sheets keep the full list.
    assert len(card["result"]["detectedWeaknesses"]) == prompts.FLASHCARD_MAX_WEAKNESSES == 2
    assert len(sheet["result"]["detectedWeaknesses"]) == 4


def test_flashcard_check_attempt_empty_weaknesses_pass_through(client, auth, settings, fake_runner):
    make_library(settings.mirror_dir)
    fake_runner.handler = lambda req: (write_out(req, {"verdict": "correct", "summary": "ok", "html": "fine",
                                                       "issues": [], "detectedWeaknesses": []}), ok_events(req))[1]
    job = client.post("/v1/jobs", headers=auth, json={
        "kind": "check_attempt", "courseId": COURSE_ID, "params": {"cardId": "card-1"},
        "attachments": [{"name": "a.png", "mediaType": "image/png", "data": TINY_PNG}]}).json()
    assert finished(client, auth, job["id"])["result"]["detectedWeaknesses"] == []


def test_is_flashcard_check_classification():
    assert prompts.is_flashcard_check({"cardId": "c"}) and prompts.is_flashcard_check({"card": {"front": "f"}})
    assert not prompts.is_flashcard_check({"filename": "s.pdf"})
    assert not prompts.is_flashcard_check({"cardId": "c", "sheetHash": "abc"})
    assert not prompts.is_flashcard_check({"questionText": "Prove…"})


def test_thread_check_attempt_prompt_is_not_nitpicky(client, auth, settings, fake_runner):
    make_library(settings.mirror_dir)
    seen = []
    fake_runner.handler = lambda req: (seen.append(req.prompt), [
        RunEvent("session", {"sessionId": req.session_id}),
        RunEvent("result", {"text": "Looks fine", "isError": False, "sessionId": req.session_id})])[1]
    with client.stream("POST", "/v1/threads/card-1", headers=auth, json={
            "courseId": COURSE_ID, "cardId": "card-1", "intent": "check_attempt", "message": "Check",
            "attachments": [{"name": "a.png", "mediaType": "image/png", "data": TINY_PNG}]}) as resp:
        list(resp.iter_lines())
    assert "Be practical, not nit-picky" in seen[-1] and "shorthand" in seen[-1]
    assert "Never present a minor slip as a weakness" in seen[-1]


def test_coaching_review_prompt_keeps_thorough_logging_without_typos():
    from mathsmaster_server.coaching import evaluate_practice_prompt

    p = evaluate_practice_prompt(course_name="Analysis", question_markdown="Q", target_weakness_ids=[],
                                 hidden_trap_note="", attempt_file=None, attempt_text="x")
    assert "thorough mistake logging belongs" in p and "not pure typos" in p
