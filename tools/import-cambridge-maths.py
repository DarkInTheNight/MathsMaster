#!/usr/bin/env python3
"""Safe, idempotent importer & AI smart-splitter for Cambridge Maths PDFs -> MathsMaster.

Imports missing IA/IB lecture notes, blank example sheets, marked/unmarked scripts,
supo notes, supervisor attachments, and course handouts from an iCloud Cambridge Maths
folder into the live MathsMaster iCloud library (`Courses(1)/` on Windows NTFS while
writing canonical `"Courses/<CourseName>/..."` paths inside every `document.json`).

Usage:
  python3 tools/import-cambridge-maths.py --dry-run
  python3 tools/import-cambridge-maths.py --apply
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import json
import os
import re
import shutil
import sys
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import requests
from pypdf import PdfReader

DEFAULT_SOURCE = Path("/mnt/c/Users/bekah/iCloudDrive/Cambridge Maths")
DEFAULT_LIBRARY_ROOT = Path("/mnt/c/Users/bekah/iCloudDrive/MathsMaster")
DEFAULT_EXPECTED_LIBRARY_ID = "B53527E4-CD37-4011-A543-E45B6550F38D"
DEFAULT_BACKUP_BASE = Path.home() / ".mathsmaster-backups"

UUID_NAMESPACE = uuid.UUID("7f3b5c4a-9e1d-4b2a-8c6e-1a2b3c4d5e6f")
A4_SHORT_EDGE_PT = 595.276
A4_LONG_EDGE_PT = 841.89

FOLDER_TO_COURSE: dict[str, str] = {
    "Analysis": "Analysis I",
    "Analysis I": "Analysis I",
    "Dynamics and Relativity": "Dynamics and Relativity",
    "Probability": "Probability",
    "Vector Calculus": "Vector Calculus",
    "Differential Equations": "Differential Equations",
    "Groups": "Groups",
    "Numbers and Sets": "Numbers and Sets",
    "Vectors and Matrices": "Vectors and Matrices",
    "Linear Algebra": "Linear Algebra",
}

TARGET_COURSES = [
    "Analysis I",
    "Dynamics and Relativity",
    "Probability",
    "Vector Calculus",
    "Differential Equations",
    "Groups",
    "Numbers and Sets",
    "Vectors and Matrices",
    "Linear Algebra",
]

LECTURE_DETECT_EXISTING_COURSES = ["Groups", "Numbers and Sets"]


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def det_uuid(key: str) -> str:
    return str(uuid.uuid5(UUID_NAMESPACE, key)).upper()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def normalize_page_size(raw_width: float, raw_height: float) -> tuple[float, float]:
    """Match Swift `PageSize.normalizedForCanvas(rawWidth:rawHeight:)`."""
    if raw_width <= 0 or raw_height <= 0:
        return (A4_SHORT_EDGE_PT, A4_LONG_EDGE_PT)
    if min(raw_width, raw_height) > 900.0:
        if raw_width <= raw_height:
            scale = A4_SHORT_EDGE_PT / raw_width
            return (A4_SHORT_EDGE_PT, round(raw_height * scale, 1))
        scale = A4_SHORT_EDGE_PT / raw_height
        return (round(raw_width * scale, 1), A4_SHORT_EDGE_PT)
    return (float(raw_width), float(raw_height))


def read_pdf_page_sizes(pdf_path: Path) -> list[tuple[float, float]]:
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


def strip_extension(filename: str) -> str:
    dot = filename.rfind(".")
    if dot <= 0:
        return filename
    return filename[:dot]


def infer_supo_key(filename: str) -> tuple[str, str, int] | None:
    stem = strip_extension(filename).lower()
    if "revision" in stem:
        return ("revision", "Revision Supo", 90)
    for pat in (
        r"(?:^|[^a-z0-9])es\s*(\d+)(?:[^a-z0-9]|$)",
        r"(?:^|[^a-z0-9])example\s*sheet\s*(\d+)(?:[^a-z0-9]|$)",
        r"(?:^|[^a-z0-9])sheet\s*(\d+)(?:[^a-z0-9]|$)",
    ):
        m = re.search(pat, stem)
        if m:
            n = int(m.group(1))
            return (f"es{n}", f"Example Sheet {n}", n)
    return None


def _replace_with_retry(src: Path, dst: Path, retries: int = 8) -> None:
    """`os.replace` with short backoff for Windows iCloudDrive.exe brief sync locks on `/mnt/c`."""
    for attempt in range(retries):
        try:
            os.replace(src, dst)
            return
        except PermissionError:
            if attempt + 1 == retries:
                raise
            time.sleep(0.3 * (attempt + 1))


def _unlink_quiet(path: Path, retries: int = 5) -> None:
    for attempt in range(retries):
        try:
            path.unlink(missing_ok=True)
            return
        except PermissionError:
            if attempt + 1 == retries:
                return
            time.sleep(0.3 * (attempt + 1))


def atomic_write_json(path: Path, data: Any, *, allow_overwrite: bool = False) -> None:
    if path.exists() and not allow_overwrite:
        raise FileExistsError(f"Refusing to overwrite existing JSON file: {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}.{uuid.uuid4().hex[:8]}")
    payload = json.dumps(data, indent=2, sort_keys=True, ensure_ascii=False) + "\n"
    try:
        with tmp.open("w", encoding="utf-8") as fh:
            fh.write(payload)
            fh.flush()
            os.fsync(fh.fileno())
        _replace_with_retry(tmp, path)
    finally:
        if tmp.exists():
            _unlink_quiet(tmp)


def copy_pdf_safe(src: Path, dst: Path) -> None:
    if dst.exists():
        raise FileExistsError(f"Refusing to overwrite existing PDF: {dst}")
    dst.parent.mkdir(parents=True, exist_ok=True)
    # Write directly to final filename (exclusive-checked above) so Windows iCloudDrive.exe
    # does not lock or sync a temporary `.tmp` file before rename.
    shutil.copy2(src, dst)


@dataclass
class LibraryEnv:
    library_root: Path
    manifest_path: Path
    courses_dir: Path
    library_id: str
    course_ids: dict[str, str]  # course_name -> course UUID


def resolve_library_env(library_root: Path, expected_library_id: str | None) -> LibraryEnv:
    lib1 = library_root / "library(1).json"
    lib0 = library_root / "library.json"
    if lib1.exists():
        manifest_path = lib1
        courses_dir = library_root / "Courses(1)"
    elif lib0.exists():
        manifest_path = lib0
        courses_dir = library_root / "Courses"
    else:
        raise FileNotFoundError(f"No library(1).json or library.json found under {library_root}")

    if not courses_dir.is_dir():
        raise FileNotFoundError(f"Expected courses directory missing: {courses_dir}")

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    library_id = str(manifest.get("libraryID") or "")
    if expected_library_id and library_id != expected_library_id:
        raise RuntimeError(
            f"Library ID mismatch in {manifest_path}: got {library_id!r}, expected {expected_library_id!r}"
        )

    course_ids: dict[str, str] = {}
    for entry in manifest.get("courses", []):
        name = entry.get("name")
        cid = entry.get("id")
        if name and cid:
            course_ids[name] = cid

    for cname in TARGET_COURSES:
        if cname not in course_ids:
            raise RuntimeError(f"Target course {cname!r} not found in {manifest_path}")
        cjson_path = courses_dir / cname / "course.json"
        if not cjson_path.exists():
            raise FileNotFoundError(f"Missing course.json for {cname!r}: {cjson_path}")
        cjson = json.loads(cjson_path.read_text(encoding="utf-8"))
        disk_id = str(cjson.get("id") or "")
        if disk_id != course_ids[cname]:
            raise RuntimeError(
                f"Course UUID mismatch for {cname!r}: library={course_ids[cname]} vs disk={disk_id}"
            )

    return LibraryEnv(
        library_root=library_root,
        manifest_path=manifest_path,
        courses_dir=courses_dir,
        library_id=library_id,
        course_ids=course_ids,
    )


@dataclass
class DropletClient:
    base_url: str
    token: str
    session: requests.Session = field(default_factory=requests.Session)

    def _headers(self) -> dict[str, str]:
        return {"Authorization": f"Bearer {self.token}"} if self.token else {}

    def check_health(self) -> bool:
        r = self.session.get(f"{self.base_url}/v1/health", headers=self._headers(), timeout=15)
        r.raise_for_status()
        return bool(r.json().get("ok"))

    def detect_questions_pdf(
        self,
        pdf_path: Path,
        filename: str,
        *,
        mode: str,
        expected_questions: list[dict[str, Any]] | None = None,
        retries: int = 3,
        timeout_s: int = 240,
    ) -> dict[str, Any]:
        url = f"{self.base_url}/v1/sheets/detect-questions-pdf"
        data: dict[str, str] = {"mode": mode}
        if expected_questions:
            data["expected_questions_json"] = json.dumps(expected_questions)
        last_exc: Exception | None = None
        for attempt in range(1, retries + 1):
            try:
                with pdf_path.open("rb") as fh:
                    files = {"file": (filename, fh, "application/pdf")}
                    r = self.session.post(
                        url,
                        headers=self._headers(),
                        data=data,
                        files=files,
                        timeout=timeout_s,
                    )
                if r.status_code in (429, 502, 503, 504) and attempt < retries:
                    time.sleep(5 * attempt)
                    continue
                r.raise_for_status()
                return r.json()
            except Exception as exc:  # noqa: BLE001
                last_exc = exc
                if attempt < retries:
                    time.sleep(5 * attempt)
                    continue
                raise
        raise RuntimeError(f"detect-questions-pdf failed after {retries} attempts: {last_exc}")

    def detect_lectures(
        self,
        pdf_path: Path,
        course_name: str,
        *,
        poll_interval_s: float = 5.0,
        max_wait_s: float = 660.0,
        retries: int = 2,
    ) -> dict[str, Any]:
        start_url = f"{self.base_url}/v1/notes/detect-lectures/start"
        last_exc: Exception | None = None
        for attempt in range(1, retries + 1):
            try:
                with pdf_path.open("rb") as fh:
                    files = {"file": (pdf_path.name, fh, "application/pdf")}
                    r = self.session.post(
                        start_url,
                        headers=self._headers(),
                        data={"course_name": course_name},
                        files=files,
                        timeout=120,
                    )
                r.raise_for_status()
                job = r.json()
                job_id = job["job_id"]
                poll_url = f"{self.base_url}/v1/notes/detect-lectures/{job_id}"
                deadline = time.monotonic() + max_wait_s
                while time.monotonic() < deadline:
                    time.sleep(poll_interval_s)
                    pr = self.session.get(poll_url, headers=self._headers(), timeout=30)
                    pr.raise_for_status()
                    state = pr.json()
                    status = state.get("status")
                    if status == "done":
                        return state["result"]
                    if status == "error":
                        raise RuntimeError(f"detect-lectures job failed: {state.get('error')}")
                raise TimeoutError(f"detect-lectures job {job_id} timed out after {max_wait_s}s")
            except Exception as exc:  # noqa: BLE001
                last_exc = exc
                if attempt < retries:
                    time.sleep(10 * attempt)
                    continue
                raise
        raise RuntimeError(f"detect-lectures failed: {last_exc}")


def load_droplet_client(library_root: Path) -> DropletClient:
    """Silently load droplet URL and bearer token into memory without logging either."""
    for rel in ("AI(1)/server-config.json", "AI/server-config.json"):
        cfg_path = library_root / rel
        if cfg_path.exists():
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            base_url = str(cfg.get("baseURL") or cfg.get("url") or "").rstrip("/")
            token = str(cfg.get("token") or cfg.get("bearerToken") or "")
            if base_url and token:
                return DropletClient(base_url=base_url, token=token)
    raise FileNotFoundError(
        "Could not locate server-config.json under AI(1)/ or AI/ in the MathsMaster library."
    )


@dataclass
class ImportPlanItem:
    source_path: Path
    rel_source: str
    sha256: str
    course: str
    stage: str  # "A", "B", "C", "D"
    doc_kind: str  # "lectureNotes", "exampleSheet", "courseDocument"
    role: str | None  # None for lectureNotes/exampleSheet; else SupoDocumentRole rawValue
    marked_stage: str | None  # "markedAndCorrected" | "unmarkedSubmission" | None
    supo_key: str | None
    supo_title: str | None
    sheet_number: int | None
    dest_rel_in_course: str  # e.g. "Example sheets/Supo docs/Analysis ES1 Marked.pdf"
    action: str = "IMPORT"  # "IMPORT" | "SKIP_EXISTING" | "SKIP_DUPLICATE"
    reason: str = ""


def classify_source_file(source_root: Path, pdf_path: Path, digest: str) -> ImportPlanItem:
    rel = pdf_path.relative_to(source_root).as_posix()
    parts = pdf_path.relative_to(source_root).parts
    fname = pdf_path.name
    lower = strip_extension(fname).lower()

    # Special top-level / misfiled-folder rules from §2.2
    if rel == "lina1 g_ES2.pdf":
        return ImportPlanItem(
            source_path=pdf_path,
            rel_source=rel,
            sha256=digest,
            course="Linear Algebra",
            stage="C",
            doc_kind="courseDocument",
            role="markedWork",
            marked_stage="unmarkedSubmission",
            supo_key="es2",
            supo_title="Example Sheet 2",
            sheet_number=2,
            dest_rel_in_course="Example sheets/Supo docs/Linear Algebra ES2 Submission.pdf",
        )

    if rel == "Lent 2026/Probability Revision Supo Marked.pdf":
        return ImportPlanItem(
            source_path=pdf_path,
            rel_source=rel,
            sha256=digest,
            course="Probability",
            stage="C",
            doc_kind="courseDocument",
            role="markedWork",
            marked_stage="markedAndCorrected",
            supo_key="revision",
            supo_title="Revision Supo",
            sheet_number=90,
            dest_rel_in_course="Example sheets/Supo docs/Probability Revision Supo Marked.pdf",
        )

    if rel == "Michaelmas 2025/ES0.pdf":
        return ImportPlanItem(
            source_path=pdf_path,
            rel_source=rel,
            sha256=digest,
            course="Groups",
            stage="B",
            doc_kind="exampleSheet",
            role=None,
            marked_stage=None,
            supo_key="es0",
            supo_title="Example Sheet 0",
            sheet_number=0,
            dest_rel_in_course="Example sheets/Groups ES0.pdf",
        )

    if rel == "Michaelmas 2025/ES0 Marked.pdf":
        return ImportPlanItem(
            source_path=pdf_path,
            rel_source=rel,
            sha256=digest,
            course="Groups",
            stage="C",
            doc_kind="courseDocument",
            role="markedWork",
            marked_stage="markedAndCorrected",
            supo_key="es0",
            supo_title="Example Sheet 0",
            sheet_number=0,
            dest_rel_in_course="Example sheets/Supo docs/Groups ES0 Marked.pdf",
        )

    if rel == "Michaelmas 2025/ES0 Supo Notes.pdf":
        return ImportPlanItem(
            source_path=pdf_path,
            rel_source=rel,
            sha256=digest,
            course="Groups",
            stage="D",
            doc_kind="courseDocument",
            role="supoNotes",
            marked_stage=None,
            supo_key="es0",
            supo_title="Example Sheet 0",
            sheet_number=0,
            dest_rel_in_course="Example sheets/Supo docs/Groups ES0 Supo Notes.pdf",
        )

    if len(parts) < 3 or parts[1] not in FOLDER_TO_COURSE:
        raise ValueError(f"Unmapped source PDF path: {rel}")

    course = FOLDER_TO_COURSE[parts[1]]
    key_info = infer_supo_key(fname)
    supo_key = key_info[0] if key_info else None
    supo_title = key_info[1] if key_info else None
    sheet_num = key_info[2] if key_info else None

    if "practice integrals" in lower or (key_info is None and not lower.endswith(" notes")):
        return ImportPlanItem(
            source_path=pdf_path,
            rel_source=rel,
            sha256=digest,
            course=course,
            stage="D",
            doc_kind="courseDocument",
            role="courseHandout",
            marked_stage=None,
            supo_key=None,
            supo_title=None,
            sheet_number=None,
            dest_rel_in_course=f"Other documents/{fname}",
        )

    if key_info is None and lower.endswith(" notes"):
        return ImportPlanItem(
            source_path=pdf_path,
            rel_source=rel,
            sha256=digest,
            course=course,
            stage="A",
            doc_kind="lectureNotes",
            role=None,
            marked_stage=None,
            supo_key=None,
            supo_title=None,
            sheet_number=None,
            dest_rel_in_course=f"Lecture notes/{fname}",
        )

    if "unmarked" in lower or "submission" in lower:
        return ImportPlanItem(
            source_path=pdf_path,
            rel_source=rel,
            sha256=digest,
            course=course,
            stage="C",
            doc_kind="courseDocument",
            role="markedWork",
            marked_stage="unmarkedSubmission",
            supo_key=supo_key,
            supo_title=supo_title,
            sheet_number=sheet_num,
            dest_rel_in_course=f"Example sheets/Supo docs/{fname}",
        )

    if "marked" in lower:
        return ImportPlanItem(
            source_path=pdf_path,
            rel_source=rel,
            sha256=digest,
            course=course,
            stage="C",
            doc_kind="courseDocument",
            role="markedWork",
            marked_stage="markedAndCorrected",
            supo_key=supo_key,
            supo_title=supo_title,
            sheet_number=sheet_num,
            dest_rel_in_course=f"Example sheets/Supo docs/{fname}",
        )

    if "supo notes" in lower or ("revision" in lower and "notes" in lower):
        return ImportPlanItem(
            source_path=pdf_path,
            rel_source=rel,
            sha256=digest,
            course=course,
            stage="D",
            doc_kind="courseDocument",
            role="supoNotes",
            marked_stage=None,
            supo_key=supo_key,
            supo_title=supo_title,
            sheet_number=sheet_num,
            dest_rel_in_course=f"Example sheets/Supo docs/{fname}",
        )

    if "ashton notes" in lower:
        return ImportPlanItem(
            source_path=pdf_path,
            rel_source=rel,
            sha256=digest,
            course=course,
            stage="D",
            doc_kind="courseDocument",
            role="sheetAttachment",
            marked_stage=None,
            supo_key=supo_key,
            supo_title=supo_title,
            sheet_number=sheet_num,
            dest_rel_in_course=f"Example sheets/Supo docs/{fname}",
        )

    return ImportPlanItem(
        source_path=pdf_path,
        rel_source=rel,
        sha256=digest,
        course=course,
        stage="B",
        doc_kind="exampleSheet",
        role=None,
        marked_stage=None,
        supo_key=supo_key,
        supo_title=supo_title,
        sheet_number=sheet_num,
        dest_rel_in_course=f"Example sheets/{fname}",
    )


def build_plan(source_root: Path, env: LibraryEnv) -> tuple[list[ImportPlanItem], list[str]]:
    pdfs = sorted(source_root.rglob("*.pdf"))
    items: list[ImportPlanItem] = []
    warnings: list[str] = []

    for p in pdfs:
        digest = sha256_file(p)
        items.append(classify_source_file(source_root, p, digest))

    # Index existing PDFs in each target course by relative path and SHA-256
    existing_hashes_by_course: dict[str, dict[str, str]] = {}
    for cname in TARGET_COURSES:
        cdir = env.courses_dir / cname
        hmap: dict[str, str] = {}
        if cdir.is_dir():
            for ep in cdir.rglob("*.pdf"):
                hmap[sha256_file(ep)] = ep.relative_to(cdir).as_posix()
        existing_hashes_by_course[cname] = hmap

    # Detect exact SHA-256 duplicates within the same course (prefer deeper path)
    by_course_sha: dict[tuple[str, str], list[ImportPlanItem]] = {}
    for item in items:
        by_course_sha.setdefault((item.course, item.sha256), []).append(item)

    for (_course, _sha), group in by_course_sha.items():
        if len(group) > 1:
            group_sorted = sorted(group, key=lambda x: (-len(Path(x.rel_source).parts), x.rel_source))
            keeper = group_sorted[0]
            for dup in group_sorted[1:]:
                dup.action = "SKIP_DUPLICATE"
                dup.reason = f"SHA-256 duplicate of {keeper.rel_source}"

    # Detect cross-course misfiled duplicates (e.g., Groups ES3.pdf == N+S ES3.pdf)
    by_sha: dict[str, list[ImportPlanItem]] = {}
    for item in items:
        if item.action == "SKIP_DUPLICATE":
            continue
        by_sha.setdefault(item.sha256, []).append(item)
    for sha, group in by_sha.items():
        if len(group) > 1:
            paths = ", ".join(g.rel_source for g in group)
            warnings.append(f"Cross-course identical PDF ({sha[:12]}): {paths}")

    # Mark SKIP_EXISTING when destination path or same-course SHA-256 already exists
    for item in items:
        if item.action == "SKIP_DUPLICATE":
            continue
        dest_pdf = env.courses_dir / item.course / item.dest_rel_in_course
        if dest_pdf.exists():
            item.action = "SKIP_EXISTING"
            item.reason = f"Destination exists: {item.dest_rel_in_course}"
            continue
        existing_rel = existing_hashes_by_course.get(item.course, {}).get(item.sha256)
        if existing_rel:
            item.action = "SKIP_EXISTING"
            item.reason = f"Same SHA-256 already at {existing_rel}"

    # Verify zero overwrites among planned IMPORTs
    seen_dests: set[tuple[str, str]] = set()
    for item in items:
        if item.action != "IMPORT":
            continue
        key = (item.course, item.dest_rel_in_course)
        if key in seen_dests:
            raise RuntimeError(f"Duplicate planned destination: {key}")
        seen_dests.add(key)

    return items, warnings


def create_pre_import_backup(env: LibraryEnv, backup_base: Path) -> Path:
    ts = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    bdir = backup_base / f"pre-ia-import-{ts}"
    bdir.mkdir(parents=True, exist_ok=False)

    skipped_evicted: list[str] = []

    for top_file in ("library(1).json", "library.json", "devices(1).json", "schedule.json"):
        src = env.library_root / top_file
        if src.exists():
            try:
                shutil.copy2(src, bdir / top_file)
            except OSError as exc:
                skipped_evicted.append(f"{top_file}: {exc}")

    # Back up the live courses directory (e.g. Courses(1)/), avoiding stale evicted orphan folders.
    croot = env.courses_dir
    if croot.is_dir():
        for pat in ("course.json", "lectures.json", "cards.json", "document.json"):
            for fp in croot.rglob(pat):
                rel = fp.relative_to(env.library_root)
                dst = bdir / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                try:
                    shutil.copy2(fp, dst)
                except OSError as exc:
                    skipped_evicted.append(f"{rel.as_posix()}: {exc}")

    inventory: dict[str, dict[str, Any]] = {}
    for ext in ("*.pdf", "*.drawing"):
        for fp in sorted(env.courses_dir.rglob(ext)):
            rel = fp.relative_to(env.courses_dir).as_posix()
            st = fp.stat()
            try:
                digest = sha256_file(fp)
            except OSError as exc:
                digest = f"UNREADABLE:{exc.errno}"
                skipped_evicted.append(f"{env.courses_dir.name}/{rel}: {exc}")
            inventory[rel] = {
                "sha256": digest,
                "size": st.st_size,
                "mtime": st.st_mtime,
            }
    atomic_write_json(
        bdir / "sha256-inventory.json",
        {"files": inventory, "skipped_evicted": skipped_evicted},
    )
    return bdir


def clean_question_label(raw_label: str | None, number: int) -> str | None:
    if not raw_label:
        return None
    raw = raw_label.strip()
    if not raw:
        return None
    stripped = raw.strip(".)").strip()
    if not stripped:
        return None
    if stripped == str(number) or stripped.lower() == f"q{number}":
        return None
    return stripped


def build_sheet_info_from_ai(
    doc_key: str,
    page_sizes: list[tuple[float, float]],
    ai_questions: list[dict[str, Any]] | None,
) -> dict[str, Any]:
    page_bands = [
        {
            "width": w,
            "height": h,
            "left": 0.0,
            "right": w,
            "top": 0.0,
            "bottom": h,
        }
        for (w, h) in page_sizes
    ]

    if not ai_questions:
        return {
            "questions": [],
            "printPages": [],
            "layout": {
                "pages": page_bands,
                "bands": [],
                "starts": [],
                "edited": False,
            },
        }

    bands: list[dict[str, Any]] = []
    questions: list[dict[str, Any]] = []
    starts: list[dict[str, Any]] = []

    for q in sorted(ai_questions, key=lambda x: int(x.get("number", 0))):
        num = int(q["number"])
        valid_regions: list[dict[str, Any]] = []
        for r in q.get("regions", []):
            pidx = int(r["page"])
            if not (0 <= pidx < len(page_sizes)):
                continue
            pw, ph = page_sizes[pidx]
            x = max(0.0, min(pw - 4.0, float(r["x"])))
            y = max(0.0, min(ph - 4.0, float(r["y"])))
            w = max(4.0, min(pw - x, float(r["width"])))
            h = max(4.0, min(ph - y, float(r["height"])))
            valid_regions.append(
                {
                    "page": pidx,
                    "rect": {
                        "x": round(x, 1),
                        "y": round(y, 1),
                        "width": round(w, 1),
                        "height": round(h, 1),
                    },
                }
            )
        if not valid_regions:
            continue
        valid_regions.sort(key=lambda r: (r["page"], r["rect"]["y"]))
        label = clean_question_label(q.get("label"), num)

        band: dict[str, Any] = {
            "id": det_uuid(f"{doc_key}:band:{num}"),
            "number": num,
            "regions": valid_regions,
        }
        q_obj: dict[str, Any] = {
            "number": num,
            "status": "notStarted",
            "regions": valid_regions,
        }
        if label is not None:
            band["label"] = label
            q_obj["label"] = label

        bands.append(band)
        questions.append(q_obj)
        starts.append(
            {
                "number": num,
                "page": valid_regions[0]["page"],
                "y": valid_regions[0]["rect"]["y"],
            }
        )

    return {
        "questions": questions,
        "printPages": [],
        "layout": {
            "pages": page_bands,
            "bands": bands,
            "starts": starts,
            "edited": False,
            "source": "ai",
        },
    }


def page_question_map(sheet_info: dict[str, Any], num_pages: int) -> dict[int, int]:
    """Tag each PDF page index with the first question starting on (or active on) that page."""
    bands = sheet_info.get("layout", {}).get("bands", [])
    if not bands:
        return {}
    first_start_on_page: dict[int, tuple[float, int]] = {}
    any_region_on_page: dict[int, tuple[float, int]] = {}
    for band in bands:
        qnum = int(band["number"])
        regs = band.get("regions", [])
        if not regs:
            continue
        first_reg = regs[0]
        fp = int(first_reg["page"])
        fy = float(first_reg["rect"]["y"])
        if fp not in first_start_on_page or fy < first_start_on_page[fp][0]:
            first_start_on_page[fp] = (fy, qnum)
        for reg in regs:
            rp = int(reg["page"])
            ry = float(reg["rect"]["y"])
            if rp not in any_region_on_page or ry < any_region_on_page[rp][0]:
                any_region_on_page[rp] = (ry, qnum)

    result: dict[int, int] = {}
    active_q: int | None = None
    for i in range(num_pages):
        if i in first_start_on_page:
            active_q = first_start_on_page[i][1]
            result[i] = active_q
        elif i in any_region_on_page:
            active_q = any_region_on_page[i][1]
            result[i] = active_q
        elif active_q is not None:
            result[i] = active_q
    return result


def build_pdf_pages(
    doc_key: str,
    canonical_pdf_path: str,
    page_sizes: list[tuple[float, float]],
    page_questions: dict[int, int] | None = None,
) -> list[dict[str, Any]]:
    pages: list[dict[str, Any]] = []
    for i, (w, h) in enumerate(page_sizes):
        p: dict[str, Any] = {
            "id": det_uuid(f"{doc_key}:page:{i}"),
            "size": {"width": w, "height": h},
            "background": {
                "pdf": {
                    "path": canonical_pdf_path,
                    "pageIndex": i,
                }
            },
        }
        if page_questions and i in page_questions:
            p["question"] = page_questions[i]
        pages.append(p)
    return pages


def build_lectures_json(
    course_id: str,
    pdf_filename: str,
    detect_result: dict[str, Any] | None,
) -> dict[str, Any]:
    sections: list[dict[str, Any]] = []
    if detect_result and isinstance(detect_result.get("lectures"), list):
        for lec in detect_result["lectures"]:
            num = int(lec["number"])
            sec: dict[str, Any] = {
                "id": det_uuid(f"mm-ia-lecture:{course_id}:{pdf_filename}:{num}"),
                "number": num,
                "title": str(lec.get("title") or f"Lecture {num}"),
                "startPage": max(1, int(lec["start_page"])),
                "endPage": max(1, int(lec["end_page"])),
                "startY": round(float(lec.get("start_y", 0.0)), 3),
            }
            end_y = float(lec.get("end_y", 1.0))
            if end_y < 0.999:
                sec["endY"] = round(end_y, 3)
            sections.append(sec)

    return {
        "schemaVersion": 1,
        "mainNotes": {
            "kind": "pdf",
            "fileName": pdf_filename,
        },
        "sections": sections,
    }


def collect_sheet_lookup(env: LibraryEnv) -> dict[tuple[str, str], tuple[str, list[dict[str, Any]]]]:
    """Build `(courseName, supoKey) -> (sheetUUID, expectedQuestions)` across all `.sheet` manifests."""
    lookup: dict[tuple[str, str], tuple[str, list[dict[str, Any]]]] = {}
    for cname in TARGET_COURSES:
        es_dir = env.courses_dir / cname / "Example sheets"
        if not es_dir.is_dir():
            continue
        for sdir in sorted(es_dir.glob("*.sheet")):
            doc_path = sdir / "document.json"
            if not doc_path.exists():
                continue
            doc = json.loads(doc_path.read_text(encoding="utf-8"))
            source_pdf = doc.get("sourcePDF") or sdir.stem
            key_info = infer_supo_key(source_pdf) or infer_supo_key(doc.get("title") or "")
            if not key_info:
                continue
            supo_key = key_info[0]
            sheet_id = str(doc["id"])
            expected: list[dict[str, Any]] = []
            for q in doc.get("sheet", {}).get("questions", []):
                entry: dict[str, Any] = {"number": int(q["number"])}
                if q.get("label"):
                    entry["label"] = q["label"]
                expected.append(entry)
            lookup[(cname, supo_key)] = (sheet_id, expected)
    return lookup


def print_plan_summary(items: list[ImportPlanItem], warnings: list[str]) -> None:
    counts = {"IMPORT": 0, "SKIP_EXISTING": 0, "SKIP_DUPLICATE": 0}
    by_stage: dict[str, int] = {"A": 0, "B": 0, "C": 0, "D": 0}
    for it in items:
        counts[it.action] = counts.get(it.action, 0) + 1
        if it.action == "IMPORT":
            by_stage[it.stage] = by_stage.get(it.stage, 0) + 1

    print(
        f"Plan total: {len(items)} PDFs | "
        f"IMPORT={counts['IMPORT']} (A={by_stage['A']}, B={by_stage['B']}, C={by_stage['C']}, D={by_stage['D']}) | "
        f"SKIP_EXISTING={counts['SKIP_EXISTING']} | SKIP_DUPLICATE={counts['SKIP_DUPLICATE']} | OVERWRITES=0"
    )
    if warnings:
        print("Warnings:")
        for w in warnings:
            print(f"  [WARN] {w}")
    print("-" * 110)
    for idx, it in enumerate(items, 1):
        role_str = it.role or it.doc_kind
        extra = f" ({it.marked_stage})" if it.marked_stage else ""
        key_str = it.supo_key or "-"
        print(
            f"{idx:3d}. [{it.action:14s}] [Stg {it.stage}] {it.course:24s} | {key_str:8s} | "
            f"{role_str}{extra:20s} | {it.rel_source} -> {it.dest_rel_in_course}"
        )


def run_stage_a(
    items: list[ImportPlanItem],
    env: LibraryEnv,
    client: DropletClient | None,
    *,
    skip_ai: bool,
) -> dict[str, Any]:
    stage_a_items = [it for it in items if it.action == "IMPORT" and it.stage == "A"]
    report: dict[str, Any] = {"imported_notes": [], "lectures_detected": {}}
    now = utc_now_iso()

    for it in stage_a_items:
        course_id = env.course_ids[it.course]
        dest_pdf = env.courses_dir / it.course / it.dest_rel_in_course
        canonical_pdf = f"Courses/{it.course}/{it.dest_rel_in_course}"
        doc_key = f"mm-ia-import:{course_id}:{canonical_pdf}"
        sidecar_doc = dest_pdf.parent / f"{dest_pdf.name}.ink" / "document.json"

        page_sizes = read_pdf_page_sizes(it.source_path)
        pages = build_pdf_pages(doc_key, canonical_pdf, page_sizes)
        manifest = {
            "schemaVersion": 1,
            "id": det_uuid(doc_key),
            "kind": "lectureNotes",
            "title": strip_extension(dest_pdf.name),
            "sourcePDF": dest_pdf.name,
            "pages": pages,
            "bookmarks": [],
            "tags": [],
            "createdAt": now,
            "updatedAt": now,
        }
        atomic_write_json(sidecar_doc, manifest)
        copy_pdf_safe(it.source_path, dest_pdf)
        report["imported_notes"].append(
            {"course": it.course, "file": dest_pdf.name, "pages": len(page_sizes)}
        )
        print(f"[Stage A] Imported {it.course}: {dest_pdf.name} ({len(page_sizes)}p)", flush=True)

        lectures_path = env.courses_dir / it.course / "lectures.json"
        if not lectures_path.exists():
            detect_res = None
            if client and not skip_ai:
                print(f"[Stage A] Running AI lecture detection on {it.course}...", flush=True)
                try:
                    detect_res = client.detect_lectures(dest_pdf, it.course)
                except Exception as exc:  # noqa: BLE001
                    print(f"[Stage A] WARN: lecture detection failed for {it.course}: {exc}", flush=True)
            lec_json = build_lectures_json(course_id, dest_pdf.name, detect_res)
            atomic_write_json(lectures_path, lec_json)
            n_lecs = len(lec_json["sections"])
            report["lectures_detected"][it.course] = n_lecs
            print(f"[Stage A] Wrote lectures.json for {it.course}: {n_lecs} lectures", flush=True)

    # Also detect lectures for Groups & Numbers and Sets if lectures.json is absent
    for cname in LECTURE_DETECT_EXISTING_COURSES:
        lectures_path = env.courses_dir / cname / "lectures.json"
        if lectures_path.exists():
            continue
        notes_dir = env.courses_dir / cname / "Lecture notes"
        pdfs = sorted(notes_dir.glob("*.pdf"))
        if not pdfs:
            continue
        pdf_path = pdfs[0]
        course_id = env.course_ids[cname]
        detect_res = None
        if client and not skip_ai:
            print(f"[Stage A] Running AI lecture detection on existing {cname} ({pdf_path.name})...", flush=True)
            try:
                detect_res = client.detect_lectures(pdf_path, cname)
            except Exception as exc:  # noqa: BLE001
                print(f"[Stage A] WARN: lecture detection failed for {cname}: {exc}", flush=True)
        lec_json = build_lectures_json(course_id, pdf_path.name, detect_res)
        atomic_write_json(lectures_path, lec_json)
        n_lecs = len(lec_json["sections"])
        report["lectures_detected"][cname] = n_lecs
        print(f"[Stage A] Wrote lectures.json for {cname}: {n_lecs} lectures", flush=True)

    return report


def _process_stage_b_item(
    it: ImportPlanItem,
    env: LibraryEnv,
    client: DropletClient | None,
    skip_ai: bool,
) -> dict[str, Any]:
    now = utc_now_iso()
    course_id = env.course_ids[it.course]
    dest_pdf = env.courses_dir / it.course / it.dest_rel_in_course
    canonical_pdf = f"Courses/{it.course}/{it.dest_rel_in_course}"
    doc_key = f"mm-ia-import:{course_id}:{canonical_pdf}"
    sheet_doc = dest_pdf.parent / f"{strip_extension(dest_pdf.name)}.sheet" / "document.json"

    page_sizes = read_pdf_page_sizes(it.source_path)

    ai_questions = None
    ai_error = None
    if client and not skip_ai:
        try:
            resp = client.detect_questions_pdf(it.source_path, dest_pdf.name, mode="printed_sheet")
            ai_questions = resp.get("questions", [])
        except Exception as exc:  # noqa: BLE001
            ai_error = str(exc)

    sheet_info = build_sheet_info_from_ai(doc_key, page_sizes, ai_questions)
    manifest = {
        "schemaVersion": 1,
        "id": det_uuid(doc_key),
        "kind": "exampleSheet",
        "title": strip_extension(dest_pdf.name),
        "sourcePDF": dest_pdf.name,
        "pages": [],
        "bookmarks": [],
        "tags": [],
        "sheet": sheet_info,
        "createdAt": now,
        "updatedAt": now,
    }
    atomic_write_json(sheet_doc, manifest)
    copy_pdf_safe(it.source_path, dest_pdf)
    q_count = len(sheet_info["questions"])
    status_note = f" (AI fallback: {ai_error})" if ai_error else ""
    print(f"[Stage B] {it.course:24s} | {dest_pdf.name:28s} | {len(page_sizes)}p | {q_count} Qs{status_note}", flush=True)
    return {
        "course": it.course,
        "file": dest_pdf.name,
        "pages": len(page_sizes),
        "questions": q_count,
        "ai_error": ai_error,
    }


def run_stage_b(
    items: list[ImportPlanItem],
    env: LibraryEnv,
    client: DropletClient | None,
    *,
    workers: int,
    skip_ai: bool,
) -> list[dict[str, Any]]:
    stage_b_items = [it for it in items if it.action == "IMPORT" and it.stage == "B"]
    results: list[dict[str, Any]] = []
    if not stage_b_items:
        return results
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
        futs = [pool.submit(_process_stage_b_item, it, env, client, skip_ai) for it in stage_b_items]
        for fut in concurrent.futures.as_completed(futs):
            results.append(fut.result())
    results.sort(key=lambda r: (r["course"], r["file"]))
    return results


def _process_stage_c_item(
    it: ImportPlanItem,
    env: LibraryEnv,
    client: DropletClient | None,
    sheet_lookup: dict[tuple[str, str], tuple[str, list[dict[str, Any]]]],
    skip_ai: bool,
) -> dict[str, Any]:
    now = utc_now_iso()
    course_id = env.course_ids[it.course]
    dest_pdf = env.courses_dir / it.course / it.dest_rel_in_course
    canonical_pdf = f"Courses/{it.course}/{it.dest_rel_in_course}"
    doc_key = f"mm-ia-import:{course_id}:{canonical_pdf}"
    sidecar_doc = dest_pdf.parent / f"{dest_pdf.name}.ink" / "document.json"

    page_sizes = read_pdf_page_sizes(it.source_path)

    parent_sheet_id: str | None = None
    expected_questions: list[dict[str, Any]] | None = None
    if it.supo_key and (it.course, it.supo_key) in sheet_lookup:
        parent_sheet_id, expected_questions = sheet_lookup[(it.course, it.supo_key)]

    ai_questions = None
    ai_error = None
    if client and not skip_ai:
        try:
            resp = client.detect_questions_pdf(
                it.source_path,
                dest_pdf.name,
                mode="handwritten_script",
                expected_questions=expected_questions,
            )
            ai_questions = resp.get("questions", [])
        except Exception as exc:  # noqa: BLE001
            ai_error = str(exc)

    sheet_info = build_sheet_info_from_ai(doc_key, page_sizes, ai_questions)
    p_qmap = page_question_map(sheet_info, len(page_sizes))
    pages = build_pdf_pages(doc_key, canonical_pdf, page_sizes, page_questions=p_qmap)

    supo_meta: dict[str, Any] = {
        "role": it.role,
        "markedStage": it.marked_stage,
    }
    if parent_sheet_id:
        supo_meta["parentSheetID"] = parent_sheet_id
    if it.supo_key:
        supo_meta["supoKey"] = it.supo_key
    if it.supo_title:
        supo_meta["supoTitle"] = it.supo_title
    if it.sheet_number is not None:
        supo_meta["sheetNumber"] = it.sheet_number

    manifest = {
        "schemaVersion": 1,
        "id": det_uuid(doc_key),
        "kind": "courseDocument",
        "title": strip_extension(dest_pdf.name),
        "sourcePDF": dest_pdf.name,
        "pages": pages,
        "bookmarks": [],
        "tags": [],
        "sheet": sheet_info,
        "supoMeta": supo_meta,
        "createdAt": now,
        "updatedAt": now,
    }
    atomic_write_json(sidecar_doc, manifest)
    copy_pdf_safe(it.source_path, dest_pdf)
    q_count = len(sheet_info["questions"])
    status_note = f" (AI fallback: {ai_error})" if ai_error else ""
    print(
        f"[Stage C] {it.course:24s} | {dest_pdf.name:36s} | {len(page_sizes):2d}p | "
        f"{q_count:2d} Qs | linked={bool(parent_sheet_id)}{status_note}",
        flush=True,
    )
    return {
        "course": it.course,
        "file": dest_pdf.name,
        "pages": len(page_sizes),
        "questions": q_count,
        "linked": bool(parent_sheet_id),
        "stage": it.marked_stage,
        "ai_error": ai_error,
    }


def run_stage_c(
    items: list[ImportPlanItem],
    env: LibraryEnv,
    client: DropletClient | None,
    sheet_lookup: dict[tuple[str, str], tuple[str, list[dict[str, Any]]]],
    *,
    workers: int,
    skip_ai: bool,
) -> list[dict[str, Any]]:
    stage_c_items = [it for it in items if it.action == "IMPORT" and it.stage == "C"]
    results: list[dict[str, Any]] = []
    if not stage_c_items:
        return results
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
        futs = [
            pool.submit(_process_stage_c_item, it, env, client, sheet_lookup, skip_ai)
            for it in stage_c_items
        ]
        for fut in concurrent.futures.as_completed(futs):
            results.append(fut.result())
    results.sort(key=lambda r: (r["course"], r["file"]))
    return results


def run_stage_d(
    items: list[ImportPlanItem],
    env: LibraryEnv,
    sheet_lookup: dict[tuple[str, str], tuple[str, list[dict[str, Any]]]],
) -> list[dict[str, Any]]:
    stage_d_items = [it for it in items if it.action == "IMPORT" and it.stage == "D"]
    results: list[dict[str, Any]] = []
    now = utc_now_iso()

    for it in stage_d_items:
        course_id = env.course_ids[it.course]
        dest_pdf = env.courses_dir / it.course / it.dest_rel_in_course
        canonical_pdf = f"Courses/{it.course}/{it.dest_rel_in_course}"
        doc_key = f"mm-ia-import:{course_id}:{canonical_pdf}"
        sidecar_doc = dest_pdf.parent / f"{dest_pdf.name}.ink" / "document.json"

        page_sizes = read_pdf_page_sizes(it.source_path)
        pages = build_pdf_pages(doc_key, canonical_pdf, page_sizes)

        supo_meta: dict[str, Any] = {"role": it.role}
        parent_sheet_id: str | None = None
        if it.role in ("supoNotes", "sheetAttachment"):
            if it.supo_key and (it.course, it.supo_key) in sheet_lookup:
                parent_sheet_id = sheet_lookup[(it.course, it.supo_key)][0]
                supo_meta["parentSheetID"] = parent_sheet_id
            if it.supo_key:
                supo_meta["supoKey"] = it.supo_key
            if it.supo_title:
                supo_meta["supoTitle"] = it.supo_title
            if it.sheet_number is not None:
                supo_meta["sheetNumber"] = it.sheet_number

        manifest = {
            "schemaVersion": 1,
            "id": det_uuid(doc_key),
            "kind": "courseDocument",
            "title": strip_extension(dest_pdf.name),
            "sourcePDF": dest_pdf.name,
            "pages": pages,
            "bookmarks": [],
            "tags": [],
            "supoMeta": supo_meta,
            "createdAt": now,
            "updatedAt": now,
        }
        atomic_write_json(sidecar_doc, manifest)
        copy_pdf_safe(it.source_path, dest_pdf)
        max_dim = max(max(w, h) for (w, h) in page_sizes) if page_sizes else 0.0
        print(
            f"[Stage D] {it.course:24s} | {dest_pdf.name:36s} | {len(page_sizes):2d}p | "
            f"role={it.role:15s} | linked={bool(parent_sheet_id)} | maxPt={max_dim:.1f}",
            flush=True,
        )
        results.append(
            {
                "course": it.course,
                "file": dest_pdf.name,
                "pages": len(page_sizes),
                "role": it.role,
                "linked": bool(parent_sheet_id),
            }
        )

    return results


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Safe, idempotent Cambridge Maths -> MathsMaster importer.")
    p.add_argument("--source", type=Path, default=DEFAULT_SOURCE, help="Source Cambridge Maths folder")
    p.add_argument("--library-root", type=Path, default=DEFAULT_LIBRARY_ROOT, help="MathsMaster iCloud root")
    p.add_argument(
        "--expected-library-id",
        default=DEFAULT_EXPECTED_LIBRARY_ID,
        help="Expected libraryID in library(1).json (pass empty string to skip check)",
    )
    p.add_argument("--backup-dir", type=Path, default=DEFAULT_BACKUP_BASE, help="Directory for pre-import snapshots")
    p.add_argument("--workers", type=int, default=2, help="Max concurrent AI requests (default: 2)")
    p.add_argument("--skip-ai", action="store_true", help="Import & package without calling AI endpoints")
    p.add_argument("--only-stage", choices=["A", "B", "C", "D"], default=None, help="Run only one stage")
    mode = p.add_mutually_exclusive_group(required=True)
    mode.add_argument("--dry-run", action="store_true", help="Print full import plan without writing any files")
    mode.add_argument("--apply", action="store_true", help="Create backup snapshot and execute import")
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if not args.source.is_dir():
        print(f"ERROR: source directory not found: {args.source}", file=sys.stderr)
        return 1

    env = resolve_library_env(args.library_root, args.expected_library_id or None)
    print(
        f"Resolved live library: {env.manifest_path.name} (libraryID={env.library_id}) "
        f"-> target disk dir: {env.courses_dir.name}/ (canonical JSON prefix: Courses/)"
    )

    items, warnings = build_plan(args.source, env)
    print_plan_summary(items, warnings)

    if args.dry_run:
        print("Dry-run complete. Zero files modified.")
        return 0

    client: DropletClient | None = None
    if not args.skip_ai:
        client = load_droplet_client(env.library_root)
        if not client.check_health():
            print("ERROR: Droplet /v1/health did not return ok=true", file=sys.stderr)
            return 1
        print("Droplet health check OK (credentials kept in memory only).", flush=True)

    backup_path = create_pre_import_backup(env, args.backup_dir)
    print(f"Pre-import backup snapshot saved to: {backup_path}", flush=True)

    stages = [args.only_stage] if args.only_stage else ["A", "B", "C", "D"]
    summary: dict[str, Any] = {"backup": str(backup_path)}

    if "A" in stages:
        summary["stage_a"] = run_stage_a(items, env, client, skip_ai=args.skip_ai)

    if "B" in stages:
        summary["stage_b"] = run_stage_b(items, env, client, workers=args.workers, skip_ai=args.skip_ai)

    sheet_lookup = collect_sheet_lookup(env)
    print(f"Sheet lookup map ready: {len(sheet_lookup)} primary sheets indexed.", flush=True)

    if "C" in stages:
        summary["stage_c"] = run_stage_c(
            items, env, client, sheet_lookup, workers=args.workers, skip_ai=args.skip_ai
        )

    if "D" in stages:
        summary["stage_d"] = run_stage_d(items, env, sheet_lookup)

    summary_path = backup_path / "import-summary.json"
    atomic_write_json(summary_path, summary)
    print(f"Import complete. Full summary saved to: {summary_path}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
