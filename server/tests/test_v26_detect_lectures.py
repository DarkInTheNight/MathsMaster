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

    marker = {}

    def marker_ys(self, pdf, pages):
        return {p: {n: y} for (p, n), y in self.marker.items() if p in pages}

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
                       {"page": 5, "number": 2, "title": "Postulates", "confidence": 0.9}])  # invented titles are ignored
    fake_runner.handler = handler
    with make_client(settings, fake_runner, FakeTools(8, typed=range(1, 9))) as c:
        r = post(c, auth)
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["method"] == "text" and body["page_count"] == 8
    assert body["lectures"] == [
        {"number": 1, "title": "Lecture 1", "start_page": 1, "end_page": 4, "start_y": 0.0, "end_y": 1.0, "confidence": 0.95},
        {"number": 2, "title": "Lecture 2", "start_page": 5, "end_page": 8, "start_y": 0.0, "end_y": 1.0, "confidence": 0.9}]
    assert "[page 1] Lecture 1: Heading" in prompts[0] and "Quantum" not in prompts[0] and "QM" in prompts[0]


def test_vision_full_pages_and_batches(settings, fake_runner, auth):
    calls = []

    def handler(req):
        import re
        sheets = [Path(req.cwd) / n for n in re.findall(r"- (sheet-\d+\.jpg):", req.prompt)]
        calls.append([(p.name, Image.open(p).size) for p in sheets])
        assert "ANYWHERE" in req.prompt and "NOT divided by topic" in req.prompt
        return answer([{"page": 1, "number": 1}] if len(calls) == 1 else [{"page": 30, "number": 2, "confidence": 0.8}])
    fake_runner.handler = handler
    tools = FakeTools(60)
    with make_client(settings, fake_runner, tools) as c:
        r = post(c, auth)
    body = r.json()
    assert r.status_code == 200 and body["method"] == "vision"
    # 60 pages -> 15 sheets of 4 full pages (2x2) -> 8 AI calls of <=2 sheets
    assert len(calls) == 8 and sorted(len(x) for x in calls) == [1] + [2] * 7
    # 2x2 of FULL pages: 900-wide tiles, each ~1270 tall -> sheet is >1800 wide and >2500 tall
    assert all(w > 1800 and h > 2500 for call in calls for _n, (w, h) in call[:1] if len(call) == 2 or True)
    assert [l["start_page"] for l in body["lectures"]] == [1, 30]
    assert [l["title"] for l in body["lectures"]] == ["Lecture 1", "Lecture 2"]
    assert body["lectures"][-1]["end_page"] == 60


def test_gap_recovery_targets_only_gap_pages(settings, fake_runner, auth):
    import re
    first, recovery = [], []

    def handler(req):
        if "missing lecture markers" in req.prompt:
            lo, hi = map(int, re.search(r"on pages (\d+)–(\d+)", req.prompt).groups())
            recovery.append((lo, hi, req.prompt))
            return answer([{"page": 7, "number": 3}, {"page": 9, "number": 99}])  # 99 was not asked for
        first.append(req.prompt)
        return answer([{"page": 1, "number": 1}, {"page": 5, "number": 2}, {"page": 9, "number": 4}])
    fake_runner.handler = handler
    tools = FakeTools(12)
    with make_client(settings, fake_runner, tools) as c:
        body = post(c, auth).json()
    assert len(recovery) == 1 and recovery[0][:2] == (5, 9) and '"Lecture 3"' in recovery[0][2]
    assert (5, 6) in tools.rendered and (1, 4) in tools.rendered  # gap pages re-rendered in 2-page sheets
    assert [(l["number"], l["title"], l["start_page"], l["end_page"]) for l in body["lectures"]] == [
        (1, "Lecture 1", 1, 4), (2, "Lecture 2", 5, 6), (3, "Lecture 3", 7, 8), (4, "Lecture 4", 9, 12)]


def test_no_recovery_when_complete(settings, fake_runner, auth):
    fake_runner.handler = lambda req: answer([{"page": 1, "number": 1}, {"page": 3, "number": 2}])
    n_before = len(fake_runner.requests)
    with make_client(settings, fake_runner, FakeTools(4)) as c:
        post(c, auth)
    assert all("missing lecture markers" not in r.prompt for r in fake_runner.requests[n_before:])


def test_same_page_lectures_kept():
    out = lectures.normalize_starts([{"page": 1, "number": 1}, {"page": 4, "number": 2}, {"page": 4, "number": 3},
                                     {"page": 6, "number": 4}], 8)
    assert [(l["number"], l["start_page"], l["end_page"]) for l in out] == [
        (1, 1, 3), (2, 4, 4), (3, 4, 5), (4, 6, 8)]
    assert all(l["end_page"] >= l["start_page"] for l in out)


def test_missing_gaps():
    ms = [{"number": 1, "page": 1}, {"number": 4, "page": 9}, {"number": 6, "page": 12}]
    assert lectures.missing_gaps(ms, 20) == [([2, 3], 1, 9), ([5], 9, 12)]


def test_hybrid(settings, fake_runner, auth):
    fake_runner.handler = lambda req: answer([{"page": 1}])
    with make_client(settings, fake_runner, FakeTools(10, typed=range(1, 4))) as c:
        r = post(c, auth)
    assert r.json()["method"] == "hybrid" and len(fake_runner.requests) == 2


def test_contact_sheet_dimensions(tmp_path):
    tiles = []
    for p in (3, 4, 5, 6):
        f = tmp_path / f"{p}.jpg"
        Image.new("RGB", (700, 990), "white").save(f)
        tiles.append((p, f))
    out = lectures.make_contact_sheet(tiles, tmp_path / "s.jpg")
    with Image.open(out) as im:  # full pages (not top halves), 2 columns x 2 rows
        assert im.width == 2 * 900 + 18 and im.height > 2 * 1200


def test_normalize_ranges():
    out = lectures.normalize_starts([
        {"page": 9, "number": 3, "confidence": 0.7},
        {"page": 4, "number": 2, "confidence": 0.9},
        {"page": 4, "number": 2, "confidence": 0.1},
        {"page": 2, "number": 5},  # out of order with its number -> dropped
        {"page": 99, "number": 9}, {"page": "x"}, "junk"], 12)
    assert out[0]["start_page"] == 1 and out[-1]["end_page"] == 12
    assert [l["number"] for l in out] == [2, 3]
    assert [l["title"] for l in out] == ["Lecture 2", "Lecture 3"]


def test_normalize_titles_never_invented():
    out = lectures.normalize_starts([{"page": 1, "number": 1, "title": "Topic"}, {"page": 3, "number": 2, "title": "T"}], 5)
    assert [l["title"] for l in out] == ["Lecture 1", "Lecture 2"] and out[1]["end_page"] == 5


def test_malformed_output_falls_back_to_single_lecture(settings, fake_runner, auth):
    fake_runner.handler = lambda req: [RunEvent("result", {"text": "sorry, no idea", "isError": False})]
    with make_client(settings, fake_runner, FakeTools(5, typed=range(1, 6))) as c:
        r = post(c, auth)
    assert r.status_code == 200
    assert r.json()["lectures"] == [{"number": 1, "title": "Lecture 1", "start_page": 1, "end_page": 5, "start_y": 0.0, "end_y": 1.0, "confidence": 0.3}]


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
    fake_runner.handler = lambda req: answer([{"page": 1, "number": 1, "confidence": 0.9}])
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


def test_mid_page_split_shares_page():
    out = lectures.normalize_starts([{"page": 1, "number": 1}, {"page": 5, "number": 2, "y": 0.44},
                                     {"page": 9, "number": 3, "y": 0.62}], 12)
    assert [(l["start_page"], l["start_y"], l["end_page"], l["end_y"]) for l in out] == [
        (1, 0.0, 5, 0.44), (5, 0.44, 9, 0.62), (9, 0.62, 12, 1.0)]


def test_top_of_page_split_ends_previous_page():
    out = lectures.normalize_starts([{"page": 1, "number": 1}, {"page": 5, "number": 2, "y": 0.05}], 8)
    assert (out[0]["end_page"], out[0]["end_y"]) == (4, 1.0) and (out[1]["start_page"], out[1]["start_y"]) == (5, 0.0)


def test_same_page_consecutive_lectures_ordered():
    out = lectures.normalize_starts([{"page": 1, "number": 1}, {"page": 3, "number": 2, "y": 0.3},
                                     {"page": 3, "number": 3, "y": 0.7}, {"page": 3, "number": 4, "y": 0.72}], 6)
    for l in out:
        assert l["start_page"] < l["end_page"] or 0.0 <= l["start_y"] < l["end_y"] <= 1.0
    assert (out[1]["start_page"], out[1]["end_page"], out[1]["start_y"], out[1]["end_y"]) == (3, 3, 0.3, 0.7)
    assert out[3]["end_y"] == 1.0 and out[3]["end_page"] == 6 and out[2]["end_y"] > out[2]["start_y"]


def test_y_clamped_and_missing_defaults():
    out = lectures.normalize_starts([{"page": 1, "number": 1}, {"page": 2, "number": 2, "y": 7},
                                     {"page": 4, "number": 3, "y": None}, {"page": 5, "number": 4, "y": "x"}], 6)
    assert out[1]["start_y"] == 0.95 and out[1]["end_page"] == 4 - 1 and out[2]["start_y"] == 0.0
    assert out[0]["end_y"] == 0.95 and out[-1]["end_y"] == 1.0


def test_ruler_overlay_drawn(tmp_path):
    f = tmp_path / "p.jpg"
    Image.new("RGB", (700, 990), "white").save(f)
    out = lectures.make_contact_sheet([(1, f)], tmp_path / "s.jpg", cols=1)
    with Image.open(out) as im:
        px = im.load()
        y0 = 6 + lectures.HEADER_H
        ty = y0 + round(0.3 * 1270)  # tile scaled to 900 wide -> 1273 tall
        assert any(px[6 + dx, ty + dy][1] < 120 for dx in range(1, 15) for dy in range(-3, 4))


def test_vision_prompt_asks_for_y_and_returns_it(settings, fake_runner, auth):
    prompts = []

    def handler(req):
        prompts.append(req.prompt)
        return answer([{"page": 1, "number": 1}, {"page": 2, "number": 2, "y": 0.42}])
    fake_runner.handler = handler
    with make_client(settings, fake_runner, FakeTools(3)) as c:
        body = post(c, auth).json()
    assert '"y"' in prompts[0] and "0.9" in prompts[0] and "JUST ABOVE" in prompts[0]
    assert body["lectures"][0]["end_page"] == 2 and body["lectures"][0]["end_y"] == 0.42
    assert body["lectures"][1]["start_y"] == 0.42


def test_text_path_uses_text_layer_y(settings, fake_runner, auth):
    fake_runner.handler = lambda req: answer([{"page": 1, "number": 1, "y": 0.9}, {"page": 2, "number": 2, "y": 0.9}])
    tools = FakeTools(3, typed=range(1, 4))
    tools.marker = {(2, 2): 0.5}
    with make_client(settings, fake_runner, tools) as c:
        body = post(c, auth).json()
    assert body["lectures"][1]["start_y"] == 0.485 and body["lectures"][0]["end_y"] == 0.485
    assert body["lectures"][0]["start_y"] == 0.0
