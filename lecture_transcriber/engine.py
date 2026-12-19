"""The engine: owns the speech model and runs one job at a time.

Jobs are either a live recording (microphone -> split at pauses ->
transcribe) or the transcription of an existing audio/video file. Both are
written incrementally to a session folder. The UI and the CLI subscribe to
events via `Engine.on(callback)`.

Recording and transcription run in separate threads, so audio is never
dropped even if recognition briefly falls behind. There is no time limit.
"""

from __future__ import annotations

import json
import os
import queue
import shutil
import subprocess
import sys
import threading
import time
from datetime import datetime
from pathlib import Path
from typing import Callable, Dict, Iterator, List, Optional, Tuple

import numpy as np

from .align import map_word_times
from .audio import SAMPLE_RATE, FileSource, MicrophoneSource, decode_audio, decode_range
from .compress import Compressor
from .export import find_audio
from .output import (TranscriptWriter, WavRecorder, fmt_clock, new_session_dir,
                     read_transcript, read_with_cues, rewrite_transcript)
from .segmenter import Chunk, Segmenter
from .textfix import Corrections, fix_text
from .transcriber import Segment, Transcriber

Listener = Callable[[str, dict], None]


# How the live stream is cut into chunks. Whisper always computes a full
# 30-second window, no matter how short the chunk is, so long chunks need far
# less computation per minute of audio -- at the price of the text appearing
# later.
LIVE_CHUNKS = dict(min_seconds=6.0, max_seconds=25.0)   # text after ~6-25 s
ECO_CHUNKS = dict(min_seconds=20.0, max_seconds=28.0)   # power saving: ~20-30 s


def chunks_of_file(audio: np.ndarray) -> Iterator[Chunk]:
    """Split a whole recording at pauses (long chunks: no latency needed)."""
    seg = Segmenter(**ECO_CHUNKS)
    block = SAMPLE_RATE  # feed 1 s blocks
    for i in range(0, len(audio), block):
        yield from seg.push(audio[i : i + block])
    yield from seg.flush()


class KeepAwake:
    """Keeps the Mac awake and the app at full speed while a job runs.

    * `caffeinate` prevents idle sleep.
    * An NSProcessInfo activity stops macOS from throttling the app
      ("App Nap") while its window is in the background, e.g. while you
      take notes in another app during a long lecture.
    """

    def __init__(self):
        self._proc = None
        self._activity = None

    def __enter__(self):
        if sys.platform == "darwin":
            try:
                self._proc = subprocess.Popen(["caffeinate", "-i", "-w", str(os.getpid())])
            except OSError:
                self._proc = None
            try:
                from Foundation import NSProcessInfo

                user_initiated = 0x00FFFFFF | (1 << 20)  # NSActivityUserInitiated
                latency_critical = 0xFF00000000  # NSActivityLatencyCritical
                self._activity = NSProcessInfo.processInfo().beginActivityWithOptions_reason_(
                    user_initiated | latency_critical, "Vorlesung wird aufgenommen"
                )
            except Exception:  # pyobjc missing (CLI-only install)
                self._activity = None
        return self

    def __exit__(self, *exc):
        if self._proc is not None:
            self._proc.terminate()
            self._proc = None
        if self._activity is not None:
            try:
                from Foundation import NSProcessInfo

                NSProcessInfo.processInfo().endActivity_(self._activity)
            except Exception:
                pass
            self._activity = None


def _clean_folder(folder) -> str:
    return " ".join(str(folder or "").split())[:60]


class Engine:
    def __init__(
        self,
        output_dir: str,
        model: Optional[str] = None,
        language: str = "de",
        backend: str = "auto",
        beam_size: int = 5,
    ):
        self.output_dir = Path(output_dir).expanduser()
        self.output_dir.mkdir(parents=True, exist_ok=True)
        self._model_args = dict(model=model, language=language, backend=backend, beam_size=beam_size)
        # German legal notation (§ 823 Abs. 1 BGB) only makes sense for German.
        self.legal_format = (language or "de").lower() in ("de", "auto")
        self.corrections = Corrections(self.output_dir / ".korrekturen.json")
        self.compressor = Compressor(self)  # started by the app: WAV -> M4A after recordings
        self._compress = False
        self._audio_access: Dict[str, float] = {}
        self._align_lock = threading.Lock()
        self._align_cache: Dict[tuple, List[List[float]]] = {}
        self._listeners: List[Listener] = []
        self._transcriber: Optional[Transcriber] = None
        self._model_ready = threading.Event()
        self._model_error: Optional[str] = None
        self._lock = threading.RLock()
        self._job_thread: Optional[threading.Thread] = None
        self._source = None
        self._make_source: Optional[Callable[[], object]] = None
        self._cancel = threading.Event()
        self._stop_req = threading.Event()
        self._pause_req = threading.Event()
        self._resumed = threading.Event()
        self.paragraphs: List[dict] = []
        self._writer: Optional[TranscriptWriter] = None  # transcript being written right now
        self._final_ids: Dict[str, List[int]] = {}  # paragraph ids of finished jobs
        self.state: Dict = {
            "mode": "idle",  # idle | recording | paused | finishing | file
            "model": "loading",  # loading | ready | error
            "model_desc": "",
            "model_error": "",
            "title": "",
            "session": "",
            "elapsed": 0.0,
            "level": -90.0,
            "backlog": 0,
            "progress": 0.0,
            "warning": "",
            "last_session": "",
            "eco": False,
        }

    def enable_compression(self):
        """Compress finished recordings (and older ones) in the background."""
        self._compress = True
        self.compressor.start()

    def audio_recently_played(self, session_id: str, seconds: float = 900) -> bool:
        return time.monotonic() - self._audio_access.get(session_id, -1e9) < seconds

    def touch_audio(self, session_id: str):
        self._audio_access[session_id] = time.monotonic()

    # -- events -------------------------------------------------------------
    def on(self, listener: Listener):
        self._listeners.append(listener)

    def _emit(self, event: str, data: dict):
        for listener in list(self._listeners):
            try:
                listener(event, data)
            except Exception:
                pass

    def _update(self, **changes):
        with self._lock:
            self.state.update(changes)
            snapshot = dict(self.state)
        self._emit("state", snapshot)

    def snapshot(self) -> dict:
        with self._lock:
            return {"state": dict(self.state), "paragraphs": list(self.paragraphs)}

    # -- model --------------------------------------------------------------
    def load_model_async(self):
        def load():
            try:
                tr = Transcriber(**self._model_args)
            except BaseException as exc:  # SystemExit from missing backends, too
                self._model_error = str(exc) or exc.__class__.__name__
                self._update(model="error", model_error=self._model_error)
            else:
                self._transcriber = tr
                self._update(model="ready", model_desc=tr.description)
            finally:
                self._model_ready.set()

        threading.Thread(target=load, daemon=True, name="model-loader").start()

    def _wait_model(self) -> Transcriber:
        self._model_ready.wait()
        if self._transcriber is None:
            raise RuntimeError(self._model_error or "Modell konnte nicht geladen werden")
        return self._transcriber

    # -- jobs ---------------------------------------------------------------
    @property
    def busy(self) -> bool:
        return self._job_thread is not None and self._job_thread.is_alive()

    def _new_session(self, title: str, kind: str, extra: Optional[dict] = None) -> Path:
        session = new_session_dir(str(self.output_dir), title)
        info = {
            "title": title or ("Vorlesung" if kind == "live" else "Aufnahme"),
            "started": datetime.now().isoformat(timespec="seconds"),
            "kind": kind,
            "duration": 0,
        }
        info.update(extra or {})
        (session / "info.json").write_text(json.dumps(info, ensure_ascii=False, indent=2), "utf-8")
        with self._lock:
            self.paragraphs = []
        self._emit("reset", {"title": info["title"], "session": session.name})
        return session

    @staticmethod
    def _finish_info(session: Path, **fields):
        path = session / "info.json"
        try:
            info = json.loads(path.read_text("utf-8"))
        except Exception:
            info = {}
        info.update(fields)
        path.write_text(json.dumps(info, ensure_ascii=False, indent=2), "utf-8")

    def _fix(self, text: str) -> str:
        return fix_text(text, self.corrections, legal=self.legal_format)

    def _publish(self, writer: TranscriptWriter, segments: List[Segment]):
        segments = [Segment(s.start, s.end, t) for s in segments if (t := self._fix(s.text))]
        if not segments:
            return
        with self._lock:
            item = writer.add_paragraph(segments)
            if item is None:
                return
            self.paragraphs.append(item)
        self._emit("paragraph", item)

    def _attach_writer(self, writer: TranscriptWriter):
        with self._lock:
            self._writer = writer

    def _close_writer(self, session: Path, writer: TranscriptWriter):
        with self._lock:
            writer.close()
            self._final_ids[session.name] = writer.ids()
            if self._writer is writer:
                self._writer = None

    def start_live(
        self,
        title: str = "",
        device: Optional[str] = None,
        prompt: str = "",
        source=None,
        save_audio: bool = True,
        eco: bool = False,
        folder: str = "",
    ) -> Path:
        """Start recording. Raises SystemExit/RuntimeError if the device can't be opened."""
        with self._lock:
            if self.busy:
                raise RuntimeError("Es läuft bereits eine Aufnahme oder Transkription.")
            if source is not None:
                self._make_source = lambda: source  # test input: continues where it stopped
            else:
                self._make_source = lambda: MicrophoneSource(device)
            src = self._make_source()
            src.start()  # fail early (permissions, unknown device) before creating files
            self._source = src
            self._cancel.clear()
            self._stop_req.clear()
            self._pause_req.clear()
            self._resumed.clear()
            session = self._new_session(title, "live", {"source": src.name, "eco": eco,
                                                         "folder": _clean_folder(folder)})
            self._job_thread = threading.Thread(
                target=self._live_job, args=(session, title, prompt, src, save_audio, eco),
                daemon=True, name="live-job",
            )
            self._update(mode="recording", title=title, session=session.name, elapsed=0.0,
                         backlog=0, warning="", progress=0.0, eco=eco)
            self._job_thread.start()
            return session

    def stop(self):
        """Stop the recording (also from pause). Remaining audio is still transcribed."""
        self._stop_req.set()
        src = self._source
        if src is not None:
            src.stop()

    def pause(self) -> bool:
        """Pause the recording. The microphone is released until `resume()`."""
        with self._lock:
            src = self._source
            if self.state["mode"] != "recording" or src is None or self._pause_req.is_set():
                return False
            self._resumed.clear()
            self._pause_req.set()
        src.stop()
        return True

    def resume(self):
        """Continue a paused recording in the same session (same files)."""
        with self._lock:
            if self.state["mode"] != "paused" or self._make_source is None:
                raise RuntimeError("Die Aufnahme ist nicht pausiert.")
            src = self._make_source()
            src.start()  # raises if the device is gone -> stays paused
            self._source = src
            self._pause_req.clear()
            self._resumed.set()

    def cancel(self):
        """Stop and skip the transcription of anything not yet processed."""
        self._cancel.set()
        self.stop()

    def wait(self, timeout: Optional[float] = None):
        t = self._job_thread
        if t is not None:
            t.join(timeout)

    POOR_WARNING = ("Die Spracherkennung versteht seit über einer Minute kaum etwas, obwohl "
                    "gesprochen wird. Kommt der Ton richtig an? Pegelanzeige und Audioquelle prüfen.")

    def _check_recognition(self, tr):
        """Warn early if speech is detected but hardly any text comes out
        (instead of the user noticing only at the end of the lecture)."""
        streak = getattr(tr, "poor_streak", 0)
        warning = self.state.get("warning", "")
        if streak >= 3 and not warning.startswith("Kein Ton"):
            self._update(warning=self.POOR_WARNING)
        elif streak == 0 and warning == self.POOR_WARNING:
            self._update(warning="")

    def _live_job(self, session: Path, title: str, prompt: str, src, save_audio: bool,
                  eco: bool = False):
        writer = TranscriptWriter(session, title)
        self._attach_writer(writer)
        recorder = WavRecorder(session / "aufnahme.wav") if save_audio else None
        segmenter = Segmenter(**(ECO_CHUNKS if eco else LIVE_CHUNKS))
        # Fewer UI updates in power-saving mode (each one makes the window redraw).
        status_interval = 1.0 if eco else 0.4
        loopback = any(k in src.name.lower() for k in ("blackhole", "loopback", "soundflower", "monitor"))
        chunks: "queue.Queue[Optional[Chunk]]" = queue.Queue()
        stats = {"audio": 0.0, "compute": 0.0}

        def worker():
            try:
                tr = self._wait_model()
            except RuntimeError as exc:
                self._update(warning=f"Spracherkennung nicht verfügbar: {exc}. "
                                     "Audio wird trotzdem aufgenommen.")
                return
            tr.reset(prompt)
            writer.set_note(tr.description)
            while True:
                chunk = chunks.get()
                if chunk is None or self._cancel.is_set():
                    return
                if not chunk.has_speech:
                    continue
                t = time.monotonic()
                try:
                    segments = tr.transcribe_chunk(chunk.audio, chunk.start, eco=eco)
                except Exception as exc:  # keep going, never lose the lecture
                    self._emit("log", {"text": f"Abschnitt übersprungen: {exc}"})
                    continue
                stats["compute"] += time.monotonic() - t
                stats["audio"] += len(chunk.audio) / SAMPLE_RATE
                self._publish(writer, segments)
                self._check_recognition(tr)

        worker_thread = threading.Thread(target=worker, daemon=True, name="transcribe")
        worker_thread.start()

        recorded = 0
        peak = 0.0
        recent: List[np.ndarray] = []
        last_status = 0.0
        reported_drops = 0
        awake = KeepAwake().__enter__()
        while True:
            for block in src.blocks():
                if recorder:
                    recorder.write(block)
                recorded += len(block)
                peak = max(peak, float(np.max(np.abs(block))) if len(block) else 0.0)
                recent.append(block)
                for chunk in segmenter.push(block):
                    chunks.put(chunk)
                now = time.monotonic()
                if now - last_status >= status_interval:
                    last_status = now
                    audio = np.concatenate(recent) if recent else np.zeros(1)
                    recent = []
                    rms = float(np.sqrt(np.mean(audio.astype(np.float64) ** 2)) + 1e-9)
                    elapsed = recorded / SAMPLE_RATE
                    warning = self.state.get("warning", "")
                    if elapsed > 4 and peak == 0.0:
                        if loopback:
                            warning = ("Kein Ton von " + src.name + ". Läuft der Ton über das "
                                       "„Gerät mit mehreren Ausgängen“? In Zoom/Teams als "
                                       "Lautsprecher „Wie System“ wählen.")
                        else:
                            warning = ("Kein Ton vom Mikrofon. Mikrofon-Zugriff erlauben: "
                                       "Systemeinstellungen › Datenschutz & Sicherheit › Mikrofon.")
                    elif warning.startswith("Kein Ton"):
                        warning = ""
                    drops = getattr(src, "dropouts", 0)
                    if drops > reported_drops:
                        reported_drops = drops
                        warning = ("Audio-Aussetzer erkannt: Der Mac kam mit der Aufnahme kurz nicht "
                                   "hinterher. Andere rechenintensive Programme schließen hilft.")
                    backlog = chunks.qsize()
                    if backlog >= 3 and self._model_ready.is_set() and self._transcriber:
                        warning = ("Die Erkennung kommt nicht hinterher – der Text hängt etwas "
                                   "hinterher, die Aufnahme ist aber vollständig.")
                    elif warning.startswith("Die Erkennung") and backlog == 0:
                        warning = ""
                    self._update(elapsed=elapsed, level=20 * np.log10(rms), backlog=backlog,
                                 warning=warning)

            if not self._pause_req.is_set() or self._stop_req.is_set():
                break  # stopped (or the source ended by itself)

            # -- paused: the microphone is released; what was said so far is
            # transcribed. Timestamps continue with the recorded time, so they
            # keep matching aufnahme.wav.
            awake.__exit__()
            for chunk in segmenter.flush():
                chunks.put(chunk)
            warning = self.state.get("warning", "")
            if warning.startswith(("Kein Ton", "Audio-Aussetzer")):
                warning = ""
            backlog = chunks.qsize()
            self._update(mode="paused", elapsed=recorded / SAMPLE_RATE, level=-90.0,
                         backlog=backlog, warning=warning)
            while not self._resumed.wait(0.5) and not self._stop_req.is_set():
                if chunks.qsize() != backlog:
                    backlog = chunks.qsize()
                    self._update(backlog=backlog)
            if not self._resumed.is_set():
                break  # "Beenden & speichern" while paused
            self._resumed.clear()
            src = self._source
            if self._stop_req.is_set():  # stop raced with resume
                src.stop()
            reported_drops = getattr(src, "dropouts", 0)
            awake.__enter__()
            last_status = 0.0
            self._update(mode="recording")

        awake.__exit__()
        self._source = None
        duration = recorded / SAMPLE_RATE
        self._update(mode="finishing", elapsed=duration, level=-90.0)
        for chunk in segmenter.flush():
            chunks.put(chunk)
        chunks.put(None)
        while worker_thread.is_alive():
            worker_thread.join(0.3)
            self._update(backlog=chunks.qsize())

        if recorder:
            recorder.close()
        self._close_writer(session, writer)
        speed = stats["audio"] / stats["compute"] if stats["compute"] else 0
        self._finish_info(session, duration=round(duration, 1),
                          model=self._transcriber.description if self._transcriber else "")
        self._update(mode="idle", backlog=0, last_session=session.name, warning="")
        if self._compress:
            self.compressor.kick()
        self._emit("finished", {"session": session.name, "path": str(session),
                                "duration": duration, "speed": speed,
                                "transcript": str(writer.md_path)})

    def transcribe_file(self, path: str, title: str = "", prompt: str = "",
                        move: bool = False, folder: str = "") -> Path:
        """Transcribe an existing recording into a new session folder."""
        src = Path(path)
        with self._lock:
            if self.busy:
                raise RuntimeError("Es läuft bereits eine Aufnahme oder Transkription.")
            self._cancel.clear()
            session = self._new_session(title or src.stem, "datei", {"source": src.name,
                                                                   "folder": _clean_folder(folder)})
            target = session / src.name
            if move:
                shutil.move(str(src), target)
            else:
                target = src
            self._job_thread = threading.Thread(
                target=self._file_job, args=(session, title or src.stem, prompt, target),
                daemon=True, name="file-job",
            )
            self._update(mode="file", title=title or src.stem, session=session.name,
                         progress=0.0, elapsed=0.0, warning="")
            self._job_thread.start()
            return session

    def _file_job(self, session: Path, title: str, prompt: str, path: Path):
        writer = TranscriptWriter(session, title)
        self._attach_writer(writer)
        duration = 0.0
        failure = ""
        try:
            with KeepAwake():
                self._update(warning="Lese Datei…")
                audio = decode_audio(str(path))
                duration = len(audio) / SAMPLE_RATE
                self._update(warning="" if self._transcriber else "Warte auf Modell…")
                tr = self._wait_model()
                tr.reset(prompt)
                writer.set_note(tr.description)
                self._update(warning="")
                for chunk in chunks_of_file(audio):
                    if self._cancel.is_set():
                        break
                    if chunk.has_speech:
                        self._publish(writer, tr.transcribe_chunk(chunk.audio, chunk.start))
                    self._update(progress=min(1.0, chunk.end / max(duration, 1e-6)),
                                 elapsed=chunk.end)
        except BaseException as exc:
            failure = f"Datei konnte nicht transkribiert werden: {exc}"
            self._emit("failure", {"message": failure})
        finally:
            self._close_writer(session, writer)
            self._finish_info(session, duration=round(duration, 1),
                              model=self._transcriber.description if self._transcriber else "")
            self._update(mode="idle", progress=1.0, last_session=session.name, warning=failure)
            self._emit("finished", {"session": session.name, "path": str(session),
                                    "duration": duration, "transcript": str(writer.md_path)})

    # -- archive ------------------------------------------------------------
    def list_sessions(self) -> List[dict]:
        items = []
        for d in self.output_dir.iterdir() if self.output_dir.exists() else []:
            info_path = d / "info.json"
            if not d.is_dir() or not info_path.exists():
                continue
            try:
                info = json.loads(info_path.read_text("utf-8"))
            except Exception:
                continue
            info["id"] = d.name
            items.append(info)
        items.sort(key=lambda i: i.get("started", ""), reverse=True)
        return items

    def session_path(self, session_id: str) -> Optional[Path]:
        if not session_id or "/" in session_id or "\\" in session_id or session_id.startswith("."):
            return None
        path = self.output_dir / session_id
        return path if (path / "info.json").exists() else None

    def load_session(self, session_id: str) -> Optional[dict]:
        path = self.session_path(session_id)
        if path is None:
            return None
        info = json.loads((path / "info.json").read_text("utf-8"))
        info["id"] = session_id
        paragraphs = read_with_cues(path)
        audio = self.audio_path(session_id)
        return {"info": info, "paragraphs": paragraphs, "path": str(path),
                "audio": audio.name if audio else ""}

    def audio_path(self, session_id: str) -> Optional[Path]:
        """The recording of a session: aufnahme.wav/.m4a or the imported file."""
        path = self.session_path(session_id)
        if path is None:
            return None
        try:
            info = json.loads((path / "info.json").read_text("utf-8"))
        except Exception:
            info = {}
        return find_audio(path, info)

    def align(self, session_id: str, start: float, end: float, text: str) -> List[List[float]]:
        """Exact time of every word of a paragraph, computed when it is played.

        Only the paragraph's piece of audio is analysed (~1 s on Apple
        Silicon), so this costs nothing during the lecture itself.
        """
        if self.busy:
            raise RuntimeError("Während einer Aufnahme nicht verfügbar.")
        if self._transcriber is None:
            raise RuntimeError("Spracherkennung noch nicht bereit.")
        path = self.audio_path(session_id)
        if path is None:
            raise FileNotFoundError(session_id)
        start, end = max(0.0, float(start)), float(end)
        end = min(max(end, start + 1.0), start + 90.0)
        text = " ".join(str(text).split())
        key = (session_id, round(start, 2), round(end, 2), text)
        if key in self._align_cache:
            return self._align_cache[key]
        with self._align_lock:
            audio, t0 = decode_range(str(path), start - 0.5, end + 0.5)
            if not len(audio):
                return []
            # No prompt: given the known text, Whisper tends to repeat it
            # instead of listening. Plain recognition matches it reliably.
            words = self._transcriber.word_times(audio)
            times = map_word_times(text, [(w, a + t0, b + t0) for w, a, b in words], (start, end))
        if len(self._align_cache) > 300:
            self._align_cache.clear()
        self._align_cache[key] = times
        return times

    def set_folder(self, session_id: str, folder: str) -> dict:
        path = self.session_path(session_id)
        if path is None:
            raise FileNotFoundError(session_id)
        folder = _clean_folder(folder)
        self._finish_info(path, folder=folder)
        return {"id": session_id, "folder": folder}

    def _check_not_active(self, session_id: str):
        if self.busy and self.state.get("session") == session_id:
            raise RuntimeError("Das geht erst, wenn die Aufnahme beendet ist.")

    def rename_session(self, session_id: str, title: str) -> dict:
        path = self.session_path(session_id)
        title = " ".join(str(title).split())[:120]
        if path is None:
            raise FileNotFoundError(session_id)
        if not title:
            raise RuntimeError("Der Name darf nicht leer sein.")
        with self._lock:
            self._finish_info(path, title=title)
            md = path / "transkript.md"
            if md.exists() and not (self.busy and self.state.get("session") == session_id):
                lines = md.read_text("utf-8").split("\n")
                if lines and lines[0].startswith("# "):
                    lines[0] = "# " + title
                    tmp = md.with_name(md.name + ".tmp")
                    tmp.write_text("\n".join(lines), "utf-8")
                    tmp.replace(md)
            if self.state.get("session") == session_id:
                self.state["title"] = title
        return {"id": session_id, "title": title}

    def delete_session(self, session_id: str) -> str:
        """Moves a session to the macOS trash (or a hidden folder elsewhere)."""
        path = self.session_path(session_id)
        if path is None:
            raise FileNotFoundError(session_id)
        with self._lock:
            self._check_not_active(session_id)
            if sys.platform == "darwin":
                try:
                    from Foundation import NSFileManager, NSURL

                    ok, _url, err = NSFileManager.defaultManager().trashItemAtURL_resultingItemURL_error_(
                        NSURL.fileURLWithPath_(str(path)), None, None)
                    if ok:
                        return "Papierkorb"
                except Exception:
                    pass
            trash = self.output_dir / ".Papierkorb"
            trash.mkdir(exist_ok=True)
            target = trash / path.name
            i = 2
            while target.exists():
                target = trash / f"{path.name}_{i}"
                i += 1
            shutil.move(str(path), target)
            return str(trash)

    def apply_fixes(self, session_id: str) -> List[dict]:
        """Apply § notation and saved corrections to an existing transcript."""
        data = self.load_session(session_id)
        if data is None:
            raise FileNotFoundError(session_id)
        self._check_not_active(session_id)
        items = [{"i": i, "text": self._fix(p["text"])} for i, p in enumerate(data["paragraphs"])]
        return self.edit_session(session_id, items)[0]

    def edit_session(self, session_id: str, items: List[dict], ids: bool = False,
                     known: int = -1) -> Tuple[List[dict], List[int], bool]:
        """Save edits (changed/deleted paragraphs) of a transcript.

        While a session is being recorded, paragraphs are referenced by id
        (`ids=True`); afterwards by their position in the file. Returns the new
        paragraphs, the new reference of every item and whether those are ids.
        """
        path = self.session_path(session_id)
        if path is None or not (path / "transkript.md").exists():
            raise FileNotFoundError(session_id)
        with self._lock:
            writer = self._writer if self.state.get("session") == session_id else None
            if writer is not None:
                if not ids:
                    raise RuntimeError("Bitte neu laden: die Aufnahme läuft noch.")
                paragraphs, index = writer.edit(items, known)
                self.paragraphs = list(paragraphs)
                return paragraphs, index, True
            if ids:  # the recording ended while the app was sending: ids -> positions
                order = self._final_ids.get(session_id)
                if order is None:
                    raise RuntimeError("Bitte neu laden: die Aufnahme wurde gerade beendet.")
                pos = {pid: k for k, pid in enumerate(order)}
                items = [dict(it, i=pos.get(it.get("i"), -1)) if isinstance(it, dict) else it
                         for it in items]
            paragraphs, index = rewrite_transcript(path, items)
            self._final_ids.pop(session_id, None)
            if self.state.get("session") == session_id:
                self.paragraphs = [dict(p, i=k) for k, p in enumerate(paragraphs)]
        self._finish_info(path, edited=datetime.now().isoformat(timespec="seconds"))
        return paragraphs, index, False
