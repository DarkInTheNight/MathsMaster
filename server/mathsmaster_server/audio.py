"""Maths-aware voice transcription (`POST /v1/audio/transcribe`).

Backend priority:
1. If `MM_GEMINI_API_KEY` is configured, call the Gemini REST API
   (`MM_GEMINI_TRANSCRIBE_MODEL`, default `gemini-2.5-flash`) with inline audio +
   a Cambridge Maths transcription prompt for ~1-2 s ultra-fast transcription.
2. Otherwise ($0-extra default), stage the audio file in a temporary directory
   and run the fast AI lane (`agy` `gemini-4-hydrogen-low`, reading the audio
   file with `read_file`).
"""

from __future__ import annotations

import asyncio
import base64
import binascii
import contextlib
import shutil
import logging
import re
import tempfile
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

import httpx

from .claude.jobs import RunFailed, run_claude
from .claude.runner import RunRequest, RunnerRouter
from .config import Settings
from .util import parse_json_payload

log = logging.getLogger("mathsmaster.audio")

MAX_AUDIO_BYTES = 75 * 1024 * 1024
MAX_CONTEXT_HINT_CHARS = 1000

# Maps normalized MIME type -> (file extension, Gemini REST API inlineData mimeType)
AUDIO_MEDIA_TYPES: dict[str, tuple[str, str]] = {
    "audio/m4a": (".m4a", "audio/mp4"),
    "audio/x-m4a": (".m4a", "audio/mp4"),
    "audio/mp4": (".mp4", "audio/mp4"),
    "audio/wav": (".wav", "audio/wav"),
    "audio/x-wav": (".wav", "audio/wav"),
    "audio/wave": (".wav", "audio/wav"),
    "audio/webm": (".webm", "audio/webm"),
}

TRANSCRIBE_SCHEMA = {
    "type": "object",
    "properties": {
        "text": {"type": "string"},
    },
    "required": ["text"],
}

_GEMINI_API_BASE = "https://generativelanguage.googleapis.com/v1beta/models"

_CAMBRIDGE_MATHS_VOCAB = (
    "Cambridge Mathematical Tripos terminology and course names: "
    "supo (supervision), Tripos, Part IA/IB/II/III, DAMTP, DPMMS, CMS, example sheet, "
    "Linear Algebra, Groups Rings and Modules, Analysis and Topology, Metric and Topological Spaces, "
    "Complex Analysis, Complex Methods, Geometry, Variational Principles, Methods, Quantum Mechanics, "
    "Electromagnetism, Fluid Dynamics, Numerical Analysis, Statistics, Optimisation, Markov Chains, "
    "Probability, Number Theory, Galois Theory, Representation Theory, Algebraic Topology, "
    "Differential Geometry, General Relativity, Stochastic Financial Models, "
    "Cauchy-Schwarz, Bolzano-Weierstrass, Heine-Borel, Lebesgue, Hausdorff, homeomorphism, "
    "diffeomorphism, bijection, homomorphism, isomorphism, eigenvalue, eigenvector, Hilbert space, "
    "Banach space, Fourier, Laplace, Sturm-Liouville, Green's function, Euler-Lagrange, "
    "Lagrange multiplier, Navier-Stokes, Stokes' theorem, Sylow, Cayley-Hamilton, rank-nullity."
)


class AudioError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


@dataclass
class DecodedAudio:
    media_type: str
    ext: str
    gemini_mime_type: str
    raw: bytes
    clean_b64: str = ""


def decode_audio_payload(media_type: str, data: str) -> DecodedAudio:
    mt_raw = (media_type or "").split(";", 1)[0].strip().lower()
    spec = AUDIO_MEDIA_TYPES.get(mt_raw)
    if spec is None:
        raise AudioError(
            400,
            "bad_audio",
            f"unsupported audio mediaType {media_type!r}; expected audio/m4a, audio/mp4, audio/wav, or audio/webm",
        )
    if not isinstance(data, str) or not data.strip():
        raise AudioError(400, "bad_audio", "audio data must not be empty")
    compact = re.sub(r"\s+", "", data)
    # Fast upper-bound check before allocating full decoded bytes (base64 expands by ~4/3).
    if len(compact) > (MAX_AUDIO_BYTES * 4 // 3) + 16:
        raise AudioError(413, "too_large", "decoded audio exceeds 75 MB limit")
    try:
        raw = base64.b64decode(compact, validate=True)
    except (binascii.Error, ValueError) as exc:
        raise AudioError(400, "bad_audio", "audio data must be valid base64") from exc
    if not raw:
        raise AudioError(400, "bad_audio", "audio data is empty")
    if len(raw) > MAX_AUDIO_BYTES:
        raise AudioError(413, "too_large", "decoded audio exceeds 75 MB limit")
    ext, gemini_mime = spec
    return DecodedAudio(
        media_type=mt_raw,
        ext=ext,
        gemini_mime_type=gemini_mime,
        raw=raw,
        clean_b64=compact,
    )


def _clean_hint(context_hint: str | None) -> str:
    if not context_hint or not isinstance(context_hint, str):
        return ""
    return " ".join(context_hint.split())[:MAX_CONTEXT_HINT_CHARS].strip()


def gemini_transcribe_prompt(context_hint: str | None = None) -> str:
    hint = _clean_hint(context_hint)
    parts = [
        "Transcribe the spoken audio accurately into clean, natural English text for a Cambridge mathematics student.",
        f"Pay special attention to {_CAMBRIDGE_MATHS_VOCAB}",
    ]
    if hint:
        parts.append(f"Context hint from the app: {hint}")
    parts.append(
        "Rules:\n"
        "- Return ONLY the verbatim transcript text (no timestamps, no speaker labels, no commentary or preamble).\n"
        "- Preserve course names, mathematical terms, times, days, and 'supo' / 'supervision' accurately.\n"
        "- If the audio is completely silent or contains no intelligible speech, return an empty string."
    )
    return "\n\n".join(parts)


def runner_transcribe_prompt(audio_filename: str, context_hint: str | None = None) -> str:
    hint = _clean_hint(context_hint)
    parts = [
        f"# Task: transcribe voice recording `{audio_filename}`",
        f"Open and listen to `{audio_filename}` using `read_file` / `Read`.",
        "Transcribe the spoken audio accurately into clean, natural English text for a Cambridge mathematics student.",
        f"Pay special attention to {_CAMBRIDGE_MATHS_VOCAB}",
    ]
    if hint:
        parts.append(f"Context hint from the app: {hint}")
    parts.append(
        "Rules:\n"
        "- Transcribe ONLY what is spoken — no commentary, timestamps, speaker labels, or preamble.\n"
        "- Preserve course names, mathematical terms, times, days, and 'supo' / 'supervision' accurately.\n"
        "- If the audio is silent or has no intelligible speech, return an empty string.\n"
        '- Return ONLY valid JSON matching the schema: {"text": "..."}'
    )
    return "\n\n".join(parts)


def _extract_transcript_text(result: dict) -> str:
    """Extract clean transcript text from runner output, unwrapping JSON (including double-encoded)."""
    payload = parse_json_payload(result)
    if payload is not None and isinstance(payload.get("text"), str):
        text = payload["text"].strip()
    else:
        raw_text = result.get("text")
        if not isinstance(raw_text, str):
            raise AudioError(502, "bad_output", "AI runner did not return transcribed text")
        text = raw_text.strip()

    # Unwrap if the model or schema wrapper nested `{"text": "..."}` as a JSON string.
    for _ in range(2):
        if text.startswith("{") and text.endswith("}"):
            nested = parse_json_payload({"text": text})
            if nested is not None and isinstance(nested.get("text"), str):
                text = nested["text"].strip()
                continue
        break
    return text


class AudioTranscriber:
    """Maths-aware voice transcription via Gemini REST API (when configured) or fast `agy` lane."""

    def __init__(
        self,
        settings: Settings,
        router: RunnerRouter,
        *,
        http_client_factory: Callable[[], httpx.AsyncClient] | None = None,
    ):
        self.settings = settings
        self.router = router
        self._sem = asyncio.Semaphore(settings.fast_concurrency)
        self._http_client_factory = http_client_factory

    def available(self) -> bool:
        return bool(self.settings.gemini_api_key.strip()) or self.router.available_for("fast")

    def _make_client(self) -> httpx.AsyncClient:
        if self._http_client_factory is not None:
            return self._http_client_factory()
        return httpx.AsyncClient(timeout=float(self.settings.audio_timeout_s))

    async def _transcribe_gemini(
        self,
        decoded: DecodedAudio,
        context_hint: str | None,
    ) -> tuple[str, str]:
        api_key = self.settings.gemini_api_key.strip()
        model = self.settings.gemini_transcribe_model.strip() or "gemini-2.5-flash"
        url = f"{_GEMINI_API_BASE}/{model}:generateContent"
        b64_data = decoded.clean_b64 or base64.b64encode(decoded.raw).decode("ascii")
        body = {
            "contents": [
                {
                    "parts": [
                        {"text": gemini_transcribe_prompt(context_hint)},
                        {
                            "inlineData": {
                                "mimeType": decoded.gemini_mime_type,
                                "data": b64_data,
                            }
                        },
                    ]
                }
            ],
            "generationConfig": {"temperature": 0.0},
        }
        headers = {
            "Content-Type": "application/json",
            "x-goog-api-key": api_key,
        }
        try:
            async with self._make_client() as client:
                resp = await client.post(url, json=body, headers=headers)
        except httpx.TimeoutException as exc:
            raise AudioError(504, "timeout", f"Gemini transcription timed out after {self.settings.audio_timeout_s}s") from exc
        except httpx.HTTPError as exc:
            raise AudioError(502, "gemini_error", f"Gemini request failed: {exc}") from exc

        if resp.status_code in (401, 403):
            raise AudioError(503, "gemini_auth", "Gemini API key rejected (401/403)")
        if resp.status_code == 429:
            raise AudioError(429, "gemini_limit", "Gemini API rate limit or quota exceeded")
        if resp.status_code >= 500:
            raise AudioError(502, "gemini_error", f"Gemini API returned HTTP {resp.status_code}")
        if resp.status_code >= 400:
            detail = ""
            try:
                err_obj = resp.json().get("error") or {}
                detail = str(err_obj.get("message") or "")[:300]
            except Exception:
                detail = resp.text[:300]
            raise AudioError(502, "gemini_error", f"Gemini API error ({resp.status_code}): {detail}".strip())

        try:
            data = resp.json()
        except ValueError as exc:
            raise AudioError(502, "bad_output", "Gemini API returned non-JSON response") from exc

        candidates = data.get("candidates")
        if not isinstance(candidates, list) or not candidates:
            raise AudioError(502, "bad_output", "Gemini API returned no transcription candidates")
        parts = ((candidates[0].get("content") or {}).get("parts")) or []
        chunks: list[str] = []
        for part in parts:
            if isinstance(part, dict) and not part.get("thought"):
                t = part.get("text")
                if isinstance(t, str):
                    chunks.append(t)
        text = "".join(chunks).strip()
        return model, text

    async def _transcribe_runner(
        self,
        decoded: DecodedAudio,
        context_hint: str | None,
    ) -> tuple[str, str, str]:
        lane = self.router.resolve("fast")
        if not self.router.available_for("fast"):
            raise AudioError(503, "ai_unavailable", f"AI runner ({lane.provider}) is not available on this server")
        async with self._sem:
            with tempfile.TemporaryDirectory(prefix="mm-audio-") as tmp:
                root = Path(tmp)
                filename = f"recording{decoded.ext}"
                await asyncio.to_thread((root / filename).write_bytes, decoded.raw)
                prompt = runner_transcribe_prompt(filename, context_hint)
                while True:
                    req = RunRequest(
                        prompt=prompt,
                        cwd=root,
                        session_id=str(uuid.uuid4()),
                        resume=False,
                        model=lane.model,
                        tools="Read",
                        effort=lane.effort,
                        timeout_s=self.settings.audio_timeout_s,
                        extra_args=lane.extra_args,
                        no_session_persistence=True,
                        disable_auto_memory=True,
                        json_schema=None,
                        warm=False,
                    )
                    try:
                        result = await run_claude(lane.runner, req, lambda _ev: None)
                        break
                    except RunFailed as exc:
                        fb = self.router.fallback_for("fast", lane, exc.code)
                        if fb is not None:
                            log.warning(
                                "audio transcribe: %s failed (%s); falling back to %s",
                                lane.provider,
                                exc.code,
                                fb.provider,
                            )
                            lane = fb
                            continue
                        status = {
                            "claude_auth": 503,
                            "claude_missing": 503,
                            "claude_limit": 429,
                            "timeout": 504,
                        }.get(exc.code, 502)
                        raise AudioError(status, exc.code, exc.message) from exc

        text = _extract_transcript_text(result)
        return lane.provider, lane.model, text

    async def _transcribe_one(self, decoded: DecodedAudio, context_hint: str | None) -> tuple[str, str, str]:
        """Transcribe a single audio payload. Returns (provider, model, text)."""
        if self.settings.gemini_api_key.strip():
            try:
                model, text = await self._transcribe_gemini(decoded, context_hint)
                return "gemini", model, text
            except AudioError as exc:
                # Fall back to the fast local runner on transient/quota Gemini errors when available.
                if exc.code in ("gemini_limit", "gemini_error", "timeout") and self.router.available_for("fast"):
                    log.warning("audio transcribe: Gemini failed (%s); falling back to fast runner", exc.code)
                else:
                    raise
        return await self._transcribe_runner(decoded, context_hint)

    @staticmethod
    async def _kill_proc(proc: asyncio.subprocess.Process | None) -> None:
        if proc is None or proc.returncode is not None:
            return
        with contextlib.suppress(ProcessLookupError):
            proc.kill()
        with contextlib.suppress(Exception):
            await proc.wait()

    async def _probe_duration(self, path: Path) -> float | None:
        ffprobe = shutil.which("ffprobe")
        if not ffprobe or not shutil.which("ffmpeg"):
            return None
        proc: asyncio.subprocess.Process | None = None
        try:
            proc = await asyncio.create_subprocess_exec(
                ffprobe, "-v", "error", "-show_entries", "format=duration",
                "-of", "default=noprint_wrappers=1:nokey=1", str(path),
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
            )
            out, _ = await asyncio.wait_for(proc.communicate(), timeout=60)
            return float(out.decode().strip()) if proc.returncode == 0 else None
        except asyncio.CancelledError:
            await self._kill_proc(proc)
            raise
        except Exception:
            await self._kill_proc(proc)
            return None

    async def _split_chunks(self, src: Path, out_dir: Path, seconds: int) -> list[Path]:
        ffmpeg = shutil.which("ffmpeg")
        if not ffmpeg:
            return []
        proc: asyncio.subprocess.Process | None = None
        try:
            proc = await asyncio.create_subprocess_exec(
                ffmpeg, "-v", "error", "-y", "-i", str(src), "-vn", "-ac", "1", "-ar", "16000",
                "-f", "segment", "-segment_time", str(seconds), "-reset_timestamps", "1",
                str(out_dir / "chunk-%04d.wav"),
                stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
            )
            await asyncio.wait_for(proc.wait(), timeout=max(120, self.settings.audio_timeout_s))
            if proc.returncode != 0:
                return []
        except asyncio.CancelledError:
            await self._kill_proc(proc)
            raise
        except Exception:
            await self._kill_proc(proc)
            return []
        return sorted(out_dir.glob("chunk-*.wav"))

    async def _transcribe_chunked(self, decoded: DecodedAudio, context_hint: str | None) -> tuple[str, str, str] | None:
        """Split long audio with ffmpeg and transcribe chunks in order. Returns None to use the direct path."""
        seconds = max(10, int(self.settings.audio_chunk_seconds))
        if not shutil.which("ffprobe") or not shutil.which("ffmpeg"):
            return None
        with tempfile.TemporaryDirectory(prefix="mm-audio-chunk-") as tmp:
            root = Path(tmp)
            src = root / f"source{decoded.ext}"
            await asyncio.to_thread(src.write_bytes, decoded.raw)
            duration = await self._probe_duration(src)
            if duration is None or duration <= seconds + 1:
                return None
            out_dir = root / "chunks"
            out_dir.mkdir()
            chunks = await self._split_chunks(src, out_dir, seconds)
            if len(chunks) < 2:
                return None
            await asyncio.to_thread(src.unlink)
            gate = asyncio.Semaphore(max(1, self.settings.fast_concurrency))
            needs_b64 = bool(self.settings.gemini_api_key.strip())

            async def one(path: Path) -> tuple[str, str, str]:
                async with gate:
                    raw = await asyncio.to_thread(path.read_bytes)
                    clean_b64 = base64.b64encode(raw).decode("ascii") if needs_b64 else ""
                    d = DecodedAudio("audio/wav", ".wav", "audio/wav", raw, clean_b64)
                    return await self._transcribe_one(d, context_hint)

            results = await asyncio.gather(*(one(c) for c in chunks))
        texts = [r[2].strip() for r in results if r[2].strip()]
        return results[0][0], results[0][1], " ".join(texts)

    async def transcribe(
        self,
        *,
        media_type: str,
        data: str,
        context_hint: str | None = None,
    ) -> dict:
        decoded = await asyncio.to_thread(decode_audio_payload, media_type, data)
        started = time.monotonic()

        triple = None
        # Fast path: tiny payloads (well under 120 s of compressed speech) never need probing.
        if len(decoded.raw) > 256 * 1024:
            triple = await self._transcribe_chunked(decoded, context_hint)
        if triple is None:
            triple = await self._transcribe_one(decoded, context_hint)
        provider, model, text = triple
        return {
            "provider": provider,
            "model": model,
            "durationMs": int((time.monotonic() - started) * 1000),
            "text": text,
        }
