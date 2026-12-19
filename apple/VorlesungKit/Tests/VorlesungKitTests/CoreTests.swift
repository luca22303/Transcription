import Foundation
import XCTest
@testable import VorlesungKit

// Port of tests/test_core.py: fast tests without microphone or speech model.

func speechLike(_ seconds: Double, freq: Double = 220, amp: Double = 0.3) -> [Float] {
    (0..<Int(seconds * Double(sampleRate))).map { i in
        let t = Double(i) / Double(sampleRate)
        let env = 0.6 + 0.4 * sin(2 * .pi * 3 * t)
        return Float(amp * env * sin(2 * .pi * freq * t))
    }
}

func silence(_ seconds: Double, noise: Double = 0.002, seed: UInt64 = 0) -> [Float] {
    var state = seed &* 6364136223846793005 &+ 1442695040888963407
    return (0..<Int(seconds * Double(sampleRate))).map { _ in
        // Box-Muller with a small LCG: reproducible Gaussian noise.
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let u1 = Double((state >> 11) & 0xFFFFF) / Double(0x100000) + 1e-9
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let u2 = Double((state >> 11) & 0xFFFFF) / Double(0x100000)
        return Float(noise * (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2))
    }
}

func feed(_ seg: Segmenter, _ audio: [Float], block: Int = 1600) -> [Chunk] {
    var chunks: [Chunk] = []
    var i = 0
    while i < audio.count {
        chunks += seg.push(Array(audio[i..<min(i + block, audio.count)]))
        i += block
    }
    return chunks
}

func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("vk-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func plain(_ paragraphs: [JSONObject]) -> [[String]] {
    paragraphs.map { [Value.string($0["time"]), Value.string($0["text"])] }
}

final class SegmenterTests: XCTestCase {
    func testCutsAtPause() {
        let audio = speechLike(8) + silence(1) + speechLike(8) + silence(1) + speechLike(3)
        let seg = Segmenter(minSeconds: 6, maxSeconds: 25)
        let chunks = feed(seg, audio) + seg.flush()
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        XCTAssert((8.0...9.0).contains(chunks[0].end), "first cut at \(chunks[0].end)")
        XCTAssertEqual(chunks.reduce(0) { $0 + $1.audio.count }, audio.count)
        for (a, b) in zip(chunks, chunks.dropFirst()) { XCTAssertEqual(a.end, b.start, accuracy: 1e-6) }
    }

    func testForcesCutWithoutPause() {
        let audio = speechLike(60)
        let seg = Segmenter(minSeconds: 6, maxSeconds: 25)
        let chunks = feed(seg, audio) + seg.flush()
        XCTAssert(chunks.allSatisfy { $0.audio.count <= 25 * sampleRate })
        XCTAssertEqual(chunks.reduce(0) { $0 + $1.audio.count }, audio.count)
    }

    func testMarksSilence() {
        let seg = Segmenter(minSeconds: 6, maxSeconds: 25)
        let chunks = feed(seg, speechLike(10) + silence(1) + silence(30, seed: 1)) + seg.flush()
        XCTAssertTrue(chunks.first!.hasSpeech)
        XCTAssertFalse(chunks.last!.hasSpeech)
    }

    func testContinuousSpeechIsNotDiscarded() {
        let steady = (0..<(8 * sampleRate)).map { Float(0.2 * sin(2 * .pi * 200 * Double($0) / Double(sampleRate))) }
        var audio: [Float] = []
        for i in 0..<12 { audio += steady + silence(0.6, seed: UInt64(i)) }
        let seg = Segmenter(minSeconds: 6, maxSeconds: 25)
        XCTAssert((feed(seg, audio) + seg.flush()).allSatisfy(\.hasSpeech))
    }

    func testChunksOfFileCoverEverything() {
        let audio = speechLike(7) + silence(0.8) + speechLike(12)
        XCTAssertEqual(chunksOfFile(audio).reduce(0) { $0 + $1.audio.count }, audio.count)
    }

    func testEnergyVAD() {
        let regions = energySpeechRegions(silence(2) + speechLike(3) + silence(3, seed: 2))
        XCTAssertEqual(regions.count, 1)
        XCTAssert(regions[0].0 > 1.4 && regions[0].0 < 2.1 && regions[0].1 > 4.9 && regions[0].1 < 5.6, "\(regions)")
        XCTAssertTrue(energySpeechRegions(silence(5)).isEmpty)
    }
}

final class RecognitionTests: XCTestCase {
    func raw(_ text: String, start: Double = 0, end: Double = 2, nsp: Double = 0.1, lp: Double = -0.3) -> RawSegment {
        RawSegment(start: start, end: end, text: text, noSpeechProb: nsp, avgLogprob: lp)
    }

    func testDropsHallucinations() {
        let segs = [
            raw(" Heute geht es um Eigenwerte."),
            raw(" Untertitel im Auftrag des ZDF, 2021"),
            raw(" Vielen Dank fürs Zuschauen!"),
            raw(" ja ja ja ja ja ja ja ja ja"),
            raw(" Unsicher", nsp: 0.9, lp: -1.5),
            raw(" Außerhalb der Sprache", start: 20, end: 22),
        ]
        let out = cleanSegments(segs, offset: 100, regions: [(0, 10)])
        XCTAssertEqual(out.map(\.text), ["Heute geht es um Eigenwerte."])
        XCTAssertEqual(out[0].start, 100)
    }

    func testRepetitionLoopsAreCollapsed() {
        XCTAssertEqual(collapseRepeats("Und dann und dann und dann und dann kommt der Schluss."), "Und dann kommt der Schluss.")
        XCTAssertEqual(collapseRepeats("Die Klausur die Klausur die Klausur die Klausur"), "Die Klausur")
        XCTAssertEqual(collapseRepeats("Das ist sehr sehr wichtig."), "Das ist sehr sehr wichtig.")
        XCTAssertEqual(collapseRepeats("§ 823 Abs. 1 und § 823 Abs. 2"), "§ 823 Abs. 1 und § 823 Abs. 2")
        let same = (0..<5).map { raw(" Das ist so.", start: Double($0), end: Double($0 + 1)) }
        XCTAssertEqual(cleanSegments(same).map(\.text), ["Das ist so.", "Das ist so."])
    }

    func testTranscriberKeepsContext() throws {
        final class Echo: SpeechRecognizer {
            var prompts: [String?] = []
            var description: String { "echo" }
            func transcribe(_ audio: [Float], prompt: String?, eco: Bool) throws -> [RawSegment] {
                prompts.append(prompt)
                return [RawSegment(start: 0, end: 1, text: " Satz \(prompts.count).")]
            }
            func wordTimes(_ audio: [Float]) throws -> [WordTime] { [] }
            func speechRegions(_ audio: [Float]) -> [(Double, Double)]? { [(0, 5)] }
        }
        let echo = Echo()
        let tr = Transcriber(echo)
        tr.reset("Eigenwert")
        _ = try tr.transcribeChunk(speechLike(2), offset: 0)
        _ = try tr.transcribeChunk(speechLike(2), offset: 2)
        XCTAssertEqual(echo.prompts, ["Eigenwert", "Eigenwert Satz 1."])
    }
}

final class TextFixTests: XCTestCase {
    let cases: [(String, String)] = [
        ("Paragraf 384 BGB.", "§ 384 BGB."),
        ("Nach Paragraf 823 Absatz 1 BGB haftet", "Nach § 823 Abs. 1 BGB haftet"),
        ("Paragraph 812 Absatz 1 Satz 1 erste Alternative BGB", "§ 812 Abs. 1 S. 1 Alt. 1 BGB"),
        ("Paragrafen 823 und 826 BGB", "§§ 823 und 826 BGB"),
        ("Paragraf 249 folgende BGB", "§§ 249 ff. BGB"),
        ("Artikel 2 Absatz 1 in Verbindung mit Artikel 1 Absatz 1 Grundgesetz", "Art. 2 Abs. 1 i.V.m. Art. 1 Abs. 1 GG"),
        ("Paragraf 242 STGB", "§ 242 StGB"),
        ("Paragraf 311 b Absatz eins BGB", "§ 311b Abs. 1 BGB"),
        ("Paragraf 823 Absatz 1 und 2 BGB", "§ 823 Abs. 1 und 2 BGB"),
        ("Artikel 6 Absatz 1 Buchstabe a DSGVO", "Art. 6 Abs. 1 lit. a DSGVO"),
        ("Dieser Paragraf ist wichtig.", "Dieser Paragraf ist wichtig."),
        ("Satz 2 der Theorie", "Satz 2 der Theorie"),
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
    ]

    func testLegalCitations() {
        for (spoken, written) in cases { XCTAssertEqual(formatLegal(spoken), written, spoken) }
    }

    func testCorrections() throws {
        let c = Corrections(url: tempDir().appendingPathComponent(".korrekturen.json"))
        try c.add(from: "Eigen Wert", to: "Eigenwert")
        try c.add(from: "Prof. Müler", to: "Prof. Müller")
        XCTAssertEqual(c.apply("Der eigen  Wert und Prof. Müler, nicht Eigenwerte."),
                       "Der Eigenwert und Prof. Müller, nicht Eigenwerte.")
        XCTAssertEqual(try c.remove("eigen wert").map { $0["from"]! }, ["Prof. Müler"])
    }
}

final class TranscriptTests: XCTestCase {
    func testFormatting() {
        XCTAssertEqual(fmtClock(3725.4), "01:02:05")
        XCTAssertEqual(fmtSRT(61.5), "00:01:01,500")
        XCTAssertEqual(slugify("Analysis I: Folgen/Reihen"), "Analysis-I-FolgenReihen")
    }

    func testWriterAndWav() throws {
        let dir = tempDir()
        let w = try TranscriptWriter(directory: dir, title: "Analysis I", note: "test")
        w.addParagraph([Segment(start: 1, end: 3, text: "Erster Satz."), Segment(start: 3, end: 5, text: "Zweiter Satz.")])
        w.close()
        let md = try readText(dir.appendingPathComponent("transkript.md"))
        XCTAssert(md.hasPrefix("# Analysis I"))
        XCTAssert(md.contains("**[00:00:01]** Erster Satz. Zweiter Satz."))
        XCTAssert(try readText(dir.appendingPathComponent("transkript.srt")).contains("00:00:03,000 --> 00:00:05,000"))

        let rec = try WavRecorder(url: dir.appendingPathComponent("a.wav"))
        rec.write(speechLike(1.5))
        // Header is valid even before close() (crash safety).
        XCTAssertEqual(try WAV.read(dir.appendingPathComponent("a.wav")).samples.count, Int(1.5 * Double(sampleRate)))
        XCTAssertEqual(WAV.duration(dir.appendingPathComponent("a.wav")), 1.5, accuracy: 0.001)
        rec.close()
    }

    func writeSession(_ dir: URL) throws {
        let w = try TranscriptWriter(directory: dir, title: "Strafrecht")
        w.addParagraph([Segment(start: 1, end: 3, text: "Erster Satz."), Segment(start: 3, end: 5, text: "Zweiter Satz.")])
        w.addParagraph([Segment(start: 10, end: 12, text: "Mittlerer Absatz.")])
        w.addParagraph([Segment(start: 20, end: 22, text: "Tschüss, bis nächste Woche.")])
        w.close()
    }

    func testEditTranscriptRewritesAllFormats() throws {
        let dir = tempDir()
        try writeSession(dir)
        var (paragraphs, index) = try rewriteTranscript(directory: dir, items: [
            EditItem(i: 0, time: "", text: "Erster Satz."),
            EditItem(i: 1, time: "", text: " Mittlerer   Absatz. "),
            EditItem(i: 2, time: "", text: "   "),
        ])
        XCTAssertEqual(plain(paragraphs), [["00:00:01", "Erster Satz."], ["00:00:10", "Mittlerer Absatz."]])
        XCTAssertEqual(index, [0, 1, -1])
        let (header, again) = try readTranscript(dir.appendingPathComponent("transkript.md"))
        XCTAssert(header.hasPrefix("# Strafrecht"))
        XCTAssertEqual(again.map { [$0.time, $0.text] }, plain(paragraphs))
        XCTAssertEqual(try readText(dir.appendingPathComponent("transkript.txt")), "Erster Satz.\n\nMittlerer Absatz.\n\n")
        let cues = parseSRT(try readText(dir.appendingPathComponent("transkript.srt")))
        // The deleted sentence loses its subtitle, the rest keeps its timing.
        XCTAssertEqual(cues, [Cue(1, 3, "Erster Satz."), Cue(10, 12, "Mittlerer Absatz.")])
        XCTAssert(try readText(dir.appendingPathComponent("transkript-original.md")).contains("Tschüss"))

        // A deleted paragraph that is restored comes back with its own time.
        (paragraphs, index) = try rewriteTranscript(directory: dir, items: [
            EditItem(i: 0, time: "", text: "Erster Satz."), EditItem(i: -1, time: "00:00:20", text: "Tschüss."),
            EditItem(i: 1, time: "", text: "Mittlerer Absatz."), EditItem(i: 0, time: "", text: "doppelt"),
        ])
        XCTAssertEqual(paragraphs.map { Value.string($0["time"]) }, ["00:00:01", "00:00:20", "00:00:10"])
        XCTAssertEqual(index, [0, 1, 2, -1])
    }

    func testEditWhileRecordingKeepsNewParagraphs() throws {
        let dir = tempDir()
        let w = try TranscriptWriter(directory: dir, title: "Strafrecht")
        let a = w.addParagraph([Segment(start: 1, end: 3, text: "Erster.")])!
        let b = w.addParagraph([Segment(start: 5, end: 7, text: "Mein Nachbar redet.")])!
        let c = w.addParagraph([Segment(start: 9, end: 11, text: "Kam nach dem Abschicken.")])!
        let (paragraphs, ids) = try w.edit([EditItem(i: a["i"] as! Int, time: "", text: "Erster Satz.")], known: b["i"] as! Int)
        XCTAssertEqual(paragraphs.map { Value.string($0["text"]) }, ["Erster Satz.", "Kam nach dem Abschicken."])
        XCTAssertEqual(ids, [a["i"] as! Int])
        XCTAssertEqual(paragraphs[1]["i"] as? Int, c["i"] as? Int)
        let d = w.addParagraph([Segment(start: 13, end: 15, text: "Danach geht es weiter.")])!
        w.close()
        let md = try readText(dir.appendingPathComponent("transkript.md"))
        XCTAssert(md.hasPrefix("# Strafrecht") && !md.contains("Nachbar"))
        XCTAssertEqual(md.components(separatedBy: "**[").count - 1, 3)
        XCTAssert(md.contains("Danach geht es weiter."))
        XCTAssert(![a["i"] as! Int, c["i"] as! Int].contains(d["i"] as! Int))
        let srt = try readText(dir.appendingPathComponent("transkript.srt"))
        XCTAssert(srt.hasPrefix("1\n") && srt.contains("\n3\n") && !srt.contains("Nachbar"))
        let original = try readText(dir.appendingPathComponent("transkript-original.md"))
        XCTAssert(original.contains("Nachbar") && original.contains("Danach geht es weiter."))
    }

    func testMapWordTimesHandlesEditsAndLegalNotation() {
        let rec = [(" Also", 0.6, 1.0), (" nach", 1.0, 1.3), (" Paragraf", 1.3, 1.8), (" 823", 1.8, 2.3),
                   (" ähm", 2.4, 3.4), (" haftet", 3.5, 3.9), (" wer", 3.9, 4.6)].map { WordTime(word: $0.0, start: $0.1, end: $0.2) }
        let times = mapWordTimes("Also: Nach § 823 haftet, wer [eingefügt]", recognized: rec, span: (0.5, 9))
        XCTAssertEqual(times.count, 7)
        XCTAssertEqual(times[0], [0.6, 1.0])
        XCTAssertEqual(times[2][0], 1.3)  // "§" takes the time of "Paragraf"
        XCTAssertEqual(times[4], [3.5, 3.9])  // "haftet," matched despite the comma
        XCTAssert(times.allSatisfy { $0[0] <= $0[1] })
        XCTAssert(zip(times, times.dropFirst()).allSatisfy { $0[0] <= $1[0] })
        XCTAssertGreaterThanOrEqual(times.last![0], 4.6)
        XCTAssertEqual(mapWordTimes("Nichts erkannt", recognized: [], span: (2, 4))[0][0], 2.0)
        XCTAssertEqual(mapWordTimes("", recognized: rec, span: (0, 1)), [])
    }
}

final class ExportTests: XCTestCase {
    func testDocxIsValidZipWithText() throws {
        let data = buildDocx(title: "Analysis <I>", subtitle: "10.11.2026", paragraphs: [["time": "00:00:01", "text": "a & b"]])
        let file = tempDir().appendingPathComponent("t.docx")
        try data.write(to: file)
        // Check with an independent unzip (Python's zipfile).
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", "-c", """
            import sys, zipfile; from xml.dom.minidom import parseString
            z = zipfile.ZipFile(sys.argv[1]); assert z.testzip() is None
            doc = z.read('word/document.xml').decode(); parseString(doc)
            assert 'Analysis &lt;I&gt;' in doc and 'a &amp; b' in doc
            """, file.path]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    func testDefaultFilename() {
        XCTAssertEqual(defaultFilename(["title": "Lineare Algebra: VL 3", "started": "2026-11-10T10:15:00"], format: "docx"),
                       "Lineare Algebra VL 3 2026-11-10.docx")
    }

    func testSequenceMatcherMatchesDifflib() {
        let sm = SequenceMatcher(a: Array("abxcd"), b: Array("abcd"))
        XCTAssertEqual(sm.matchingBlocks().map { [$0.0, $0.1, $0.2] }, [[0, 0, 2], [3, 2, 2], [5, 4, 0]])
    }
}

final class EngineTests: XCTestCase {
    final class Fake: SpeechRecognizer {
        var description: String { "fake" }
        func transcribe(_ audio: [Float], prompt: String?, eco: Bool) throws -> [RawSegment] {
            [RawSegment(start: 0, end: 1, text: " Nach Paragraf 823 BGB.")]
        }
        func wordTimes(_ audio: [Float]) throws -> [WordTime] { [] }
    }

    func waitFor(_ engine: Engine, _ mode: String) {
        for _ in 0..<200 {
            if Value.string(engine.stateValue("mode")) == mode { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTFail("mode \(mode) not reached, got \(Value.string(engine.stateValue("mode")))")
    }

    func testPauseContinuesSameSessionAndArchive() throws {
        let dir = tempDir()
        let engine = try Engine(outputDir: dir, audio: WavOnlyAudioBackend())
        engine.loadModelAsync { _ in Fake() }
        var modes: [String] = []
        let lock = NSLock()
        engine.on { ev, d in
            guard ev == "state" else { return }
            lock.lock(); defer { lock.unlock() }
            let m = Value.string(d["mode"])
            if modes.last != m { modes.append(m) }
        }
        let src = SampleSource(samples: speechLike(8) + silence(1) + speechLike(8), speed: 4)
        let session = try engine.startLive(title: "Strafrecht", source: src, folder: "  Straf  recht ")
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(engine.pause())
        waitFor(engine, "paused")
        XCTAssertThrowsError(try engine.editSession(session.lastPathComponent, items: []))
        try engine.resume()
        waitFor(engine, "recording")
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(engine.pause())
        waitFor(engine, "paused")
        engine.stop()
        engine.wait(10)
        XCTAssertFalse(engine.busy)
        XCTAssertEqual(Array(modes.drop { $0 == "idle" }.prefix(5)), ["recording", "paused", "recording", "paused", "finishing"])
        let seconds = WAV.duration(session.appendingPathComponent("aufnahme.wav"))
        XCTAssert(seconds > 3 && seconds < 7, "recorded \(seconds) s")  // ~4.8 s; the pause is not in the file
        let sessions = engine.listSessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(Value.string(sessions[0]["folder"]), "Straf recht")
        let md = try readText(session.appendingPathComponent("transkript.md"))
        XCTAssert(md.contains("§ 823 BGB."), md)

        // rename, folder, delete
        let id = session.lastPathComponent
        _ = try engine.renameSession(id, title: "  Strafrecht   AT ")
        XCTAssert(try readText(session.appendingPathComponent("transkript.md")).hasPrefix("# Strafrecht AT\n"))
        XCTAssertEqual(Value.string(try engine.setFolder(id, folder: "Jura")["folder"]), "Jura")
        XCTAssertNil(engine.sessionPath("../x"))
        _ = try engine.deleteSession(id)
        XCTAssertEqual(engine.listSessions().count, 0)
    }

    func testFailedModelLoadCanBeRetried() throws {
        let engine = try Engine(outputDir: tempDir(), audio: WavOnlyAudioBackend())
        engine.loadModelAsync { _ in throw VorlesungError.conflict("offline") }
        for _ in 0..<100 where !engine.modelFailed { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(engine.modelFailed)
        XCTAssertEqual(Value.string(engine.stateValue("model_error")), "offline")
        engine.loadModelAsync { _ in Fake() }
        for _ in 0..<100 where Value.string(engine.stateValue("model")) != "ready" { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertEqual(Value.string(engine.stateValue("model")), "ready")
        XCTAssertFalse(engine.modelFailed)
        XCTAssertEqual(engine.modelDescription, "fake")
    }

    /// Fake model that copies its context, like Whisper did in a real lecture:
    /// the intro became "Vielen Dank." and then every chunk for 25 minutes.
    final class PromptCopier: SpeechRecognizer {
        var description: String { "copier" }
        var prompts: [String?] = []
        func transcribe(_ audio: [Float], prompt: String?, eco: Bool) throws -> [RawSegment] {
            prompts.append(prompt)
            let n = Int(audio[0])
            let seconds = Double(audio.count) / Double(sampleRate)
            let text = (prompt ?? "").contains("Vielen Dank") || n == 0 ? "Vielen Dank."
                : "Heute geht es um die Bewertung von Investitionen mit einem einheitlichen Kalkulationszins Teil \(n)."
            return [RawSegment(start: 0, end: seconds, text: " " + text, noSpeechProb: 0.1, avgLogprob: -0.3)]
        }
        func wordTimes(_ audio: [Float]) throws -> [WordTime] { [] }
        func speechRegions(_ audio: [Float]) -> [(Double, Double)]? { [(0, Double(audio.count) / Double(sampleRate))] }
    }

    func testContextLoopIsBroken() throws {
        let tr = Transcriber(PromptCopier())
        var texts: [String] = []
        for n in 0..<6 {
            let audio = [Float](repeating: Float(n), count: 20 * sampleRate)
            texts += try tr.transcribeChunk(audio, offset: Double(n) * 20).map(\.text)
        }
        XCTAssertLessThanOrEqual(texts.filter { $0 == "Vielen Dank." }.count, 1)
        XCTAssertEqual(texts.filter { $0.hasPrefix("Heute geht es") }.count, 5)
        XCTAssertEqual(tr.poorStreak, 0)
    }

    func testPoorRecognitionWarning() throws {
        final class Thanks: SpeechRecognizer {
            var description: String { "thanks" }
            func transcribe(_ audio: [Float], prompt: String?, eco: Bool) throws -> [RawSegment] {
                [RawSegment(start: 0, end: 20, text: " Vielen Dank.")]
            }
            func wordTimes(_ audio: [Float]) throws -> [WordTime] { [] }
            func speechRegions(_ audio: [Float]) -> [(Double, Double)]? { [(0, 20)] }
        }
        let engine = try Engine(outputDir: tempDir(), audio: WavOnlyAudioBackend())
        let tr = Transcriber(Thanks())
        var out: [Segment] = []
        for n in 0..<3 {
            out += try tr.transcribeChunk([Float](repeating: 0, count: 20 * sampleRate), offset: Double(n) * 20)
            if n < 2 { engine.checkRecognition(tr); XCTAssertEqual(Value.string(engine.stateValue("warning")), "") }
        }
        XCTAssertEqual(out.map(\.text), ["Vielen Dank."])
        engine.checkRecognition(tr)
        XCTAssertEqual(Value.string(engine.stateValue("warning")), Engine.poorRecognitionWarning)
    }
}
