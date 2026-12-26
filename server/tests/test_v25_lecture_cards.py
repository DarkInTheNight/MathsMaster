"""v0.25: incremental lecture-range card generation + POST /v1/cards/link-notes."""

from __future__ import annotations

import json
import re

from pypdf import PdfReader, PdfWriter

from conftest import COURSE_ID, make_library
from mathsmaster_server import linking
from mathsmaster_server.claude import lecture_range
from mathsmaster_server.claude.fake import MARKER
from mathsmaster_server.claude.runner import RunEvent
from test_jobs import finished, ok_events, write_out
from pathlib import Path


def put_pdf(settings, pages: int):
    make_library(settings.mirror_dir)
    w = PdfWriter()
    for _ in range(pages):
        w.add_blank_page(200, 200)
    with open(settings.mirror_dir / "Courses" / "Linear Algebra" / "Lecture notes" / "notes.pdf", "wb") as fh:
        w.write(fh)


def post_job(client, auth, params):
    return client.post("/v1/jobs", json={"kind": "generate_cards", "courseId": COURSE_ID, "params": params}, headers=auth)


# ------------------------------------------------------------------ normalisation / helpers
def test_normalize_accepts_both_spellings():
    p = lecture_range.normalize_params({"lecture_number": "3", "lectureTitle": " Commutators ", "page_start": 10,
                                        "pageEnd": 14, "existing_card_fronts": ["a", "b"], "instructions": "x"})
    assert p == {"lectureNumber": 3, "lectureTitle": "Commutators", "pageStart": 10, "pageEnd": 14,
                 "existingCardFronts": ["a", "b"], "instructions": "x"}
    assert lecture_range.normalize_params({"lectures": "1-4"}) == {"lectures": "1-4"}


def test_normalize_rejects_bad_ranges():
    for bad in ({"page_start": 0}, {"page_start": 5, "page_end": 4}, {"page_start": "x"}, {"page_start": 1.5},
                {"page_start": 1, "existing_card_fronts": "nope"}):
        try:
            lecture_range.normalize_params(bad)
        except lecture_range.RangeError as e:
            assert e.code == "bad_range"
        else:
            raise AssertionError(bad)


def test_compact_fronts_truncates_dedupes_and_caps():
    fronts = [f"<b>Front {i}</b> " + "x" * 400 for i in range(1000)] + ["<i>Front 999</i>"]
    out = lecture_range.compact_fronts(fronts)
    assert len(out) <= lecture_range.MAX_EXISTING_FRONTS
    assert all(len(f) <= lecture_range.MAX_FRONT_CHARS + 1 and "<" not in f for f in out)
    assert sum(len(f) + 3 for f in out) <= lecture_range.MAX_FRONTS_BLOCK_CHARS
    assert lecture_range.compact_fronts(["a", " a ", "<b>a</b>"]) == ["a"]


# ------------------------------------------------------------------ job flow
def test_range_job_slices_pdf_prompts_and_offsets_pages(client, auth, settings, fake_runner):
    put_pdf(settings, 12)
    seen = {}

    def handler(req):
        seen["prompt"] = req.prompt
        ws_root = Path(req.cwd)
        assert not (ws_root / "course" / "_range").exists()
        sliced = sorted((ws_root / "runs").glob("*/range/*.pdf"))
        seen["slices"] = [len(PdfReader(str(p)).pages) for p in sliced]
        seen["slice_names"] = [p.relative_to(ws_root).as_posix() for p in sliced]
        write_out(req, {"cards": [
            {"front": "A", "back": "a", "label": "Theorem", "source": {"document": seen["slice_names"][0], "page": 1}},
            {"front": "B", "back": "b", "label": "Definition", "lecture": 99, "source": {"document": seen["slice_names"][0], "page": 3}},
            {"front": "C", "back": "c", "label": "Other", "source": {"document": seen["slice_names"][0], "page": 50}},
        ], "report": {"summary": "3", "possibleErrors": [], "unclear": [], "notDone": []}})
        return ok_events(req)
    fake_runner.handler = handler

    r = post_job(client, auth, {"lecture_number": 3, "lecture_title": "Commutators", "page_start": 8, "page_end": 10,
                                "existing_card_fronts": ["<b>Existing front</b> of a basis"]})
    assert r.status_code == 202, r.text
    job = finished(client, auth, r.json()["id"])
    assert job["status"] == "succeeded", job
    assert seen["slices"] == [3]
    p = seen["prompt"]
    assert "Incremental lecture range" in p and "Lecture 3 — Commutators" in p and "pages 8–10" in p
    assert "Existing front of a basis" in p and "chronological" in p and "+7" in p
    cards = job["result"]["cards"]
    assert [c["source"]["page"] for c in cards] == [8, 10, 10]  # 1->8, 3->10, 50 clamped to last page 10
    assert all(c["source"]["document"] == "Lecture notes/notes.pdf" for c in cards)
    assert [c["sourcePage"] for c in cards] == [8, 10, 10]
    assert all(c["lectureNumber"] == 3 and c["lecture"] == 3 for c in cards)


def test_range_job_beyond_document_fails_cleanly(client, auth, settings, fake_runner):
    put_pdf(settings, 5)
    r = post_job(client, auth, {"page_start": 20, "page_end": 30})
    job = finished(client, auth, r.json()["id"])
    assert job["status"] == "failed" and job["error"]["code"] == "bad_range"
    assert not fake_runner.requests


def test_range_job_validation_400(client, auth, settings):
    put_pdf(settings, 5)
    assert post_job(client, auth, {"page_start": 4, "page_end": 2}).status_code == 400
    assert post_job(client, auth, {"page_start": 0}).status_code == 400


def test_plain_job_unchanged_without_range(client, auth, settings, fake_runner):
    put_pdf(settings, 3)

    def handler(req):
        assert "Incremental lecture range" not in req.prompt
        write_out(req, {"cards": [{"front": "F", "back": "b", "label": "Other", "source": {"document": "Lecture notes/notes.pdf", "page": 2}}],
                        "report": {"summary": "", "possibleErrors": [], "unclear": [], "notDone": []}})
        return ok_events(req)
    fake_runner.handler = handler
    job = finished(client, auth, post_job(client, auth, {}).json()["id"])
    c = job["result"]["cards"][0]
    assert c["source"]["page"] == 2 and "lectureNumber" not in c and "sourcePage" not in c


def test_range_retry_reslices_from_original_documents(client, auth, settings, fake_runner):
    put_pdf(settings, 6)
    fake_runner.handler = lambda req: (write_out(req, {"cards": [], "report": {"summary": "", "possibleErrors": [], "unclear": [], "notDone": []}}), ok_events(req))[1]
    job = finished(client, auth, post_job(client, auth, {"page_start": 2, "page_end": 3}).json()["id"])
    assert job["params"]["rangeDocuments"] == ["Lecture notes/notes.pdf"]
    assert job["params"]["documents"][0].startswith(f"runs/{job['id']}/range/")


def test_range_slices_survive_concurrent_workspace_prepare_and_cleanup(client, auth, settings, fake_runner):
    put_pdf(settings, 8)
    checked = {}

    def handler(req):
        ws_root = Path(req.cwd)
        sliced = sorted((ws_root / "runs").glob("*/range/*.pdf"))
        assert len(sliced) == 1
        # Simulate a concurrent chat/explain request refreshing the course workspace.
        client.app.state.jobs.workspaces.prepare(COURSE_ID)
        checked["still_exists"] = sliced[0].is_file()
        checked["slice_path"] = sliced[0]
        checked["prompt_has_run_path"] = sliced[0].relative_to(ws_root).as_posix() in req.prompt
        assert f"course/runs/" not in req.prompt
        write_out(req, {"cards": [
            {"front": "A", "back": "a", "label": "Theorem",
             "source": {"document": sliced[0].relative_to(ws_root).as_posix(), "page": 1}},
        ], "report": {"summary": "1", "possibleErrors": [], "unclear": [], "notDone": []}})
        return ok_events(req)

    fake_runner.handler = handler
    r = post_job(client, auth, {"page_start": 3, "page_end": 5})
    assert r.status_code == 202
    job = finished(client, auth, r.json()["id"])
    assert job["status"] == "succeeded", job
    assert checked["still_exists"] is True
    assert checked["prompt_has_run_path"] is True
    # Cleaned up automatically with the run dir when the job completes.
    assert not checked["slice_path"].exists()
    assert job["result"]["cards"][0]["source"] == {"document": "Lecture notes/notes.pdf", "page": 3}


# ------------------------------------------------------------------ link-notes
PAGES = [
    {"page": 1, "lecture_number": 1, "lecture_title": "Lecture 1", "text": "1.1 Vector spaces\nA vector space over a field"},
    {"page": 2, "lecture_number": 1, "lecture_title": "Lecture 1", "text": "Definition of a basis. Linearly independent spanning set."},
    {"page": 5, "lecture_number": 3, "lecture_title": "Lecture 3", "text": "Theorem 3.2 Commutators of operators vanish"},
]
CARDS = [
    {"id": "c1", "front": "<b>Commutator</b> of operators", "back": "\\([A,B]=AB-BA\\)"},
    {"id": "c2", "front": "Definition of a basis", "back": "linearly independent spanning set"},
    {"id": "c3", "front": "Mystery", "back": "unrelated"},
]


def link_post(client, auth, cards=CARDS, pages=PAGES):
    return client.post("/v1/cards/link-notes", json={"course_name": "QM", "cards": cards, "pages": pages}, headers=auth)


def test_link_notes_happy_path_and_sanitising(client, auth, fake_runner):
    seen = {}

    def handler(req):
        seen["prompt"], seen["tools"] = req.prompt, req.tools
        return [RunEvent("result", {"text": "{}", "isError": False, "structuredOutput": {"links": [
            {"card_id": "c1", "lecture_number": 7, "lecture_title": "wrong", "source_page": 5, "section": " Commutators ", "confidence": 1.7, "suggested_order": 2},
            {"card_id": "c2", "source_page": 2, "section": "Basis", "confidence": 0.9, "suggested_order": 1},
            {"card_id": "c2", "source_page": 5, "confidence": 0.1},          # duplicate ignored
            {"card_id": "invented", "source_page": 1, "confidence": 0.9},     # unknown id ignored
        ]}})]
    fake_runner.handler = handler
    r = link_post(client, auth)
    assert r.status_code == 200, r.text
    links = {l["card_id"]: l for l in r.json()["links"]}
    assert list(links) == ["c1", "c2", "c3"]  # every input id preserved, input order
    assert links["c1"]["lecture_number"] == 3 and links["c1"]["lecture_title"] == "Lecture 3"  # taken from the page
    assert links["c1"]["confidence"] == 1.0 and links["c1"]["section"] == "Commutators" and links["c1"]["source_page"] == 5
    assert links["c2"]["source_page"] == 2 and links["c2"]["lecture_number"] == 1
    assert links["c3"] == {"card_id": "c3", "lecture_number": None, "lecture_title": None, "source_page": None,
                           "section": None, "confidence": 0.0, "suggested_order": 3}
    assert links["c2"]["suggested_order"] == 1 and links["c1"]["suggested_order"] == 2
    assert seen["tools"] == ""
    assert "p5 | L3" in seen["prompt"] and "Theorem 3.2" in seen["prompt"] and "Commutator of operators" in seen["prompt"]
    assert "<b>" not in seen["prompt"].split("Cards (")[1] and "\\(" not in seen["prompt"].split("Cards (")[1]


def test_link_notes_clamps_source_page_to_nearest_valid_page(client, auth, fake_runner):
    fake_runner.handler = lambda req: [RunEvent("result", {"text": "{}", "isError": False, "structuredOutput": {"links": [
        {"card_id": "c1", "source_page": 99, "confidence": 0.95},
        {"card_id": "c2", "source_page": 3, "confidence": 0.8},
    ]}})]
    links = {l["card_id"]: l for l in link_post(client, auth).json()["links"]}
    assert links["c1"]["source_page"] == 5 and links["c1"]["confidence"] == 0.5
    assert links["c2"]["source_page"] in (2, 5) and links["c2"]["confidence"] <= 0.5


def test_link_notes_chunks_large_decks_and_orders_globally(client, auth, fake_runner):
    cards = [{"id": f"k{i:03d}", "front": f"Front {i}", "back": "b"} for i in range(95)]
    pages = [{"page": n, "lecture_number": (n - 1) // 10 + 1, "text": f"page {n}"} for n in range(1, 51)]
    prompts = []

    def handler(req):
        prompts.append(req.prompt)
        import re
        ids = re.findall(r"^- (k\d{3}) \|", req.prompt, re.M)
        # Map card k -> page by reversed index so global order differs from input order.
        links = [{"card_id": cid, "source_page": 50 - int(cid[1:]) % 50, "confidence": 0.8, "suggested_order": i + 1}
                 for i, cid in enumerate(ids)]
        return [RunEvent("result", {"text": "{}", "isError": False, "structuredOutput": {"links": links}})]
    fake_runner.handler = handler
    r = link_post(client, auth, cards, pages)
    assert r.status_code == 200, r.text
    assert len(prompts) == 3  # 40 + 40 + 15
    assert all(len(re.findall(r"^- k\d{3} \|", p, re.M)) <= linking.CHUNK_SIZE for p in prompts)
    links = r.json()["links"]
    assert [l["card_id"] for l in links] == [c["id"] for c in cards]
    assert sorted(l["suggested_order"] for l in links) == list(range(1, 96))
    by_order = sorted(links, key=lambda l: l["suggested_order"])
    pages_in_order = [l["source_page"] for l in by_order]
    assert pages_in_order == sorted(pages_in_order)  # chronological by page


def test_link_notes_malformed_output_falls_back_to_heuristic(client, auth, fake_runner):
    fake_runner.handler = lambda req: [RunEvent("result", {"text": "I could not do that, sorry.", "isError": False})]
    r = link_post(client, auth)
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["heuristicChunks"] == 1
    links = {l["card_id"]: l for l in body["links"]}
    assert links["c2"]["source_page"] == 2 and 0 < links["c2"]["confidence"] <= 0.3
    assert links["c3"]["source_page"] is None and len(links) == 3
    # structured output of the wrong shape is treated the same way
    fake_runner.handler = lambda req: [RunEvent("result", {"text": "{}", "isError": False, "structuredOutput": {"links": "nope"}})]
    assert link_post(client, auth).json()["heuristicChunks"] == 1


def test_link_notes_never_modifies_cards_and_validates(client, auth, fake_runner):
    fake_runner.handler = lambda req: [RunEvent("result", {"text": "{}", "isError": False, "structuredOutput": {"links": [
        {"card_id": "c1", "source_page": 5, "confidence": 0.9, "front": "REWRITTEN", "back": "REWRITTEN"}]}})]
    body = link_post(client, auth).json()
    assert "REWRITTEN" not in json.dumps(body)
    assert set(body["links"][0]) == {"card_id", "lecture_number", "lecture_title", "source_page", "section", "confidence", "suggested_order"}
    assert client.post("/v1/cards/link-notes", json={"cards": [{"front": "x"}]}, headers=auth).status_code == 422
    assert client.post("/v1/cards/link-notes", json={"cards": [], "pages": [{"page": 0, "text": ""}]}, headers=auth).status_code == 422
    assert client.post("/v1/cards/link-notes", json={"cards": [], "pages": []}).status_code in (401, 403)
    empty = client.post("/v1/cards/link-notes", json={"cards": [], "pages": []}, headers=auth)
    assert empty.status_code == 200 and empty.json()["links"] == []


def test_link_notes_no_pages_returns_unlinked(client, auth, fake_runner):
    r = link_post(client, auth, pages=[])
    assert r.status_code == 200 and not fake_runner.requests
    assert [l["source_page"] for l in r.json()["links"]] == [None] * 3


def test_page_index_shrinks_to_budget():
    pages = [{"page": n, "text": ("word " * 200)} for n in range(1, 1500)]
    assert len(linking.format_page_index(pages)) <= linking.PAGE_INDEX_BUDGET * 2
    assert linking.page_headings("Intro\n1.2 Spectral theorem\nTheorem 4 (Cayley)\nrandom") == ["1.2 Spectral theorem", "Theorem 4 (Cayley)"]
