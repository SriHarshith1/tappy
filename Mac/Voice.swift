#if os(macOS)
import AVFoundation
import Foundation
import WhisperKit

/// Microphone → 16 kHz mono samples, for Whisper.
final class Recorder: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    static func permission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start() throws {
        lock.withLock { samples = [] }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        converter = AVAudioConverter(from: format, to: target)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in self?.append(buffer) }
        engine.prepare()
        try engine.start()
    }

    /// Stops and returns what was heard.
    func stop() -> [Float] {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        return lock.withLock { samples }
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = out.floatChannelData?[0] else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        lock.withLock { samples += chunk }
    }
}

/// Open-source speech to text: OpenAI Whisper base.en (MIT) through WhisperKit (MIT), on the Neural Engine.
/// The model (~147 MB) downloads once into Application Support on first use.
actor Transcriber {
    static let model = "base.en"
    private var pipe: WhisperKit?

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Tappy/models")
    }

    var ready: Bool { pipe != nil }

    func load() async throws {
        guard pipe == nil else { return }
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        pipe = try await WhisperKit(WhisperKitConfig(model: Self.model, downloadBase: Self.folder, verbose: false))
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try await load()
        guard let pipe, samples.count > 1_600 else { return "" }   // under 0.1 s: nothing said
        let results = try await pipe.transcribe(audioArray: samples)
        return Self.clean(results.map(\.text).joined(separator: " "))
    }

    /// Drops Whisper's non-speech tags ("[BLANK_AUDIO]", "(music)") and extra spaces.
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .")).trimmingCharacters(in: .whitespaces)
    }
}
#endif
