import Foundation

/// Native "Save as" dialog of the platform.
public protocol SaveDialog: AnyObject {
    /// Asks where to save `suggestedName` and calls `write` with the chosen
    /// location (`write` returns the file actually written). Returns the text
    /// to show the user ("Gespeichert: …"), or nil if cancelled.
    func save(suggestedName: String, write: @escaping (URL) throws -> URL) throws -> String?
}

/// The local server that serves the app UI and talks to the engine (port of
/// server.py). The UI receives live updates via Server-Sent Events.
///
/// Bound to 127.0.0.1. POST requests need a custom header and the Host header
/// is checked, so websites open in a browser can't remote-control the app.
public final class AppServer {
    public let engine: Engine
    public let http: HTTPServer
    private let uiHTML: () -> Data
    /// "mac", "ipad" or "web": lets the UI adapt its wording.
    public var platform: String
    public var saveDialog: SaveDialog?
    /// Shows a file in Finder / the Files app.
    public var reveal: ((URL) -> Void)?
    private let testInput: [Float]?
    private let testSpeed: Double
    private var clients: [BlockingQueue<(String, JSONObject)>] = []
    private let lock = NSLock()

    public init(engine: Engine, port: UInt16 = 8765, platform: String = "web", uiHTML: @escaping () -> Data,
                testInput: [Float]? = nil, testSpeed: Double = 1) throws {
        self.engine = engine
        self.uiHTML = uiHTML
        self.platform = platform
        self.testInput = testInput
        self.testSpeed = testSpeed
        var handle: ((HTTPRequest) -> Void)?
        http = try HTTPServer(port: port) { request in handle?(request) }
        handle = { [unowned self] in self.handle($0) }
        engine.on { [weak self] event, data in self?.broadcast(event, data) }
    }

    public var url: URL { URL(string: "http://127.0.0.1:\(http.port)/")! }

    public func start() { http.start() }

    private func broadcast(_ event: String, _ data: JSONObject) {
        lock.lock(); let current = clients; lock.unlock()
        for q in current { q.put((event, data)) }
    }

    // MARK: request handling

    private func hostOK(_ request: HTTPRequest) -> Bool {
        var host = request.header("host") ?? ""
        if host.hasPrefix("[") {
            host = String(host.dropFirst().prefix { $0 != "]" })
        } else if let colon = host.lastIndex(of: ":") {
            host = String(host[..<colon])
        }
        return ["127.0.0.1", "localhost", "::1"].contains(host)
    }

    private func handle(_ request: HTTPRequest) {
        let conn = request.connection
        guard hostOK(request) else {
            conn.closeAfterResponse = true
            return conn.error("forbidden", status: 403)
        }
        if request.method == "GET" || request.method == "HEAD" {
            return get(request)
        }
        guard request.method == "POST", request.header("x-vorlesung") == "1" else {
            conn.closeAfterResponse = true
            return conn.error("forbidden", status: 403)
        }
        if request.path == "/api/upload" {
            do {
                try upload(request)
            } catch {
                conn.closeAfterResponse = true
                conn.error(message(error), status: 409)
            }
            return
        }
        let body = request.body().flatMap { JSON.object($0) } ?? [:]
        do {
            try post(request.path, body, conn)
        } catch VorlesungError.notFound {
            conn.error("not found", status: 404)
        } catch VorlesungError.badRequest(let text) {
            conn.error(text, status: 400)
        } catch {
            conn.error(message(error), status: 409)
        }
    }

    private func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func get(_ request: HTTPRequest) {
        let conn = request.connection
        let path = request.path
        let sessions = "/api/sessions/"
        if path == "/" || path == "/index.html" {
            conn.send(200, [("Content-Type", "text/html; charset=utf-8"), ("Cache-Control", "no-store")], uiHTML())
        } else if path == "/events" {
            events(conn)
        } else if path == "/api/devices" {
            devices(conn)
        } else if path == "/api/sessions" {
            conn.json(engine.listSessions())
        } else if path == "/api/corrections" {
            conn.json(engine.corrections.items())
        } else if path.hasPrefix(sessions) && path.hasSuffix("/audio") {
            audio(request, percentDecode(String(path.dropFirst(sessions.count).dropLast("/audio".count))))
        } else if path.hasPrefix(sessions) && path.hasSuffix("/export") {
            download(conn, percentDecode(String(path.dropFirst(sessions.count).dropLast("/export".count))),
                     request.query["format"] ?? "docx")
        } else if path.hasPrefix(sessions) {
            guard let data = engine.loadSession(percentDecode(String(path.dropFirst(sessions.count)))) else {
                return conn.error("not found", status: 404)
            }
            conn.json(data)
        } else {
            conn.error("not found", status: 404)
        }
    }

    private func post(_ path: String, _ body: JSONObject, _ conn: HTTPConnection) throws {
        let id = Value.string(body["id"])
        switch path {
        case "/api/start":
            try start(body, conn)
        case "/api/stop":
            engine.stop()
            conn.json(["ok": true])
        case "/api/pause":
            conn.json(["ok": engine.pause()])
        case "/api/resume":
            try engine.resume()
            conn.json(["ok": true])
        case "/api/corrections":
            conn.json(try engine.corrections.add(from: Value.string(body["from"]), to: Value.string(body["to"])))
        case "/api/corrections/delete":
            conn.json(try engine.corrections.remove(Value.string(body["from"])))
        case "/api/align":
            guard let start = Value.double(body["start"] ?? 0), let end = Value.double(body["end"] ?? 0) else {
                throw VorlesungError.badRequest("bad request")
            }
            conn.json(["words": try engine.align(id, start: start, end: end, text: Value.string(body["text"]))])
        case "/api/fix":
            conn.json(["ok": true, "paragraphs": try engine.applyFixes(id)])
        case "/api/rename":
            conn.json(try engine.renameSession(id, title: Value.string(body["title"])))
        case "/api/folder":
            conn.json(try engine.setFolder(id, folder: Value.string(body["folder"])))
        case "/api/delete":
            conn.json(["ok": true, "where": try engine.deleteSession(id)])
        case "/api/edit":
            guard let raw = body["paragraphs"] as? [Any] else { throw VorlesungError.badRequest("paragraphs fehlt") }
            let result = try engine.editSession(id, items: raw.map(EditItem.init(json:)),
                                                ids: Value.bool(body["ids"]), known: Value.int(body["known"]) ?? -1)
            conn.json(["ok": true, "paragraphs": result.paragraphs, "index": result.index, "ids": result.ids])
        case "/api/cancel":
            engine.cancel()
            conn.json(["ok": true])
        case "/api/save":
            try save(body, conn)
        case "/api/reveal":
            guard let session = engine.sessionPath(id) else { throw VorlesungError.notFound }
            let md = session.appendingPathComponent("transkript.md")
            reveal?(FileManager.default.exists(md) ? md : session)
            conn.json(["ok": true])
        default:
            conn.error("not found", status: 404)
        }
    }

    // MARK: export

    private func exportArgs(_ id: String, _ format: String) -> (URL, JSONObject, [JSONObject])? {
        guard let data = engine.loadSession(id), let info = data["info"] as? JSONObject else { return nil }
        let session = URL(fileURLWithPath: Value.string(data["path"]))
        guard availableFormats(session, info: info).contains(format) else { return nil }
        return (session, info, data["paragraphs"] as? [JSONObject] ?? [])
    }

    private func download(_ conn: HTTPConnection, _ id: String, _ format: String) {
        guard let (session, info, paragraphs) = exportArgs(id, format) else { return conn.error("not found", status: 404) }
        let audioURL = format == "audio" ? findAudio(session, info: info) : nil
        let ext = audioURL?.dotExtension ?? exportFormats[format]!.ext
        let name = defaultFilename(info, format: format, ext: audioURL?.dotExtension ?? "")
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .rfc3986Unreserved) ?? "transkript"
        let mime = audioURL.map { audioMIME[$0.dotExtension] ?? "application/octet-stream" } ?? exportFormats[format]!.mime
        let disposition = "attachment; filename=\"transkript\(ext)\"; filename*=UTF-8''\(encoded)"
        if format == "wav" || audioURL != nil {
            sendFile(conn, audioURL ?? session.appendingPathComponent("aufnahme.wav"), status: 200, range: nil,
                     headers: [("Content-Type", mime), ("Content-Disposition", disposition)])
            return
        }
        guard let body = try? exportBytes(session: session, info: info, paragraphs: paragraphs, format: format) else {
            return conn.error("not found", status: 404)
        }
        conn.send(200, [("Content-Type", mime), ("Content-Disposition", disposition)], body)
    }

    private func save(_ body: JSONObject, _ conn: HTTPConnection) throws {
        let format = Value.string(body["format"]).isEmpty ? "docx" : Value.string(body["format"])
        guard let (session, info, paragraphs) = exportArgs(Value.string(body["id"]), format) else {
            throw VorlesungError.notFound
        }
        guard let saveDialog else { return conn.error("no dialog", status: 501) }  // UI falls back to a download
        let audioURL = format == "audio" ? findAudio(session, info: info) : nil
        let name = defaultFilename(info, format: format, ext: audioURL?.dotExtension ?? "")
        let shown = try saveDialog.save(suggestedName: name) { target in
            try exportTo(session: session, info: info, paragraphs: paragraphs, format: format, target: target)
        }
        if let shown {
            conn.json(["ok": true, "path": shown])
        } else {
            conn.json(["ok": false, "cancelled": true])
        }
    }

    // MARK: audio

    /// Serve the recording with HTTP range support (needed for seeking).
    private func audio(_ request: HTTPRequest, _ id: String) {
        let conn = request.connection
        guard let url = engine.audioPath(id) else { return conn.error("not found", status: 404) }
        engine.touchAudio(id)  // don't compress it away while listening
        let mime = audioMIME[url.dotExtension] ?? "application/octet-stream"
        sendFile(conn, url, status: 200, range: request.header("range"),
                 headers: [("Content-Type", mime), ("Accept-Ranges", "bytes"), ("Cache-Control", "no-store")],
                 headOnly: request.method == "HEAD")
    }

    private static let rangeRx = Regex(#"^bytes=(\d*)-(\d*)$"#)

    private func sendFile(_ conn: HTTPConnection, _ url: URL, status: Int, range: String?,
                          headers: [(String, String)], headOnly: Bool = false) {
        let size = FileManager.default.fileSize(url)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return conn.error("not found", status: 404) }
        defer { try? handle.close() }
        var start = 0, end = size - 1, code = status
        var extra: [(String, String)] = []
        let spec = (range ?? "").trimmed
        if let m = Self.rangeRx.firstMatch(spec) {
            let ns = spec as NSString
            let a = m.group(1, in: ns) ?? "", b = m.group(2, in: ns) ?? ""
            if !a.isEmpty || !b.isEmpty {
                if !a.isEmpty {
                    start = Int(a) ?? 0
                    end = b.isEmpty ? size - 1 : min(Int(b) ?? size - 1, size - 1)
                } else {  // suffix range: last N bytes
                    start = max(0, size - (Int(b) ?? 0))
                }
                if start > end || start >= size {
                    conn.send(416, [("Content-Range", "bytes */\(size)")], Data())
                    return
                }
                code = 206
                extra.append(("Content-Range", "bytes \(start)-\(end)/\(size)"))
            }
        }
        let length = max(0, end - start + 1)
        guard conn.sendHead(code, headers + extra + [("Content-Length", String(length))]), !headOnly else { return }
        do {
            try handle.seek(toOffset: UInt64(start))
            var remaining = length
            while remaining > 0 {
                let block = handle.readData(ofLength: min(remaining, 1 << 16))
                if block.isEmpty { break }
                if !conn.write(block) { conn.closeAfterResponse = true; return }  // player jumped elsewhere
                remaining -= block.count
            }
        } catch {
            conn.closeAfterResponse = true
        }
    }

    // MARK: other routes

    private func devices(_ conn: HTTPConnection) {
        var list: [JSONObject] = []
        var problem = ""
        do { list = try engine.audio.inputDevices() } catch { problem = message(error) }
        if testInput != nil {
            list.insert(["id": "test", "name": "Testdatei", "default": true], at: 0)
            problem = ""
        }
        conn.json(["devices": list, "error": problem])
    }

    private func start(_ data: JSONObject, _ conn: HTTPConnection) throws {
        let device = Value.string(data["device"]).isEmpty ? nil : Value.string(data["device"])
        var source: AudioSource?
        if let testInput, device == nil || device == "test" {
            source = SampleSource(samples: testInput, speed: testSpeed)
        }
        let session = try engine.startLive(
            title: Value.string(data["title"]).trimmed, device: device, prompt: Value.string(data["prompt"]).trimmed,
            source: source, eco: Value.bool(data["eco"]), folder: Value.string(data["folder"]))
        conn.json(["ok": true, "session": session.lastPathComponent])
    }

    private func upload(_ request: HTTPRequest) throws {
        let conn = request.connection
        let q = request.query
        var name = ((q["filename"] ?? "aufnahme") as NSString).lastPathComponent
        if name.isEmpty || name.hasPrefix(".") { name = "aufnahme" + (name.hasPrefix(".") ? name : "") }
        if request.contentLength <= 0 { return conn.error("Leere Datei") }
        if engine.busy {
            conn.closeAfterResponse = true  // body is not read
            return conn.error("Es läuft bereits eine Aufnahme oder Transkription.", status: 409)
        }
        let dir = engine.outputDir.appendingPathComponent(".import")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: tmp)
        let written = try request.saveBody(to: tmp)
        if written < request.contentLength {
            try? FileManager.default.removeItem(at: tmp)
            conn.closeAfterResponse = true
            return conn.error("Upload unvollständig", status: 400)
        }
        let title = (q["title"] ?? "").trimmed
        let session = try engine.transcribeFile(tmp, title: title.isEmpty ? (name as NSString).deletingPathExtension : title,
                                                prompt: (q["prompt"] ?? "").trimmed, move: true,
                                                folder: (q["folder"] ?? "").trimmed)
        conn.json(["ok": true, "session": session.lastPathComponent])
    }

    private func events(_ conn: HTTPConnection) {
        guard conn.sendHead(200, [("Content-Type", "text/event-stream"), ("Cache-Control", "no-store"),
                                  ("Connection", "keep-alive")]) else { return }
        let queue = BlockingQueue<(String, JSONObject)>()
        lock.lock()
        clients.append(queue)
        var initial = engine.snapshot()
        initial["native_save"] = saveDialog != nil
        initial["platform"] = platform
        lock.unlock()
        defer {
            lock.lock(); clients.removeAll { $0 === queue }; lock.unlock()
            conn.closeAfterResponse = true
        }
        guard send(conn, "init", initial) else { return }
        while true {
            guard let (event, data) = queue.get(timeout: 15) else {
                if !conn.write(Data(": ping\n\n".utf8)) { return }
                continue
            }
            if !send(conn, event, data) { return }
        }
    }

    private func send(_ conn: HTTPConnection, _ event: String, _ data: JSONObject) -> Bool {
        conn.write(Data("event: \(event)\ndata: \(JSON.string(data))\n\n".utf8))
    }
}

extension CharacterSet {
    /// What Python's urllib.parse.quote leaves as is (plus "/").
    static let rfc3986Unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
}
