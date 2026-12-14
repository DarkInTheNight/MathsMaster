"""v0.26: POST /v1/notes/detect-lectures (typed, scanned/handwritten and hybrid PDFs)."""
from pathlib import Path

import pytest
from fastapi.testclient import TestClient
from PIL import Image

from mathsmaster_server import lectures
from mathsmaster_server.app import create_app
from mathsmaster_server.claude.runner import RunEvent
from mathsmaster_server.claude.scan import PdfTools

PDF = b"%PDF-1.4 fake"


class FakeTools(PdfTools):
    def __init__(self, pages, typed=()):
        super().__init__()
        self.pages, self.typed = pages, set(typed)
        self.rendered = []

    def page_count(self, pdf):
        return self.pages

    def all_text(self, pdf, pages):
        return [f"Lecture {p}: Heading\n" + "body text of the page " * 10 if p in self.typed else "" for p in range(1, pages + 1)]

    def render(self, pdf, first, last, out_dir, long_edge, quality):
        self.rendered.append((first, last))
        out_dir.mkdir(parents=True, exist_ok=True)
        out = []
        for p in range(first, last + 1):
            f = out_dir / f"page-{p:04d}.jpg"
            Image.new("RGB", (700, 990), "white").save(f, "JPEG")
            out.append((p, f))
        return out


def make_client(settings, fake_runner, tools):
    return TestClient(create_app(settings, runner=fake_runner, pdf_tools=tools))


def post(c, auth, data=PDF, course="QM"):
    return c.post("/v1/notes/detect-lectures", headers=auth, files={"file": ("n.pdf", data, "application/pdf")},
                  data={"course_name": course})


def answer(starts):
    return [RunEvent("result", {"text": "{}", "isError": False, "structuredOutput": {"starts": starts}})]


def test_text_mode(settings, fake_runner, token, auth):
    prompts = []

    def handler(req):
        prompts.append(req.prompt)
        return answer([{"page": 1, "number": 1, "title": "Intro", "confidence": 0.95},
                       {"page": 5, "number": 2, "title": "Postulates", "confidence": 0.9}])
    fake_runner.handler = handler
    with make_client(settings, fake_runner, FakeTools(8, typed=range(1, 9))) as c:
        r = post(c, auth)
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["method"] == "text" and body["page_count"] == 8
    assert body["lectures"] == [
        {"number": 1, "title": "Intro", "start_page": 1, "end_page": 4, "confidence": 0.95},
        {"number": 2, "title": "Postulates", "start_page": 5, "end_page": 8, "confidence": 0.9}]
    assert "[page 1] Lecture 1: Heading" in prompts[0] and "Quantum" not in prompts[0] and "QM" in prompts[0]


def test_vision_batches_and_contact_sheets(settings, fake_runner, auth):
    calls = []

    def handler(req):
        import re
        sheets = [Path(req.cwd) / n for n in re.findall(r"- (sheet-\d+\.jpg):", req.prompt)]
        calls.append([(p.name, Image.open(p).size) for p in sheets])
        return answer([{"page": 1, "title": "A"}] if len(calls) == 1 else [{"page": 30, "number": 4, "title": "B", "confidence": 0.8}])
    fake_runner.handler = handler
    tools = FakeTools(60)
    with make_client(settings, fake_runner, tools) as c:
        r = post(c, auth)
    body = r.json()
    assert r.status_code == 200 and body["method"] == "vision"
    # 60 pages -> 8 sheets of <=8 pages -> 3 AI calls (3+3+2 sheets)
    assert len(calls) == 3 and sorted(len(x) for x in calls) == [2, 3, 3]
    assert all(w > 1400 and h > 800 for call in calls for _n, (w, h) in call)
    assert [l["start_page"] for l in body["lectures"]] == [1, 30]
    assert body["lectures"][-1]["end_page"] == 60


def test_hybrid(settings, fake_runner, auth):
    fake_runner.handler = lambda req: answer([{"page": 1}])
    with make_client(settings, fake_runner, FakeTools(10, typed=range(1, 4))) as c:
        r = post(c, auth)
    assert r.json()["method"] == "hybrid" and len(fake_runner.requests) == 2


def test_contact_sheet_dimensions(tmp_path):
    tiles = []
    for p in (3, 4, 5):
        f = tmp_path / f"{p}.jpg"
        Image.new("RGB", (700, 990), "white").save(f)
        tiles.append((p, f))
    out = lectures.make_contact_sheet(tiles, tmp_path / "s.jpg")
    with Image.open(out) as im:
        assert im.width == 2 * 700 + 18 and im.height > 2 * 400


def test_normalize_ranges():
    out = lectures.normalize_starts([
        {"page": 9, "number": 3, "title": "C", "confidence": 0.7},
        {"page": 4, "number": 2, "title": "B", "confidence": 0.9},
        {"page": 4, "number": 2, "title": "B dup", "confidence": 0.1},
        {"page": 99, "number": 9}, {"page": "x"}, "junk"], 12)
    assert out[0]["start_page"] == 1 and out[-1]["end_page"] == 12
    for a, b in zip(out, out[1:]):
        assert a["end_page"] == b["start_page"] - 1
    assert [l["number"] for l in out] == list(range(1, len(out) + 1))  # first number isn't 1 -> renumbered


def test_normalize_keeps_increasing_numbers_and_fills_titles():
    out = lectures.normalize_starts([{"page": 1, "number": 1}, {"page": 3, "number": 2, "title": "T"}], 5)
    assert out[0]["title"] == "Lecture 1" and out[1]["title"] == "T" and out[1]["end_page"] == 5


def test_malformed_output_falls_back_to_single_lecture(settings, fake_runner, auth):
    fake_runner.handler = lambda req: [RunEvent("result", {"text": "sorry, no idea", "isError": False})]
    with make_client(settings, fake_runner, FakeTools(5, typed=range(1, 6))) as c:
        r = post(c, auth)
    assert r.status_code == 200
    assert r.json()["lectures"] == [{"number": 1, "title": "Lecture 1", "start_page": 1, "end_page": 5, "confidence": 0.3}]


def test_auth_and_bad_pdf(settings, fake_runner, auth):
    with make_client(settings, fake_runner, FakeTools(3, typed=range(1, 4))) as c:
        assert c.post("/v1/notes/detect-lectures", files={"file": ("n.pdf", PDF)}).status_code == 401
        r = post(c, auth, data=b"hello")
        assert r.status_code == 400 and r.json()["error"]["code"] == "bad_pdf"
        assert any(p.endswith("/v1/notes/detect-lectures") for p in [x.path for x in c.app.routes])


def test_large_pdf_beyond_json_cap_is_accepted(settings, fake_runner, auth):
    """A PDF bigger than the 40 MB JSON body cap must not be rejected by the body-limit middleware."""
    assert settings.max_json_body_bytes == 40 * 1024 * 1024
    big = PDF + b"\0" * (41 * 1024 * 1024)
    fake_runner.handler = lambda req: answer([{"page": 1, "number": 1, "title": "A", "confidence": 0.9}])
    with make_client(settings, fake_runner, FakeTools(3, typed=range(1, 4))) as c:
        r = post(c, auth, data=big)
        assert r.status_code == 200, r.text


def test_upload_limit_enforced_and_tempfile_cleaned(settings, fake_runner, auth, tmp_path, monkeypatch):
    import tempfile
    seen = []
    real = tempfile.TemporaryDirectory

    class Spy(real):
        def __init__(self, *a, **k):
            super().__init__(*a, **k)
            seen.append(self.name)

    monkeypatch.setattr(tempfile, "TemporaryDirectory", Spy)
    small = settings.model_copy(update={"max_upload_mb": 1}) if hasattr(settings, "model_copy") else settings
    if small is settings:
        import dataclasses
        small = dataclasses.replace(settings, max_upload_mb=1)
    with make_client(small, fake_runner, FakeTools(3, typed=range(1, 4))) as c:
        r = post(c, auth, data=PDF + b"\0" * (2 * 1024 * 1024))
        assert r.status_code == 413 and r.json()["error"]["code"] == "too_large"
    import os
    assert seen and not any(os.path.exists(p) for p in seen)
