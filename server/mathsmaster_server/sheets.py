"""Vision-based example-sheet question bounding-box detection (`POST /v1/sheets/detect-questions`).

Stages the client-rendered sheet page JPEGs in a temporary directory, invokes the fast
AI runner (`agy` `gemini-4-hydrogen-low` or Claude Sonnet `low`) with a JSON schema to
locate tight `0..1000` `[yMin, xMin, yMax, xMax]` boxes for each numbered question, and
converts/clamps/sorts them into PDF points matching `VPSSheetDetectResponse`.
"""

from __future__ import annotations

import asyncio
import base64
import binascii
import json
import re
import tempfile
import time
import uuid
from dataclasses import dataclass
from pathlib import Path

from .claude.jobs import RunFailed, run_claude
from .claude.runner import RunRequest, RunnerRouter
from .config import Settings

MAX_SHEET_PAGES = 12
MAX_SHEET_TOTAL_BYTES = 15 * 1024 * 1024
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
            raise SheetDetectError(413, "too_large", "total decoded sheet images exceed 15 MB")
        decoded.append(PageSpec(idx, float(p["widthPt"]), float(p["heightPt"]), ext, raw))
    decoded.sort(key=lambda s: s.page_index)
    return decoded


def detect_prompt(filename: str, page_files: list[tuple[int, str]]) -> str:
    listing = "\n".join(f"- page {idx}: {name}" for idx, name in page_files)
    return (
        f"# Task: detect numbered questions on example sheet `{filename}`\n\n"
        f"Open each page image below with Read / read_file:\n{listing}\n\n"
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


def convert_detected_questions(raw_questions: list, pages_by_index: dict[int, PageSpec]) -> list[dict]:
    """Convert `0..1000` `[yMin, xMin, yMax, xMax]` boxes to clamped, sorted PDF-point regions."""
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
            existing["regions"].extend(converted)
    out = []
    for num in sorted(by_number):
        entry = by_number[num]
        entry["regions"].sort(key=lambda r: (r["page"], r["y"], r["x"]))
        out.append(entry)
    return out


def _parse_json_payload(result: dict) -> dict | None:
    structured = result.get("structuredOutput")
    if isinstance(structured, dict):
        return structured
    text = (result.get("text") or "").strip()
    if not text:
        return None
    # Strip optional markdown code fences if a model wrapped JSON anyway.
    m = re.search(r"```(?:json)?\s*(\{[\s\S]*\})\s*```", text)
    if m:
        text = m.group(1)
    try:
        parsed = json.loads(text)
        return parsed if isinstance(parsed, dict) else None
    except json.JSONDecodeError:
        # Try finding the outermost JSON object.
        start, end = text.find("{"), text.rfind("}")
        if start != -1 and end > start:
            try:
                parsed = json.loads(text[start : end + 1])
                return parsed if isinstance(parsed, dict) else None
            except json.JSONDecodeError:
                return None
        return None


class SheetDetector:
    def __init__(self, settings: Settings, router: RunnerRouter):
        self.settings = settings
        self.router = router
        self._sem = asyncio.Semaphore(settings.fast_concurrency)

    async def detect(self, filename: str, pages: list[dict]) -> dict:
        decoded = decode_sheet_pages(pages)
        pages_by_index = {p.page_index: p for p in decoded}
        lane = self.router.resolve("fast")
        if not getattr(lane.runner, "available", lambda: True)():
            raise SheetDetectError(503, "ai_unavailable", f"AI runner ({lane.provider}) is not available on this server")
        started = time.monotonic()
        async with self._sem:
            with tempfile.TemporaryDirectory(prefix="mm-sheets-") as tmp:
                root = Path(tmp)
                staged_files: list[tuple[int, str]] = []
                for spec in decoded:
                    name = f"page-{spec.page_index:02d}{spec.ext}"
                    (root / name).write_bytes(spec.raw)
                    staged_files.append((spec.page_index, name))
                prompt = detect_prompt(filename, staged_files)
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
                except RunFailed as exc:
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
        questions = convert_detected_questions(payload["questions"], pages_by_index)
        duration_ms = int(round((time.monotonic() - started) * 1000))
        return {
            "provider": lane.provider,
            "model": lane.model,
            "durationMs": duration_ms,
            "questions": questions,
        }
