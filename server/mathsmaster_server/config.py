"""Settings, read once from environment variables (see server/deploy/mathsmaster.env.example)."""

from __future__ import annotations

import os
import shlex
from dataclasses import dataclass, field
from pathlib import Path


def _int(name: str, default: int) -> int:
    raw = os.environ.get(name, "").strip()
    return int(raw) if raw else default


def _str(name: str, default: str) -> str:
    raw = os.environ.get(name, "").strip()
    return raw if raw else default


def _runner_choice(name: str, default: str) -> str:
    val = _str(name, default).lower()
    return val if val in ("auto", "agy", "claude") else default


@dataclass
class Settings:
    data_dir: Path
    host: str = "127.0.0.1"
    port: int = 8787
    tokens_file: Path | None = None
    max_upload_mb: int = 1024
    max_json_body_mb: int = 40
    trash_days: int = 30

    # Claude Code
    claude_runner: str = "cli"  # "cli" (real CLI runners) or "fake" (canned replies, for demos)
    claude_bin: str = "claude"
    claude_model: str = "claude-opus-5-5"
    claude_model_threads: str = "claude-sonnet-5-5"
    claude_model_fast: str = "claude-sonnet-5-5"
    claude_effort_jobs: str = "medium"
    claude_effort_threads: str = "low"
    claude_effort_fast: str = "low"
    claude_tools: str = "Read,Glob,Grep,Write,Edit"
    claude_tools_threads: str = "Read"
    claude_extra_args: list[str] = field(default_factory=list)

    # Antigravity CLI (`agy`)
    agy_bin: str = "agy"
    agy_token_file: Path | None = None
    agy_model_jobs: str = "gemini-4-neon-medium"
    agy_model_threads: str = "gemini-4-neon-low"
    agy_model_fast: str = "gemini-4-hydrogen-low"
    agy_effort_jobs: str = "medium"
    agy_effort_threads: str = "low"
    agy_effort_fast: str = "low"
    agy_warm_idle_s: int = 300
    agy_cooldown_s: int = 300
    agy_extra_args: list[str] = field(default_factory=list)

    # Per-lane provider selection: "auto" | "agy" | "claude".
    # Direct Settings(...) defaults to "claude" for deterministic tests; Settings.from_env()
    # defaults to "auto" (uses `agy` whenever installed + signed in, else falls back to `claude`).
    jobs_runner: str = "claude"
    threads_runner: str = "claude"
    fast_runner: str = "claude"

    # Optional direct Gemini REST API for ultra-fast voice transcription (~1-2s).
    # When empty (default, $0-extra), voice transcription uses the fast `agy` runner.
    gemini_api_key: str = ""
    gemini_transcribe_model: str = "gemini-2.5-flash"
    audio_timeout_s: int = 180
    audio_chunk_seconds: int = 120

    # Instant Google Calendar push sync (see gcal.py): apps_script and/or service_account
    gcal_webhook_url: str = ""
    gcal_webhook_secret: str = ""
    gcal_calendar_name: str = "MathsMaster Supervisions"
    gcal_service_account_file: str = ""
    gcal_calendar_id: str = ""

    job_timeout_s: int = 6 * 3600
    thread_timeout_s: int = 30 * 60
    sheets_timeout_s: int = 45
    lectures_timeout_s: int = 600
    study_timeout_s: int = 45
    reasoning_timeout_s: int = 120
    job_concurrency: int = 1
    fast_concurrency: int = 2
    thread_concurrency: int = 2
    max_ai_procs: int = 2
    fix_rounds: int = 2

    # Scanned / handwritten PDFs: pages are rendered to images and read in chunks (claude/scan.py)
    scan_chunk_pages: int = 13
    scan_chunk_pages_agy: int = 18
    scan_long_edge: int = 1600
    scan_jpeg_quality: int = 80
    pdf_direct_max_mb: int = 18  # a bigger PDF is never sent whole: Claude Code's PDF reader stops at ~20 MB
    scan_chunk_timeout_s: int = 40 * 60
    scan_chunk_retries: int = 2

    @property
    def mirror_dir(self) -> Path:
        return self.data_dir / "mirror"

    @property
    def search_index_path(self) -> Path:
        return self.data_dir / "cache" / "search-index.sqlite3"

    @property
    def solutions_dir(self) -> Path:
        return self.data_dir / "solutions"

    @property
    def supervisions_path(self) -> Path:
        return self.data_dir / "supervisions.json"

    @property
    def calendar_token_path(self) -> Path:
        return self.data_dir / "calendar_token.txt"

    @property
    def tokens_path(self) -> Path:
        return self.tokens_file or (self.data_dir / "tokens.json")

    @property
    def agy_token_path(self) -> Path:
        return self.agy_token_file or (Path.home() / ".gemini" / "antigravity-cli" / "antigravity-oauth-token")

    @property
    def max_upload_bytes(self) -> int:
        return self.max_upload_mb * 1024 * 1024

    @property
    def max_json_body_bytes(self) -> int:
        return self.max_json_body_mb * 1024 * 1024

    @classmethod
    def from_env(cls) -> "Settings":
        tokens = os.environ.get("MM_TOKENS_FILE", "").strip()
        agy_tok = os.environ.get("MM_AGY_TOKEN_FILE", "").strip()
        return cls(
            data_dir=Path(_str("MM_DATA_DIR", "/var/lib/mathsmaster")),
            host=_str("MM_HOST", "127.0.0.1"),
            port=_int("MM_PORT", 8787),
            tokens_file=Path(tokens) if tokens else None,
            max_upload_mb=_int("MM_MAX_UPLOAD_MB", 1024),
            max_json_body_mb=max(1, _int("MM_MAX_JSON_BODY_MB", 40)),
            trash_days=_int("MM_TRASH_DAYS", 30),
            claude_runner=_str("MM_CLAUDE_RUNNER", "cli"),
            claude_bin=_str("MM_CLAUDE_BIN", "claude"),
            claude_model=_str("MM_CLAUDE_MODEL", "claude-opus-5-5"),
            claude_model_threads=_str("MM_CLAUDE_MODEL_THREADS", "claude-sonnet-5-5"),
            claude_model_fast=_str("MM_CLAUDE_MODEL_FAST", "claude-sonnet-5-5"),
            claude_effort_jobs=_str("MM_CLAUDE_EFFORT_JOBS", "medium"),
            claude_effort_threads=_str("MM_CLAUDE_EFFORT_THREADS", "low"),
            claude_effort_fast=_str("MM_CLAUDE_EFFORT_FAST", "low"),
            claude_tools=_str("MM_CLAUDE_TOOLS", "Read,Glob,Grep,Write,Edit"),
            claude_tools_threads=_str("MM_CLAUDE_TOOLS_THREADS", "Read"),
            claude_extra_args=shlex.split(os.environ.get("MM_CLAUDE_EXTRA_ARGS", "")),
            agy_bin=_str("MM_AGY_BIN", "agy"),
            agy_token_file=Path(agy_tok) if agy_tok else None,
            agy_model_jobs=_str("MM_AGY_MODEL_JOBS", "gemini-4-neon-medium"),
            agy_model_threads=_str("MM_AGY_MODEL_THREADS", "gemini-4-neon-low"),
            agy_model_fast=_str("MM_AGY_MODEL_FAST", "gemini-4-hydrogen-low"),
            agy_effort_jobs=_str("MM_AGY_EFFORT_JOBS", "medium"),
            agy_effort_threads=_str("MM_AGY_EFFORT_THREADS", "low"),
            agy_effort_fast=_str("MM_AGY_EFFORT_FAST", "low"),
            agy_warm_idle_s=max(1, _int("MM_AGY_WARM_IDLE_S", 300)),
            agy_cooldown_s=max(0, _int("MM_AGY_COOLDOWN_S", 300)),
            agy_extra_args=shlex.split(os.environ.get("MM_AGY_EXTRA_ARGS", "")),
            jobs_runner=_runner_choice("MM_JOBS_RUNNER", "auto"),
            threads_runner=_runner_choice("MM_THREADS_RUNNER", "auto"),
            fast_runner=_runner_choice("MM_FAST_RUNNER", "auto"),
            gemini_api_key=_str("MM_GEMINI_API_KEY", ""),
            gemini_transcribe_model=_str("MM_GEMINI_TRANSCRIBE_MODEL", "gemini-2.5-flash"),
            audio_timeout_s=_int("MM_AUDIO_TIMEOUT_S", 180),
            audio_chunk_seconds=max(10, _int("MM_AUDIO_CHUNK_SECONDS", 120)),
            gcal_webhook_url=_str("MM_GCAL_WEBHOOK_URL", ""),
            gcal_webhook_secret=_str("MM_GCAL_WEBHOOK_SECRET", ""),
            gcal_calendar_name=_str("MM_GCAL_CALENDAR_NAME", "MathsMaster Supervisions"),
            gcal_service_account_file=_str("MM_GCAL_SERVICE_ACCOUNT_FILE", ""),
            gcal_calendar_id=_str("MM_GCAL_CALENDAR_ID", ""),
            job_timeout_s=_int("MM_JOB_TIMEOUT_S", 6 * 3600),
            thread_timeout_s=_int("MM_THREAD_TIMEOUT_S", 30 * 60),
            sheets_timeout_s=_int("MM_SHEETS_TIMEOUT_S", 45),
            lectures_timeout_s=_int("MM_LECTURES_TIMEOUT_S", 600),
            study_timeout_s=_int("MM_STUDY_TIMEOUT_S", 45),
            reasoning_timeout_s=_int("MM_REASONING_TIMEOUT_S", 120),
            job_concurrency=max(1, _int("MM_JOB_CONCURRENCY", 1)),
            fast_concurrency=max(1, _int("MM_FAST_CONCURRENCY", 2)),
            thread_concurrency=max(1, _int("MM_THREAD_CONCURRENCY", 2)),
            max_ai_procs=max(1, _int("MM_MAX_AI_PROCS", 2)),
            fix_rounds=max(0, _int("MM_FIX_ROUNDS", 2)),
            scan_chunk_pages=max(1, _int("MM_SCAN_CHUNK_PAGES", 13)),
            scan_chunk_pages_agy=max(1, _int("MM_SCAN_CHUNK_PAGES_AGY", 18)),
            scan_long_edge=max(400, _int("MM_SCAN_LONG_EDGE", 1600)),
            scan_jpeg_quality=min(95, max(30, _int("MM_SCAN_JPEG_QUALITY", 80))),
            pdf_direct_max_mb=max(1, _int("MM_PDF_DIRECT_MAX_MB", 18)),
            scan_chunk_timeout_s=_int("MM_SCAN_CHUNK_TIMEOUT_S", 40 * 60),
            scan_chunk_retries=max(0, _int("MM_SCAN_CHUNK_RETRIES", 2)),
        )
