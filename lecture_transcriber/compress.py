"""Shrinks finished recordings: aufnahme.wav (16 kHz PCM, ~115 MB/h) ->
aufnahme.m4a (AAC, ~15 MB/h).

Speech sounds the same; the M4A can still be played in the app and
transcribed again. The WAV is only deleted after the M4A was checked.
Recordings are kept as WAV while they are being recorded (crash safety).
"""

from __future__ import annotations

import threading
import time
import wave
from pathlib import Path
from typing import Callable, Optional

import numpy as np

BITRATE = 32_000  # bit/s, mono speech -> ~14 MB per hour


def compress_wav(src: Path, dst: Path, bitrate: int = BITRATE,
                 should_stop: Optional[Callable[[], bool]] = None) -> bool:
    """Encode a 16-bit mono/stereo WAV to AAC in an .m4a file.

    Returns False if stopped early (the partial file is removed).
    """
    import av

    src, dst = Path(src), Path(dst)
    tmp = dst.with_name(dst.stem + ".tmp" + dst.suffix)
    ok = False
    with wave.open(str(src), "rb") as wf:
        rate, channels, width = wf.getframerate(), wf.getnchannels(), wf.getsampwidth()
        if width != 2:
            raise ValueError("nur 16-Bit-WAV wird unterstützt")
        out = av.open(str(tmp), "w", format="ipod")
        try:
            stream = out.add_stream("aac", rate=rate)
            stream.layout = "mono"
            stream.bit_rate = bitrate
            block = rate * 10
            pts = 0
            while True:
                if should_stop is not None and should_stop():
                    break
                raw = wf.readframes(block)
                if not raw:
                    ok = True
                    break
                pcm = np.frombuffer(raw, dtype="<i2")
                if channels > 1:
                    pcm = pcm.reshape(-1, channels).mean(axis=1).astype("<i2")
                frame = av.AudioFrame.from_ndarray(pcm.reshape(1, -1), format="s16", layout="mono")
                frame.sample_rate = rate
                frame.pts = pts
                pts += len(pcm)
                for packet in stream.encode(frame):
                    out.mux(packet)
            if ok:
                for packet in stream.encode(None):
                    out.mux(packet)
        finally:
            out.close()
    if not ok:
        tmp.unlink(missing_ok=True)
        return False
    tmp.replace(dst)
    return True


def audio_duration(path: Path) -> float:
    import av

    with av.open(str(path)) as c:
        if c.duration:
            return c.duration / 1_000_000
        s = c.streams.audio[0]
        return float(s.duration * s.time_base) if s.duration else 0.0


def wav_duration(path: Path) -> float:
    with wave.open(str(path), "rb") as wf:
        return wf.getnframes() / wf.getframerate()


def compress_session(session: Path, should_stop: Optional[Callable[[], bool]] = None) -> Optional[Path]:
    """aufnahme.wav -> aufnahme.m4a; the WAV is deleted after a check."""
    wav = Path(session) / "aufnahme.wav"
    m4a = Path(session) / "aufnahme.m4a"
    if not wav.exists():
        return None
    if not compress_wav(wav, m4a, should_stop=should_stop):
        return None
    if abs(audio_duration(m4a) - wav_duration(wav)) > 1.5:  # something went wrong: keep the WAV
        m4a.unlink(missing_ok=True)
        raise RuntimeError("Komprimierte Datei unvollständig")
    wav.unlink()
    return m4a


class Compressor:
    """Background worker that compresses finished recordings, one at a time.

    It never runs while a lecture is being recorded or transcribed (no
    competition with the speech model) and skips recordings that were
    played in the app a moment ago.
    """

    def __init__(self, engine):
        self.engine = engine
        self._wake = threading.Event()
        self._thread: Optional[threading.Thread] = None
        self.done = 0

    def start(self):
        if self._thread is None:
            self._thread = threading.Thread(target=self._run, daemon=True, name="compress")
            self._thread.start()
        self.kick()

    def kick(self):
        self._wake.set()

    def _candidates(self):
        out = []
        for d in sorted(self.engine.output_dir.iterdir()) if self.engine.output_dir.exists() else []:
            if (d / "aufnahme.wav").exists() and (d / "info.json").exists():
                out.append(d)
        return out

    def _run(self):
        while True:
            self._wake.wait(600)
            self._wake.clear()
            time.sleep(3)  # let the app settle after a recording
            for session in self._candidates():
                if self.engine.busy:
                    break  # try again after the recording
                if self.engine.audio_recently_played(session.name):
                    continue
                if self.engine.state.get("session") == session.name and self.engine.busy:
                    continue
                try:
                    if compress_session(session, should_stop=lambda: self.engine.busy):
                        self.done += 1
                        self.engine._emit("log", {"text": f"Audio komprimiert: {session.name}"})
                except Exception as exc:  # keep the WAV, try others
                    self.engine._emit("log", {"text": f"Komprimieren fehlgeschlagen ({session.name}): {exc}"})
