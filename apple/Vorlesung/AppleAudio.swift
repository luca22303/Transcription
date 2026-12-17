import AudioToolbox
import AVFoundation
import Foundation
import VorlesungKit
#if os(macOS)
import CoreAudio
#endif

// Audio on macOS and iPadOS: microphone via AVAudioEngine, reading any
// audio/video file via AVAssetReader, compression to AAC (m4a) via AVAssetWriter.

final class AppleAudioBackend: AudioBackend {
    let compressor: AudioCompressing? = AACCompressor()

    // MARK: devices

    func inputDevices() throws -> [JSONObject] {
        #if os(macOS)
        return MacAudioDevices.inputs().map { ["id": String($0.id), "name": $0.name, "default": $0.isDefault] }
        #else
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        let inputs = session.availableInputs ?? []
        let current = session.currentRoute.inputs.first?.uid
        return inputs.map {
            ["id": $0.uid, "name": $0.portName,
             "default": current.map { c in c == $0.uid } ?? ($0.portType == .builtInMic)]
        }
        #endif
    }

    func makeMicrophone(device: String?) throws -> AudioSource {
        MicrophoneSource(device: device)
    }

    // MARK: files

    func decode(_ url: URL) throws -> [Float] {
        try readPCM(url, range: nil)
    }

    func decodeRange(_ url: URL, start: Double, end: Double) throws -> ([Float], Double) {
        let s = max(0, start)
        let range = CMTimeRange(start: CMTime(seconds: s, preferredTimescale: 48000),
                                duration: CMTime(seconds: max(0, end - s), preferredTimescale: 48000))
        return (try readPCM(url, range: range), s)
    }

    /// Any audio or video file -> 16 kHz mono Float (resampling and downmix by AVFoundation).
    private func readPCM(_ url: URL, range: CMTimeRange?) throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try blocking { try await asset.loadTracks(withMediaType: .audio) }
        guard let track = tracks.first else {
            throw VorlesungError.badRequest("Die Datei enthält keine Tonspur.")
        }
        let reader = try AVAssetReader(asset: asset)
        if let range { reader.timeRange = range }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw VorlesungError.badRequest("Datei kann nicht gelesen werden: \(reader.error?.localizedDescription ?? url.lastPathComponent)")
        }
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var chunk = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            chunk.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
            }
            samples.append(contentsOf: chunk)
        }
        if reader.status == .failed {
            throw VorlesungError.badRequest("Datei kann nicht gelesen werden: \(reader.error?.localizedDescription ?? "")")
        }
        return samples
    }
}

// MARK: - microphone

/// Live input as 16 kHz mono blocks. Survives device changes (headset plugged
/// in, AirPods) and interruptions (phone call on the iPad) by restarting itself.
final class MicrophoneSource: AudioSource {
    private(set) var name = "Mikrofon"
    private(set) var dropouts = 0
    private let device: String?
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private let queue = BlockingQueue<[Float]>()
    private let lock = NSLock()
    private var running = false
    private var lastSampleTime: AVAudioFramePosition = -1
    private var observers: [NSObjectProtocol] = []
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate),
                                       channels: 1, interleaved: false)!

    init(device: String?) {
        self.device = device
    }

    deinit { stop() }

    func start() throws {
        try Self.ensurePermission()
        lock.lock(); defer { lock.unlock() }
        guard !running else { return }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        if let device, let port = session.availableInputs?.first(where: { $0.uid == device }) {
            try? session.setPreferredInput(port)
        }
        try session.setActive(true)
        name = session.currentRoute.inputs.first?.portName ?? "Mikrofon"
        #endif
        try startEngine()
        running = true
        observe()
    }

    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        stopEngine()
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        lock.unlock()
        if wasRunning {
            queue.close()
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
    }

    func nextBlock() -> [Float]? {
        // Blocks until audio arrives; after stop() the rest of the buffer, then nil.
        queue.get()
    }

    // MARK: engine

    /// Caller holds `lock`.
    private func startEngine() throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        #if os(macOS)
        if let device, var deviceID = AudioDeviceID(device), let unit = input.audioUnit {
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr {
                throw VorlesungError.conflict("Das gewählte Mikrofon ist nicht verfügbar.")
            }
        }
        name = device.flatMap { d in MacAudioDevices.inputs().first { String($0.id) == d }?.name }
            ?? MacAudioDevices.inputs().first(where: \.isDefault)?.name ?? "Mikrofon"
        #endif
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw VorlesungError.conflict("Kein Mikrofon gefunden.")
        }
        guard let converter = AVAudioConverter(from: format, to: target) else {
            throw VorlesungError.conflict("Audioformat des Mikrofons wird nicht unterstützt.")
        }
        converter.downmix = true
        self.converter = converter
        lastSampleTime = -1
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, time in
            self?.receive(buffer, time)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw VorlesungError.conflict("Mikrofon kann nicht geöffnet werden: \(error.localizedDescription)")
        }
        self.engine = engine
    }

    /// Caller holds `lock`.
    private func stopEngine() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        converter = nil
    }

    private func receive(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        // A gap in the sample clock means audio was lost (system too busy).
        if time.isSampleTimeValid {
            if lastSampleTime >= 0, time.sampleTime - lastSampleTime > AVAudioFramePosition(buffer.frameLength) + 64 {
                dropouts += 1
            }
            lastSampleTime = time.sampleTime
        }
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        let input = OneShotInput(buffer)
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in input.next(status) }
        guard error == nil, out.frameLength > 0, let data = out.floatChannelData else { return }
        queue.put(Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength))))
    }

    /// Device changed or interruption ended: rebuild the engine with the new format.
    private func restart() {
        lock.lock(); defer { lock.unlock() }
        guard running else { return }
        stopEngine()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        if (try? startEngine()) == nil {
            // Try again shortly (e.g. the new device is not ready yet).
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in self?.restart() }
        }
    }

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) {
            [weak self] note in
            guard let self, (note.object as? AVAudioEngine) === self.engine else { return }
            DispatchQueue.global().async { self.restart() }
        })
        #if os(iOS)
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) {
            [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            DispatchQueue.global().async { self?.restart() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) {
            [weak self] _ in
            DispatchQueue.global().async { self?.restart() }
        })
        #endif
    }

    // MARK: permission

    static func ensurePermission() throws {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return
        case .denied:
            throw VorlesungError.conflict(Self.deniedMessage)
        default:
            let granted = (try? blocking { await AVAudioApplication.requestRecordPermission() }) ?? false
            if !granted { throw VorlesungError.conflict(Self.deniedMessage) }
        }
    }

    static var deniedMessage: String {
        #if os(macOS)
        "Kein Zugriff auf das Mikrofon. Erlauben unter: Systemeinstellungen › Datenschutz & Sicherheit › Mikrofon › Vorlesung."
        #else
        "Kein Zugriff auf das Mikrofon. Erlauben unter: Einstellungen › Apps › Vorlesung › Mikrofon."
        #endif
    }
}

/// Hands one buffer to AVAudioConverter, then reports "no more data for now".
private final class OneShotInput: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let b = buffer else { status.pointee = .noDataNow; return nil }
        buffer = nil
        status.pointee = .haveData
        return b
    }
}

#if os(macOS)
/// Input devices via CoreAudio (AVAudioEngine has no device list on macOS).
enum MacAudioDevices {
    struct Device { let id: AudioDeviceID; let name: String; let isDefault: Bool }

    static func inputs() -> [Device] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        let def = defaultInput()
        return ids.filter(hasInput).map { Device(id: $0, name: deviceName($0), isDefault: $0 == def) }
    }

    static func defaultInput() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return id
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private static func deviceName(_ id: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &name) == noErr, let name else {
            return "Gerät \(id)"
        }
        return name.takeRetainedValue() as String
    }
}
#endif

// MARK: - compression

/// WAV -> AAC in an .m4a container (32 kbit/s mono: ~14 MB per hour, like the Python app).
final class AACCompressor: AudioCompressing {
    let fileExtension = "m4a"

    func compress(wav: URL, to target: URL, shouldStop: @escaping () -> Bool) throws -> Bool {
        try? FileManager.default.removeItem(at: target)
        let asset = AVURLAsset(url: wav)
        let tracks = try blocking { try await asset.loadTracks(withMediaType: .audio) }
        guard let track = tracks.first else { throw VorlesungError.badRequest("Keine Tonspur in \(wav.lastPathComponent)") }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)

        let writer = try AVAssetWriter(outputURL: target, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32000,
        ])
        input.expectsMediaDataInRealTime = false
        writer.add(input)

        guard reader.startReading(), writer.startWriting() else {
            throw VorlesungError.conflict("Komprimieren fehlgeschlagen: \((reader.error ?? writer.error)?.localizedDescription ?? "")")
        }
        writer.startSession(atSourceTime: .zero)

        func abort() -> Bool {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: target)
            return false
        }

        while true {
            if shouldStop() { return abort() }
            if !input.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }
            guard let buffer = output.copyNextSampleBuffer() else { break }
            if !input.append(buffer) { break }
        }
        if reader.status == .failed || writer.status == .failed {
            let message = (reader.error ?? writer.error)?.localizedDescription ?? ""
            _ = abort()
            throw VorlesungError.conflict("Komprimieren fehlgeschlagen: \(message)")
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        if writer.status != .completed {
            try? FileManager.default.removeItem(at: target)
            throw VorlesungError.conflict("Komprimieren fehlgeschlagen: \(writer.error?.localizedDescription ?? "")")
        }
        return true
    }

    func duration(of url: URL) -> Double {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        return Double(file.length) / file.processingFormat.sampleRate
    }
}
