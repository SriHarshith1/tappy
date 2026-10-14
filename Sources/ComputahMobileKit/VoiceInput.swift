import AVFoundation
import Speech

/// On-device speech to text with `SpeechAnalyzer`. Audio never leaves the phone.
@MainActor
public final class VoiceInput {
    public private(set) var isListening = false
    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<Void, Never>?

    public init() {}

    /// Streams transcript updates to `onText`; `isFinal` marks a settled segment.
    public func start(locale: Locale = .current, onText: @escaping @MainActor (String, Bool) -> Void) async throws {
        guard !isListening else { return }
        guard await AVAudioApplication.requestRecordPermission() else { throw VoiceError.microphoneDenied }
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .spokenAudio, options: [.duckOthers, .defaultToSpeaker])
        try AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
        #endif
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { throw VoiceError.unsupportedLocale }
        let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [.volatileResults],
                                            attributeOptions: [])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw VoiceError.noAudioFormat
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.analyzer = analyzer
        self.input = continuation

        results = Task { @MainActor in
            do {
                for try await result in transcriber.results {
                    onText(String(result.text.characters), result.isFinal)
                }
            } catch {}
        }

        let node = engine.inputNode
        let natural = node.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: natural, to: format) else { throw VoiceError.noAudioFormat }
        node.installTap(onBus: 0, bufferSize: 4096, format: natural) { buffer, _ in
            let ratio = format.sampleRate / natural.sampleRate
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1)
            else { return }
            nonisolated(unsafe) var supplied = false
            converter.convert(to: out, error: nil) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return buffer
            }
            continuation.yield(AnalyzerInput(buffer: out))
        }
        engine.prepare()
        try engine.start()
        try await analyzer.start(inputSequence: stream)
        isListening = true
    }

    public func stop() async {
        guard isListening else { return }
        isListening = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        input?.finish()
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        await results?.value
        analyzer = nil
        input = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    public enum VoiceError: Error, LocalizedError {
        case microphoneDenied, unsupportedLocale, noAudioFormat
        public var errorDescription: String? {
            switch self {
            case .microphoneDenied: "Computah needs microphone access. Turn it on in Settings."
            case .unsupportedLocale: "On-device speech isn't available for this language yet."
            case .noAudioFormat: "The microphone format isn't supported."
            }
        }
    }
}
