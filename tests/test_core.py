"""Fast tests that need neither a microphone nor a speech model.

    pip install pytest && pytest
"""

import json
import wave
import zipfile
from types import SimpleNamespace

import numpy as np
import pytest

from lecture_transcriber.audio import SAMPLE_RATE, StreamingResampler
from lecture_transcriber.engine import chunks_of_file
from lecture_transcriber.export import build_docx, default_filename
from lecture_transcriber.output import TranscriptWriter, WavRecorder, fmt_clock, fmt_srt, slugify
from lecture_transcriber.segmenter import Segmenter
from lecture_transcriber.transcriber import Segment, clean_segments


def plain(paragraphs):
    return [{"time": p["time"], "text": p["text"]} for p in paragraphs]


def speech_like(seconds, freq=220.0, amp=0.3, seed=0):
    """Amplitude-modulated tone, loud enough to count as speech for the segmenter."""
    t = np.arange(int(seconds * SAMPLE_RATE)) / SAMPLE_RATE
    env = 0.6 + 0.4 * np.sin(2 * np.pi * 3 * t)
    return (amp * env * np.sin(2 * np.pi * freq * t)).astype(np.float32)


def silence(seconds, noise=0.002, seed=0):
    rng = np.random.default_rng(seed)
    return (rng.normal(0, noise, int(seconds * SAMPLE_RATE))).astype(np.float32)


def feed(seg, audio, block=1600):
    chunks = []
    for i in range(0, len(audio), block):
        chunks += seg.push(audio[i : i + block])
    return chunks


# --- segmenter ---------------------------------------------------------------
def test_segmenter_cuts_at_pause():
    audio = np.concatenate([speech_like(8), silence(1.0), speech_like(8), silence(1.0), speech_like(3)])
    seg = Segmenter(min_seconds=6, max_seconds=25)
    chunks = feed(seg, audio) + seg.flush()
    assert len(chunks) >= 2
    # First cut lies inside the first pause (8 s .. 9 s).
    assert 8.0 <= chunks[0].end <= 9.0
    # Nothing is lost and chunks are contiguous.
    assert sum(len(c.audio) for c in chunks) == len(audio)
    for a, b in zip(chunks, chunks[1:]):
        assert abs(a.end - b.start) < 1e-6


def test_segmenter_forces_cut_without_pause():
    audio = speech_like(60)
    seg = Segmenter(min_seconds=6, max_seconds=25)
    chunks = feed(seg, audio) + seg.flush()
    assert all(len(c.audio) <= 25 * SAMPLE_RATE for c in chunks)
    assert sum(len(c.audio) for c in chunks) == len(audio)


def test_segmenter_marks_silence():
    seg = Segmenter(min_seconds=6, max_seconds=25)
    chunks = feed(seg, np.concatenate([speech_like(10), silence(1), silence(30, seed=1)])) + seg.flush()
    assert chunks[0].has_speech
    assert not chunks[-1].has_speech


def test_continuous_speech_is_not_discarded():
    """Someone talking almost without breaks must still be transcribed."""
    # Worst case: evenly loud signal, only short breaks (< 15 % of the time).
    t = np.arange(8 * SAMPLE_RATE) / SAMPLE_RATE
    steady = (0.2 * np.sin(2 * np.pi * 200 * t)).astype(np.float32)
    audio = np.concatenate([np.concatenate([steady, silence(0.6, seed=i)]) for i in range(12)])
    seg = Segmenter(min_seconds=6, max_seconds=25)
    chunks = feed(seg, audio) + seg.flush()
    assert all(c.has_speech for c in chunks)


def test_chunks_of_file_covers_everything():
    audio = np.concatenate([speech_like(7), silence(0.8), speech_like(12)])
    chunks = list(chunks_of_file(audio))
    assert sum(len(c.audio) for c in chunks) == len(audio)


# --- resampler ---------------------------------------------------------------
@pytest.mark.parametrize("src", [48000, 44100, 32000])
def test_resampler_length_and_frequency(src):
    t = np.arange(src * 2) / src
    x = np.sin(2 * np.pi * 440 * t).astype(np.float32)
    rs = StreamingResampler(src)
    out = np.concatenate([rs(x[i : i + 4800]) for i in range(0, len(x), 4800)])
    assert abs(len(out) - 2 * SAMPLE_RATE) <= 3
    spectrum = np.abs(np.fft.rfft(out[: SAMPLE_RATE]))
    peak = np.argmax(spectrum) * SAMPLE_RATE / SAMPLE_RATE  # 1 s window -> bin == Hz
    assert abs(peak - 440) <= 2


# --- hallucination filter -------------------------------------------------------
def raw(text, start=0.0, end=2.0, nsp=0.1, lp=-0.3):
    return SimpleNamespace(start=start, end=end, text=text, no_speech_prob=nsp, avg_logprob=lp)


def test_clean_segments_drops_hallucinations():
    segs = [
        raw(" Heute geht es um Eigenwerte."),
        raw(" Untertitel im Auftrag des ZDF, 2021"),
        raw(" Vielen Dank fürs Zuschauen!"),
        raw(" ja ja ja ja ja ja ja ja ja"),
        raw(" Unsicher", nsp=0.9, lp=-1.5),
        raw(" Außerhalb der Sprache", start=20, end=22),
    ]
    out = clean_segments(segs, offset=100.0, regions=[(0.0, 10.0)])
    assert [s.text for s in out] == ["Heute geht es um Eigenwerte."]
    assert out[0].start == 100.0


def test_repetition_loops_are_collapsed():
    from lecture_transcriber.transcriber import collapse_repeats

    assert collapse_repeats("Und dann und dann und dann und dann kommt der Schluss.") == "Und dann kommt der Schluss."
    assert collapse_repeats("Die Klausur die Klausur die Klausur die Klausur") == "Die Klausur"
    assert collapse_repeats("Das ist sehr sehr wichtig.") == "Das ist sehr sehr wichtig."
    assert collapse_repeats("§ 823 Abs. 1 und § 823 Abs. 2") == "§ 823 Abs. 1 und § 823 Abs. 2"
    same = [raw(" Das ist so.", start=i, end=i + 1) for i in range(5)]
    assert [s.text for s in clean_segments(same)] == ["Das ist so.", "Das ist so."]


def test_clean_segments_accepts_dicts():
    seg = {"start": 1.0, "end": 2.0, "text": " Hallo", "no_speech_prob": 0.0, "avg_logprob": -0.2}
    assert clean_segments([seg])[0].text == "Hallo"


# --- output -------------------------------------------------------------------
def test_formatting():
    assert fmt_clock(3725.4) == "01:02:05"
    assert fmt_srt(61.5) == "00:01:01,500"
    assert slugify("Analysis I: Folgen/Reihen") == "Analysis-I-FolgenReihen"


def test_writer_and_wav(tmp_path):
    w = TranscriptWriter(tmp_path, "Analysis I", header_note="test")
    w.add_paragraph([Segment(1.0, 3.0, "Erster Satz."), Segment(3.0, 5.0, "Zweiter Satz.")])
    w.close()
    md = (tmp_path / "transkript.md").read_text("utf-8")
    assert md.startswith("# Analysis I")
    assert "**[00:00:01]** Erster Satz. Zweiter Satz." in md
    assert "00:00:03,000 --> 00:00:05,000" in (tmp_path / "transkript.srt").read_text("utf-8")

    rec = WavRecorder(tmp_path / "a.wav")
    rec.write(speech_like(1.5))
    # Header is valid even before close() (crash safety).
    with wave.open(str(tmp_path / "a.wav")) as wf:
        assert wf.getnframes() == int(1.5 * SAMPLE_RATE)
    rec.close()


def test_docx_is_valid_zip_with_text():
    data = build_docx("Analysis <I>", "10.11.2026", [{"time": "00:00:01", "text": "a & b"}])
    import io

    z = zipfile.ZipFile(io.BytesIO(data))
    doc = z.read("word/document.xml").decode("utf-8")
    assert "Analysis &lt;I&gt;" in doc and "a &amp; b" in doc
    from xml.dom.minidom import parseString

    parseString(doc)


def test_default_filename():
    info = {"title": "Lineare Algebra: VL 3", "started": "2026-11-10T10:15:00"}
    assert default_filename(info, "docx") == "Lineare Algebra VL 3 2026-11-10.docx"


# --- server security ------------------------------------------------------------
def test_server_rejects_foreign_requests(tmp_path):
    import http.client

    from lecture_transcriber.engine import Engine
    from lecture_transcriber.server import AppServer

    engine = Engine(str(tmp_path))
    server = AppServer(engine, port=0)
    server.start()
    try:
        def req(method, path, headers=None, body=None):
            c = http.client.HTTPConnection("127.0.0.1", server.port, timeout=5)
            c.request(method, path, body=body, headers=headers or {})
            r = c.getresponse()
            data = r.read()
            c.close()
            return r.status, data

        assert req("GET", "/api/sessions")[0] == 200
        assert req("GET", "/api/sessions", {"Host": "evil.example"})[0] == 403
        assert req("POST", "/api/stop", body="{}")[0] == 403  # missing X-Vorlesung header
        assert req("POST", "/api/stop", {"X-Vorlesung": "1"}, "{}")[0] == 200
        assert req("GET", "/api/sessions/..%2F..%2Fetc")[0] == 404
        status, body = req("GET", "/")
        assert status == 200 and b"Neue Aufnahme" in body
    finally:
        server.close()


def test_archive_roundtrip(tmp_path):
    from lecture_transcriber.engine import Engine

    engine = Engine(str(tmp_path))
    session = engine._new_session("Analysis I", "live")
    w = TranscriptWriter(session, "Analysis I")
    w.add_paragraph([Segment(5.0, 7.0, "Grenzwerte.")])
    w.close()
    engine._finish_info(session, duration=7.0)
    items = engine.list_sessions()
    assert items[0]["title"] == "Analysis I" and items[0]["duration"] == 7.0
    data = engine.load_session(items[0]["id"])
    assert plain(data["paragraphs"]) == [{"time": "00:00:05", "text": "Grenzwerte."}]
    assert data["paragraphs"][0]["cues"] == [[5.0, 7.0, "Grenzwerte."]]
    assert json.loads((session / "info.json").read_text())["kind"] == "live"


# --- recording process -------------------------------------------------------------
def test_microphone_process_survives_busy_main_process():
    """Audio is captured in its own process, so a main process that blocks the
    GIL (like the speech model does) must not cause gaps in the recording."""
    import threading
    import time

    from lecture_transcriber.audio import MicrophoneSource

    src = MicrophoneSource(fake=True)
    src.start()
    received = []
    reader = threading.Thread(target=lambda: received.extend(src.blocks()))
    reader.start()
    time.sleep(0.5)
    t0 = time.monotonic()
    _ = 7 ** (3 * 10 ** 6)  # big-int math in C: holds the GIL without releasing it
    blocked = time.monotonic() - t0
    time.sleep(0.5)
    src.stop()
    reader.join(10)
    assert not reader.is_alive()
    audio = np.concatenate(received)
    # The fake microphone produces one continuous 440 Hz tone; a gap would break it.
    t = np.arange(len(audio)) / SAMPLE_RATE
    expected = (0.3 * np.sin(2 * np.pi * 440 * t)).astype(np.float32)
    assert np.allclose(audio, expected, atol=1e-4)
    assert len(audio) >= (1.0 + blocked - 0.3) * SAMPLE_RATE
    assert src.dropouts == 0


def test_eco_mode_uses_fewer_longer_chunks():
    """Power-saving mode: fewer, longer chunks (Whisper always computes 30 s)."""
    from lecture_transcriber.engine import ECO_CHUNKS, LIVE_CHUNKS

    audio = np.concatenate([np.concatenate([speech_like(7), silence(0.6, seed=i)]) for i in range(20)])
    normal = feed(Segmenter(**LIVE_CHUNKS), audio)
    eco = feed(Segmenter(**ECO_CHUNKS), audio)
    assert len(eco) * 2 <= len(normal)
    assert all(20 * SAMPLE_RATE <= len(c.audio) <= 28 * SAMPLE_RATE for c in eco)


# --- editing ----------------------------------------------------------------------
def _write_session(tmp_path):
    w = TranscriptWriter(tmp_path, "Strafrecht")
    w.add_paragraph([Segment(1.0, 3.0, "Erster Satz."), Segment(3.0, 5.0, "Zweiter Satz.")])
    w.add_paragraph([Segment(10.0, 12.0, "Mittlerer Absatz.")])
    w.add_paragraph([Segment(20.0, 22.0, "Tschüss, bis nächste Woche.")])
    w.close()


def test_edit_transcript_rewrites_all_formats(tmp_path):
    from lecture_transcriber.output import parse_srt, read_transcript, rewrite_transcript

    _write_session(tmp_path)
    # Shorten the first paragraph, keep the second, delete the last one.
    paragraphs, index = rewrite_transcript(tmp_path, [
        {"i": 0, "text": "Erster Satz."},
        {"i": 1, "text": " Mittlerer   Absatz. "},
        {"i": 2, "text": "   "},
    ])
    assert plain(paragraphs) == [{"time": "00:00:01", "text": "Erster Satz."},
                                 {"time": "00:00:10", "text": "Mittlerer Absatz."}]
    assert index == [0, 1, -1]
    header, again = read_transcript(tmp_path / "transkript.md")
    assert header.startswith("# Strafrecht") and again == plain(paragraphs)
    assert (tmp_path / "transkript.txt").read_text("utf-8") == "Erster Satz.\n\nMittlerer Absatz.\n\n"
    cues = parse_srt((tmp_path / "transkript.srt").read_text("utf-8"))
    # The deleted sentence loses its subtitle, the rest keeps its timing.
    assert cues == [(1.0, 3.0, "Erster Satz."), (10.0, 12.0, "Mittlerer Absatz.")]
    # The original is kept once.
    assert "Tschüss" in (tmp_path / "transkript-original.md").read_text("utf-8")

    # A deleted paragraph that is restored comes back with its own time.
    paragraphs, index = rewrite_transcript(tmp_path, [
        {"i": 0, "text": "Erster Satz."}, {"i": -1, "time": "00:00:20", "text": "Tschüss."},
        {"i": 1, "text": "Mittlerer Absatz."}, {"i": 0, "text": "doppelt"},
    ])
    assert [p["time"] for p in paragraphs] == ["00:00:01", "00:00:20", "00:00:10"]
    assert index == [0, 1, 2, -1]
    assert "Tschüss" in (tmp_path / "transkript-original.md").read_text("utf-8")


def test_edit_via_server(tmp_path):
    import http.client

    from lecture_transcriber.engine import Engine
    from lecture_transcriber.server import AppServer

    engine = Engine(str(tmp_path))
    session = engine._new_session("Strafrecht", "live")
    _write_session(session)
    server = AppServer(engine, port=0)
    server.start()
    try:
        c = http.client.HTTPConnection("127.0.0.1", server.port, timeout=5)
        body = json.dumps({"id": session.name, "paragraphs": [{"i": 2, "text": "Nur das Ende."}]})
        c.request("POST", "/api/edit", body=body, headers={"X-Vorlesung": "1"})
        r = c.getresponse()
        data = json.loads(r.read())
        assert r.status == 200 and data["index"] == [0]
        assert plain(engine.load_session(session.name)["paragraphs"]) == [{"time": "00:00:20", "text": "Nur das Ende."}]
        c.request("POST", "/api/edit", body=json.dumps({"id": "../x", "paragraphs": []}),
                  headers={"X-Vorlesung": "1"})
        r = c.getresponse(); r.read()
        assert r.status == 404
    finally:
        server.close()


# --- pause -----------------------------------------------------------------------------
def test_pause_releases_microphone_and_continues_same_session(tmp_path):
    import time

    from lecture_transcriber.audio import MicrophoneSource
    from lecture_transcriber.engine import Engine

    engine = Engine(str(tmp_path))
    engine._model_error = "kein Modell im Test"  # recording works without the model
    engine._model_ready.set()
    modes = []
    engine.on(lambda ev, d: ev == "state" and (not modes or modes[-1] != d["mode"]) and modes.append(d["mode"]))

    def wait_for(mode):
        for _ in range(100):
            if engine.state["mode"] == mode:
                return
            time.sleep(0.05)
        raise AssertionError(f"mode {mode} not reached, got {engine.state['mode']}")

    src = MicrophoneSource(fake=True)
    session = engine.start_live("Strafrecht", source=src)
    time.sleep(1.0)
    assert engine.pause()
    wait_for("paused")
    assert not src._proc.is_alive()  # microphone really released
    with pytest.raises(RuntimeError):
        engine.edit_session(session.name, [])
    time.sleep(1.0)  # nothing is recorded during the pause
    engine.resume()
    wait_for("recording")
    time.sleep(1.0)
    assert engine.pause()
    wait_for("paused")
    engine.stop()  # "Beenden & speichern" from the pause
    engine.wait(10)
    assert not engine.busy and engine.state["mode"] == "idle"
    assert modes[:5] == ["recording", "paused", "recording", "paused", "finishing"]
    with wave.open(str(session / "aufnahme.wav")) as wf:
        seconds = wf.getnframes() / SAMPLE_RATE
    assert 1.6 <= seconds <= 2.8  # ~2 s recorded, the 1 s pause is not in the file
    assert len(list(tmp_path.iterdir())) == 1  # one session, not two


def test_edit_while_recording_keeps_new_paragraphs(tmp_path):
    w = TranscriptWriter(tmp_path, "Strafrecht")
    a = w.add_paragraph([Segment(1.0, 3.0, "Erster.")])
    b = w.add_paragraph([Segment(5.0, 7.0, "Mein Nachbar redet.")])
    c = w.add_paragraph([Segment(9.0, 11.0, "Kam nach dem Abschicken.")])  # app didn't know yet
    paragraphs, ids = w.edit([{"i": a["i"], "text": "Erster Satz."}], known=b["i"])
    assert [p["text"] for p in paragraphs] == ["Erster Satz.", "Kam nach dem Abschicken."]
    assert ids == [a["i"]] and paragraphs[1]["i"] == c["i"]
    d = w.add_paragraph([Segment(13.0, 15.0, "Danach geht es weiter.")])  # appending still works
    w.close()
    md = (tmp_path / "transkript.md").read_text("utf-8")
    assert md.startswith("# Strafrecht") and "Nachbar" not in md
    assert md.count("**[") == 3 and "Danach geht es weiter." in md and d["i"] not in (a["i"], c["i"])
    srt = (tmp_path / "transkript.srt").read_text("utf-8")
    assert srt.startswith("1\n") and "\n3\n" in srt and "Nachbar" not in srt
    original = (tmp_path / "transkript-original.md").read_text("utf-8")
    assert "Nachbar" in original and "Danach geht es weiter." in original


# --- text clean-up -----------------------------------------------------------------
@pytest.mark.parametrize("spoken, written", [
    ("Paragraf 384 BGB.", "§ 384 BGB."),
    ("Nach Paragraf 823 Absatz 1 BGB haftet", "Nach § 823 Abs. 1 BGB haftet"),
    ("Paragraph 812 Absatz 1 Satz 1 erste Alternative BGB", "§ 812 Abs. 1 S. 1 Alt. 1 BGB"),
    ("Paragrafen 823 und 826 BGB", "§§ 823 und 826 BGB"),
    ("Paragraf 249 folgende BGB", "§§ 249 ff. BGB"),
    ("Artikel 2 Absatz 1 in Verbindung mit Artikel 1 Absatz 1 Grundgesetz",
     "Art. 2 Abs. 1 i.V.m. Art. 1 Abs. 1 GG"),
    ("Paragraf 242 STGB", "§ 242 StGB"),
    ("Paragraf 311 b Absatz eins BGB", "§ 311b Abs. 1 BGB"),
    ("Paragraf 823 Absatz 1 und 2 BGB", "§ 823 Abs. 1 und 2 BGB"),
    ("Artikel 6 Absatz 1 Buchstabe a DSGVO", "Art. 6 Abs. 1 lit. a DSGVO"),
    ("Dieser Paragraf ist wichtig.", "Dieser Paragraf ist wichtig."),
    ("Satz 2 der Theorie", "Satz 2 der Theorie"),
    # Whisper often drops the spoken "Paragraf" and writes only the number.
    ("nach 823 Absatz 1 haftet", "nach § 823 Abs. 1 haftet"),
    ("gemäß 433 Abs. 2 muss", "gemäß § 433 Abs. 2 muss"),
    ("der Anspruch aus 433 BGB", "der Anspruch aus § 433 BGB"),
    ("823 Absatz 1 in Verbindung mit 826 BGB", "§ 823 Abs. 1 i.V.m. § 826 BGB"),
    ("2 Absatz 1 Grundgesetz", "Art. 2 Abs. 1 GG"),
    ("812 Absatz 1 Satz 1 erste Alternative", "§ 812 Abs. 1 S. 1 Alt. 1"),
    ("Seite 12 Absatz 3", "Seite 12 Absatz 3"),
    ("Kapitel 3 Absatz 2", "Kapitel 3 Absatz 2"),
    ("Im Jahr 2023 BGB-Reform", "Im Jahr 2023 BGB-Reform"),
    ("es gibt 3 Fälle", "es gibt 3 Fälle"),
    ("2,5 Abs. 3", "2,5 Abs. 3"),
])
def test_legal_citations(spoken, written):
    from lecture_transcriber.textfix import format_legal

    assert format_legal(spoken) == written


def test_corrections(tmp_path):
    from lecture_transcriber.textfix import Corrections

    c = Corrections(tmp_path / ".korrekturen.json")
    c.add("Eigen Wert", "Eigenwert")
    c.add("Prof. Müler", "Prof. Müller")
    assert c.apply("Der eigen  Wert und Prof. Müler, nicht Eigenwerte.") == \
        "Der Eigenwert und Prof. Müller, nicht Eigenwerte."
    assert [d["from"] for d in c.remove("eigen wert")] == ["Prof. Müler"]


# --- archive actions ---------------------------------------------------------------------
def test_rename_delete_and_audio_ranges(tmp_path):
    import http.client

    from lecture_transcriber.engine import Engine
    from lecture_transcriber.server import AppServer

    engine = Engine(str(tmp_path / "v"))
    session = engine._new_session("Alt", "live")
    _write_session(session)
    rec = WavRecorder(session / "aufnahme.wav")
    rec.write(speech_like(1.0))
    rec.close()
    size = (session / "aufnahme.wav").stat().st_size
    server = AppServer(engine, port=0)
    server.start()
    try:
        def req(method, path, body=None, headers=None):
            c = http.client.HTTPConnection("127.0.0.1", server.port, timeout=5)
            h = {"X-Vorlesung": "1"} if method == "POST" else {}
            h.update(headers or {})
            c.request(method, path, body=json.dumps(body) if body is not None else None, headers=h)
            r = c.getresponse()
            return r.status, dict(r.getheaders()), r.read()

        status, h, data = req("GET", f"/api/sessions/{session.name}/audio", headers={"Range": "bytes=100-199"})
        assert status == 206 and len(data) == 100 and h["Content-Range"] == f"bytes 100-199/{size}"
        assert data == (session / "aufnahme.wav").read_bytes()[100:200]
        status, h, data = req("GET", f"/api/sessions/{session.name}/audio")
        assert status == 200 and len(data) == size and h["Accept-Ranges"] == "bytes"
        assert json.loads(req("GET", f"/api/sessions/{session.name}")[2])["audio"] == "aufnahme.wav"

        assert req("POST", "/api/rename", {"id": session.name, "title": "Schuldrecht AT"})[0] == 200
        assert engine.list_sessions()[0]["title"] == "Schuldrecht AT"
        assert (session / "transkript.md").read_text("utf-8").startswith("# Schuldrecht AT\n")
        assert req("POST", "/api/rename", {"id": session.name, "title": "  "})[0] == 409

        assert req("POST", "/api/delete", {"id": session.name})[0] == 200
        assert engine.list_sessions() == [] and not session.exists()
        assert (tmp_path / "v" / ".Papierkorb" / session.name / "transkript.md").exists()
    finally:
        server.close()


def test_fix_existing_transcript(tmp_path):
    from lecture_transcriber.engine import Engine

    engine = Engine(str(tmp_path))
    session = engine._new_session("Jura", "live")
    w = TranscriptWriter(session, "Jura")
    w.add_paragraph([Segment(1.0, 3.0, "Nach Paragraf 433 Absatz 2 BGB"), Segment(3.0, 5.0, "zahlt der Käufer.")])
    w.close()
    engine.corrections.add("Käufer", "Käufer (K)")
    paragraphs = engine.apply_fixes(session.name)
    assert paragraphs[0]["text"] == "Nach § 433 Abs. 2 BGB zahlt der Käufer (K)."


# --- compression & folders ---------------------------------------------------------------
def test_compression_shrinks_and_keeps_audio(tmp_path):
    from lecture_transcriber.audio import decode_audio
    from lecture_transcriber.compress import compress_session
    from lecture_transcriber.engine import Engine

    engine = Engine(str(tmp_path))
    session = engine._new_session("Makro", "live")
    audio = np.concatenate([speech_like(20, freq=180), silence(2), speech_like(20, freq=260)])
    rec = WavRecorder(session / "aufnahme.wav")
    rec.write(audio)
    rec.close()
    wav_size = (session / "aufnahme.wav").stat().st_size
    m4a = compress_session(session)
    assert m4a.name == "aufnahme.m4a" and not (session / "aufnahme.wav").exists()
    assert m4a.stat().st_size * 6 < wav_size
    back = decode_audio(str(m4a))
    assert abs(len(back) - len(audio)) < SAMPLE_RATE * 0.1
    assert engine.audio_path(session.name) == m4a
    assert engine.load_session(session.name)["audio"] == "aufnahme.m4a"
    from lecture_transcriber.export import available_formats
    assert "audio" in available_formats(session) and "wav" not in available_formats(session)


def test_compressor_waits_while_recording(tmp_path):
    from lecture_transcriber.compress import Compressor

    class FakeEngine:
        output_dir = tmp_path
        busy = True
        state = {}
        def audio_recently_played(self, _): return False
        def _emit(self, *a): pass

    session = tmp_path / "2026-01-01_10-00_X"
    session.mkdir()
    (session / "info.json").write_text("{}")
    rec = WavRecorder(session / "aufnahme.wav")
    rec.write(speech_like(2))
    rec.close()
    eng = FakeEngine()
    c = Compressor(eng)
    c.start()
    import time
    time.sleep(4)
    assert (session / "aufnahme.wav").exists()  # a lecture is running: hands off
    eng.busy = False
    c.kick()
    for _ in range(60):
        if (session / "aufnahme.m4a").exists() and not (session / "aufnahme.wav").exists():
            break
        time.sleep(0.2)
    assert (session / "aufnahme.m4a").exists() and not (session / "aufnahme.wav").exists()


def test_folders(tmp_path):
    from lecture_transcriber.engine import Engine

    engine = Engine(str(tmp_path))
    a = engine._new_session("Makro VL 1", "live", {"folder": "Makro"})
    engine.set_folder(a.name, "  Makroökonomik  ")
    assert engine.list_sessions()[0]["folder"] == "Makroökonomik"


def test_map_word_times_handles_edits_and_legal_notation():
    from lecture_transcriber.align import map_word_times

    rec = [(" Also", 0.6, 1.0), (" nach", 1.0, 1.3), (" Paragraf", 1.3, 1.8), (" 823", 1.8, 2.3),
           (" ähm", 2.4, 3.4), (" haftet", 3.5, 3.9), (" wer", 3.9, 4.6)]
    times = map_word_times("Also: Nach § 823 haftet, wer [eingefügt]", rec, (0.5, 9.0))
    assert len(times) == 7
    assert times[0] == [0.6, 1.0] and times[2][0] == 1.3  # "§" takes the time of "Paragraf"
    assert times[4] == [3.5, 3.9]  # "haftet," matched despite the comma
    assert all(a <= b for a, b in times)
    assert all(times[i][0] <= times[i + 1][0] for i in range(len(times) - 1))
    assert times[-1][0] >= 4.6  # word typed by hand: after the last spoken one
    assert map_word_times("Nichts erkannt", [], (2.0, 4.0))[0][0] == 2.0
    assert map_word_times("", rec, (0, 1)) == []


def test_decode_range_matches_full_decode(tmp_path):
    from lecture_transcriber.audio import decode_audio, decode_range
    from lecture_transcriber.compress import compress_wav

    audio = np.concatenate([speech_like(6, freq=180), silence(1), speech_like(6, freq=300, seed=1)])
    rec = WavRecorder(tmp_path / "a.wav")
    rec.write(audio)
    rec.close()
    compress_wav(tmp_path / "a.wav", tmp_path / "a.m4a")
    for name in ("a.wav", "a.m4a"):
        full = decode_audio(str(tmp_path / name))
        part, t0 = decode_range(str(tmp_path / name), 7.5, 10.0)
        assert abs(t0 - 7.5) < 0.01 and abs(len(part) / SAMPLE_RATE - 2.5) < 0.01
        i = int(round(t0 * SAMPLE_RATE))
        assert np.corrcoef(part, full[i:i + len(part)])[0, 1] > 0.99


def test_align_endpoint(tmp_path):
    import http.client

    from lecture_transcriber.engine import Engine
    from lecture_transcriber.server import AppServer

    engine = Engine(str(tmp_path / "v"))
    session = engine._new_session("Zivilrecht", "live")
    _write_session(session)
    rec = WavRecorder(session / "aufnahme.wav")
    rec.write(speech_like(25.0))
    rec.close()
    calls = []

    class FakeTranscriber:
        def word_times(self, audio, prompt=None):
            calls.append(len(audio) / SAMPLE_RATE)
            return [(" Mittlerer", 0.6, 1.1), (" Absatz.", 1.2, 1.9)]  # relative to the piece

    import threading
    hold = threading.Event()
    server = AppServer(engine, port=0)
    server.start()
    try:
        def post(body):
            c = http.client.HTTPConnection("127.0.0.1", server.port, timeout=5)
            c.request("POST", "/api/align", body=json.dumps(body), headers={"X-Vorlesung": "1"})
            r = c.getresponse()
            return r.status, json.loads(r.read() or b"{}")

        body = {"id": session.name, "start": 10.0, "end": 12.0, "text": "Mittlerer Absatz."}
        assert post(body)[0] == 409  # speech model not loaded yet
        engine._transcriber = FakeTranscriber()
        status, data = post(body)
        assert status == 200
        assert data["words"] == [[10.1, 10.6], [10.7, 11.4]]  # shifted to recording time
        assert post(body)[1] == data and len(calls) == 1  # cached
        assert abs(calls[0] - 3.0) < 0.05  # only the paragraph (+0.5 s on each side) is decoded
        assert post({**body, "id": "gibtsnicht"})[0] == 404
        engine._job_thread = threading.Thread(target=hold.wait)
        engine._job_thread.start()  # pretend a recording is running
        assert post({**body, "start": 1.0})[0] == 409  # not during a recording
    finally:
        hold.set()
        server.close()


def _fake_transcriber(monkeypatch, model):
    """Transcriber without a real model: `model(chunk_no, prompt)` returns the text."""
    from lecture_transcriber import transcriber as tmod

    monkeypatch.setattr(tmod, "speech_regions", lambda audio: [(0.0, len(audio) / SAMPLE_RATE)])
    tr = tmod.Transcriber.__new__(tmod.Transcriber)
    tr.topic_prompt, tr._context, tr._last_key, tr.poor_streak = "", "", "", 0
    calls = []

    def run(audio, prompt, eco=False):
        calls.append(prompt)
        text = model(int(audio[0]), prompt)
        return [{"start": 0.0, "end": len(audio) / SAMPLE_RATE, "text": " " + text,
                 "no_speech_prob": 0.1, "avg_logprob": -0.3}] if text else []

    tr._run = run
    return tr, calls


def test_context_loop_vielen_dank_is_broken(monkeypatch):
    # The intro is transcribed as "Vielen Dank." and the model then copies
    # whatever is in its context: before the fix, 25 minutes of "Vielen Dank.".
    lecture = "Heute geht es um die Bewertung von Investitionen mit einem einheitlichen Kalkulationszins"

    def model(n, prompt):
        if prompt and "Vielen Dank" in prompt:
            return "Vielen Dank."
        return "Vielen Dank." if n == 0 else f"{lecture} Teil {n}."

    tr, _ = _fake_transcriber(monkeypatch, model)
    texts = []
    for n in range(6):
        audio = np.full(20 * SAMPLE_RATE, n, dtype=np.float32)
        texts += [s.text for s in tr.transcribe_chunk(audio, n * 20.0)]
    assert sum(t == "Vielen Dank." for t in texts) <= 1
    assert sum(t.startswith("Heute geht es") for t in texts) == 5
    assert "Vielen Dank" not in tr._prompt()
    assert tr.poor_streak == 0


def test_poor_recognition_is_counted_and_not_used_as_context(monkeypatch):
    tr, calls = _fake_transcriber(monkeypatch, lambda n, prompt: "Vielen Dank.")
    out = []
    for n in range(4):
        out += tr.transcribe_chunk(np.full(20 * SAMPLE_RATE, n, dtype=np.float32), n * 20.0)
    assert [s.text for s in out] == ["Vielen Dank."]  # repeats in later chunks are dropped
    assert tr.poor_streak == 4
    assert all(p is None for p in calls)  # never fed back as context


def test_normal_speech_keeps_context(monkeypatch):
    tr, calls = _fake_transcriber(
        monkeypatch, lambda n, prompt: f"Satz {n}: Der Anspruch aus Paragraf 433 BGB setzt einen wirksamen Kaufvertrag voraus.")
    for n in range(3):
        tr.transcribe_chunk(np.full(8 * SAMPLE_RATE, n, dtype=np.float32), n * 8.0)
    assert calls[0] is None and "Satz 1" in calls[2]
    assert len(calls) == 3  # no retries
    assert tr.poor_streak == 0


def test_engine_warns_when_recognition_yields_nothing(tmp_path):
    from lecture_transcriber.engine import Engine

    engine = Engine(str(tmp_path / "v"))
    tr = SimpleNamespace(poor_streak=2)
    engine._check_recognition(tr)
    assert engine.state["warning"] == ""
    tr.poor_streak = 3
    engine._check_recognition(tr)
    assert engine.state["warning"] == Engine.POOR_WARNING
    tr.poor_streak = 0
    engine._check_recognition(tr)
    assert engine.state["warning"] == ""
