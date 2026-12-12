"""“Ask AI to find it”: retrieve-and-rerank semantic search (`POST /v1/search/semantic`).

1. Query expansion (fast AI lane) -> 5-12 crisp maths search terms (falls back to local tokens).
2. Candidate recall from the SQLite FTS5 index (cards, PDF pages, non-locked past-paper questions).
3. AI rerank + one-sentence explanations. Only candidate ids can ever be returned (no hallucinated hits).
   If the AI is unavailable the top BM25 hits are returned with clean snippets.
"""

from __future__ import annotations

import asyncio
import logging
import re
import tempfile
import uuid
from pathlib import Path
from typing import Any

from .claude.jobs import RunFailed, run_claude
from .claude.runner import RunRequest, RunnerRouter
from .config import Settings
from .search_index import FILTERS, SearchIndex, tokenize
from .util import parse_json_payload

log = logging.getLogger("mathsmaster.semantic")

MAX_CANDIDATES = 36
MAX_SNIPPET = 320
MAX_TERMS = 12

EXPAND_SCHEMA = {
    "type": "object",
    "properties": {"terms": {"type": "array", "items": {"type": "string"}, "maxItems": 14}},
    "required": ["terms"],
}
RERANK_SCHEMA = {
    "type": "object",
    "properties": {
        "summary": {"type": "string"},
        "picks": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "n": {"type": "integer"},
                    "whyItMatches": {"type": "string"},
                    "confidence": {"type": "number"},
                },
                "required": ["n", "whyItMatches", "confidence"],
            },
        },
    },
    "required": ["picks"],
}


class SearchError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


def expand_prompt(query: str) -> str:
    return (
        "You help a Cambridge Part IB maths student find something they half-remember in their notes, "
        "flashcards and past papers. Turn their vague description into 5-12 crisp mathematical search "
        "terms: theorem names, technique names, key phrases and synonyms that would literally appear in "
        "lecture notes or exam questions (e.g. 'keyhole contour', 'branch cut', 'residue theorem').\n\n"
        f"Student's description:\n<<<\n{query}\n>>>\n\n"
        'Reply with ONLY JSON: {"terms": ["...", "..."]}'
    )


def rerank_prompt(query: str, cands: list[dict]) -> str:
    lines = []
    for i, c in enumerate(cands, 1):
        lines.append(f"[{i}] ({c['subtitle']}) {c['title']}\n    {c['snippet']}")
    return (
        "A Cambridge Part IB maths student is trying to find something they half-remember. Below are "
        "numbered candidate snippets from their own library. Pick only the candidates that GENUINELY match "
        "their description (at most the requested number, best first). Never invent a number that is not "
        "listed. For each give a concise 1-sentence `whyItMatches` and a `confidence` between 0 and 1. "
        "Also give an optional 1-sentence `summary` of what they were probably looking for (or empty).\n\n"
        f"Student's description:\n<<<\n{query}\n>>>\n\nCandidates:\n" + "\n".join(lines) + "\n\n"
        'Reply with ONLY JSON: {"summary": "...", "picks": [{"n": 3, "whyItMatches": "...", "confidence": 0.9}]}'
    )


def _clean_snippet(text: str, tokens: list[str], width: int = MAX_SNIPPET) -> str:
    text = re.sub(r"\s+", " ", text or "").strip()
    if len(text) <= width:
        return text
    low = text.lower()
    pos = min((p for p in (low.find(t) for t in tokens) if p >= 0), default=0)
    start = max(0, pos - width // 4)
    piece = text[start:start + width].strip()
    return ("…" if start else "") + piece + ("…" if start + width < len(text) else "")


class SemanticSearch:
    def __init__(self, settings: Settings, router: RunnerRouter, index: SearchIndex):
        self.settings = settings
        self.router = router
        self.index = index
        self._sem = asyncio.Semaphore(max(1, settings.fast_concurrency))

    async def reindex(self) -> dict[str, Any]:
        stats = await asyncio.to_thread(self.index.reindex, True)
        return {"ok": True, **stats}

    async def _ask(self, prompt: str, schema: dict) -> dict | None:
        """One fast-lane AI call; returns the parsed JSON object or None (never raises)."""
        if not self.router.available_for("fast"):
            return None
        lane = self.router.resolve("fast")
        timeout = max(5, min(self.settings.study_timeout_s, 40))
        try:
            async with self._sem:
                with tempfile.TemporaryDirectory(prefix="mm-search-") as tmp:
                    while True:
                        req = RunRequest(
                            prompt=prompt, cwd=Path(tmp), session_id=str(uuid.uuid4()), resume=False,
                            model=lane.model, tools="Read", effort=lane.effort, timeout_s=timeout,
                            extra_args=lane.extra_args, no_session_persistence=True,
                            disable_auto_memory=True, json_schema=schema, warm=False,
                        )
                        try:
                            result = await run_claude(lane.runner, req, lambda _e: None)
                            return parse_json_payload(result)
                        except RunFailed as exc:
                            fb = self.router.fallback_for("fast", lane, exc.code)
                            if fb is None:
                                log.warning("search AI failed: %s", exc.code)
                                return None
                            lane = fb
        except Exception:  # noqa: BLE001 — search must stay up when the AI misbehaves
            log.exception("search AI call crashed")
            return None

    @staticmethod
    def _terms(payload: dict | None) -> list[str]:
        raw = payload.get("terms") if isinstance(payload, dict) else None
        out: list[str] = []
        for t in raw if isinstance(raw, list) else []:
            if isinstance(t, str) and t.strip() and t.strip().lower() not in [o.lower() for o in out]:
                out.append(t.strip()[:80])
        return out[:MAX_TERMS]

    def _hit(self, row: dict, why: str, conf: float, tokens: list[str]) -> dict:
        return {
            "id": row["hit_id"],
            "kind": row["kind"],
            "courseId": row["course_id"],
            "courseName": row["course_name"] or "",
            "documentId": row["document_id"],
            "documentKind": row["document_kind"],
            "cardId": row["card_id"],
            "questionId": row["question_id"],
            "pageIndex": row["page_index"],
            "title": row["title"],
            "subtitle": row["subtitle"],
            "snippet": row["snippet"],
            "whyItMatches": why,
            "confidence": round(max(0.0, min(1.0, conf)), 3),
        }

    async def search(self, *, query: str, course_id: str | None = None, filter: str = "all",
                     include_locked_mocks: bool = False, limit: int = 12) -> dict[str, Any]:
        query = (query or "").strip()
        if not query:
            raise SearchError(400, "bad_request", "query must not be empty")
        if filter not in FILTERS:
            raise SearchError(400, "bad_request", f"filter must be one of {', '.join(FILTERS)}")
        limit = max(1, min(int(limit or 12), 30))
        await asyncio.to_thread(self.index.ensure_fresh)
        stats = await asyncio.to_thread(self.index.stats)

        raw_tokens = tokenize(query)
        expanded = self._terms(await self._ask(expand_prompt(query), EXPAND_SCHEMA))
        terms = expanded + raw_tokens

        rows = await asyncio.to_thread(
            self.index.search, terms, filter=filter, course_id=course_id or None,
            include_locked=include_locked_mocks, limit=MAX_CANDIDATES)
        snippet_tokens = raw_tokens + [t.lower() for e in expanded for t in tokenize(e)]
        for r in rows:
            r["snippet"] = _clean_snippet(r["text"], snippet_tokens)

        summary = ""
        hits: list[dict] = []
        if rows:
            ranked = await self._ask(rerank_prompt(query, rows) + f"\nSelect at most {limit}.", RERANK_SCHEMA)
            seen: set[int] = set()
            picks = ranked.get("picks") if isinstance(ranked, dict) else None
            for p in picks if isinstance(picks, list) else []:
                if not isinstance(p, dict):
                    continue
                n = p.get("n")
                if isinstance(n, bool) or not isinstance(n, int) or not 1 <= n <= len(rows) or n in seen:
                    continue  # hallucinated / duplicate candidate number: dropped
                seen.add(n)
                why = str(p.get("whyItMatches") or "").strip()[:300]
                try:
                    conf = float(p.get("confidence"))
                except (TypeError, ValueError):
                    conf = 0.5
                hits.append(self._hit(rows[n - 1], why, conf, snippet_tokens))
                if len(hits) >= limit:
                    break
            if hits and isinstance(ranked.get("summary"), str):
                summary = ranked["summary"].strip()[:300]
            if not isinstance(picks, list):  # AI failed or gave nonsense -> BM25 fallback
                hits = [self._hit(r, "Matches your search terms.", max(0.1, 0.6 - 0.02 * i), snippet_tokens)
                        for i, r in enumerate(rows[:limit])]

        return {
            "query": query,
            "expandedTerms": expanded or raw_tokens,
            "summary": summary,
            "hits": hits,
            "indexedStats": stats,
        }
