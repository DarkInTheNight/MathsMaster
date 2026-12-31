"""HTTP API (FastAPI). The human-readable spec is server/API.md; server/openapi.json is generated from this."""

from __future__ import annotations

import asyncio
import contextlib
import json
import logging
import re
import shutil
import tempfile
from pathlib import Path
from typing import Any, Literal, Optional, Union

from fastapi import Depends, FastAPI, File, Form, Header, Query, Request, UploadFile
from fastapi.exceptions import RequestValidationError
from fastapi.responses import FileResponse, JSONResponse, Response, StreamingResponse
from pydantic import BaseModel, Field

from . import __version__
from .anki import AnkiImportError
from .audio import AudioError, AudioTranscriber
from .auth import Device, TokenStore
from .claude.jobs import JobManager
from .claude.runner import ClaudeRunner, FakeRunner, RunnerRouter
from .claude.scan import PdfTools
from .claude.threads import ThreadManager
from .claude.workspace import GUIDELINES_REL, ClaudeRequestError, Workspaces
from .search_index import SearchIndex
from .semantic import SearchError, SemanticSearch
from .coaching import CoachingAssistant, CoachingError
from .config import Settings
from .gcal import GcalError, GcalSync
from .imports import ImportManager
from .mirror import Mirror, MirrorError
from .outline import (
    OutlineError,
    extract_headings_from_pages,
    extract_outline_from_pdf,
    extract_outline_from_text,
    outline_available,
)
from .schedule import ScheduleAssistant, ScheduleError, SupervisionsStore, fetch_ical_url
from .lectures import LectureDetectError, LectureDetector, LectureJobs
from .question_chat import QuestionChatManager
from .sheets import SheetDetectError, SheetDetector
from .solutions import SolutionsError, SolutionsStore, normalize_sheet_hash
from .study import StudyAssistant, StudyError
from . import deck as deckmod
from .linking import link_notes
from .util import BadPath, resolve_under, valid_id

log = logging.getLogger("mathsmaster")


class _RedactCalendarTokenFilter(logging.Filter):
    _PAT = re.compile(r"([?&]token=)[^&\s\"']+")

    def filter(self, record: logging.LogRecord) -> bool:
        if isinstance(record.msg, str) and "token=" in record.msg:
            record.msg = self._PAT.sub(r"\1[REDACTED]", record.msg)
        if record.args:
            if isinstance(record.args, tuple):
                record.args = tuple(
                    self._PAT.sub(r"\1[REDACTED]", a) if isinstance(a, str) and "token=" in a else a
                    for a in record.args
                )
            elif isinstance(record.args, dict):
                record.args = {
                    k: (self._PAT.sub(r"\1[REDACTED]", v) if isinstance(v, str) and "token=" in v else v)
                    for k, v in record.args.items()
                }
        return True


def _install_access_log_redaction() -> None:
    access_logger = logging.getLogger("uvicorn.access")
    if not any(isinstance(f, _RedactCalendarTokenFilter) for f in access_logger.filters):
        access_logger.addFilter(_RedactCalendarTokenFilter())


class ApiError(Exception):
    def __init__(self, status: int, code: str, message: str):
        self.status, self.code, self.message = status, code, message


def _err(status: int, code: str, message: str, headers: dict | None = None) -> JSONResponse:
    return JSONResponse({"error": {"code": code, "message": message}}, status_code=status, headers=headers)


class _BodyTooLarge(Exception):
    pass


class JsonBodyLimitMiddleware:
    """Lightweight ASGI middleware capping non-streaming JSON request bodies to protect droplet RAM."""

    def __init__(self, app, get_limit):
        self.app = app
        self.get_limit = get_limit

    @staticmethod
    def _is_streaming_upload(method: str, path: str) -> bool:
        # detect-lectures streams its multipart PDF to a temp file and enforces MM_MAX_UPLOAD_MB itself.
        return ((method == "PUT" and path.startswith("/v1/files/"))
                or (method == "POST" and path in ("/v1/imports", "/v1/notes/detect-lectures", "/v1/notes/detect-lectures/start")))

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        method = scope.get("method", "GET").upper()
        path = scope.get("path", "")
        if method in ("GET", "HEAD", "OPTIONS", "DELETE") or self._is_streaming_upload(method, path):
            await self.app(scope, receive, send)
            return

        limit = int(self.get_limit())
        if method == "POST" and path == "/v1/audio/transcribe":
            from .audio import MAX_AUDIO_BYTES
            limit = max(limit, MAX_AUDIO_BYTES * 4 // 3 + 1024 * 1024)
        for key, value in scope.get("headers") or ():
            if key.lower() == b"content-length":
                try:
                    if int(value.decode("ascii")) > limit:
                        resp = _err(413, "too_large", f"request body exceeds {limit} bytes")
                        await resp(scope, receive, send)
                        return
                except ValueError:
                    pass
                break

        seen = 0
        response_started = False

        async def limited_receive():
            nonlocal seen
            message = await receive()
            if message["type"] == "http.request":
                seen += len(message.get("body", b""))
                if seen > limit:
                    raise _BodyTooLarge
            return message

        async def tracked_send(message):
            nonlocal response_started
            if message["type"] == "http.response.start":
                response_started = True
            await send(message)

        try:
            await self.app(scope, limited_receive, tracked_send)
        except _BodyTooLarge:
            if not response_started:
                resp = _err(413, "too_large", f"request body exceeds {limit} bytes")
                await resp(scope, receive, send)


# ----------------------------------------------------------------------------- models (for OpenAPI)

class Attachment(BaseModel):
    name: Optional[str] = Field(None, description="Original file name (informational)")
    mediaType: str = Field(..., description="image/png, image/jpeg, image/heic, image/webp, application/pdf or text/plain")
    data: str = Field(..., description="Base64-encoded file content (≤ 25 MB decoded, ≤ 8 per request)")


class CardSnapshot(BaseModel):
    """The card as the app has it right now (it may not be in the mirror yet)."""
    model_config = {"extra": "allow"}
    id: Optional[str] = None
    front: str = ""
    back: str = ""
    label: Optional[str] = None
    lecture: Optional[int] = None
    tags: list[str] = []


class JobIn(BaseModel):
    kind: Literal["generate_cards", "enhance_cards", "explain", "check_attempt", "transcribe", "prepare_solutions"]
    courseId: Optional[str] = Field(
        None,
        description="Course id from library.json (required for all kinds except standalone prepare_solutions)",
    )
    params: dict[str, Any] = Field(
        default_factory=dict,
        description="Per kind: generate_cards {lectures?: '13-16', documents?: [paths under the course], instructions?}; "
        "enhance_cards {cardIds?: [...], instructions?}; explain {cardId | card, question?}; "
        "check_attempt {cardId | card | filename, questionNumber?, sheetHash?, instructions?}; "
        "transcribe {mode?: card|math|text}; "
        "prepare_solutions {filename, sheetHash?, documentPath?, questionText?, questionNumbers?}",
    )
    attachments: list[Attachment] = []


class ThreadMessageIn(BaseModel):
    courseId: str
    cardId: Optional[str] = Field(None, description="Set for a card thread; omit for the course thread")
    message: str = ""
    intent: Literal["chat", "explain", "check_attempt"] = "chat"
    card: Optional[CardSnapshot] = None
    deckContext: Optional[dict[str, Any]] = Field(
        None,
        description="Optional compact live deck context (today, course mastery summary, otherCourses, documents, deckOutline)",
    )
    attachments: list[Attachment] = []


class SheetPageImageIn(BaseModel):
    pageIndex: int = Field(..., ge=0, description="0-based PDF page index")
    widthPt: float = Field(..., gt=0, description="PDF page width in points")
    heightPt: float = Field(..., gt=0, description="PDF page height in points")
    mediaType: str = Field("image/jpeg", description="image/jpeg, image/png, or image/webp")
    data: str = Field(..., description="Base64-encoded rendered page image")


class SheetDetectIn(BaseModel):
    filename: str = Field(..., min_length=1, max_length=255, description="Example sheet or script file name")
    pages: list[SheetPageImageIn] = Field(..., min_length=1, max_length=40, description="Rendered sheet pages (max 40, ≤ 35 MB total)")
    mode: Literal["printed_sheet", "handwritten_script"] = Field(
        "printed_sheet",
        description="Detection mode: printed_sheet (tight question boxes) or handwritten_script (full-width margin-safe script splitting)",
    )
    expectedQuestions: Optional[list[dict[str, Any]]] = Field(
        None,
        description="Optional parent example-sheet question list (e.g. [{'number': 1, 'label': '1.'}]) used as a disambiguation hint",
    )


class CardSummaryIn(BaseModel):
    id: str = Field(..., min_length=1, max_length=128, description="Card UUID")
    courseId: Optional[str] = Field(None, max_length=128, description="Course UUID")
    front: str = Field(..., max_length=2000, description="Card front (plain or HTML/MathJax)")
    tags: list[str] = Field(default_factory=list, max_length=50, description="Card tags")


class LinkCardIn(BaseModel):
    id: str = Field(..., min_length=1, max_length=128)
    front: str = Field("", max_length=20000)
    back: str = Field("", max_length=20000)


class LinkPageIn(BaseModel):
    page: int = Field(..., ge=1, le=100000, description="1-indexed page of the unified course PDF")
    lecture_number: Optional[int] = Field(None, ge=0, le=10000)
    lecture_title: Optional[str] = Field(None, max_length=300)
    text: str = Field("", max_length=200000)


class LinkNotesIn(BaseModel):
    course_name: str = Field("", max_length=200)
    cards: list[LinkCardIn] = Field(default_factory=list, max_length=1000)
    pages: list[LinkPageIn] = Field(default_factory=list, max_length=2000)


class TopicGatherIn(BaseModel):
    topic: str = Field(..., min_length=1, max_length=500, description="Topic or exam concept to gather cards for")
    courseName: Optional[str] = Field(None, max_length=200, description="Optional course name for context")
    cards: list[CardSummaryIn] = Field(default_factory=list, max_length=1000, description="Compact card summaries (up to 1,000)")


class SheetTheoryPageIn(BaseModel):
    pageIndex: int = Field(0, ge=0, description="0-based page or crop index")
    mediaType: str = Field("image/jpeg", description="image/jpeg, image/png, or image/webp")
    data: str = Field(..., description="Base64-encoded question crop or sheet page image")


class SheetTheoryIn(BaseModel):
    filename: str = Field(..., min_length=1, max_length=255, description="Example sheet file name")
    questionNumber: Optional[int] = Field(None, ge=1, description="Optional 1-based question number")
    questionText: Optional[str] = Field(None, max_length=20000, description="Optional extracted text of the question")
    pages: list[SheetTheoryPageIn] = Field(default_factory=list, max_length=8, description="Cropped question image(s) or sheet pages (max 8, ≤ 15 MB total)")
    cards: list[CardSummaryIn] = Field(default_factory=list, max_length=1000, description="Compact card summaries (up to 1,000)")
    sheetHash: Optional[str] = Field(None, max_length=64, description="Optional stable sheet hash for cached solutions.json lookup")
    courseId: Optional[str] = Field(None, max_length=128, description="Optional course id for cached solutions.json lookup")
    generateMissingCards: bool = Field(False, description="When true, synthesize standalone Anki-HTML+MathJax gap theory flashcards for required concepts not yet in `cardIds`")


class QuestionWorkingImageIn(BaseModel):
    name: Optional[str] = Field(None, max_length=120, description="Working snapshot filename (e.g. w-4f9a1c2b.jpg)")
    mediaType: str = Field("image/jpeg", description="image/jpeg, image/png, or image/webp")
    data: str = Field(..., description="Base64-encoded handwritten working snapshot")
    strokeCount: Optional[int] = Field(None, ge=0, description="Stroke count across inked pages")
    pageCount: Optional[int] = Field(None, ge=0, description="Number of inked pages captured")


class QuestionChatMessageIn(BaseModel):
    courseId: Optional[str] = Field(None, max_length=128, description="Optional course UUID (null or unassigned sentinel for standalone Tripos papers)")
    courseName: Optional[str] = Field(None, max_length=200, description="Resolved course name for this question")
    documentKind: Literal["exampleSheet", "pastPaper"] = Field("exampleSheet", description="Question document kind")
    documentTitle: Optional[str] = Field(None, max_length=300, description="Human-readable sheet or paper title")
    filename: str = Field("sheet.pdf", min_length=1, max_length=255, description="Source PDF filename")
    sheetHash: Optional[str] = Field(None, max_length=64, description="Optional stable sheet hash for cached solutions.json lookup")
    questionNumber: int = Field(1, ge=1, description="1-based question number")
    questionLabel: Optional[str] = Field(None, max_length=40, description="Display label (e.g. Q4, Q11E)")
    triposQuestionId: Optional[str] = Field(None, max_length=80, description="Optional Tripos Bank question ID (e.g. IB-2024-P1-Q11E)")
    examCitation: Optional[str] = Field(None, max_length=300, description="Optional exam citation string")
    selfGrade: Optional[str] = Field(None, max_length=40, description="Optional student self-grade (alpha, beta, partial, stuck)")
    isPostMockReview: bool = Field(False, description="True when reviewing a finished/submitted Full Mock")
    answerFormat: Optional[Literal["perQuestion", "print"]] = Field(None, description="Current answer format")
    message: str = Field("", max_length=16000, description="Student message")
    questionText: Optional[str] = Field(None, max_length=20000, description="Optional extracted question text")
    questionPages: list[SheetTheoryPageIn] = Field(default_factory=list, max_length=8, description="Optional cropped question page image(s)")
    workingStatus: Literal["updated", "unchanged", "blank", "omitted"] = Field("blank", description="Status of handwritten canvas working")
    workingImage: Optional[QuestionWorkingImageIn] = Field(None, description="Optional live canvas working snapshot when workingStatus == updated")
    noteAttachments: list[Attachment] = Field(default_factory=list, max_length=4, description="Optional composer Pencil sketches")


class WeaknessIn(BaseModel):
    id: str = Field(..., min_length=1, max_length=128, description="Stable weakness ID")
    category: str = Field(..., min_length=1, max_length=100, description="Weakness category (e.g. missing_hypothesis, quantifier_error)")
    concept: str = Field(..., min_length=1, max_length=200, description="Mathematical topic or concept")
    summary: str = Field(..., min_length=1, max_length=1000, description="Concise summary of the recurring weakness")
    count: int = Field(1, ge=1, description="Number of times observed")


class BlindPracticeIn(BaseModel):
    courseName: str = Field(..., min_length=1, max_length=200, description="Course name (e.g. Linear Algebra)")
    weaknesses: list[WeaknessIn] = Field(..., min_length=1, max_length=100, description="Active weaknesses to target blindly")
    recentQuestionSnippets: list[str] = Field(default_factory=list, max_length=30, description="Recent practice question snippets to avoid repeating")
    difficulty: Literal["standard", "tripos_rider"] = Field("standard", description="Question difficulty: standard or tripos_rider")


class EvaluatePracticeIn(BaseModel):
    courseName: str = Field(..., min_length=1, max_length=200, description="Course name")
    questionMarkdown: str = Field(..., min_length=1, max_length=20000, description="The blind practice question text")
    targetWeaknessIds: list[str] = Field(default_factory=list, max_length=10, description="Weakness IDs targeted by this practice question")
    hiddenTrapNote: str = Field("", max_length=4000, description="Private trap note generated with the question")
    attemptImage: Optional[str] = Field(None, description="Optional base64 PNG/JPEG/WebP of handwritten attempt")
    attemptMediaType: Optional[str] = Field(None, description="Optional media type for attemptImage (auto-detected if omitted)")
    attemptText: Optional[str] = Field(None, max_length=40000, description="Optional typed attempt text")


class OutlinePageIn(BaseModel):
    page: int = Field(..., ge=0, description="0-based PDF page index")
    text: str = Field("", max_length=50000, description="Extracted text of this page")


class DocExtractOutlineIn(BaseModel):
    courseId: Optional[str] = Field(None, max_length=128, description="Optional course id from library.json")
    relativePath: Optional[str] = Field(None, max_length=512, description="Path to PDF under course folder (or mirror if courseId omitted)")
    pages: Optional[list[Union[str, OutlinePageIn]]] = Field(None, max_length=2000, description="Optional per-page extracted text (strings or {page, text})")
    outlineText: Optional[str] = Field(None, max_length=500000, description="Optional raw outline/TOC text to parse")


class SheetPrepareSolutionsIn(BaseModel):
    filename: str = Field(..., min_length=1, max_length=255, description="Example sheet or past-paper file name")
    sheetHash: Optional[str] = Field(None, max_length=64, description="Optional stable sheet hash (8-64 hex/alphanumeric chars)")
    courseId: Optional[str] = Field(None, max_length=128, description="Optional course id from library.json")
    documentPath: Optional[str] = Field(None, max_length=512, description="Optional path under the course folder (or mirror) to the sheet PDF")
    questionText: Optional[str] = Field(None, max_length=40000, description="Optional extracted sheet text")
    questionNumbers: Optional[list[int]] = Field(None, description="Optional subset of 1-based question numbers to solve")
    pages: list[SheetTheoryPageIn] = Field(default_factory=list, max_length=12, description="Optional rendered sheet page images (max 12, ≤ 15 MB total)")
    force: bool = Field(False, description="Re-generate solutions even if already cached")


class SheetQuestionIn(BaseModel):
    number: str = Field(..., min_length=1, max_length=20)
    prompt_text: str = Field("", max_length=20000)
    solution_text: Optional[str] = Field(None, max_length=40000, description="Cached solution; solved on the fly when null/empty")


class SheetMineIn(BaseModel):
    course_name: str = Field(..., min_length=1, max_length=200)
    sheet_name: str = Field(..., min_length=1, max_length=255)
    questions: list[SheetQuestionIn] = Field(default_factory=list, max_length=deckmod.MAX_SHEET_QUESTIONS)
    existing_card_fronts: list[str] = Field(default_factory=list, max_length=3000)
    sheet_pdf_base64: Optional[str] = Field(None, description="Fallback when question text was not extracted (<= 15 MB decoded)")


class DeckMessageIn(BaseModel):
    role: Literal["user", "assistant"]
    content: str = Field(..., max_length=8000)


class DeckCardIn(BaseModel):
    id: str = Field(..., min_length=1, max_length=128)
    front: str = Field("", max_length=8000)
    back: str = Field("", max_length=8000)
    lecture_number: Optional[int] = None
    tags: list[str] = Field(default_factory=list, max_length=30)
    due_date: Optional[str] = Field(None, max_length=40)
    suspended: bool = False
    course_order: Optional[int] = None
    pool_tier: Optional[str] = Field(None, max_length=40)
    starred: Optional[bool] = None
    flagged: Optional[bool] = None
    label: Optional[str] = Field(None, max_length=40)
    source_page: Optional[int] = None
    section: Optional[str] = Field(None, max_length=200)
    cleared_current_pass: Optional[bool] = None
    spot_repeat_due: Optional[str] = Field(None, max_length=40)


class DeckMasteryContextIn(BaseModel):
    phase: str = Field("initialising", max_length=40)
    current_pass: int = Field(1, ge=1)
    target_passes: int = Field(3, ge=1, le=20)
    target_date: str = Field("", max_length=40)
    main_pool_count: int = Field(0, ge=0)
    cleared_in_pass_count: int = Field(0, ge=0)
    full_course_only_count: int = Field(0, ge=0)
    uninitialised_count: int = Field(0, ge=0)
    daily_pace: int = Field(0, ge=0)


class DeckCourseRefIn(BaseModel):
    id: str = Field(..., min_length=1, max_length=128)
    name: str = Field(..., min_length=1, max_length=200)


class DeckEventIn(BaseModel):
    title: str = Field(..., max_length=300)
    date: str = Field(..., max_length=40)
    kind: str = Field("", max_length=60)


class DeckChatIn(BaseModel):
    course_name: Optional[str] = Field(None, max_length=200)
    messages: list[DeckMessageIn] = Field(..., min_length=1, max_length=60)
    cards: list[DeckCardIn] = Field(default_factory=list, max_length=deckmod.MAX_DECK_CARDS)
    upcoming_events: list[DeckEventIn] = Field(default_factory=list, max_length=200)
    today: str = Field(..., max_length=40, description="ISO date YYYY-MM-DD")
    mastery_context: Optional[DeckMasteryContextIn] = None
    other_courses: Optional[list[DeckCourseRefIn]] = Field(None, max_length=60)


class SheetHintIn(BaseModel):
    filename: str = Field(..., min_length=1, max_length=255, description="Example sheet or past-paper file name")
    questionNumber: int = Field(..., ge=1, description="1-based question number")
    hintLevel: Literal[1, 2, 3] = Field(1, description="1 = gentle guiding question/concept, 2 = subtle gap or key structural idea, 3 = concrete next milestone without algebra")
    questionPages: list[SheetTheoryPageIn] = Field(default_factory=list, max_length=8, description="Optional cropped question page image(s) (max 8, ≤ 15 MB total with attemptImage)")
    attemptImage: Optional[str] = Field(None, description="Optional base64 PNG/JPEG/WebP of the student's handwritten partial working")
    attemptMediaType: Optional[str] = Field(None, description="Optional media type for attemptImage (auto-detected from magic bytes if omitted)")
    questionText: Optional[str] = Field(None, max_length=20000, description="Optional extracted question text")
    studentMessage: Optional[str] = Field(None, max_length=4000, description="Optional note or question describing the student's current thought process")
    sheetHash: Optional[str] = Field(None, max_length=64, description="Optional stable sheet hash for cached solutions.json lookup")
    courseId: Optional[str] = Field(None, max_length=128, description="Optional course id for cached solutions.json lookup")


class WeaknessIn(BaseModel):
    id: str = Field(..., min_length=1, max_length=128, description="Stable weakness ID")
    category: str = Field(..., min_length=1, max_length=100, description="Weakness category (e.g. missing_hypothesis, quantifier_error)")
    concept: str = Field(..., min_length=1, max_length=200, description="Mathematical topic or concept")
    summary: str = Field(..., min_length=1, max_length=1000, description="Concise summary of the recurring weakness")
    count: int = Field(1, ge=1, description="Number of times observed")


class BlindPracticeIn(BaseModel):
    courseName: str = Field(..., min_length=1, max_length=200, description="Course name (e.g. Linear Algebra)")
    weaknesses: list[WeaknessIn] = Field(..., min_length=1, max_length=100, description="Active weaknesses to target blindly")
    recentQuestionSnippets: list[str] = Field(default_factory=list, max_length=30, description="Recent practice question snippets to avoid repeating")
    difficulty: Literal["standard", "tripos_rider"] = Field("standard", description="Question difficulty: standard or tripos_rider")


class EvaluatePracticeIn(BaseModel):
    courseName: str = Field(..., min_length=1, max_length=200, description="Course name")
    questionMarkdown: str = Field(..., min_length=1, max_length=20000, description="The blind practice question text")
    targetWeaknessIds: list[str] = Field(default_factory=list, max_length=10, description="Weakness IDs targeted by this practice question")
    hiddenTrapNote: str = Field("", max_length=4000, description="Private trap note generated with the question")
    attemptImage: Optional[str] = Field(None, description="Optional base64 PNG/JPEG/WebP of handwritten attempt")
    attemptMediaType: Optional[str] = Field(None, description="Optional media type for attemptImage (auto-detected if omitted)")
    attemptText: Optional[str] = Field(None, max_length=40000, description="Optional typed attempt text")


class OutlinePageIn(BaseModel):
    page: int = Field(..., ge=0, description="0-based PDF page index")
    text: str = Field("", max_length=50000, description="Extracted text of this page")


class DocExtractOutlineIn(BaseModel):
    courseId: Optional[str] = Field(None, max_length=128, description="Optional course id from library.json")
    relativePath: Optional[str] = Field(None, max_length=512, description="Path to PDF under course folder (or mirror if courseId omitted)")
    pages: Optional[list[Union[str, OutlinePageIn]]] = Field(None, max_length=2000, description="Optional per-page extracted text (strings or {page, text})")
    outlineText: Optional[str] = Field(None, max_length=500000, description="Optional raw outline/TOC text to parse")


class AudioTranscribeIn(BaseModel):
    mediaType: str = Field(..., description="audio/m4a, audio/mp4, audio/wav, or audio/webm")
    data: str = Field(..., description="Base64-encoded audio payload (≤ 75 MB decoded)")
    contextHint: Optional[str] = Field(None, max_length=1000, description="Optional domain hint (e.g. course name, schedule, search)")


class SemanticSearchIn(BaseModel):
    query: str = Field(..., min_length=1, max_length=2000, description="The student's vague natural-language description")
    courseId: Optional[str] = Field(None, max_length=64, description="Restrict to one course")
    filter: Literal["all", "cards", "notesAndSheets", "pastPapers"] = "all"
    includeLockedMocks: bool = Field(False, description="Include mockLocked past papers (default years 2024-2026)")
    limit: int = Field(12, ge=1, le=30)


class ScheduleCourseIn(BaseModel):
    id: str = Field(..., min_length=1, max_length=128)
    name: str = Field(..., min_length=1, max_length=200)


class SupervisionEventIn(BaseModel):
    id: str = Field(..., min_length=1, max_length=128, description="Stable supervision event ID")
    title: str = Field(..., min_length=1, max_length=300, description="Supervision title")
    courseId: Optional[str] = Field(None, max_length=128, description="Optional course ID")
    start: str = Field(..., min_length=1, max_length=64, description="ISO 8601 start timestamp")
    end: str = Field(..., min_length=1, max_length=64, description="ISO 8601 end timestamp")
    location: Optional[str] = Field(None, max_length=300, description="Optional room / college location")
    notes: Optional[str] = Field(None, max_length=2000, description="Optional supervision notes")
    handInDeadline: Optional[str] = Field(None, max_length=64, description="Optional linked hand-in deadline, ISO 8601 (e.g. 2026-12-15T17:00:00Z); null/omitted if none")


class ScheduleApplyNaturalIn(BaseModel):
    instruction: str = Field(..., min_length=1, max_length=4000, description="Natural-language instruction to add, move, swap, or cancel supervisions")
    nowISO: Optional[str] = Field(None, max_length=64, description="Current ISO 8601 timestamp (defaults to server UTC now)")
    timezone: str = Field("Europe/London", max_length=100, description="IANA timezone name for resolving relative dates")
    courses: list[ScheduleCourseIn] = Field(default_factory=list, max_length=200)
    existingSupervisions: list[SupervisionEventIn] = Field(default_factory=list, max_length=500)


class ScheduleFetchICalIn(BaseModel):
    url: str = Field(..., min_length=1, max_length=2048, description="Public https:// .ical or .ics feed URL")


class GcalSyncIn(BaseModel):
    supervisions: Optional[list[SupervisionEventIn]] = Field(None, max_length=2000, description="Full supervision list; omitted = read schedule.json from the VPS backup")


class SupervisionsPutIn(BaseModel):
    events: Optional[list[SupervisionEventIn]] = Field(None, max_length=2000, description="Full list of supervision events (lectures excluded)")
    supervisions: Optional[list[SupervisionEventIn]] = Field(None, max_length=2000, description="Alias for events")


# ----------------------------------------------------------------------------- app

def make_router(settings: Settings, runner: ClaudeRunner | RunnerRouter | None = None) -> RunnerRouter:
    if isinstance(runner, RunnerRouter):
        return runner
    if runner is not None:
        return RunnerRouter(settings, override=runner)
    if settings.claude_runner == "fake":
        return RunnerRouter(settings, override=FakeRunner())
    return RunnerRouter(settings)


def _backup_supervisions(settings: Settings) -> list[dict]:
    """Supervision events from the mirrored schedule.json (fallback when the client sends none)."""
    path = settings.mirror_dir / "schedule.json"
    try:
        data = json.loads(path.read_text("utf-8"))
    except (OSError, ValueError) as exc:
        raise ApiError(
            409,
            "schedule_not_mirrored",
            "schedule.json is missing or unreadable in the VPS backup mirror; refusing to sync an empty supervision list",
        ) from exc
    if not isinstance(data, dict) or not isinstance(data.get("events"), list):
        raise ApiError(
            409,
            "schedule_not_mirrored",
            "schedule.json in the VPS backup mirror is malformed; refusing to sync an empty supervision list",
        )
    return [
        {**e, "id": str(e.get("id") or "")}
        for e in data["events"]
        if isinstance(e, dict) and e.get("kind") == "supervision"
    ]


def create_app(
    settings: Settings,
    runner: ClaudeRunner | RunnerRouter | None = None,
    pdf_tools: PdfTools | None = None,
) -> FastAPI:
    settings.data_dir.mkdir(parents=True, exist_ok=True)
    _install_access_log_redaction()
    router = make_router(settings, runner)
    tokens = TokenStore(settings.tokens_path)
    mirror = Mirror(settings.mirror_dir, settings.data_dir / "mirror-index.json",
                    settings.data_dir / "trash", settings.trash_days)
    workspaces = Workspaces(settings.mirror_dir, settings.data_dir / "workspaces")
    solutions = SolutionsStore(settings.solutions_dir, settings.mirror_dir)
    imports = ImportManager(settings.data_dir, settings.mirror_dir, settings.max_upload_bytes, settings.trash_days)
    jobs = JobManager(settings, workspaces, router, pdf_tools, solutions=solutions)
    threads = ThreadManager(settings, workspaces, router)
    question_chat = QuestionChatManager(settings, workspaces, router, solutions=solutions)
    sheets = SheetDetector(settings, router)
    lectures = LectureDetector(settings, router, jobs.pdf_tools)
    lecture_jobs = LectureJobs(lectures)
    study = StudyAssistant(settings, router, solutions=solutions)
    coaching = CoachingAssistant(settings, router)
    search_index = SearchIndex(settings.mirror_dir, settings.search_index_path)
    semantic = SemanticSearch(settings, router, search_index)
    audio = AudioTranscriber(settings, router)
    schedule = ScheduleAssistant(settings, router)
    supervisions = SupervisionsStore(settings.supervisions_path, settings.calendar_token_path)

    async def run_housekeeping() -> dict[str, int]:
        trash = await asyncio.to_thread(mirror.purge_trash)
        old_imports = await asyncio.to_thread(imports.purge_old)
        old_uploads = await asyncio.to_thread(jobs.purge_uploads)
        return {"trash": trash, "imports": old_imports, "uploads": old_uploads}

    @contextlib.asynccontextmanager
    async def lifespan(app: FastAPI):
        await asyncio.to_thread(mirror.scan)
        await imports.recover()
        await jobs.start()

        async def housekeeping():
            while True:
                try:
                    await run_housekeeping()
                except Exception:
                    log.exception("housekeeping failed")
                await asyncio.sleep(24 * 3600)

        hk = asyncio.create_task(housekeeping())
        try:
            yield
        finally:
            hk.cancel()
            await jobs.stop()
            await threads.stop()
            await question_chat.stop()
            await lecture_jobs.stop()
            await imports.stop()
            await router.evict_warm()

    app = FastAPI(
        title="MathsMaster VPS API",
        version=__version__,
        description="Backup mirror, Anki import, voice transcription, supervision scheduling, and AI jobs/threads/sheets/study for the MathsMaster app. "
        "All /v1 endpoints except /v1/health and /v1/calendar/supervisions.ics (secret query token) need `Authorization: Bearer <device token>`. See server/API.md.",
        lifespan=lifespan,
    )
    app.state.settings = settings
    app.state.mirror = mirror
    app.state.jobs = jobs
    app.state.threads = threads
    app.state.question_chat = question_chat
    app.state.lecture_jobs = lecture_jobs
    app.state.sheets = sheets
    app.state.study = study
    app.state.coaching = coaching
    app.state.semantic = semantic
    app.state.audio = audio
    app.state.schedule = schedule
    app.state.supervisions = supervisions
    app.state.ical_fetcher = fetch_ical_url
    gcal = GcalSync(settings)
    app.state.gcal = gcal
    app.state.solutions = solutions
    app.state.imports = imports
    app.state.tokens = tokens
    app.state.router = router
    app.state.runner = router.resolve("jobs").runner
    app.state.run_housekeeping = run_housekeeping
    app.state.max_json_body_bytes = None
    app.add_middleware(
        JsonBodyLimitMiddleware,
        get_limit=lambda: (
            app.state.max_json_body_bytes
            if app.state.max_json_body_bytes is not None
            else settings.max_json_body_bytes
        ),
    )

    @app.exception_handler(ApiError)
    async def _api_error(_req, exc: ApiError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(MirrorError)
    async def _mirror_error(_req, exc: MirrorError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(ClaudeRequestError)
    async def _claude_error(_req, exc: ClaudeRequestError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(SheetDetectError)
    async def _sheet_error(_req, exc: SheetDetectError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(LectureDetectError)
    async def _lecture_error(_req, exc: LectureDetectError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(StudyError)
    async def _study_error(_req, exc: StudyError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(CoachingError)
    async def _coaching_error(_req, exc: CoachingError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(SearchError)
    async def _search_error(_req, exc: SearchError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(OutlineError)
    async def _outline_error(_req, exc: OutlineError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(SolutionsError)
    async def _solutions_error(_req, exc: SolutionsError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(AudioError)
    async def _audio_error(_req, exc: AudioError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(GcalError)
    async def _gcal_error(_req, exc: GcalError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(ScheduleError)
    async def _schedule_error(_req, exc: ScheduleError):
        return _err(exc.status, exc.code, exc.message)

    @app.exception_handler(AnkiImportError)
    async def _anki_error(_req, exc: AnkiImportError):
        return _err(413 if exc.code == "too_large" else 400, exc.code, exc.message)

    @app.exception_handler(BadPath)
    async def _bad_path(_req, exc: BadPath):
        return _err(400, "bad_path", str(exc))

    @app.exception_handler(RequestValidationError)
    async def _validation(_req, exc: RequestValidationError):
        return _err(422, "invalid_request", "; ".join(f"{'.'.join(map(str, e['loc']))}: {e['msg']}" for e in exc.errors()))

    def device(authorization: Optional[str] = Header(None)) -> Device:
        token = ""
        if authorization and authorization.lower().startswith("bearer "):
            token = authorization[7:].strip()
        dev = tokens.verify(token)
        if not dev:
            raise ApiError(401, "unauthorized", "missing or invalid device token")
        return dev

    # ------------------------------------------------------------------ meta
    @app.get("/v1/health", tags=["meta"], summary="Liveness check (no auth)")
    async def health():
        return {"ok": True}

    @app.get("/v1/status", tags=["meta"], summary="Server, mirror, AI runners, sheets and queue status")
    async def status(dev: Device = Depends(device)):
        summary = router.status_summary()
        return {
            "version": __version__,
            "device": {"id": dev.id, "name": dev.name},
            "mirror": mirror.stats(),
            "library": (settings.mirror_dir / "library.json").is_file(),
            "guidelines": (settings.mirror_dir / GUIDELINES_REL).is_file(),
            "claude": summary["claude"],
            "jobs": jobs.counts(),
            "pdf": {"renderer": jobs.pdf_tools.available()},
            "sheets": summary["sheets"],
            "aiStudy": summary["aiStudy"],
            "solutionsCache": summary["solutionsCache"],
            "socraticHints": summary["socraticHints"],
            "coaching": summary["coaching"],
            "docOutline": outline_available(),
            "voiceTranscribe": audio.available(),
            "scheduleAI": summary["scheduleAI"],
            "supervisionsFeed": True,
        }

    # ------------------------------------------------------------------ mirror
    @app.get("/v1/manifest", tags=["mirror"], summary="Every file in the backup mirror with its SHA-256")
    async def manifest(dev: Device = Depends(device)):
        files = await asyncio.to_thread(mirror.scan)
        st = mirror.stats()
        return {"files": files, "fileCount": st["files"], "bytes": st["bytes"], "lastUpload": st["lastUpload"]}

    @app.put("/v1/files/{path:path}", tags=["mirror"], summary="Upload (create or replace) one library file",
             openapi_extra={"requestBody": {"content": {"application/octet-stream": {"schema": {"type": "string", "format": "binary"}}}, "required": True}})
    async def put_file(
        path: str,
        request: Request,
        dev: Device = Depends(device),
        x_content_sha256: Optional[str] = Header(None, description="SHA-256 (hex) of the body; verified if sent"),
        x_modified: Optional[str] = Header(None, description="The file's modification time in the library (ISO 8601), echoed in the manifest"),
    ):
        return await mirror.put(
            path, request.stream(), expected_sha256=x_content_sha256, max_bytes=settings.max_upload_bytes,
            client_modified=x_modified, device=dev.name,
        )

    @app.get("/v1/files/{path:path}", tags=["mirror"], summary="Download one file from the mirror (restore)")
    async def get_file(path: str, dev: Device = Depends(device)):
        full = mirror.path_for(path)
        if not await asyncio.to_thread(full.is_file):
            raise ApiError(404, "not_found", "no such file in the mirror")
        info = await asyncio.to_thread(mirror.stat, path)
        return FileResponse(full, media_type="application/octet-stream",
                            headers={"X-Content-SHA256": info["sha256"]} if info else None)

    @app.delete("/v1/files/{path:path}", tags=["mirror"], summary="Delete a file from the mirror (kept in server trash)")
    async def delete_file(path: str, dev: Device = Depends(device)):
        if not await asyncio.to_thread(mirror.delete, path):
            raise ApiError(404, "not_found", "no such file in the mirror")
        return {"deleted": path}

    # ------------------------------------------------------------------ anki import
    @app.post("/v1/imports", tags=["anki"], status_code=202, summary="Upload an .apkg/.colpkg to convert",
              openapi_extra={"requestBody": {"content": {"application/octet-stream": {"schema": {"type": "string", "format": "binary"}}}, "required": True}})
    async def create_import(request: Request, filename: str = Query("deck.apkg"), dev: Device = Depends(device)):
        return await imports.create(request.stream(), filename[:200], dev.name)

    @app.get("/v1/imports/{import_id}", tags=["anki"], summary="Import status and summary")
    async def get_import(import_id: str, dev: Device = Depends(device)):
        st = imports.get(import_id)
        if not st:
            raise ApiError(404, "not_found", "no such import")
        return st

    @app.get("/v1/imports/{import_id}/result", tags=["anki"], summary="The converted cards, reviews and decks")
    async def get_import_result(import_id: str, dev: Device = Depends(device)):
        path = imports.result_path(import_id)
        if not path or not path.is_file():
            raise ApiError(404, "not_ready", "no finished result for this import")
        return FileResponse(path, media_type="application/json")

    @app.get("/v1/imports/{import_id}/media/{name}", tags=["anki"], summary="One media file from the import")
    async def get_import_media(import_id: str, name: str, dev: Device = Depends(device)):
        path = imports.media_path(import_id, name)
        if not path:
            raise ApiError(404, "not_found", "no such media file")
        return FileResponse(path, media_type="application/octet-stream")

    @app.delete("/v1/imports/{import_id}", tags=["anki"], summary="Delete an import's result from the server")
    async def delete_import(import_id: str, dev: Device = Depends(device)):
        if not imports.delete(import_id):
            raise ApiError(404, "not_found", "no such finished import")
        return {"deleted": import_id}

    # ------------------------------------------------------------------ notes
    @app.post("/v1/notes/detect-lectures", tags=["notes"],
              summary="AI-detect lecture boundaries in a typed or scanned/handwritten notes PDF")
    async def detect_lectures(file: UploadFile = File(...), course_name: str = Form(""),
                              dev: Device = Depends(device)):
        limit = settings.max_upload_bytes
        with tempfile.TemporaryDirectory(prefix="mm-lecup-") as tmp:
            path = Path(tmp) / "notes.pdf"
            size, head = 0, b""
            with open(path, "wb") as fh:
                while block := await file.read(1024 * 1024):
                    head = head or block[:5]
                    size += len(block)
                    if size > limit:
                        raise LectureDetectError(413, "too_large", f"PDF exceeds {settings.max_upload_mb} MB")
                    fh.write(block)
            if not head.startswith(b"%PDF"):
                raise LectureDetectError(400, "bad_pdf", "file is not a PDF")
            return await lectures.detect(path, course_name.strip()[:200])

    @app.post("/v1/notes/detect-lectures/start", tags=["notes"], status_code=202,
              summary="Start an async lecture-detection job (poll GET /v1/notes/detect-lectures/{job_id})")
    async def detect_lectures_start(file: UploadFile = File(...), course_name: str = Form(""),
                                    dev: Device = Depends(device)):
        limit = settings.max_upload_bytes
        tmp = Path(tempfile.mkdtemp(prefix="mm-lecup-"))
        try:
            path = tmp / "notes.pdf"
            size, head = 0, b""
            with open(path, "wb") as fh:
                while block := await file.read(1024 * 1024):
                    head = head or block[:5]
                    size += len(block)
                    if size > limit:
                        raise LectureDetectError(413, "too_large", f"PDF exceeds {settings.max_upload_mb} MB")
                    fh.write(block)
            if not head.startswith(b"%PDF"):
                raise LectureDetectError(400, "bad_pdf", "file is not a PDF")
        except BaseException:
            shutil.rmtree(tmp, ignore_errors=True)
            raise
        return JSONResponse(lecture_jobs.start(path, tmp, course_name.strip()[:200]), status_code=202)

    @app.get("/v1/notes/detect-lectures/{job_id}", tags=["notes"], summary="Poll an async lecture-detection job")
    async def detect_lectures_status(job_id: str, dev: Device = Depends(device)):
        job = lecture_jobs.get(job_id)
        if job is None:
            raise ApiError(404, "not_found", "no such lecture-detection job")
        return job

    # ------------------------------------------------------------------ sheets & study
    @app.post("/v1/sheets/detect-questions", tags=["sheets"],
              summary="Detect numbered question bounding boxes on rendered example-sheet or handwritten-script pages")
    async def detect_sheet_questions(body: SheetDetectIn, dev: Device = Depends(device)):
        return await sheets.detect(
            body.filename,
            [p.model_dump() for p in body.pages],
            mode=body.mode,
            expected_questions=body.expectedQuestions,
        )

    @app.post("/v1/sheets/detect-questions-pdf", tags=["sheets"],
              summary="Detect numbered question bounding boxes directly from an uploaded PDF (renders /Annots via pdftoppm)")
    async def detect_sheet_questions_pdf(
        file: UploadFile = File(..., description="Example sheet or handwritten/marked PDF (max 40 pages, ≤ 80 MB)"),
        mode: Literal["printed_sheet", "handwritten_script"] = Form("handwritten_script"),
        expected_questions_json: str = Form(""),
        dev: Device = Depends(device),
    ):
        expected_questions: Optional[list[dict[str, Any]]] = None
        if expected_questions_json.strip():
            try:
                parsed = json.loads(expected_questions_json)
            except ValueError as exc:
                raise ApiError(400, "bad_expected_questions", "expected_questions_json must be valid JSON") from exc
            if not isinstance(parsed, list):
                raise ApiError(400, "bad_expected_questions", "expected_questions_json must be a JSON list")
            expected_questions = parsed
        raw_name = (file.filename or "sheet.pdf").strip()
        filename = Path(raw_name).name or "sheet.pdf"
        with tempfile.TemporaryDirectory(prefix="mm-sheet-upload-") as tmp:
            dst = Path(tmp) / "upload.pdf"
            total = 0
            with dst.open("wb") as out:
                while True:
                    chunk = await file.read(1024 * 1024)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > 80 * 1024 * 1024:
                        raise ApiError(413, "too_large", "uploaded PDF exceeds 80 MB")
                    out.write(chunk)
            if total == 0:
                raise ApiError(400, "bad_pdf", "uploaded PDF is empty")
            return await sheets.detect_pdf(
                filename,
                dst,
                mode=mode,
                expected_questions=expected_questions,
            )

    @app.post("/v1/sheets/theory-cards", tags=["sheets"],
              summary="Identify key theory flashcards needed for an example-sheet question (cached fast lane or solve-first reasoning)")
    async def sheet_theory_cards(body: SheetTheoryIn, dev: Device = Depends(device)):
        return await study.sheet_theory_cards(
            body.filename,
            body.questionNumber,
            body.questionText,
            [p.model_dump() for p in body.pages],
            [c.model_dump() for c in body.cards],
            sheet_hash=body.sheetHash,
            course_id=body.courseId,
            generate_missing_cards=body.generateMissingCards,
        )

    @app.post("/v1/sheets/question-chat/{thread_id}", tags=["sheets"],
              summary="Stream a side-by-side Antigravity supervisor reply for an example sheet or untimed exam question (SSE)",
              responses={200: {"content": {"text/event-stream": {}}, "description": "Events: run, status, delta, done | error"}})
    async def post_question_chat(thread_id: str, body: QuestionChatMessageIn, dev: Device = Depends(device)):
        run = await question_chat.start(thread_id, payload=body.model_dump(), device=dev.name)
        return sse(run, -1)

    @app.get("/v1/sheets/question-chat/{thread_id}", tags=["sheets"],
             summary="Fetch the server's persisted copy of a per-question AI chat thread")
    async def get_question_chat(thread_id: str, dev: Device = Depends(device)):
        state = question_chat.load(thread_id) if valid_id(thread_id) else None
        if not state:
            raise ApiError(404, "not_found", "no such question chat thread")
        return question_chat.public(state)

    @app.get("/v1/sheets/question-chat/{thread_id}/runs/{run_id}/events", tags=["sheets"],
             summary="Re-attach to a question-chat reply's SSE event stream from event `after`+1")
    async def question_chat_run_events(thread_id: str, run_id: str, after: int = -1, dev: Device = Depends(device)):
        run = question_chat.runs.get(run_id)
        if not run or run.thread_id != thread_id:
            raise ApiError(404, "not_found", "no such run (finished runs are kept for an hour)")
        return sse(run, after)

    @app.delete("/v1/sheets/question-chat/{thread_id}", tags=["sheets"],
                summary="Reset a question-chat thread's server-side AI session (next message starts fresh)")
    async def delete_question_chat(thread_id: str, dev: Device = Depends(device)):
        if not valid_id(thread_id) or not question_chat.forget(thread_id):
            raise ApiError(404, "not_found", "no such question chat thread")
        return {"deleted": thread_id}

    @app.post("/v1/sheets/prepare-solutions", tags=["sheets"], status_code=202,
              summary="Queue a background prepare_solutions job to solve a sheet once and cache hidden solutions.json")
    async def prepare_sheet_solutions(body: SheetPrepareSolutionsIn, dev: Device = Depends(device)):
        explicit_hash = normalize_sheet_hash(body.sheetHash)
        if not body.force:
            existing = await asyncio.to_thread(
                solutions.find, sheet_hash=explicit_hash, filename=body.filename, course_id=body.courseId
            )
            if existing is not None:
                return JSONResponse(
                    {
                        "status": "ready",
                        "cached": True,
                        "sheetHash": existing["sheetHash"],
                        "filename": existing["filename"],
                        "provider": existing.get("provider"),
                        "model": existing.get("model"),
                        "generatedAt": existing.get("generatedAt"),
                        "questionCount": len(existing.get("questions") or []),
                        "jobId": None,
                    },
                    status_code=200,
                )
            active = jobs.find_prepare_solutions_job(
                sheet_hash=explicit_hash, filename=body.filename, course_id=body.courseId, active_only=True
            )
            if active is not None:
                return JSONResponse(
                    {
                        "status": active["status"],
                        "cached": False,
                        "sheetHash": active["params"].get("sheetHash"),
                        "filename": active["params"].get("filename"),
                        "jobId": active["id"],
                        "job": job_view(active),
                    },
                    status_code=202,
                )

        attachments: list[dict] = []
        if body.pages:
            # Validate page base64/media types and total decoded size (up to 12 pages, <= 15 MB).
            from .study import MAX_THEORY_TOTAL_BYTES, THEORY_MEDIA_TYPES
            import base64 as _b64
            import binascii as _binascii

            total_bytes = 0
            seen_idx: set[int] = set()
            for p in body.pages:
                if p.pageIndex in seen_idx:
                    raise StudyError(400, "duplicate_page", f"duplicate pageIndex {p.pageIndex}")
                seen_idx.add(p.pageIndex)
                mt = (p.mediaType or "image/jpeg").lower()
                ext = THEORY_MEDIA_TYPES.get(mt)
                if not ext:
                    raise StudyError(400, "bad_attachment", f"unsupported page mediaType {mt!r}")
                try:
                    raw = _b64.b64decode(p.data, validate=True)
                except (_binascii.Error, ValueError) as exc:
                    raise StudyError(400, "bad_attachment", "page image data must be valid base64") from exc
                if not raw:
                    raise StudyError(400, "bad_attachment", f"page {p.pageIndex} image is empty")
                total_bytes += len(raw)
                if total_bytes > MAX_THEORY_TOTAL_BYTES:
                    raise StudyError(413, "too_large", "total decoded page images exceed 15 MB")
                attachments.append({"name": f"page-{p.pageIndex:02d}{ext}", "mediaType": mt, "data": p.data})

        params: dict[str, Any] = {"filename": body.filename}
        if explicit_hash:
            params["sheetHash"] = explicit_hash
        if body.documentPath:
            params["documentPath"] = body.documentPath
        if body.questionText:
            params["questionText"] = body.questionText
        if body.questionNumbers:
            params["questionNumbers"] = body.questionNumbers

        job = await asyncio.to_thread(
            jobs.create,
            kind="prepare_solutions",
            course_id=body.courseId,
            params=params,
            attachments=attachments,
            device=dev.name,
        )
        return JSONResponse(
            {
                "status": job["status"],
                "cached": False,
                "sheetHash": job["params"].get("sheetHash"),
                "filename": job["params"].get("filename"),
                "jobId": job["id"],
                "job": job_view(job),
            },
            status_code=202,
        )

    @app.get("/v1/sheets/solutions-status", tags=["sheets"],
             summary="Check cached solutions.json status for a sheet (raw solutions hidden unless includeSolution=true)")
    async def sheet_solutions_status(
        sheetHash: Optional[str] = Query(None, description="Sheet hash"),
        filename: Optional[str] = Query(None, description="Sheet file name"),
        courseId: Optional[str] = Query(None, description="Optional course id"),
        questionNumber: Optional[int] = Query(None, ge=1, description="Optional 1-based question number filter"),
        includeSolution: bool = Query(False, description="Explicitly include raw AI reference solution and hints (default false)"),
        dev: Device = Depends(device),
    ):
        if not sheetHash and not (filename and filename.strip()):
            raise ApiError(400, "bad_request", "provide sheetHash or filename")
        explicit_hash = normalize_sheet_hash(sheetHash)
        sidecar = await asyncio.to_thread(
            solutions.find, sheet_hash=explicit_hash, filename=filename, course_id=courseId
        )
        active = jobs.find_prepare_solutions_job(
            sheet_hash=explicit_hash or (sidecar["sheetHash"] if sidecar else None),
            filename=filename,
            course_id=courseId,
            active_only=True,
        )
        if active is None and sidecar is None:
            active = jobs.find_prepare_solutions_job(
                sheet_hash=explicit_hash, filename=filename, course_id=courseId, active_only=False
            )
        return solutions.public_status(
            sidecar,
            include_solution=includeSolution,
            question_number=questionNumber,
            sheet_hash=explicit_hash,
            filename=filename,
            active_job=active,
        )

    @app.post("/v1/sheets/hint", tags=["sheets"],
              summary="Get a deeply Socratic, multi-method hint (levels 1/2/3) that inspects student working first")
    async def sheet_hint(body: SheetHintIn, dev: Device = Depends(device)):
        return await study.sheet_hint(
            filename=body.filename,
            question_number=body.questionNumber,
            hint_level=body.hintLevel,
            question_pages=[p.model_dump() for p in body.questionPages],
            attempt_image=body.attemptImage,
            attempt_media_type=body.attemptMediaType,
            question_text=body.questionText,
            student_message=body.studentMessage,
            sheet_hash=body.sheetHash,
            course_id=body.courseId,
        )

    @app.post("/v1/cards/from-sheet", tags=["study"],
              summary="Mine an example sheet for the few genuinely exam-worthy concepts (proposals only; 0..n cards)")
    async def cards_from_sheet(body: SheetMineIn, dev: Device = Depends(device)):
        import base64 as _b64
        import binascii as _binascii
        pdf = None
        if body.sheet_pdf_base64:
            try:
                pdf = _b64.b64decode(body.sheet_pdf_base64)
            except (_binascii.Error, ValueError) as exc:
                raise StudyError(400, "bad_attachment", "sheet_pdf_base64 must be valid base64") from exc
            if len(pdf) > 15 * 1024 * 1024:
                raise StudyError(413, "too_large", "sheet PDF exceeds 15 MB")
            if not pdf.startswith(b"%PDF"):
                raise StudyError(400, "bad_pdf", "sheet_pdf_base64 is not a PDF")
        return await deckmod.mine_sheet(
            study, course_name=body.course_name.strip(), sheet_name=body.sheet_name.strip(),
            questions=[q.model_dump() for q in body.questions],
            existing_card_fronts=body.existing_card_fronts, pdf_bytes=pdf)

    @app.post("/v1/cards/deck-chat", tags=["study"],
              summary="Antigravity deck & schedule assistant: reply plus proposed new cards, edits, reorders, deletes, deck goals and schedule changes (never applied server-side)")
    async def cards_deck_chat(body: DeckChatIn, dev: Device = Depends(device)):
        return await deckmod.deck_chat(
            study, course_name=body.course_name, messages=[m.model_dump() for m in body.messages],
            cards=[c.model_dump() for c in body.cards], events=[e.model_dump() for e in body.upcoming_events],
            today=body.today,
            mastery_context=body.mastery_context.model_dump() if body.mastery_context else None,
            other_courses=[c.model_dump() for c in body.other_courses] if body.other_courses else None)

    @app.post("/v1/cards/gather-topic", tags=["study"],
              summary="Gather flashcards matching a topic and identify missing concepts")
    async def gather_topic_cards(body: TopicGatherIn, dev: Device = Depends(device)):
        return await study.gather_topic(
            body.topic,
            body.courseName,
            [c.model_dump() for c in body.cards],
        )

    @app.post("/v1/cards/link-notes", tags=["study"],
              summary="Link existing flashcards to their lecture, page and section (read-only; never edits cards)")
    async def link_cards_to_notes(body: LinkNotesIn, dev: Device = Depends(device)):
        return await link_notes(
            study, body.course_name or "this course",
            [c.model_dump() for c in body.cards], [p.model_dump() for p in body.pages],
        )

    # ------------------------------------------------------------------ coaching
    @app.post("/v1/coaching/blind-practice", tags=["coaching"],
              summary="Generate a blind Cambridge Tripos-style practice question targeting 1–2 active weaknesses")
    async def coaching_blind_practice(body: BlindPracticeIn, dev: Device = Depends(device)):
        return await coaching.blind_practice(
            course_name=body.courseName,
            weaknesses=[w.model_dump() for w in body.weaknesses],
            recent_question_snippets=body.recentQuestionSnippets,
            difficulty=body.difficulty,
        )

    @app.post("/v1/coaching/evaluate-practice", tags=["coaching"],
              summary="Evaluate a student's blind practice attempt with Socratic multi-method pedagogy")
    async def coaching_evaluate_practice(body: EvaluatePracticeIn, dev: Device = Depends(device)):
        return await coaching.evaluate_practice(
            course_name=body.courseName,
            question_markdown=body.questionMarkdown,
            target_weakness_ids=body.targetWeaknessIds,
            hidden_trap_note=body.hiddenTrapNote,
            attempt_image=body.attemptImage,
            attempt_media_type=body.attemptMediaType,
            attempt_text=body.attemptText,
        )

    # ------------------------------------------------------------------ docs
    @app.post("/v1/docs/extract-outline", tags=["docs"],
              summary="Extract a lecture/chapter/section outline from a mirrored PDF or supplied page/outline text")
    async def docs_extract_outline(body: DocExtractOutlineIn, dev: Device = Depends(device)):
        has_path = bool(body.relativePath and body.relativePath.strip())
        has_pages = body.pages is not None and len(body.pages) > 0
        has_text = bool(body.outlineText and body.outlineText.strip())
        if not (has_path or has_pages or has_text):
            raise OutlineError(400, "bad_request", "provide relativePath, pages, or outlineText")

        pdf_path = None
        if has_path:
            rel = body.relativePath.strip()  # type: ignore[union-attr]
            if body.courseId:
                if not valid_id(body.courseId):
                    raise OutlineError(400, "bad_course_id", "courseId has invalid characters")
                try:
                    course = await asyncio.to_thread(workspaces.resolve_course, body.courseId)
                except ClaudeRequestError as exc:
                    if has_pages or has_text:
                        course = None
                    else:
                        raise OutlineError(exc.status, exc.code, exc.message) from exc
                if course is not None:
                    pdf_path = resolve_under(settings.mirror_dir / course.folder, rel)
            else:
                pdf_path = resolve_under(settings.mirror_dir, rel)

            if pdf_path is not None and await asyncio.to_thread(pdf_path.is_file):
                entries, source, page_count = await asyncio.to_thread(extract_outline_from_pdf, pdf_path)
                return {"entries": entries, "source": source, "pageCount": page_count}
            if not (has_pages or has_text):
                raise OutlineError(404, "not_found", f"{rel} not found in mirror")

        if has_pages and body.pages is not None:
            indexed: list[tuple[int, str]] = []
            for idx, item in enumerate(body.pages):
                if isinstance(item, str):
                    indexed.append((idx, item))
                else:
                    indexed.append((item.page, item.text))
            entries = await asyncio.to_thread(extract_headings_from_pages, indexed)
            return {"entries": entries, "source": "headings" if entries else "none", "pageCount": len(indexed)}

        entries = await asyncio.to_thread(extract_outline_from_text, body.outlineText or "")
        return {"entries": entries, "source": "outline_text" if entries else "none", "pageCount": 0}

    # ------------------------------------------------------------------ audio
    @app.post("/v1/audio/transcribe", tags=["audio"],
              summary="Maths-aware voice transcription via Gemini REST API (when configured) or fast agy lane")
    async def audio_transcribe(body: AudioTranscribeIn, dev: Device = Depends(device)):
        return await audio.transcribe(
            media_type=body.mediaType,
            data=body.data,
            context_hint=body.contextHint,
        )

    # ------------------------------------------------------------------ search
    @app.post("/v1/search/semantic", tags=["search"],
              summary="Ask AI to find it: FTS5 recall over cards, PDF pages and past papers + AI rerank")
    async def search_semantic(body: SemanticSearchIn, dev: Device = Depends(device)):
        return await semantic.search(
            query=body.query, course_id=body.courseId, filter=body.filter,
            include_locked_mocks=body.includeLockedMocks, limit=body.limit,
        )

    @app.post("/v1/search/reindex", tags=["search"],
              summary="Incrementally update the full-text SQLite FTS5 index of the mirrored library")
    async def search_reindex(dev: Device = Depends(device)):
        return await semantic.reindex()

    # ------------------------------------------------------------------ schedule & calendar
    @app.post("/v1/schedule/apply-natural", tags=["schedule"],
              summary="Parse a natural-language supervision schedule instruction into add/update/delete operations")
    async def schedule_apply_natural(body: ScheduleApplyNaturalIn, dev: Device = Depends(device)):
        return await schedule.apply_natural(
            instruction=body.instruction,
            now_iso_str=body.nowISO,
            timezone_name=body.timezone,
            courses=[c.model_dump() for c in body.courses],
            existing_supervisions=[s.model_dump() for s in body.existingSupervisions],
        )

    @app.post("/v1/schedule/fetch-ical", tags=["schedule"],
              summary="Fetch a public https:// .ical/.ics URL with SSRF protection (timeout 20s, max 5 MB)")
    async def schedule_fetch_ical(body: ScheduleFetchICalIn, dev: Device = Depends(device)):
        return await app.state.ical_fetcher(body.url)

    @app.put("/v1/calendar/supervisions", tags=["calendar"],
             summary="Save supervision events for the Google Calendar .ics feed (no lectures)")
    async def calendar_put_supervisions(body: SupervisionsPutIn, dev: Device = Depends(device)):
        if body.events is not None:
            raw_events = [e.model_dump() for e in body.events]
        elif body.supervisions is not None:
            raw_events = [e.model_dump() for e in body.supervisions]
        else:
            raise ScheduleError(400, "bad_request", "provide an events array")
        return await asyncio.to_thread(supervisions.save_events, raw_events)

    @app.get("/v1/calendar/supervisions-feed-info", tags=["calendar"],
             summary="Get the secret feedPath and eventCount for subscribing in Google Calendar")
    async def calendar_supervisions_feed_info(dev: Device = Depends(device)):
        return await asyncio.to_thread(supervisions.feed_info)

    @app.get("/v1/calendar/gcal-status", tags=["calendar"],
             summary="Is instant Google Calendar push sync configured on the VPS?")
    async def calendar_gcal_status(dev: Device = Depends(device)):
        return gcal.status()

    @app.post("/v1/calendar/gcal-sync", tags=["calendar"],
              summary="Push supervisions to Google Calendar now (full reconcile; ~1s)")
    async def calendar_gcal_sync(body: Optional[GcalSyncIn] = None, dev: Device = Depends(device)):
        if body is not None and body.supervisions is not None:
            raw = [e.model_dump() for e in body.supervisions]
        else:
            raw = await asyncio.to_thread(_backup_supervisions, settings)
        return await gcal.sync(raw)

    @app.get(
        "/v1/calendar/supervisions.ics",
        tags=["calendar"],
        summary="Public RFC 5545 .ics feed of supervisions gated by secret query token",
        responses={200: {"content": {"text/calendar": {}}, "description": "RFC 5545 iCalendar feed"}},
    )
    async def calendar_supervisions_ics(token: Optional[str] = Query(None, description="Secret calendar feed token")):
        if not await asyncio.to_thread(supervisions.verify_token, token):
            raise ApiError(401, "unauthorized", "missing or invalid calendar token")
        ics = await asyncio.to_thread(supervisions.render_ics)
        return Response(
            content=ics,
            media_type="text/calendar; charset=utf-8",
            headers={
                "Content-Disposition": 'inline; filename="supervisions.ics"',
                "Cache-Control": "no-cache, no-store, must-revalidate",
            },
        )

    # ------------------------------------------------------------------ jobs
    def job_view(job: dict) -> dict:
        view = dict(job)
        view["queuePosition"] = jobs.queue_position(job["id"])
        return view

    @app.post("/v1/jobs", tags=["claude"], status_code=202, summary="Queue an AI job")
    async def create_job(body: JobIn, dev: Device = Depends(device)):
        job = await asyncio.to_thread(
            jobs.create, kind=body.kind, course_id=body.courseId, params=body.params,
            attachments=[a.model_dump() for a in body.attachments], device=dev.name,
        )
        return job_view(job)

    @app.get("/v1/jobs", tags=["claude"], summary="Recent jobs (without results)")
    async def list_jobs(status: Optional[str] = None, courseId: Optional[str] = None,
                        limit: int = Query(50, ge=1, le=500), dev: Device = Depends(device)):
        return {"jobs": [{k: v for k, v in job_view(j).items() if k != "result"} for j in jobs.list(status, courseId, limit)]}

    @app.get("/v1/jobs/{job_id}", tags=["claude"], summary="Job status, progress and (when done) result")
    async def get_job(job_id: str, dev: Device = Depends(device)):
        job = jobs.get(job_id)
        if not job:
            raise ApiError(404, "not_found", "no such job")
        return job_view(job)

    @app.post("/v1/jobs/{job_id}/retry", tags=["claude"],
              summary="Try a failed or cancelled job again (a scanned-PDF job keeps the parts it already finished)")
    async def retry_job(job_id: str, dev: Device = Depends(device)):
        job = jobs.retry(job_id)
        if not job:
            raise ApiError(404, "not_found", "no such job")
        return job_view(job)

    @app.post("/v1/jobs/{job_id}/cancel", tags=["claude"], summary="Cancel a queued or running job")
    async def cancel_job(job_id: str, dev: Device = Depends(device)):
        job = jobs.cancel(job_id)
        if not job:
            raise ApiError(404, "not_found", "no such job")
        await asyncio.sleep(0)
        return job_view(job)

    # ------------------------------------------------------------------ threads
    def sse(run, after: int):
        async def gen():
            async for ev in run.follow(after):
                if ev is None:
                    yield ": ping\n\n"
                    continue
                yield f"id: {ev['seq']}\nevent: {ev['type']}\ndata: {json.dumps(ev['data'], ensure_ascii=False)}\n\n"
        return StreamingResponse(gen(), media_type="text/event-stream",
                                 headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no", "X-Run-Id": run.id})

    @app.post("/v1/threads/{thread_id}", tags=["claude"], summary="Send a message; the reply streams back as SSE",
              responses={200: {"content": {"text/event-stream": {}}, "description": "Events: run, status, delta, done | error"}})
    async def post_thread(thread_id: str, body: ThreadMessageIn, dev: Device = Depends(device)):
        run = await threads.start(
            thread_id, course_id=body.courseId, card_id=body.cardId, message=body.message, intent=body.intent,
            card=body.card.model_dump() if body.card else None,
            deck_context=body.deckContext,
            attachments=[a.model_dump() for a in body.attachments], device=dev.name,
        )
        return sse(run, -1)

    @app.get("/v1/threads/{thread_id}", tags=["claude"], summary="The server's copy of a thread")
    async def get_thread(thread_id: str, dev: Device = Depends(device)):
        state = threads.load(thread_id) if valid_id(thread_id) else None
        if not state:
            raise ApiError(404, "not_found", "no such thread")
        return threads.public(state)

    @app.get("/v1/threads/{thread_id}/runs/{run_id}/events", tags=["claude"],
             summary="Re-attach to a reply's event stream (SSE), from event `after`+1")
    async def run_events(thread_id: str, run_id: str, after: int = -1, dev: Device = Depends(device)):
        run = threads.runs.get(run_id)
        if not run or run.thread_id != thread_id:
            raise ApiError(404, "not_found", "no such run (finished runs are kept for an hour)")
        return sse(run, after)

    @app.delete("/v1/threads/{thread_id}", tags=["claude"], summary="Forget the thread's AI session (next message starts fresh)")
    async def delete_thread(thread_id: str, dev: Device = Depends(device)):
        if not valid_id(thread_id) or not threads.forget(thread_id):
            raise ApiError(404, "not_found", "no such thread")
        return {"deleted": thread_id}

    return app


def app_from_env() -> FastAPI:  # uvicorn --factory mathsmaster_server.app:app_from_env
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    return create_app(Settings.from_env())
