import AVFoundation
import Speech

/// Speech in and out. Speech is turned into text on this Mac only.
@MainActor
final class Voice: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var listening = false
    @Published var transcript = ""
    @Published var error: String?
    /// How loud the user is, 0 to 1. The orb moves with it.
    @Published var level = 0.0
    /// True while macOS is showing its permission questions.
    private(set) var requesting = false

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var job: SFSpeechRecognitionTask?
    private var session = 0 // results from an earlier session are ignored
    private var changed = Date()
    private var ticker: Task<Void, Never>?
    private let speaker = AVSpeechSynthesizer()
    private var afterSpeech: (() -> Void)?

    override init() { super.init(); speaker.delegate = self }

    static var allowed: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    // MARK: Speaking

    func say(_ text: String, then: (() -> Void)? = nil) {
        hush()
        guard !text.isEmpty else { then?(); return }
        afterSpeech = then
        speaker.speak(AVSpeechUtterance(string: text))
    }
    func hush() { afterSpeech = nil; speaker.stopSpeaking(at: .immediate) }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        Task { @MainActor in let next = self.afterSpeech; self.afterSpeech = nil; next?() }
    }

    // MARK: Listening

    /// Push-to-talk for the chat window: runs until switched off.
    func toggle() { listening ? stop() : start {} }

    /// Listens for one request. Ends by itself after a short silence; `done` gets "" when nothing was said.
    func hear(silence: Double = 1.5, giveUp: Double = 9, done: @escaping (String) -> Void) {
        start { [weak self] in
            let began = Date()
            self?.ticker = Task { @MainActor in
                while !Task.isCancelled, let self, self.listening {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard !Task.isCancelled, self.listening else { return }
                    let quiet = Date().timeIntervalSince(self.changed)
                    let text = self.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty, quiet > silence { self.stop(); done(text); return }
                    if text.isEmpty, Date().timeIntervalSince(began) > giveUp { self.stop(); done(""); return }
                }
            }
        }
    }

    /// Keeps listening for a command. `handle` returns true once it recognised one.
    func watch(_ handle: @escaping (String) -> Bool) {
        start { [weak self] in
            self?.ticker = Task { @MainActor in
                while !Task.isCancelled, let self {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard !Task.isCancelled else { return }
                    let quiet = Date().timeIntervalSince(self.changed)
                    if self.listening, !self.transcript.isEmpty, quiet > 0.5, handle(self.transcript) { return }
                    // Start a fresh sentence after a pause, or when the recogniser gave up.
                    if !self.listening || (!self.transcript.isEmpty && quiet > 2) {
                        self.end()
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        guard !Task.isCancelled else { return }
                        self.listen()
                        if self.error != nil { return }
                    }
                }
            }
        }
    }

    private func start(_ ready: @escaping () -> Void) {
        stop(); hush(); error = nil
        session += 1
        let mine = session
        requesting = !Self.allowed
        Self.permissions { [weak self] ok in
            Task { @MainActor in
                guard let self else { return }
                self.requesting = false
                guard mine == self.session else { return } // stopped while macOS was asking
                guard ok else { self.error = "Allow the microphone and speech recognition in System Settings → Privacy & Security."; return }
                self.listen()
                if self.listening { ready() }
            }
        }
    }

    func requestAccess() { Self.permissions { _ in } }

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
        session += 1
        let mine = session
        Self.tap(input, format, req) { [weak self] v in
            Task { @MainActor in
                guard let self, self.listening, mine == self.session else { return }
                self.level = max(v, self.level * 0.8)
            }
        }
        do { try engine.start() } catch { input.removeTap(onBus: 0); self.error = "The microphone could not start."; return }
        request = req; transcript = ""; changed = Date(); listening = true
        job = Self.recognise(rec, req) { [weak self] text, ended in
            Task { @MainActor in
                guard let self, self.listening, mine == self.session else { return }
                if let text, text != self.transcript { self.transcript = text; self.changed = Date() }
                if ended { self.end() }
            }
        }
    }

    private nonisolated static func tap(_ n: AVAudioInputNode, _ f: AVAudioFormat, _ r: SFSpeechAudioBufferRecognitionRequest,
                                        _ level: @escaping @Sendable (Double) -> Void) {
        n.installTap(onBus: 0, bufferSize: 2048, format: f) { b, _ in
            r.append(b)
            guard let d = b.floatChannelData?[0], b.frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<Int(b.frameLength) { sum += d[i] * d[i] }
            level(min(1, Double((sum / Float(b.frameLength)).squareRoot()) * 9))
        }
    }
    private nonisolated static func recognise(_ rec: SFSpeechRecognizer, _ req: SFSpeechAudioBufferRecognitionRequest,
                                              _ cb: @escaping @Sendable (String?, Bool) -> Void) -> SFSpeechRecognitionTask {
        rec.recognitionTask(with: req) { r, e in cb(r?.bestTranscription.formattedString, e != nil || r?.isFinal == true) }
    }

    /// Ends the microphone session but leaves `watch` running.
    private func end() {
        guard listening else { return }
        listening = false; level = 0
        engine.stop(); engine.inputNode.removeTap(onBus: 0)
        request?.endAudio(); request = nil
        job?.cancel(); job = nil
    }

    func stop() {
        session += 1
        ticker?.cancel(); ticker = nil
        end()
    }
}

/// What the user says while a task is paused.
enum PauseCommand {
    case resume, stop
    private static func has(_ words: String, _ s: String) -> Bool { s.range(of: "\\b(\(words))\\b", options: [.regularExpression, .caseInsensitive]) != nil }

    static func parse(_ speech: String) -> PauseCommand? {
        let s = speech.replacingOccurrences(of: "’", with: "'")
        // Long sentences are conversation, not a command.
        guard s.split(separator: " ").count <= 8 else { return nil }
        if has("stop|cancel|abort|never ?mind|forget it|annuleer|annuleren|abbrechen|annule|arrête|cancela|para", s) { return .stop }
        if has("don't|do not|not|wait|niet|wacht|nicht|warte|pas|attends|no|espera", s) { return nil }
        if has("resume|continue|go on|go ahead|keep going|carry on|proceed|unpause|you can go|ga door|ga verder|verder|doorgaan|hervat|"
               + "weiter|mach weiter|fortsetzen|continuer|reprends|continúa|continua|sigue", s) { return .resume }
        return nil
    }
}
