"""Tests for POST /v1/sheets/detect-questions and GET /v1/status sheets capability."""

import base64
import json
import shutil
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from conftest import FAKE_CLAUDE
from mathsmaster_server.app import create_app
from mathsmaster_server.claude.runner import RunEvent
from mathsmaster_server.config import Settings
from mathsmaster_server.search_index import SearchIndex
from mathsmaster_server.sheets import (
    PageSpec,
    convert_detected_questions,
    normalize_page_size,
)

FAKE_AGY = Path(__file__).parent / "fake_agy.py"
TINY_JPG = base64.b64encode(b"\xff\xd8\xff\xe0fake-jpeg-bytes").decode()


def page(idx: int = 0, w: float = 595.0, h: float = 842.0, data: str = TINY_JPG, media_type: str = "image/jpeg") -> dict:
    return {"pageIndex": idx, "widthPt": w, "heightPt": h, "mediaType": media_type, "data": data}


def test_convert_detected_questions_clamps_sorts_and_filters():
    pages = {
        0: PageSpec(0, 595.0, 842.0, ".jpg", b"x"),
        1: PageSpec(1, 595.0, 842.0, ".jpg", b"x"),
    }
    raw = [
        {"number": 2, "label": "2*", "regions": [
            {"page": 1, "box": [100, 100, 200, 900]},
            {"page": 0, "box": [850, 95, 1050, 920]},  # yMax > 1000 clamped
        ]},
        {"number": 1, "label": "1.", "regions": [
            {"page": 0, "box": [200, 100, 300, 900]},
            {"page": 9, "box": [0, 0, 100, 100]},  # unknown page dropped
            {"page": 0, "box": [10, 10, 12, 12]},  # degenerate <5 dropped
        ]},
        {"number": 0, "regions": [{"page": 0, "box": [0, 0, 100, 100]}]},  # invalid question number dropped
    ]
    qs = convert_detected_questions(raw, pages)
    assert [q["number"] for q in qs] == [1, 2]
    assert qs[0]["label"] == "1."
    assert qs[0]["regions"] == [{"page": 0, "x": 59.5, "y": 168.4, "width": 476.0, "height": 84.2}]
    # Multi-page regions sorted by (page, y) and clamped to page bounds.
    assert [r["page"] for r in qs[1]["regions"]] == [0, 1]
    r0 = qs[1]["regions"][0]
    assert r0["y"] + r0["height"] <= 842.0 + 0.1


def test_detect_questions_endpoint_with_fake_runner(client, auth, fake_runner):
    seen_files = {}

    def handler(req):
        seen_files["names"] = sorted(p.name for p in Path(req.cwd).glob("page-*"))
        seen_files["schema"] = req.json_schema
        return [RunEvent("result", {
            "text": "{}",
            "isError": False,
            "structuredOutput": {
                "questions": [
                    {"number": 1, "label": "1.", "regions": [{"page": 0, "box": [198, 97, 286, 911]}]},
                ]
            },
        })]

    fake_runner.handler = handler
    r = client.post("/v1/sheets/detect-questions", json={"filename": "V+M ES1.pdf", "pages": [page(0)]}, headers=auth)
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["provider"] == "fake" and body["model"] == "claude-sonnet-5-5" and isinstance(body["durationMs"], int)
    assert len(body["questions"]) == 1
    q = body["questions"][0]
    assert q["number"] == 1 and q["label"] == "1."
    reg = q["regions"][0]
    assert reg["page"] == 0 and abs(reg["x"] - 57.7) < 0.5 and abs(reg["y"] - 166.7) < 0.5
    assert seen_files["names"] == ["page-00.jpg"] and seen_files["schema"] is not None

    # Status advertises sheets.aiDetect
    st = client.get("/v1/status", headers=auth).json()
    assert st["sheets"] == {"aiDetect": True, "provider": "fake"}


def test_detect_questions_validation_and_auth(client, auth):
    # Requires auth
    assert client.post("/v1/sheets/detect-questions", json={"filename": "a.pdf", "pages": [page(0)]}).status_code == 401
    # Too many pages (>40) -> 422
    assert client.post("/v1/sheets/detect-questions", json={"filename": "a.pdf", "pages": [page(i) for i in range(41)]}, headers=auth).status_code == 422
    # Duplicate pageIndex -> 400
    r = client.post("/v1/sheets/detect-questions", json={"filename": "a.pdf", "pages": [page(0), page(0)]}, headers=auth)
    assert r.status_code == 400 and r.json()["error"]["code"] == "duplicate_page"
    # Unsupported mediaType -> 400
    r = client.post("/v1/sheets/detect-questions", json={"filename": "a.pdf", "pages": [page(0, media_type="image/gif")]}, headers=auth)
    assert r.status_code == 400 and r.json()["error"]["code"] == "bad_attachment"
    # Invalid base64 -> 400
    r = client.post("/v1/sheets/detect-questions", json={"filename": "a.pdf", "pages": [page(0, data="not-base64!!!")]}, headers=auth)
    assert r.status_code == 400 and r.json()["error"]["code"] == "bad_attachment"
    # Over 35 MB total -> 413
    big = base64.b64encode(b"x" * (10 * 1024 * 1024)).decode()
    r = client.post("/v1/sheets/detect-questions", json={"filename": "a.pdf", "pages": [page(i, data=big) for i in range(4)]}, headers=auth)
    assert r.status_code == 413 and r.json()["error"]["code"] == "too_large"


def test_detect_questions_end_to_end_with_agy_and_claude_subprocesses(tmp_path, token):
    tok = tmp_path / "agy-token"
    tok.write_text("signed-in")
    settings = Settings(
        data_dir=tmp_path / "data",
        claude_bin=str(FAKE_CLAUDE),
        agy_bin=str(FAKE_AGY),
        agy_token_file=tok,
        fast_runner="auto",
    )
    auth = {"Authorization": f"Bearer {token}"}
    with TestClient(create_app(settings)) as c:
        r = c.post("/v1/sheets/detect-questions", json={"filename": "V+M ES1.pdf", "pages": [page(0), page(1)]}, headers=auth)
        assert r.status_code == 200, r.text
        data = r.json()
        assert data["provider"] == "agy" and data["model"] == "gemini-4-hydrogen-low"
        assert [q["number"] for q in data["questions"]] == [1, 2]
        assert len(data["questions"][1]["regions"]) == 2

    # Remove agy token -> auto falls back to claude subprocess cleanly.
    tok.unlink()
    with TestClient(create_app(settings)) as c:
        r = c.post("/v1/sheets/detect-questions", json={"filename": "V+M ES1.pdf", "pages": [page(0)]}, headers=auth)
        assert r.status_code == 200, r.text
        data = r.json()
        assert data["provider"] == "claude" and data["model"] == "claude-sonnet-5-5"
        assert data["questions"][0]["number"] == 1


def test_normalize_page_size_matches_swift_a4_rule():
    # Oversized portrait Quartz scan -> A4 short edge 595.276 pt
    w, h = normalize_page_size(1750.0, 2558.0)
    assert w == 595.276
    assert abs(h - 870.1) < 0.05
    # Oversized landscape scan -> A4 short edge on height
    lw, lh = normalize_page_size(2558.0, 1750.0)
    assert lh == 595.276
    assert abs(lw - 870.1) < 0.05
    # Standard sizes stay unchanged
    assert normalize_page_size(595.276, 841.89) == (595.276, 841.89)
    assert normalize_page_size(612.0, 792.0) == (612.0, 792.0)


def test_handwritten_script_forces_full_width_and_batches_18_pages(client, auth, fake_runner):
    batches_seen: list[list[str]] = []
    prompts_seen: list[str] = []

    def handler(req):
        names = sorted(p.name for p in Path(req.cwd).glob("page-*"))
        batches_seen.append(names)
        prompts_seen.append(req.prompt)
        # Return questions spanning batch boundaries (Q3 continues from page 7 into page 8)
        first_idx = int(names[0].split("-")[1].split(".")[0])
        if first_idx == 0:
            qs = [
                {"number": 1, "label": "2024 P1 3F", "regions": [{"page": 0, "box": [100, 150, 900, 850]}]},
                {"number": 3, "label": "3.", "regions": [{"page": 7, "box": [200, 120, 950, 880]}]},
            ]
        elif first_idx == 8:
            qs = [
                {"number": 3, "label": "3.", "regions": [{"page": 8, "box": [50, 140, 600, 820]}]},
            ]
        else:
            qs = [
                {"number": 6, "label": "6.", "regions": [{"page": 17, "box": [100, 100, 800, 900]}]},
            ]
        return [RunEvent("result", {"text": "{}", "isError": False, "structuredOutput": {"questions": qs}})]

    fake_runner.handler = handler
    pages = [page(i, w=1750.0, h=2558.0) for i in range(18)]
    r = client.post(
        "/v1/sheets/detect-questions",
        json={
            "filename": "DEs ES4 Marked.pdf",
            "mode": "handwritten_script",
            "expectedQuestions": [{"number": 1, "label": "1."}, {"number": 3, "label": "3."}, {"number": 6, "label": "6."}],
            "pages": pages,
        },
        headers=auth,
    )
    assert r.status_code == 200, r.text
    body = r.json()
    # 18 pages split into 3 batches: 8 + 8 + 2
    assert sorted(len(b) for b in batches_seen) == [2, 8, 8]
    assert all("xMin = 0" in p and "Expected questions" in p for p in prompts_seen)
    assert [q["number"] for q in body["questions"]] == [1, 3, 6]
    assert body["questions"][0]["label"] == "2024 P1 3F"
    # Full-width x=0..widthPt (normalized from 1750 -> 595.3) even though fake runner returned xMin=150..xMax=850
    q1_reg = body["questions"][0]["regions"][0]
    assert q1_reg["x"] == 0.0 and abs(q1_reg["width"] - 595.3) < 0.2
    # Q3 merged across batch boundary (page 7 and page 8)
    assert [reg["page"] for reg in body["questions"][1]["regions"]] == [7, 8]


def _make_pdf_bytes(num_pages: int = 2, w: float = 1750.0, h: float = 2558.0) -> bytes:
    import io
    from pypdf import PdfWriter

    writer = PdfWriter()
    for _ in range(num_pages):
        writer.add_blank_page(width=w, height=h)
    buf = io.BytesIO()
    writer.write(buf)
    return buf.getvalue()


@pytest.mark.skipif(shutil.which("pdftoppm") is None, reason="pdftoppm not installed")
def test_detect_questions_pdf_endpoint(client, auth, fake_runner):
    def handler(req):
        return [RunEvent("result", {
            "text": "{}",
            "isError": False,
            "structuredOutput": {
                "questions": [
                    {"number": 1, "label": "1.", "regions": [{"page": 0, "box": [100, 100, 900, 900]}]},
                    {"number": 2, "label": "2.", "regions": [{"page": 1, "box": [50, 120, 800, 880]}]},
                ]
            },
        })]

    fake_runner.handler = handler
    pdf_bytes = _make_pdf_bytes(num_pages=2, w=1750.0, h=2558.0)
    r = client.post(
        "/v1/sheets/detect-questions-pdf",
        files={"file": ("Analysis ES1 Marked.pdf", pdf_bytes, "application/pdf")},
        data={
            "mode": "handwritten_script",
            "expected_questions_json": json.dumps([{"number": 1, "label": "1."}, {"number": 2, "label": "2."}]),
        },
        headers=auth,
    )
    assert r.status_code == 200, r.text
    body = r.json()
    assert [q["number"] for q in body["questions"]] == [1, 2]
    # Oversized 1750x2558 PDF was normalized to A4 short-edge 595.276 and full-width in handwritten_script mode
    assert body["questions"][0]["regions"][0]["x"] == 0.0
    assert abs(body["questions"][0]["regions"][0]["width"] - 595.3) < 0.2

    # Bad expected_questions_json -> 400
    r_bad = client.post(
        "/v1/sheets/detect-questions-pdf",
        files={"file": ("a.pdf", pdf_bytes, "application/pdf")},
        data={"expected_questions_json": "{not-a-list}"},
        headers=auth,
    )
    assert r_bad.status_code == 400 and r_bad.json()["error"]["code"] == "bad_expected_questions"

    # Empty PDF upload -> 400
    r_empty = client.post(
        "/v1/sheets/detect-questions-pdf",
        files={"file": ("empty.pdf", b"", "application/pdf")},
        headers=auth,
    )
    assert r_empty.status_code == 400 and r_empty.json()["error"]["code"] == "bad_pdf"


def test_detect_questions_pdf_endpoint_with_stub_renderer(client, auth, fake_runner, monkeypatch):
    import mathsmaster_server.sheets as sheets_mod

    def fake_render(pdf_path, *, max_pages=sheets_mod.MAX_SHEET_PAGES, long_edge=1200):
        sizes = sheets_mod._read_pdf_page_sizes(pdf_path)
        return [
            {"pageIndex": i, "widthPt": w, "heightPt": h, "mediaType": "image/jpeg", "data": TINY_JPG}
            for i, (w, h) in enumerate(sizes)
        ]

    monkeypatch.setattr(sheets_mod, "render_pdf_to_sheet_pages", fake_render)

    def handler(req):
        return [RunEvent("result", {
            "text": "{}",
            "isError": False,
            "structuredOutput": {
                "questions": [
                    {"number": 1, "label": "2024 P1 3F", "regions": [{"page": 0, "box": [120, 180, 880, 820]}]},
                    {"number": 2, "label": "2.", "regions": [{"page": 1, "box": [60, 100, 750, 900]}]},
                ]
            },
        })]

    fake_runner.handler = handler
    pdf_bytes = _make_pdf_bytes(num_pages=2, w=1750.0, h=2558.0)
    r = client.post(
        "/v1/sheets/detect-questions-pdf",
        files={"file": ("Analysis Revision Supo Marked.pdf", pdf_bytes, "application/pdf")},
        data={
            "mode": "handwritten_script",
            "expected_questions_json": json.dumps([{"number": 1, "label": "1."}]),
        },
        headers=auth,
    )
    assert r.status_code == 200, r.text
    body = r.json()
    assert [q["number"] for q in body["questions"]] == [1, 2]
    assert body["questions"][0]["label"] == "2024 P1 3F"
    assert body["questions"][0]["regions"][0]["x"] == 0.0
    assert abs(body["questions"][0]["regions"][0]["width"] - 595.3) < 0.2

    # Validation checks also run unconditionally
    r_bad = client.post(
        "/v1/sheets/detect-questions-pdf",
        files={"file": ("a.pdf", pdf_bytes, "application/pdf")},
        data={"expected_questions_json": "{not-a-list}"},
        headers=auth,
    )
    assert r_bad.status_code == 400 and r_bad.json()["error"]["code"] == "bad_expected_questions"

    r_empty = client.post(
        "/v1/sheets/detect-questions-pdf",
        files={"file": ("empty.pdf", b"", "application/pdf")},
        headers=auth,
    )
    assert r_empty.status_code == 400 and r_empty.json()["error"]["code"] == "bad_pdf"


def test_search_index_recognises_supo_docs_and_other_documents(tmp_path):
    mirror = tmp_path / "mirror"
    course = mirror / "Courses" / "Analysis I"
    supo_dir = course / "Example sheets" / "Supo docs"
    other_dir = course / "Other documents"
    supo_dir.mkdir(parents=True)
    other_dir.mkdir(parents=True)
    (course / "course.json").write_text(json.dumps({"id": "c-1", "name": "Analysis I"}))

    # Minimal valid PDFs with text via reportlab or pypdf? Use fake _extract_pdf_pages monkeypatch or simple PDF content stream.
    def _pdf_with_text(text: str) -> bytes:
        content = f"BT /F1 12 Tf 72 720 Td ({text}) Tj ET".encode()
        objs = [
            b"1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n",
            b"2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n",
            b"3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >> endobj\n",
            b"4 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\n",
            f"5 0 obj << /Length {len(content)} >> stream\n".encode() + content + b"\nendstream endobj\n",
        ]
        out = bytearray(b"%PDF-1.4\n")
        offsets = []
        for obj in objs:
            offsets.append(len(out))
            out.extend(obj)
        xref = len(out)
        out.extend(f"xref\n0 {len(objs) + 1}\n0000000000 65535 f \n".encode())
        for off in offsets:
            out.extend(f"{off:010d} 00000 n \n".encode())
        out.extend(f"trailer << /Size {len(objs) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode())
        return bytes(out)

    (supo_dir / "Analysis ES1 Ashton Notes.pdf").write_bytes(_pdf_with_text("Bolzano Weierstrass supervisor lemma"))
    (other_dir / "Practice Integrals Sheet.pdf").write_bytes(_pdf_with_text("Gaussian integral substitution"))

    idx = SearchIndex(mirror, tmp_path / "search.sqlite")
    stats = idx.reindex(incremental=False)
    assert stats["pdfPages"] == 2
    hits_supo = idx.search(["Bolzano"], filter="notesAndSheets")
    assert len(hits_supo) == 1 and hits_supo[0]["document_kind"] == "courseDocument"
    hits_other = idx.search(["Gaussian"], filter="notesAndSheets")
    assert len(hits_other) == 1 and hits_other[0]["document_kind"] == "courseDocument"
