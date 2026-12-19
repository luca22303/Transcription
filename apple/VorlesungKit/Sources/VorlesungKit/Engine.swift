import Foundation

// The engine (port of engine.py): owns the speech model and runs one job at a
// time. Jobs are either a live recording (microphone -> split at pauses ->
// transcribe) or the transcription of an existing audio/video file. Both are
// written incrementally to a session folder. The UI subscribes to events via
// `on(_:)`.
//
// Recording and transcription run in separate threads, so audio is never
// dropped even if recognition briefly falls behind. There is no time limit.

public typealias EngineListener = (String, JSONObject) -> Void

/// Platform services the engine needs besides audio.
public protocol SystemServices: AnyObject {
    /// Keep the device awake and the app at full speed (no App Nap) while a job runs.
    func beginActivity(_ reason: String) -> AnyObject?
    func endActivity(_ token: AnyObject?)
    /// Move to the system trash; false if not possible (then a hidden folder is used).
    func moveToTrash(_ url: URL) -> Bool
}

public final class DefaultSystemServices: SystemServices {
    public init() {}
    public func beginActivity(_ reason: String) -> AnyObject? { nil }
    public func endActivity(_ token: AnyObject?) {}
    public func moveToTrash(_ url: URL) -> Bool { false }
}

private func cleanFolder(_ folder: Any?) -> String {
    String(Value.string(folder).normalizedWhitespace.prefix(60))
}

public final class Engine {
    public let outputDir: URL
    public let audio: AudioBackend
    public let system: SystemServices
    public let corrections: Corrections
    /// German legal notation (§ 823 Abs. 1 BGB) only makes sense for German.
    public let legalFormat: Bool
    private(set) var compressor: Compressor?

    private var listeners: [EngineListener] = []
    private let listenerLock = NSLock()
    private let lock = NSRecursiveLock()
    private var transcriber: Transcriber?
    private let modelReady = Flag()
    private var modelError: String?

    private var job: Job?
    private var source: AudioSource?
    private var makeSource: (() throws -> AudioSource)?
    private let cancelFlag = Flag()
    private let stopRequest = Flag()
    private let pauseRequest = Flag()
    private let resumed = Flag()
    private var paragraphs: [JSONObject] = []
    private var writer: TranscriptWriter?  // transcript being written right now
    private var finalIDs: [String: [Int]] = [:]  // paragraph ids of finished jobs
    private var audioAccess: [String: Date] = [:]
    private let alignLock = NSLock()
    private var alignCache: [String: [[Double]]] = [:]

    private var state: JSONObject = [
        "mode": "idle",  // idle | recording | paused | finishing | file
        "model": "loading",  // loading | ready | error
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
        "eco": false,
    ]

    public init(outputDir: URL, language: String = "de", audio: AudioBackend,
                system: SystemServices = DefaultSystemServices()) throws {
        self.outputDir = outputDir
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        self.audio = audio
        self.system = system
        legalFormat = ["de", "auto", ""].contains(language.lowercased())
        corrections = Corrections(url: outputDir.appendingPathComponent(".korrekturen.json"))
    }

    // MARK: events

    public func on(_ listener: @escaping EngineListener) {
        listenerLock.lock(); listeners.append(listener); listenerLock.unlock()
    }

    func emit(_ event: String, _ data: JSONObject) {
        listenerLock.lock(); let current = listeners; listenerLock.unlock()
        for l in current { l(event, data) }
    }

    func update(_ changes: JSONObject) {
        lock.lock()
        for (k, v) in changes { state[k] = v }
        let snapshot = state
        lock.unlock()
        emit("state", snapshot)
    }

    public func stateValue(_ key: String) -> Any? {
        lock.lock(); defer { lock.unlock() }
        return state[key]
    }

    private func stateString(_ key: String) -> String { Value.string(stateValue(key)) }

    public func snapshot() -> JSONObject {
        lock.lock(); defer { lock.unlock() }
        return ["state": state, "paragraphs": paragraphs]
    }

    // MARK: model

    /// Loads the speech model in the background. `factory` may report progress
    /// ("Lade Sprachmodell… 40 %") through its argument.
    public func loadModelAsync(_ factory: @escaping (_ status: @escaping (String) -> Void) throws -> SpeechRecognizer) {
        lock.lock()
        let retry = modelError != nil
        if retry { modelError = nil; modelReady.clear() }
        lock.unlock()
        if retry { update(["model": "loading", "model_desc": "", "model_error": ""]) }
        spawn("model-loader") { [self] in
            do {
                let recognizer = try factory { [weak self] text in self?.update(["model_desc": text]) }
                lock.lock(); transcriber = Transcriber(recognizer); lock.unlock()
                update(["model": "ready", "model_desc": recognizer.description, "model_error": ""])
            } catch {
                let message = error.localizedDescription
                lock.lock(); modelError = message; lock.unlock()
                update(["model": "error", "model_error": message])
            }
            modelReady.set()
        }
    }

    private func waitModel() throws -> Transcriber {
        modelReady.wait()
        lock.lock(); defer { lock.unlock() }
        guard let transcriber else {
            throw VorlesungError.conflict(modelError ?? "Modell konnte nicht geladen werden")
        }
        return transcriber
    }

    /// True if loading the model failed (e.g. no internet for the first download).
    public var modelFailed: Bool {
        lock.lock(); defer { lock.unlock() }
        return modelError != nil
    }

    public var modelDescription: String {
        lock.lock(); defer { lock.unlock() }
        return transcriber?.description ?? ""
    }

    // MARK: compression

    /// Compress finished recordings (and older ones) in the background.
    public func enableCompression() {
        guard let codec = audio.compressor, compressor == nil else { return }
        compressor = Compressor(engine: self, codec: codec)
        compressor?.start()
    }

    func audioRecentlyPlayed(_ sessionID: String, seconds: Double = 900) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let t = audioAccess[sessionID] else { return false }
        return Date().timeIntervalSince(t) < seconds
    }

    public func touchAudio(_ sessionID: String) {
        lock.lock(); audioAccess[sessionID] = Date(); lock.unlock()
    }

    // MARK: jobs

    public var busy: Bool {
        lock.lock(); defer { lock.unlock() }
        return job?.isAlive ?? false
    }

    private func newSession(title: String, kind: String, extra: JSONObject) throws -> URL {
        let session = try newSessionDir(base: outputDir, title: title)
        var info: JSONObject = [
            "title": title.isEmpty ? (kind == "live" ? "Vorlesung" : "Aufnahme") : title,
            "started": Dates.isoNow(),
            "kind": kind,
            "duration": 0,
        ]
        for (k, v) in extra { info[k] = v }
        try writeJSON(session.appendingPathComponent("info.json"), info)
        lock.lock(); paragraphs = []; lock.unlock()
        emit("reset", ["title": info["title"]!, "session": session.lastPathComponent])
        return session
    }

    static func finishInfo(_ session: URL, _ fields: JSONObject) {
        let url = session.appendingPathComponent("info.json")
        var info = readJSONObject(url) ?? [:]
        for (k, v) in fields { info[k] = v }
        try? writeJSON(url, info)
    }

    private func fix(_ text: String) -> String {
        fixText(text, corrections: corrections, legal: legalFormat)
    }

    private func publish(_ writer: TranscriptWriter, _ segments: [Segment]) {
        let fixed = segments.compactMap { s -> Segment? in
            let t = fix(s.text)
            return t.isEmpty ? nil : Segment(start: s.start, end: s.end, text: t)
        }
        if fixed.isEmpty { return }
        lock.lock()
        guard let item = writer.addParagraph(fixed) else { lock.unlock(); return }
        paragraphs.append(item)
        lock.unlock()
        emit("paragraph", item)
    }

    private func attachWriter(_ w: TranscriptWriter) {
        lock.lock(); writer = w; lock.unlock()
    }

    private func closeWriter(_ session: URL, _ w: TranscriptWriter) {
        lock.lock()
        w.close()
        finalIDs[session.lastPathComponent] = w.ids()
        if writer === w { writer = nil }
        lock.unlock()
    }

    /// Start recording. Throws if the device can't be opened.
    @discardableResult
    public func startLive(title: String = "", device: String? = nil, prompt: String = "",
                          source testSource: AudioSource? = nil, saveAudio: Bool = true,
                          eco: Bool = false, folder: String = "") throws -> URL {
        lock.lock(); defer { lock.unlock() }
        if busy { throw VorlesungError.conflict("Es läuft bereits eine Aufnahme oder Transkription.") }
        if let testSource {
            makeSource = { testSource }  // test input: continues where it stopped
        } else {
            makeSource = { [audio] in try audio.makeMicrophone(device: device) }
        }
        let src = try makeSource!()
        try src.start()  // fail early (permissions, unknown device) before creating files
        source = src
        cancelFlag.clear(); stopRequest.clear(); pauseRequest.clear(); resumed.clear()
        let session: URL
        do {
            session = try newSession(title: title, kind: "live",
                                     extra: ["source": src.name, "eco": eco, "folder": cleanFolder(folder)])
        } catch {
            src.stop()
            source = nil
            throw error
        }
        let job = Job("live-job") { [self] in liveJob(session, title, prompt, src, saveAudio, eco) }
        self.job = job
        update(["mode": "recording", "title": title, "session": session.lastPathComponent, "elapsed": 0.0,
                "backlog": 0, "warning": "", "progress": 0.0, "eco": eco])
        job.start()
        return session
    }

    /// Stop the recording (also from pause). Remaining audio is still transcribed.
    public func stop() {
        stopRequest.set()
        lock.lock(); let src = source; lock.unlock()
        src?.stop()
    }

    /// Pause the recording. The microphone is released until `resume()`.
    @discardableResult
    public func pause() -> Bool {
        lock.lock()
        guard stateString("mode") == "recording", let src = source, !pauseRequest.isSet else {
            lock.unlock()
            return false
        }
        resumed.clear()
        pauseRequest.set()
        lock.unlock()
        src.stop()
        return true
    }

    /// Continue a paused recording in the same session (same files).
    public func resume() throws {
        lock.lock(); defer { lock.unlock() }
        guard stateString("mode") == "paused", let makeSource else {
            throw VorlesungError.conflict("Die Aufnahme ist nicht pausiert.")
        }
        let src = try makeSource()
        try src.start()  // throws if the device is gone -> stays paused
        source = src
        pauseRequest.clear()
        resumed.set()
    }

    /// Stop and skip the transcription of anything not yet processed.
    public func cancel() {
        cancelFlag.set()
        stop()
    }

    public func wait(_ timeout: Double? = nil) {
        lock.lock(); let j = job; lock.unlock()
        j?.join(timeout)
    }

    private func liveJob(_ session: URL, _ title: String, _ prompt: String, _ firstSource: AudioSource,
                         _ saveAudio: Bool, _ eco: Bool) {
        guard let writer = try? TranscriptWriter(directory: session, title: title) else {
            update(["mode": "idle", "warning": "Transkript konnte nicht angelegt werden."])
            return
        }
        attachWriter(writer)
        let recorder = saveAudio ? try? WavRecorder(url: session.appendingPathComponent("aufnahme.wav")) : nil
        let segmenter = Segmenter(eco ? .eco : .live)
        // Fewer UI updates in power-saving mode (each one makes the window redraw).
        let statusInterval = eco ? 1.0 : 0.4
        let loopback = ["blackhole", "loopback", "soundflower", "monitor"].contains { firstSource.name.lowercased().contains($0) }
        let chunks = BlockingQueue<Chunk?>()
        var statsAudio = 0.0, statsCompute = 0.0
        let statsLock = NSLock()

        let worker = Job("transcribe") { [self] in
            let tr: Transcriber
            do {
                tr = try waitModel()
            } catch {
                update(["warning": "Spracherkennung nicht verfügbar: \(error.localizedDescription). Audio wird trotzdem aufgenommen."])
                return
            }
            tr.reset(prompt)
            writer.setNote(tr.description)
            while true {
                guard let next = chunks.get(), let chunk = next, !cancelFlag.isSet else { return }
                if !chunk.hasSpeech { continue }
                let t = Date()
                do {
                    let segments = try tr.transcribeChunk(chunk.audio, offset: chunk.start, eco: eco)
                    statsLock.lock()
                    statsCompute += Date().timeIntervalSince(t)
                    statsAudio += Double(chunk.audio.count) / Double(sampleRate)
                    statsLock.unlock()
                    publish(writer, segments)
                    checkRecognition(tr)
                } catch {  // keep going, never lose the lecture
                    emit("log", ["text": "Abschnitt übersprungen: \(error.localizedDescription)"])
                }
            }
        }
        worker.start()

        var src = firstSource
        var recorded = 0
        var peak: Float = 0
        var recentSum = 0.0, recentCount = 0
        var lastStatus = Date.distantPast
        var reportedDrops = 0
        var activity = system.beginActivity("Vorlesung wird aufgenommen")
        while true {
            while let block = src.nextBlock() {
                recorder?.write(block)
                recorded += block.count
                for x in block {
                    peak = max(peak, abs(x))
                    recentSum += Double(x) * Double(x)
                }
                recentCount += block.count
                for chunk in segmenter.push(block) { chunks.put(chunk) }
                let now = Date()
                if now.timeIntervalSince(lastStatus) >= statusInterval {
                    lastStatus = now
                    let rms = (recentCount > 0 ? recentSum / Double(recentCount) : 0).squareRoot() + 1e-9
                    recentSum = 0; recentCount = 0
                    let elapsed = Double(recorded) / Double(sampleRate)
                    var warning = stateString("warning")
                    if elapsed > 4 && peak == 0 {
                        if loopback {
                            warning = "Kein Ton von \(src.name). Läuft der Ton über das „Gerät mit mehreren Ausgängen“? "
                                + "In Zoom/Teams als Lautsprecher „Wie System“ wählen."
                        } else {
                            warning = Self.noSoundWarning
                        }
                    } else if warning.hasPrefix("Kein Ton") {
                        warning = ""
                    }
                    if src.dropouts > reportedDrops {
                        reportedDrops = src.dropouts
                        warning = "Audio-Aussetzer erkannt: Das Gerät kam mit der Aufnahme kurz nicht hinterher. "
                            + "Andere rechenintensive Programme schließen hilft."
                    }
                    let backlog = chunks.count
                    if backlog >= 3 && modelReady.isSet && !modelDescription.isEmpty {
                        warning = "Die Erkennung kommt nicht hinterher – der Text hängt etwas hinterher, "
                            + "die Aufnahme ist aber vollständig."
                    } else if warning.hasPrefix("Die Erkennung") && backlog == 0 {
                        warning = ""
                    }
                    update(["elapsed": elapsed, "level": 20 * log10(rms), "backlog": backlog, "warning": warning])
                }
            }

            if !pauseRequest.isSet || stopRequest.isSet { break }  // stopped (or the source ended by itself)

            // Paused: the microphone is released; what was said so far is
            // transcribed. Timestamps continue with the recorded time, so they
            // keep matching aufnahme.wav.
            system.endActivity(activity)
            activity = nil
            for chunk in segmenter.flush() { chunks.put(chunk) }
            var warning = stateString("warning")
            if warning.hasPrefix("Kein Ton") || warning.hasPrefix("Audio-Aussetzer") { warning = "" }
            var backlog = chunks.count
            update(["mode": "paused", "elapsed": Double(recorded) / Double(sampleRate), "level": -90.0,
                    "backlog": backlog, "warning": warning])
            while !resumed.wait(0.5) && !stopRequest.isSet {
                if chunks.count != backlog {
                    backlog = chunks.count
                    update(["backlog": backlog])
                }
            }
            if !resumed.isSet { break }  // "Beenden & speichern" while paused
            resumed.clear()
            lock.lock(); src = source ?? src; lock.unlock()
            if stopRequest.isSet { src.stop() }  // stop raced with resume
            reportedDrops = src.dropouts
            activity = system.beginActivity("Vorlesung wird aufgenommen")
            lastStatus = .distantPast
            update(["mode": "recording"])
        }

        system.endActivity(activity)
        lock.lock(); source = nil; lock.unlock()
        let duration = Double(recorded) / Double(sampleRate)
        update(["mode": "finishing", "elapsed": duration, "level": -90.0])
        for chunk in segmenter.flush() { chunks.put(chunk) }
        chunks.put(nil)
        while worker.isAlive {
            worker.join(0.3)
            update(["backlog": chunks.count])
        }

        recorder?.close()
        closeWriter(session, writer)
        statsLock.lock()
        let speed = statsCompute > 0 ? statsAudio / statsCompute : 0
        statsLock.unlock()
        Self.finishInfo(session, ["duration": (duration * 10).rounded() / 10, "model": modelDescription])
        update(["mode": "idle", "backlog": 0, "last_session": session.lastPathComponent, "warning": ""])
        compressor?.kick()
        emit("finished", ["session": session.lastPathComponent, "path": session.path, "duration": duration,
                          "speed": speed, "transcript": writer.mdURL.path])
    }

    public static let poorRecognitionWarning = "Die Spracherkennung versteht seit über einer Minute kaum etwas, "
        + "obwohl gesprochen wird. Kommt der Ton richtig an? Pegelanzeige und Audioquelle prüfen."

    /// Warn early if speech is detected but hardly any text comes out (instead
    /// of the user noticing only at the end of the lecture).
    func checkRecognition(_ tr: Transcriber) {
        let warning = stateString("warning")
        if tr.poorStreak >= 3 && !warning.hasPrefix("Kein Ton") {
            update(["warning": Self.poorRecognitionWarning])
        } else if tr.poorStreak == 0 && warning == Self.poorRecognitionWarning {
            update(["warning": ""])
        }
    }

    /// Shown when the microphone delivers only silence.
    public static var noSoundWarning = "Kein Ton vom Mikrofon. Mikrofon-Zugriff erlauben: "
        + "Systemeinstellungen › Datenschutz & Sicherheit › Mikrofon."

    /// Transcribe an existing recording into a new session folder.
    @discardableResult
    public func transcribeFile(_ path: URL, title: String = "", prompt: String = "", move: Bool = false,
                               folder: String = "") throws -> URL {
        lock.lock(); defer { lock.unlock() }
        if busy { throw VorlesungError.conflict("Es läuft bereits eine Aufnahme oder Transkription.") }
        cancelFlag.clear()
        let stem = path.deletingPathExtension().lastPathComponent
        let name = title.isEmpty ? stem : title
        let session = try newSession(title: name, kind: "datei",
                                     extra: ["source": path.lastPathComponent, "folder": cleanFolder(folder)])
        var target = session.appendingPathComponent(path.lastPathComponent)
        if move {
            try FileManager.default.moveItem(at: path, to: target)
        } else {
            target = path
        }
        let job = Job("file-job") { [self] in fileJob(session, name, prompt, target) }
        self.job = job
        update(["mode": "file", "title": name, "session": session.lastPathComponent,
                "progress": 0.0, "elapsed": 0.0, "warning": ""])
        job.start()
        return session
    }

    private func fileJob(_ session: URL, _ title: String, _ prompt: String, _ path: URL) {
        guard let writer = try? TranscriptWriter(directory: session, title: title) else { return }
        attachWriter(writer)
        var duration = 0.0
        var failure = ""
        let activity = system.beginActivity("Aufnahme wird transkribiert")
        do {
            update(["warning": "Lese Datei…"])
            let samples = try audio.decode(path)
            duration = Double(samples.count) / Double(sampleRate)
            update(["warning": modelDescription.isEmpty ? "Warte auf Modell…" : ""])
            let tr = try waitModel()
            tr.reset(prompt)
            writer.setNote(tr.description)
            update(["warning": ""])
            for chunk in chunksOfFile(samples) {
                if cancelFlag.isSet { break }
                if chunk.hasSpeech {
                    publish(writer, try tr.transcribeChunk(chunk.audio, offset: chunk.start))
                }
                update(["progress": min(1.0, chunk.end / max(duration, 1e-6)), "elapsed": chunk.end])
            }
        } catch {
            failure = "Datei konnte nicht transkribiert werden: \(error.localizedDescription)"
            emit("failure", ["message": failure])
        }
        system.endActivity(activity)
        closeWriter(session, writer)
        Self.finishInfo(session, ["duration": (duration * 10).rounded() / 10, "model": modelDescription])
        update(["mode": "idle", "progress": 1.0, "last_session": session.lastPathComponent, "warning": failure])
        emit("finished", ["session": session.lastPathComponent, "path": session.path, "duration": duration,
                          "transcript": writer.mdURL.path])
    }

    // MARK: archive

    public func listSessions() -> [JSONObject] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: outputDir, includingPropertiesForKeys: nil)) ?? []
        var items: [JSONObject] = []
        for d in dirs where fm.isDirectory(d) {
            guard var info = readJSONObject(d.appendingPathComponent("info.json")) else { continue }
            info["id"] = d.lastPathComponent
            items.append(info)
        }
        return items.sorted { Value.string($0["started"]) > Value.string($1["started"]) }
    }

    public func sessionPath(_ id: String) -> URL? {
        if id.isEmpty || id.contains("/") || id.contains("\\") || id.hasPrefix(".") { return nil }
        let path = outputDir.appendingPathComponent(id)
        return FileManager.default.exists(path.appendingPathComponent("info.json")) ? path : nil
    }

    public func loadSession(_ id: String) -> JSONObject? {
        guard let path = sessionPath(id), var info = readJSONObject(path.appendingPathComponent("info.json")) else {
            return nil
        }
        info["id"] = id
        let audioURL = findAudio(path, info: info)
        return ["info": info, "paragraphs": readWithCues(directory: path), "path": path.path,
                "audio": audioURL?.lastPathComponent ?? ""]
    }

    /// The recording of a session: aufnahme.wav/.m4a or the imported file.
    public func audioPath(_ id: String) -> URL? {
        guard let path = sessionPath(id) else { return nil }
        return findAudio(path, info: readJSONObject(path.appendingPathComponent("info.json")))
    }

    /// Exact time of every word of a paragraph, computed when it is played.
    /// Only the paragraph's piece of audio is analysed, so this costs nothing
    /// during the lecture itself.
    public func align(_ id: String, start: Double, end: Double, text: String) throws -> [[Double]] {
        if busy { throw VorlesungError.conflict("Während einer Aufnahme nicht verfügbar.") }
        lock.lock(); let tr = transcriber; lock.unlock()
        guard let tr else { throw VorlesungError.conflict("Spracherkennung noch nicht bereit.") }
        guard let path = audioPath(id) else { throw VorlesungError.notFound }
        let start = max(0, start)
        let end = min(max(end, start + 1), start + 90)
        let text = text.normalizedWhitespace
        let key = "\(id)|\((start * 100).rounded())|\((end * 100).rounded())|\(text)"
        lock.lock(); let cached = alignCache[key]; lock.unlock()
        if let cached { return cached }
        alignLock.lock(); defer { alignLock.unlock() }
        let (samples, t0) = try audio.decodeRange(path, start: start - 0.5, end: end + 0.5)
        if samples.isEmpty { return [] }
        // No prompt: given the known text, Whisper tends to repeat it instead
        // of listening. Plain recognition matches it reliably.
        let words = try tr.wordTimes(samples).map { WordTime(word: $0.word, start: $0.start + t0, end: $0.end + t0) }
        let times = mapWordTimes(text, recognized: words, span: (start, end))
        lock.lock()
        if alignCache.count > 300 { alignCache.removeAll() }
        alignCache[key] = times
        lock.unlock()
        return times
    }

    public func setFolder(_ id: String, folder: String) throws -> JSONObject {
        guard let path = sessionPath(id) else { throw VorlesungError.notFound }
        let clean = cleanFolder(folder)
        Self.finishInfo(path, ["folder": clean])
        return ["id": id, "folder": clean]
    }

    private func checkNotActive(_ id: String) throws {
        if busy && stateString("session") == id {
            throw VorlesungError.conflict("Das geht erst, wenn die Aufnahme beendet ist.")
        }
    }

    public func renameSession(_ id: String, title rawTitle: String) throws -> JSONObject {
        guard let path = sessionPath(id) else { throw VorlesungError.notFound }
        let title = String(rawTitle.normalizedWhitespace.prefix(120))
        if title.isEmpty { throw VorlesungError.conflict("Der Name darf nicht leer sein.") }
        lock.lock(); defer { lock.unlock() }
        Self.finishInfo(path, ["title": title])
        let md = path.appendingPathComponent("transkript.md")
        if FileManager.default.exists(md) && !(busy && stateString("session") == id),
           var mdLines = (try? readText(md))?.components(separatedBy: "\n"),
           let first = mdLines.first, first.hasPrefix("# ") {
            mdLines[0] = "# " + title
            try? atomicWrite(md, mdLines.joined(separator: "\n"))
        }
        if stateString("session") == id { state["title"] = title }
        return ["id": id, "title": title]
    }

    /// Moves a session to the trash (or a hidden folder where there is none).
    public func deleteSession(_ id: String) throws -> String {
        guard let path = sessionPath(id) else { throw VorlesungError.notFound }
        lock.lock(); defer { lock.unlock() }
        try checkNotActive(id)
        if system.moveToTrash(path) { return "Papierkorb" }
        let trash = outputDir.appendingPathComponent(".Papierkorb")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        var target = trash.appendingPathComponent(path.lastPathComponent)
        var i = 2
        while FileManager.default.exists(target) {
            target = trash.appendingPathComponent("\(path.lastPathComponent)_\(i)")
            i += 1
        }
        try FileManager.default.moveItem(at: path, to: target)
        return trash.path
    }

    /// Apply § notation and saved corrections to an existing transcript.
    public func applyFixes(_ id: String) throws -> [JSONObject] {
        guard let data = loadSession(id) else { throw VorlesungError.notFound }
        try checkNotActive(id)
        let paragraphs = data["paragraphs"] as? [JSONObject] ?? []
        let items = paragraphs.enumerated().map { EditItem(i: $0.offset, time: "", text: fix(Value.string($0.element["text"]))) }
        return try editSession(id, items: items).paragraphs
    }

    /// Save edits (changed/deleted paragraphs) of a transcript.
    ///
    /// While a session is being recorded, paragraphs are referenced by id
    /// (`ids: true`); afterwards by their position in the file. Returns the
    /// new paragraphs, the new reference of every item and whether those are ids.
    public func editSession(_ id: String, items rawItems: [EditItem], ids: Bool = false, known: Int = -1) throws
        -> (paragraphs: [JSONObject], index: [Int], ids: Bool) {
        guard let path = sessionPath(id), FileManager.default.exists(path.appendingPathComponent("transkript.md")) else {
            throw VorlesungError.notFound
        }
        var items = rawItems
        lock.lock()
        let activeWriter = stateString("session") == id ? writer : nil
        if let activeWriter {
            defer { lock.unlock() }
            if !ids { throw VorlesungError.conflict("Bitte neu laden: die Aufnahme läuft noch.") }
            let (paragraphs, index) = try activeWriter.edit(items, known: known)
            self.paragraphs = paragraphs
            return (paragraphs, index, true)
        }
        if ids {  // the recording ended while the app was sending: ids -> positions
            guard let order = finalIDs[id] else {
                lock.unlock()
                throw VorlesungError.conflict("Bitte neu laden: die Aufnahme wurde gerade beendet.")
            }
            var pos: [Int: Int] = [:]
            for (k, pid) in order.enumerated() { pos[pid] = k }
            items = items.map { EditItem(i: pos[$0.i] ?? -1, time: $0.time, text: $0.text) }
        }
        let result: ([JSONObject], [Int])
        do {
            result = try rewriteTranscript(directory: path, items: items)
        } catch {
            lock.unlock()
            throw error
        }
        finalIDs[id] = nil
        if stateString("session") == id {
            paragraphs = result.0.enumerated().map { k, p in
                var q = p
                q["i"] = k
                return q
            }
        }
        lock.unlock()
        Self.finishInfo(path, ["edited": Dates.isoNow()])
        return (result.0, result.1, false)
    }
}
