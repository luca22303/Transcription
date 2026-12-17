import CoreML
import Foundation
import VorlesungKit
import WhisperKit

/// Speech recognition with WhisperKit (Whisper large-v3-turbo as CoreML model,
/// runs on the Neural Engine). Same model weights as the Python app.
final class WhisperRecognizer: SpeechRecognizer {
    private let pipe: WhisperKit
    private let variant: String
    /// WhisperKit is async and must not run two transcriptions at once on the
    /// same pipeline; the engine calls from background threads.
    private let lock = NSLock()

    var description: String {
        let name = variant.contains("626MB") ? "large-v3-turbo (komprimiert)"
            : variant.contains("large-v3") ? "large-v3-turbo" : variant
        return "\(name) · lokal auf dem Gerät"
    }

    private init(pipe: WhisperKit, variant: String) {
        self.pipe = pipe
        self.variant = variant
    }

    // MARK: model choice and loading

    static let repo = "argmaxinc/whisperkit-coreml"

    /// Best model the device can run: full turbo on Macs with ≥ 16 GB and M2 or
    /// newer, the compressed turbo (626 MB, same quality in practice) otherwise.
    static func chooseVariant() -> String {
        let support = WhisperKit.recommendedModels()
        func supported(_ v: String) -> Bool { support.supported.contains { $0.hasSuffix(v) } }
        #if os(macOS)
        let big = ProcessInfo.processInfo.physicalMemory >= 16 << 30
        if big && supported("large-v3-v20240930_turbo") { return "large-v3-v20240930_turbo" }
        #endif
        if supported("large-v3-v20240930_626MB") { return "large-v3-v20240930_626MB" }
        return support.default.replacingOccurrences(of: "openai_whisper-", with: "")
    }

    static func localFolder(variant: String, modelsDir: URL) -> URL {
        modelsDir.appendingPathComponent("models/\(repo)/openai_whisper-\(variant)")
    }

    static func isComplete(_ folder: URL) -> Bool {
        ["AudioEncoder.mlmodelc", "TextDecoder.mlmodelc", "MelSpectrogram.mlmodelc"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }

    /// Downloads the model once (into `modelsDir`), then loads it. Called on a
    /// background thread by the engine; `status` updates the UI.
    static func load(modelsDir: URL, status: @escaping (String) -> Void) throws -> WhisperRecognizer {
        let variant = chooseVariant()
        var folder = localFolder(variant: variant, modelsDir: modelsDir)
        if !isComplete(folder) {
            status("Lade Sprachmodell herunter… (einmalig)")
            folder = try blocking {
                try await WhisperKit.download(variant: variant, downloadBase: modelsDir, from: repo) { progress in
                    let pct = Int(progress.fractionCompleted * 100)
                    status("Lade Sprachmodell herunter… \(pct) % (einmalig)")
                }
            }
            excludeFromBackup(modelsDir)
        }
        status("Bereite Spracherkennung vor… (beim ersten Start einige Minuten)")
        #if os(iOS)
        let prewarm = true  // specialize one model at a time: lower peak memory
        // The GPU may not be used in the background (screen locked during a
        // lecture), so the spectrogram runs on the CPU; the rest uses the Neural Engine.
        let compute = ModelComputeOptions(melCompute: .cpuOnly, audioEncoderCompute: .cpuAndNeuralEngine,
                                          textDecoderCompute: .cpuAndNeuralEngine)
        #else
        let compute = ModelComputeOptions()
        let prewarm = false
        #endif
        let config = WhisperKitConfig(model: variant, downloadBase: modelsDir, modelRepo: repo,
                                      modelFolder: folder.path, tokenizerFolder: modelsDir,
                                      computeOptions: compute, verbose: false, logLevel: .error,
                                      prewarm: prewarm, load: true, download: false)
        let pipe = try blocking { try await WhisperKit(config) }
        excludeFromBackup(modelsDir)
        return WhisperRecognizer(pipe: pipe, variant: variant)
    }

    // MARK: SpeechRecognizer

    private func options(prompt: String?, eco: Bool, words: Bool) -> DecodingOptions {
        var promptTokens: [Int]?
        if let prompt, !prompt.isEmpty, let tokenizer = pipe.tokenizer {
            let tokens = tokenizer.encode(text: " " + prompt.trimmingCharacters(in: .whitespaces))
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
            promptTokens = Array(tokens.suffix(200))
        }
        return DecodingOptions(
            verbose: false, task: .transcribe, language: "de",
            temperature: 0,
            temperatureIncrementOnFallback: eco ? 0.5 : 0.2,
            temperatureFallbackCount: eco ? 1 : 5,
            usePrefillPrompt: true, detectLanguage: false,
            skipSpecialTokens: true, withoutTimestamps: false, wordTimestamps: words,
            promptTokens: promptTokens,
            compressionRatioThreshold: 2.4, logProbThreshold: -1.0, noSpeechThreshold: 0.6)
    }

    private func run(_ audio: [Float], _ options: DecodingOptions) throws -> [TranscriptionSegment] {
        lock.lock(); defer { lock.unlock() }
        let pipe = self.pipe
        let results = try blocking { try await pipe.transcribe(audioArray: audio, decodeOptions: options) }
        return results.flatMap(\.segments)
    }

    func transcribe(_ audio: [Float], prompt: String?, eco: Bool) throws -> [RawSegment] {
        try run(audio, options(prompt: prompt, eco: eco, words: false)).map {
            RawSegment(start: Double($0.start), end: Double($0.end), text: Self.stripTokens($0.text),
                       noSpeechProb: Double($0.noSpeechProb), avgLogprob: Double($0.avgLogprob))
        }
    }

    func wordTimes(_ audio: [Float]) throws -> [WordTime] {
        try run(audio, options(prompt: nil, eco: false, words: true)).flatMap { seg in
            (seg.words ?? []).map { WordTime(word: Self.stripTokens($0.word), start: Double($0.start), end: Double($0.end)) }
        }
    }

    /// Removes leftover special tokens like <|de|> or <|0.00|>.
    static func stripTokens(_ text: String) -> String {
        text.replacingOccurrences(of: #"<\|[^|]*\|>"#, with: "", options: .regularExpression)
    }
}

/// Models are large and can be downloaded again, so they must not end up in
/// iCloud backups (App Store guideline 2.23 / data storage rules).
func excludeFromBackup(_ url: URL) {
    var url = url
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? url.setResourceValues(values)
}

/// Runs async code from a background thread and waits for the result. Used
/// because the engine's jobs are plain threads.
func blocking<T>(_ operation: @escaping () async throws -> T) throws -> T {
    let box = ResultBox<T>()
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        do { box.result = .success(try await operation()) } catch { box.result = .failure(error) }
        done.signal()
    }
    done.wait()
    return try box.result!.get()
}

private final class ResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}
