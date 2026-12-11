"""Tests for Phase 2A: hidden solutions.json cache, prepare_solutions jobs, solve-first theory-cards,
deeply Socratic multi-method POST /v1/sheets/hint, and multi-method check_attempt prompts.
"""

from __future__ import annotations

import base64
import json
from pathlib import Path

from fastapi.testclient import TestClient

from conftest import COURSE_ID, FAKE_CLAUDE, make_library, read_sse, wait_for
from mathsmaster_server.app import create_app
from mathsmaster_server.claude.runner import RunEvent
from mathsmaster_server.config import Settings
from mathsmaster_server.solutions import SolutionsStore, compute_sheet_hash, normalize_prepared_questions
from test_jobs import finished, ok_events, write_out

FAKE_AGY = Path(__file__).parent / "fake_agy.py"
TINY_JPG = base64.b64encode(b"\xff\xd8\xff\xe0fake-jpeg-bytes").decode()
TINY_PNG = base64.b64encode(b"\x89PNG\r\n\x1a\nfake-png-bytes").decode()

SAMPLE_CARDS = [
    {"id": "c-1", "courseId": COURSE_ID, "front": "Rank-nullity theorem", "tags": ["linear-maps"]},
    {"id": "c-2", "courseId": COURSE_ID, "front": "Basis extension theorem", "tags": ["bases"]},
]


# ------------------------------------------------------------------ SolutionsStore unit tests

def test_solutions_store_hides_raw_solution_unless_explicitly_requested(tmp_path):
    store = SolutionsStore(tmp_path / "solutions")
    h = compute_sheet_hash("Linear Algebra ES1.pdf", course_id=COURSE_ID)
    saved = store.save(
        sheet_hash=h,
        filename="Linear Algebra ES1.pdf",
        course_id=COURSE_ID,
        model="gemini-4-neon-medium",
        provider="agy",
        questions=[
            {
                "questionNumber": 2,
                "solution": "SECRET FULL SOLUTION Q2",
                "keyTheorems": ["Cayley-Hamilton", "cayley-hamilton", "Minimal polynomial"],
                "hints": ["Level 1: Check characteristic polynomial.", "Level 2: Factor over C.", "Level 3: Apply to v."],
            },
            {
                "questionNumber": 1,
                "solution": "SECRET FULL SOLUTION Q1",
                "keyTheorems": ["Rank-nullity theorem"],
                "hints": ["Level 1: Look at ker T."],
            },
        ],
    )
    assert [q["questionNumber"] for q in saved["questions"]] == [1, 2]
    assert saved["questions"][0]["isAIReference"] is True
    assert saved["questions"][0]["model"] == "gemini-4-neon-medium"
    assert saved["questions"][0]["generatedAt"]
    # Deduplicated keyTheorems preserving order.
    assert saved["questions"][1]["keyTheorems"] == ["Cayley-Hamilton", "Minimal polynomial"]

    # Lookup by filename (case-insensitive) and courseId works even without explicit hash.
    found, q2 = store.find_question(filename="linear algebra es1.pdf", course_id=COURSE_ID, question_number=2)
    assert found is not None and q2 is not None and q2["questionNumber"] == 2

    # Default public status NEVER leaks raw `solution` or raw `hints`.
    pub = store.public_status(found, include_solution=False)
    assert pub["ready"] is True and pub["questionCount"] == 2
    for q in pub["questions"]:
        assert "solution" not in q
        assert "hints" not in q
        assert q["isAIReference"] is True
        assert q["keyTheorems"]

    # Explicit include_solution=True exposes raw solution & hints.
    pub_full = store.public_status(found, include_solution=True, question_number=1)
    assert len(pub_full["questions"]) == 1
    assert pub_full["questions"][0]["solution"] == "SECRET FULL SOLUTION Q1"
    assert pub_full["questions"][0]["hints"] == ["Level 1: Look at ker T."]


def test_normalize_prepared_questions_skips_invalid_entries():
    out = normalize_prepared_questions(
        [
            {"questionNumber": 0, "solution": "bad num", "keyTheorems": [], "hints": ["h"]},
            {"questionNumber": 1, "solution": "   ", "keyTheorems": [], "hints": ["h"]},
            {"questionNumber": 3, "solution": "Valid proof", "keyTheorems": ["Lemma A"], "hints": ["L1", "L2", "L3", "L4"]},
        ],
        model="gemini-4-neon-medium",
        generated_at="2026-12-11T12:00:00.000Z",
    )
    assert len(out) == 1
    assert out[0]["questionNumber"] == 3
    assert out[0]["hints"] == ["L1", "L2", "L3"]
    assert out[0]["isAIReference"] is True


# ------------------------------------------------------------------ prepare_solutions endpoints & job

def test_prepare_solutions_end_to_end_and_hidden_status(tmp_path, token, monkeypatch):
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
        # Before preparation -> missing
        st0 = c.get("/v1/sheets/solutions-status", params={"filename": "LA ES1.pdf"}, headers=auth)
        assert st0.status_code == 200 and st0.json()["ready"] is False and st0.json()["status"] == "missing"

        # Queue prepare_solutions without needing library.json or guidelines (standalone past paper/sheet!)
        r = c.post(
            "/v1/sheets/prepare-solutions",
            json={
                "filename": "LA ES1.pdf",
                "sheetHash": "aabbccdd11223344",
                "pages": [{"pageIndex": 0, "mediaType": "image/jpeg", "data": TINY_JPG}],
            },
            headers=auth,
        )
        assert r.status_code == 202, r.text
        job_id = r.json()["jobId"]
        assert r.json()["sheetHash"] == "aabbccdd11223344"

        job = finished(c, auth, job_id)
        assert job["status"] == "succeeded", job
        # Job result NEVER leaks raw solution text!
        assert "solution" not in json.dumps(job["result"]).lower() or "solution" not in job["result"]
        assert job["result"]["questionCount"] == 1
        assert job["result"]["model"] == "gemini-4-neon-medium"
        assert job["result"]["provider"] == "agy"

        # Sidecar file exists in hidden solutions/ dir, NOT in mirror manifest!
        sidecar_file = settings.solutions_dir / "aabbccdd11223344.json"
        assert sidecar_file.is_file()
        manifest = c.get("/v1/manifest", headers=auth).json()
        assert not any("aabbccdd11223344" in f["path"] for f in manifest["files"])

        # Default status hides raw solution.
        st1 = c.get("/v1/sheets/solutions-status", params={"sheetHash": "aabbccdd11223344"}, headers=auth).json()
        assert st1["ready"] is True and st1["questionCount"] == 1
        assert "solution" not in st1["questions"][0]
        assert st1["questions"][0]["keyTheorems"] == ["Rank-nullity theorem", "Basis extension theorem"]
        assert st1["questions"][0]["hintCount"] == 3
        assert st1["questions"][0]["isAIReference"] is True

        # Explicit includeSolution=true reveals it.
        st2 = c.get(
            "/v1/sheets/solutions-status",
            params={"sheetHash": "aabbccdd11223344", "includeSolution": "true"},
            headers=auth,
        ).json()
        assert "rank-nullity" in st2["questions"][0]["solution"].lower()
        assert len(st2["questions"][0]["hints"]) == 3

        # Re-posting without force returns 200 cached=True without queuing a duplicate job.
        r_dup = c.post(
            "/v1/sheets/prepare-solutions",
            json={"filename": "LA ES1.pdf", "sheetHash": "aabbccdd11223344", "questionText": "Q1"},
            headers=auth,
        )
        assert r_dup.status_code == 200 and r_dup.json()["cached"] is True and r_dup.json()["jobId"] is None

        # Runtime auto fallback to Claude when agy hits quota limit on force=true!
        monkeypatch.setenv("FAKE_AGY_MODE", "limit")
        r_force = c.post(
            "/v1/sheets/prepare-solutions",
            json={"filename": "LA ES1.pdf", "sheetHash": "aabbccdd11223344", "questionText": "Q1", "force": True},
            headers=auth,
        )
        assert r_force.status_code == 202
        job2 = finished(c, auth, r_force.json()["jobId"])
        assert job2["status"] == "succeeded"
        assert job2["result"]["provider"] == "claude"
        assert job2["result"]["model"] == "claude-opus-5-5"


def test_prepare_solutions_via_jobs_endpoint(client, auth, settings, fake_runner):
    make_library(settings.mirror_dir)
    (settings.mirror_dir / "Courses" / "Linear Algebra" / "ES1.pdf").write_bytes(b"%PDF-1.4 sheet1")

    def handler(req):
        write_out(req, {
            "questions": [{
                "questionNumber": 1,
                "solution": "Complete worked proof.",
                "keyTheorems": ["Steinitz exchange lemma"],
                "hints": ["Level 1: Try Steinitz.", "Level 2: Induct on k.", "Level 3: Swap one basis vector."],
            }]
        })
        return ok_events(req)

    fake_runner.handler = handler
    r = client.post(
        "/v1/jobs",
        json={"kind": "prepare_solutions", "courseId": COURSE_ID, "params": {"filename": "ES1.pdf", "documentPath": "ES1.pdf"}},
        headers=auth,
    )
    assert r.status_code == 202, r.text
    job = finished(client, auth, r.json()["id"])
    assert job["status"] == "succeeded", job
    assert job["result"]["questionNumbers"] == [1]

    st = client.get("/v1/sheets/solutions-status", params={"filename": "ES1.pdf", "courseId": COURSE_ID}, headers=auth).json()
    assert st["ready"] is True and st["questions"][0]["keyTheorems"] == ["Steinitz exchange lemma"]


# ------------------------------------------------------------------ Solve-first vs cached theory-cards

def test_theory_cards_solve_first_prompt_and_cached_fast_path(client, auth, fake_runner):
    seen_prompts = []

    def handler(req):
        seen_prompts.append((req.model, req.tools, req.prompt))
        return [RunEvent("result", {
            "text": "{}",
            "isError": False,
            "structuredOutput": {
                "cardIds": ["c-1", "c-2"],
                "summary": "Key theory needed: rank-nullity and basis extension.",
                "missingConcepts": [],
            },
        })]

    fake_runner.handler = handler

    # 1. Uncached -> jobs/reasoning model (claude-opus-5-5 for FakeRunner) + solve-first prompt!
    r1 = client.post(
        "/v1/sheets/theory-cards",
        json={
            "filename": "Sheet2.pdf",
            "questionNumber": 3,
            "questionText": "Prove rank(AB) <= min(rank A, rank B).",
            "cards": SAMPLE_CARDS,
        },
        headers=auth,
    )
    assert r1.status_code == 200, r1.text
    assert r1.json()["usedCachedSolutions"] is False
    model1, tools1, prompt1 = seen_prompts[0]
    assert model1 == "claude-opus-5-5"
    assert "private reasoning" in prompt1.lower() and "never write out or spoil" in prompt1.lower()

    # 2. Cached -> fast model (claude-sonnet-5-5 for FakeRunner) using cached keyTheorems, tools=""!
    client.app.state.solutions.save(
        sheet_hash="1234567890abcdef",
        filename="Sheet2.pdf",
        questions=[{
            "questionNumber": 3,
            "solution": "DO NOT LEAK THIS SOLUTION",
            "keyTheorems": ["Rank-nullity theorem", "Subspace dimension monotonicity"],
            "hints": ["L1", "L2", "L3"],
        }],
        model="gemini-4-neon-medium",
        provider="agy",
    )
    r2 = client.post(
        "/v1/sheets/theory-cards",
        json={
            "filename": "Sheet2.pdf",
            "questionNumber": 3,
            "pages": [{"pageIndex": 0, "mediaType": "image/jpeg", "data": TINY_JPG}],
            "cards": SAMPLE_CARDS,
        },
        headers=auth,
    )
    assert r2.status_code == 200, r2.text
    assert r2.json()["usedCachedSolutions"] is True
    model2, tools2, prompt2 = seen_prompts[1]
    assert model2 == "claude-sonnet-5-5"
    assert tools2 == ""
    assert "Subspace dimension monotonicity" in prompt2
    assert "DO NOT LEAK THIS SOLUTION" not in prompt2


# ------------------------------------------------------------------ Deeply Socratic multi-method hints

def test_socratic_hint_pedagogy_cached_and_attempt_working(client, auth, fake_runner):
    seen = []

    def handler(req):
        files = sorted(p.name for p in Path(req.cwd).iterdir() if p.is_file())
        seen.append({"model": req.model, "tools": req.tools, "files": files, "prompt": req.prompt})
        return [RunEvent("result", {
            "text": "{}",
            "isError": False,
            "structuredOutput": {
                "hint": "Your induction idea is valid! Check the base case \\(n=1\\) first."
            },
        })]

    fake_runner.handler = handler

    # Cache a reference solution with 3 hints.
    client.app.state.solutions.save(
        sheet_hash="cafebabe12345678",
        filename="Groups ES1.pdf",
        questions=[{
            "questionNumber": 4,
            "solution": "Cached solution using Lagrange's theorem.",
            "keyTheorems": ["Lagrange's theorem"],
            "hints": [
                "Level 1: Think about cosets of a subgroup.",
                "Level 2: Compare sizes of left cosets.",
                "Level 3: Partition G into disjoint cosets.",
            ],
        }],
        model="gemini-4-neon-medium",
        provider="agy",
    )

    # Case A: No attemptImage & no studentMessage -> instant cached hint, no AI call needed!
    r_fast = client.post(
        "/v1/sheets/hint",
        json={"filename": "Groups ES1.pdf", "questionNumber": 4, "hintLevel": 2},
        headers=auth,
    )
    assert r_fast.status_code == 200, r_fast.text
    d_fast = r_fast.json()
    assert d_fast["hint"] == "Level 2: Compare sizes of left cosets."
    assert d_fast["hintLevel"] == 2
    assert d_fast["referencedCachedSolution"] is True
    assert len(seen) == 0

    # Case B: Student sends handwritten attemptImage + studentMessage -> MUST inspect student's working FIRST!
    r_attempt = client.post(
        "/v1/sheets/hint",
        json={
            "filename": "Groups ES1.pdf",
            "questionNumber": 4,
            "hintLevel": 1,
            "questionPages": [{"pageIndex": 0, "mediaType": "image/jpeg", "data": TINY_JPG}],
            "attemptImage": TINY_PNG,
            "studentMessage": "I tried using an induction on |G| via quotient groups — does that work?",
        },
        headers=auth,
    )
    assert r_attempt.status_code == 200, r_attempt.text
    d_att = r_attempt.json()
    assert d_att["referencedCachedSolution"] is True
    assert d_att["hintLevel"] == 1
    assert "induction" in d_att["hint"].lower()
    assert len(seen) == 1
    assert seen[0]["files"] == ["attempt.png", "page-00.jpg"]
    assert seen[0]["tools"] == "Read"
    prompt = seen[0]["prompt"]
    assert "SANITY CHECK ONLY" in prompt and "NEVER a rigid script" in prompt
    assert "THEIR method" in prompt
    assert "I tried using an induction on |G|" in prompt
    assert "Level 1 (gentlest nudge)" in prompt

    # Case C: Uncached question with data-URI JPEG attempt -> runs on jobs/reasoning model!
    r_uncached = client.post(
        "/v1/sheets/hint",
        json={
            "filename": "Uncached Tripos.pdf",
            "questionNumber": 7,
            "hintLevel": 3,
            "questionText": "Prove every finite integral domain is a field.",
            "attemptImage": f"data:image/jpeg;base64,{TINY_JPG}",
        },
        headers=auth,
    )
    assert r_uncached.status_code == 200, r_uncached.text
    assert r_uncached.json()["referencedCachedSolution"] is False
    assert seen[1]["model"] == "claude-opus-5-5"
    assert seen[1]["files"] == ["attempt.jpg"]
    assert "Level 3 (concrete milestone)" in seen[1]["prompt"]


def test_socratic_hint_validation_and_auth(client, auth):
    assert client.post("/v1/sheets/hint", json={"filename": "a.pdf", "questionNumber": 1, "hintLevel": 1}).status_code == 401
    # Invalid hintLevel -> 422
    r = client.post("/v1/sheets/hint", json={"filename": "a.pdf", "questionNumber": 1, "hintLevel": 4, "questionText": "Q"}, headers=auth)
    assert r.status_code == 422
    # Missing questionPages, questionText, and cache -> 400 empty_question
    r2 = client.post("/v1/sheets/hint", json={"filename": "nope.pdf", "questionNumber": 1, "hintLevel": 1}, headers=auth)
    assert r2.status_code == 400 and r2.json()["error"]["code"] == "empty_question"
    # Invalid base64 attemptImage -> 400
    r3 = client.post(
        "/v1/sheets/hint",
        json={"filename": "a.pdf", "questionNumber": 1, "hintLevel": 1, "questionText": "Q", "attemptImage": "not-base64!!!"},
        headers=auth,
    )
    assert r3.status_code == 400 and r3.json()["error"]["code"] == "bad_attachment"


def test_socratic_hint_agy_and_claude_fallback(tmp_path, token, monkeypatch):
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
        r1 = c.post(
            "/v1/sheets/hint",
            json={"filename": "ES.pdf", "questionNumber": 2, "hintLevel": 1, "questionText": "Show ker T is a subspace."},
            headers=auth,
        )
        assert r1.status_code == 200, r1.text
        assert r1.json()["provider"] == "agy" and r1.json()["model"] == "gemini-4-neon-medium"

        monkeypatch.setenv("FAKE_AGY_MODE", "limit")
        r2 = c.post(
            "/v1/sheets/hint",
            json={"filename": "ES.pdf", "questionNumber": 2, "hintLevel": 2, "questionText": "Show ker T is a subspace."},
            headers=auth,
        )
        assert r2.status_code == 200, r2.text
        assert r2.json()["provider"] == "claude" and r2.json()["model"] == "claude-opus-5-5"


# ------------------------------------------------------------------ Multi-method check_attempt prompt

def test_check_attempt_obeys_multi_method_socratic_pedagogy_and_uses_cached_solution(client, auth, settings, fake_runner):
    make_library(settings.mirror_dir)
    client.app.state.solutions.save(
        sheet_hash="1111222233334444",
        filename="LA ES1.pdf",
        course_id=COURSE_ID,
        questions=[{
            "questionNumber": 2,
            "solution": "Reference proof via Gaussian elimination.",
            "keyTheorems": ["Row reduction"],
            "hints": ["L1", "L2", "L3"],
        }],
        model="gemini-4-neon-medium",
        provider="agy",
    )

    seen_prompts = []

    def handler(req):
        seen_prompts.append(req.prompt)
        write_out(req, {"verdict": "correct", "summary": "Valid alternative proof.", "html": "Great alternative method!", "issues": []})
        return ok_events(req)

    fake_runner.handler = handler
    r = client.post(
        "/v1/jobs",
        json={
            "kind": "check_attempt",
            "courseId": COURSE_ID,
            "params": {"filename": "LA ES1.pdf", "questionNumber": 2},
            "attachments": [{"name": "attempt.png", "mediaType": "image/png", "data": TINY_PNG}],
        },
        headers=auth,
    )
    assert r.status_code == 202, r.text
    job = finished(client, auth, r.json()["id"])
    assert job["status"] == "succeeded" and job["result"]["verdict"] == "correct"
    prompt = seen_prompts[0]
    assert "Multiple valid proof methods exist" in prompt
    assert "SANITY CHECK ONLY" in prompt
    assert "Reference proof via Gaussian elimination." in prompt
    assert "valid alternative proof" in prompt.lower()

    # Thread check_attempt intent also includes the multi-method Socratic pedagogy rule.
    fake_runner.handler = lambda req: (
        seen_prompts.append(req.prompt) or [
            RunEvent("session", {"sessionId": req.session_id}),
            RunEvent("result", {"text": "Looks solid!", "isError": False, "sessionId": req.session_id}),
        ]
    )
    with client.stream(
        "POST",
        "/v1/threads/card-1",
        json={
            "courseId": COURSE_ID,
            "cardId": "card-1",
            "intent": "check_attempt",
            "message": "Check my attempt",
            "attachments": [{"name": "a.png", "mediaType": "image/png", "data": TINY_PNG}],
        },
        headers=auth,
    ) as resp:
        evs = read_sse(resp)
    assert evs[-1][0] == "done"
    assert "Multiple valid proof methods exist" in seen_prompts[-1]
    assert "valid alternative proofs" in seen_prompts[-1]
