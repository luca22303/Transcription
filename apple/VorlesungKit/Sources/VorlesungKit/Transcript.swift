import Foundation

// Transcript files (port of output.py): written incrementally while the
// lecture is recognized (crash safety), edited afterwards, read back with
// their subtitle cues.
//
//   transkript.md            "# Title", date line, "**[hh:mm:ss]** text" paragraphs
//   transkript.txt           plain paragraphs
//   transkript.srt           subtitles (one cue per recognized segment)
//   transkript-original.md   unedited copy, written at the first edit

public struct Cue: Equatable {
    public var start: Double
    public var end: Double
    public var text: String

    public init(_ start: Double, _ end: Double, _ text: String) {
        self.start = start
        self.end = end
        self.text = text
    }

    var json: [Any] { [start, end, text] }
}

/// A paragraph with its subtitle cues.
struct Entry {
    var id: Int = -1
    var time: String
    var text: String
    var cues: [Cue]
    var src: Int = -1  // position in the old list (edits)
}

/// One element of an edit request from the app: {"i", "time", "text"}.
public struct EditItem {
    public var i: Int
    public var time: String
    public var text: String

    public init(i: Int, time: String, text: String) {
        self.i = i
        self.time = time
        self.text = text
    }

    init(json: Any) {
        let d = json as? [String: Any] ?? [:]
        i = Value.int(d["i"]) ?? -1
        time = Value.string(d["time"])
        text = Value.string(d["text"])
    }
}

public func fmtClock(_ seconds: Double) -> String {
    let s = Int(seconds)
    return String(format: "%02d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
}

public func fmtSRT(_ seconds: Double) -> String {
    var ms = Int((seconds * 1000).rounded())
    let h = ms / 3_600_000; ms %= 3_600_000
    let m = ms / 60_000; ms %= 60_000
    let s = ms / 1000; ms %= 1000
    return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
}

public func slugify(_ text: String) -> String {
    var keep = ""
    for ch in text.trimmed {
        if ch.isLetter || ch.isNumber {
            keep.append(ch)
        } else if ch == " " || ch == "-" || ch == "_" {
            keep.append("-")
        }
    }
    var slug = keep.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    while slug.contains("--") { slug = slug.replacingOccurrences(of: "--", with: "-") }
    return String(slug.prefix(60))
}

public func newSessionDir(base: URL, title: String) throws -> URL {
    let name = Dates.format(Date(), "yyyy-MM-dd_HH-mm") + (title.isEmpty ? "" : "_\(slugify(title))")
    var path = base.appendingPathComponent(name)
    var i = 2
    while FileManager.default.exists(path) {
        path = base.appendingPathComponent("\(name)_\(i)")
        i += 1
    }
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    return path
}

private func paragraphLine(_ time: String, _ text: String) -> String { "**[\(time)]** \(text)\n\n" }

/// (markdown, text, srt) for a list of entries.
func renderTranscript(header: String, entries: [Entry]) -> (String, String, String) {
    let md = header + entries.map { paragraphLine($0.time, $0.text) }.joined()
    let txt = entries.map { $0.text + "\n\n" }.joined()
    var srt = ""
    var n = 0
    for e in entries {
        for c in e.cues {
            n += 1
            srt += "\(n)\n\(fmtSRT(c.start)) --> \(fmtSRT(c.end))\n\(c.text)\n\n"
        }
    }
    return (md, txt, srt)
}

/// Appends to a file and flushes immediately.
private final class TextFile {
    let url: URL
    private var handle: FileHandle?

    init(_ url: URL) throws {
        self.url = url
        _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    var isClosed: Bool { handle == nil }

    func append(_ text: String) {
        guard let handle else { return }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8))
    }

    func replace(_ text: String) {
        guard let handle else { return }
        try? handle.truncate(atOffset: 0)
        try? handle.seek(toOffset: 0)
        try? handle.write(contentsOf: Data(text.utf8))
    }

    func close() {
        try? handle?.close()
        handle = nil
    }
}

/// Writes the transcript while it is being recognized.
///
/// Every paragraph is written immediately (crash safety). Paragraphs already
/// written can be edited during the recording: `edit()` rewrites the files,
/// new paragraphs keep being appended afterwards.
public final class TranscriptWriter {
    public let directory: URL
    public let mdURL: URL
    let txtURL: URL
    let srtURL: URL
    let originalURL: URL
    private let md: TextFile
    private let txt: TextFile
    private let srt: TextFile
    private var original: TextFile?  // opened at the first edit
    private var srtIndex = 0
    private let title: String
    private var note: String
    private var header = ""
    private var entries: [Entry] = []
    private var nextID = 0
    private let lock = NSRecursiveLock()

    public init(directory: URL, title: String, note: String = "", stem: String = "transkript") throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        mdURL = directory.appendingPathComponent("\(stem).md")
        txtURL = directory.appendingPathComponent("\(stem).txt")
        srtURL = directory.appendingPathComponent("\(stem).srt")
        originalURL = directory.appendingPathComponent("\(stem)-original.md")
        md = try TextFile(mdURL)
        txt = try TextFile(txtURL)
        srt = try TextFile(srtURL)
        self.title = title.isEmpty ? "Vorlesung" : title
        self.note = note
    }

    public func setNote(_ note: String) {
        lock.lock(); self.note = note; lock.unlock()
    }

    private func ensureHeader() {
        if !header.isEmpty { return }
        header = "# \(title)\n\n*\(Dates.format(Date(), "dd.MM.yyyy, HH:mm")) Uhr*"
        if !note.isEmpty { header += " · *\(note)*" }
        header += "\n\n"
        md.append(header)
    }

    /// One paragraph per chunk of speech, prefixed with its start time.
    /// Returns {"i": id, "time", "text"}; the id stays valid across edits.
    @discardableResult
    public func addParagraph(_ segments: [Segment]) -> JSONObject? {
        guard let first = segments.first else { return nil }
        lock.lock(); defer { lock.unlock() }
        if md.isClosed { return nil }
        ensureHeader()
        let text = segments.map(\.text).joined(separator: " ").trimmed
        let entry = Entry(id: nextID, time: fmtClock(first.start), text: text,
                          cues: segments.map { Cue($0.start, $0.end, $0.text) })
        nextID += 1
        entries.append(entry)
        let line = paragraphLine(entry.time, text)
        md.append(line)
        txt.append(text + "\n\n")
        var cues = ""
        for c in entry.cues {
            srtIndex += 1
            cues += "\(srtIndex)\n\(fmtSRT(c.start)) --> \(fmtSRT(c.end))\n\(c.text)\n\n"
        }
        srt.append(cues)
        original?.append(line)
        return ["i": entry.id, "time": entry.time, "text": text]
    }

    public func paragraphs() -> [JSONObject] {
        lock.lock(); defer { lock.unlock() }
        return entries.map { ["i": $0.id, "time": $0.time, "text": $0.text] }
    }

    public func ids() -> [Int] {
        lock.lock(); defer { lock.unlock() }
        return entries.map(\.id)
    }

    /// Apply edits from the app while recording.
    ///
    /// `items` refer to paragraphs by id ("i"). Paragraphs with an id up to
    /// `known` that are missing in `items` are deleted; newer ones (which the
    /// app had not received yet) are kept. Returns the new paragraphs and the
    /// id of every item (or -1).
    public func edit(_ items: [EditItem], known: Int) throws -> ([JSONObject], [Int]) {
        lock.lock(); defer { lock.unlock() }
        if md.isClosed { throw VorlesungError.conflict("closed") }
        var position: [Int: Int] = [:]
        for (k, e) in entries.enumerated() { position[e.id] = k }
        let converted = items.map { EditItem(i: position[$0.i] ?? -1, time: $0.time, text: $0.text) }
        var (new, index) = applyEdits(entries, converted)
        let referenced = Set(new.compactMap { $0.src >= 0 ? $0.src : nil })
        for (k, e) in entries.enumerated() where e.id > known && !referenced.contains(k) {
            var copy = e
            copy.src = k
            new.append(copy)  // arrived after the app's last update
        }
        if original == nil {  // keep the unedited text, once
            ensureHeader()
            let file = try TextFile(originalURL)
            file.append(header + entries.map { paragraphLine($0.time, $0.text) }.joined())
            original = file
        }
        for k in new.indices {
            if new[k].src >= 0 {
                new[k].id = entries[new[k].src].id
            } else {
                new[k].id = nextID
                nextID += 1
            }
        }
        let ids = index.map { $0 >= 0 ? new[$0].id : -1 }
        entries = new.map { Entry(id: $0.id, time: $0.time, text: $0.text, cues: $0.cues) }
        let (mdText, txtText, srtText) = renderTranscript(header: header, entries: entries)
        md.replace(mdText)
        txt.replace(txtText)
        srt.replace(srtText)
        srtIndex = entries.reduce(0) { $0 + $1.cues.count }
        return (paragraphs(), ids)
    }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        if md.isClosed { return }
        ensureHeader()
        md.close(); txt.close(); srt.close(); original?.close()
    }
}

// MARK: - Reading and editing finished transcripts

private func parseClock(_ stamp: String) -> Double {
    let parts = stamp.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 3,
          let h = Int(parts[0].trimmingCharacters(in: .whitespaces)),
          let m = Int(parts[1].trimmingCharacters(in: .whitespaces)),
          let s = Int(parts[2].trimmingCharacters(in: .whitespaces)) else { return 0 }
    return Double(h * 3600 + m * 60 + s)
}

private func parseSRTTime(_ stamp: String) -> Double {
    let t = stamp.trimmed
    let comps = t.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
    let hms = String(comps[0])
    let ms = comps.count > 1 ? String(comps[1]) : ""
    let msValue = !ms.isEmpty && ms.allSatisfy(\.isASCIIDigit) ? Double(Int(ms) ?? 0) / 1000 : 0
    return parseClock(hms) + msValue
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

func lines(_ text: String) -> [String] {
    var parts = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        .components(separatedBy: "\n")
    if parts.last == "" { parts.removeLast() }
    return parts
}

func parseSRT(_ text: String) -> [Cue] {
    var cues: [Cue] = []
    for block in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n") {
        let ls = block.components(separatedBy: "\n").filter { !$0.trimmed.isEmpty }
        guard ls.count >= 2, let arrow = ls[1].range(of: "-->") else { continue }
        let a = String(ls[1][..<arrow.lowerBound]), b = String(ls[1][arrow.upperBound...])
        cues.append(Cue(parseSRTTime(a), parseSRTTime(b), ls[2...].joined(separator: " ").normalizedWhitespace))
    }
    return cues
}

/// (header, paragraphs [(time, text)]) of a transkript.md.
func readTranscript(_ mdURL: URL) throws -> (String, [(time: String, text: String)]) {
    var header: [String] = []
    var paragraphs: [(time: String, text: String)] = []
    for line in lines(try readText(mdURL)) {
        if line.hasPrefix("**["), let sep = line.range(of: "]** ") {
            let start = line.index(line.startIndex, offsetBy: 3)
            if start <= sep.lowerBound {
                paragraphs.append((String(line[start..<sep.lowerBound]), String(line[sep.upperBound...])))
                continue
            }
        }
        if paragraphs.isEmpty { header.append(line) }
    }
    let head = header.joined(separator: "\n")
    let stripped = head.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
    return (stripped + "\n\n", paragraphs)
}

/// Assign the subtitle cues to the paragraphs they were written for.
private func groupCues(_ cues: [Cue], _ paragraphs: [(time: String, text: String)]) -> [[Cue]]? {
    var groups: [[Cue]] = []
    var i = 0
    for p in paragraphs {
        let target = p.text.normalizedWhitespace
        var acc = ""
        var group: [Cue] = []
        while i < cues.count && acc.count < target.count {
            group.append(cues[i])
            acc = (acc + " " + cues[i].text).normalizedWhitespace
            i += 1
        }
        if acc != target { return nil }
        groups.append(group)
    }
    return i == cues.count ? groups : nil
}

/// Spread an edited paragraph over its original subtitle cues.
///
/// Every word of the new text is matched to the cue it came from (word diff),
/// so deleted sentences drop their cues and replaced words stay in sync with
/// the audio.
private func redistribute(_ group: [Cue], _ text: String) -> [Cue] {
    var old: [(String, Int)] = []
    for (k, cue) in group.enumerated() {
        for w in cue.text.split(whereSeparator: { $0.isWhitespace }) { old.append((String(w), k)) }
    }
    let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    if group.count == 1 || old.isEmpty { return [Cue(group[0].start, group[group.count - 1].end, text)] }
    var owner = [Int](repeating: 0, count: words.count)
    let sm = SequenceMatcher(a: old.map(\.0), b: words)
    for (tag, i1, i2, j1, j2) in sm.opcodes() {
        for j in j1..<j2 {
            let src: Int
            if tag == .equal || tag == .replace {
                src = i2 > i1 ? i1 + (j - j1) * (i2 - i1) / (j2 - j1) : i1
            } else {  // inserted words belong to the cue before them
                src = max(0, i1 - 1)
            }
            owner[j] = old[min(src, old.count - 1)].1
        }
    }
    var out: [Cue] = []
    for (k, c) in group.enumerated() {
        let part = zip(words, owner).filter { $0.1 == k }.map(\.0)
        if !part.isEmpty { out.append(Cue(c.start, c.end, part.joined(separator: " "))) }
    }
    return out
}

private let clockRx = Regex(#"\d\d:\d\d:\d\d"#)

/// New paragraph list from the app's edits.
///
/// `entries`: current paragraphs; `items`: the new order, each with "i" =
/// position in entries or -1. Paragraphs left out are deleted, empty ones too;
/// an item without a valid position (a deleted paragraph that was restored)
/// is kept with its own time. Returns new entries (with `src` = old position
/// or -1) and, per item, its new position (or -1).
func applyEdits(_ entries: [Entry], _ items: [EditItem]) -> ([Entry], [Int]) {
    var new: [Entry] = []
    var index: [Int] = []
    var used = Set<Int>()
    for item in items {
        let text = item.text.normalizedWhitespace
        var i = item.i
        if !(0 <= i && i < entries.count) || used.contains(i) { i = -1 }
        let stamp = i >= 0 ? entries[i].time : item.time
        if text.isEmpty || (i < 0 && !clockRx.fullMatch(stamp)) {
            index.append(-1)
            continue
        }
        let cues: [Cue]
        if i < 0 {
            let start = parseClock(stamp)
            cues = [Cue(start, start + 5, text)]
        } else {
            used.insert(i)
            let old = entries[i]
            cues = text == old.text.normalizedWhitespace ? old.cues : redistribute(old.cues, text)
        }
        index.append(new.count)
        new.append(Entry(time: stamp, text: text, cues: cues, src: i))
    }
    return (new, index)
}

private func paragraphJSON(_ e: Entry) -> JSONObject {
    ["time": e.time, "text": e.text, "cues": e.cues.map(\.json)]
}

/// Apply edits from the app to a finished transcript on disk.
///
/// `items` refer to paragraphs by their position in the file. The first edit
/// keeps a copy of the original as transkript-original.md. Returns the new
/// paragraphs and, for every item, its new position (or -1).
public func rewriteTranscript(directory: URL, items: [EditItem], stem: String = "transkript") throws
    -> ([JSONObject], [Int]) {
    let mdURL = directory.appendingPathComponent("\(stem).md")
    let srtURL = directory.appendingPathComponent("\(stem).srt")
    let (header, old) = try readTranscript(mdURL)
    let cues = FileManager.default.exists(srtURL) ? parseSRT(try readText(srtURL)) : []
    let groups = groupCues(cues, old)
    var entries: [Entry] = []
    for (k, p) in old.enumerated() {
        var group: [Cue]
        if let groups, !groups[k].isEmpty {
            group = groups[k]
        } else {  // subtitles don't match the text (old or foreign file): one cue per paragraph
            let start = parseClock(p.time)
            let next = k + 1 < old.count ? parseClock(old[k + 1].time) : start + 10
            group = [Cue(start, max(next, start + 1), p.text.normalizedWhitespace)]
        }
        entries.append(Entry(time: p.time, text: p.text, cues: group))
    }
    let backup = directory.appendingPathComponent("\(stem)-original.md")
    if !FileManager.default.exists(backup) {
        try Data(contentsOf: mdURL).write(to: backup)
    }
    let (new, index) = applyEdits(entries, items)
    let (md, txt, srt) = renderTranscript(header: header, entries: new)
    try atomicWrite(mdURL, md)
    try atomicWrite(directory.appendingPathComponent("\(stem).txt"), txt)
    try atomicWrite(srtURL, srt)
    return (new.map(paragraphJSON), index)
}

/// Paragraphs with their subtitle cues [[start, end, text], ...] (for
/// word-by-word highlighting while the audio plays). Cues are empty if the
/// subtitles don't match the text.
public func readWithCues(directory: URL, stem: String = "transkript") -> [JSONObject] {
    let mdURL = directory.appendingPathComponent("\(stem).md")
    let srtURL = directory.appendingPathComponent("\(stem).srt")
    guard let (_, paragraphs) = try? readTranscript(mdURL) else { return [] }
    let cues = (try? readText(srtURL)).map(parseSRT) ?? []
    let groups = groupCues(cues, paragraphs) ?? paragraphs.map { _ in [] }
    return zip(paragraphs, groups).map { p, g in
        ["time": p.time, "text": p.text, "cues": g.map(\.json)]
    }
}
