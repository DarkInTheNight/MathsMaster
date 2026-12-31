"""Disposable SQLite3 FTS5 full-text index over the mirrored library (v0.17).

Indexes three sources from the VPS mirror:
  * flashcards (every non-deleted card in `Courses/*/cards.json`),
  * PDF pages (lecture notes / example sheets / past papers; per-page text, 0-based `pageIndex`),
  * the Tripos past-paper bank (`Past papers/tripos-bank.json`), preserving `mockLocked`.

The database lives under `<data>/cache/` and is never synced anywhere: delete it and the next search
rebuilds it. Updates are incremental: each source file is keyed by (mtime_ns, size), so an unchanged
PDF is never re-parsed.
"""

from __future__ import annotations

import html
import json
import logging
import re
import shutil
import sqlite3
import subprocess
import threading
import time
import unicodedata
import uuid
from pathlib import Path
from typing import Any, Iterable

log = logging.getLogger("mathsmaster.search")

LOCKED_YEAR_FROM = 2024
MAX_PAGE_CHARS = 20000
MAX_PDF_PAGES = 1500
CHECK_INTERVAL_S = 3.0
FILTERS = ("all", "cards", "notesAndSheets", "pastPapers")
STOPWORDS = frozenset(
    "a an and are as at be but by for from how i in into is it its me of on or that the their there "
    "this to was were what when where which with you your find problem question about around one "
    "where's that's some thing something remember remember's".split()
)

_HTML_TAG = re.compile(r"<[^>]*>")
_DELIMS = re.compile(r"\\[()\[\]]|\$+")
_LATEX_CMD = re.compile(r"\\([A-Za-z]+)")
_NON_WORD = re.compile(r"[^\w]+", re.UNICODE)
_SPACES = re.compile(r"\s+")
_YEAR_IN_NAME = re.compile(r"(?<!\d)(19|20)(\d{2})(?!\d)")


def normalize_text(raw: Any) -> str:
    """Strip HTML tags/entities and LaTeX delimiters/commands (`\\alpha` -> `alpha`), collapse space."""
    if not raw:
        return ""
    s = str(raw)
    s = _HTML_TAG.sub(" ", s)
    s = html.unescape(s)
    s = unicodedata.normalize("NFKC", s)
    s = _DELIMS.sub(" ", s)
    s = _LATEX_CMD.sub(lambda m: " " + m.group(1) + " ", s)
    s = s.replace("\\", " ")
    s = re.sub(r"[{}^_]", " ", s)
    return _SPACES.sub(" ", s).strip()


def tokenize(raw: Any) -> list[str]:
    """Lower-case search tokens (stop-words and 1-char tokens dropped, order kept, deduped)."""
    out: list[str] = []
    for tok in _NON_WORD.split(normalize_text(raw).lower()):
        if len(tok) < 2 or tok in STOPWORDS or tok in out:
            continue
        out.append(tok)
    return out


def _fts_quote(s: str) -> str:
    return '"' + s.replace('"', '""') + '"'


def build_match(terms: Iterable[str]) -> str:
    """OR together phrases (multi-word terms) and single tokens for an FTS5 MATCH expression."""
    parts: list[str] = []
    seen: set[str] = set()
    for term in terms:
        toks = _NON_WORD.split(normalize_text(term).lower())
        toks = [t for t in toks if t]
        if not toks:
            continue
        if len(toks) > 1:
            phrase = _fts_quote(" ".join(toks))
            if phrase not in seen:
                seen.add(phrase)
                parts.append(phrase)
        for t in toks:
            if len(t) < 2 or t in STOPWORDS:
                continue
            q = _fts_quote(t)
            if q not in seen:
                seen.add(q)
                parts.append(q)
    return " OR ".join(parts)


def _sig(path: Path) -> str:
    st = path.stat()
    return f"{st.st_mtime_ns}:{st.st_size}"


def _load_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def _extract_pdf_pages(path: Path) -> list[str]:
    """Per-page text. Never raises: unreadable / scanned PDFs give [] or empty strings."""
    try:
        from pypdf import PdfReader

        reader = PdfReader(str(path))
        pages: list[str] = []
        for i, page in enumerate(reader.pages):
            if i >= MAX_PDF_PAGES:
                break
            try:
                pages.append(page.extract_text() or "")
            except Exception:  # noqa: BLE001 — one bad page must not lose the rest
                pages.append("")
        return pages
    except Exception as exc:  # noqa: BLE001
        log.info("pypdf failed on %s (%s)", path.name, exc)
    exe = shutil.which("pdftotext")
    if exe:
        try:
            out = subprocess.run([exe, "-layout", str(path), "-"], capture_output=True, timeout=120, check=True)
            return out.stdout.decode("utf-8", "replace").split("\f")[:MAX_PDF_PAGES]
        except Exception as exc:  # noqa: BLE001
            log.info("pdftotext failed on %s (%s)", path.name, exc)
    return []


def year_locked(year: Any) -> bool:
    try:
        return int(year) >= LOCKED_YEAR_FROM
    except (TypeError, ValueError):
        return False


_DOC_KIND_BY_FOLDER = {
    "lecture notes": "lectureNotes",
    "example sheets": "exampleSheet",
    "supo docs": "courseDocument",
    "other documents": "courseDocument",
    "notebooks": "notebook",
    "past papers": "pastPaper",
}

_SCHEMA = """
CREATE TABLE IF NOT EXISTS sources(key TEXT PRIMARY KEY, sig TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS items(
    id INTEGER PRIMARY KEY,
    source TEXT NOT NULL,
    hit_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    course_id TEXT, course_name TEXT,
    document_id TEXT, document_kind TEXT,
    card_id TEXT, question_id TEXT,
    page_index INTEGER,
    title TEXT NOT NULL, subtitle TEXT NOT NULL,
    text TEXT NOT NULL,
    locked INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS items_source ON items(source);
CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(title, body, tokenize='unicode61 remove_diacritics 2');
"""


class SearchIndex:
    def __init__(self, mirror_dir: Path, db_path: Path):
        self.mirror = Path(mirror_dir)
        self.db_path = Path(db_path)
        self._lock = threading.RLock()
        self._last_check = 0.0

    # ------------------------------------------------------------------ plumbing
    def _connect(self) -> sqlite3.Connection:
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        conn = sqlite3.connect(str(self.db_path), timeout=30)
        conn.row_factory = sqlite3.Row
        conn.executescript(_SCHEMA)
        return conn

    def _courses(self) -> dict[str, dict]:
        """folder name -> {id, name}, from library.json / manifest.json and course.json files."""
        out: dict[str, dict] = {}
        for fname in ("library.json", "manifest.json"):
            data = _load_json(self.mirror / fname)
            if isinstance(data, dict):
                for c in data.get("courses") or []:
                    if isinstance(c, dict) and c.get("name"):
                        folder = str(c.get("folder") or f"Courses/{c['name']}").rstrip("/")
                        out.setdefault(folder, {"id": str(c.get("id") or ""), "name": str(c["name"])})
        courses_dir = self.mirror / "Courses"
        if courses_dir.is_dir():
            for d in sorted(p for p in courses_dir.iterdir() if p.is_dir()):
                folder = f"Courses/{d.name}"
                if folder not in out:
                    meta = _load_json(d / "course.json")
                    cid = str(meta.get("id") or "") if isinstance(meta, dict) else ""
                    out[folder] = {"id": cid or str(uuid.uuid5(uuid.NAMESPACE_URL, folder)), "name": d.name}
        return out

    def _course_for(self, rel: str, courses: dict[str, dict]) -> dict:
        parts = rel.split("/")
        if len(parts) >= 2:
            c = courses.get("/".join(parts[:2]))
            if c:
                return c
        return {"id": "", "name": ""}

    def _discover(self) -> dict[str, tuple[str, Path, dict]]:
        """source key -> (type, path, extra). Cheap: stats only, no parsing."""
        found: dict[str, tuple[str, Path, dict]] = {}
        courses = self._courses()
        root = self.mirror
        if not root.is_dir():
            return found
        bank = root / "Past papers" / "tripos-bank.json"
        if bank.is_file():
            found["bank"] = ("bank", bank, {})
        for folder, course in courses.items():
            cj = root / folder / "cards.json"
            if cj.is_file():
                found[f"cards:{folder}"] = ("cards", cj, {"course": course})
        for pdf in sorted(root.rglob("*.pdf")):
            if any(p.startswith(".") for p in pdf.relative_to(root).parts):
                continue
            rel = pdf.relative_to(root).as_posix()
            # skip PDFs inside .ink/.sheet packages' feedback folders? they're user artefacts: index them too.
            found[f"pdf:{rel}"] = ("pdf", pdf, {"rel": rel, "courses": courses})
        return found

    # ------------------------------------------------------------------ indexing
    def reindex(self, incremental: bool = True) -> dict[str, int]:
        with self._lock:
            conn = self._connect()
            try:
                if not incremental:
                    conn.execute("DELETE FROM sources")
                    conn.execute("DELETE FROM items")
                    conn.execute("DELETE FROM fts")
                known = {r["key"]: r["sig"] for r in conn.execute("SELECT key, sig FROM sources")}
                found = self._discover()
                for key in set(known) - set(found):
                    self._drop_source(conn, key)
                bank_locked: dict[str, bool] = {}
                bank = found.get("bank")
                if bank:
                    bank_locked = self._bank_locked_paths(bank[1])
                for key, (typ, path, extra) in found.items():
                    try:
                        sig = _sig(path)
                    except OSError:
                        continue
                    if known.get(key) == sig:
                        continue
                    self._drop_source(conn, key)
                    try:
                        if typ == "cards":
                            self._index_cards(conn, key, path, extra["course"])
                        elif typ == "bank":
                            self._index_bank(conn, key, path)
                        else:
                            self._index_pdf(conn, key, path, extra["rel"], extra["courses"], bank_locked)
                    except Exception:  # noqa: BLE001 — a bad file must never break the whole index
                        log.exception("indexing %s failed", key)
                    conn.execute("INSERT OR REPLACE INTO sources(key, sig) VALUES(?,?)", (key, sig))
                    conn.commit()
                conn.commit()
                self._last_check = time.monotonic()
                return self._stats(conn)
            finally:
                conn.close()

    def _drop_source(self, conn: sqlite3.Connection, key: str) -> None:
        ids = [r[0] for r in conn.execute("SELECT id FROM items WHERE source=?", (key,))]
        for i in ids:
            conn.execute("DELETE FROM fts WHERE rowid=?", (i,))
        conn.execute("DELETE FROM items WHERE source=?", (key,))
        conn.execute("DELETE FROM sources WHERE key=?", (key,))

    def _add(self, conn: sqlite3.Connection, source: str, *, hit_id: str, kind: str, title: str, subtitle: str,
             text: str, body_extra: str = "", locked: bool = False, course_id: str = "", course_name: str = "",
             document_id: str | None = None, document_kind: str | None = None, card_id: str | None = None,
             question_id: str | None = None, page_index: int | None = None) -> None:
        cur = conn.execute(
            "INSERT INTO items(source, hit_id, kind, course_id, course_name, document_id, document_kind, card_id,"
            " question_id, page_index, title, subtitle, text, locked) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (source, hit_id, kind, course_id or None, course_name or None, document_id, document_kind, card_id,
             question_id, page_index, title, subtitle, text, 1 if locked else 0),
        )
        conn.execute("INSERT INTO fts(rowid, title, body) VALUES(?,?,?)",
                     (cur.lastrowid, normalize_text(title) + " " + normalize_text(course_name),
                      (text + " " + body_extra).strip()))

    def _index_cards(self, conn: sqlite3.Connection, key: str, path: Path, course: dict) -> None:
        data = _load_json(path)
        cards = data.get("cards") if isinstance(data, dict) else data
        if not isinstance(cards, list):
            return
        for c in cards:
            if not isinstance(c, dict) or c.get("deletedAt") or not c.get("id"):
                continue
            front, back = normalize_text(c.get("front")), normalize_text(c.get("back"))
            tags = " ".join(str(t) for t in (c.get("tags") or []))
            label = str(c.get("label") or "")
            lecture = c.get("lecture")
            cid = str(c.get("courseID") or c.get("courseId") or course["id"])
            cname = course["name"]
            title = front[:90] or "Card"
            sub = " · ".join(x for x in ("Card", label.capitalize() if label else "", cname,
                                          f"Lecture {lecture}" if lecture else "") if x)
            self._add(conn, key, hit_id=f"card:{c['id']}", kind="card", title=title, subtitle=sub,
                      text=f"{front} — {back}", body_extra=f"{tags} {label}", course_id=cid, course_name=cname,
                      card_id=str(c["id"]))

    def _index_bank(self, conn: sqlite3.Connection, key: str, path: Path) -> None:
        data = _load_json(path)
        if not isinstance(data, dict):
            return
        locked_years = {int(y) for y in data.get("mockLockedYears") or [] if str(y).isdigit()}
        for q in data.get("questions") or []:
            if not isinstance(q, dict) or not q.get("id"):
                continue
            year = q.get("year")
            locked = bool(q["mockLocked"]) if "mockLocked" in q else (
                (isinstance(year, int) and year in locked_years) or year_locked(year))
            course = str(q.get("course") or q.get("courseName") or "")
            courses = [str(c) for c in (q.get("courses") or []) if c]
            label = q.get("questionLabel") or q.get("number") or q.get("questionNumber")
            body = " ".join(normalize_text(q.get(k)) for k in ("snippet", "stem", "body", "text", "topic") if q.get(k))
            raw_title = normalize_text(q.get("rawCourseTitle"))
            title = f"{q.get('part', '')} {year} {q.get('paper', '')} — Q{label}".strip()
            sub = " · ".join(x for x in ("Past paper", course, f"{year}", str(q.get("paper") or ""),
                                         str(q.get("section") or "")) if x)
            self._add(conn, key, hit_id=f"q:{q['id']}", kind="pastPaperQuestion", title=title, subtitle=sub,
                      text=body or raw_title, body_extra=" ".join([raw_title, *courses]), locked=locked,
                      course_name=course, document_kind="pastPaper", question_id=str(q["id"]),
                      page_index=max(0, int(q["pageStart"]) - 1) if isinstance(q.get("pageStart"), int) else None)

    def _bank_locked_paths(self, bank_path: Path) -> dict[str, bool]:
        data = _load_json(bank_path)
        out: dict[str, bool] = {}
        if isinstance(data, dict):
            for p in data.get("papers") or []:
                if isinstance(p, dict) and p.get("pdfPath"):
                    out[str(p["pdfPath"])] = bool(p.get("mockLocked", year_locked(p.get("year"))))
        return out

    def _index_pdf(self, conn: sqlite3.Connection, key: str, path: Path, rel: str,
                   courses: dict[str, dict], bank_locked: dict[str, bool]) -> None:
        parts = rel.split("/")
        course = self._course_for(rel, courses)
        kind = None
        doc_id = None
        title = path.stem
        # document.json sidecar (`X.pdf.ink/` or `X.sheet/`) carries the real id/kind/title.
        for pkg in (path.with_name(path.name + ".ink"), path.with_suffix(".sheet")):
            meta = _load_json(pkg / "document.json") if pkg.is_dir() else None
            if isinstance(meta, dict):
                doc_id = str(meta["id"]) if meta.get("id") else doc_id
                kind = meta.get("kind") or kind
                title = str(meta.get("title") or title)
                break
        if kind is None:
            for p in parts[:-1]:
                kind = _DOC_KIND_BY_FOLDER.get(p.lower()) or kind
        if kind not in ("lectureNotes", "exampleSheet", "notebook", "pastPaper", "courseDocument"):
            kind = "pastPaper" if parts[0].lower() == "past papers" else None
        if kind is None:
            return  # an unrelated PDF (exports, inbox imports…)
        if doc_id is None:
            doc_id = str(uuid.uuid5(uuid.NAMESPACE_URL, rel))
        locked = False
        if kind == "pastPaper":
            sub_rel = "/".join(parts[1:]) if parts[0].lower() == "past papers" else rel
            if sub_rel in bank_locked:
                locked = bank_locked[sub_rel]
            else:
                m = _YEAR_IN_NAME.search(path.name)
                locked = year_locked(m.group(0)) if m else False
        kind_label = {"lectureNotes": "Lecture notes", "exampleSheet": "Example sheet", "notebook": "Notebook",
                      "pastPaper": "Past paper", "courseDocument": "Course document"}[kind]
        for i, raw in enumerate(_extract_pdf_pages(path)):
            text = normalize_text(raw)[:MAX_PAGE_CHARS]
            if not text:
                continue
            self._add(conn, key, hit_id=f"page:{doc_id}:{i}", kind="documentPage", title=f"{title} — p. {i + 1}",
                      subtitle=" · ".join(x for x in (kind_label, course["name"], f"p. {i + 1}") if x),
                      text=text, locked=locked, course_id=course["id"], course_name=course["name"],
                      document_id=doc_id, document_kind=kind, page_index=i)

    # ------------------------------------------------------------------ queries
    def _stats(self, conn: sqlite3.Connection) -> dict[str, int]:
        def n(kind: str) -> int:
            return conn.execute("SELECT COUNT(*) FROM items WHERE kind=?", (kind,)).fetchone()[0]
        return {"cards": n("card"), "pdfPages": n("documentPage"), "pastPaperQuestions": n("pastPaperQuestion")}

    def stats(self) -> dict[str, int]:
        with self._lock:
            conn = self._connect()
            try:
                return self._stats(conn)
            finally:
                conn.close()

    def ensure_fresh(self, force: bool = False) -> None:
        """Lazily build/update the index; a cheap stat-only check is throttled to every few seconds."""
        with self._lock:
            if not force and self._last_check and time.monotonic() - self._last_check < CHECK_INTERVAL_S:
                return
            conn = self._connect()
            try:
                known = {r["key"]: r["sig"] for r in conn.execute("SELECT key, sig FROM sources")}
            finally:
                conn.close()
            found = self._discover()
            stale = set(known) != set(found)
            if not stale:
                for key, (_t, path, _x) in found.items():
                    try:
                        if known.get(key) != _sig(path):
                            stale = True
                            break
                    except OSError:
                        stale = True
                        break
            if stale:
                self.reindex(incremental=True)
            else:
                self._last_check = time.monotonic()

    def search(self, terms: Iterable[str], *, filter: str = "all", course_id: str | None = None,
               include_locked: bool = False, limit: int = 40) -> list[dict]:
        """BM25-ranked candidates for `terms`. Locked mock questions/pages are excluded unless asked for."""
        match = build_match(terms)
        if not match:
            return []
        where = ["fts MATCH ?"]
        args: list[Any] = [match]
        if not include_locked:
            where.append("items.locked = 0")
        if course_id:
            where.append("items.course_id = ?")
            args.append(course_id)
        if filter == "cards":
            where.append("items.kind = 'card'")
        elif filter == "notesAndSheets":
            where.append("items.kind = 'documentPage' AND items.document_kind IN ('lectureNotes','exampleSheet','notebook','courseDocument')")
        elif filter == "pastPapers":
            where.append("(items.kind = 'pastPaperQuestion' OR items.document_kind = 'pastPaper')")
        sql = ("SELECT items.*, bm25(fts, 4.0, 1.0) AS score FROM fts JOIN items ON items.id = fts.rowid "
               f"WHERE {' AND '.join(where)} ORDER BY score LIMIT ?")
        args.append(int(limit))
        with self._lock:
            conn = self._connect()
            try:
                try:
                    rows = conn.execute(sql, args).fetchall()
                except sqlite3.OperationalError:
                    return []
                return [dict(r) for r in rows]
            finally:
                conn.close()
