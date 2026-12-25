"""v0.27: POST /v1/cards/from-sheet, POST /v1/cards/deck-chat, and universal proposed_cards."""
from __future__ import annotations

import base64

from mathsmaster_server.claude.runner import RunEvent


def out(payload):
    return [RunEvent("result", {"text": "{}", "isError": False, "structuredOutput": payload})]


QS = [{"number": "1", "prompt_text": "Show A is diagonalisable iff minimal polynomial has distinct roots.", "solution_text": "Proof..."},
      {"number": "2", "prompt_text": "Compute det of M.", "solution_text": None}]


def test_from_sheet_filters_duplicates_and_prompts(client, auth, fake_runner):
    seen = {}

    def handler(req):
        seen["prompt"], seen["tools"] = req.prompt, req.tools
        return out({"cards": [
            {"front": "When is \\(A\\) diagonalisable?", "back": "iff min poly has distinct roots", "tags": ["diag"],
             "source_question": "1", "why_important": "Standard criterion."},
            {"front": "Already <b>have</b> this", "back": "x", "source_question": "2", "why_important": "w"},
            {"front": "", "back": "empty front", "source_question": "1", "why_important": "w"},
        ], "summary": "One criterion."})
    fake_runner.handler = handler
    r = client.post("/v1/cards/from-sheet", headers=auth, json={
        "course_name": "Linear Algebra", "sheet_name": "Sheet 1", "questions": QS, "existing_card_fronts": ["already have this"]})
    assert r.status_code == 200, r.text
    b = r.json()
    assert len(b["cards"]) == 1
    c = b["cards"][0]
    assert c["source_sheet"] == "Sheet 1" and c["source_question"] == "1" and c["why_important"] and c["tags"] == ["diag"]
    assert b["summary"] == "One criterion."
    assert "solve it first" in seen["prompt"] and "Proof..." in seen["prompt"] and "never use `$`" not in seen["prompt"]
    assert "Return `\"cards\": []`" in seen["prompt"]


def test_from_sheet_zero_cards_and_pdf_fallback(client, auth, fake_runner):
    seen = {}

    def handler(req):
        seen["tools"], seen["files"] = req.tools, [p.name for p in req.cwd.iterdir()]
        return out({"cards": [], "summary": ""})
    fake_runner.handler = handler
    pdf = base64.b64encode(b"%PDF-1.4 x").decode()
    r = client.post("/v1/cards/from-sheet", headers=auth, json={
        "course_name": "C", "sheet_name": "S", "questions": [], "existing_card_fronts": [], "sheet_pdf_base64": pdf})
    assert r.status_code == 200, r.text
    assert r.json()["cards"] == [] and r.json()["summary"]
    assert seen["tools"] == "Read" and "sheet.pdf" in seen["files"]


def test_from_sheet_validation(client, auth):
    assert client.post("/v1/cards/from-sheet", headers=auth, json={"course_name": "C", "sheet_name": "S"}).status_code == 400
    assert client.post("/v1/cards/from-sheet", headers=auth, json={"course_name": "C", "sheet_name": "S", "sheet_pdf_base64": base64.b64encode(b"nope").decode()}).status_code == 400
    assert client.post("/v1/cards/from-sheet", json={"course_name": "C", "sheet_name": "S", "questions": QS}).status_code == 401


CARDS = [
    {"id": "a", "front": "Def of basis", "back": "Lin indep spanning", "lecture_number": 13, "tags": [], "due_date": "2026-12-20", "suspended": False},
    {"id": "b", "front": "Rank-nullity", "back": "dim", "lecture_number": 14, "tags": ["t"], "due_date": None, "suspended": True},
]
BODY = {"course_name": "LA", "cards": CARDS, "today": "2026-12-14",
        "upcoming_events": [{"title": "LA supervision", "date": "2026-12-18", "kind": "supervision"}],
        "messages": [{"role": "user", "content": "hi"}]}


def test_deck_chat_new_cards_only(client, auth, fake_runner):
    fake_runner.handler = lambda req: out({"reply": "Added one.", "proposed_new_cards": [
        {"front": "F", "back": "B", "tags": ["x"], "lecture_number": 14},
        {"front": "F", "back": "dup", "tags": []}, {"front": "G", "back": "H", "lecture_number": -3}]})
    r = client.post("/v1/cards/deck-chat", headers=auth, json=BODY)
    assert r.status_code == 200, r.text
    b = r.json()
    assert b["reply"] == "Added one."
    assert [c["front"] for c in b["proposed_new_cards"]] == ["F", "G"]
    assert b["proposed_new_cards"][0]["lecture_number"] == 14 and b["proposed_new_cards"][1]["lecture_number"] is None
    assert b["proposed_edits"] == [] and b["proposed_schedule"] is None


def test_deck_chat_edits_filter_invalid_ids(client, auth, fake_runner):
    fake_runner.handler = lambda req: out({"reply": "Improved.", "proposed_edits": [
        {"card_id": "a", "new_front": "Definition of a basis", "new_back": "Linearly independent AND spanning", "reason": "clearer"},
        {"card_id": "ghost", "new_front": "x", "new_back": "y", "reason": "r"},
        {"card_id": "b", "new_front": "Rank-nullity", "new_back": "dim", "reason": "unchanged"}]})
    b = client.post("/v1/cards/deck-chat", headers=auth, json=BODY).json()
    assert len(b["proposed_edits"]) == 1
    e = b["proposed_edits"][0]
    assert e["card_id"] == "a" and e["old_front"] == "Def of basis" and e["old_back"] == "Lin indep spanning" and e["reason"] == "clearer"


def test_deck_chat_schedule_actions(client, auth, fake_runner):
    seen = {}

    def handler(req):
        seen["prompt"] = req.prompt
        return out({"reply": "Planned.", "proposed_schedule": {"summary": "Twice before Fri", "actions": [
            {"card_id": "a", "action": "repeat_before", "due_date": "2026-12-15", "target_date": "2026-12-18", "target_reps": 2, "reason": "L13"},
            {"card_id": "b", "action": "resume", "reason": "back"},
            {"card_id": "a", "action": "set_due"},                       # missing due_date -> dropped
            {"card_id": "zzz", "action": "pause"},                        # unknown id -> dropped
            {"card_id": "b", "action": "explode"},                        # bad action -> dropped
            {"card_id": "a", "action": "pause", "reason": "busy"}]}})
    fake_runner.handler = handler
    b = client.post("/v1/cards/deck-chat", headers=auth, json=BODY).json()
    acts = b["proposed_schedule"]["actions"]
    assert [(a["card_id"], a["action"]) for a in acts] == [("a", "repeat_before"), ("b", "resume"), ("a", "pause")]
    assert acts[0]["target_date"] == "2026-12-18" and acts[0]["target_reps"] == 2 and acts[0]["due_date"] == "2026-12-15"
    assert b["proposed_schedule"]["summary"] == "Twice before Fri"
    assert "2026-12-18: LA supervision" in seen["prompt"] and "PAUSED" in seen["prompt"] and "Today is 2026-12-14" in seen["prompt"]


def test_deck_chat_empty_schedule_dropped_and_large_deck_compacted(client, auth, fake_runner):
    seen = {}

    def handler(req):
        seen["prompt"] = req.prompt
        return out({"reply": "ok", "proposed_schedule": {"summary": "s", "actions": [{"card_id": "nope", "action": "pause"}]}})
    fake_runner.handler = handler
    big = [{"id": f"c{i}", "front": "front " * 50, "back": "b", "lecture_number": i % 24 + 1} for i in range(1200)]
    b = client.post("/v1/cards/deck-chat", headers=auth, json={**BODY, "cards": big}).json()
    assert b["proposed_schedule"] is None
    assert "Large deck of 1200 cards" in seen["prompt"] and "back:" not in seen["prompt"]


def test_deck_chat_validation(client, auth):
    assert client.post("/v1/cards/deck-chat", headers=auth, json={**BODY, "today": "tomorrow"}).status_code == 400
    bad = {**BODY, "messages": [{"role": "assistant", "content": "x"}]}
    assert client.post("/v1/cards/deck-chat", headers=auth, json=bad).status_code == 400
    assert client.post("/v1/cards/deck-chat", json=BODY).status_code == 401


def test_hint_proposed_cards(client, auth, fake_runner):
    seen = {}

    def handler(req):
        seen["prompt"], seen["schema"] = req.prompt, req.json_schema
        return out({"hint": "Think about the kernel.", "proposed_cards": [
            {"front": "Lemma X?", "back": "Y", "tags": ["la"], "source_ref": "Sheet 1 Q2"}, {"front": "", "back": "bad"}]})
    fake_runner.handler = handler
    r = client.post("/v1/sheets/hint", headers=auth, json={
        "filename": "s1.pdf", "questionNumber": 2, "questionText": "Q", "studentMessage": "add a flashcard about this lemma"})
    assert r.status_code == 200, r.text
    assert r.json()["proposed_cards"] == [{"front": "Lemma X?", "back": "Y", "tags": ["la"], "source_ref": "Sheet 1 Q2"}]
    assert "proposed_cards" in seen["prompt"] and "proposed_cards" in seen["schema"]["properties"]


def test_hint_without_proposed_cards_is_backward_compatible(client, auth, fake_runner):
    fake_runner.handler = lambda req: out({"hint": "Hmm."})
    r = client.post("/v1/sheets/hint", headers=auth, json={"filename": "s1.pdf", "questionNumber": 1, "questionText": "Q"})
    assert r.status_code == 200 and r.json()["hint"] == "Hmm." and r.json()["proposed_cards"] == []


def test_evaluate_practice_proposed_cards(client, auth, fake_runner):
    fake_runner.handler = lambda req: out({"verdict": "correct", "feedbackMarkdown": "Nice.", "resolvedWeaknessIds": [],
                                           "newWeaknesses": [], "proposed_cards": [{"front": "F", "back": "B"}]})
    r = client.post("/v1/coaching/evaluate-practice", headers=auth, json={
        "courseName": "LA", "questionMarkdown": "Q", "targetWeaknessIds": [], "attemptText": "my answer; add a card for the lemma"})
    assert r.status_code == 200, r.text
    assert r.json()["proposed_cards"] == [{"front": "F", "back": "B", "tags": [], "source_ref": None}]


def test_deck_chat_reorder_and_placement(client, auth, fake_runner):
    seen = {}

    def handler(req):
        seen["prompt"] = req.prompt
        return out({"reply": "Done", "proposed_new_cards": [
            {"front": "Cauchy-Schwarz?", "back": "x", "course_order": 0, "insert_after_card_id": "c2"},
            {"front": "Other", "back": "y", "course_order": 5, "insert_after_card_id": "ghost"},
        ], "proposed_reorder": {"summary": "Move", "moves": [
            {"card_id": "c1", "course_order": 3, "reason": "after defn"},
            {"card_id": "ghost", "course_order": 2, "reason": "bad"},
            {"card_id": "c2", "course_order": -4, "reason": "clamped"},
            {"card_id": "c2", "course_order": 9, "reason": "dup"},
            {"card_id": "c1", "course_order": "x"}]}})
    fake_runner.handler = handler
    cards = [{"id": "c1", "front": "a", "back": "b", "course_order": 1}, {"id": "c2", "front": "c", "back": "d", "course_order": 2}]
    r = client.post("/v1/cards/deck-chat", headers=auth, json={
        "messages": [{"role": "user", "content": "move c1"}], "cards": cards, "today": "2026-12-25"})
    assert r.status_code == 200, r.text
    b = r.json()
    n = b["proposed_new_cards"]
    assert n[0]["course_order"] == 1 and n[0]["insert_after_card_id"] == "c2"
    assert n[1]["course_order"] == 5 and n[1]["insert_after_card_id"] is None
    assert [m["card_id"] for m in b["proposed_reorder"]["moves"]] == ["c1", "c2"]
    assert b["proposed_reorder"]["moves"][1]["course_order"] == 1
    assert "proposed_reorder" in seen["prompt"] and "#1" in seen["prompt"]


def test_deck_chat_reorder_omitted_when_empty(client, auth, fake_runner):
    fake_runner.handler = lambda req: out({"reply": "ok", "proposed_reorder": {"summary": "s", "moves": [
        {"card_id": "nope", "course_order": 1}]}})
    r = client.post("/v1/cards/deck-chat", headers=auth, json={
        "messages": [{"role": "user", "content": "hi"}], "cards": [], "today": "2026-12-25"})
    assert r.status_code == 200 and r.json()["proposed_reorder"] is None


def test_deck_chat_reorder_and_placement(client, auth, fake_runner):
    seen = {}

    def handler(req):
        seen["prompt"] = req.prompt
        return out({"reply": "Done", "proposed_new_cards": [
            {"front": "Cauchy-Schwarz?", "back": "x", "course_order": 0, "insert_after_card_id": "c2"},
            {"front": "Other", "back": "y", "course_order": 5, "insert_after_card_id": "ghost"},
        ], "proposed_reorder": {"summary": "Move", "moves": [
            {"card_id": "c1", "course_order": 3, "reason": "after defn"},
            {"card_id": "ghost", "course_order": 2, "reason": "bad"},
            {"card_id": "c2", "course_order": -4, "reason": "clamped"},
            {"card_id": "c2", "course_order": 9, "reason": "dup"},
            {"card_id": "c1", "course_order": "x"}]}})
    fake_runner.handler = handler
    cards = [{"id": "c1", "front": "a", "back": "b", "course_order": 1}, {"id": "c2", "front": "c", "back": "d", "course_order": 2}]
    r = client.post("/v1/cards/deck-chat", headers=auth, json={
        "messages": [{"role": "user", "content": "move c1"}], "cards": cards, "today": "2026-12-25"})
    assert r.status_code == 200, r.text
    b = r.json()
    n = b["proposed_new_cards"]
    assert n[0]["course_order"] == 1 and n[0]["insert_after_card_id"] == "c2"
    assert n[1]["course_order"] == 5 and n[1]["insert_after_card_id"] is None
    assert [m["card_id"] for m in b["proposed_reorder"]["moves"]] == ["c1", "c2"]
    assert b["proposed_reorder"]["moves"][1]["course_order"] == 1
    assert "proposed_reorder" in seen["prompt"] and "#1" in seen["prompt"]


def test_deck_chat_reorder_omitted_when_empty(client, auth, fake_runner):
    fake_runner.handler = lambda req: out({"reply": "ok", "proposed_reorder": {"summary": "s", "moves": [
        {"card_id": "nope", "course_order": 1}]}})
    r = client.post("/v1/cards/deck-chat", headers=auth, json={
        "messages": [{"role": "user", "content": "hi"}], "cards": [], "today": "2026-12-25"})
    assert r.status_code == 200 and r.json()["proposed_reorder"] is None
