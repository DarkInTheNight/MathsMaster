"""v0.28: async detect-lectures jobs (POST .../start + GET .../{job_id})."""
import time

from mathsmaster_server import lectures
from mathsmaster_server.claude.runner import RunEvent

from test_v26_detect_lectures import FakeTools, PDF, answer, make_client


def start(c, auth, data=PDF):
    return c.post("/v1/notes/detect-lectures/start", headers=auth,
                  files={"file": ("n.pdf", data, "application/pdf")}, data={"course_name": "VM"})


def wait(c, auth, jid, timeout=10):
    end = time.time() + timeout
    while time.time() < end:
        r = c.get(f"/v1/notes/detect-lectures/{jid}", headers=auth)
        assert r.status_code == 200
        if r.json()["status"] in ("done", "error"):
            return r.json()
        time.sleep(0.02)
    raise AssertionError("job did not finish")


def test_start_poll_done_with_progress(settings, fake_runner, auth):
    fake_runner.handler = lambda req: answer([{"page": 1, "number": 1}, {"page": 9, "number": 2}])
    with make_client(settings, fake_runner, FakeTools(16)) as c:
        r = start(c, auth)
        assert r.status_code == 202
        j = r.json()
        assert j["job_id"].startswith("dl_") and j["status"] == "queued" and j["progress"] == "Starting…"
        done = wait(c, auth, j["job_id"])
    assert done["status"] == "done" and done["error"] is None
    assert done["pages_done"] == done["page_count"] == 16
    assert done["result"]["method"] == "vision" and [l["start_page"] for l in done["result"]["lectures"]] == [1, 9]


def test_error_job(settings, fake_runner, auth):
    def boom(req):
        raise RuntimeError("boom")
    fake_runner.handler = boom
    with make_client(settings, fake_runner, FakeTools(5)) as c:
        done = wait(c, auth, start(c, auth).json()["job_id"])
    assert done["status"] == "error" and done["result"] is None and done["error"]["code"]


def test_bad_pdf_rejected_and_unknown_job(settings, fake_runner, auth):
    with make_client(settings, fake_runner, FakeTools(5)) as c:
        assert start(c, auth, data=b"nope").status_code == 400
        assert c.get("/v1/notes/detect-lectures/dl_nope", headers=auth).status_code == 404
        assert c.post("/v1/notes/detect-lectures/start", files={"file": ("n.pdf", PDF)}).status_code == 401
        assert c.get("/v1/notes/detect-lectures/dl_x").status_code == 401


def test_start_exempt_from_json_body_limit(settings, fake_runner, auth):
    fake_runner.handler = lambda req: answer([{"page": 1, "number": 1}])
    with make_client(settings, fake_runner, FakeTools(4)) as c:
        c.app.state.max_json_body_bytes = 512
        big = b"%PDF-1.4 " + b"x" * 4096
        r = start(c, auth, data=big)
        assert r.status_code == 202
        assert wait(c, auth, r.json()["job_id"])["status"] == "done"


def test_jobs_progress_and_cleanup(tmp_path):
    import asyncio

    class D:
        async def detect(self, pdf, course, progress):
            progress("Scanning pages 1–8 of 16…", 8, 16)
            await asyncio.sleep(0.05)
            return {"lectures": [], "page_count": 16, "method": "vision"}

    async def go():
        jobs = lectures.LectureJobs(D(), ttl_s=0)
        pdf = tmp_path / "a.pdf"; pdf.write_bytes(b"%PDF")
        j = jobs.start(pdf, None, "")
        await asyncio.sleep(0.02)
        mid = jobs.get(j["job_id"])
        assert mid["status"] == "running" and mid["pages_done"] == 8 and mid["page_count"] == 16
        await asyncio.sleep(0.1)
        assert not pdf.exists()
        await asyncio.sleep(0.01)
        assert jobs.get(j["job_id"]) is None  # ttl purge
    asyncio.run(go())


def test_lecture_jobs_stop_cancels_inflight_and_removes_tmp_dir(tmp_path):
    import asyncio

    started = asyncio.Event()

    class SlowDetector:
        async def detect(self, pdf, course, progress):
            started.set()
            await asyncio.sleep(60)
            return {"lectures": [], "page_count": 1, "method": "text"}

    async def go():
        jobs = lectures.LectureJobs(SlowDetector())
        up_dir = tmp_path / "mm-lecup-test"
        up_dir.mkdir()
        pdf = up_dir / "notes.pdf"
        pdf.write_bytes(b"%PDF-1.4")
        j = jobs.start(pdf, up_dir, "Analysis")
        await started.wait()
        assert up_dir.exists()
        await jobs.stop()
        assert not up_dir.exists()
        assert not jobs._tasks
        status = jobs.get(j["job_id"])
        assert status["status"] == "error" and status["error"]["code"] == "cancelled"

    asyncio.run(go())
