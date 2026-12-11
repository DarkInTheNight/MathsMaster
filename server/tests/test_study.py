"""Tests for POST /v1/cards/gather-topic, POST /v1/sheets/theory-cards, and GET /v1/status aiStudy."""

from __future__ import annotations

import base64
import json
from pathlib import Path

from fastapi.testclient import TestClient

from conftest import FAKE_CLAUDE
from mathsmaster_server.app import create_app
from mathsmaster_server.claude.runner import RunEvent
from mathsmaster_server.config import Settings

FAKE_AGY = Path(__file__).parent / "fake_agy.py"
TINY_JPG = base64.b64encode(b"\xff\xd8\xff\xe0fake-jpeg-bytes").decode()
TINY_PNG = base64.b64encode(b"\x89PNG\r\n\x1a\nfake-png-bytes").decode()

SAMPLE_CARDS = [
    {"id": "c-1", "courseId": "course-mc", "front": "<b>Definition</b> of hitting time \\(H^A\\)", "tags": ["hitting-times"]},
    {"id": "c-2", "courseId": "course-mc", "front": "Theorem: hitting probabilities are minimal non-negative solution", "tags": ["hitting-times", "theorem"]},
    {"id": "c-3", "courseId": "course-la", "front": "Definition of eigenvalue", "tags": ["spectra"]},
]


def test_status_advertises_ai_study(client, auth):
    st = client.get("/v1/status", headers=auth).json()
    assert st["aiStudy"] is True
    assert st["solutionsCache"] is True
    assert st["socraticHints"] is True


def test_gather_topic_endpoint_with_fake_runner(client, auth, fake_runner):
    seen = {}

    def handler(req):
        seen["tools"] = req.tools
        seen["schema"] = req.json_schema
        seen["prompt"] = req.prompt
        return [RunEvent("result", {
            "text": "{}",
            "isError": False,
            "structuredOutput": {
                "cardIds": ["c-2", "c-1", "c-2", "invented-uuid"],
                "summary": "Found 2 cards covering Markov chain hitting times.",
                "missingConcepts": ["Absorption probabilities", "absorption probabilities", "Expected hitting times"],
            },
        })]

    fake_runner.handler = handler
    r = client.post(
        "/v1/cards/gather-topic",
        json={"topic": "Markov chains hitting times", "courseName": "Markov Chains", "cards": SAMPLE_CARDS},
        headers=auth,
    )
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["provider"] == "fake"
    assert body["model"] == "claude-sonnet-5-5"
    assert isinstance(body["durationMs"], int)
    # Deduplicated, order preserved, hallucinated UUID filtered out.
    assert body["cardIds"] == ["c-2", "c-1"]
    assert "hitting times" in body["summary"]
    assert body["missingConcepts"] == ["Absorption probabilities", "Expected hitting times"]
    assert seen["tools"] == ""
    assert seen["schema"] is not None
    assert "Markov Chains" in seen["prompt"] and "c-1" in seen["prompt"]


def test_gather_topic_parses_json_text_fallback_and_empty_cards(client, auth, fake_runner):
    def handler(req):
        payload = {"cardIds": ["c-1"], "summary": "No matching cards yet.", "missingConcepts": ["Hitting times"]}
        return [RunEvent("result", {"text": "```json\n" + json.dumps(payload) + "\n```", "isError": False})]

    fake_runner.handler = handler
    r = client.post("/v1/cards/gather-topic", json={"topic": "Hitting times", "cards": []}, headers=auth)
    assert r.status_code == 200, r.text
    body = r.json()
    # Since cards was empty, c-1 is filtered out safely.
    assert body["cardIds"] == []
    assert body["missingConcepts"] == ["Hitting times"]


def test_gather_topic_validation_and_auth(client, auth):
    assert client.post("/v1/cards/gather-topic", json={"topic": "Groups", "cards": []}).status_code == 401
    r = client.post("/v1/cards/gather-topic", json={"topic": "   ", "cards": []}, headers=auth)
    assert r.status_code == 400 and r.json()["error"]["code"] == "empty_topic"
    too_many = [{"id": f"c-{i}", "front": f"Card {i}"} for i in range(1001)]
    assert client.post("/v1/cards/gather-topic", json={"topic": "Groups", "cards": too_many}, headers=auth).status_code == 422


def test_sheet_theory_cards_with_images_and_text_only(client, auth, fake_runner):
    seen = {}

    def handler(req):
        seen["files"] = sorted(p.name for p in Path(req.cwd).glob("page-*"))
        seen["tools"] = req.tools
        seen["prompt"] = req.prompt
        return [RunEvent("result", {
            "text": "{}",
            "isError": False,
            "structuredOutput": {
                "cardIds": ["c-3", "bogus-id"],
                "summary": "Key theory needed: eigenvalues and rank-nullity.",
                "missingConcepts": ["Rank-nullity theorem"],
            },
        })]

    fake_runner.handler = handler
    r = client.post(
        "/v1/sheets/theory-cards",
        json={
            "filename": "V+M ES1.pdf",
            "questionNumber": 4,
            "pages": [
                {"pageIndex": 0, "mediaType": "image/jpeg", "data": TINY_JPG},
                {"pageIndex": 1, "mediaType": "image/png", "data": TINY_PNG},
            ],
            "cards": SAMPLE_CARDS,
        },
        headers=auth,
    )
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["cardIds"] == ["c-3"]
    assert body["missingConcepts"] == ["Rank-nullity theorem"]
    assert seen["files"] == ["page-00.jpg", "page-01.png"]
    assert seen["tools"] == "Read"
    assert "V+M ES1.pdf" in seen["prompt"] and "question 4" in seen["prompt"]

    # Text-only request (no pages) works and disables file tools.
    r2 = client.post(
        "/v1/sheets/theory-cards",
        json={
            "filename": "V+M ES1.pdf",
            "questionText": "Prove that every linear map on a finite-dimensional space satisfies rank + nullity = dim V.",
            "cards": SAMPLE_CARDS,
        },
        headers=auth,
    )
    assert r2.status_code == 200, r2.text
    assert seen["files"] == [] and seen["tools"] == ""


def test_sheet_theory_cards_validation_and_auth(client, auth):
    page = lambda idx=0, mt="image/jpeg", data=TINY_JPG: {"pageIndex": idx, "mediaType": mt, "data": data}
    assert client.post("/v1/sheets/theory-cards", json={"filename": "a.pdf", "pages": [page()], "cards": []}).status_code == 401
    # Neither pages nor questionText -> 400 empty_question
    r = client.post("/v1/sheets/theory-cards", json={"filename": "a.pdf", "pages": [], "cards": []}, headers=auth)
    assert r.status_code == 400 and r.json()["error"]["code"] == "empty_question"
    # > 8 pages -> 422
    r = client.post("/v1/sheets/theory-cards", json={"filename": "a.pdf", "pages": [page(i) for i in range(9)], "cards": []}, headers=auth)
    assert r.status_code == 422
    # Duplicate pageIndex -> 400
    r = client.post("/v1/sheets/theory-cards", json={"filename": "a.pdf", "pages": [page(0), page(0)], "cards": []}, headers=auth)
    assert r.status_code == 400 and r.json()["error"]["code"] == "duplicate_page"
    # Unsupported mediaType -> 400
    r = client.post("/v1/sheets/theory-cards", json={"filename": "a.pdf", "pages": [page(0, mt="image/gif")], "cards": []}, headers=auth)
    assert r.status_code == 400 and r.json()["error"]["code"] == "bad_attachment"
    # Invalid base64 -> 400
    r = client.post("/v1/sheets/theory-cards", json={"filename": "a.pdf", "pages": [page(0, data="!!!bad!!!")], "cards": []}, headers=auth)
    assert r.status_code == 400 and r.json()["error"]["code"] == "bad_attachment"
    # > 15 MB decoded -> 413
    big = base64.b64encode(b"x" * (8 * 1024 * 1024)).decode()
    r = client.post("/v1/sheets/theory-cards", json={"filename": "a.pdf", "pages": [page(0, data=big), page(1, data=big)], "cards": []}, headers=auth)
    assert r.status_code == 413 and r.json()["error"]["code"] == "too_large"


def test_study_endpoints_end_to_end_with_agy_and_runtime_claude_fallback(tmp_path, token, monkeypatch):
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
        agy_cooldown_s=0,
    )
    auth = {"Authorization": f"Bearer {token}"}
    with TestClient(create_app(settings)) as c:
        st = c.get("/v1/status", headers=auth).json()
        assert st["aiStudy"] is True
        assert st["solutionsCache"] is True
        assert st["socraticHints"] is True

        # Primary fast lane: agy (gemini-4-hydrogen-low)
        r1 = c.post(
            "/v1/cards/gather-topic",
            json={"topic": "Markov chains hitting times", "cards": SAMPLE_CARDS},
            headers=auth,
        )
        assert r1.status_code == 200, r1.text
        d1 = r1.json()
        assert d1["provider"] == "agy" and d1["model"] == "gemini-4-hydrogen-low"
        assert d1["cardIds"] == ["c-1", "c-2"]  # hallucinated-id filtered out
        assert d1["missingConcepts"] == ["Absorption probabilities"]

        # Uncached sheet theory-cards runs solve-first on the jobs/reasoning lane (gemini-4-neon-medium).
        r2 = c.post(
            "/v1/sheets/theory-cards",
            json={
                "filename": "V+M ES1.pdf",
                "questionNumber": 1,
                "pages": [{"pageIndex": 0, "mediaType": "image/jpeg", "data": TINY_JPG}],
                "cards": SAMPLE_CARDS,
            },
            headers=auth,
        )
        assert r2.status_code == 200, r2.text
        d2 = r2.json()
        assert d2["provider"] == "agy" and d2["model"] == "gemini-4-neon-medium"
        assert d2["usedCachedSolutions"] is False
        assert d2["cardIds"] == ["c-1"]

        # Once cached solutions.json exists for the sheet, theory-cards switches to fast lane (gemini-4-hydrogen-low)!
        c.app.state.solutions.save(
            sheet_hash="deadbeef12345678",
            filename="V+M ES1.pdf",
            questions=[{
                "questionNumber": 1,
                "solution": "Hidden solution",
                "keyTheorems": ["Rank-nullity theorem"],
                "hints": ["Level 1: Consider ker T."],
            }],
            model="gemini-4-neon-medium",
            provider="agy",
        )
        r2_cached = c.post(
            "/v1/sheets/theory-cards",
            json={
                "filename": "V+M ES1.pdf",
                "questionNumber": 1,
                "cards": SAMPLE_CARDS,
            },
            headers=auth,
        )
        assert r2_cached.status_code == 200, r2_cached.text
        d2c = r2_cached.json()
        assert d2c["provider"] == "agy" and d2c["model"] == "gemini-4-hydrogen-low"
        assert d2c["usedCachedSolutions"] is True
        assert d2c["cardIds"] == ["c-1"]

        # Runtime auto fallback when agy hits quota limit -> transparently served by claude!
        monkeypatch.setenv("FAKE_AGY_MODE", "limit")
        r3 = c.post(
            "/v1/cards/gather-topic",
            json={"topic": "Markov chains hitting times", "cards": SAMPLE_CARDS},
            headers=auth,
        )
        assert r3.status_code == 200, r3.text
        d3 = r3.json()
        assert d3["provider"] == "claude" and d3["model"] == "claude-sonnet-5-5"
        assert d3["cardIds"] == ["c-1"]

        # Uncached sheet falls back from agy neon-medium -> claude opus-5-5.
        r4 = c.post(
            "/v1/sheets/theory-cards",
            json={
                "filename": "Uncached Sheet.pdf",
                "questionText": "Show that dim ker T + dim im T = dim V.",
                "cards": SAMPLE_CARDS,
            },
            headers=auth,
        )
        assert r4.status_code == 200, r4.text
        d4 = r4.json()
        assert d4["provider"] == "claude" and d4["model"] == "claude-opus-5-5"
        assert d4["usedCachedSolutions"] is False
        assert d4["cardIds"] == ["c-1"]
