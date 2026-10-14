import AVFoundation

/// Speaks results and confirmation questions from Hands, so the user hears them while another app is in front.
public final class Speaker: @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()
    private let lock = NSLock()

    public init() {}

    public func say(_ text: String) {
        lock.withLock {
            synthesizer.stopSpeaking(at: .immediate)
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(language: Locale.current.identifier.replacingOccurrences(of: "_", with: "-"))
            synthesizer.speak(utterance)
        }
    }
}
