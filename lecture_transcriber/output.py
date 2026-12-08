"""Writes transcripts incrementally to disk (Markdown, plain text, SRT).

Every segment is flushed immediately, so nothing is lost if the laptop
crashes or the battery runs out in the middle of a lecture.
"""

from __future__ import annotations

import difflib
import re
import threading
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
    """Writes the transcript while it is being recognized.

    Every paragraph is flushed immediately (crash safety). Paragraphs already
    written can be edited during the recording: `edit()` rewrites the files,
    new paragraphs keep being appended afterwards.
    """

    def __init__(self, directory: Path, title: str, header_note: str = "", stem: str = "transkript"):
        self.directory = Path(directory)
        self.directory.mkdir(parents=True, exist_ok=True)
        self.md_path = self.directory / f"{stem}.md"
        self.txt_path = self.directory / f"{stem}.txt"
        self.srt_path = self.directory / f"{stem}.srt"
        self.original_path = self.directory / f"{stem}-original.md"
        self._md = open(self.md_path, "w", encoding="utf-8")
        self._txt = open(self.txt_path, "w", encoding="utf-8")
        self._srt = open(self.srt_path, "w", encoding="utf-8")
        self._original = None  # opened at the first edit
        self._srt_index = 0
        self._title = title or "Vorlesung"
        self._note = header_note
        self._header = ""
        self._entries: List[dict] = []  # {"id", "time", "text", "cues"}
        self._next_id = 0
        self._lock = threading.RLock()

    def set_note(self, note: str):
        self._note = note

    def _ensure_header(self):
        if self._header:
            return
        self._header = f"# {self._title}\n\n*{datetime.now().strftime('%d.%m.%Y, %H:%M Uhr')}*"
        if self._note:
            self._header += f" · *{self._note}*"
        self._header += "\n\n"
        self._md.write(self._header)
        self._md.flush()

    def add_paragraph(self, segments: Iterable[Segment]) -> Optional[dict]:
        """One paragraph per chunk of speech, prefixed with its start time.

        Returns {"i": id, "time", "text"}; the id stays valid across edits.
        """
        segments = list(segments)
        if not segments:
            return None
        with self._lock:
            if self._md.closed:
                return None
            self._ensure_header()
            text = " ".join(s.text for s in segments).strip()
            entry = {"id": self._next_id, "time": fmt_clock(segments[0].start), "text": text,
                     "cues": [(s.start, s.end, s.text) for s in segments]}
            self._next_id += 1
            self._entries.append(entry)
            line = f"**[{entry['time']}]** {text}\n\n"
            self._md.write(line)
            self._txt.write(text + "\n\n")
            for a, b, t in entry["cues"]:
                self._srt_index += 1
                self._srt.write(f"{self._srt_index}\n{fmt_srt(a)} --> {fmt_srt(b)}\n{t}\n\n")
            if self._original is not None:
                self._original.write(line)
            for fh in (self._md, self._txt, self._srt, self._original):
                if fh is not None:
                    fh.flush()
            return {"i": entry["id"], "time": entry["time"], "text": text}

    def paragraphs(self) -> List[dict]:
        with self._lock:
            return [{"i": e["id"], "time": e["time"], "text": e["text"]} for e in self._entries]

    def ids(self) -> List[int]:
        with self._lock:
            return [e["id"] for e in self._entries]

    def edit(self, items: List[dict], known: int) -> Tuple[List[dict], List[int]]:
        """Apply edits from the app while recording.

        `items` refer to paragraphs by id ("i"). Paragraphs with an id up to
        `known` that are missing in `items` are deleted; newer ones (which the
        app had not received yet) are kept. Returns the new paragraphs and the
        id of every item (or -1).
        """
        with self._lock:
            if self._md.closed:
                raise RuntimeError("closed")
            position = {e["id"]: k for k, e in enumerate(self._entries)}
            converted = []
            for item in items:
                item = item if isinstance(item, dict) else {}
                try:
                    pos = position.get(int(item.get("i")), -1)
                except (TypeError, ValueError):
                    pos = -1
                converted.append({"i": pos, "time": item.get("time", ""), "text": item.get("text", "")})
            new, index = apply_edits(self._entries, converted)
            referenced = {e["src"] for e in new if e["src"] >= 0}
            for k, e in enumerate(self._entries):
                if e["id"] > known and k not in referenced:
                    new.append(dict(e, src=k))  # arrived after the app's last update
            if self._original is None:  # keep the unedited text, once
                self._ensure_header()
                self._original = open(self.original_path, "w", encoding="utf-8")
                self._original.write(self._header + "".join(
                    f"**[{e['time']}]** {e['text']}\n\n" for e in self._entries))
                self._original.flush()
            for e in new:
                if e["src"] >= 0:
                    e["id"] = self._entries[e["src"]]["id"]
                else:
                    e["id"] = self._next_id
                    self._next_id += 1
            ids = [new[k]["id"] if k >= 0 else -1 for k in index]
            self._entries = [{key: e[key] for key in ("id", "time", "text", "cues")} for e in new]
            md, txt, srt = render_transcript(self._header, self._entries)
            for fh, content in ((self._md, md), (self._txt, txt), (self._srt, srt)):
                fh.seek(0)
                fh.truncate()
                fh.write(content)
                fh.flush()
            self._srt_index = sum(len(e["cues"]) for e in self._entries)
            return self.paragraphs(), ids

    def add_note(self, text: str):
        with self._lock:
            self._ensure_header()
            self._md.write(f"> {text}\n\n")
            self._md.flush()

    def close(self):
        with self._lock:
            if self._md.closed:
                return
            self._ensure_header()
            for fh in (self._md, self._txt, self._srt, self._original):
                if fh is not None:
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


def _redistribute(group, text: str):
    """Spread an edited paragraph over its original subtitle cues.

    Every word of the new text is matched to the cue it came from (word diff),
    so deleted sentences drop their cues and replaced words stay in sync with
    the audio.
    """
    old = [(w, k) for k, cue in enumerate(group) for w in cue[2].split()]
    words = text.split()
    if len(group) == 1 or not old:
        return [(group[0][0], group[-1][1], text)]
    owner = [0] * len(words)
    sm = difflib.SequenceMatcher(a=[w for w, _ in old], b=words, autojunk=False)
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        for j in range(j1, j2):
            if tag in ("equal", "replace"):
                src = i1 + (j - j1) * (i2 - i1) // (j2 - j1) if i2 > i1 else i1
            else:  # inserted words belong to the cue before them
                src = max(0, i1 - 1)
            owner[j] = old[min(src, len(old) - 1)][1]
    out = []
    for k, (a, b, _t) in enumerate(group):
        part = [w for w, o in zip(words, owner) if o == k]
        if part:
            out.append((a, b, " ".join(part)))
    return out


def _atomic_write(path: Path, text: str):
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text, "utf-8")
    tmp.replace(path)


def render_transcript(header: str, entries: List[dict]) -> Tuple[str, str, str]:
    """(markdown, text, srt) for a list of {"time", "text", "cues"}."""
    md = header + "".join(f"**[{e['time']}]** {e['text']}\n\n" for e in entries)
    txt = "".join(e["text"] + "\n\n" for e in entries)
    cues = [c for e in entries for c in e["cues"]]
    srt = "".join(f"{n}\n{fmt_srt(a)} --> {fmt_srt(b)}\n{t}\n\n" for n, (a, b, t) in enumerate(cues, 1))
    return md, txt, srt


def apply_edits(entries: List[dict], items: List[dict]) -> Tuple[List[dict], List[int]]:
    """New paragraph list from the app's edits.

    `entries`: current paragraphs {"time", "text", "cues"}; `items`: the new
    order, each {"i": position in entries or -1, "time", "text"}. Paragraphs
    left out are deleted, empty ones too; an item without a valid position
    (a deleted paragraph that was restored) is kept with its own time.
    Returns new entries (with "src" = old position or -1) and, per item, its
    new position (or -1).
    """
    new, index, used = [], [], set()
    for item in items:
        item = item if isinstance(item, dict) else {}
        text = _norm(item.get("text", ""))
        try:
            i = int(item.get("i"))
        except (TypeError, ValueError):
            i = -1
        if not (0 <= i < len(entries)) or i in used:
            i = -1
        stamp = entries[i]["time"] if i >= 0 else str(item.get("time", ""))
        if not text or (i < 0 and not re.fullmatch(r"\d\d:\d\d:\d\d", stamp)):
            index.append(-1)
            continue
        if i < 0:
            start = _parse_clock(stamp)
            cues = [(start, start + 5, text)]
        else:
            used.add(i)
            old = entries[i]
            cues = old["cues"] if text == _norm(old["text"]) else _redistribute(old["cues"], text)
        index.append(len(new))
        new.append({"time": stamp, "text": text, "cues": cues, "src": i})
    return new, index


def rewrite_transcript(directory: Path, items: List[dict],
                       stem: str = "transkript") -> Tuple[List[dict], List[int]]:
    """Apply edits from the app to a finished transcript on disk.

    `items` refer to paragraphs by their position in the file (see
    `apply_edits`). The first edit keeps a copy of the original as
    transkript-original.md. Returns the new paragraphs and, for every item,
    its new position (or -1).
    """
    directory = Path(directory)
    md_path = directory / f"{stem}.md"
    srt_path = directory / f"{stem}.srt"
    header, old = read_transcript(md_path)
    cues = parse_srt(srt_path.read_text("utf-8")) if srt_path.exists() else []
    groups = _group_cues(cues, old)
    entries = []
    for k, p in enumerate(old):
        if groups is not None and groups[k]:
            group = groups[k]
        else:  # subtitles don't match the text (old or foreign file): one cue per paragraph
            start = _parse_clock(p["time"])
            nxt = _parse_clock(old[k + 1]["time"]) if k + 1 < len(old) else start + 10
            group = [(start, max(nxt, start + 1), _norm(p["text"]))]
        entries.append({"time": p["time"], "text": p["text"], "cues": group})

    backup = directory / f"{stem}-original.md"
    if not backup.exists():
        backup.write_bytes(md_path.read_bytes())

    new, index = apply_edits(entries, items)
    md, txt, srt = render_transcript(header, new)
    _atomic_write(md_path, md)
    _atomic_write(directory / f"{stem}.txt", txt)
    _atomic_write(srt_path, srt)
    return [{"time": e["time"], "text": e["text"], "cues": [list(c) for c in e["cues"]]}
            for e in new], index


def read_with_cues(directory: Path, stem: str = "transkript") -> List[dict]:
    """Paragraphs with their subtitle cues [[start, end, text], ...] (for
    word-by-word highlighting while the audio plays). Cues are empty if the
    subtitles don't match the text."""
    directory = Path(directory)
    md_path, srt_path = directory / f"{stem}.md", directory / f"{stem}.srt"
    if not md_path.exists():
        return []
    paragraphs = read_transcript(md_path)[1]
    cues = parse_srt(srt_path.read_text("utf-8")) if srt_path.exists() else []
    groups = _group_cues(cues, paragraphs) or [[] for _ in paragraphs]
    return [dict(p, cues=[list(c) for c in g]) for p, g in zip(paragraphs, groups)]
