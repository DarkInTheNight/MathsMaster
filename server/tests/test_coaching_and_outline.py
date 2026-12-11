"""Tests for Phase 3A:
- #8 AI Coaching & Blind Targeted Practice (`POST /v1/coaching/blind-practice`, `POST /v1/coaching/evaluate-practice`)
- Extended `check_attempt` output (`detectedWeaknesses`)
- #7 One-Time PDF Lecture Outline Extractor (`POST /v1/docs/extract-outline`)
- `GET /v1/status` (`coaching: true`, `docOutline: true`)
"""

from __future__ import annotations

import base64
import time
from pathlib import Path

from fastapi.testclient import TestClient
from pypdf import PdfWriter
from pypdf.generic import DecodedStreamObject, DictionaryObject, NameObject

from conftest import COURSE_ID, FAKE_CLAUDE, make_library
from mathsmaster_server.app import create_app
from mathsmaster_server.claude.prompts import job_output_schema
from mathsmaster_server.claude.runner import RunEvent
from mathsmaster_server.claude.validate import check_result
from mathsmaster_server.config import Settings
from test_jobs import finished, ok_events, write_out

FAKE_AGY = Path(__file__).parent / "fake_agy.py"
TINY_JPG = base64.b64encode(b"\xff\xd8\xff\xe0fake-jpeg-bytes").decode()
TINY_PNG = base64.b64encode(b"\x89PNG\r\n\x1a\nfake-png-bytes").decode()

SAMPLE_WEAKNESSES = [
    {
        "id": "w-1",
        "category": "missing_hypothesis",
        "concept": "Rank-nullity theorem",
        "summary": "Assumes vector spaces are finite-dimensional without checking",
        "count": 3,
    },
    {
        "id": "w-2",
        "category": "quantifier_error",
        "concept": "Uniform convergence",
        "summary": "Swaps order of delta and x in uniform continuity proofs",
        "count": 1,
    },
]


def _make_text_pdf(path: Path, page_lines: list[list[str]], *, bookmarks: list[tuple[str, int, int]] | None = None) -> None:
    """Create a real valid PDF with searchable text using pypdf (and optional nested bookmarks)."""
    writer = PdfWriter()
    font_dict = DictionaryObject({
        NameObject("/Type"): NameObject("/Font"),
        NameObject("/Subtype"): NameObject("/Type1"),
        NameObject("/BaseFont"): NameObject("/Helvetica"),
    })
    font_ref = writer._add_object(font_dict)

    for lines in page_lines:
        page = writer.add_blank_page(width=595, height=842)
        page[NameObject("/Resources")] = DictionaryObject({
            NameObject("/Font"): DictionaryObject({NameObject("/F1"): font_ref}),
        })
        cmds = ["BT", "/F1 12 Tf", "72 760 Td", "18 TL"]
        for i, line in enumerate(lines):
            escaped = line.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
            if i == 0:
                cmds.append(f"({escaped}) Tj")
            else:
                cmds.append(f"T* ({escaped}) Tj")
        cmds.append("ET")
        stream = DecodedStreamObject()
        stream.set_data("\n".join(cmds).encode("latin-1"))
        page[NameObject("/Contents")] = writer._add_object(stream)

    if bookmarks:
        parents: dict[int, object] = {}
        for title, page_idx, level in bookmarks:
            parent = parents.get(level - 1) if level > 0 else None
            node = writer.add_outline_item(title, page_idx, parent=parent)
            parents[level] = node

    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as fh:
        writer.write(fh)


# ------------------------------------------------------------------ /v1/status flags

def test_status_advertises_coaching_and_doc_outline(client, auth):
    st = client.get("/v1/status", headers=auth).json()
    assert st["coaching"] is True
    assert st["docOutline"] is True


# ------------------------------------------------------------------ #8 Blind targeted practice

def test_blind_practice_generation_prompt_and_normalization(client, auth, fake_runner):
    seen = {}

    def handler(req):
        seen["model"] = req.model
        seen["tools"] = req.tools
        seen["schema"] = req.json_schema
        seen["prompt"] = req.prompt
        return [RunEvent("result", {
            "text": "{}",
            "isError": False,
            "structuredOutput": {
                "questionMarkdown": "Let \\(T: V \\to W\\) be injective with \\(\\dim V = \\dim W\\). Must \\(T\\) be surjective?",
                "targetWeaknessIds": ["w-1", "invented-id", "w-1"],
                "hiddenTrapNote": "Check whether V is finite-dimensional.",
                "hints": ["Level 1: Check all hypotheses.", "Level 2: Think about infinite dimensions.", "Level 3: Try a shift map."],
            },
        })]

    fake_runner.handler = handler
    r = client.post(
        "/v1/coaching/blind-practice",
        json={
            "courseName": "Linear Algebra",
            "weaknesses": SAMPLE_WEAKNESSES,
            "recentQuestionSnippets": ["Prove rank(A) = rank(A^T)."],
            "difficulty": "tripos_rider",
        },
        headers=auth,
    )
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["provider"] == "fake"
    assert body["model"] == "claude-opus-5-5"
    assert body["practiceId"].startswith("prac_")
    assert isinstance(body["durationMs"], int)
    assert "surjective" in body["questionMarkdown"]
    # Deduplicated and hallucinated IDs filtered out.
    assert body["targetWeaknessIds"] == ["w-1"]
    assert "finite-dimensional" in body["hiddenTrapNote"]
    assert len(body["hints"]) == 3

    assert seen["tools"] == ""
    assert seen["schema"] is not None
    assert "BLIND TARGETING" in seen["prompt"]
    assert "MUST NOT name, mention, allude to" in seen["prompt"]
    assert "tripos_rider" in seen["prompt"]
    assert "Prove rank(A) = rank(A^T)." in seen["prompt"]
    # Higher-count weakness w-1 is listed before w-2.
    assert seen["prompt"].index("id=w-1") < seen["prompt"].index("id=w-2")


def test_blind_practice_falls_back_to_top_weakness_if_ai_invents_ids(client, auth, fake_runner):
    fake_runner.handler = lambda req: [RunEvent("result", {
        "text": "{}",
        "isError": False,
        "structuredOutput": {
            "questionMarkdown": "Prove or disprove a claim about linear maps.",
            "targetWeaknessIds": ["bogus-1"],
            "hiddenTrapNote": "Hidden note.",
            "hints": ["Level 1: Look closely."],
        },
    })]
    r = client.post(
        "/v1/coaching/blind-practice",
        json={"courseName": "Linear Algebra", "weaknesses": SAMPLE_WEAKNESSES},
        headers=auth,
    )
    assert r.status_code == 200, r.text
    assert r.json()["targetWeaknessIds"] == ["w-1"]


def test_blind_practice_validation_and_auth(client, auth):
    assert client.post("/v1/coaching/blind-practice", json={"courseName": "LA", "weaknesses": SAMPLE_WEAKNESSES}).status_code == 401
    # Empty weaknesses -> 422
    assert client.post("/v1/coaching/blind-practice", json={"courseName": "LA", "weaknesses": []}, headers=auth).status_code == 422
    # Invalid difficulty -> 422
    r = client.post(
        "/v1/coaching/blind-practice",
        json={"courseName": "LA", "weaknesses": SAMPLE_WEAKNESSES, "difficulty": "impossible"},
        headers=auth,
    )
    assert r.status_code == 422


# ------------------------------------------------------------------ #8 Evaluate practice

def test_evaluate_practice_image_and_text_pedagogy_and_weakness_filtering(client, auth, fake_runner):
    seen = []

    def handler(req):
        files = sorted(p.name for p in Path(req.cwd).iterdir() if p.is_file())
        seen.append({"files": files, "tools": req.tools, "prompt": req.prompt})
        if len(seen) == 1:
            out = {
                "verdict": "correct",
                "feedbackMarkdown": "Valid alternative counterexample via the shift operator!",
                "resolvedWeaknessIds": ["w-1", "hallucinated-id"],
                "newWeaknesses": [],
            }
        else:
            out = {
                "verdict": "incorrect",
                "feedbackMarkdown": "Check whether your proof used finite-dimensionality implicitly.",
                # Must be cleared when verdict == "incorrect"!
                "resolvedWeaknessIds": ["w-1"],
                "newWeaknesses": [
                    {"category": "missing_hypothesis", "concept": "Basis", "summary": "Assumed finite basis exists"},
                    {"category": "missing_hypothesis", "concept": "Basis", "summary": "Assumed finite basis exists"},
                ],
            }
        return [RunEvent("result", {"text": "{}", "isError": False, "structuredOutput": out})]

    fake_runner.handler = handler

    # 1. Handwritten image attempt (PNG) -> staged as attempt.png, tools="Read"
    r1 = client.post(
        "/v1/coaching/evaluate-practice",
        json={
            "courseName": "Linear Algebra",
            "questionMarkdown": "Let T: V -> W be injective with dim V = dim W. Must T be surjective?",
            "targetWeaknessIds": ["w-1"],
            "hiddenTrapNote": "Check finite dimensionality.",
            "attemptImage": TINY_PNG,
            "attemptText": "Counterexample: shift operator on R[x].",
        },
        headers=auth,
    )
    assert r1.status_code == 200, r1.text
    d1 = r1.json()
    assert d1["verdict"] == "correct"
    assert d1["resolvedWeaknessIds"] == ["w-1"]
    assert d1["newWeaknesses"] == []
    assert seen[0]["files"] == ["attempt.png"]
    assert seen[0]["tools"] == "Read"
    assert "Multiple valid proof methods exist" in seen[0]["prompt"]
    assert "Respect ANY valid proof method" in seen[0]["prompt"]

    # 2. Text-only attempt with verdict="incorrect" -> tools="", resolvedWeaknessIds forced empty, newWeaknesses deduped
    r2 = client.post(
        "/v1/coaching/evaluate-practice",
        json={
            "courseName": "Linear Algebra",
            "questionMarkdown": "Let T: V -> W be injective with dim V = dim W. Must T be surjective?",
            "targetWeaknessIds": ["w-1"],
            "hiddenTrapNote": "Check finite dimensionality.",
            "attemptText": "Yes, by rank-nullity dim im T = dim V = dim W so T is surjective.",
        },
        headers=auth,
    )
    assert r2.status_code == 200, r2.text
    d2 = r2.json()
    assert d2["verdict"] == "incorrect"
    assert d2["resolvedWeaknessIds"] == []
    assert len(d2["newWeaknesses"]) == 1
    assert d2["newWeaknesses"][0]["category"] == "missing_hypothesis"
    assert seen[1]["files"] == [] and seen[1]["tools"] == ""


def test_evaluate_practice_validation_and_auth(client, auth):
    payload = {
        "courseName": "LA",
        "questionMarkdown": "Prove X.",
        "targetWeaknessIds": ["w-1"],
        "attemptText": "Proof...",
    }
    assert client.post("/v1/coaching/evaluate-practice", json=payload).status_code == 401
    # Neither attemptImage nor attemptText -> 400 empty_attempt
    r = client.post(
        "/v1/coaching/evaluate-practice",
        json={"courseName": "LA", "questionMarkdown": "Prove X.", "targetWeaknessIds": ["w-1"]},
        headers=auth,
    )
    assert r.status_code == 400 and r.json()["error"]["code"] == "empty_attempt"
    # Invalid base64 -> 400 bad_attachment
    r2 = client.post(
        "/v1/coaching/evaluate-practice",
        json={"courseName": "LA", "questionMarkdown": "Prove X.", "attemptImage": "not-valid-b64!!!"},
        headers=auth,
    )
    assert r2.status_code == 400 and r2.json()["error"]["code"] == "bad_attachment"


def test_coaching_agy_and_auto_claude_fallback(tmp_path, token, monkeypatch):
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
        assert st["coaching"] is True and st["docOutline"] is True

        # Primary: agy (gemini-4-neon-medium)
        r1 = c.post(
            "/v1/coaching/blind-practice",
            json={"courseName": "Linear Algebra", "weaknesses": SAMPLE_WEAKNESSES},
            headers=auth,
        )
        assert r1.status_code == 200, r1.text
        d1 = r1.json()
        assert d1["provider"] == "agy" and d1["model"] == "gemini-4-neon-medium"
        assert d1["targetWeaknessIds"] == ["w-1"]

        r2 = c.post(
            "/v1/coaching/evaluate-practice",
            json={
                "courseName": "Linear Algebra",
                "questionMarkdown": d1["questionMarkdown"],
                "targetWeaknessIds": d1["targetWeaknessIds"],
                "hiddenTrapNote": d1["hiddenTrapNote"],
                "attemptText": "Take p(x) -> x p(x) on R[x].",
            },
            headers=auth,
        )
        assert r2.status_code == 200, r2.text
        assert r2.json()["provider"] == "agy" and r2.json()["verdict"] == "correct"
        assert r2.json()["resolvedWeaknessIds"] == ["w-1"]

        # Runtime auto fallback to Claude on agy quota limit
        monkeypatch.setenv("FAKE_AGY_MODE", "limit")
        r3 = c.post(
            "/v1/coaching/blind-practice",
            json={"courseName": "Analysis II", "weaknesses": SAMPLE_WEAKNESSES},
            headers=auth,
        )
        assert r3.status_code == 200, r3.text
        assert r3.json()["provider"] == "claude" and r3.json()["model"] == "claude-opus-5-5"

        r4 = c.post(
            "/v1/coaching/evaluate-practice",
            json={
                "courseName": "Analysis II",
                "questionMarkdown": r3.json()["questionMarkdown"],
                "targetWeaknessIds": ["w-1"],
                "attemptText": "Tent function on [0, 1/n].",
            },
            headers=auth,
        )
        assert r4.status_code == 200, r4.text
        assert r4.json()["provider"] == "claude" and r4.json()["verdict"] == "minor_issues"
        assert len(r4.json()["newWeaknesses"]) == 1


# ------------------------------------------------------------------ Extended check_attempt detectedWeaknesses

def test_check_attempt_optional_detected_weaknesses(client, auth, settings, fake_runner):
    make_library(settings.mirror_dir)
    schema = job_output_schema("check_attempt")
    assert schema is not None
    assert "detectedWeaknesses" in schema["properties"]
    assert "detectedWeaknesses" not in schema["required"]  # backward compatible!

    # Validation passes both without and with detectedWeaknesses, rejects malformed items.
    assert check_result("check_attempt", {"verdict": "correct", "summary": "ok", "html": "Good!", "issues": []}) == []
    assert check_result("check_attempt", {
        "verdict": "minor_issues",
        "summary": "missing check",
        "html": "Check finite dim.",
        "issues": [],
        "detectedWeaknesses": [{"category": "missing_hypothesis", "concept": "Rank-nullity", "summary": "Skipped finiteness"}],
    }) == []
    assert check_result("check_attempt", {
        "verdict": "minor_issues",
        "summary": "bad",
        "html": "Check.",
        "issues": [],
        "detectedWeaknesses": [{"category": "missing_hypothesis"}],
    }) != []

    seen_prompts = []

    def handler(req):
        seen_prompts.append(req.prompt)
        write_out(req, {
            "verdict": "minor_issues",
            "summary": "Forgot finite-dimensionality.",
            "html": "Nice start, check whether \\(V\\) is finite-dimensional.",
            "issues": [{"quote": "dim im T = dim V", "problem": "Needs finite dim", "suggestion": "Does V have a finite basis?"}],
            "detectedWeaknesses": [
                {"category": "missing_hypothesis", "concept": "Rank-nullity", "summary": "Did not verify dim V < infinity"},
                {"category": "missing_hypothesis", "concept": "Rank-nullity", "summary": "Did not verify dim V < infinity"},
            ],
        })
        return ok_events(req)

    fake_runner.handler = handler
    r = client.post(
        "/v1/jobs",
        json={
            "kind": "check_attempt",
            "courseId": COURSE_ID,
            "params": {"cardId": "card-1"},
            "attachments": [{"name": "attempt.png", "mediaType": "image/png", "data": TINY_PNG}],
        },
        headers=auth,
    )
    assert r.status_code == 202
    job = finished(client, auth, r.json()["id"])
    assert job["status"] == "succeeded"
    assert "detectedWeaknesses" in seen_prompts[0]
    assert job["result"]["detectedWeaknesses"] == [
        {"category": "missing_hypothesis", "concept": "Rank-nullity", "summary": "Did not verify dim V < infinity"}
    ]


# ------------------------------------------------------------------ #7 PDF lecture outline extractor

def test_extract_outline_from_mirrored_pdf_bookmarks(client, auth, settings):
    make_library(settings.mirror_dir)
    pdf_path = settings.mirror_dir / "Courses" / "Linear Algebra" / "Lecture notes" / "bookmarks.pdf"
    _make_text_pdf(
        pdf_path,
        page_lines=[["Page 1"], ["Page 2"], ["Page 3"], ["Page 4"]],
        bookmarks=[
            ("Lecture 1: Vector Spaces", 0, 0),
            ("1.1 Definitions", 0, 1),
            ("1.2 Subspaces", 1, 1),
            ("Lecture 2: Linear Maps", 2, 0),
            ("2.1 Kernel and Image", 3, 1),
        ],
    )
    t0 = time.monotonic()
    r = client.post(
        "/v1/docs/extract-outline",
        json={"courseId": COURSE_ID, "relativePath": "Lecture notes/bookmarks.pdf"},
        headers=auth,
    )
    elapsed = time.monotonic() - t0
    assert r.status_code == 200, r.text
    assert elapsed < 1.0
    body = r.json()
    assert body["source"] == "bookmarks"
    assert body["pageCount"] == 4
    assert body["entries"] == [
        {"title": "Lecture 1: Vector Spaces", "page": 0, "level": 0},
        {"title": "1.1 Definitions", "page": 0, "level": 1},
        {"title": "1.2 Subspaces", "page": 1, "level": 1},
        {"title": "Lecture 2: Linear Maps", "page": 2, "level": 0},
        {"title": "2.1 Kernel and Image", "page": 3, "level": 1},
    ]


def test_extract_outline_from_mirrored_pdf_headings_fallback(client, auth, settings):
    make_library(settings.mirror_dir)
    pdf_path = settings.mirror_dir / "Courses" / "Linear Algebra" / "Lecture notes" / "headings.pdf"
    _make_text_pdf(
        pdf_path,
        page_lines=[
            [
                "Table of Contents",
                "Lecture 1: Vector Spaces ..... 2",
                "Lecture 2: Linear Maps ..... 3",
            ],
            [
                "Lecture 1: Vector Spaces",
                "Let V be a vector space over a field F.",
                "Section 1.1: Subspaces",
                "Section 1.1 shows that intersection of subspaces is a subspace.",
            ],
            [
                "Lecture 2",
                "Linear Maps and Rank-Nullity",
                "Let T: V -> W be a linear map.",
                "In Lecture 1 we defined subspaces.",
            ],
            [
                "Chapter 3: Determinants",
                "Section 3.2: Alternating Forms",
            ],
        ],
    )
    r = client.post(
        "/v1/docs/extract-outline",
        json={"courseId": COURSE_ID, "relativePath": "Lecture notes/headings.pdf"},
        headers=auth,
    )
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["source"] == "headings"
    assert body["pageCount"] == 4
    titles = [(e["title"], e["page"], e["level"]) for e in body["entries"]]
    assert ("Lecture 1: Vector Spaces", 1, 0) in titles
    assert ("Section 1.1: Subspaces", 1, 1) in titles
    assert ("Lecture 2: Linear Maps and Rank-Nullity", 2, 0) in titles
    assert ("Chapter 3: Determinants", 3, 0) in titles
    assert ("Section 3.2: Alternating Forms", 3, 1) in titles
    # Prose lines & dotted TOC lines are NOT falsely included.
    assert not any("shows that" in t for t, _, _ in titles)
    assert not any("Table of Contents" in t for t, _, _ in titles)
    assert not any(p == 0 for _, p, _ in titles)


def test_extract_outline_from_pages_and_outline_text_and_errors(client, auth, settings):
    assert client.post("/v1/docs/extract-outline", json={"outlineText": "Lecture 1: Groups"}).status_code == 401
    assert client.post("/v1/docs/extract-outline", json={}, headers=auth).status_code == 400
    assert client.post(
        "/v1/docs/extract-outline",
        json={"relativePath": "does-not-exist.pdf"},
        headers=auth,
    ).status_code == 404

    # `pages` as list[str] with §N headings (no Lecture/Chapter -> top-level §1 is level 0, §1.2 is level 1).
    r_pages = client.post(
        "/v1/docs/extract-outline",
        json={
            "pages": [
                "§1 Groups and Homomorphisms\nLet G be a group.\n§1.1 Subgroups\n",
                "§2 Cosets and Lagrange's Theorem\n",
            ]
        },
        headers=auth,
    )
    assert r_pages.status_code == 200, r_pages.text
    assert r_pages.json()["entries"] == [
        {"title": "§1 Groups and Homomorphisms", "page": 0, "level": 0},
        {"title": "§1.1 Subgroups", "page": 0, "level": 1},
        {"title": "§2 Cosets and Lagrange's Theorem", "page": 1, "level": 0},
    ]

    # `pages` as list[{page, text}] works too, even when relativePath is missing from mirror (graceful fallback).
    r_objs = client.post(
        "/v1/docs/extract-outline",
        json={
            "courseId": COURSE_ID,
            "relativePath": "Lecture notes/not-synced-yet.pdf",
            "pages": [{"page": 4, "text": "Lecture 5: Sylow Theorems\n"}],
        },
        headers=auth,
    )
    assert r_objs.status_code == 200, r_objs.text
    assert r_objs.json()["entries"] == [{"title": "Lecture 5: Sylow Theorems", "page": 4, "level": 0}]

    # `outlineText` parses TOC lines with 1-based page numbers -> 0-based page indices.
    r_txt = client.post(
        "/v1/docs/extract-outline",
        json={
            "outlineText": (
                "Lecture 1: Metric Spaces .......... 1\n"
                "Section 1.1: Open and Closed Sets ... 3\n"
                "Lecture 2: Compactness ............ 8\n"
            )
        },
        headers=auth,
    )
    assert r_txt.status_code == 200, r_txt.text
    assert r_txt.json()["source"] == "outline_text"
    assert r_txt.json()["entries"] == [
        {"title": "Lecture 1: Metric Spaces", "page": 0, "level": 0},
        {"title": "Section 1.1: Open and Closed Sets", "page": 2, "level": 1},
        {"title": "Lecture 2: Compactness", "page": 7, "level": 0},
    ]
