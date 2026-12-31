"""Tests for Question AI Chat (`/v1/sheets/question-chat/*`), 4-mode supervisor prompt,
gap theory card synthesis (`generateMissingCards`), and `theory/` workspace skip."""

from __future__ import annotations

import base64
import json
from pathlib import Path

from fastapi.testclient import TestClient

from mathsmaster_server.app import create_app
from mathsmaster_server.claude.runner import ClaudeRunner, RunEvent, RunRequest
from mathsmaster_server.claude.workspace import SKIP_DIRS
from mathsmaster_server.config import Settings
from mathsmaster_server.question_chat import (
    UNASSIGNED_COURSE_ID,
    extract_inline_blocks,
    question_chat_prompt,
)
from mathsmaster_server.solutions import prepare_solutions_prompt
from mathsmaster_server.study import HINT_LEVEL_GUIDANCE, sheet_theory_prompt

TINY_PNG_B64 = base64.b64encode(
    b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde"
    b"\x00\x00\x00\x0cIDATx\x9cc\xf8\xff\xff?\x00\x05\xfe\x02\xfeA\xe2\x1b\x9d\x00\x00\x00\x00IEND\xaeB`\x82"
).decode("ascii")


class CapturingRunner(ClaudeRunner):
    def __init__(self, reply_text: str | list[str]):
        self.replies = [reply_text] if isinstance(reply_text, str) else list(reply_text)
        self.requests: list[RunRequest] = []

    def available(self) -> bool:
        return True

    async def run(self, req: RunRequest):
        self.requests.append(req)
        idx = min(len(self.requests) - 1, len(self.replies) - 1)
        text = self.replies[idx]
        yield RunEvent("session", {"sessionId": req.session_id})
        yield RunEvent("status", {"text": "Thinking"})
        yield RunEvent("delta", {"text": text})
        yield RunEvent("result", {"text": text, "sessionId": req.session_id, "durationMs": 42, "numTurns": 1})


def _make_client(tmp_path: Path, runner: ClaudeRunner) -> tuple[TestClient, dict[str, str], Settings]:
    settings = Settings(data_dir=tmp_path, claude_runner="fake")
    app = create_app(settings, runner=runner)
    _, token = app.state.tokens.add("test-ipad")
    return TestClient(app), {"Authorization": f"Bearer {token}"}, settings


def _parse_sse(raw: str) -> list[tuple[str, dict]]:
    events: list[tuple[str, dict]] = []
    ev_name = None
    data_lines: list[str] = []
    for line in raw.splitlines():
        if line.startswith("event:"):
            ev_name = line.split(":", 1)[1].strip()
        elif line.startswith("data:"):
            data_lines.append(line.split(":", 1)[1].strip())
        elif line == "" and ev_name and data_lines:
            events.append((ev_name, json.loads("\n".join(data_lines))))
            ev_name = None
            data_lines = []
    return events


def test_workspace_skips_theory_dir():
    assert "theory" in SKIP_DIRS


def test_prompt_enforces_4_modes_and_single_step_horizon():
    prompt = question_chat_prompt(
        run_id="run_1",
        include_context=True,
        document_title="Part IB 2024 · Paper 1",
        filename="Part_IB_2024_Paper_1.pdf",
        course_name="Analysis II",
        document_kind="pastPaper",
        question_number=11,
        question_label="Q11E",
        exam_citation="Part IB 2024 · Paper 1 · Q11E",
        self_grade="beta",
        is_post_mock_review=True,
        answer_format="perQuestion",
        message="Give me a hint",
        question_text="Show that f is uniformly continuous.",
        question_page_files=["question-p00.jpg"],
        working_status="updated",
        working_file="working-w1.jpg",
        working_stroke_count=32,
        working_page_count=1,
        note_files=[],
        cached_question={"solution": "Private solution", "keyTheorems": ["Arzela-Ascoli"]},
    )
    assert "Mode A" in prompt
    assert "Mode B" in prompt
    assert "Mode C" in prompt
    assert "Mode D" in prompt
    assert "`Step L + 1`" in prompt
    assert "IF IN DOUBT, SAY LESS" in prompt
    assert "sanity-check reference" in prompt.lower()
    assert "Post-mock review" in prompt
    assert "runs/run_1/attachments/working-w1.jpg" in prompt

    assert "Step L + 1" in HINT_LEVEL_GUIDANCE[1]
    assert "Step L + 1" in HINT_LEVEL_GUIDANCE[2]
    assert "Step L + 1" in HINT_LEVEL_GUIDANCE[3]

    sol_prompt = prepare_solutions_prompt(filename="Sheet1.pdf", question_text="Q1. Prove X.")
    assert "Step 1" in sol_prompt


def test_extract_inline_blocks_strips_comments_and_parses_all_three():
    raw = (
        "Here is the theorem statement \\( \\nabla \\cdot \\mathbf{F} \\).\n\n"
        '<!-- mm:theory_cards [{"front": "State Stokes theorem", "back": "Integral over surface...", "kind": "Theorem", "tags": ["vc"], "concept": "Stokes"}] -->\n'
        '<!-- mm:proposals [{"action": "create", "front": "Define curl", "back": "Curl formula", "kind": "Definition", "tags": ["vc"], "reason": "Requested"}] -->\n'
        '<!-- mm:weaknesses [{"category": "sign_error", "concept": "Orientation", "summary": "Flipped normal orientation", "severity": "major"}] -->'
    )
    text, theory, proposals, weaknesses = extract_inline_blocks(raw)
    assert "<!--" not in text
    assert "Here is the theorem statement" in text
    assert theory and len(theory) == 1 and theory[0]["front"] == "State Stokes theorem"
    assert proposals and len(proposals) == 1 and proposals[0]["action"] == "create"
    assert weaknesses and len(weaknesses) == 1 and weaknesses[0]["category"] == "sign_error"


def test_question_chat_standalone_tripos_upgrade_and_lifecycle(tmp_path: Path):
    reply_1 = (
        "Arzela-Ascoli requires **pointwise boundedness** and **equicontinuity**.\n"
        '<!-- mm:theory_cards [{"front": "State Arzela-Ascoli", "back": "Bounded + equicontinuous on compact K implies uniformly convergent subsequence.", "kind": "Theorem", "tags": ["analysis"], "concept": "Arzela-Ascoli"}] -->'
    )
    reply_2 = (
        "Try applying compactness to get a finite cover first.\n"
        '<!-- mm:proposals [{"action": "create", "front": "Define equicontinuity", "back": "For all eps > 0 ...", "kind": "Definition", "tags": ["analysis"], "reason": "Useful definition"}] -->'
    )
    runner = CapturingRunner([reply_1, reply_2])
    client, headers, settings = _make_client(tmp_path, runner)

    with client:
        # Turn 1: Unassigned Tripos paper (no library.json or card-guidelines.md needed!)
        r1 = client.post(
            "/v1/sheets/question-chat/qchat-ib-2024-p1-q11e",
            headers=headers,
            json={
                "courseId": UNASSIGNED_COURSE_ID,
                "courseName": "Analysis and Topology",
                "documentKind": "pastPaper",
                "documentTitle": "Part IB 2024 · Paper 1",
                "filename": "Part_IB_2024_Paper_1.pdf",
                "questionNumber": 11,
                "questionLabel": "Q11E",
                "triposQuestionId": "IB-2024-P1-Q11E",
                "message": "What is the exact statement of Arzela-Ascoli?",
                "workingStatus": "updated",
                "workingImage": {
                    "name": "w-abc123.png",
                    "mediaType": "image/png",
                    "data": TINY_PNG_B64,
                    "strokeCount": 14,
                    "pageCount": 1,
                },
            },
        )
        assert r1.status_code == 200
        events1 = _parse_sse(r1.text)
        types1 = [t for t, _ in events1]
        assert "run" in types1 and "done" in types1
        done1 = dict(events1)["done"]
        assert len(done1["message"]["theoryCards"]) == 1
        assert done1["message"]["theoryCards"][0]["front"] == "State Arzela-Ascoli"
        assert "<!--" not in done1["message"]["text"]

        # Mirror a real course WITHOUT AI/card-guidelines.md and upgrade the same thread to that course (no 409!).
        course_id = "c-analysis-2"
        (settings.mirror_dir / "Courses" / "Analysis II").mkdir(parents=True, exist_ok=True)
        (settings.mirror_dir / "library.json").write_text(
            json.dumps({"courses": [{"id": course_id, "name": "Analysis II", "folder": "Courses/Analysis II"}]}),
            encoding="utf-8",
        )

        r2 = client.post(
            "/v1/sheets/question-chat/qchat-ib-2024-p1-q11e",
            headers=headers,
            json={
                "courseId": course_id,
                "courseName": "Analysis II",
                "documentKind": "pastPaper",
                "documentTitle": "Part IB 2024 · Paper 1",
                "filename": "Part_IB_2024_Paper_1.pdf",
                "questionNumber": 11,
                "questionLabel": "Q11E",
                "message": "Small nudge on next step",
                "workingStatus": "unchanged",
            },
        )
        assert r2.status_code == 200
        events2 = _parse_sse(r2.text)
        done2 = dict(events2)["done"]
        run_id_2 = done2["runId"]
        assert len(done2["message"]["proposals"]) == 1
        assert done2["message"]["proposals"][0]["action"] == "create"
        # Upgrading workspace replayed prior conversation into the fresh session prompt.
        assert "Earlier conversation" in runner.requests[1].prompt
        assert not runner.requests[1].resume

        # GET thread
        g = client.get("/v1/sheets/question-chat/qchat-ib-2024-p1-q11e", headers=headers)
        assert g.status_code == 200
        body = g.json()
        assert body["courseId"] == course_id
        assert len(body["messages"]) == 4

        # Re-attach SSE events
        reattach = client.get(
            f"/v1/sheets/question-chat/qchat-ib-2024-p1-q11e/runs/{run_id_2}/events?after=-1",
            headers=headers,
        )
        assert reattach.status_code == 200
        assert any(t == "done" for t, _ in _parse_sse(reattach.text))

        # DELETE thread
        d = client.delete("/v1/sheets/question-chat/qchat-ib-2024-p1-q11e", headers=headers)
        assert d.status_code == 200
        assert client.get("/v1/sheets/question-chat/qchat-ib-2024-p1-q11e", headers=headers).status_code == 404


def test_sheet_theory_cards_generate_missing_cards(tmp_path: Path):
    payload = {
        "cardIds": ["c1"],
        "summary": "Needs rank-nullity and Gram-Schmidt.",
        "missingConcepts": ["Gram-Schmidt orthogonalisation"],
        "generatedCards": [
            {
                "front": "State the Rank-Nullity Theorem",  # duplicate of existing matched card c1 -> filtered out
                "back": "dim ker + dim im = dim V",
                "label": "Theorem",
                "tags": ["la"],
            },
            {
                "front": "State the Gram-Schmidt process",
                "back": "Construct orthonormal basis inductively.",
                "label": "Practice",
                "tags": ["inner-product"],
                "concept": "Gram-Schmidt orthogonalisation",
            },
        ],
    }
    runner = CapturingRunner(json.dumps(payload))
    client, headers, _ = _make_client(tmp_path, runner)

    with client:
        r = client.post(
            "/v1/sheets/theory-cards",
            headers=headers,
            json={
                "filename": "LA_Sheet_2.pdf",
                "questionNumber": 4,
                "questionText": "Orthonormalise the basis.",
                "generateMissingCards": True,
                "cards": [
                    {"id": "c1", "front": "State the Rank-Nullity Theorem", "tags": ["la"]},
                ],
            },
        )
        assert r.status_code == 200
        data = r.json()
        assert data["cardIds"] == ["c1"]
        assert len(data["generatedCards"]) == 1
        assert data["generatedCards"][0]["front"] == "State the Gram-Schmidt process"
        assert data["generatedCards"][0]["label"] == "Practice"

    # Prompt helper includes generatedCards guidance when enabled.
    p = sheet_theory_prompt("Sheet.pdf", 1, "Q1", [], [], generate_missing_cards=True)
    assert "generatedCards" in p
