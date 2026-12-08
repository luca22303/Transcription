"""Writes transcripts incrementally to disk (Markdown, plain text, SRT).

Every segment is flushed immediately, so nothing is lost if the laptop
crashes or the battery runs out in the middle of a lecture.
"""

from __future__ import annotations

import re
import wave
from datetime import datetime
from pathlib import Path
from typing import Iterable, List, Optional, Tuple

import numpy as np

from .audio import SAMPLE_RATE
from .transcriber import Segment


def fmt_clock(seconds: float) -> str:
    s = int(seconds)
    return f"{s // 3600:02d}:{(s % 3600) // 60:02d}:{s % 60:02d}"


def fmt_srt(seconds: float) -> str:
    ms = int(round(seconds * 1000))
    h, ms = divmod(ms, 3_600_000)
    m, ms = divmod(ms, 60_000)
    s, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{s:02d},{ms:03d}"


def slugify(text: str) -> str:
    keep = []
    for ch in text.strip():
        if ch.isalnum():
            keep.append(ch)
        elif ch in " -_":
            keep.append("-")
    slug = "".join(keep).strip("-")
    while "--" in slug:
        slug = slug.replace("--", "-")
    return slug[:60]


def new_session_dir(base: str, title: str) -> Path:
    stamp = datetime.now().strftime("%Y-%m-%d_%H-%M")
    name = stamp + (f"_{slugify(title)}" if title else "")
    path = Path(base) / name
    i = 2
    while path.exists():
        path = Path(base) / f"{name}_{i}"
        i += 1
    path.mkdir(parents=True)
    return path


class TranscriptWriter:
    def __init__(self, directory: Path, title: str, header_note: str = "", stem: str = "transkript"):
        self.directory = Path(directory)
        self.directory.mkdir(parents=True, exist_ok=True)
        self.md_path = self.directory / f"{stem}.md"
        self.txt_path = self.directory / f"{stem}.txt"
        self.srt_path = self.directory / f"{stem}.srt"
        self._md = open(self.md_path, "w", encoding="utf-8")
        self._txt = open(self.txt_path, "w", encoding="utf-8")
        self._srt = open(self.srt_path, "w", encoding="utf-8")
        self._srt_index = 0
        self._title = title or "Vorlesung"
        self._note = header_note
        self._header_written = False

    def set_note(self, note: str):
        self._note = note

    def _ensure_header(self):
        if self._header_written:
            return
        self._header_written = True
        self._md.write(f"# {self._title}\n\n")
        self._md.write(f"*{datetime.now().strftime('%d.%m.%Y, %H:%M Uhr')}*")
        if self._note:
            self._md.write(f" · *{self._note}*")
        self._md.write("\n\n")
        self._md.flush()

    def add_paragraph(self, segments: Iterable[Segment]):
        """One paragraph per chunk of speech, prefixed with its start time."""
        segments = list(segments)
        if not segments:
            return
        self._ensure_header()
        text = " ".join(s.text for s in segments).strip()
        self._md.write(f"**[{fmt_clock(segments[0].start)}]** {text}\n\n")
        self._txt.write(text + "\n\n")
        for seg in segments:
            self._srt_index += 1
            self._srt.write(
                f"{self._srt_index}\n{fmt_srt(seg.start)} --> {fmt_srt(seg.end)}\n{seg.text}\n\n"
            )
        for fh in (self._md, self._txt, self._srt):
            fh.flush()

    def add_note(self, text: str):
        self._ensure_header()
        self._md.write(f"> {text}\n\n")
        self._md.flush()

    def close(self):
        if self._md.closed:
            return
        self._ensure_header()
        for fh in (self._md, self._txt, self._srt):
            fh.close()


class WavRecorder:
    """Saves the raw audio (16 kHz mono, 16 bit) as a backup and for re-transcription.

    The WAV header is updated with every write, so the file stays readable
    even if the program is killed.
    """

    def __init__(self, path: Path):
        self.path = Path(path)
        self._wav: Optional[wave.Wave_write] = wave.open(str(self.path), "wb")
        self._wav.setnchannels(1)
        self._wav.setsampwidth(2)
        self._wav.setframerate(SAMPLE_RATE)

    def write(self, block: np.ndarray):
        if self._wav is None:
            return
        pcm = np.clip(block, -1.0, 1.0)
        self._wav.writeframes((pcm * 32767).astype("<i2").tobytes())

    def close(self):
        if self._wav is not None:
            self._wav.close()
            self._wav = None


# ---------------------------------------------------------------------------
# Editing a finished transcript
# ---------------------------------------------------------------------------
def _norm(text: str) -> str:
    return " ".join(str(text).split())


def _parse_clock(stamp: str) -> float:
    try:
        h, m, s = (int(x) for x in stamp.split(":"))
        return h * 3600 + m * 60 + s
    except ValueError:
        return 0.0


def _parse_srt_time(stamp: str) -> float:
    hms, _, ms = stamp.strip().partition(",")
    return _parse_clock(hms) + (int(ms) / 1000 if ms.isdigit() else 0.0)


def parse_srt(text: str) -> List[Tuple[float, float, str]]:
    cues = []
    for block in text.replace("\r\n", "\n").split("\n\n"):
        lines = [l for l in block.split("\n") if l.strip()]
        if len(lines) < 2 or "-->" not in lines[1]:
            continue
        a, _, b = lines[1].partition("-->")
        cues.append((_parse_srt_time(a), _parse_srt_time(b), _norm(" ".join(lines[2:]))))
    return cues


def read_transcript(md_path: Path) -> Tuple[str, List[dict]]:
    """Returns (header, paragraphs) of a transkript.md."""
    header, paragraphs = [], []
    for line in Path(md_path).read_text("utf-8").splitlines():
        if line.startswith("**[") and "]** " in line:
            stamp, text = line[3:].split("]** ", 1)
            paragraphs.append({"time": stamp, "text": text})
        elif not paragraphs:
            header.append(line)
    return "\n".join(header).rstrip() + "\n\n", paragraphs


def _group_cues(cues, paragraphs) -> Optional[List[list]]:
    """Assign the subtitle cues to the paragraphs they were written for."""
    groups, i = [], 0
    for p in paragraphs:
        target, acc, group = _norm(p["text"]), "", []
        while i < len(cues) and len(acc) < len(target):
            group.append(cues[i])
            acc = _norm(acc + " " + cues[i][2])
            i += 1
        if acc != target:
            return None
        groups.append(group)
    return groups if i == len(cues) else None


def _atomic_write(path: Path, text: str):
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text, "utf-8")
    tmp.replace(path)


def rewrite_transcript(directory: Path, items: List[dict],
                       stem: str = "transkript") -> Tuple[List[dict], List[int]]:
    """Apply edits from the app to a finished transcript.

    `items` is the new list of paragraphs, each `{"i": index in the current
    file, "time": "hh:mm:ss", "text": new text}`. Paragraphs left out are
    deleted, empty ones too; an item without a valid index (e.g. a deleted
    paragraph that was restored) is kept with its own time.
    The first edit keeps a copy of the original as transkript-original.md.

    Returns the new paragraphs and, for every item, its new index (or -1).
    """
    directory = Path(directory)
    md_path = directory / f"{stem}.md"
    srt_path = directory / f"{stem}.srt"
    header, old = read_transcript(md_path)
    cues = parse_srt(srt_path.read_text("utf-8")) if srt_path.exists() else []
    groups = _group_cues(cues, old)

    backup = directory / f"{stem}-original.md"
    if not backup.exists():
        backup.write_bytes(md_path.read_bytes())

    new, srt, index = [], [], []
    used = set()
    for item in items:
        item = item if isinstance(item, dict) else {}
        text = _norm(item.get("text", ""))
        try:
            i = int(item.get("i"))
        except (TypeError, ValueError):
            i = -1
        if not (0 <= i < len(old)) or i in used:
            i = -1
        stamp = old[i]["time"] if i >= 0 else str(item.get("time", ""))
        if not text or (i < 0 and not re.fullmatch(r"\d\d:\d\d:\d\d", stamp)):
            index.append(-1)
            continue
        index.append(len(new))
        new.append({"time": stamp, "text": text})
        if i < 0:
            start = _parse_clock(stamp)
            srt.append((start, start + 5, text))
            continue
        used.add(i)
        if groups is not None and groups[i]:
            group = groups[i]
            if text == _norm(old[i]["text"]):
                srt.extend(group)
            else:
                srt.append((group[0][0], group[-1][1], text))
        else:  # subtitles don't match the text (old or foreign file): one cue per paragraph
            start = _parse_clock(old[i]["time"])
            nxt = _parse_clock(old[i + 1]["time"]) if i + 1 < len(old) else start + 10
            srt.append((start, max(nxt, start + 1), text))

    _atomic_write(md_path, header + "".join(f"**[{p['time']}]** {p['text']}\n\n" for p in new))
    _atomic_write(directory / f"{stem}.txt", "".join(p["text"] + "\n\n" for p in new))
    _atomic_write(srt_path, "".join(
        f"{n}\n{fmt_srt(a)} --> {fmt_srt(b)}\n{t}\n\n" for n, (a, b, t) in enumerate(srt, 1)))
    return new, index
