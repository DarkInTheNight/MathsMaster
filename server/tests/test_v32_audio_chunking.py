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
