"""v0.32: long recordings are auto-chunked; short ones keep the direct path."""
from __future__ import annotations

import base64
import json
from pathlib import Path

from mathsmaster_server.audio import AudioTranscriber
from mathsmaster_server.claude.runner import FakeRunner, RunEvent
from mathsmaster_server.config import Settings


def test_short_and_long(tmp_path, monkeypatch):
    import mathsmaster_server.audio as audio
    from fastapi.testclient import TestClient
    from mathsmaster_server.app import create_app
    from mathsmaster_server.auth import TokenStore

    seen: list = []

    def handler(req):
        f = sorted(req.cwd.iterdir())[0]
        seen.append((f.name, f.read_bytes(), req.cwd))
        return [RunEvent("result", {"text": json.dumps({"text": "t-" + f.read_bytes().decode()})})]

    s = Settings(data_dir=tmp_path / "data")
    _d, tok = TokenStore(s.tokens_path).add("iPad")
    hdr = {"Authorization": f"Bearer {tok}"}
    with TestClient(create_app(s, runner=FakeRunner(handler))) as c:
        tr: AudioTranscriber = c.app.state.audio
        monkeypatch.setattr(audio.shutil, "which", lambda n: "/usr/bin/" + n)

        async def probe(self, path):
            return 300.0

        async def split(self, src, out_dir, seconds):
            outs = []
            for i, t in enumerate(["c0", "c1", "c2"]):
                p = out_dir / f"chunk-{i:04d}.wav"
                p.write_bytes(t.encode())
                outs.append(p)
            return outs

        monkeypatch.setattr(AudioTranscriber, "_probe_duration", probe)
        monkeypatch.setattr(AudioTranscriber, "_split_chunks", split)

        # Short payload (<256KB): direct path, no chunking.
        r = c.post("/v1/audio/transcribe", headers=hdr,
                   json={"mediaType": "audio/m4a", "data": base64.b64encode(b"short").decode()})
        assert r.status_code == 200 and r.json()["text"] == "t-short"
        assert [x[0] for x in seen] == ["recording.m4a"]

        # Long payload: chunked, stitched in order, temp dirs removed.
        seen.clear()
        big = b"x" * (300 * 1024)
        r = c.post("/v1/audio/transcribe", headers=hdr,
                   json={"mediaType": "audio/m4a", "data": base64.b64encode(big).decode()})
        assert r.status_code == 200, r.text
        assert r.json()["text"] == "t-c0 t-c1 t-c2"
        assert len(seen) == 3
        assert all(not Path(x[2]).exists() for x in seen)

        # Missing ffmpeg: graceful direct fallback.
        seen.clear()
        monkeypatch.setattr(audio.shutil, "which", lambda n: None)
        r = c.post("/v1/audio/transcribe", headers=hdr,
                   json={"mediaType": "audio/m4a", "data": base64.b64encode(big).decode()})
        assert r.status_code == 200 and r.json()["text"].startswith("t-xxx")
        assert len(seen) == 1


def test_chunked_skips_base64_for_cli_runner_and_reads_inside_gate(tmp_path, monkeypatch):
    import asyncio
    import mathsmaster_server.audio as audio
    from mathsmaster_server.claude.runner import RunnerRouter

    s = Settings(data_dir=tmp_path / "data", fast_concurrency=1)
    tr = AudioTranscriber(s, RunnerRouter(s, override=FakeRunner()))
    monkeypatch.setattr(audio.shutil, "which", lambda n: "/usr/bin/" + n)

    async def probe(self, path):
        return 300.0

    async def split(self, src, out_dir, seconds):
        outs = []
        for i in range(4):
            p = out_dir / f"chunk-{i:04d}.wav"
            p.write_bytes(f"chunk{i}".encode())
            outs.append(p)
        return outs

    monkeypatch.setattr(AudioTranscriber, "_probe_duration", probe)
    monkeypatch.setattr(AudioTranscriber, "_split_chunks", split)

    seen_b64: list[str] = []
    in_flight = 0
    max_in_flight = 0

    async def fake_transcribe_one(decoded, context_hint):
        nonlocal in_flight, max_in_flight
        in_flight += 1
        max_in_flight = max(max_in_flight, in_flight)
        seen_b64.append(decoded.clean_b64)
        await asyncio.sleep(0.02)
        in_flight -= 1
        return "fake", "m", decoded.raw.decode()

    monkeypatch.setattr(tr, "_transcribe_one", fake_transcribe_one)
    decoded = audio.DecodedAudio("audio/m4a", ".m4a", "audio/mp4", b"x" * (300 * 1024), "")
    res = asyncio.run(tr._transcribe_chunked(decoded, None))
    assert res == ("fake", "m", "chunk0 chunk1 chunk2 chunk3")
    assert seen_b64 == ["", "", "", ""]  # base64 skipped when using CLI runner
    assert max_in_flight == 1


def test_probe_and_split_kill_subprocess_on_timeout_and_cancel(tmp_path, monkeypatch):
    import asyncio
    import mathsmaster_server.audio as audio
    from mathsmaster_server.claude.runner import RunnerRouter

    s = Settings(data_dir=tmp_path / "data")
    tr = AudioTranscriber(s, RunnerRouter(s, override=FakeRunner()))
    monkeypatch.setattr(audio.shutil, "which", lambda n: "/usr/bin/" + n)

    class FakeProc:
        def __init__(self):
            self.returncode = None
            self.killed = False
            self.waited = False

        async def communicate(self):
            await asyncio.sleep(10)
            return b"", b""

        async def wait(self):
            if not self.killed:
                await asyncio.sleep(10)
            self.waited = True
            self.returncode = -9
            return -9

        def kill(self):
            self.killed = True
            self.returncode = None

    procs: list[FakeProc] = []

    async def fake_exec(*args, **kwargs):
        p = FakeProc()
        procs.append(p)
        return p

    monkeypatch.setattr(asyncio, "create_subprocess_exec", fake_exec)

    async def timeout_wait_for(coro, timeout):
        coro.close()
        raise asyncio.TimeoutError

    monkeypatch.setattr(asyncio, "wait_for", timeout_wait_for)

    async def run():
        assert await tr._probe_duration(tmp_path / "a.m4a") is None
        assert await tr._split_chunks(tmp_path / "a.m4a", tmp_path, 120) == []

    asyncio.run(run())
    assert len(procs) == 2
    assert all(p.killed and p.waited for p in procs)


def test_bootstrap_installs_ffmpeg():
    bootstrap = Path(__file__).resolve().parents[1] / "deploy" / "bootstrap.sh"
    text = bootstrap.read_text("utf-8")
    assert "poppler-utils ffmpeg" in text
