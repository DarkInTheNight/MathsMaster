"""Vision-based example-sheet & handwritten-script question bounding-box detection.

Supports both:
- `POST /v1/sheets/detect-questions`: client-rendered page JPEGs (up to 40 pages, 35 MB)
- `POST /v1/sheets/detect-questions-pdf`: multipart PDF upload rendered server-side via
  `pdftoppm -jpeg` (preserving PDF `/Ink` and `/Stamp` `/Annots`) with oversized scan
  normalization to A4 short-edge (`595.276 pt`).

Draws subtle `100..900` vertical margin ruler ticks on each staged page image, chunks
>8-page documents into parallel 8-page vision batches, and merges multi-page regions
into clamped, sorted PDF-point boxes matching `VPSSheetDetectResponse`.
"""

from __future__ import annotations

import asyncio
import base64
import binascii
import io
import logging
import re
import shutil
import subprocess
import tempfile
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .claude.jobs import RunFailed, run_claude
from .claude.runner import RunRequest, RunnerRouter
from .config import Settings
from .util import parse_json_payload

log = logging.getLogger("mathsmaster.sheets")

MAX_SHEET_PAGES = 40
MAX_SHEET_TOTAL_BYTES = 35 * 1024 * 1024
MAX_PDF_UPLOAD_BYTES = 80 * 1024 * 1024
SHEET_BATCH_SIZE = 8
A4_SHORT_EDGE_PT = 595.276
A4_LONG_EDGE_PT = 841.89
VALID_MODES = ("printed_sheet", "handwritten_script")
RULER_STEPS = (0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9)
SHEET_MEDIA_TYPES = {
    "image/jpeg": ".jpg",
    "image/png": ".png",
    "image/webp": ".webp",
}

DETECT_SCHEMA = {
    "type": "object",
    "properties": {
        "questions": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "number": {"type": "integer"},
                    "label": {"type": "string"},
                    "regions": {
                        "type": "array",
                        "items": {
                            "type": "object",
                            "properties": {
                                "page": {"type": "integer"},
                                "box": {
                                    "type": "array",
                                    "items": {"type": "number"},
                                    "minItems": 4,
                                    "maxItems": 4,
                                },
                            },
                            "required": ["page", "box"],
                        },
                    },
                },
                "required": ["number", "regions"],
            },
        },
    },
    "required": ["questions"],
}


class SheetDetectError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


@dataclass
class PageSpec:
    page_index: int
    width_pt: float
    height_pt: float
    ext: str
    raw: bytes


def normalize_page_size(raw_width: float, raw_height: float) -> tuple[float, float]:
    """Normalize oversized raw-pixel Quartz scans (`min(w, h) > 900 pt`) to A4 short-edge `595.276 pt`."""
    if raw_width <= 0 or raw_height <= 0:
        return (A4_SHORT_EDGE_PT, A4_LONG_EDGE_PT)
    if min(raw_width, raw_height) > 900.0:
        if raw_width <= raw_height:
            scale = A4_SHORT_EDGE_PT / raw_width
            return (A4_SHORT_EDGE_PT, round(raw_height * scale, 1))
        scale = A4_SHORT_EDGE_PT / raw_height
        return (round(raw_width * scale, 1), A4_SHORT_EDGE_PT)
    return (float(raw_width), float(raw_height))


def draw_margin_ruler(raw: bytes, ext: str) -> bytes:
    """Overlay subtle pink `100..900` (`0.1..0.9`) vertical ticks on both 24 px side margins.

    Falls back to returning `raw` untouched if Pillow is unavailable or `raw` is not a decodable image.
    """
    try:
        from PIL import Image, ImageDraw, ImageFont
    except ImportError:
        return raw
    try:
        with Image.open(io.BytesIO(raw)) as src:
            im = src.convert("RGB")
            w, h = im.size
            if w < 64 or h < 64:
                return raw
            try:
                font = ImageFont.load_default(size=14)
            except TypeError:
                font = ImageFont.load_default()
            draw = ImageDraw.Draw(im)
            colour = (220, 0, 90)
            for frac in RULER_STEPS:
                y = round(frac * h)
                tick = 24 if abs(frac - 0.5) < 1e-9 else 16
                draw.line([(0, y), (tick, y)], fill=colour, width=2)
                draw.line([(w - tick, y), (w, y)], fill=colour, width=2)
                label = str(int(round(frac * 1000)))
                draw.text((tick + 2, max(0, y - 8)), label, fill=colour, font=font)
                draw.text((max(0, w - tick - 28), max(0, y - 8)), label, fill=colour, font=font)
            buf = io.BytesIO()
            fmt = {".png": "PNG", ".webp": "WEBP"}.get(ext.lower(), "JPEG")
            save_kwargs: dict[str, Any] = {"quality": 85} if fmt == "JPEG" else {}
            im.save(buf, format=fmt, **save_kwargs)
            return buf.getvalue()
    except Exception:  # noqa: BLE001 — dummy/synthetic bytes in tests pass through cleanly
        return raw


def decode_sheet_pages(pages: list[dict]) -> list[PageSpec]:
    if not pages:
        raise SheetDetectError(400, "empty_pages", "at least one page image is required")
    if len(pages) > MAX_SHEET_PAGES:
        raise SheetDetectError(400, "too_many_pages", f"at most {MAX_SHEET_PAGES} pages per sheet")
    total_bytes = 0
    seen_indices: set[int] = set()
    decoded: list[PageSpec] = []
    for p in pages:
        idx = int(p["pageIndex"])
        if idx in seen_indices:
            raise SheetDetectError(400, "duplicate_page", f"duplicate pageIndex {idx}")
        seen_indices.add(idx)
        mt = (p.get("mediaType") or "image/jpeg").lower()
        ext = SHEET_MEDIA_TYPES.get(mt)
        if not ext:
            raise SheetDetectError(400, "bad_attachment", f"unsupported sheet page mediaType {mt!r}")
        try:
            raw = base64.b64decode(p.get("data", ""), validate=True)
        except (binascii.Error, ValueError) as exc:
            raise SheetDetectError(400, "bad_attachment", "page image data must be valid base64") from exc
        if not raw:
            raise SheetDetectError(400, "bad_attachment", f"page {idx} image is empty")
        total_bytes += len(raw)
        if total_bytes > MAX_SHEET_TOTAL_BYTES:
            raise SheetDetectError(413, "too_large", f"total decoded sheet images exceed {MAX_SHEET_TOTAL_BYTES // (1024 * 1024)} MB")
        w, h = normalize_page_size(float(p["widthPt"]), float(p["heightPt"]))
        decoded.append(PageSpec(idx, w, h, ext, raw))
    decoded.sort(key=lambda s: s.page_index)
    return decoded


def _format_expected_questions_hint(expected_questions: list[dict] | None) -> str:
    if not expected_questions:
        return ""
    items: list[str] = []
    for q in expected_questions[:60]:
        if not isinstance(q, dict):
            continue
        num = q.get("number")
        lbl = q.get("label")
        if num is None and not lbl:
            continue
        if lbl and str(lbl).strip():
            items.append(f"{num} ({str(lbl).strip()})" if num is not None else str(lbl).strip())
        elif num is not None:
            items.append(str(num))
    if not items:
        return ""
    return (
        "\nExpected questions from the parent Example Sheet (use as a disambiguation hint — "
        "do NOT invent questions that are not actually attempted on these pages): "
        + ", ".join(items)
        + "\n"
    )


def detect_prompt(
    filename: str,
    page_files: list[tuple[int, str]],
    *,
    mode: str = "printed_sheet",
    expected_questions: list[dict] | None = None,
) -> str:
    listing = "\n".join(f"- page {idx}: {name}" for idx, name in page_files)
    expected_hint = _format_expected_questions_hint(expected_questions)
    if mode == "handwritten_script":
        return (
            f"# Task: detect handwritten question attempts on marked/submitted script `{filename}`\n\n"
            f"Open each page image below with Read / read_file:\n{listing}\n"
            f"{expected_hint}\n"
            "Each page image has pink vertical ruler ticks (`100` to `900`, corresponding to `0..1000` top-to-bottom) "
            "along the left and right edges to help you measure `yMin` and `yMax` accurately.\n\n"
            "Locate every top-level question attempt in this handwritten/marked script and return bounding boxes "
            "in normalised `0..1000` coordinates `[yMin, xMin, yMax, xMax]` (origin top-left: 0 = top/left edge, "
            "1000 = bottom/right edge).\n\n"
            "Rules:\n"
            "- Look in the left margin (often left of the vertical margin rule on lined paper) for handwritten "
            "top-level question numbers (`1`, `1)`, `1.`, `1a)`, `2i)`, `Q3`, or Tripos past-paper headers like "
            "`2024 P1` + `3F)`).\n"
            "- Group all sub-parts (`a)`, `b)`, `c)`, `(i)`, `(ii)`), diagrams, multi-page working, and supervisor "
            "red-pen ticks/crosses/margin notes under that top-level question until the next top-level question starts.\n"
            "- ALWAYS span full horizontal page width (`xMin = 0`, `xMax = 1000`) so supervisor left/right margin "
            "comments are never cropped out.\n"
            "- If a question spans across a page break (or continues from an earlier batch), give it one `regions` "
            "entry per page it appears on.\n"
            "- If the student skipped a question (e.g. jumped from Q4 to Q6), preserve the actual written question "
            "number (`6`) rather than renumbering.\n"
            "- For Revision Supo past-paper attempts (e.g. `2024 P1 3F`), number sequentially `1, 2, 3, ...` in order "
            "of appearance and set `label` to the written paper/question identifier (e.g. `\"2024 P1 3F\"`).\n"
            "- Return ONLY valid JSON matching the schema: "
            '{"questions": [{"number": 1, "label": "1.", "regions": [{"page": 0, "box": [yMin, 0, yMax, 1000]}]}]}'
        )

    return (
        f"# Task: detect numbered questions on example sheet `{filename}`\n\n"
        f"Open each page image below with Read / read_file:\n{listing}\n"
        f"{expected_hint}\n"
        "Each page image has subtle pink vertical ruler ticks (`100` to `900`, corresponding to `0..1000` top-to-bottom) "
        "along the left and right edges to help you read `yMin` and `yMax` accurately.\n\n"
        "Locate every numbered question on the sheet (e.g. 1, 2, …, 11*, 12†) and return tight bounding boxes "
        "in normalised `0..1000` coordinates `[yMin, xMin, yMax, xMax]` (origin top-left: 0 = top/left edge, "
        "1000 = bottom/right edge).\n\n"
        "Rules:\n"
        "- Include the question number and the entire question body, displayed equations, and sub-parts ((a), (b), (i), (ii), …).\n"
        "- If a question spans across a page break, give it one `regions` entry per page it appears on.\n"
        "- Exclude vertical/rotated margin copyright stamps, DAMTP URLs, sheet titles/course headers, "
        "`Comments to:` lines, page numbers, and footers.\n"
        "- `label` should be the printed question marker (e.g. `\"1.\"`, `\"11*\"`).\n"
        "- Return ONLY valid JSON matching the schema: "
        '{"questions": [{"number": 1, "label": "1.", "regions": [{"page": 0, "box": [yMin, xMin, yMax, xMax]}]}]}'
    )


def _extract_box(region: dict) -> tuple[float, float, float, float] | None:
    box = region.get("box")
    if isinstance(box, (list, tuple)) and len(box) == 4:
        try:
            return float(box[0]), float(box[1]), float(box[2]), float(box[3])
        except (TypeError, ValueError):
            return None
    if all(k in region for k in ("yMin", "xMin", "yMax", "xMax")):
        try:
            return float(region["yMin"]), float(region["xMin"]), float(region["yMax"]), float(region["xMax"])
        except (TypeError, ValueError):
            return None
    return None


def convert_detected_questions(
    raw_questions: list,
    pages_by_index: dict[int, PageSpec],
    *,
    mode: str = "printed_sheet",
) -> list[dict]:
    """Convert `0..1000` `[yMin, xMin, yMax, xMax]` boxes to clamped, sorted PDF-point regions."""
    full_width = mode == "handwritten_script"
    by_number: dict[int, dict] = {}
    for item in raw_questions if isinstance(raw_questions, list) else []:
        if not isinstance(item, dict):
            continue
        try:
            number = int(item.get("number"))  # type: ignore[arg-type]
        except (TypeError, ValueError):
            continue
        if number < 1:
            continue
        raw_label = item.get("label")
        label = str(raw_label).strip() if isinstance(raw_label, str) and raw_label.strip() else f"{number}."
        converted: list[dict] = []
        for reg in item.get("regions") or []:
            if not isinstance(reg, dict):
                continue
            try:
                page_idx = int(reg.get("page"))  # type: ignore[arg-type]
            except (TypeError, ValueError):
                continue
            spec = pages_by_index.get(page_idx)
            if spec is None:
                continue
            coords = _extract_box(reg)
            if coords is None:
                continue
            y0, x0, y1, x1 = coords
            y0, y1 = max(0.0, min(1000.0, y0)), max(0.0, min(1000.0, y1))
            if full_width:
                x0, x1 = 0.0, 1000.0
            else:
                x0, x1 = max(0.0, min(1000.0, x0)), max(0.0, min(1000.0, x1))
            if y1 < y0:
                y0, y1 = y1, y0
            if x1 < x0:
                x0, x1 = x1, x0
            if (y1 - y0) < 5.0 or (x1 - x0) < 5.0:
                continue
            x = max(0.0, min(spec.width_pt - 4.0, x0 / 1000.0 * spec.width_pt))
            y = max(0.0, min(spec.height_pt - 4.0, y0 / 1000.0 * spec.height_pt))
            w = max(4.0, min(spec.width_pt - x, (x1 - x0) / 1000.0 * spec.width_pt))
            h = max(4.0, min(spec.height_pt - y, (y1 - y0) / 1000.0 * spec.height_pt))
            converted.append({
                "page": page_idx,
                "x": round(x, 1),
                "y": round(y, 1),
                "width": round(w, 1),
                "height": round(h, 1),
            })
        if not converted:
            continue
        existing = by_number.get(number)
        if existing is None:
            by_number[number] = {"number": number, "label": label, "regions": converted}
        else:
            if existing["label"] == f"{number}." and label != f"{number}.":
                existing["label"] = label
            existing["regions"].extend(converted)
    out = []
    for num in sorted(by_number):
        entry = by_number[num]
        entry["regions"].sort(key=lambda r: (r["page"], r["y"], r["x"]))
        out.append(entry)
    return out


def _read_pdf_page_sizes(pdf_path: Path) -> list[tuple[float, float]]:
    """Read per-page `(width_pt, height_pt)` (accounting for `/Rotate`) normalized via `normalize_page_size`."""
    try:
        from pypdf import PdfReader

        reader = PdfReader(str(pdf_path))
        sizes: list[tuple[float, float]] = []
        for page in reader.pages:
            box = page.mediabox
            w, h = float(box.width), float(box.height)
            rot = int(getattr(page, "rotation", 0) or 0) % 360
            if rot in (90, 270):
                w, h = h, w
            sizes.append(normalize_page_size(w, h))
        return sizes
    except Exception as exc:  # noqa: BLE001
        pdfinfo = shutil.which("pdfinfo")
        if not pdfinfo:
            raise SheetDetectError(400, "bad_pdf", f"could not read PDF: {exc}") from exc
        try:
            out = subprocess.run([pdfinfo, str(pdf_path)], capture_output=True, text=True, timeout=30, check=True).stdout
        except Exception as exc2:  # noqa: BLE001
            raise SheetDetectError(400, "bad_pdf", f"could not inspect PDF: {exc2}") from exc2
        m_pages = re.search(r"Pages:\s*(\d+)", out)
        if not m_pages:
            raise SheetDetectError(400, "bad_pdf", "could not determine PDF page count") from exc
        count = int(m_pages.group(1))
        m_size = re.search(r"Page size:\s*([0-9.]+)\s*x\s*([0-9.]+)", out)
        default_size = normalize_page_size(float(m_size.group(1)), float(m_size.group(2))) if m_size else (A4_SHORT_EDGE_PT, A4_LONG_EDGE_PT)
        return [default_size] * count


def render_pdf_to_sheet_pages(
    pdf_path: Path,
    *,
    max_pages: int = MAX_SHEET_PAGES,
    long_edge: int = 1200,
) -> list[dict]:
    """Render a PDF to normalized JPEG page dicts via `pdftoppm -jpeg` (preserves PDF `/Ink` & `/Stamp` `/Annots`)."""
    sizes = _read_pdf_page_sizes(pdf_path)
    if not sizes:
        raise SheetDetectError(400, "bad_pdf", "PDF has no pages")
    if len(sizes) > max_pages:
        raise SheetDetectError(400, "too_many_pages", f"at most {max_pages} pages per PDF (got {len(sizes)})")
    pdftoppm = shutil.which("pdftoppm")
    if not pdftoppm:
        raise SheetDetectError(503, "pdf_tools_missing", "pdftoppm is not installed on this server")
    with tempfile.TemporaryDirectory(prefix="mm-sheet-pdf-") as tmp:
        prefix = Path(tmp) / "page"
        try:
            subprocess.run(
                [pdftoppm, "-jpeg", "-scale-to", str(long_edge), str(pdf_path), str(prefix)],
                capture_output=True,
                text=True,
                timeout=120,
                check=True,
            )
        except subprocess.TimeoutExpired as exc:
            raise SheetDetectError(504, "timeout", "PDF rendering timed out") from exc
        except subprocess.CalledProcessError as exc:
            raise SheetDetectError(400, "bad_pdf", f"pdftoppm failed: {(exc.stderr or '').strip()[:200]}") from exc
        rendered = sorted(Path(tmp).glob("page-*.jpg"))
        if len(rendered) != len(sizes):
            # Fallback natural sort by trailing page number if pdftoppm produced mixed digit widths.
            rendered.sort(key=lambda p: int(p.stem.rsplit("-", 1)[-1]) if p.stem.rsplit("-", 1)[-1].isdigit() else 0)
        if not rendered:
            raise SheetDetectError(400, "bad_pdf", "pdftoppm produced no page images")
        pages: list[dict] = []
        for idx, img_path in enumerate(rendered[:len(sizes)]):
            w, h = sizes[idx]
            pages.append({
                "pageIndex": idx,
                "widthPt": w,
                "heightPt": h,
                "mediaType": "image/jpeg",
                "data": base64.b64encode(img_path.read_bytes()).decode("ascii"),
            })
        return pages


_parse_json_payload = parse_json_payload


class SheetDetector:
    def __init__(self, settings: Settings, router: RunnerRouter):
        self.settings = settings
        self.router = router
        self._sem = asyncio.Semaphore(settings.fast_concurrency)

    async def _detect_batch(
        self,
        filename: str,
        batch: list[PageSpec],
        *,
        mode: str,
        expected_questions: list[dict] | None,
    ) -> tuple[str, str, list]:
        lane = self.router.resolve("fast")
        async with self._sem:
            with tempfile.TemporaryDirectory(prefix="mm-sheets-") as tmp:
                root = Path(tmp)
                staged_files: list[tuple[int, str]] = []

                def _stage() -> None:
                    for spec in batch:
                        name = f"page-{spec.page_index:02d}{spec.ext}"
                        ruled = draw_margin_ruler(spec.raw, spec.ext)
                        (root / name).write_bytes(ruled)
                        staged_files.append((spec.page_index, name))

                await asyncio.to_thread(_stage)
                prompt = detect_prompt(filename, staged_files, mode=mode, expected_questions=expected_questions)
                while True:
                    req = RunRequest(
                        prompt=prompt,
                        cwd=root,
                        session_id=str(uuid.uuid4()),
                        resume=False,
                        model=lane.model,
                        tools="Read",
                        effort=lane.effort,
                        timeout_s=self.settings.sheets_timeout_s,
                        extra_args=lane.extra_args,
                        no_session_persistence=True,
                        disable_auto_memory=True,
                        json_schema=DETECT_SCHEMA,
                        warm=False,
                    )
                    try:
                        result = await run_claude(lane.runner, req, lambda _ev: None)
                        break
                    except RunFailed as exc:
                        fb = self.router.fallback_for("fast", lane, exc.code)
                        if fb is not None:
                            log.warning("sheets.detect: %s failed (%s); falling back to %s", lane.provider, exc.code, fb.provider)
                            lane = fb
                            continue
                        status = {
                            "claude_auth": 503,
                            "claude_missing": 503,
                            "claude_limit": 429,
                            "timeout": 504,
                        }.get(exc.code, 502)
                        raise SheetDetectError(status, exc.code, exc.message) from exc

        payload = _parse_json_payload(result)
        if payload is None or not isinstance(payload.get("questions"), list):
            raise SheetDetectError(502, "bad_output", "AI did not return a valid questions JSON object")
        return lane.provider, lane.model, payload["questions"]

    async def detect(
        self,
        filename: str,
        pages: list[dict],
        *,
        mode: str = "printed_sheet",
        expected_questions: list[dict] | None = None,
    ) -> dict:
        if mode not in VALID_MODES:
            raise SheetDetectError(400, "bad_mode", f"mode must be one of {', '.join(VALID_MODES)}")
        decoded = await asyncio.to_thread(decode_sheet_pages, pages)
        pages_by_index = {p.page_index: p for p in decoded}
        lane = self.router.resolve("fast")
        if not self.router.available_for("fast"):
            raise SheetDetectError(503, "ai_unavailable", f"AI runner ({lane.provider}) is not available on this server")
        started = time.monotonic()

        batches = [decoded[i:i + SHEET_BATCH_SIZE] for i in range(0, len(decoded), SHEET_BATCH_SIZE)]
        if len(batches) == 1:
            provider, model, raw_questions = await self._detect_batch(
                filename, batches[0], mode=mode, expected_questions=expected_questions,
            )
        else:
            results = await asyncio.gather(*(
                self._detect_batch(filename, batch, mode=mode, expected_questions=expected_questions)
                for batch in batches
            ))
            provider, model = results[0][0], results[0][1]
            raw_questions = []
            for _prov, _mod, qs in results:
                raw_questions.extend(qs)

        questions = convert_detected_questions(raw_questions, pages_by_index, mode=mode)
        duration_ms = int(round((time.monotonic() - started) * 1000))
        return {
            "provider": provider,
            "model": model,
            "durationMs": duration_ms,
            "questions": questions,
        }

    async def detect_pdf(
        self,
        filename: str,
        pdf_path: Path,
        *,
        mode: str = "handwritten_script",
        expected_questions: list[dict] | None = None,
    ) -> dict:
        if mode not in VALID_MODES:
            raise SheetDetectError(400, "bad_mode", f"mode must be one of {', '.join(VALID_MODES)}")
        pages = await asyncio.to_thread(render_pdf_to_sheet_pages, pdf_path)
        return await self.detect(filename, pages, mode=mode, expected_questions=expected_questions)
