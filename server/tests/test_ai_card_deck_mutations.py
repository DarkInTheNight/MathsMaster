"""v0.34 Exam Mastery PR 2/3 tests: unified AI card/deck mutations across Per-Card Threads & Deck Chat."""

from __future__ import annotations

import json

from conftest import COURSE_ID, make_library
from test_threads import post, reply_events
from test_v27_deck_mining import out


def test_thread_receives_enriched_card_and_deck_context_and_passes_all_mutation_fields(client, auth, settings, fake_runner):
    make_library(settings.mirror_dir)

    inline_payload = json.dumps([
        {
            "action": "edit",
            "cardId": "card-1",
            "kind": "Rider",
            "setTags": ["sturm-liouville", "orthogonality"],
            "removeTags": ["misc"],
            "lecture": 8,
            "sourcePage": 42,
            "section": "3.2",
            "sourceDocument": "Lecture notes/Methods notes.pdf",
            "starred": True,
            "poolTier": "full_course_only",
            "courseOrder": 12,
            "moveBeforeCardId": "card-2",
            "targetCourseId": "c-qm",
            "spotRepeatDays": 1,
            "passClearance": "clear",
            "reason": "Metadata-only + schedule + pool update",
        },
        {
            "action": "create",
            "front": "Worked example of Sturm-Liouville",
            "back": "Use \\(L y = \\lambda w y\\).",
            "kind": "Practice",
            "tags": ["bessel"],
            "lecture": 8,
            "starred": True,
            "poolTier": "main_pool",
            "insertAfterCardId": "card-1",
            "reason": "Split worked example right after #34",
        },
        {
            "action": "delete",
            "cardId": "card-2",
            "reason": "Duplicate of #1",
        },
        {
            "action": "deck",
            "courseId": COURSE_ID,
            "markInitialised": True,
            "targetPasses": 3,
            "targetDate": "2027-04-15",
            "currentPass": 1,
            "reason": "Set Exam Mastery target to 3 passes by 15 Apr 2027",
        },
    ])
    fake_runner.handler = lambda req: reply_events(
        req, text=f"I've proposed those updates.\n\n<!-- mm:proposals {inline_payload} -->"
    )

    events = post(
        client,
        auth,
        message="Retire this, split an example after it, delete the duplicate, and set 3 passes by Apr 15.",
        intent="chat",
        card={
            "id": "card-1",
            "courseId": COURSE_ID,
            "courseName": "Linear Algebra",
            "courseOrder": 34,
            "front": "Definition of a basis",
            "back": "ORIGINAL BACK",
            "label": "definition",
            "isBookwork": True,
            "isRider": False,
            "lecture": 4,
            "tags": ["misc"],
            "starred": False,
            "flagged": False,
            "poolTier": "main_pool",
            "clearedCurrentPass": False,
            "spotRepeatDue": None,
        },
        deckContext={
            "today": "2026-12-31",
            "course": {
                "id": COURSE_ID,
                "name": "Linear Algebra",
                "phase": "active",
                "currentPass": 1,
                "targetPasses": 3,
                "targetDate": "2027-04-15",
                "mainPoolCount": 130,
                "clearedInPassCount": 48,
                "fullCourseOnlyCount": 20,
                "uninitialisedCount": 0,
                "dailyPace": 5,
            },
            "otherCourses": [{"id": "c-qm", "name": "Quantum Mechanics"}],
            "documents": ["Lecture notes/Methods notes.pdf"],
            "deckOutline": [
                {"id": "card-1", "order": 34, "lecture": 4, "label": "definition", "pool": "main_pool", "starred": False, "front": "Definition of a basis"},
            ],
        },
    )
    assert events[-1][0] == "done"

    # Verify prompt included enriched live card metadata and deckContext
    prompt = fake_runner.requests[0].prompt
    assert '"poolTier": "main_pool"' in prompt
    assert '"courseOrder": 34' in prompt
    assert "Today (study day): 2026-12-31" in prompt
    assert "Quantum Mechanics (c-qm)" in prompt
    assert "Live deck outline (1 cards)" in prompt

    # Fetch persisted thread and verify all 4 proposal actions + fields passed through cleanly
    thread = client.get("/v1/threads/card-1", headers=auth).json()
    proposals = thread["messages"][-1]["proposals"]
    assert len(proposals) == 4

    p_edit, p_create, p_delete, p_deck = proposals
    assert p_edit["action"] == "edit"
    assert p_edit["kind"] == "Rider"
    assert p_edit["setTags"] == ["sturm-liouville", "orthogonality"]
    assert p_edit["removeTags"] == ["misc"]
    assert p_edit["lecture"] == 8
    assert p_edit["sourcePage"] == 42
    assert p_edit["section"] == "3.2"
    assert p_edit["sourceDocument"] == "Lecture notes/Methods notes.pdf"
    assert p_edit["starred"] is True
    assert p_edit["poolTier"] == "full_course_only"
    assert p_edit["courseOrder"] == 12
    assert p_edit["moveBeforeCardId"] == "card-2"
    assert p_edit["targetCourseId"] == "c-qm"
    assert p_edit["spotRepeatDays"] == 1
    assert p_edit["passClearance"] == "clear"
    assert p_edit["lint"] == []

    assert p_create["action"] == "create"
    assert p_create["insertAfterCardId"] == "card-1"
    assert p_create["poolTier"] == "main_pool"
    assert p_create["starred"] is True

    assert p_delete["action"] == "delete"
    assert p_delete["cardId"] == "card-2"

    assert p_deck["action"] == "deck"
    assert p_deck["markInitialised"] is True
    assert p_deck["targetPasses"] == 3
    assert p_deck["targetDate"] == "2027-04-15"
    assert p_deck["currentPass"] == 1


def test_deck_chat_preserves_metadata_only_edits_deletes_relative_reorder_and_deck_settings(client, auth, fake_runner):
    cards = [
        {
            "id": "c1", "front": "Rank-nullity", "back": "Proof", "lecture_number": 4,
            "tags": ["misc"], "suspended": False, "course_order": 1, "pool_tier": "main_pool",
            "starred": False, "label": "theorem", "cleared_current_pass": False,
        },
        {
            "id": "c2", "front": "Duplicate card", "back": "Old", "lecture_number": 4,
            "tags": [], "suspended": False, "course_order": 2, "pool_tier": "main_pool",
            "starred": False, "label": "other", "cleared_current_pass": True,
        },
    ]

    def handler(req):
        assert "Current Exam Mastery state:" in req.prompt
        assert "Quantum Mechanics (c-qm)" in req.prompt
        return out({
            "reply": "Updated metadata, moved c2 before c1, scheduled spot-repeat, deleted duplicate, and set 3 passes.",
            "proposed_edits": [
                {
                    "card_id": "c1",
                    "kind": "Bookwork",
                    "add_tags": ["rank-nullity"],
                    "remove_tags": ["misc"],
                    "lecture_number": 5,
                    "source_page": 19,
                    "section": "2.1",
                    "starred": True,
                    "pool_tier": "full_course_only",
                    "target_course_id": "c-qm",
                    "reason": "Metadata-only update without changing front/back",
                },
                {
                    "card_id": "c2",
                    "new_front": "Duplicate card",
                    "new_back": "Old",
                    "reason": "No-op edit should be dropped",
                },
            ],
            "proposed_reorder": {
                "summary": "Move c2 before c1",
                "moves": [{"card_id": "c2", "before_card_id": "c1", "reason": "Comes first"}],
            },
            "proposed_schedule": {
                "summary": "Exam Mastery schedule",
                "actions": [
                    {"card_id": "c1", "action": "full_course_only", "reason": "Known cold"},
                    {"card_id": "c1", "action": "clear_pass", "reason": "Cleared"},
                    {"card_id": "c1", "action": "star", "reason": "Key theorem"},
                    {"card_id": "c2", "action": "unclear_pass", "reason": "Needs review"},
                    {"card_id": "c2", "action": "clear_spot_repeat", "reason": "Done"},
                ],
            },
            "proposed_deletes": [
                {"card_id": "c2", "reason": "Duplicate"},
                {"card_id": "nonexistent", "reason": "Should be dropped"},
            ],
            "proposed_deck_settings": {
                "summary": "Initialise with 3 passes by April 15",
                "mark_initialised": True,
                "target_passes": 3,
                "target_date": "2027-04-15",
                "current_pass": 1,
            },
        })

    fake_runner.handler = handler
    req_body = {
        "course_name": "Linear Algebra",
        "messages": [{"role": "user", "content": "Tidy metadata, schedule, and set 3 passes by Apr 15."}],
        "cards": cards,
        "upcoming_events": [],
        "today": "2026-12-31",
        "mastery_context": {
            "phase": "initialising",
            "current_pass": 1,
            "target_passes": 3,
            "target_date": "2027-04-15",
            "main_pool_count": 2,
            "cleared_in_pass_count": 1,
            "full_course_only_count": 0,
            "uninitialised_count": 0,
            "daily_pace": 2,
        },
        "other_courses": [{"id": "c-qm", "name": "Quantum Mechanics"}],
    }
    resp = client.post("/v1/cards/deck-chat", headers=auth, json=req_body)
    assert resp.status_code == 200
    data = resp.json()

    # Metadata-only edit MUST be preserved; no-op edit MUST be dropped.
    assert len(data["proposed_edits"]) == 1
    ed = data["proposed_edits"][0]
    assert ed["card_id"] == "c1"
    assert ed["new_front"] == ""
    assert ed["new_back"] == ""
    assert ed["kind"] == "Bookwork"
    assert ed["add_tags"] == ["rank-nullity"]
    assert ed["remove_tags"] == ["misc"]
    assert ed["lecture_number"] == 5
    assert ed["source_page"] == 19
    assert ed["section"] == "2.1"
    assert ed["starred"] is True
    assert ed["pool_tier"] == "full_course_only"
    assert ed["target_course_id"] == "c-qm"

    # Relative reorder without explicit course_order is preserved.
    assert data["proposed_reorder"]["moves"][0]["before_card_id"] == "c1"

    # Extended schedule actions are preserved.
    sched_actions = [a["action"] for a in data["proposed_schedule"]["actions"]]
    assert sched_actions == ["full_course_only", "clear_pass", "star", "unclear_pass", "clear_spot_repeat"]

    # Deletes filter unknown card IDs.
    assert data["proposed_deletes"] == [{"card_id": "c2", "reason": "Duplicate"}]

    # Deck settings normalized cleanly.
    ds = data["proposed_deck_settings"]
    assert ds["mark_initialised"] is True
    assert ds["target_passes"] == 3
    assert ds["target_date"] == "2027-04-15"
    assert ds["current_pass"] == 1


def test_reset_current_pass_passes_through_deck_chat_and_card_thread(client, auth, settings, fake_runner):
    make_library(settings.mirror_dir)

    # 1. Deck chat reset_current_pass
    fake_runner.handler = lambda req: out({
        "reply": "Resetting your current pass back to #1 while keeping pass history.",
        "proposed_deck_settings": {
            "summary": "Reset Pass 1 to #1",
            "reset_current_pass": True,
        },
    })
    resp = client.post("/v1/cards/deck-chat", headers=auth, json={
        "course_name": "Methods",
        "messages": [{"role": "user", "content": "Reset me to the start of the pass"}],
        "cards": [{"id": "c1", "front": "Q1", "back": "A1", "tags": [], "suspended": False}],
        "upcoming_events": [],
        "today": "2027-01-01",
    })
    assert resp.status_code == 200
    ds = resp.json()["proposed_deck_settings"]
    assert ds["reset_current_pass"] is True

    # 2. Card thread resetCurrentPass
    inline_payload = json.dumps([
        {"action": "deck", "courseId": COURSE_ID, "resetCurrentPass": True, "reason": "Restart current pass"}
    ])
    fake_runner.handler = lambda req: reply_events(
        req, text=f"I've proposed resetting the current pass.\n\n<!-- mm:proposals {inline_payload} -->"
    )
    events = post(client, auth, message="Reset current pass to #1", intent="chat")
    assert events[-1][0] == "done"
    thread = client.get("/v1/threads/card-1", headers=auth).json()
    proposals = thread["messages"][-1]["proposals"]
    assert len(proposals) == 1
    assert proposals[0]["action"] == "deck"
    assert proposals[0]["resetCurrentPass"] is True
