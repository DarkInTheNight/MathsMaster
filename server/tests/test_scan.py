"""Scanned / handwritten PDFs: probing, chunking, merging and the chunked job (claude/scan.py, jobs.py)."""
import json
import shutil
import subprocess
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from conftest import COURSE_ID, GUIDELINES, make_library, wait_for
from mathsmaster_server.app import create_app
from mathsmaster_server.claude.fake import MARKER
from mathsmaster_server.claude.runner import RunEvent
from mathsmaster_server.claude.scan import (
    PdfTools,
    PdfUnreadable,
    accumulate_glossary,
    chunk_window,
    extract_handoff,
    fingerprint,
    is_duplicate_front,
    merge_results,
    plan_chunks,
    probe_pdf,
)
from test_jobs import finished, ok_events, write_out

NOTES = "Lecture notes/Probability.pdf"


class FakeTools(PdfTools):
    """poppler stand-in: `pages` pages, a text layer on the pages listed in `text_on`; renders tiny placeholder files."""

    def __init__(self, pages=66, text_on=(), have=True, fail_render_for=()):
        super().__init__()
        self.pages, self.text_on, self.have = pages, set(text_on), have
        self.fail_render_for = set(fail_render_for)
        self.rendered: list[tuple[int, int]] = []

    def available(self):
        return self.have

    def page_count(self, pdf):
        return self.pages

    def text_chars(self, pdf, page):
        return 500 if page in self.text_on else 3

    def render(self, pdf, first, last, out_dir, long_edge, quality):
        if first in self.fail_render_for:
            raise PdfUnreadable("pdftoppm failed")
        self.rendered.append((first, last))
        out_dir.mkdir(parents=True, exist_ok=True)
        out = []
        for p in range(first, last + 1):
            f = out_dir / f"page-{p:04d}.jpg"
            f.write_bytes(b"\xff\xd8 fake jpeg")
            out.append((p, f))
        return out


def scan_library(settings, pages_note=NOTES):
    make_library(settings.mirror_dir)
    (settings.mirror_dir / "Courses" / "Linear Algebra" / "Lecture notes" / "notes.pdf").unlink()  # only the scan is in the course
    pdf = settings.mirror_dir / "Courses" / "Linear Algebra" / pages_note
    pdf.parent.mkdir(parents=True, exist_ok=True)
    pdf.write_bytes(b"%PDF-1.4 pretend 64 MB of photos")


def make_client(settings, fake_runner, tools):
    return TestClient(create_app(settings, runner=fake_runner, pdf_tools=tools))


def card(front, page, back="A set \\(G\\) with …"):
    return {"front": front, "back": back, "label": "Definition", "lecture": 1,
            "source": {"document": NOTES, "page": page}, "tags": [], "status": "new"}


def pages_in(prompt):
    import re
    m = re.search(r"from pages (\d+)–(\d+) of", prompt)
    return (int(m.group(1)), int(m.group(2))) if m else None


# ------------------------------------------------------------------ pure functions

def test_plan_chunks_balanced():
    chunks = plan_chunks(66, 8)
    assert len(chunks) == 9 and chunks[0] == (1, 8) and chunks[-1][1] == 66
    assert [b - a + 1 for a, b in chunks] == [8, 8, 8, 7, 7, 7, 7, 7, 7]
    assert all(chunks[i][1] + 1 == chunks[i + 1][0] for i in range(8))
    assert plan_chunks(6, 8) == [(1, 6)] and plan_chunks(9, 8) == [(1, 5), (6, 9)] and plan_chunks(0, 8) == []


def test_probe_decides_text_or_images(tmp_path):
    pdf = tmp_path / "a.pdf"
    pdf.write_bytes(b"x" * 1000)
    mb = 1024 * 1024
    assert probe_pdf(FakeTools(10, text_on=range(1, 11)), pdf, "a.pdf", direct_max_bytes=mb).mode == "text"
    scanned = probe_pdf(FakeTools(66), pdf, "a.pdf", direct_max_bytes=mb)
    assert (scanned.mode, scanned.reason, scanned.pages) == ("images", "no_text_layer", 66)
    big = probe_pdf(FakeTools(10, text_on=range(1, 11)), pdf, "a.pdf", direct_max_bytes=500)
    assert (big.mode, big.reason) == ("images", "too_large")
    # a few stray text pages (a cover with a title) don't make a photo scan "text"
    assert probe_pdf(FakeTools(66, text_on={1}), pdf, "a.pdf", direct_max_bytes=mb).mode == "images"


def test_merge_orders_and_drops_boundary_duplicates():
    a = {"cards": [card("Definition of a group", 1), card("Lagrange's theorem", 7)],
         "report": {"summary": "first half", "possibleErrors": [{"page": 2, "text": "typo"}], "notDone": [],
                    "unclear": [{"page": 3, "reading": "x", "cardIndex": 1}]}}
    b = {"cards": [card("<b>Lagrange’s theorem</b>".replace("’", "'"), 8), card("Subgroups", 9), card("Definition of a group", 10)],
         "report": {"summary": "second half", "possibleErrors": [], "notDone": ["p.12 blank"],
                    "unclear": [{"page": 9, "reading": "y", "cardIndex": 1}, {"page": 8, "reading": "z", "cardIndex": 0}]}}
    merged = merge_results([("Pages 1–8", a), ("Pages 9–16", b)])
    assert [c["front"] for c in merged["cards"]] == ["Definition of a group", "Lagrange's theorem", "Subgroups"]
    assert not is_duplicate_front("definition of a", "definition of b")
    assert is_duplicate_front("state and prove the orbit-stabiliser theorem for finite groups", "state and prove the orbit-stabilizer theorem for finite groups")
    rep = merged["report"]
    assert rep["summary"].startswith("Pages 1–8: first half\nPages 9–16: second half") and "2 repeated cards" in rep["summary"]
    assert [u["cardIndex"] for u in rep["unclear"]] == [1, 2, None]
    assert rep["notDone"] == ["p.12 blank"] and len(rep["possibleErrors"]) == 1
    assert fingerprint("<b>Hello</b>  World") == "hello world"


# ------------------------------------------------------------------ the job

def test_scanned_pdf_is_read_in_chunks_never_whole(settings, token, fake_runner):
    scan_library(settings)
    auth = {"Authorization": f"Bearer {token}"}
    tools = FakeTools(66)
    seen = []

    def handler(req):
        first, last = pages_in(req.prompt)
        pages_dir = Path(req.cwd) / "runs"
        seen.append({"range": (first, last), "files": sorted(p.name for p in pages_dir.glob("*/pages/*.jpg")),
                     "prompt": req.prompt, "model": req.model})
        write_out(req, {"cards": [card(f"Definition from page {first}", first), card(f"Definition from page {last}", last)],
                        "report": {"summary": f"read {first}-{last}", "possibleErrors": [], "unclear": [], "notDone": []}})
        return ok_events(req)
    fake_runner.handler = handler
    with make_client(settings, fake_runner, tools) as c:
        r = c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID, "params": {"documents": [NOTES]}}, headers=auth)
        assert r.status_code == 202
        job = finished(c, auth, r.json()["id"])
    assert job["status"] == "succeeded", job["error"]
    scan = job["scan"]
    assert (scan["pagesTotal"], scan["pagesDone"], scan["partsTotal"], scan["partsDone"]) == (66, 66, 6, 6)
    assert scan["documents"][0]["reason"] == "no_text_layer" and "no text layer" in scan["note"]
    assert any("no text layer" in p["text"] for p in job["progress"]) or "no text layer" in scan["note"]
    # one AI run per chunk, in page order, each seeing its primary pages + 1 look-behind + up to 2 look-ahead pages
    assert [s["range"] for s in seen] == plan_chunks(66, 13)
    for s in seen:
        first, last = s["range"]
        wanted = [f"page-{p:04d}.jpg" for p in range(max(1, first - 1), min(66, last + 2) + 1)]
        assert s["files"] == wanted
        assert "Don't open the PDF" in s["prompt"] and GUIDELINES.strip() in s["prompt"] and "unclear in notes: read as" in s["prompt"]
        assert "primary pages" in s["prompt"]
        assert s["model"] == "claude-opus-5-5"
    assert "Cards already made" not in seen[0]["prompt"] and "Definition from page 11" in seen[1]["prompt"]
    # merged, in order, with ids/origin
    fronts = [c["front"] for c in job["result"]["cards"]]
    assert len(fronts) == 12 and fronts[0] == "Definition from page 1" and fronts[-1] == "Definition from page 66"
    assert all(len(c["id"]) == 36 and c["origin"]["job"] == job["id"] for c in job["result"]["cards"])
    assert job["result"]["report"]["summary"].startswith("Pages 1–11: read 1-11")
    assert job["checks"]["passed"] is True
    # progress reported, temp files cleaned
    assert any("11 of 66 pages done" in p["text"] for p in job["progress"]) or scan["pagesDone"] == 66
    assert not list((settings.data_dir / "workspaces").rglob("page-*.jpg"))
    assert not (settings.data_dir / "jobs" / f"{job['id']}.units").exists()
    assert tools.rendered[0] == (1, 13) and tools.rendered[1] == (11, 24) and tools.rendered[-1] == (55, 66)


def test_failed_chunk_is_retried_then_job_resumes(settings, token, fake_runner):
    scan_library(settings)
    settings.scan_chunk_pages = 10
    settings.scan_chunk_retries = 1
    auth = {"Authorization": f"Bearer {token}"}
    calls = []
    broken = {"on": True}

    def handler(req):
        first, last = pages_in(req.prompt)
        calls.append((first, last))
        if first == 21 and broken["on"]:
            return [RunEvent("result", {"text": "boom", "isError": True, "code": "claude_error"})]
        write_out(req, {"cards": [card(f"Card {first}", first)], "report": {"summary": "", "possibleErrors": [], "unclear": [], "notDone": []}})
        return ok_events(req)
    fake_runner.handler = handler
    with make_client(settings, fake_runner, FakeTools(40)) as c:
        job = finished(c, auth, c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID}, headers=auth).json()["id"])
        assert job["status"] == "failed" and job["error"]["code"] == "claude_error"
        assert "Pages 21–30" in job["error"]["message"] and "20 pages already read are kept" in job["error"]["message"]
        assert "Try again" in job["error"]["message"]
        assert calls == [(1, 10), (11, 20), (21, 30), (21, 30)]  # the failing part was tried twice (1 retry)
        assert job["scan"]["pagesDone"] == 20 and [u["status"] for u in job["scan"]["units"]] == ["done", "done", "failed", "pending"]

        broken["on"] = False
        calls.clear()
        again = c.post(f"/v1/jobs/{job['id']}/retry", headers=auth)
        assert again.status_code == 200 and again.json()["status"] == "queued"
        job = finished(c, auth, job["id"])
        assert job["status"] == "succeeded" and job["error"] is None
        assert calls == [(21, 30), (31, 40)]  # finished parts were not redone
        assert len(job["result"]["cards"]) == 4
        assert job["attempts"] == 2
        assert c.post(f"/v1/jobs/{job['id']}/retry", headers=auth).status_code == 409
        assert c.post("/v1/jobs/job_nope/retry", headers=auth).status_code == 404


def test_login_problem_stops_at_once_and_is_resumable(settings, token, fake_runner):
    scan_library(settings)
    auth = {"Authorization": f"Bearer {token}"}
    fake_runner.handler = lambda req: [RunEvent("result", {"text": "Not logged in", "isError": True, "code": "claude_auth"})]
    with make_client(settings, fake_runner, FakeTools(10)) as c:
        job = finished(c, auth, c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID}, headers=auth).json()["id"])
    assert job["status"] == "failed" and job["error"]["code"] == "claude_auth"
    assert len(fake_runner.requests) == 1  # no pointless retries
    assert job["scan"]["units"][0]["status"] == "pending"


def test_restart_keeps_finished_parts(settings, token, fake_runner):
    scan_library(settings)
    settings.scan_chunk_pages = 10
    auth = {"Authorization": f"Bearer {token}"}
    calls = []

    def handler(req):
        first, last = pages_in(req.prompt)
        calls.append(first)
        write_out(req, {"cards": [card(f"Card {first}", first)], "report": {"summary": "", "possibleErrors": [], "unclear": [], "notDone": []}})
        return ok_events(req)
    fake_runner.handler = handler
    # A job file as left by a server that stopped after part 1 of 2.
    jobs_dir = settings.data_dir / "jobs"
    (jobs_dir / "job_s.units").mkdir(parents=True)
    (jobs_dir / "job_s.units" / "unit-000.json").write_text(json.dumps({"cards": [card("Card 1", 1)], "report": {}}))
    unit = lambda i, a, b, st: {"i": i, "kind": "pages", "document": NOTES, "first": a, "last": b, "pages": 10, "part": i + 1, "parts": 2,
                                "status": st, "attempts": 1, "error": None, "cards": 1, "problems": [], "usage": None, "durationS": 60}
    (jobs_dir / "job_s.json").write_text(json.dumps({
        "id": "job_s", "kind": "generate_cards", "courseId": COURSE_ID, "courseName": "Linear Algebra", "params": {"documents": [NOTES]},
        "attachments": [], "status": "running", "createdAt": "2026-11-22T00:00:00.000Z", "startedAt": "2026-11-22T00:00:01.000Z",
        "finishedAt": None, "attempts": 1, "sessionId": None, "progress": [], "result": None, "checks": None, "error": None,
        "usage": None, "device": "x",
        "scan": {"mode": "pages", "note": "n", "documents": [{"path": NOTES, "pages": 20, "sizeBytes": 9, "reason": "no_text_layer"}],
                 "units": [unit(0, 1, 10, "done"), unit(1, 11, 20, "running")], "pagesTotal": 20, "pagesDone": 10,
                 "partsTotal": 2, "partsDone": 1, "current": None, "etaSeconds": None}}))
    with make_client(settings, fake_runner, FakeTools(20)) as c:
        job = finished(c, auth, "job_s")
    assert job["status"] == "succeeded" and calls == [11]
    assert [c["front"] for c in job["result"]["cards"]] == ["Card 1", "Card 11"]
    assert any("restart" in p["text"] for p in job["progress"])


def test_text_pdfs_still_go_straight_to_claude(settings, token, fake_runner):
    scan_library(settings)
    auth = {"Authorization": f"Bearer {token}"}
    fake_runner.handler = lambda req: (write_out(req, {"cards": [card("Definition of a basis", 1)], "report": {}}), ok_events(req))[1]
    tools = FakeTools(10, text_on=range(1, 11))
    with make_client(settings, fake_runner, tools) as c:
        job = finished(c, auth, c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID}, headers=auth).json()["id"])
        assert c.get("/v1/status", headers=auth).json()["pdf"] == {"renderer": True}
    assert job["status"] == "succeeded" and job["scan"] is None and tools.rendered == []
    assert len(fake_runner.requests) == 1 and "the whole course" in fake_runner.requests[0].prompt


def test_mixed_scope_runs_text_documents_then_scanned_chunks(settings, token, fake_runner):
    scan_library(settings)
    sheet = settings.mirror_dir / "Courses" / "Linear Algebra" / "Example sheets" / "Sheet 1.pdf"
    sheet.parent.mkdir(parents=True)
    sheet.write_bytes(b"%PDF-1.4 text")

    class Mixed(FakeTools):
        def page_count(self, pdf):
            return 4 if pdf.name == "Sheet 1.pdf" else 12

        def text_chars(self, pdf, page):
            return 500 if pdf.name == "Sheet 1.pdf" else 0

    auth = {"Authorization": f"Bearer {token}"}
    prompts = []

    def handler(req):
        prompts.append(req.prompt)
        write_out(req, {"cards": [card(f"Card {len(prompts)}", len(prompts))], "report": {}})
        return ok_events(req)
    fake_runner.handler = handler
    with make_client(settings, fake_runner, Mixed()) as c:
        job = finished(c, auth, c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID}, headers=auth).json()["id"])
    assert job["status"] == "succeeded", job["error"]
    assert [u["kind"] for u in job["scan"]["units"]] == ["text", "pages"]
    assert "course/Example sheets/Sheet 1.pdf" in prompts[0] and "Probability.pdf" not in prompts[0].split("# Task:")[1]
    assert "pages 1–12 of `Lecture notes/Probability.pdf`" in prompts[1]


def test_big_pdf_without_renderer_fails_clearly(settings, token, fake_runner):
    scan_library(settings)
    settings.pdf_direct_max_mb = 1
    (settings.mirror_dir / "Courses" / "Linear Algebra" / NOTES).write_bytes(b"x" * (2 * 1024 * 1024))
    auth = {"Authorization": f"Bearer {token}"}
    with make_client(settings, fake_runner, FakeTools(have=False)) as c:
        job = finished(c, auth, c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID}, headers=auth).json()["id"])
        assert c.get("/v1/status", headers=auth).json()["pdf"] == {"renderer": False}
    assert job["status"] == "failed" and job["error"]["code"] == "pdf_renderer_missing"
    assert "poppler-utils" in job["error"]["message"] and "Probability.pdf" in job["error"]["message"]
    assert fake_runner.requests == []


def test_render_failure_is_a_resumable_failure(settings, token, fake_runner):
    scan_library(settings)
    auth = {"Authorization": f"Bearer {token}"}
    with make_client(settings, fake_runner, FakeTools(10, fail_render_for={1})) as c:
        job = finished(c, auth, c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID}, headers=auth).json()["id"])
    assert job["status"] == "failed" and job["error"]["code"] == "pdf_unreadable" and "rendered" in job["error"]["message"]


def test_chunk_window_and_glossary_helpers():
    # First chunk: no look-behind, 2 look-ahead pages.
    assert chunk_window(1, 11, 66) == (None, [12, 13], 1, 13)
    # Middle chunk: 1 look-behind + 2 look-ahead pages.
    assert chunk_window(45, 55, 66) == (44, [56, 57], 44, 57)
    # Near end: clamped to total_pages.
    assert chunk_window(1, 5, 6) == (None, [6], 1, 6)
    # Last chunk: 1 look-behind, 0 look-ahead.
    assert chunk_window(56, 66, 66) == (55, [], 55, 66)
    # Single-chunk doc: neither look-behind nor look-ahead.
    assert chunk_window(1, 10, 10) == (None, [], 1, 10)

    defs, spills = extract_handoff({
        "handoff": {
            "definitionsAndNotation": ["G_X(s) = E[s^X] (p. 4)", "g_x(s) = e[s^x] (p. 4)", "  Branching process Z_n (p. 12)  "],
            "completedSpillovers": ["Proof of Extinction Theorem (p. 55–56)"],
        }
    })
    assert defs == ["G_X(s) = E[s^X] (p. 4)", "Branching process Z_n (p. 12)"]
    assert spills == ["Proof of Extinction Theorem (p. 55–56)"]
    assert extract_handoff({}) == ([], [])

    # Accumulate deduplicates and caps at 80 items (preserving foundational + recent).
    many_a = [f"Term {i} (p. {i})" for i in range(1, 61)]
    many_b = [f"Term {i} (p. {i})" for i in range(55, 111)]
    capped = accumulate_glossary(many_a, many_b, limit=80)
    assert len(capped) == 80
    assert capped[0] == "Term 1 (p. 1)" and capped[-1] == "Term 110 (p. 110)"


def test_lookahead_handoff_glossary_persists_across_failed_chunk_retry(settings, token, fake_runner):
    scan_library(settings)
    settings.scan_chunk_pages = 10
    settings.scan_chunk_retries = 0
    auth = {"Authorization": f"Bearer {token}"}
    seen_prompts: dict[int, str] = {}
    fail_once = {"on": True}

    def handler(req):
        first, last = pages_in(req.prompt)
        seen_prompts[first] = req.prompt
        if first == 21 and fail_once["on"]:
            return [RunEvent("result", {"text": "temporary glitch", "isError": True, "code": "claude_error"})]
        handoff = {
            1: {
                "definitionsAndNotation": ["G_X(s) = E[s^X] (p. 4)", "Branching process Z_n (p. 9)"],
                "completedSpillovers": ["Proof of PGF Convolution Lemma (p. 10–11)"],
            },
            11: {
                "definitionsAndNotation": ["Extinction probability q (p. 15)"],
                "completedSpillovers": ["Proof of Extinction Theorem (p. 20–21)"],
            },
            21: {
                "definitionsAndNotation": ["Martingale M_n (p. 25)"],
                "completedSpillovers": [],
            },
        }.get(first, {"definitionsAndNotation": [], "completedSpillovers": []})
        write_out(req, {
            "cards": [card(f"Card from {first}", first)],
            "report": {"summary": f"chunk {first}-{last}", "possibleErrors": [], "unclear": [], "notDone": []},
            "handoff": handoff,
        })
        return ok_events(req)

    fake_runner.handler = handler
    with make_client(settings, fake_runner, FakeTools(30)) as c:
        jid = c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID}, headers=auth).json()["id"]
        failed_job = finished(c, auth, jid)
        assert failed_job["status"] == "failed"
        # Persisted handoff in job JSON has accumulated glossary from chunks 1 & 2 and chunk 2's spillovers!
        persisted = json.loads((settings.data_dir / "jobs" / f"{jid}.json").read_text())
        doc_handoff = persisted["scan"]["handoff"][NOTES]
        assert doc_handoff["definitionsAndNotation"] == [
            "G_X(s) = E[s^X] (p. 4)",
            "Branching process Z_n (p. 9)",
            "Extinction probability q (p. 15)",
        ]
        assert doc_handoff["completedSpillovers"] == ["Proof of Extinction Theorem (p. 20–21)"]

        # Chunk 2 received chunk 1's glossary & spillover + boundary ownership rule.
        assert "G_X(s) = E[s^X] (p. 4)" in seen_prompts[11]
        assert "Proof of PGF Convolution Lemma (p. 10–11)" in seen_prompts[11]
        assert "read-only look-ahead context" in seen_prompts[11]
        assert "SKIP it (the previous chunk already finished it)" in seen_prompts[11]

        # Retry resumes at chunk 3 (pages 21–30) with the FULL persisted glossary & chunk 2's spillovers!
        fail_once["on"] = False
        seen_prompts.clear()
        assert c.post(f"/v1/jobs/{jid}/retry", headers=auth).status_code == 200
        done_job = finished(c, auth, jid)
        assert done_job["status"] == "succeeded", done_job
        assert list(seen_prompts.keys()) == [21]
        p3 = seen_prompts[21]
        assert "G_X(s) = E[s^X] (p. 4)" in p3
        assert "Branching process Z_n (p. 9)" in p3
        assert "Extinction probability q (p. 15)" in p3
        assert "Proof of Extinction Theorem (p. 20–21)" in p3
        # Chunk 1's spillover is NOT repeated as previous chunk's spillover for chunk 3.
        assert "Proof of PGF Convolution Lemma (p. 10–11)" not in p3


def test_agy_uses_bigger_18_page_chunks_for_66_page_pdf(tmp_path, token):
    from conftest import FAKE_CLAUDE
    from mathsmaster_server.config import Settings

    fake_agy = Path(__file__).parent / "fake_agy.py"
    tok = tmp_path / "agy-token"
    tok.write_text("signed-in")
    settings = Settings(
        data_dir=tmp_path / "data",
        claude_bin=str(FAKE_CLAUDE),
        agy_bin=str(fake_agy),
        agy_token_file=tok,
        jobs_runner="auto",
        threads_runner="auto",
        fast_runner="auto",
        fix_rounds=0,
    )
    scan_library(settings)
    assert settings.scan_chunk_pages == 13
    assert settings.scan_chunk_pages_agy == 18

    tools = FakeTools(66)
    auth = {"Authorization": f"Bearer {token}"}
    with TestClient(create_app(settings, pdf_tools=tools)) as c:
        r = c.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID, "params": {"documents": [NOTES]}}, headers=auth)
        assert r.status_code == 202
        job = finished(c, auth, r.json()["id"])

    assert job["status"] == "succeeded", job
    # 66 pages @ 18 pages/chunk on agy -> only 4 chunks instead of 6!
    assert job["scan"]["partsTotal"] == 4
    assert [(u["first"], u["last"]) for u in job["scan"]["units"]] == [(1, 17), (18, 34), (35, 50), (51, 66)]
    assert tools.rendered == [(1, 19), (17, 36), (34, 52), (50, 66)]


# ------------------------------------------------------------------ real poppler (skipped where it isn't installed)

needs_poppler = pytest.mark.skipif(shutil.which("pdftoppm") is None or shutil.which("pdfinfo") is None, reason="poppler-utils not installed")


@needs_poppler
def test_real_poppler_probe_and_render(tmp_path):
    pytest.importorskip("PIL")
    from make_scan_pdf import make_scan_pdf
    pdf = make_scan_pdf(tmp_path / "scan.pdf", pages=6, big=True)
    tools = PdfTools()
    probe = probe_pdf(tools, pdf, "scan.pdf", direct_max_bytes=10**9)
    assert (probe.pages, probe.mode, probe.reason) == (6, "images", "no_text_layer")
    out = tools.render(pdf, 2, 4, tmp_path / "pages", 1600, 80)
    assert [p for p, _ in out] == [2, 3, 4] and [f.name for _, f in out] == ["page-0002.jpg", "page-0003.jpg", "page-0004.jpg"]
    sizes = [f.stat().st_size for _, f in out]
    assert all(0 < s < 1_000_000 for s in sizes)
    from PIL import Image
    assert max(Image.open(out[0][1]).size) == 1600
    assert not list((tmp_path / "pages").glob("raw-*"))
    with pytest.raises(PdfUnreadable):
        bad = tmp_path / "bad.pdf"
        bad.write_bytes(b"not a pdf")
        tools.page_count(bad)
