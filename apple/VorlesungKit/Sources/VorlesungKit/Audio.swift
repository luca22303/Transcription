import Foundation

/// A live audio input (microphone, loopback device, or a test file).
///
/// Delivers mono Float blocks at `sampleRate`. After `stop()`, `nextBlock()`
/// returns the audio still buffered and then nil.
public protocol AudioSource: AnyObject {
    var name: String { get }
    /// Number of detected dropouts (audio lost because the system was too busy).
    var dropouts: Int { get }
    /// Opens the device. Throws (with a message for the user) if that's not possible.
    func start() throws
    func stop()
    func nextBlock() -> [Float]?
}

/// What the engine needs from the platform's audio stack.
public protocol AudioBackend: AnyObject {
    /// Input devices for the UI: [{"id", "name", "default"}].
    func inputDevices() throws -> [JSONObject]
    func makeMicrophone(device: String?) throws -> AudioSource
    /// Any audio/video file -> 16 kHz mono.
    func decode(_ url: URL) throws -> [Float]
    /// Only [start, end] seconds. Returns the audio and its actual start time.
    func decodeRange(_ url: URL, start: Double, end: Double) throws -> ([Float], Double)
    /// WAV -> compressed file (nil if the platform can't do that).
    var compressor: AudioCompressing? { get }
}

public protocol AudioCompressing: AnyObject {
    /// File extension of the compressed recording ("m4a").
    var fileExtension: String { get }
    /// Encode `wav` to `target`. Returns false if stopped early (partial file removed).
    func compress(wav: URL, to target: URL, shouldStop: @escaping () -> Bool) throws -> Bool
    func duration(of url: URL) -> Double
}

/// Plays back a buffer of samples as if it were a microphone (tests, dev server).
/// Like the Python FileSource: after a pause it continues where it stopped.
public final class SampleSource: AudioSource {
    public let name: String
    public private(set) var dropouts = 0
    private let samples: [Float]
    private let speed: Double
    private let blockSize = sampleRate / 10
    private var position = 0
    private let lock = NSLock()
    private var running = false

    /// `speed`: 1 = real time, 0 = as fast as possible.
    public init(samples: [Float], name: String = "Testdatei", speed: Double = 1) {
        self.samples = samples
        self.name = name
        self.speed = speed
    }

    public func start() throws {
        lock.lock(); running = true; lock.unlock()
    }

    public func stop() {
        lock.lock(); running = false; lock.unlock()
    }

    public func nextBlock() -> [Float]? {
        lock.lock()
        guard running, position < samples.count else { lock.unlock(); return nil }
        let end = min(position + blockSize, samples.count)
        let block = Array(samples[position..<end])
        position = end
        lock.unlock()
        if speed > 0 { Thread.sleep(forTimeInterval: Double(block.count) / Double(sampleRate) / speed) }
        return block
    }
}

/// Backend without microphone that only reads WAV files (Linux, tests).
public final class WavOnlyAudioBackend: AudioBackend {
    public init() {}

    public func inputDevices() throws -> [JSONObject] { [] }

    public func makeMicrophone(device: String?) throws -> AudioSource {
        throw VorlesungError.conflict("Kein Mikrofon verfügbar.")
    }

    public func decode(_ url: URL) throws -> [Float] {
        try WAV.read(url).samples
    }

    public func decodeRange(_ url: URL, start: Double, end: Double) throws -> ([Float], Double) {
        let audio = try WAV.read(url).samples
        let a = min(audio.count, max(0, Int((start * Double(sampleRate)).rounded())))
        let b = min(audio.count, max(a, Int((end * Double(sampleRate)).rounded())))
        return (Array(audio[a..<b]), Double(a) / Double(sampleRate))
    }

    public var compressor: AudioCompressing? { nil }
}

// MARK: - WAV

public enum WAV {
    /// Reads 16-bit PCM (and 32-bit float) WAV files, mixed down to mono and
    /// resampled to `sampleRate` if needed.
    public static func read(_ url: URL) throws -> (samples: [Float], rate: Int) {
        let data = try Data(contentsOf: url)
        func u32(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 | Int(data[o + 2]) << 16 | Int(data[o + 3]) << 24 }
        func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
        let bad = VorlesungError.conflict("Keine gültige WAV-Datei: \(url.lastPathComponent)")
        guard data.count >= 12, String(decoding: data[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: data[8..<12], as: UTF8.self) == "WAVE" else { throw bad }
        var pos = 12
        var format = 1, channels = 1, rate = sampleRate, bits = 16
        var dataRange: Range<Int>?
        while pos + 8 <= data.count {
            let id = String(decoding: data[pos..<pos + 4], as: UTF8.self)
            var size = u32(pos + 4)
            let body = pos + 8
            if id == "data", size == 0 || body + size > data.count { size = data.count - body }  // header not finalized
            if id == "fmt " {
                format = u16(body); channels = max(1, u16(body + 2)); rate = u32(body + 4); bits = u16(body + 14)
                if format == 0xFFFE, size >= 26 { format = u16(body + 24) }  // WAVE_FORMAT_EXTENSIBLE
            } else if id == "data" {
                dataRange = body..<min(data.count, body + size)
                break
            }
            pos = body + size + (size & 1)
        }
        guard let range = dataRange else { throw bad }
        var mono: [Float]
        if format == 1 && bits == 16 {
            let frames = range.count / (2 * channels)
            mono = [Float](repeating: 0, count: frames)
            data.withUnsafeBytes { raw in
                let base = raw.baseAddress!.advanced(by: range.lowerBound)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        let p = base.advanced(by: (f * channels + c) * 2)
                        let v = Int16(bitPattern: UInt16(p.load(as: UInt8.self)) | UInt16(p.advanced(by: 1).load(as: UInt8.self)) << 8)
                        sum += Float(v) / 32768
                    }
                    mono[f] = sum / Float(channels)
                }
            }
        } else if format == 3 && bits == 32 {
            let frames = range.count / (4 * channels)
            mono = [Float](repeating: 0, count: frames)
            data.withUnsafeBytes { raw in
                let base = raw.baseAddress!.advanced(by: range.lowerBound)
                for f in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += base.loadUnaligned(fromByteOffset: (f * channels + c) * 4, as: Float.self)
                    }
                    mono[f] = sum / Float(channels)
                }
            }
        } else {
            throw VorlesungError.conflict("Nur 16-Bit-WAV wird unterstützt: \(url.lastPathComponent)")
        }
        if rate != sampleRate && rate > 0 { mono = resample(mono, from: rate, to: sampleRate) }
        return (mono, sampleRate)
    }

    /// Duration in seconds from the header (fast, without reading the samples).
    public static func duration(_ url: URL) -> Double {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? handle.close() }
        let head = handle.readData(ofLength: 4096)
        guard head.count >= 44 else { return 0 }
        func u32(_ o: Int) -> Int { Int(head[o]) | Int(head[o + 1]) << 8 | Int(head[o + 2]) << 16 | Int(head[o + 3]) << 24 }
        var pos = 12, bytesPerSecond = 0
        while pos + 8 <= head.count {
            let id = String(decoding: head[pos..<pos + 4], as: UTF8.self)
            let size = u32(pos + 4)
            if id == "fmt " { bytesPerSecond = u32(pos + 16) }
            if id == "data" {
                let fileSize = FileManager.default.fileSize(url)
                let dataSize = (size == 0 || pos + 8 + size > fileSize) ? fileSize - pos - 8 : size
                return bytesPerSecond > 0 ? Double(dataSize) / Double(bytesPerSecond) : 0
            }
            pos += 8 + size + (size & 1)
        }
        return 0
    }

    /// Linear interpolation (good enough for speech recognition input).
    public static func resample(_ x: [Float], from: Int, to: Int) -> [Float] {
        guard from != to, !x.isEmpty else { return x }
        let n = Int(Double(x.count) * Double(to) / Double(from))
        var out = [Float](repeating: 0, count: n)
        let step = Double(from) / Double(to)
        for i in 0..<n {
            let t = Double(i) * step
            let k = Int(t)
            let frac = Float(t - Double(k))
            let a = x[min(k, x.count - 1)], b = x[min(k + 1, x.count - 1)]
            out[i] = a + (b - a) * frac
        }
        return out
    }

    static func header(dataBytes: Int, rate: Int = sampleRate) -> Data {
        var d = Data()
        func put32(_ v: Int) { var x = UInt32(truncatingIfNeeded: v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func put16(_ v: Int) { var x = UInt16(truncatingIfNeeded: v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); put32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); put32(16); put16(1); put16(1); put32(rate); put32(rate * 2); put16(2); put16(16)
        d.append(contentsOf: Array("data".utf8)); put32(dataBytes)
        return d
    }

    static func pcm16(_ samples: [Float]) -> Data {
        var out = Data(count: samples.count * 2)
        out.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for (i, s) in samples.enumerated() {
                let clipped = max(-1, min(1, s))
                p[i] = Int16(clipped * 32767).littleEndian
            }
        }
        return out
    }

    /// Writes a complete WAV file (tests, dev server).
    public static func write(_ samples: [Float], to url: URL) throws {
        let pcm = pcm16(samples)
        try (header(dataBytes: pcm.count) + pcm).write(to: url)
    }
}

/// Saves the raw audio (16 kHz mono, 16 bit) as a backup and for playback.
///
/// The WAV header is updated with every write, so the file stays readable
/// even if the app is killed.
public final class WavRecorder {
    public let url: URL
    private var handle: FileHandle?
    private var dataBytes = 0

    public init(url: URL) throws {
        self.url = url
        guard FileManager.default.createFile(atPath: url.path, contents: WAV.header(dataBytes: 0)) else {
            throw VorlesungError.conflict("Audiodatei konnte nicht angelegt werden.")
        }
        handle = try FileHandle(forWritingTo: url)
    }

    public func write(_ block: [Float]) {
        guard let handle, !block.isEmpty else { return }
        let pcm = WAV.pcm16(block)
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: pcm)
            dataBytes += pcm.count
            var riff = UInt32(truncatingIfNeeded: 36 + dataBytes).littleEndian
            var size = UInt32(truncatingIfNeeded: dataBytes).littleEndian
            try handle.seek(toOffset: 4)
            try handle.write(contentsOf: Data(bytes: &riff, count: 4))
            try handle.seek(toOffset: 40)
            try handle.write(contentsOf: Data(bytes: &size, count: 4))
        } catch {
            // Disk full etc.: keep recording the transcript.
        }
    }

    public func close() {
        try? handle?.close()
        handle = nil
    }
}
