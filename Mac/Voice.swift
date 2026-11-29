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

/// Open-source speech to text: OpenAI Whisper small.en (MIT, compressed) through WhisperKit (MIT), on the Neural Engine.
/// The model (~218 MB) downloads once into Application Support on first use.
actor Transcriber {
    static let model = "small.en_217MB"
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
        // Silence around the speech: Whisper may drop the first word when speech starts at sample 0 ("play …").
        let padded = [Float](repeating: 0, count: 6_400) + samples + [Float](repeating: 0, count: 4_800)
        // Words to expect (apps, Indian artists Whisper mishears): a decoder prompt biases toward their spelling.
        var options = DecodingOptions()
        if let tokenizer = pipe.tokenizer {
            options.promptTokens = tokenizer.encode(text: " " + Self.vocabulary)
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        }
        let results = try await pipe.transcribe(audioArray: padded, decodeOptions: options)
        return NameFixer.fix(Self.clean(results.map(\.text).joined(separator: " ")), names: Self.names)
    }

    /// Names the transcript is corrected toward when Whisper gets them nearly right.
    static var names: [String] {
        let base = ["Sid Sriram", "Arijit Singh", "Anirudh", "A. R. Rahman", "Ilaiyaraaja", "Shreya Ghoshal", "Devi Sri Prasad",
                    "Thaman", "Spotify", "YouTube", "Apple Music"]
        let extra = (UserDefaults.standard.string(forKey: "vocabulary") ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return base + extra
    }

    /// Spelling hints for the decoder. Add names you play often in Tappy's settings ("vocabulary" in UserDefaults).
    static var vocabulary: String {
        let base = "Tappy: play songs on Spotify, YouTube or Apple Music; open Settings, Notes, Safari. Telugu, Tamil, Hindi songs."
            + " Sid Sriram, Arijit Singh, Anirudh, A. R. Rahman, Ilaiyaraaja, Shreya Ghoshal, Devi Sri Prasad, Thaman, lofi beats."
        let extra = UserDefaults.standard.string(forKey: "vocabulary") ?? ""
        return extra.isEmpty ? base : base + " " + extra
    }

    /// Drops Whisper's non-speech tags ("[BLANK_AUDIO]", "(music)") and extra spaces.
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .")).trimmingCharacters(in: .whitespaces)
    }
}

/// Replaces word groups that are nearly a known name ("Sid Srivam" → "Sid Sriram"). Letters only, edit distance.
enum NameFixer {
    static func fix(_ text: String, names: [String], minSimilarity: Double = 0.8) -> String {
        var words = text.split(separator: " ").map(String.init)
        for name in names {
            let target = letters(name)
            guard target.count >= 5 else { continue }
            let size = name.split(separator: " ").count
            var i = 0
            while i < words.count {
                var replaced = false
                for width in [size, size + 1, max(1, size - 1)] where i + width <= words.count {
                    let group = words[i..<i + width].joined(separator: " ")
                    let candidate = letters(group)
                    guard candidate != target, similarity(candidate, target) >= minSimilarity else { continue }
                    let tail = String(group.reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed())   // keep "," or "."
                    words.replaceSubrange(i..<i + width, with: [name + tail])
                    replaced = true
                    break
                }
                i += 1
                if replaced { continue }
            }
        }
        return words.joined(separator: " ")
    }

    static func letters(_ s: String) -> [Character] { Array(s.lowercased().filter { $0.isLetter }) }

    static func similarity(_ a: [Character], _ b: [Character]) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var previous = Array(0...b.count)
        for (i, ca) in a.enumerated() {
            var current = [i + 1] + Array(repeating: 0, count: b.count)
            for (j, cb) in b.enumerated() {
                current[j + 1] = min(previous[j + 1] + 1, current[j] + 1, previous[j] + (ca == cb ? 0 : 1))
            }
            previous = current
        }
        return 1 - Double(previous[b.count]) / Double(max(a.count, b.count))
    }
}
#endif
