"""v0.17: FTS5 index (cards / PDF pages / Tripos bank) and AI retrieve-and-rerank semantic search."""

from __future__ import annotations

import json
import re
from pathlib import Path

import pytest
from fastapi.testclient import TestClient
from pypdf import PdfWriter
from pypdf.generic import DecodedStreamObject, DictionaryObject, NameObject

from mathsmaster_server.app import create_app
from mathsmaster_server.auth import TokenStore
from mathsmaster_server.claude.runner import FakeRunner, RunEvent
from mathsmaster_server.config import Settings
from mathsmaster_server import search_index
from mathsmaster_server.search_index import SearchIndex, normalize_text, tokenize

CID = "11111111-1111-1111-1111-111111111111"


def make_pdf(path: Path, pages: list[str]) -> None:
    w = PdfWriter()
    font = w._add_object(DictionaryObject({NameObject("/Type"): NameObject("/Font"),
                                            NameObject("/Subtype"): NameObject("/Type1"),
                                            NameObject("/BaseFont"): NameObject("/Helvetica")}))
    for text in pages:
        page = w.add_blank_page(width=595, height=842)
        if text:
            page[NameObject("/Resources")] = DictionaryObject(
                {NameObject("/Font"): DictionaryObject({NameObject("/F1"): font})})
            s = DecodedStreamObject()
            s.set_data(f"BT /F1 12 Tf 72 760 Td ({text}) Tj ET".encode("latin-1"))
            page[NameObject("/Contents")] = w._add_object(s)
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as fh:
        w.write(fh)


def make_mirror(root: Path) -> None:
    course = root / "Courses" / "Complex Analysis"
    (course / "Lecture notes").mkdir(parents=True)
    (root / "library.json").write_text(json.dumps(
        {"courses": [{"id": CID, "name": "Complex Analysis", "folder": "Courses/Complex Analysis"}]}))
    (course / "cards.json").write_text(json.dumps({"cards": [
        {"id": "c1", "courseID": CID, "front": "<p>State the \\(\\alpha\\)-residue theorem</p>",
         "back": "Sum of residues", "tags": ["contour"], "label": "theorem", "lecture": 7},
        {"id": "c2", "courseID": CID, "front": "Deleted card about keyhole", "back": "x",
         "deletedAt": "2026-01-01T00:00:00Z"},
    ]}))
    make_pdf(course / "Lecture notes" / "notes.pdf",
             ["Intro to holomorphic functions", "Keyhole contour with a branch cut at zero", ""])
    pp = root / "Past papers"
    make_pdf(pp / "Part IB" / "Part_IB_2019_Paper_1.pdf", ["Open paper 2019 keyhole page"])
    make_pdf(pp / "Part IB" / "Part_IB_2025_Paper_1.pdf", ["Locked paper 2025 keyhole page"])
    (pp / "tripos-bank.json").write_text(json.dumps({
        "mockLockedYears": [2024, 2025, 2026],
        "papers": [
            {"id": "a", "year": 2019, "pdfPath": "Part IB/Part_IB_2019_Paper_1.pdf", "mockLocked": False},
            {"id": "b", "year": 2025, "pdfPath": "Part IB/Part_IB_2025_Paper_1.pdf", "mockLocked": True},
        ],
        "questions": [
            {"id": "IB-2019-P1-Q5", "year": 2019, "part": "IB", "paper": "Paper 1", "questionNumber": 5,
             "questionLabel": "5E", "course": "Complex Analysis", "courses": ["Complex Analysis"],
             "snippet": "Evaluate the integral using a keyhole contour", "mockLocked": False, "pageStart": 2},
            {"id": "IB-2025-P1-Q6", "year": 2025, "part": "IB", "paper": "Paper 1", "questionNumber": 6,
             "questionLabel": "6E", "course": "Complex Analysis", "snippet": "Secret keyhole contour question",
             "mockLocked": True, "pageStart": 3},
        ],
    }))


@pytest.fixture
def mirror(tmp_path) -> Path:
    root = tmp_path / "mirror"
    make_mirror(root)
    return root


@pytest.fixture
def index(mirror, tmp_path) -> SearchIndex:
    return SearchIndex(mirror, tmp_path / "cache" / "idx.sqlite3")


def test_normalization():
    assert normalize_text("<b>\\(\\alpha + \\beta\\)</b> &amp; $x^2$") == "alpha + beta & x 2"
    assert tokenize("Find me that keyhole contour") == ["keyhole", "contour"]


def test_index_counts_and_page_indexes(index):
    stats = index.reindex()
    assert stats == {"cards": 1, "pdfPages": 4, "pastPaperQuestions": 2}  # blank page + deleted card skipped
    hits = index.search(["keyhole"], filter="notesAndSheets")
    assert [(h["page_index"], h["document_kind"]) for h in hits] == [(1, "lectureNotes")]
    assert hits[0]["course_name"] == "Complex Analysis" and hits[0]["course_id"] == CID


def test_alpha_command_is_searchable(index):
    index.reindex()
    assert [h["hit_id"] for h in index.search(["alpha"], filter="cards")] == ["card:c1"]


def test_incremental_does_not_reparse_unchanged_pdfs(index, mirror, monkeypatch):
    index.reindex()
    calls = []
    real = search_index._extract_pdf_pages
    monkeypatch.setattr(search_index, "_extract_pdf_pages", lambda p: calls.append(p.name) or real(p))
    index.reindex()
    assert calls == []
    make_pdf(mirror / "Courses" / "Complex Analysis" / "Lecture notes" / "notes.pdf", ["Brand new zeta text"])
    index.reindex()
    assert calls == ["notes.pdf"]
    assert index.search(["zeta"]) and not index.search(["holomorphic"])
    (mirror / "Courses" / "Complex Analysis" / "Lecture notes" / "notes.pdf").unlink()
    index.reindex()
    assert not index.search(["zeta"])


def test_bad_and_missing_pdfs_do_not_fail(index, mirror):
    (mirror / "Courses" / "Complex Analysis" / "Lecture notes" / "broken.pdf").write_bytes(b"not a pdf")
    assert index.reindex()["cards"] == 1


def test_mock_locked_excluded_unless_requested(index):
    index.reindex()
    ids = {h["hit_id"] for h in index.search(["keyhole"])}
    assert "q:IB-2019-P1-Q5" in ids and "q:IB-2025-P1-Q6" not in ids
    assert not any(h["locked"] for h in index.search(["keyhole"], filter="pastPapers"))
    locked = {h["hit_id"] for h in index.search(["keyhole"], include_locked=True, filter="pastPapers")}
    assert "q:IB-2025-P1-Q6" in locked
    assert len(locked) == 4  # 2 questions + 2 paper pages


def test_filters_and_course(index):
    index.reindex()
    assert {h["kind"] for h in index.search(["keyhole"], filter="cards")} <= {"card"}
    assert {h["kind"] for h in index.search(["keyhole"], filter="pastPapers")} == {"pastPaperQuestion", "documentPage"}
    assert index.search(["keyhole"], course_id="other-course") == [] or all(
        h["course_id"] == "other-course" for h in index.search(["keyhole"], course_id="other-course"))


def test_lazy_ensure_fresh_picks_up_new_files(index, mirror):
    index.ensure_fresh()
    assert index.stats()["cards"] == 1
    cj = mirror / "Courses" / "Complex Analysis" / "cards.json"
    cj.write_text(json.dumps({"cards": [{"id": "n1", "front": "Cauchy integral formula", "back": "b"}]}))
    index.ensure_fresh(force=True)
    assert [h["hit_id"] for h in index.search(["cauchy"])] == ["card:n1"]


# ---------------------------------------------------------------- API with a mocked AI


def _result(payload: dict) -> list[RunEvent]:
    return [RunEvent("result", {"text": json.dumps(payload), "structuredOutput": payload, "isError": False,
                                "sessionId": "s", "costUsd": 0.0, "durationMs": 1, "numTurns": 1, "usage": {}})]


def make_handler(rerank, expand=None, calls=None):
    def handler(req):
        if calls is not None:
            calls.append(req.prompt)
        if "search terms" in req.prompt and "Candidates:" not in req.prompt:
            if expand is None:
                return [RunEvent("error", {"code": "claude_error", "message": "down"})]
            return _result({"terms": expand})
        if rerank is None:
            return [RunEvent("error", {"code": "claude_error", "message": "down"})]
        return _result(rerank(req.prompt) if callable(rerank) else rerank)
    return handler


@pytest.fixture
def api(tmp_path):
    settings = Settings(data_dir=tmp_path / "data")
    make_mirror(settings.mirror_dir)
    _d, tok = TokenStore(settings.tokens_path).add("ipad")
    holder = {}

    def build(handler):
        runner = FakeRunner(handler)
        app = create_app(settings, runner=runner)
        c = TestClient(app)
        c.__enter__()
        holder["c"] = c
        return c, {"Authorization": f"Bearer {tok}"}
    yield build
    if "c" in holder:
        holder["c"].__exit__(None, None, None)


def _pick_first_matching(prompt: str, word: str) -> dict:
    n = next(int(m.group(1)) for m in re.finditer(r"^\[(\d+)\].*$\n.*" + word, prompt, re.M | re.I))
    return {"summary": "A keyhole question.", "picks": [{"n": n, "whyItMatches": "Uses a keyhole.", "confidence": 0.9}]}


def test_requires_auth(api):
    c, _ = api(make_handler(None))
    assert c.post("/v1/search/semantic", json={"query": "x"}).status_code == 401
    assert c.post("/v1/search/reindex").status_code == 401


def test_reindex_endpoint(api):
    c, h = api(make_handler(None))
    r = c.post("/v1/search/reindex", headers=h)
    assert r.status_code == 200
    assert r.json() == {"ok": True, "cards": 1, "pdfPages": 4, "pastPaperQuestions": 2}


def test_semantic_expand_rerank(api):
    prompts: list[str] = []
    c, h = api(make_handler(lambda p: _pick_first_matching(p, "branch cut"), expand=["keyhole contour", "residue"],
                            calls=prompts))
    r = c.post("/v1/search/semantic", headers=h, json={
        "query": "that problem integrating around a keyhole with a branch cut"})
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["expandedTerms"] == ["keyhole contour", "residue"]
    assert body["summary"] == "A keyhole question."
    assert len(body["hits"]) == 1
    hit = body["hits"][0]
    assert hit["kind"] == "documentPage" and hit["pageIndex"] == 1 and hit["documentKind"] == "lectureNotes"
    assert hit["whyItMatches"] == "Uses a keyhole." and hit["confidence"] == 0.9
    assert hit["courseName"] == "Complex Analysis" and hit["id"].startswith("page:")
    assert body["indexedStats"]["pdfPages"] == 4
    assert any("Candidates:" in p for p in prompts)
    # locked content never reaches the AI
    assert not any("Secret keyhole" in p or "Locked paper 2025" in p for p in prompts)


def test_locked_mocks_only_when_requested(api):
    seen = []
    c, h = api(make_handler(lambda p: seen.append(p) or {"picks": []}, expand=["keyhole"]))
    c.post("/v1/search/semantic", headers=h, json={"query": "keyhole"})
    assert "Secret keyhole" not in seen[-1]
    c.post("/v1/search/semantic", headers=h, json={"query": "keyhole", "includeLockedMocks": True})
    assert "Secret keyhole" in seen[-1]


def test_hallucinated_numbers_rejected(api):
    bad = {"summary": "", "picks": [
        {"n": 999, "whyItMatches": "ghost", "confidence": 1}, {"n": 0, "whyItMatches": "ghost", "confidence": 1},
        {"n": -1, "whyItMatches": "ghost", "confidence": 1}, {"n": "1", "whyItMatches": "ghost", "confidence": 1},
        {"n": 1, "whyItMatches": "real", "confidence": 7}, {"n": 1, "whyItMatches": "dup", "confidence": 1},
        {"id": "card:ghost", "whyItMatches": "ghost", "confidence": 1}]}
    c, h = api(make_handler(bad, expand=["keyhole"]))
    body = c.post("/v1/search/semantic", headers=h, json={"query": "keyhole"}).json()
    assert len(body["hits"]) == 1
    assert body["hits"][0]["whyItMatches"] == "real" and body["hits"][0]["confidence"] == 1.0


def test_fallback_when_ai_fails(api):
    c, h = api(make_handler(None, expand=None))
    r = c.post("/v1/search/semantic", headers=h, json={"query": "keyhole contour", "limit": 3})
    assert r.status_code == 200
    body = r.json()
    assert body["expandedTerms"] == ["keyhole", "contour"]
    assert 1 <= len(body["hits"]) <= 3
    assert all(x["snippet"] for x in body["hits"])
    assert not any("2025" in x["subtitle"] for x in body["hits"])


def test_no_candidates_and_validation(api):
    c, h = api(make_handler(None, expand=["zzzz"]))
    body = c.post("/v1/search/semantic", headers=h, json={"query": "qqqq nothing"}).json()
    assert body["hits"] == [] and body["summary"] == ""
    assert c.post("/v1/search/semantic", headers=h, json={"query": "x", "filter": "bogus"}).status_code in (400, 422)
    assert c.post("/v1/search/semantic", headers=h, json={"query": ""}).status_code in (400, 422)
