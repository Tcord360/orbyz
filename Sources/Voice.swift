import AVFoundation
import Speech

/// Push-to-talk. Speech is turned into text on this Mac only.
@MainActor
final class Voice: ObservableObject {
    @Published var listening = false
    @Published var transcript = ""
    @Published var error: String?
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var job: SFSpeechRecognitionTask?
    private let speaker = AVSpeechSynthesizer()

    func say(_ text: String) {
        speaker.stopSpeaking(at: .immediate)
        speaker.speak(AVSpeechUtterance(string: text))
    }

    func toggle() { listening ? stop() : start() }

    private func start() {
        error = nil
        speaker.stopSpeaking(at: .immediate)
        Self.permissions { [weak self] ok in
            Task { @MainActor in
                guard let self else { return }
                ok ? self.listen() : (self.error = "Allow the microphone and speech recognition in System Settings → Privacy & Security.")
            }
        }
    }

    // Callbacks arrive on background queues, so this must not belong to the main actor.
    private nonisolated static func permissions(_ done: @escaping @Sendable (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { s in
            guard s == .authorized else { return done(false) }
            AVCaptureDevice.requestAccess(for: .audio) { done($0) }
        }
    }

    private func listen() {
        guard let rec = SFSpeechRecognizer(), rec.isAvailable, rec.supportsOnDeviceRecognition else {
            error = "On-device speech isn’t available for your language. Turn on Dictation in System Settings → Keyboard, then try again."
            return
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { error = "No microphone was found."; return }
        Self.tap(input, format, req)
        do { try engine.start() } catch { input.removeTap(onBus: 0); self.error = "The microphone could not start."; return }
        request = req; transcript = ""; listening = true
        job = Self.recognise(rec, req) { [weak self] text, ended in
            Task { @MainActor in
                guard let self, self.listening else { return }
                if let text { self.transcript = text }
                if ended { self.stop() }
            }
        }
    }

    private nonisolated static func tap(_ n: AVAudioInputNode, _ f: AVAudioFormat, _ r: SFSpeechAudioBufferRecognitionRequest) {
        n.installTap(onBus: 0, bufferSize: 1024, format: f) { b, _ in r.append(b) }
    }
    private nonisolated static func recognise(_ rec: SFSpeechRecognizer, _ req: SFSpeechAudioBufferRecognitionRequest,
                                              _ cb: @escaping @Sendable (String?, Bool) -> Void) -> SFSpeechRecognitionTask {
        rec.recognitionTask(with: req) { r, e in cb(r?.bestTranscription.formattedString, e != nil || r?.isFinal == true) }
    }

    func stop() {
        guard listening else { return }
        listening = false
        engine.stop(); engine.inputNode.removeTap(onBus: 0)
        request?.endAudio(); request = nil
        job?.finish(); job = nil
    }
}
