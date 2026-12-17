import Foundation

// Export a finished session as Word, text, Markdown, subtitles or audio
// (port of export.py).

public struct ExportFormat {
    public let label: String
    public let ext: String
    public let mime: String
}

public let exportFormats: [String: ExportFormat] = [
    "docx": ExportFormat(label: "Word-Dokument", ext: ".docx",
                         mime: "application/vnd.openxmlformats-officedocument.wordprocessingml.document"),
    "txt": ExportFormat(label: "Text", ext: ".txt", mime: "text/plain; charset=utf-8"),
    "md": ExportFormat(label: "Markdown (mit Zeitmarken)", ext: ".md", mime: "text/markdown; charset=utf-8"),
    "srt": ExportFormat(label: "Untertitel (SRT)", ext: ".srt", mime: "application/x-subrip"),
    "wav": ExportFormat(label: "Audioaufnahme (WAV)", ext: ".wav", mime: "audio/wav"),
    // The recording in whatever form it is stored (WAV, compressed M4A, imported file).
    "audio": ExportFormat(label: "Audioaufnahme", ext: "", mime: "application/octet-stream"),
]

public let audioMIME: [String: String] = [
    ".wav": "audio/wav", ".m4a": "audio/mp4", ".mp3": "audio/mpeg", ".mp4": "video/mp4",
    ".mov": "video/quicktime", ".aac": "audio/aac", ".flac": "audio/flac", ".ogg": "audio/ogg",
    ".webm": "video/webm", ".mkv": "video/x-matroska", ".caf": "audio/x-caf", ".aiff": "audio/aiff",
]

extension URL {
    /// ".wav" (with dot, lowercased) or "".
    var dotExtension: String { pathExtension.isEmpty ? "" : "." + pathExtension.lowercased() }
}

/// aufnahme.wav, the compressed aufnahme.m4a, or the imported file.
public func findAudio(_ session: URL, info: JSONObject?) -> URL? {
    for name in ["aufnahme.wav", "aufnahme.m4a"] {
        let url = session.appendingPathComponent(name)
        if FileManager.default.exists(url) { return url }
    }
    let source = (Value.string(info?["source"]) as NSString).lastPathComponent
    if !source.isEmpty {
        let url = session.appendingPathComponent(source)
        if FileManager.default.isFile(url) { return url }
    }
    return nil
}

public func availableFormats(_ session: URL, info: JSONObject?) -> [String] {
    var out = ["docx", "txt", "md", "srt"]
    if FileManager.default.exists(session.appendingPathComponent("aufnahme.wav")) { out.append("wav") }
    if findAudio(session, info: info) != nil { out.append("audio") }
    return out
}

public func defaultFilename(_ info: JSONObject, format: String, ext: String = "") -> String {
    let title = Value.string(info["title"]).isEmpty ? "Vorlesung" : Value.string(info["title"])
    let date = Dates.parseISO(Value.string(info["started"])).map { Dates.format($0, "yyyy-MM-dd") } ?? ""
    var safe = String(title.filter { !"/\\:*?\"<>|".contains($0) }).trimmed
    if safe.isEmpty { safe = "Vorlesung" }
    return "\(safe) \(date)".trimmed + (ext.isEmpty ? exportFormats[format]!.ext : ext)
}

private func dateLine(_ info: JSONObject) -> String {
    Dates.parseISO(Value.string(info["started"])).map { Dates.format($0, "dd.MM.yyyy, HH:mm") + " Uhr" } ?? ""
}

/// File content for the given format (not used for audio).
public func exportBytes(session: URL, info: JSONObject, paragraphs: [JSONObject], format: String) throws -> Data {
    switch format {
    case "docx":
        let title = Value.string(info["title"]).isEmpty ? "Vorlesung" : Value.string(info["title"])
        return buildDocx(title: title, subtitle: dateLine(info), paragraphs: paragraphs)
    case "txt":
        return Data((paragraphs.map { Value.string($0["text"]) }.joined(separator: "\n\n") + "\n").utf8)
    case "md", "srt":
        return (try? Data(contentsOf: session.appendingPathComponent("transkript.\(format)"))) ?? Data()
    default:
        throw VorlesungError.badRequest("Unbekanntes Format: \(format)")
    }
}

@discardableResult
public func exportTo(session: URL, info: JSONObject, paragraphs: [JSONObject], format: String, target: URL) throws -> URL {
    var target = target
    let audio = format == "audio" ? findAudio(session, info: info) : nil
    if target.pathExtension.isEmpty {
        let ext = audio?.dotExtension ?? exportFormats[format]!.ext
        target = target.deletingLastPathComponent().appendingPathComponent(target.lastPathComponent + ext)
    }
    let fm = FileManager.default
    if format == "wav" || format == "audio" {
        let source = format == "wav" ? session.appendingPathComponent("aufnahme.wav") : audio
        guard let source else { throw VorlesungError.notFound }
        if fm.exists(target) { try fm.removeItem(at: target) }
        try fm.copyItem(at: source, to: target)
    } else {
        try exportBytes(session: session, info: info, paragraphs: paragraphs, format: format).write(to: target)
    }
    return target
}

// MARK: - Minimal .docx writer. Opens in Word, Pages and Google Docs.

private let contentTypes = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
<Default Extension="xml" ContentType="application/xml"/>
<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
<Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
</Types>
"""

private let rels = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
</Relationships>
"""

private let docRels = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
</Relationships>
"""

private let styles = """
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
<w:docDefaults>
<w:rPrDefault><w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:cs="Calibri"/><w:sz w:val="23"/><w:lang w:val="de-DE"/></w:rPr></w:rPrDefault>
<w:pPrDefault><w:pPr><w:spacing w:after="160" w:line="300" w:lineRule="auto"/></w:pPr></w:pPrDefault>
</w:docDefaults>
<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/></w:style>
<w:style w:type="paragraph" w:styleId="Title"><w:name w:val="Title"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/>
<w:pPr><w:spacing w:after="60"/></w:pPr><w:rPr><w:b/><w:sz w:val="44"/></w:rPr></w:style>
<w:style w:type="paragraph" w:styleId="Subtitle"><w:name w:val="Subtitle"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/>
<w:pPr><w:spacing w:after="360"/></w:pPr><w:rPr><w:color w:val="777777"/><w:sz w:val="20"/></w:rPr></w:style>
</w:styles>
"""

func xmlEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
}

private func run(_ text: String, _ props: String = "") -> String {
    let rpr = props.isEmpty ? "" : "<w:rPr>\(props)</w:rPr>"
    return "<w:r>\(rpr)<w:t xml:space=\"preserve\">\(xmlEscape(text))</w:t></w:r>"
}

public func buildDocx(title: String, subtitle: String, paragraphs: [JSONObject], withTimestamps: Bool = true) -> Data {
    var body = ["<w:p><w:pPr><w:pStyle w:val=\"Title\"/></w:pPr>\(run(title))</w:p>"]
    if !subtitle.isEmpty {
        body.append("<w:p><w:pPr><w:pStyle w:val=\"Subtitle\"/></w:pPr>\(run(subtitle))</w:p>")
    }
    for p in paragraphs {
        var runs = ""
        let time = Value.string(p["time"])
        if withTimestamps && !time.isEmpty {
            runs += run(time + "  ", "<w:color w:val=\"999999\"/><w:sz w:val=\"18\"/>")
        }
        runs += run(Value.string(p["text"]))
        body.append("<w:p>\(runs)</w:p>")
    }
    body.append("<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/>"
        + "<w:pgMar w:top=\"1417\" w:right=\"1417\" w:bottom=\"1134\" w:left=\"1417\" "
        + "w:header=\"708\" w:footer=\"708\" w:gutter=\"0\"/></w:sectPr>")
    let document = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
        + "<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body>"
        + body.joined() + "</w:body></w:document>"
    var zip = ZipWriter()
    zip.add("[Content_Types].xml", Data(contentTypes.utf8))
    zip.add("_rels/.rels", Data(rels.utf8))
    zip.add("word/_rels/document.xml.rels", Data(docRels.utf8))
    zip.add("word/document.xml", Data(document.utf8))
    zip.add("word/styles.xml", Data(styles.utf8))
    return zip.finish()
}

// MARK: - ZIP (stored, no compression) — enough for .docx

private let crcTable: [UInt32] = (0..<256).map { n -> UInt32 in
    var c = UInt32(n)
    for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    return c
}

func crc32(_ data: Data) -> UInt32 {
    var c: UInt32 = 0xFFFF_FFFF
    for b in data { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
    return c ^ 0xFFFF_FFFF
}

struct ZipWriter {
    private var out = Data()
    private var central = Data()
    private var count = 0

    private static func le16(_ v: Int) -> Data { var x = UInt16(truncatingIfNeeded: v).littleEndian; return Data(bytes: &x, count: 2) }
    private static func le32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }

    mutating func add(_ name: String, _ data: Data) {
        let nameData = Data(name.utf8)
        let crc = crc32(data)
        let size = UInt32(data.count)
        let offset = UInt32(out.count)
        // DOS date/time: 1980-01-01 00:00
        let time = 0, date = (0 << 9) | (1 << 5) | 1
        var local = Data()
        local += Self.le32(0x0403_4b50) + Self.le16(20) + Self.le16(0x0800) + Self.le16(0)
        local += Self.le16(time) + Self.le16(date) + Self.le32(crc) + Self.le32(size) + Self.le32(size)
        local += Self.le16(nameData.count) + Self.le16(0) + nameData
        out += local + data
        var c = Data()
        c += Self.le32(0x0201_4b50) + Self.le16(20) + Self.le16(20) + Self.le16(0x0800) + Self.le16(0)
        c += Self.le16(time) + Self.le16(date) + Self.le32(crc) + Self.le32(size) + Self.le32(size)
        c += Self.le16(nameData.count) + Self.le16(0) + Self.le16(0) + Self.le16(0) + Self.le16(0)
        c += Self.le32(0) + Self.le32(offset) + nameData
        central += c
        count += 1
    }

    mutating func finish() -> Data {
        let start = UInt32(out.count)
        out += central
        out += Self.le32(0x0605_4b50) + Self.le16(0) + Self.le16(0) + Self.le16(count) + Self.le16(count)
        out += Self.le32(UInt32(central.count)) + Self.le32(start) + Self.le16(0)
        return out
    }
}
