import Foundation

/// aufnahme.wav -> aufnahme.m4a; the WAV is deleted after a check.
@discardableResult
public func compressSession(_ session: URL, codec: AudioCompressing,
                            shouldStop: @escaping () -> Bool = { false }) throws -> URL? {
    let wav = session.appendingPathComponent("aufnahme.wav")
    let target = session.appendingPathComponent("aufnahme.\(codec.fileExtension)")
    let fm = FileManager.default
    guard fm.exists(wav) else { return nil }
    guard try codec.compress(wav: wav, to: target, shouldStop: shouldStop) else { return nil }
    if abs(codec.duration(of: target) - WAV.duration(wav)) > 1.5 {  // something went wrong: keep the WAV
        try? fm.removeItem(at: target)
        throw VorlesungError.conflict("Komprimierte Datei unvollständig")
    }
    try fm.removeItem(at: wav)
    return target
}

/// Background worker that compresses finished recordings, one at a time.
///
/// It never runs while a lecture is being recorded or transcribed (no
/// competition with the speech model) and skips recordings that were
/// played in the app a moment ago.
final class Compressor {
    private weak var engine: Engine?
    private let codec: AudioCompressing
    private let wake = Flag()
    private var started = false
    private(set) var done = 0

    init(engine: Engine, codec: AudioCompressing) {
        self.engine = engine
        self.codec = codec
    }

    func start() {
        if !started {
            started = true
            spawn("compress") { [self] in run() }
        }
        kick()
    }

    func kick() { wake.set() }

    private func candidates(_ engine: Engine) -> [URL] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: engine.outputDir, includingPropertiesForKeys: nil)) ?? []
        return dirs.sorted { $0.lastPathComponent < $1.lastPathComponent }.filter {
            fm.exists($0.appendingPathComponent("aufnahme.wav")) && fm.exists($0.appendingPathComponent("info.json"))
        }
    }

    private func run() {
        while true {
            wake.wait(600)
            wake.clear()
            Thread.sleep(forTimeInterval: 3)  // let the app settle after a recording
            guard let engine else { return }
            for session in candidates(engine) {
                if engine.busy { break }  // try again after the recording
                let id = session.lastPathComponent
                if engine.audioRecentlyPlayed(id) { continue }
                do {
                    if try compressSession(session, codec: codec, shouldStop: { [weak engine] in engine?.busy ?? true }) != nil {
                        done += 1
                        engine.emit("log", ["text": "Audio komprimiert: \(id)"])
                    }
                } catch {  // keep the WAV, try others
                    engine.emit("log", ["text": "Komprimieren fehlgeschlagen (\(id)): \(error.localizedDescription)"])
                }
            }
        }
    }
}
