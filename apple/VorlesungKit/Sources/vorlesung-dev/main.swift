import Foundation
import VorlesungKit

// Development server: the complete app backend with a fake speech recognizer.
// Lets you test the UI (and the HTTP API) on any machine, without a model.
//
//   swift run vorlesung-dev --ui ../../lecture_transcriber/ui.html \
//       --output /tmp/vorlesungen --input-file test.wav --speed 4

final class FakeRecognizer: SpeechRecognizer {
    var description: String { "Test-Erkennung (ohne Modell)" }
    private var n = 0

    func transcribe(_ audio: [Float], prompt: String?, eco: Bool) throws -> [RawSegment] {
        n += 1
        let seconds = Double(audio.count) / Double(sampleRate)
        let half = seconds / 2
        return [
            RawSegment(start: 0, end: half, text: " Abschnitt \(n): Nach Paragraf 823 Absatz 1 BGB haftet, wer vorsätzlich handelt."),
            RawSegment(start: half, end: seconds, text: " Der Anspruch ergibt sich aus 280 Absatz 1."),
        ]
    }

    func wordTimes(_ audio: [Float]) throws -> [WordTime] {
        let words = "Nach Paragraf 823 Absatz 1 BGB haftet wer vorsätzlich handelt".split(separator: " ")
        let step = Double(audio.count) / Double(sampleRate) / Double(words.count)
        return words.enumerated().map { WordTime(word: " " + $1, start: Double($0) * step, end: Double($0 + 1) * step) }
    }
}

var args = CommandLine.arguments.dropFirst().makeIterator()
var ui = "../../lecture_transcriber/ui.html"
var output = FileManager.default.temporaryDirectory.appendingPathComponent("vorlesungen").path
var inputFile: String?
var speed = 1.0
var port: UInt16 = 8765
var platform = "web"
while let arg = args.next() {
    switch arg {
    case "--ui": ui = args.next() ?? ui
    case "--output": output = args.next() ?? output
    case "--input-file": inputFile = args.next()
    case "--speed": speed = Double(args.next() ?? "") ?? speed
    case "--port": port = UInt16(args.next() ?? "") ?? port
    case "--platform": platform = args.next() ?? platform
    default: print("Unbekannte Option: \(arg)"); exit(2)
    }
}

let engine = try Engine(outputDir: URL(fileURLWithPath: output), audio: WavOnlyAudioBackend())
engine.loadModelAsync { status in
    for p in [25, 50, 75, 100] {
        status("Lade Sprachmodell… \(p) %")
        Thread.sleep(forTimeInterval: 0.3)
    }
    return FakeRecognizer()
}
let samples = try inputFile.map { try WAV.read(URL(fileURLWithPath: $0)).samples }
let server = try AppServer(engine: engine, port: port, platform: platform,
                           uiHTML: { (try? Data(contentsOf: URL(fileURLWithPath: ui))) ?? Data("ui.html fehlt".utf8) },
                           testInput: samples, testSpeed: speed)
server.start()
print("Vorlesung (dev) läuft auf \(server.url)")
fflush(stdout)
while true { Thread.sleep(forTimeInterval: 3600) }
