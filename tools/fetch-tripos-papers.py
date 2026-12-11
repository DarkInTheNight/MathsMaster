#!/usr/bin/env python3
"""Fetch and index public Cambridge Mathematical Tripos past papers (Part IA, IB, II).

Downloads publicly available PDFs from the Faculty of Mathematics past-papers archive
(https://www.maths.cam.ac.uk/undergrad/pastpapers/) into a destination folder (skipping
files already on disk and never deleting existing files), extracts per-question metadata
(year, part, paper, section, question number/label, page range, text snippet, and matched
MathsMaster official course name), and writes `<dest>/tripos-bank.json`.

Usage:
    python3 tools/fetch-tripos-papers.py --dest "/mnt/c/Users/bekah/iCloudDrive/MathsMaster/Past papers"
    python3 tools/fetch-tripos-papers.py --dest ./past-papers --years 2018-2026 --parts IA,IB,II
"""

from __future__ import annotations

import argparse
import html
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone
from html.parser import HTMLParser
from pathlib import Path
from typing import Any, Sequence

INDEX_URL = "https://www.maths.cam.ac.uk/undergrad/pastpapers/"
USER_AGENT = "MathsMaster-TriposIndexer/1.0 (+https://github.com/DarkInTheNight/MathsMaster)"
VALID_PARTS = ("IA", "IB", "II")
DEFAULT_MOCK_LOCK_MIN_YEAR = 2024

# Official MathsMaster course catalogue (aligned with MathsMaster2.swiftpm/Core/Logic/PartIBTemplate.swift).
OFFICIAL_COURSES: dict[str, list[str]] = {
    "IA": [
        "Vectors and Matrices",
        "Groups",
        "Numbers and Sets",
        "Differential Equations",
        "Analysis I",
        "Probability",
        "Vector Calculus",
        "Dynamics and Relativity",
        "Variational Principles",
        "Optimisation",
    ],
    "IB": [
        "Linear Algebra",
        "Analysis II",
        "Methods",
        "Quantum Mechanics",
        "Markov Chains",
        "Groups, Rings and Modules",
        "Topological Spaces",
        "Complex Analysis",
        "Complex Methods",
        "Electromagnetism",
        "Fluid Dynamics",
        "Numerical Analysis",
        "Statistics",
    ],
    "II": [
        "Number Theory",
        "Automata and Formal Languages",
        "Statistical Modelling",
        "Classical Dynamics",
        "Cosmology",
        "Graph Theory",
        "Galois Theory",
        "Representation Theory",
        "Algebraic Topology",
        "Linear Analysis",
        "Probability and Measure",
        "Principles of Statistics",
        "Stochastic Financial Models",
        "Asymptotic Methods",
        "Dynamical Systems",
        "Principles of Quantum Mechanics",
        "Electrodynamics",
        "Fluid Dynamics II",
        "Numerical Analysis (Part II)",
        "Topics in Analysis",
        "Coding and Cryptography",
        "Mathematical Biology",
        "Further Complex Methods",
        "Quantum Information and Computation",
        "Logic and Set Theory",
        "Number Fields",
        "Analysis of Functions",
        "Riemann Surfaces",
        "Algebraic Geometry",
        "Differential Geometry",
        "Applied Probability",
        "Mathematics of Machine Learning",
        "Integrable Systems",
        "Applications of Quantum Mechanics",
        "Statistical Physics",
        "General Relativity",
        "Waves",
    ],
}

ALL_OFFICIAL_COURSES: list[str] = [c for part in VALID_PARTS for c in OFFICIAL_COURSES[part]]

# Historical Cambridge Tripos course names / spelling variants -> MathsMaster official names.
COURSE_ALIASES: dict[str, str] = {
    "algebra and geometry": "Groups",
    "analysis and topology": "Analysis II",
    "analysis": "Analysis I",
    "groups rings and modules": "Groups, Rings and Modules",
    "application of quantum mechanics": "Applications of Quantum Mechanics",
    "metric and topological spaces": "Topological Spaces",
    "metric spaces and topology": "Topological Spaces",
    "optimization": "Optimisation",
    "linear mathematics": "Linear Algebra",
    "further complex analysis": "Further Complex Methods",
    "mathematics of machine learning": "Mathematics of Machine Learning",
    "fluid dynamics": "Fluid Dynamics",
    "fluid dynamics ii": "Fluid Dynamics II",
    "fluid dynamics (part ii)": "Fluid Dynamics II",
    "numerical analysis (part ii)": "Numerical Analysis (Part II)",
    "markov chains": "Markov Chains",
    "differential equations": "Differential Equations",
    "statistical modelling": "Statistical Modelling",
    "statistical modeling": "Statistical Modelling",
    "classical dynamics": "Classical Dynamics",
    "principles of quantum mechanics": "Principles of Quantum Mechanics",
    "applications of quantum mechanics": "Applications of Quantum Mechanics",
    "quantum information and computation": "Quantum Information and Computation",
    "stochastic financial models": "Stochastic Financial Models",
    "automata and formal languages": "Automata and Formal Languages",
    "coding and cryptography": "Coding and Cryptography",
    "logic and set theory": "Logic and Set Theory",
    "probability and measure": "Probability and Measure",
    "principles of statistics": "Principles of Statistics",
    "analysis of functions": "Analysis of Functions",
    "algebraic geometry": "Algebraic Geometry",
    "algebraic topology": "Algebraic Topology",
    "differential geometry": "Differential Geometry",
    "riemann surfaces": "Riemann Surfaces",
    "number fields": "Number Fields",
    "number theory": "Number Theory",
    "galois theory": "Galois Theory",
    "representation theory": "Representation Theory",
    "graph theory": "Graph Theory",
    "linear analysis": "Linear Analysis",
    "topics in analysis": "Topics in Analysis",
    "applied probability": "Applied Probability",
    "dynamical systems": "Dynamical Systems",
    "asymptotic methods": "Asymptotic Methods",
    "integrable systems": "Integrable Systems",
    "mathematical biology": "Mathematical Biology",
    "statistical physics": "Statistical Physics",
    "general relativity": "General Relativity",
    "electrodynamics": "Electrodynamics",
    "cosmology": "Cosmology",
    "waves": "Waves",
    "geometry": "Geometry",
}

# Sentences / problem verbs that can never be a Cambridge course title.
_NON_COURSE_PREFIXES = {
    "a", "an", "and", "assume", "by", "consider", "define", "determine", "evaluate",
    "explain", "find", "for", "given", "hence", "if", "in", "let", "now", "obtain",
    "prove", "show", "solve", "state", "suppose", "the", "this", "using", "verify",
    "what", "where", "write",
}

_SECTION_RE = re.compile(r"^\s*SECTION\s+(II|I)\b", re.I)
_QUESTION_HEADER_RE = re.compile(r"^\s*(\d{1,2})\s*([A-Z])?\s+([A-Z][A-Za-z,&'’\-\s]{2,90}?)\s*$")
_FOOTER_RE = re.compile(
    r"^(?:Part\s+I[AB]?,?\s+Paper\s+\d.*|Part\s+II,?\s+Paper\s+\d.*|\[TURN\s+OVER\]|TURN\s+OVER|END\s+OF\s+PAPER|\d{1,2})$",
    re.I,
)
_JOINT_SPLIT_RE = re.compile(r"\s+\bor\b\s+", re.I)


def _norm_course_key(text: str) -> str:
    s = html.unescape(text).replace("’", "'").replace("&", " and ")
    s = re.sub(r"[^a-zA-Z0-9,\s()'\-]", " ", s)
    s = re.sub(r"\s+", " ", s).strip().lower()
    return s


_OFFICIAL_BY_NORM: dict[str, str] = {_norm_course_key(name): name for name in ALL_OFFICIAL_COURSES}
_OFFICIAL_BY_PART_NORM: dict[str, dict[str, str]] = {
    part: {_norm_course_key(name): name for name in names}
    for part, names in OFFICIAL_COURSES.items()
}


def match_single_course(raw_title: str, part: str) -> tuple[str, bool]:
    """Match one raw course title against MathsMaster's official catalogue.

    Returns (canonical_course_name, is_known_course).
    """
    cleaned = re.sub(r"\s+", " ", raw_title).strip()
    key = _norm_course_key(cleaned)

    # Part-specific disambiguation first (Part II has distinct Numerical Analysis & Fluid Dynamics II).
    if part == "II":
        if key == "numerical analysis":
            return "Numerical Analysis (Part II)", True
        if key == "fluid dynamics":
            return "Fluid Dynamics II", True

    part_map = _OFFICIAL_BY_PART_NORM.get(part, {})
    if key in part_map:
        return part_map[key], True
    if key in _OFFICIAL_BY_NORM:
        return _OFFICIAL_BY_NORM[key], True
    if key in COURSE_ALIASES:
        canonical = COURSE_ALIASES[key]
        if part == "II" and canonical == "Fluid Dynamics":
            return "Fluid Dynamics II", True
        if part == "II" and canonical == "Numerical Analysis":
            return "Numerical Analysis (Part II)", True
        return canonical, True

    # Prefix/fuzzy check for occasional truncated or slightly suffixed headers (e.g. "Analysis II ...").
    for norm_k, canonical in _OFFICIAL_BY_NORM.items():
        if key == norm_k or key.startswith(norm_k + " ("):
            return canonical, True

    return cleaned, False


def match_courses(raw_title: str, part: str) -> tuple[str, list[str], bool]:
    """Match a printed question course header (including joint `A OR B` questions).

    Returns (primary_course, matched_courses_list, is_known_course).
    """
    cleaned = re.sub(r"\s+", " ", raw_title).strip()
    pieces = [p.strip() for p in _JOINT_SPLIT_RE.split(cleaned) if p.strip()]
    if len(pieces) > 1:
        matched: list[str] = []
        any_known = False
        for p in pieces:
            name, known = match_single_course(p, part)
            any_known = any_known or known
            if name not in matched:
                matched.append(name)
        return matched[0], matched, any_known

    name, known = match_single_course(cleaned, part)
    return name, [name], known


def _looks_like_course_title(title: str, part: str, *, has_letter: bool) -> bool:
    _, _, known = match_courses(title, part)
    if known:
        return True
    # Only allow unknown course names when a Tripos examiner letter (e.g. `12F ...`) is present
    # and the title looks cleanly like a proper noun phrase (not prose/math).
    if not has_letter:
        return False
    words = title.split()
    if not words or len(words) > 7:
        return False
    if words[0].lower() in _NON_COURSE_PREFIXES:
        return False
    if any(ch in title for ch in "=<>/+()[]{}.;:*"):
        return False
    # At least half of content words should be capitalized in a course title.
    minor = {"and", "of", "in", "to", "the", "for", "on", "or", "&"}
    content = [w for w in words if w.lower() not in minor]
    if not content:
        return False
    caps = sum(1 for w in content if w[0].isupper())
    return caps == len(content)


# --------------------------------------------------------------------------- HTML discovery

@dataclass(frozen=True)
class YearPartLink:
    year: int
    part: str  # "IA" | "IB" | "II"
    url: str


@dataclass(frozen=True)
class PaperPdfLink:
    year: int
    part: str
    paper_number: int
    url: str


class _AnchorParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.links: list[tuple[str, str]] = []
        self._href: str | None = None
        self._buf: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag.lower() == "a":
            for k, v in attrs:
                if k.lower() == "href" and v:
                    self._href = v.strip()
                    self._buf = []
                    break

    def handle_data(self, data: str) -> None:
        if self._href is not None:
            self._buf.append(data)

    def handle_endtag(self, tag: str) -> None:
        if tag.lower() == "a" and self._href is not None:
            text = re.sub(r"\s+", " ", "".join(self._buf)).strip()
            self.links.append((self._href, text))
            self._href = None
            self._buf = []


def parse_index_links(html_text: str, base_url: str = INDEX_URL) -> list[YearPartLink]:
    """Extract `(year, part, url)` entries from the Cambridge past-papers index page."""
    parser = _AnchorParser()
    parser.feed(html_text)
    found: dict[tuple[int, str], str] = {}
    for raw_href, text in parser.links:
        href = urllib.parse.urljoin(base_url, raw_href.split("#", 1)[0])
        part: str | None = None
        year: int | None = None

        # Pattern 1: /undergrad/pastpapers/maths-ib/2025
        m1 = re.search(r"/maths-(ia|ib|ii)/((?:19|20)\d{2})\b", href, re.I)
        if m1:
            part = m1.group(1).upper()
            year = int(m1.group(2))
        else:
            # Pattern 2: /undergrad/pastpapers/mathematical-tripos-part-ib-examination-papers-2026
            m2 = re.search(r"part-(ia|ib|ii)[^/]*?((?:19|20)\d{2})\b", href, re.I)
            if m2:
                part = m2.group(1).upper()
                year = int(m2.group(2))
        if part in VALID_PARTS and year is not None:
            found.setdefault((year, part), href)
    return [YearPartLink(year=y, part=p, url=u) for (y, p), u in sorted(found.items(), reverse=True)]


def parse_paper_pdf_links(html_text: str, *, year: int, part: str, base_url: str) -> list[PaperPdfLink]:
    """Extract Paper 1..4 PDF URLs from one `(year, part)` page (excluding `list_*.pdf`)."""
    parser = _AnchorParser()
    parser.feed(html_text)
    by_paper: dict[int, str] = {}
    for raw_href, text in parser.links:
        href = urllib.parse.urljoin(base_url, raw_href.split("#", 1)[0])
        if not href.lower().endswith(".pdf"):
            continue
        fname = urllib.parse.unquote(Path(urllib.parse.urlparse(href).path).name)
        lower = fname.lower()
        if "list" in lower or "index" in lower or "cover" in lower:
            continue
        # Match e.g. paperib_1_2025.pdf, Paperib_2_2026.pdf, paper_1_2020.pdf, paperia_3_2018.pdf
        m = re.search(r"paper(?:i[ab]|ii)?[_\-\s]*([1-4])(?:[_\-\s]|$|\.)", lower)
        if not m:
            m = re.search(r"\bpaper\s*([1-4])\b", text, re.I)
        if not m:
            continue
        pnum = int(m.group(1))
        by_paper.setdefault(pnum, href)
    return [PaperPdfLink(year=year, part=part, paper_number=pnum, url=by_paper[pnum]) for pnum in sorted(by_paper)]


# --------------------------------------------------------------------------- PDF extraction & question parsing

def extract_pdf_pages(pdf_path: Path) -> list[str]:
    """Return 1-to-1 list of extracted page texts (0-indexed) using pypdf, falling back to pdftotext."""
    try:
        from pypdf import PdfReader  # type: ignore[import-not-found]

        reader = PdfReader(str(pdf_path))
        return [(page.extract_text() or "") for page in reader.pages]
    except ImportError:
        pass

    proc = subprocess.run(
        ["pdftotext", str(pdf_path), "-"],
        capture_output=True,
        text=True,
        check=True,
    )
    pages = proc.stdout.split("\x0c")
    if pages and not pages[-1].strip():
        pages.pop()
    return pages


def _clean_snippet(lines: list[str], max_chars: int = 280) -> str:
    kept = [ln.strip() for ln in lines if ln.strip() and not _FOOTER_RE.match(ln.strip())]
    joined = re.sub(r"\s+", " ", " ".join(kept)).strip()
    if len(joined) <= max_chars:
        return joined
    cut = joined[:max_chars].rsplit(" ", 1)[0]
    return (cut or joined[:max_chars]).rstrip(" ,;:") + "…"


def parse_paper_questions(
    pages: Sequence[str],
    *,
    year: int,
    part: str,
    paper_number: int,
    pdf_rel_path: str,
    source_url: str,
    mock_locked: bool,
) -> list[dict[str, Any]]:
    """Parse structured question metadata from extracted PDF page texts."""
    section = "Section I"
    questions: list[dict[str, Any]] = []
    current: dict[str, Any] | None = None
    body_lines: list[str] = []
    last_qnum = 0
    seen_section = False

    def flush() -> None:
        nonlocal current, body_lines
        if current is None:
            return
        current["snippet"] = _clean_snippet(body_lines)
        questions.append(current)
        current = None
        body_lines = []

    for page_idx, raw_text in enumerate(pages):
        page_num = page_idx + 1
        norm_text = unicodedata.normalize("NFKC", raw_text or "")
        lines = [ln.strip() for ln in norm_text.splitlines()]
        # Skip cover page (page 1) unless it explicitly contains SECTION I.
        if page_num == 1 and not any(_SECTION_RE.match(ln) for ln in lines):
            continue

        for ln in lines:
            if not ln:
                continue
            if re.match(r"^END\s+OF\s+PAPER\b", ln, re.I):
                if current is not None:
                    current["pageEnd"] = max(current["pageEnd"], page_num)
                flush()
                break
            sm = _SECTION_RE.match(ln)
            if sm:
                flush()
                section = "Section II" if sm.group(1).upper() == "II" else "Section I"
                seen_section = True
                continue
            if _FOOTER_RE.match(ln):
                continue

            qm = _QUESTION_HEADER_RE.match(ln)
            if qm and (seen_section or page_num >= 2):
                qnum = int(qm.group(1))
                letter = (qm.group(2) or "").upper()
                raw_title = re.sub(r"\s+", " ", qm.group(3)).strip()
                primary_course, matched_courses, is_known = match_courses(raw_title, part)
                # Question numbers increase monotonically across the paper (1..45).
                # Section II may jump numbers (e.g. Q2 -> Q10 in shorter/synthetic papers).
                if is_known:
                    is_monotonic = (last_qnum == 0 and 1 <= qnum <= 20) or (last_qnum < qnum <= 45)
                else:
                    is_monotonic = (last_qnum == 0 and 1 <= qnum <= 5) or (last_qnum < qnum <= last_qnum + 6)
                if is_monotonic and _looks_like_course_title(raw_title, part, has_letter=bool(letter)):
                    flush()
                    last_qnum = qnum
                    qlabel = f"{qnum}{letter}"
                    current = {
                        "id": f"{part}-{year}-P{paper_number}-Q{qlabel}",
                        "year": year,
                        "part": part,
                        "paper": f"Paper {paper_number}",
                        "paperNumber": paper_number,
                        "section": section,
                        "questionType": "Short" if section == "Section I" else "Long",
                        "questionNumber": qnum,
                        "questionLabel": qlabel,
                        "rawCourseTitle": raw_title,
                        "course": primary_course,
                        "courses": matched_courses,
                        "pageStart": page_num,
                        "pageEnd": page_num,
                        "snippet": "",
                        "pdfPath": pdf_rel_path,
                        "sourceUrl": source_url,
                        "mockLocked": mock_locked,
                    }
                    continue

            if current is not None:
                current["pageEnd"] = page_num
                body_lines.append(ln)

    flush()
    return questions


# --------------------------------------------------------------------------- Network & IO

class AccessBlockedError(RuntimeError):
    """Raised if a resource requires login, CAPTCHA, or blocks access (never bypassed)."""


def fetch_bytes(url: str, *, timeout_s: float = 30.0) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(req, timeout=timeout_s) as resp:
            final_url = resp.geturl().lower()
            if any(tok in final_url for tok in ("raven.cam.ac.uk", "login", "captcha", "challenge")):
                raise AccessBlockedError(f"Resource gated behind login/challenge: {resp.geturl()}")
            ctype = (resp.headers.get("Content-Type") or "").lower()
            data = resp.read()
            if "text/html" in ctype and any(
                marker in data[:4096].lower()
                for marker in (b"captcha", b"verify you are human", b"cf-turnstile", b"raven authentication")
            ):
                raise AccessBlockedError(f"Anti-bot or login gate encountered at {url}")
            return data
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403):
            raise AccessBlockedError(f"HTTP {exc.code} accessing {url}") from exc
        raise


def atomic_write_bytes(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".tmp-", suffix=".part")
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise


def pdf_rel_path_for(part: str, year: int, paper_number: int) -> str:
    return f"Part {part}/Part_{part}_{year}_Paper_{paper_number}.pdf"


def default_mock_lock_years(available_years: Sequence[int]) -> set[int]:
    """Default years locked as full mocks: every available year >= 2024 (2024, 2025, 2026, ...)."""
    return {int(y) for y in available_years if int(y) >= DEFAULT_MOCK_LOCK_MIN_YEAR}


def parse_year_spec(spec: str | None, available_years: Sequence[int]) -> list[int]:
    if not available_years:
        return []
    avail_sorted = sorted(set(available_years))
    if not spec:
        return [y for y in avail_sorted if y >= 2018] or avail_sorted[-8:]
    wanted: set[int] = set()
    for chunk in spec.split(","):
        chunk = chunk.strip()
        if not chunk:
            continue
        if "-" in chunk:
            a_str, b_str = chunk.split("-", 1)
            a, b = int(a_str.strip()), int(b_str.strip())
            if b < a:
                a, b = b, a
            wanted.update(range(a, b + 1))
        else:
            wanted.add(int(chunk))
    return [y for y in avail_sorted if y in wanted]


def run_fetch_and_index(
    *,
    dest: Path,
    years_spec: str | None = None,
    parts: Sequence[str] = VALID_PARTS,
    mock_lock_years: set[int] | None = None,
    delay_s: float = 0.15,
    reindex_only: bool = False,
) -> dict[str, Any]:
    dest.mkdir(parents=True, exist_ok=True)
    wanted_parts = [p.upper() for p in parts if p.upper() in VALID_PARTS]

    discovered_pdfs: list[PaperPdfLink] = []
    if not reindex_only:
        index_html = fetch_bytes(INDEX_URL).decode("utf-8", "replace")
        all_links = parse_index_links(index_html, INDEX_URL)
        avail_years = sorted({lk.year for lk in all_links})
        selected_years = set(parse_year_spec(years_spec, avail_years))
        target_pages = [lk for lk in all_links if lk.year in selected_years and lk.part in wanted_parts]
        target_pages.sort(key=lambda lk: (lk.year, VALID_PARTS.index(lk.part)))
        print(f"Discovered {len(target_pages)} year/part pages ({min(selected_years)}–{max(selected_years)})", file=sys.stderr)

        for lk in target_pages:
            page_html = fetch_bytes(lk.url).decode("utf-8", "replace")
            pdfs = parse_paper_pdf_links(page_html, year=lk.year, part=lk.part, base_url=lk.url)
            discovered_pdfs.extend(pdfs)
            if delay_s > 0:
                time.sleep(delay_s)
    else:
        # Rebuild bank purely from existing PDFs already in dest.
        for p in sorted(dest.rglob("*.pdf")):
            m = re.search(r"Part_(IA|IB|II)_((?:19|20)\d{2})_Paper_([1-4])\.pdf$", p.name)
            if not m:
                continue
            part_s, year_i, paper_i = m.group(1), int(m.group(2)), int(m.group(3))
            if part_s in wanted_parts:
                discovered_pdfs.append(PaperPdfLink(year=year_i, part=part_s, paper_number=paper_i, url=""))
        if years_spec:
            selected_years = set(parse_year_spec(years_spec, [d.year for d in discovered_pdfs]))
            discovered_pdfs = [d for d in discovered_pdfs if d.year in selected_years]

    discovered_pdfs.sort(key=lambda d: (d.year, VALID_PARTS.index(d.part), d.paper_number))
    all_years = sorted({d.year for d in discovered_pdfs})
    latest_year = max(all_years) if all_years else None
    locked_years = set(mock_lock_years) if mock_lock_years is not None else default_mock_lock_years(all_years)

    downloaded = 0
    skipped = 0
    papers_meta: list[dict[str, Any]] = []
    all_questions: list[dict[str, Any]] = []

    for item in discovered_pdfs:
        rel = pdf_rel_path_for(item.part, item.year, item.paper_number)
        pdf_path = dest / rel
        if not reindex_only:
            already_ok = pdf_path.is_file() and pdf_path.stat().st_size > 1024
            if already_ok:
                try:
                    with open(pdf_path, "rb") as fh:
                        already_ok = fh.read(5) == b"%PDF-"
                except OSError:
                    already_ok = False
            if already_ok:
                skipped += 1
            else:
                raw = fetch_bytes(item.url)
                if not raw.startswith(b"%PDF-"):
                    raise RuntimeError(f"Downloaded file from {item.url} is not a valid PDF")
                atomic_write_bytes(pdf_path, raw)
                downloaded += 1
                if delay_s > 0:
                    time.sleep(delay_s)

        if not pdf_path.is_file():
            continue

        pages = extract_pdf_pages(pdf_path)
        is_locked = item.year in locked_years
        qs = parse_paper_questions(
            pages,
            year=item.year,
            part=item.part,
            paper_number=item.paper_number,
            pdf_rel_path=rel,
            source_url=item.url,
            mock_locked=is_locked,
        )
        papers_meta.append(
            {
                "id": f"{item.part}-{item.year}-P{item.paper_number}",
                "year": item.year,
                "part": item.part,
                "paper": f"Paper {item.paper_number}",
                "paperNumber": item.paper_number,
                "pdfPath": rel,
                "sourceUrl": item.url,
                "pageCount": len(pages),
                "questionCount": len(qs),
                "mockLocked": is_locked,
            }
        )
        all_questions.extend(qs)

    bank = {
        "schemaVersion": 1,
        "generatedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z",
        "source": INDEX_URL,
        "years": all_years,
        "latestYear": latest_year,
        "mockLockedYears": sorted(locked_years),
        "paperCount": len(papers_meta),
        "questionCount": len(all_questions),
        "papers": papers_meta,
        "questions": all_questions,
    }
    bank_path = dest / "tripos-bank.json"
    atomic_write_bytes(bank_path, json.dumps(bank, ensure_ascii=False, indent=2).encode("utf-8"))
    print(
        f"Indexed {len(papers_meta)} papers and {len(all_questions)} questions "
        f"(downloaded {downloaded}, skipped {skipped}, mockLocked={sorted(locked_years)}) -> {bank_path}",
        file=sys.stderr,
    )
    return bank


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Fetch and index Cambridge Tripos Part IA/IB/II past papers.")
    parser.add_argument("--dest", required=True, help="Destination directory for downloaded PDFs and tripos-bank.json")
    parser.add_argument("--years", default=None, help="Year range or comma list, e.g. 2018-2026 (default: 2018 to latest)")
    parser.add_argument("--parts", default="IA,IB,II", help="Comma-separated Tripos parts (default: IA,IB,II)")
    parser.add_argument(
        "--mock-lock-years",
        default=None,
        help="Comma-separated years to mark mockLocked=true (default: year >= 2024, i.e. 2024, 2025, 2026)",
    )
    parser.add_argument("--delay", type=float, default=0.15, help="Polite delay in seconds between HTTP requests")
    parser.add_argument("--reindex-only", action="store_true", help="Skip network fetches and re-index PDFs already in --dest")
    args = parser.parse_args(argv)

    parts = [p.strip().upper() for p in args.parts.split(",") if p.strip()]
    lock_years = (
        {int(y.strip()) for y in args.mock_lock_years.split(",") if y.strip()}
        if args.mock_lock_years
        else None
    )
    try:
        run_fetch_and_index(
            dest=Path(args.dest),
            years_spec=args.years,
            parts=parts,
            mock_lock_years=lock_years,
            delay_s=max(0.0, args.delay),
            reindex_only=args.reindex_only,
        )
    except AccessBlockedError as exc:
        print(f"STOPPED: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
