"""Tests for POST /v1/sheets/detect-questions and GET /v1/status sheets capability."""

import base64
from pathlib import Path

from fastapi.testclient import TestClient

from conftest import FAKE_CLAUDE
from mathsmaster_server.app import create_app
from mathsmaster_server.claude.runner import RunEvent
from mathsmaster_server.config import Settings
from mathsmaster_server.sheets import PageSpec, convert_detected_questions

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
    # Too many pages (>12) -> 422
    assert client.post("/v1/sheets/detect-questions", json={"filename": "a.pdf", "pages": [page(i) for i in range(13)]}, headers=auth).status_code == 422
    # Duplicate pageIndex -> 400
    r = client.post("/v1/sheets/detect-questions", json={"filename": "a.pdf", "pages": [page(0), page(0)]}, headers=auth)
    assert r.status_code == 400 and r.json()["error"]["code"] == "duplicate_page"
    # Unsupported mediaType -> 400
    r = client.post("/v1/sheets/detect-questions", json={"filename": "a.pdf", "pages": [page(0, media_type="image/gif")]}, headers=auth)
    assert r.status_code == 400 and r.json()["error"]["code"] == "bad_attachment"
    # Invalid base64 -> 400
    r = client.post("/v1/sheets/detect-questions", json={"filename": "a.pdf", "pages": [page(0, data="not-base64!!!")]}, headers=auth)
    assert r.status_code == 400 and r.json()["error"]["code"] == "bad_attachment"
    # Over 15 MB total -> 413
    big = base64.b64encode(b"x" * (8 * 1024 * 1024)).decode()
    r = client.post("/v1/sheets/detect-questions", json={"filename": "a.pdf", "pages": [page(0, data=big), page(1, data=big)]}, headers=auth)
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
