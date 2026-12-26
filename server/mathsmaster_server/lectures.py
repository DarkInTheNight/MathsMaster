"""AI lecture detection for uploaded lecture-note PDFs (`POST /v1/notes/detect-lectures`).

Strictly marker based: lectures have no titles and are not split by topic; a new lecture starts wherever the
notes literally say "Lecture N" (anywhere on a page, even mid-page). Every lecture is titled "Lecture N".
Typed PDFs: the top of every page goes to the fast AI lane as a compact page index. Scanned / handwritten
PDFs: FULL pages are rendered and stitched into 2x2 contact sheets (`PAGE n` bar per tile). After the first
pass any missing numbers in 1..max are hunted in a targeted high-res pass over only the bounded gap pages.
"""

from __future__ import annotations

import asyncio
import logging
import re
import shutil
import tempfile
import uuid
from pathlib import Path

from .claude.jobs import RunFailed, run_claude
from .claude.runner import RunRequest, RunnerRouter
from .claude.scan import MIN_TEXT_CHARS, PdfToolsMissing, PdfTools, PdfUnreadable
from .config import Settings
from .util import parse_json_payload

log = logging.getLogger("mathsmaster.lectures")

TEXT_LINES = 12
TEXT_CHARS = 400
TEXT_BATCH_PAGES = 100
SHEET_PAGES = 4          # full pages per contact sheet (2x2)
SHEET_COLS = 2
SHEETS_PER_CALL = 2      # contact sheets per AI call
RENDER_LONG_EDGE = 1500  # portrait page -> ~1060 px wide
TILE_WIDTH = 900
HEADER_H = 56
JPEG_QUALITY = 80
MAX_PAGES = 600
LECTURE_CONCURRENCY = 3  # parallel vision/text AI calls per server (fast lane is otherwise 2)
# gap recovery: 2 pages side by side, bigger tiles; bounded number of calls
RECOVERY_SHEET_PAGES = 2
RECOVERY_TILE_WIDTH = 1200
RECOVERY_RENDER_LONG_EDGE = 1900
RECOVERY_SHEETS_PER_CALL = 3
MAX_RECOVERY_CALLS = 12
# sub-page vertical cropping
MID_PAGE_Y = 0.08        # a marker lower than this fraction starts a lecture mid-page
Y_MARGIN = 0.015         # buffer kept above the "Lecture N" heading
MIN_SPAN_Y = 0.05        # smallest start_y..end_y span on a shared page
RULER_STEPS = tuple(i / 10 for i in range(1, 10))

STARTS_SCHEMA = {
    "type": "object",
    "properties": {
        "starts": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "page": {"type": "integer"},
                    "number": {"type": "integer"},
                    "y": {"type": "number"},
                    "confidence": {"type": "number"},
                },
                "required": ["page", "number"],
            },
        },
    },
    "required": ["starts"],
}


class LectureDetectError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


# ------------------------------------------------------------------ text path
def page_snippet(text: str) -> str:
    """Top of a page: first non-blank lines (up to TEXT_LINES), capped at TEXT_CHARS."""
    lines = [re.sub(r"\s+", " ", ln).strip() for ln in text.splitlines()]
    lines = [ln for ln in lines if ln][:TEXT_LINES]
    return " | ".join(lines)[:TEXT_CHARS]


def text_prompt(course_name: str, page_count: int, snippets: list[tuple[int, str]]) -> str:
    index = "\n".join(f"[page {p}] {s}" for p, s in snippets)
    course = f" for the course \"{course_name}\"" if course_name else ""
    return (
        f"# Task: locate explicit lecture markers in lecture notes{course}\n\n"
        f"The notes PDF has {page_count} pages. Below is the top of each page that has typed text.\n\n"
        f"{index}\n\n"
        "Find ONLY explicit lecture markers: text that literally reads \"Lecture 1\", \"Lecture 2\", \"Lect 3\", "
        "\"L4\" etc. Lectures have no titles and are NOT divided by topic: never split on section headings, "
        "theorems or new topics, and never invent titles or numbers. Report each marker as its page and the "
        "lecture number written there.\n\n"
        'Return ONLY JSON: {"starts": [{"page": 1, "number": 1}]}'
    )


# ------------------------------------------------------------------ vision path
def draw_ruler(tile, step_fracs=RULER_STEPS):
    """Draw thin tick marks + tiny labels (0.1 .. 0.9, top-down) on both side margins of a page tile (in place)."""
    from PIL import ImageDraw, ImageFont

    try:
        font = ImageFont.load_default(size=16)
    except TypeError:
        font = ImageFont.load_default()
    d = ImageDraw.Draw(tile)
    w, h = tile.size
    colour = (220, 0, 90)
    for f in step_fracs:
        y = round(f * h)
        ln = 34 if abs(f - 0.5) < 1e-9 else 22
        d.line([(0, y), (ln, y)], fill=colour, width=2)
        d.line([(w - ln, y), (w, y)], fill=colour, width=2)
        label = f"{f:.1f}"
        d.text((ln + 3, y - 9), label, fill=colour, font=font)
        d.text((w - ln - 34, y - 9), label, fill=colour, font=font)
    return tile


def make_contact_sheet(tiles: list[tuple[int, Path]], out: Path, cols: int = SHEET_COLS,
                       tile_width: int = TILE_WIDTH) -> Path:
    """Stitch (page, image) tiles of FULL pages into one JPEG, each under a bold `PAGE n` bar."""
    from PIL import Image, ImageDraw, ImageFont

    try:
        font = ImageFont.load_default(size=40)
    except TypeError:  # old Pillow: no sized default font
        font = ImageFont.load_default()
    cells = []
    for page, path in tiles:
        with Image.open(path) as im:
            im = im.convert("RGB")
            ratio = tile_width / im.width
            cells.append((page, draw_ruler(im.resize((tile_width, max(1, round(im.height * ratio)))))))
    cols = max(1, min(cols, len(cells)))
    rows = (len(cells) + cols - 1) // cols
    row_h = [max(c[1].height for c in cells[r * cols:(r + 1) * cols]) + HEADER_H for r in range(rows)]
    sheet = Image.new("RGB", (cols * tile_width + (cols + 1) * 6, sum(row_h) + (rows + 1) * 6), "white")
    draw = ImageDraw.Draw(sheet)
    y = 6
    for r in range(rows):
        for c, (page, tile) in enumerate(cells[r * cols:(r + 1) * cols]):
            x = 6 + c * (tile_width + 6)
            draw.rectangle([x, y, x + tile_width, y + HEADER_H], fill="black")
            draw.text((x + 14, y + 6), f"PAGE {page}", fill="yellow", font=font)
            sheet.paste(tile, (x, y + HEADER_H))
            draw.rectangle([x, y, x + tile_width, y + HEADER_H + tile.height], outline="black", width=2)
        y += row_h[r] + 6
    out.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(out, "JPEG", quality=JPEG_QUALITY)
    return out


def chunk(seq: list, n: int) -> list[list]:
    return [seq[i:i + n] for i in range(0, len(seq), n)]


RULES = (
    "Find ONLY explicit lecture markers: handwritten or printed text that literally reads \"Lecture 1\", "
    "\"Lecture 2\", \"Lect 3\", \"L4\" etc. A marker can be ANYWHERE on a page (top, middle or bottom: a new "
    "lecture starts wherever the previous one ended, sometimes mid-proof), so scan the whole page. Two "
    "markers may be on the same page: report both. Lectures have no titles and are NOT divided by topic: never "
    "split on section headings, theorems, dates or new topics, and never invent markers or numbers. Report each "
    "marker as the PAGE it is on and the lecture `number` written there."
)

Y_RULES = (
    "Every page tile has a thin vertical ruler on its left and right edges: pink ticks labelled 0.1, 0.2 ... 0.9 "
    "(top-down: 0.0 = top edge of the page, 1.0 = bottom edge). For every marker also report `y`: the vertical "
    "position on that page, read off the ruler, JUST ABOVE the \"Lecture N\" heading (the top of the heading minus "
    "about 0.015), so the heading itself is included in Lecture N and not in the previous lecture. A marker at "
    "the very top of a page has y 0.0."
)


def vision_prompt(course_name: str, page_count: int, sheets: list[tuple[str, list[int]]]) -> str:
    listing = "\n".join(f"- {name}: pages {pages[0]}–{pages[-1]}" for name, pages in sheets)
    course = f" for the course \"{course_name}\"" if course_name else ""
    return (
        f"# Task: locate explicit \"Lecture N\" markers in handwritten/scanned lecture notes{course}\n\n"
        f"The notes PDF has {page_count} pages. Open each contact sheet with Read / read_file. Each tile shows "
        f"one FULL page under a black bar stamped `PAGE n` (n = the real PDF page number):\n{listing}\n\n"
        f"{RULES}\n\n{Y_RULES}\n\n"
        'Return ONLY JSON: {"starts": [{"page": 1, "number": 1, "y": 0.42}]}'
    )


def recovery_prompt(course_name: str, page_count: int, missing: list[int], lo: int, hi: int,
                    sheets: list[tuple[str, list[int]]]) -> str:
    listing = "\n".join(f"- {name}: pages {pages[0]}–{pages[-1]}" for name, pages in sheets)
    want = ", ".join(f"\"Lecture {k}\"" for k in missing)
    course = f" for the course \"{course_name}\"" if course_name else ""
    return (
        f"# Task: find missing lecture markers{course}\n\n"
        f"These notes ({page_count} pages) number their lectures by writing \"Lecture N\" where each starts. "
        f"A first pass missed {want}, which must be written somewhere on pages {lo}–{hi} "
        f"(possibly mid-page, possibly sharing a page with another marker). Open each high-resolution sheet "
        f"with Read / read_file; tiles show FULL pages under a black `PAGE n` bar:\n{listing}\n\n"
        f"Look carefully over every part of every page for {want} (also written \"Lect\" or \"L\" + number). "
        "Report ONLY markers you can actually see; if one is genuinely not there, omit it. Never invent markers "
        f"or titles.\n\n{Y_RULES}\n\n"
        'Return ONLY JSON: {"starts": [{"page": 1, "number": 1, "y": 0.42}]}'
    )


# ------------------------------------------------------------------ normalisation
def _to_float(v, default: float) -> float:
    try:
        return max(0.0, min(1.0, float(v)))
    except (TypeError, ValueError):
        return default


def clean_markers(raw_starts: list, page_count: int) -> dict[int, dict]:
    """Raw answers -> {number: {page, number, confidence}}; one entry per lecture number (best confidence)."""
    best: dict[int, dict] = {}
    for item in raw_starts if isinstance(raw_starts, list) else []:
        if not isinstance(item, dict):
            continue
        try:
            page = int(item.get("page"))  # type: ignore[arg-type]
            number = int(item.get("number"))  # type: ignore[arg-type]
        except (TypeError, ValueError):
            continue
        if number < 1 or page < 1 or page > page_count:
            continue
        entry = {"page": page, "number": number, "confidence": _to_float(item.get("confidence"), 0.8),
                 "y": _to_float(item.get("y"), 0.0) if item.get("y") is not None else 0.0}
        if number not in best or entry["confidence"] > best[number]["confidence"]:
            best[number] = entry
    return best


def monotonic(markers: dict[int, dict]) -> list[dict]:
    """Lecture numbers must rise with page number; drop markers that contradict the majority order."""
    items = sorted(markers.values(), key=lambda m: m["number"])
    # longest subsequence with non-decreasing page (O(n^2), n is tiny)
    n = len(items)
    best, prev = [1] * n, [-1] * n
    for i in range(n):
        for j in range(i):
            if items[j]["page"] <= items[i]["page"] and best[j] + 1 > best[i]:
                best[i], prev[i] = best[j] + 1, j
    if not n:
        return []
    i = max(range(n), key=lambda k: best[k])
    out = []
    while i != -1:
        out.append(items[i])
        i = prev[i]
    return out[::-1]


def normalize_starts(raw_starts: list, page_count: int) -> list[dict]:
    """Raw markers -> lectures titled strictly "Lecture N", ranges covering 1..page_count.

    Several lectures may start on one page; a lecture whose successor starts on the same page ends there
    (end_page >= start_page always)."""
    starts = monotonic(clean_markers(raw_starts, page_count))
    if not starts:
        starts = [{"page": 1, "number": 1, "confidence": 0.3, "y": 0.0}]
    else:
        starts = [dict(s) for s in starts]
        starts[0]["page"] = 1  # front matter belongs to the first lecture
        starts[0]["y"] = 0.0
    for s in starts:
        s["y"] = min(0.95, max(0.0, s.get("y", 0.0)))
        if s["y"] <= MID_PAGE_Y:
            s["y"] = 0.0
    out = []
    for i, s in enumerate(starts):
        end_page, end_y = page_count, 1.0
        if i + 1 < len(starts):
            nxt = starts[i + 1]
            if nxt["y"] > MID_PAGE_Y:  # next lecture starts partway down its page: share that page
                end_page, end_y = nxt["page"], nxt["y"]
            else:
                end_page = max(s["page"], nxt["page"] - 1)
        if end_page == s["page"]:
            end_y = min(1.0, max(end_y, s["y"] + MIN_SPAN_Y))
        out.append({"number": s["number"], "title": f"Lecture {s['number']}", "start_page": s["page"],
                    "end_page": end_page, "start_y": round(s["y"], 3), "end_y": round(end_y, 3),
                    "confidence": round(s["confidence"], 2)})
    return out


def missing_gaps(markers: list[dict], page_count: int) -> list[tuple[list[int], int, int]]:
    """Missing numbers in 1..max grouped by bounding found markers -> [(numbers, lo_page, hi_page)]."""
    by_num = {m["number"]: m["page"] for m in markers}
    if not by_num:
        return []
    groups: dict[tuple[int, int], list[int]] = {}
    for k in range(1, max(by_num) + 1):
        if k in by_num:
            continue
        lo = next((by_num[j] for j in range(k - 1, 0, -1) if j in by_num), 1)
        hi = next((by_num[j] for j in range(k + 1, max(by_num) + 1) if j in by_num), page_count)
        groups.setdefault((lo, hi), []).append(k)
    return [(nums, lo, hi) for (lo, hi), nums in sorted(groups.items())]


# ------------------------------------------------------------------ detector
class LectureDetector:
    def __init__(self, settings: Settings, router: RunnerRouter, tools: PdfTools):
        self.settings, self.router, self.tools = settings, router, tools
        self._sem = asyncio.Semaphore(max(settings.fast_concurrency, LECTURE_CONCURRENCY))

    async def _ask(self, prompt: str, cwd: Path) -> list:
        """One fast-lane AI call; returns raw `starts` (empty when the output is malformed)."""
        lane = self.router.resolve("fast")
        while True:
            req = RunRequest(
                prompt=prompt, cwd=cwd, session_id=str(uuid.uuid4()), resume=False, model=lane.model,
                tools="Read", effort=lane.effort, timeout_s=self.settings.lectures_timeout_s,
                extra_args=lane.extra_args, no_session_persistence=True, disable_auto_memory=True,
                json_schema=STARTS_SCHEMA, warm=False,
            )
            try:
                async with self._sem:
                    result = await run_claude(lane.runner, req, lambda _ev: None)
                break
            except RunFailed as exc:
                fb = self.router.fallback_for("fast", lane, exc.code)
                if fb is not None:
                    log.warning("lectures.detect: %s failed (%s); falling back to %s", lane.provider, exc.code, fb.provider)
                    lane = fb
                    continue
                status = {"claude_auth": 503, "claude_missing": 503, "claude_limit": 429, "timeout": 504}.get(exc.code, 502)
                raise LectureDetectError(status, exc.code, exc.message) from exc
        payload = parse_json_payload(result)
        starts = payload.get("starts") if isinstance(payload, dict) else None
        if not isinstance(starts, list):
            log.warning("lectures.detect: malformed AI output ignored")
            return []
        return starts

    async def detect(self, pdf: Path, course_name: str = "", progress=None) -> dict:
        """`progress(message, pages_done, page_count)` is called as work advances (optional)."""
        def note(msg: str, done: int, total: int) -> None:
            if progress is not None:
                progress(msg, done, total)

        if not self.router.available_for("fast"):
            raise LectureDetectError(503, "ai_unavailable", "AI runner is not available on this server")
        try:
            page_count = await asyncio.to_thread(self.tools.page_count, pdf)
            texts = await asyncio.to_thread(self.tools.all_text, pdf, page_count)
        except PdfToolsMissing as exc:
            raise LectureDetectError(503, "pdf_tools_missing", str(exc)) from exc
        except PdfUnreadable as exc:
            raise LectureDetectError(400, "bad_pdf", f"could not read PDF: {exc}") from exc
        if page_count < 1 or page_count > MAX_PAGES:
            raise LectureDetectError(400, "bad_pdf", f"PDF must have 1..{MAX_PAGES} pages")

        typed = [p for p in range(1, page_count + 1)
                 if len(re.sub(r"\s+", "", texts[p - 1])) >= MIN_TEXT_CHARS]
        scanned = [p for p in range(1, page_count + 1) if p not in set(typed)]
        method = "text" if not scanned else "vision" if not typed else "hybrid"

        raw: list = []
        note("Rendering pages…" if scanned else "Reading text layer…", 0, page_count)
        with tempfile.TemporaryDirectory(prefix="mm-lectures-") as tmp:
            root = Path(tmp)
            jobs: list[tuple[list[int], object]] = []  # (pages covered, coroutine)
            for group in chunk(typed, TEXT_BATCH_PAGES):
                snippets = [(p, page_snippet(texts[p - 1])) for p in group]
                jobs.append((group, self._ask(text_prompt(course_name, page_count, snippets), root)))
            if scanned:
                jobs += await self._vision_jobs(pdf, scanned, page_count, course_name, root)
            done_pages = 0

            async def run(pages: list[int], coro):
                nonlocal done_pages
                part = await coro
                done_pages += len(pages)
                lo, hi = min(pages), max(pages)
                note(f"Scanned pages {lo}–{hi} ({done_pages} of {page_count})…", min(done_pages, page_count), page_count)
                return part

            note(f"Scanning {page_count} pages…", 0, page_count)
            for part in await asyncio.gather(*(run(pg, c) for pg, c in jobs)):
                raw.extend(part)
            note("Checking missing lectures…", page_count, page_count)
            await self._apply_text_y(pdf, raw, set(typed))
            try:
                raw.extend(await self._recover(pdf, raw, page_count, course_name, root))
            except LectureDetectError:
                raise
            except Exception:  # recovery is best effort; keep the first-pass result
                log.exception("lectures.detect: gap recovery failed")
        return {"lectures": normalize_starts(raw, page_count), "page_count": page_count, "method": method}

    async def _apply_text_y(self, pdf: Path, raw: list, typed: set[int]) -> None:
        """Typed pages: exact start `y` from the text layer's line boxes (overrides any model guess)."""
        pages = sorted({int(i["page"]) for i in raw if isinstance(i, dict) and isinstance(i.get("page"), int)
                        and i["page"] in typed})
        if not pages:
            return
        try:
            ys = await asyncio.to_thread(self.tools.marker_ys, pdf, pages)
        except Exception:  # best effort: markers then start at the top of their page
            log.exception("lectures.detect: text y lookup failed")
            ys = {}
        for item in raw:
            if isinstance(item, dict) and item.get("page") in typed:
                y = ys.get(item["page"], {}).get(item.get("number"))
                item["y"] = max(0.0, y - Y_MARGIN) if y is not None else 0.0

    async def _render_sheets(self, pdf: Path, pages: list[int], root: Path, prefix: str, per_sheet: int,
                             long_edge: int, tile_width: int, cols: int) -> list[tuple[str, list[int]]]:
        """Render FULL pages (contiguous runs share a pdftoppm call) into labelled contact sheets."""
        sheets: list[tuple[str, list[int]]] = []

        def build() -> None:
            raw_dir = root / f"raw-{prefix}"
            for idx, group in enumerate(chunk(pages, per_sheet), 1):
                tiles: list[tuple[int, Path]] = []
                runs: list[tuple[int, int]] = []
                for p in group:
                    if runs and p == runs[-1][1] + 1:
                        runs[-1] = (runs[-1][0], p)
                    else:
                        runs.append((p, p))
                for a, b in runs:
                    tiles += self.tools.render(pdf, a, b, raw_dir, long_edge, JPEG_QUALITY)
                name = f"{prefix}-{idx:02d}.jpg"
                make_contact_sheet(tiles, root / name, cols=cols, tile_width=tile_width)
                sheets.append((name, [p for p, _ in tiles]))
                shutil.rmtree(raw_dir, ignore_errors=True)

        try:
            await asyncio.to_thread(build)
        except PdfToolsMissing as exc:
            raise LectureDetectError(503, "pdf_tools_missing", str(exc)) from exc
        except PdfUnreadable as exc:
            raise LectureDetectError(400, "bad_pdf", f"could not render PDF: {exc}") from exc
        return sheets

    async def _vision_jobs(self, pdf: Path, scanned: list[int], page_count: int, course_name: str, root: Path) -> list:
        """First pass: full pages, 2x2 per sheet, a couple of sheets per AI call (calls run in parallel)."""
        sheets = await self._render_sheets(pdf, scanned, root, "sheet", SHEET_PAGES, RENDER_LONG_EDGE,
                                           TILE_WIDTH, SHEET_COLS)
        return [([p for _, pgs in batch for p in pgs], self._ask(vision_prompt(course_name, page_count, batch), root))
                for batch in chunk(sheets, SHEETS_PER_CALL)]

    async def _recover(self, pdf: Path, raw: list, page_count: int, course_name: str, root: Path) -> list:
        """Hunt numbers missing from 1..max on ONLY the bounded gap pages, at higher resolution."""
        found = monotonic(clean_markers(raw, page_count))
        gaps = missing_gaps(found, page_count)
        if not gaps:
            return []
        jobs, budget = [], MAX_RECOVERY_CALLS
        for gi, (nums, lo, hi) in enumerate(gaps):
            if budget <= 0:
                break
            sheets = await self._render_sheets(pdf, list(range(lo, hi + 1)), root, f"gap{gi}-{lo}",
                                               RECOVERY_SHEET_PAGES, RECOVERY_RENDER_LONG_EDGE,
                                               RECOVERY_TILE_WIDTH, RECOVERY_SHEET_PAGES)
            for batch in chunk(sheets, RECOVERY_SHEETS_PER_CALL)[:budget]:
                budget -= 1
                jobs.append(self._ask(recovery_prompt(course_name, page_count, nums, lo, hi, batch), root))
        known = {m["number"] for m in found}
        wanted = {k for nums, _, _ in gaps for k in nums}
        out: list = []
        for part in await asyncio.gather(*jobs):
            out.extend(i for i in part if isinstance(i, dict) and i.get("number") in wanted - known)
        return out


# ------------------------------------------------------------------ async jobs
JOB_TTL_S = 3600
JOB_TIMEOUT_S = 600


class LectureJobs:
    """In-memory async Detect-Lectures jobs: `start()` returns a job id at once; poll `get()` for progress/result."""

    def __init__(self, detector: LectureDetector, timeout_s: int = JOB_TIMEOUT_S, ttl_s: int = JOB_TTL_S):
        self.detector, self.timeout_s, self.ttl_s = detector, timeout_s, ttl_s
        self._jobs: dict[str, dict] = {}
        self._tasks: set[asyncio.Task] = set()

    def _purge(self) -> None:
        import time
        now = time.time()
        for jid in [j for j, v in self._jobs.items() if v["finished"] and now - v["finished"] > self.ttl_s]:
            del self._jobs[jid]

    @staticmethod
    def public(job: dict) -> dict:
        return {k: job[k] for k in ("job_id", "status", "progress", "pages_done", "page_count", "result", "error")}

    def start(self, pdf: Path, tmp_dir: Path | None, course_name: str) -> dict:
        """Takes ownership of `pdf` (and `tmp_dir`, removed when the task ends)."""
        self._purge()
        job = {"job_id": "dl_" + uuid.uuid4().hex[:16], "status": "queued", "progress": "Starting…",
               "pages_done": 0, "page_count": 0, "result": None, "error": None, "finished": 0.0}
        self._jobs[job["job_id"]] = job
        task = asyncio.create_task(self._run(job, pdf, tmp_dir, course_name))
        self._tasks.add(task)
        task.add_done_callback(self._tasks.discard)
        return self.public(job)

    def get(self, job_id: str) -> dict | None:
        self._purge()
        job = self._jobs.get(job_id)
        return self.public(job) if job else None

    async def stop(self) -> None:
        """Cancel all in-flight lecture detection tasks and wait for temp PDFs to be cleaned up."""
        tasks = list(self._tasks)
        for task in tasks:
            task.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)

    async def _run(self, job: dict, pdf: Path, tmp_dir: Path | None, course_name: str) -> None:
        import time

        def progress(msg: str, done: int, total: int) -> None:
            job.update(progress=msg, pages_done=done, page_count=total)

        job["status"] = "running"
        try:
            job["result"] = await asyncio.wait_for(self.detector.detect(pdf, course_name, progress), self.timeout_s)
            job.update(status="done", progress="Done", pages_done=job["result"]["page_count"],
                       page_count=job["result"]["page_count"])
        except asyncio.CancelledError:
            job.update(status="error", progress="Cancelled",
                       error={"code": "cancelled", "message": "server shutting down"})
            raise
        except asyncio.TimeoutError:
            job.update(status="error", progress="Timed out",
                       error={"code": "timeout", "message": f"detection exceeded {self.timeout_s}s"})
        except LectureDetectError as exc:
            job.update(status="error", progress="Failed", error={"code": exc.code, "message": exc.message})
        except Exception as exc:  # never lose a job silently
            log.exception("lectures job failed")
            job.update(status="error", progress="Failed", error={"code": "internal", "message": str(exc)[:300]})
        finally:
            job["finished"] = time.time()
            if tmp_dir is not None:
                shutil.rmtree(tmp_dir, ignore_errors=True)
            else:
                pdf.unlink(missing_ok=True)
