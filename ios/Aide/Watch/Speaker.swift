import AVFoundation
import NaturalLanguage

/// Aide's reply read aloud, only in headphones (AirPods): never out of the Watch's own speaker.
@MainActor
enum Speaker {
    private static let synthesizer = AVSpeechSynthesizer()

    static var inHeadphones: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { output in
            [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .headphones].contains(output.portType)
        }
    }

    static func say(_ text: String) {
        guard inHeadphones, !text.isEmpty else { return }
        let utterance = AVSpeechUtterance(string: text)
        // The reply's own language, Italian or English, else the Watch's.
        if let language = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue {
            utterance.voice = AVSpeechSynthesisVoice(language: language)
        }
        synthesizer.speak(utterance)
    }

    static func stop() { synthesizer.stopSpeaking(at: .immediate) }
}
