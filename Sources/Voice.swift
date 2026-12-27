import AVFoundation
import NaturalLanguage
import Speech

/// Speech in and out. Speech is turned into text on this Mac only.
@MainActor
final class Voice: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published var listening = false
    @Published var transcript = ""
    @Published var error: String?
    /// How loud the user is, 0 to 1. The orb moves with it.
    @Published var level = 0.0
    @Published var speaking = false
    /// Set by the app: which AI voice to use now, or nil for the Mac's own.
    var talker: () -> Talker? = { nil }
    /// Why the Mac's own voice was used instead of the chosen one.
    @Published var speechNote: String?
    let player = SpeechPlayer()
    /// The language the user talks in, such as "nl-NL". Empty means the Mac's own.
    var language = ""
    /// Tests play a recording instead of opening the microphone, and speak silently.
    var testAudio: AVAudioFile?
    /// True while macOS is showing its permission questions.
    private(set) var requesting = false

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var job: SFSpeechRecognitionTask?
    private var session = 0 // results from an earlier session are ignored
    private var changed = Date()
    private var sound = Date() // when a voice was last loud enough to be speech
    private var held = "" // sentences the recogniser has already closed
    private var current = ""
    private var problem: String?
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
        let pieces = SpokenText.pieces(text)
        if let t = talker(), !pieces.isEmpty {
            speaking = true
            player.speak(pieces, with: t, volume: testAudio == nil ? 1 : 0) { [weak self] problem, rest in
                guard let self else { return }
                self.speechNote = problem.map { $0 + " Using this Mac’s own voice." }
                if problem != nil, !rest.isEmpty { self.sayWithMac(rest) } else { self.speaking = false; let next = self.afterSpeech; self.afterSpeech = nil; next?() }
            }
        } else { sayWithMac(SpokenText.clean(text)) }
    }
    private func sayWithMac(_ text: String) {
        let u = AVSpeechUtterance(string: text)
        u.voice = Self.voice(for: text, else: language)
        if testAudio != nil { u.volume = 0 }
        speaking = true
        speaker.speak(u)
        // If macOS cannot speak, carry on anyway.
        let mine = u
        utterance = u
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if let self, self.utterance === mine, !self.speaker.isSpeaking { self.spoken(mine) }
        }
    }
    private var utterance: AVSpeechUtterance?
    func hush() { afterSpeech = nil; utterance = nil; speaking = false; player.stop(); speaker.stopSpeaking(at: .immediate) }

    private func spoken(_ u: AVSpeechUtterance) {
        guard utterance === u else { return }
        utterance = nil; speaking = false
        let next = afterSpeech; afterSpeech = nil; next?()
    }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        Task { @MainActor in self.spoken(u) }
    }

    /// Reads Dutch with a Dutch voice, and so on.
    static func voice(for text: String, else fallback: String) -> AVSpeechSynthesisVoice? {
        let own = fallback.isEmpty ? AVSpeechSynthesisVoice.currentLanguageCode() : fallback
        let guess = NLLanguageRecognizer(); guess.processString(text)
        guard text.count > 12, let (l, sure) = guess.languageHypotheses(withMaximum: 1).first, sure > 0.6, !own.hasPrefix(l.rawValue) else { return AVSpeechSynthesisVoice(language: own) }
        let region = Locale.preferredLanguages.first { $0.hasPrefix(l.rawValue) }
        return region.flatMap { AVSpeechSynthesisVoice(language: $0) } ?? AVSpeechSynthesisVoice.speechVoices().first { $0.language.hasPrefix(l.rawValue) } ?? AVSpeechSynthesisVoice(language: own)
    }

    /// The user's own languages that this Mac can turn into text by itself.
    static let languages: [String] = {
        var seen = Set<String>()
        return Locale.preferredLanguages.filter { SFSpeechRecognizer(locale: Locale(identifier: $0))?.supportsOnDeviceRecognition == true && seen.insert($0).inserted }
    }()

    // MARK: Listening

    /// Push-to-talk for the chat window: runs until switched off.
    func toggle() { listening ? stop() : start {} }

    /// Listens for one request, which ends after a short silence. When nothing is said, `done` gets "", or with `forever` it keeps waiting.
    func hear(silence: Double = 1.5, giveUp: Double = 9, forever: Bool = false, done: @escaping (String) -> Void) {
        start { [weak self] in
            let began = Date()
            var failures = 0, opened = Date()
            self?.ticker = Task { @MainActor in
                while !Task.isCancelled, let self {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard !Task.isCancelled else { return }
                    let text = self.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    // The recogniser may end by itself. What was said still counts.
                    // Text arrives a little late, so someone who is still making sound is not finished. Steady noise cannot hold it up for long.
                    let still = Date().timeIntervalSince(self.changed), hush = Date().timeIntervalSince(self.sound)
                    if !text.isEmpty, !self.listening || (still > silence && hush > silence) || still > silence + 3 { self.stop(); done(text); return }
                    if text.isEmpty, !forever, Date().timeIntervalSince(began) > giveUp { self.stop(); done(""); return }
                    let age = Date().timeIntervalSince(opened)
                    if !self.listening {
                        failures = age < 1 ? failures + 1 : 0
                        if failures > 4 { let why = self.problem; self.stop(); self.error = "Listening stopped. \(why ?? "")"; return }
                    } else if text.isEmpty, age > 50, self.level < 0.05 { self.end() } // a fresh start now and then keeps it quick
                    else { continue }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled else { return }
                    self.listen(); opened = Date()
                    if self.error != nil { return }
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
        Self.permissions(microphone: testAudio == nil) { [weak self] ok in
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
    private nonisolated static func permissions(microphone: Bool = true, _ done: @escaping @Sendable (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { s in
            guard s == .authorized else { return done(false) }
            guard microphone else { return done(true) }
            AVCaptureDevice.requestAccess(for: .audio) { done($0) }
        }
    }

    private func listen() {
        guard let rec = language.isEmpty ? SFSpeechRecognizer() : SFSpeechRecognizer(locale: Locale(identifier: language)), rec.isAvailable, rec.supportsOnDeviceRecognition else {
            error = "On-device speech isn’t available for your language. Turn on Dictation in System Settings → Keyboard, then try again."
            return
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition = true
        if let f = testAudio { session += 1; begin(rec, req); play(f, into: req, session); return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { error = "No microphone was found."; return }
        session += 1
        let mine = session
        Self.tap(input, format, req) { [weak self] v in
            Task { @MainActor in
                guard let self, self.listening, mine == self.session else { return }
                self.heard(v)
            }
        }
        do { try engine.start() } catch { input.removeTap(onBus: 0); self.error = "The microphone could not start."; return }
        begin(rec, req)
    }

    private func heard(_ v: Double) {
        level = max(v, level * 0.8)
        if v > 0.1 { sound = Date() }
    }

    private func begin(_ rec: SFSpeechRecognizer, _ req: SFSpeechAudioBufferRecognitionRequest) {
        let mine = session
        request = req; transcript = ""; held = ""; current = ""; problem = nil; changed = Date(); listening = true
        job = Self.recognise(rec, req) { [weak self] text, ended, why in
            Task { @MainActor in
                guard let self, self.listening, mine == self.session else { return }
                if let text, !text.isEmpty, text != self.current {
                    // After a pause macOS may start over with only the new words, so keep the earlier ones.
                    if Self.startedOver(self.current, text) { self.held += self.current + " " }
                    self.current = text
                    self.transcript = self.held + text; self.changed = Date()
                }
                if ended { self.problem = why; self.end() }
            }
        }
    }

    nonisolated static func startedOver(_ old: String, _ new: String) -> Bool {
        let a = old.lowercased().split(separator: " "), b = new.lowercased().split(separator: " ")
        guard a.count >= 2, b.count < a.count else { return false }
        // A correction keeps most of its words; a new sentence does not.
        return Double(Set(a).intersection(b).count) < Double(b.count) * 0.5
    }

    private func play(_ f: AVAudioFile, into req: SFSpeechAudioBufferRecognitionRequest, _ mine: Int) {
        Task { @MainActor [weak self] in
            while let self, self.listening, mine == self.session {
                let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.processingFormat.sampleRate / 10))!
                if (try? f.read(into: b)) == nil || b.frameLength == 0 { b.frameLength = b.frameCapacity } // silence once the recording is over
                req.append(b)
                self.heard(Self.loudness(b))
                try? await Task.sleep(nanoseconds: 95_000_000)
            }
        }
    }

    private nonisolated static func tap(_ n: AVAudioInputNode, _ f: AVAudioFormat, _ r: SFSpeechAudioBufferRecognitionRequest,
                                        _ level: @escaping @Sendable (Double) -> Void) {
        n.installTap(onBus: 0, bufferSize: 2048, format: f) { b, _ in
            r.append(b)
            level(loudness(b))
        }
    }
    private nonisolated static func loudness(_ b: AVAudioPCMBuffer) -> Double {
        guard let d = b.floatChannelData?[0], b.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(b.frameLength) { sum += d[i] * d[i] }
        return min(1, Double((sum / Float(b.frameLength)).squareRoot()) * 9)
    }
    private nonisolated static func recognise(_ rec: SFSpeechRecognizer, _ req: SFSpeechAudioBufferRecognitionRequest,
                                              _ cb: @escaping @Sendable (String?, Bool, String?) -> Void) -> SFSpeechRecognitionTask {
        rec.recognitionTask(with: req) { r, e in cb(r?.bestTranscription.formattedString, e != nil || r?.isFinal == true, e?.localizedDescription) }
    }

    /// Ends the microphone session but leaves `watch` running.
    private func end() {
        guard listening else { return }
        listening = false; level = 0
        if testAudio == nil { engine.stop(); engine.inputNode.removeTap(onBus: 0) }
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
    case resume, stop, pause
    private static func has(_ words: String, _ s: String) -> Bool { s.range(of: "\\b(\(words))\\b", options: [.regularExpression, .caseInsensitive]) != nil }

    /// While a task runs, only a short, clear "stop" or "pause" counts.
    static func interrupt(_ speech: String) -> PauseCommand? {
        let s = speech.replacingOccurrences(of: "’", with: "'")
        guard s.split(separator: " ").count <= 4, !has("don't|do not|never stop|niet|nicht", s) else { return nil }
        if has("stop|cancel|abort|annuleer|abbrechen|arrête|cancela", s) { return .stop }
        if has("pause|wait|hold on|pauze|pauzeer|wacht|warte|attends|espera", s) { return .pause }
        return nil
    }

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
