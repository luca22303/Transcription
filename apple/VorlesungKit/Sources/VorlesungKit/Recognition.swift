import Foundation

// Speech recognition interface and the filters for typical Whisper
// hallucinations (port of transcriber.py). The actual model (WhisperKit) is
// plugged in by the app.

public struct Segment: Equatable {
    public var start: Double
    public var end: Double
    public var text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

/// A segment as the recognizer returns it (times relative to the audio).
public struct RawSegment {
    public var start: Double
    public var end: Double
    public var text: String
    public var noSpeechProb: Double
    public var avgLogprob: Double

    public init(start: Double, end: Double, text: String, noSpeechProb: Double = 0, avgLogprob: Double = 0) {
        self.start = start
        self.end = end
        self.text = text
        self.noSpeechProb = noSpeechProb
        self.avgLogprob = avgLogprob
    }
}

public struct WordTime {
    public var word: String
    public var start: Double
    public var end: Double

    public init(word: String, start: Double, end: Double) {
        self.word = word
        self.start = start
        self.end = end
    }
}

/// A loaded speech model. Calls may come from different threads, but never
/// overlap if the implementation serializes them.
public protocol SpeechRecognizer: AnyObject {
    /// Shown in the app, e.g. "large-v3-turbo via WhisperKit".
    var description: String { get }
    /// Transcribe ≤ 30 s of audio. `eco`: fewer retries at higher temperature.
    func transcribe(_ audio: [Float], prompt: String?, eco: Bool) throws -> [RawSegment]
    /// Exact start/end of every spoken word (seconds relative to `audio`).
    func wordTimes(_ audio: [Float]) throws -> [WordTime]
    /// Speech regions in seconds; nil = use the built-in energy detector.
    func speechRegions(_ audio: [Float]) -> [(Double, Double)]?
}

public extension SpeechRecognizer {
    func speechRegions(_ audio: [Float]) -> [(Double, Double)]? { nil }
}

// Whisper tends to "hear" these phrases in silence or noise (artefacts from
// subtitled videos in its training data). Segments consisting only of such a
// phrase are dropped.
private let hallucinations = [
    #"untertitel(ung)? (im auftrag )?(des|der|von) .*"#,
    #"untertitel von .*"#,
    #"copyright .*"#,
    #"vielen dank (fürs|für's|für das|für ihre?) zu(schauen|hören|sehen)"#,
    #"danke fürs zuschauen"#,
    #"amara\.org.*"#,
    #"thanks? (you )?for watching.*"#,
    #"subtitles? by .*"#,
    #"please subscribe.*"#,
    #"\[?musik\]?"#,
    #"\[?music\]?"#,
    #"\*.*\*"#,
    #"\.+"#,
    #"…+"#,
]
private let hallucinationRx = Regex(#"^\s*("# + hallucinations.joined(separator: "|") + #")[\s.!?…]*$"#,
                                    caseInsensitive: true)

private func overlaps(_ start: Double, _ end: Double, _ regions: [(Double, Double)]) -> Bool {
    regions.contains { start < $0.1 && end > $0.0 }
}

private let wordKeyChars = CharacterSet(charactersIn: ".,!?;:…\"'„“”‚‘’()-")

private func wordKey(_ word: Substring) -> String {
    word.lowercased().trimmingCharacters(in: wordKeyChars)
}

/// Remove repetition loops inside a segment.
///
/// Whisper sometimes gets stuck and repeats the same few words over and over
/// ("und dann und dann und dann ..."). A group of 2-8 words repeated 3 times
/// or more in a row (a single word: 4 times) is kept only once.
public func collapseRepeats(_ text: String, maxN: Int = 8) -> String {
    let words = text.split(whereSeparator: { $0.isWhitespace })
    let keys = words.map(wordKey)
    var out: [Substring] = []
    var i = 0
    while i < words.count {
        var bestN = 0, bestK = 1
        for n in 1...maxN {
            if i + 2 * n > words.count { break }
            var k = 1
            while i + (k + 1) * n <= words.count && keys[(i + k * n)..<(i + (k + 1) * n)] == keys[i..<(i + n)] {
                k += 1
            }
            if k >= (n == 1 ? 4 : 3) && k * n > bestK * bestN { bestN = n; bestK = k }
        }
        if bestN > 0 {
            out += words[i..<(i + bestN)]
            i += bestN * bestK
        } else {
            out.append(words[i])
            i += 1
        }
    }
    return out.joined(separator: " ")
}

private func sentenceKey(_ text: String) -> String {
    text.split(whereSeparator: { $0.isWhitespace }).map(wordKey).joined(separator: " ")
}

public func cleanSegments(_ raw: [RawSegment], offset: Double = 0, regions: [(Double, Double)]? = nil) -> [Segment] {
    var out: [Segment] = []
    for seg in raw {
        let text = seg.text.trimmed
        if text.isEmpty { continue }
        // Classic Whisper heuristic: probably no speech and low confidence.
        if seg.noSpeechProb > 0.6 && seg.avgLogprob < -1.0 { continue }
        if hallucinationRx.firstMatch(text) != nil { continue }
        // Endless repetition loops ("ja ja ja ja ja ...")
        let words = text.split(whereSeparator: { $0.isWhitespace })
        if words.count >= 8 {
            let distinct = Set(words.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,!?")) })
            if distinct.count <= 2 { continue }
        }
        if let regions, !overlaps(seg.start, seg.end, regions) { continue }
        let collapsed = collapseRepeats(text)
        // The same sentence again and again (a loop across segments): keep it twice at most.
        let key = sentenceKey(collapsed)
        if out.count >= 2 && out.suffix(2).allSatisfy({ sentenceKey($0.text) == key }) { continue }
        out.append(Segment(start: seg.start + offset, end: seg.end + offset, text: collapsed))
    }
    return out
}

/// Keeps the lecture's context between chunks (port of the Python Transcriber).
public final class Transcriber {
    public let recognizer: SpeechRecognizer
    private var topicPrompt = ""
    private var context = ""
    private let lock = NSLock()

    public init(_ recognizer: SpeechRecognizer) { self.recognizer = recognizer }

    public var description: String { recognizer.description }

    /// Start a new lecture: forget the previous context.
    public func reset(_ prompt: String = "") {
        lock.lock(); defer { lock.unlock() }
        topicPrompt = prompt.trimmed
        context = ""
    }

    private func prompt() -> String? {
        let p = [topicPrompt, context].filter { !$0.isEmpty }.joined(separator: " ").trimmed
        return p.isEmpty ? nil : p
    }

    /// Transcribe one chunk of live audio. Timestamps are absolute (offset added).
    public func transcribeChunk(_ audio: [Float], offset: Double, eco: Bool = false) throws -> [Segment] {
        let regions = recognizer.speechRegions(audio) ?? energySpeechRegions(audio)
        if regions.isEmpty { return [] }
        lock.lock(); let p = prompt(); lock.unlock()
        let result = cleanSegments(try recognizer.transcribe(audio, prompt: p, eco: eco), offset: offset, regions: regions)
        // Keep the tail of what was said as context for the next chunk
        // (continuity, spelling of names and technical terms).
        if !result.isEmpty {
            lock.lock()
            let text = result.map(\.text).joined(separator: " ")
            context = String((context + " " + text).trimmed.suffix(300))
            lock.unlock()
        }
        return result
    }

    public func wordTimes(_ audio: [Float]) throws -> [WordTime] {
        try recognizer.wordTimes(audio)
    }
}
