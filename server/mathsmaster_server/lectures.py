"""AI lecture detection for uploaded lecture-note PDFs (`POST /v1/notes/detect-lectures`).

Typed PDFs: the top of every page (first ~12 lines / 400 chars) goes to the fast AI lane as a compact
page index. Scanned / handwritten PDFs: pages are rendered small, their top halves stitched into labelled
contact sheets (`PAGE n` header bar per tile), and a few sheets per AI call identify where new lectures
start. Mixed PDFs use both paths. The raw answers are normalised into contiguous 1-indexed ranges.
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
SHEET_PAGES = 8          # tiles per contact sheet
SHEETS_PER_CALL = 3      # contact sheets per AI call
RENDER_LONG_EDGE = 1000  # portrait page -> ~700 px wide
TILE_WIDTH = 700
HEADER_H = 44
JPEG_QUALITY = 75
MAX_PAGES = 600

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
                    "title": {"type": "string"},
                    "confidence": {"type": "number"},
                },
                "required": ["page"],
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
        f"# Task: find where each lecture starts in lecture notes{course}\n\n"
        f"The notes PDF has {page_count} pages. Below is the top of each page that has typed text.\n\n"
        f"{index}\n\n"
        "Identify every page where a NEW lecture starts (headings like \"Lecture 4\", \"L4\", a date line, "
        "or a major new topic heading that clearly opens a lecture). Do not list ordinary section headings "
        "inside a lecture. Give each start its lecture `number` (if printed), a short `title`, and a `confidence` 0..1.\n\n"
        'Return ONLY JSON: {"starts": [{"page": 1, "number": 1, "title": "...", "confidence": 0.9}]}'
    )


# ------------------------------------------------------------------ vision path
def make_contact_sheet(tiles: list[tuple[int, Path]], out: Path, cols: int = 2) -> Path:
    """Stitch (page, image) tiles into one JPEG; each tile is the top half of the page under a bold `PAGE n` bar."""
    from PIL import Image, ImageDraw, ImageFont

    try:
        font = ImageFont.load_default(size=30)
    except TypeError:  # old Pillow: no sized default font
        font = ImageFont.load_default()
    cells = []
    for page, path in tiles:
        with Image.open(path) as im:
            im = im.convert("RGB")
            w, h = im.size
            top = im.crop((0, 0, w, max(1, h // 2) if h >= w else h))  # top half of portrait pages; landscape whole
            ratio = TILE_WIDTH / top.width
            top = top.resize((TILE_WIDTH, max(1, round(top.height * ratio))))
            cells.append((page, top))
    rows = (len(cells) + cols - 1) // cols
    row_h = [max(c[1].height for c in cells[r * cols:(r + 1) * cols]) + HEADER_H for r in range(rows)]
    sheet = Image.new("RGB", (cols * TILE_WIDTH + (cols + 1) * 6, sum(row_h) + (rows + 1) * 6), "white")
    draw = ImageDraw.Draw(sheet)
    y = 6
    for r in range(rows):
        for c, (page, tile) in enumerate(cells[r * cols:(r + 1) * cols]):
            x = 6 + c * (TILE_WIDTH + 6)
            draw.rectangle([x, y, x + TILE_WIDTH, y + HEADER_H], fill="black")
            draw.text((x + 12, y + 5), f"PAGE {page}", fill="yellow", font=font)
            sheet.paste(tile, (x, y + HEADER_H))
            draw.rectangle([x, y, x + TILE_WIDTH, y + HEADER_H + tile.height], outline="black", width=2)
        y += row_h[r] + 6
    out.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(out, "JPEG", quality=JPEG_QUALITY)
    return out


def chunk(seq: list, n: int) -> list[list]:
    return [seq[i:i + n] for i in range(0, len(seq), n)]


def vision_prompt(course_name: str, page_count: int, sheets: list[tuple[str, list[int]]]) -> str:
    listing = "\n".join(f"- {name}: pages {pages[0]}–{pages[-1]}" for name, pages in sheets)
    course = f" for the course \"{course_name}\"" if course_name else ""
    return (
        f"# Task: find where each lecture starts in handwritten/scanned lecture notes{course}\n\n"
        f"The notes PDF has {page_count} pages. Open each contact sheet with Read / read_file. Each tile shows "
        f"the top half of one page under a black bar stamped `PAGE n` (n = the real PDF page number):\n{listing}\n\n"
        "Identify every page where a NEW lecture starts: a handwritten or printed \"Lecture N\" / \"L4\", a date "
        "such as \"12 Oct\" or \"14/10\" at the top, or a major underlined heading that opens a new lecture. "
        "Pages that merely continue the previous page's material are not starts. Give each start its `number` "
        "(if visible), a short `title`, and a `confidence` 0..1.\n\n"
        'Return ONLY JSON: {"starts": [{"page": 1, "number": 1, "title": "...", "confidence": 0.9}]}'
    )


# ------------------------------------------------------------------ normalisation
def _to_float(v, default: float) -> float:
    try:
        return max(0.0, min(1.0, float(v)))
    except (TypeError, ValueError):
        return default


def normalize_starts(raw_starts: list, page_count: int) -> list[dict]:
    """Raw detected starts -> contiguous lectures covering 1..page_count with sequential numbers."""
    best: dict[int, dict] = {}
    for item in raw_starts if isinstance(raw_starts, list) else []:
        if not isinstance(item, dict):
            continue
        try:
            page = int(item.get("page"))  # type: ignore[arg-type]
        except (TypeError, ValueError):
            continue
        page = max(1, min(page_count, page))
        try:
            number = int(item.get("number"))  # type: ignore[arg-type]
        except (TypeError, ValueError):
            number = None
        title = item.get("title") if isinstance(item.get("title"), str) else ""
        entry = {"page": page, "number": number if number and number > 0 else None,
                 "title": title.strip(), "confidence": _to_float(item.get("confidence"), 0.5)}
        if page not in best or entry["confidence"] > best[page]["confidence"]:
            best[page] = entry
    starts = [best[p] for p in sorted(best)]
    if not starts:
        starts = [{"page": 1, "number": 1, "title": "", "confidence": 0.3}]
    elif starts[0]["page"] > 1:
        starts[0]["page"] = 1  # front matter / first lecture's opening pages belong to the first lecture
    numbers = [s["number"] for s in starts]
    keep = numbers[0] == 1 and all(n is not None for n in numbers) and all(a < b for a, b in zip(numbers, numbers[1:]))
    out = []
    for i, s in enumerate(starts):
        num = s["number"] if keep else i + 1
        end = starts[i + 1]["page"] - 1 if i + 1 < len(starts) else page_count
        title = s["title"] or f"Lecture {num}"
        out.append({"number": num, "title": title, "start_page": s["page"], "end_page": end,
                    "confidence": round(s["confidence"], 2)})
    return out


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
        return {"lectures": normalize_starts(raw, page_count), "page_count": page_count, "method": method}

    async def _vision_jobs(self, pdf: Path, scanned: list[int], page_count: int, course_name: str, root: Path) -> list:
        """Render scanned pages, build contact sheets, return one coroutine per batch of sheets."""
        sheet_groups = chunk(scanned, SHEET_PAGES)
        sheets: list[tuple[str, list[int]]] = []

        def build() -> None:
            raw_dir = root / "raw"
            for idx, pages in enumerate(sheet_groups, 1):
                tiles: list[tuple[int, Path]] = []
                # contiguous runs render in one pdftoppm call
                run_start = prev = None
                runs: list[tuple[int, int]] = []
                for p in pages:
                    if run_start is None:
                        run_start = prev = p
                    elif p == prev + 1:
                        prev = p
                    else:
                        runs.append((run_start, prev))
                        run_start = prev = p
                runs.append((run_start, prev))
                for a, b in runs:
                    tiles += self.tools.render(pdf, a, b, raw_dir, RENDER_LONG_EDGE, JPEG_QUALITY)
                name = f"sheet-{idx:02d}.jpg"
                make_contact_sheet(tiles, root / name)
                sheets.append((name, [p for p, _ in tiles]))
                shutil.rmtree(raw_dir, ignore_errors=True)

        try:
            await asyncio.to_thread(build)
        except PdfToolsMissing as exc:
            raise LectureDetectError(503, "pdf_tools_missing", str(exc)) from exc
        except PdfUnreadable as exc:
            raise LectureDetectError(400, "bad_pdf", f"could not render PDF: {exc}") from exc
        return [self._ask(vision_prompt(course_name, page_count, batch), root)
                for batch in chunk(sheets, SHEETS_PER_CALL)]
