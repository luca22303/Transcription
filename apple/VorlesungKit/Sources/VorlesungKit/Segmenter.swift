import Foundation

// Splits a continuous audio stream into chunks at natural speech pauses
// (port of segmenter.py).
//
// Whisper works on windows of up to 30 s. To keep latency low and avoid
// cutting words in half, the stream is cut at short pauses once a chunk has
// reached `minSeconds`, and at the quietest spot once it reaches `maxSeconds`.

let frameLength = sampleRate * 30 / 1000  // 30 ms analysis frames
let silenceRMS = 0.003  // below this a frame is practically silent (about -50 dBFS)

public struct Chunk {
    public var audio: [Float]
    public var start: Double  // seconds since recording start
    public var hasSpeech: Bool

    public var end: Double { start + Double(audio.count) / Double(sampleRate) }
}

/// RMS of consecutive 30 ms frames.
func frameRMS(_ audio: ArraySlice<Float>) -> [Double] {
    let n = audio.count / frameLength
    var out = [Double](repeating: 0, count: n)
    var i = audio.startIndex
    for f in 0..<n {
        var sum = 0.0
        for k in i..<(i + frameLength) {
            let x = Double(audio[k])
            sum += x * x
        }
        out[f] = (sum / Double(frameLength) + 1e-12).squareRoot()
        i += frameLength
    }
    return out
}

func frameRMS(_ audio: [Float]) -> [Double] { frameRMS(audio[...]) }

/// numpy.percentile with linear interpolation.
func percentile(_ values: [Double], _ q: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let pos = q / 100 * Double(sorted.count - 1)
    let lo = Int(pos.rounded(.down)), hi = min(lo + 1, sorted.count - 1)
    return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - Double(lo))
}

public struct ChunkSettings {
    public var minSeconds: Double
    public var maxSeconds: Double

    /// Live: text after ~6-25 s.
    public static let live = ChunkSettings(minSeconds: 6, maxSeconds: 25)
    /// Power saving: ~20-30 s (Whisper always computes a full 30 s window, so
    /// long chunks need far less computation per minute of audio).
    public static let eco = ChunkSettings(minSeconds: 20, maxSeconds: 28)
}

public final class Segmenter {
    let minSamples: Int
    let maxSamples: Int
    let silenceFrames: Int
    private var buf: [Float] = []
    private var offset = 0  // absolute sample index of buf[0]
    // Rolling history of frame energies (~60 s) to estimate the noise floor.
    private var history: [Double] = []
    private let historyLength = 2000

    public init(minSeconds: Double = 6, maxSeconds: Double = 25, silenceSeconds: Double = 0.5) {
        minSamples = Int(minSeconds * Double(sampleRate))
        maxSamples = Int(maxSeconds * Double(sampleRate))
        silenceFrames = max(1, Int(silenceSeconds * Double(sampleRate) / Double(frameLength)))
    }

    public convenience init(_ settings: ChunkSettings) {
        self.init(minSeconds: settings.minSeconds, maxSeconds: settings.maxSeconds)
    }

    private func threshold() -> Double {
        if history.count < 50 { return 0.01 }
        let noiseFloor = percentile(history, 15)
        let speechLevel = percentile(history, 90)
        // Pause = clearly closer to the noise floor than to typical speech.
        return max(noiseFloor + 0.25 * (speechLevel - noiseFloor), 0.002)
    }

    public func push(_ block: [Float]) -> [Chunk] {
        history.append(contentsOf: frameRMS(block))
        if history.count > historyLength { history.removeFirst(history.count - historyLength) }
        buf.append(contentsOf: block)
        var chunks: [Chunk] = []
        while let cut = findCut() {
            chunks.append(emit(cut))
        }
        return chunks
    }

    public func flush() -> [Chunk] {
        if buf.count < sampleRate / 2 { return [] }
        return [emit(buf.count)]
    }

    private func findCut() -> Int? {
        if buf.count < minSamples { return nil }
        let rms = frameRMS(buf)
        let thr = threshold()
        let first = minSamples / frameLength
        let last = min(rms.count, maxSamples / frameLength)

        // Latest sufficiently long pause after minSeconds -> cut in its middle.
        var run = 0
        var best: Int?
        if first < last {
            for i in first..<last {
                run = rms[i] < thr ? run + 1 : 0
                if run >= silenceFrames { best = i - run / 2 }
            }
        }
        if let best, buf.count < maxSamples {
            return best * frameLength
        }
        if buf.count >= maxSamples {
            if let best { return best * frameLength }
            // No real pause: cut at the quietest 300 ms in the second half.
            let win = max(1, Int(0.3 * Double(sampleRate) / Double(frameLength)))
            let lo = max(first, rms.count / 2)
            let hi = last
            if hi - lo <= win { return maxSamples }
            var sum = rms[lo..<(lo + win)].reduce(0, +)
            var bestSum = sum, bestK = 0
            var k = 1
            while lo + k + win <= hi {
                sum += rms[lo + k + win - 1] - rms[lo + k - 1]
                if sum < bestSum - 1e-15 { bestSum = sum; bestK = k }
                k += 1
            }
            return (lo + bestK + win / 2) * frameLength
        }
        return nil
    }

    private func emit(_ cut: Int) -> Chunk {
        let audio = Array(buf[0..<cut])
        let rms = frameRMS(audio)
        // Only skip chunks that are practically silent. Whether there is speech
        // is decided later by the recognizer's VAD.
        let hasSpeech = !rms.isEmpty && rms.filter { $0 > silenceRMS }.count >= 5
        let chunk = Chunk(audio: audio, start: Double(offset) / Double(sampleRate), hasSpeech: hasSpeech)
        buf.removeFirst(cut)
        offset += cut
        return chunk
    }
}

/// Split a whole recording at pauses (long chunks: no latency needed).
public func chunksOfFile(_ audio: [Float]) -> [Chunk] {
    let seg = Segmenter(.eco)
    var out: [Chunk] = []
    var i = 0
    while i < audio.count {
        out += seg.push(Array(audio[i..<min(i + sampleRate, audio.count)]))
        i += sampleRate
    }
    return out + seg.flush()
}

/// Simple energy-based voice activity detection: speech regions in seconds.
///
/// Used to drop segments Whisper invents during pauses. It is deliberately
/// permissive (quiet speech must never be lost); Whisper's own no-speech
/// probability filters the rest.
public func energySpeechRegions(_ audio: [Float], padSeconds: Double = 0.3,
                                minSilenceSeconds: Double = 0.5) -> [(Double, Double)] {
    let rms = frameRMS(audio)
    guard !rms.isEmpty else { return [] }
    let floor = percentile(rms, 10)
    let thr = max(silenceRMS * 1.5, floor * 2.5)
    let frameSeconds = Double(frameLength) / Double(sampleRate)
    var regions: [(Double, Double)] = []
    var startFrame: Int?
    var quietRun = 0
    let maxQuiet = max(1, Int(minSilenceSeconds / frameSeconds))
    for (i, v) in rms.enumerated() {
        if v >= thr {
            if startFrame == nil { startFrame = i }
            quietRun = 0
        } else if let s = startFrame {
            quietRun += 1
            if quietRun >= maxQuiet {
                regions.append((Double(s) * frameSeconds, Double(i - quietRun + 1) * frameSeconds))
                startFrame = nil
                quietRun = 0
            }
        }
    }
    if let s = startFrame {
        regions.append((Double(s) * frameSeconds, Double(rms.count - quietRun) * frameSeconds))
    }
    // A single loud click is not speech: require 150 ms per region.
    let total = Double(audio.count) / Double(sampleRate)
    return regions
        .filter { $0.1 - $0.0 >= 0.15 }
        .map { (max(0, $0.0 - padSeconds), min(total, $0.1 + padSeconds)) }
}
