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
# gap recovery: 2 pages side by side, bigger tiles; bounded number of calls
RECOVERY_SHEET_PAGES = 2
RECOVERY_TILE_WIDTH = 1200
RECOVERY_RENDER_LONG_EDGE = 1900
RECOVERY_SHEETS_PER_CALL = 3
MAX_RECOVERY_CALLS = 12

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
            cells.append((page, im.resize((tile_width, max(1, round(im.height * ratio))))))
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


def vision_prompt(course_name: str, page_count: int, sheets: list[tuple[str, list[int]]]) -> str:
    listing = "\n".join(f"- {name}: pages {pages[0]}–{pages[-1]}" for name, pages in sheets)
    course = f" for the course \"{course_name}\"" if course_name else ""
    return (
        f"# Task: locate explicit \"Lecture N\" markers in handwritten/scanned lecture notes{course}\n\n"
        f"The notes PDF has {page_count} pages. Open each contact sheet with Read / read_file. Each tile shows "
        f"one FULL page under a black bar stamped `PAGE n` (n = the real PDF page number):\n{listing}\n\n"
        f"{RULES}\n\n"
        'Return ONLY JSON: {"starts": [{"page": 1, "number": 1}]}'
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
        "or titles.\n\n"
        'Return ONLY JSON: {"starts": [{"page": 1, "number": 1}]}'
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
        entry = {"page": page, "number": number, "confidence": _to_float(item.get("confidence"), 0.8)}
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
        starts = [{"page": 1, "number": 1, "confidence": 0.3}]
    else:
        starts = [dict(s) for s in starts]
        starts[0]["page"] = 1  # front matter belongs to the first lecture
    out = []
    for i, s in enumerate(starts):
        if i + 1 < len(starts):
            end = max(s["page"], starts[i + 1]["page"] - 1)
        else:
            end = page_count
        out.append({"number": s["number"], "title": f"Lecture {s['number']}", "start_page": s["page"],
                    "end_page": end, "confidence": round(s["confidence"], 2)})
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
        self._sem = asyncio.Semaphore(settings.fast_concurrency)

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

    async def detect(self, pdf: Path, course_name: str = "") -> dict:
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
        with tempfile.TemporaryDirectory(prefix="mm-lectures-") as tmp:
            root = Path(tmp)
            jobs = []
            for i, group in enumerate(chunk(typed, TEXT_BATCH_PAGES)):
                snippets = [(p, page_snippet(texts[p - 1])) for p in group]
                jobs.append(self._ask(text_prompt(course_name, page_count, snippets), root))
            if scanned:
                jobs += await self._vision_jobs(pdf, scanned, page_count, course_name, root)
            for part in await asyncio.gather(*jobs):
                raw.extend(part)
            try:
                raw.extend(await self._recover(pdf, raw, page_count, course_name, root))
            except LectureDetectError:
                raise
            except Exception:  # recovery is best effort; keep the first-pass result
                log.exception("lectures.detect: gap recovery failed")
        return {"lectures": normalize_starts(raw, page_count), "page_count": page_count, "method": method}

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
        return [self._ask(vision_prompt(course_name, page_count, batch), root)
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
