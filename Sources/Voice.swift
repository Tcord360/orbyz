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
    var level = 0.0
    @Published var speaking = false
    /// Set by the app: which AI voice to use now, or nil for the Mac's own.
    var talker: () -> Talker? = { nil }
    /// Why the Mac's own voice was used instead of the chosen one.
    @Published var speechNote: String?
    let player = SpeechPlayer()
    /// The language the user talks in, such as "nl-NL". Empty means the Mac's own.
    var language = ""
    /// Two languages at once. The first is the one heard last, so it is right most of the time.
    var pair: [String] = []
    private var spent = false // the first language gave up on this sound
    private var sure = 0.0, voiced = 0.0, voicedAt = Date()

    /// The setting: a language, "" for the Mac's own, or "auto".
    func use(_ setting: String) {
        pair = setting == "auto" && Self.languages.count > 1 ? Array(Self.languages.prefix(2)) : []
        language = pair.first ?? (setting == "auto" ? "" : setting)
    }

    /// Reads the sentence in both languages and keeps the best. `tape` is its sound.
    private func best(_ mine: String, _ tape: [AVAudioPCMBuffer]) async -> String {
        guard pair.count == 2, !tape.isEmpty else { return mine }
        let a = Heard(text: mine, language: pair[0], sure: sure)
        var b = await Self.read(tape, in: pair[1])
        if let over { b.text = over.user(b.text) }
        trace.append(String(format: "%@ %.2f “%@” / %@ %.2f “%@”", a.language, a.score, a.text, b.language, b.score, b.text))
        guard b.score > a.score, b.text.contains(where: \.isLetter) else { return mine }
        if !Task.isCancelled { pair.swapAt(0, 1); language = pair[0] }
        return b.text
    }
    /// Tests play a recording instead of opening the microphone, and speak silently.
    var testAudio: AVAudioFile?
    var testEcho: Float = 0
    /// The next answer can be talked over, so it must go through the player.
    var canBeInterrupted = false
    /// True while macOS is showing its permission questions.
    private(set) var requesting = false

    private let engine = AVAudioEngine()
    private let feed = Feed()
    private var recogniser: SFSpeechRecognizer?
    private var round = 0, opened = Date(), quickFailures = 0
    private var floor = 0.01, awake = Date() // how loud the room itself is, and when it was last louder
    /// What Orbyz itself is saying while the microphone is open.
    private var over: Barge?
    private var holding = false // Orbyz is talking: leave the recogniser off until someone talks over it
    private var echoGain = 0.0, ratios: [Double] = [], extra = 0.0, lastHeard = Date()
    private(set) var trace: [String] = [] // tests only
    private var talkedOver: Bool { extra > 0.22 }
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

    /// What the user said, without the parts of Orbyz's own voice that the microphone picked up.
    var said: String { over.map { $0.user(transcript) } ?? transcript }

    // MARK: Speaking

    func say(_ text: String, then: (() -> Void)? = nil) {
        hush()
        guard !text.isEmpty else { then?(); return }
        afterSpeech = then
        let pieces = SpokenText.pieces(text)
        if let t = talker() ?? (canBeInterrupted ? MacTalker(language: language) : nil), !pieces.isEmpty {
            speaking = true; player.keep = testAudio != nil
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
    /// With `over`, it listens while Orbyz reads that text aloud, and falls silent once the user talks.
    func hear(giveUp: Double = 9, forever: Bool = false, over text: String? = nil, done: @escaping (String) -> Void) {
        start(hushing: text == nil) { [weak self] in
            self?.over = text.map(Barge.init)
            var began = Date(), waiting = text != nil, pausedAt = Date()
            self?.holding = waiting; self?.echoGain = 0; self?.ratios = []; self?.extra = 0
            self?.ticker = Task { @MainActor in
                while !Task.isCancelled, let self {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard !Task.isCancelled else { return }
                    if waiting {
                        if self.speaking {
                            if !self.player.paused {
                                guard self.talkedOver else { continue }
                                self.player.pause(); pausedAt = Date(); self.feed.trim(0.5); self.open()
                                continue
                            }
                            // Silent now, so what comes in is the user, or it was only a noise.
                            let quiet = Date().timeIntervalSince(self.sound), since = Date().timeIntervalSince(pausedAt)
                            @MainActor func clear() -> Bool { self.over?.interrupts(self.transcript, sure: self.sound.timeIntervalSince(pausedAt) > 0.4) == true }
                            if !clear() {
                                guard (since > 1.8 && quiet > 0.8) || since > 5 else { continue }
                                // Let the recogniser finish its thought before deciding that it was nothing.
                                self.feed.finish()
                                for _ in 0..<24 where self.listening && self.job != nil && !clear() { try? await Task.sleep(nanoseconds: 50_000_000) }
                                guard !Task.isCancelled else { return }
                                if !clear() {
                                    if self.listening { self.close() } else { self.listen(); if self.error != nil { self.player.resume(); return } }
                                    self.transcript = ""; self.echoGain *= 1.4; self.extra = 0; self.player.resume()
                                    continue
                                }
                            }
                            self.over?.sure = true
                            self.hush()
                        } else { // it finished; forget the echo
                            self.over = nil
                            try? await Task.sleep(nanoseconds: 300_000_000)
                            guard !Task.isCancelled else { return }
                            self.close(); self.transcript = ""
                        }
                        waiting = false; self.holding = false; began = Date(); self.changed = Date()
                    }
                    let text = self.said.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Text arrives a little late, so someone who is still making sound is not finished. Steady noise cannot hold it up for long.
                    let silence = Voice.patience(text)
                    let still = Date().timeIntervalSince(self.changed), hush = Date().timeIntervalSince(self.sound)
                    if !text.isEmpty, !self.listening || (still > silence && hush > silence) || still > silence + 3 {
                        // "Stop" or "wait" only silences it.
                        if self.over != nil, self.listening, Barge.onlyCommand(text) { self.over = nil; self.close(); self.transcript = ""; began = Date(); continue }
                        // The last word often arrives only once the recogniser knows that this was all.
                        let tape = self.feed.tape
                        self.feed.finish()
                        for _ in 0..<16 where self.listening { try? await Task.sleep(nanoseconds: 50_000_000) }
                        guard !Task.isCancelled else { return }
                        let all = self.said.trimmingCharacters(in: .whitespacesAndNewlines)
                        let words = await self.best(all.isEmpty ? text : all, tape)
                        guard !Task.isCancelled else { return }
                        self.stop(); done(words); return
                    }
                    // Someone spoke, but it means nothing in this language: try the other one.
                    if text.isEmpty, self.pair.count == 2, self.job != nil || self.spent, self.voiced > 0.25, hush > 1.2 {
                        self.voiced = 0
                        let tape = self.feed.tape
                        self.close(); self.sure = 0
                        let words = await self.best("", tape)
                        guard !Task.isCancelled else { return }
                        if !words.isEmpty { self.stop(); done(words); return }
                    }
                    if text.isEmpty, !forever, Date().timeIntervalSince(began) > giveUp { self.stop(); done(""); return }
                    if !self.listening { let why = self.problem; self.stop(); self.error = "Listening stopped. \(why ?? "")"; return }
                }
            }
        }
    }

    /// How long a silence means that the sentence is over: shorter once it sounds complete.
    static func patience(_ text: String) -> Double {
        let w = text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let open: Set<Substring> = ["and", "or", "but", "the", "a", "an", "to", "of", "in", "on", "with", "for", "is", "about", "um", "uh",
                                    "en", "of", "maar", "de", "het", "een", "naar", "van", "met", "voor", "op", "dat", "die", "om", "te", "eh"]
        return w.count >= 3 && !open.contains(w.last!) ? 1.0 : 1.5
    }

    /// Keeps listening for a command. `handle` returns true once it recognised one.
    func watch(_ handle: @escaping (String) -> Bool) {
        start { [weak self] in
            self?.ticker = Task { @MainActor in
                while !Task.isCancelled, let self {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    guard !Task.isCancelled else { return }
                    let quiet = Date().timeIntervalSince(self.changed)
                    if self.listening, !self.transcript.isEmpty, quiet > 0.5, handle(self.transcript) { if self.testAudio != nil { self.trace.append("“\(self.transcript)” was a command") }; return }
                    if self.listening, self.pair.count == 2, self.job != nil || self.spent, self.voiced > 0.15, quiet > 0.7, Date().timeIntervalSince(self.sound) > 0.7 {
                        self.voiced = 0
                        let tape = self.feed.tape
                        self.close(); self.transcript = ""
                        let other = await Self.read(tape, in: self.pair[1])
                        if self.testAudio != nil { self.trace.append("“\(other.text)” command? \(other.sure)") }
                        guard !Task.isCancelled else { return }
                        if other.sure > 0.1, handle(other.text) { return }
                        continue
                    }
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

    private func start(hushing: Bool = true, _ ready: @escaping () -> Void) {
        stop(); if hushing { hush() }; error = nil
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
        recogniser = rec
        session += 1
        let mine = session
        if let f = testAudio { ready(); play(f, mine); return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { error = "No microphone was found."; return }
        Self.tap(input, format, feed) { [weak self] v in
            Task { @MainActor in
                guard let self, self.listening, mine == self.session else { return }
                self.heard(v)
            }
        }
        do { try engine.start() } catch { input.removeTap(onBus: 0); self.error = "The microphone could not start."; return }
        ready()
    }

    private func ready() {
        transcript = ""; held = ""; current = ""; problem = nil; changed = Date(); awake = .distantPast; quickFailures = 0; listening = true
    }

    /// Only turns sound into text while there is sound. In a quiet room the recogniser is off.
    private func heard(_ v: Double) {
        level = max(min(1, v), level * 0.8)
        if v > 0.1 { voiced = Date().timeIntervalSince(sound) > 1.5 ? 0 : voiced + min(0.2, Date().timeIntervalSince(voicedAt)); sound = Date() }
        voicedAt = Date()
        if holding, !player.paused { compare(v); return }
        if v > max(0.02, floor * 2.5) { awake = Date(); if job == nil, !spent { open() } }
        floor = v < floor ? floor * 0.7 + v * 0.3 : min(floor * 1.01 + 0.00001, 0.2)
        if job != nil || spent, !holding, transcript.isEmpty, Date().timeIntervalSince(awake) > 4 { close() }
    }

    /// Is the microphone hearing clearly more than Orbyz's own voice? Learns first how much of that voice comes back.
    private func compare(_ v: Double) {
        let dt = min(0.2, Date().timeIntervalSince(lastHeard)); lastHeard = Date()
        let own = player.loudness
        if ratios.count * 1 < 400, own > 0.15 {
            let r = v / own
            if ratios.count < 8 || r < echoGain * 1.8 + 0.05 { ratios.append(r) }
            echoGain = max(echoGain * 0.98, ratios.sorted()[ratios.count * 9 / 10])
        }
        if testAudio != nil { trace.append(String(format: "%.2f mic %.2f own %.2f gain %.2f extra %.2f", player.position, v, own, echoGain, extra)) }
        guard ratios.count >= 8 else { return }
        let expected = echoGain * own
        extra = v > max(0.08, expected * 1.7 + 0.04) ? extra + dt : max(0, extra - dt * 0.6)
    }

    private func open() {
        guard let rec = recogniser else { return }
        round += 1; opened = Date()
        let mine = round, req = Self.request()
        held = ""; current = ""; sure = 0
        job = Self.recognise(rec, req) { [weak self] text, sure, ended, why in
            Task { @MainActor in
                guard let self, self.listening, mine == self.round else { return }
                if let text, !text.isEmpty, text != self.current {
                    // After a pause macOS may start over with only the new words, so keep the earlier ones.
                    if Self.startedOver(self.current, text) { self.held += self.current + " " }
                    self.current = text
                    self.transcript = self.held + text; self.changed = Date()
                }
                if sure > 0 { self.sure = sure }
                guard ended else { return }
                self.problem = why
                self.quickFailures = Date().timeIntervalSince(self.opened) < 1 ? self.quickFailures + 1 : 0
                // A noise that was no speech: wait for the next sound.
                if self.transcript.isEmpty, self.pair.count == 2 {
                    // Nothing in this language, but perhaps in the other: keep the sound until the sentence is over.
                    if self.testAudio != nil { self.trace.append("“” gave up: \(why ?? "-")") }
                    self.spent = true; self.job = nil
                } else if self.transcript.isEmpty, self.quickFailures < 5 { self.close() } else { self.end() }
            }
        }
        feed.open(req)
    }
    private func close() {
        round += 1
        feed.close(); job?.cancel(); job = nil; spent = false
        held = ""; current = ""
    }

    nonisolated static func startedOver(_ old: String, _ new: String) -> Bool {
        let a = old.lowercased().split(separator: " "), b = new.lowercased().split(separator: " ")
        guard a.count >= 2, b.count < a.count else { return false }
        // A correction keeps most of its words; a new sentence does not.
        return Double(Set(a).intersection(b).count) < Double(b.count) * 0.5
    }

    private func play(_ f: AVAudioFile, _ mine: Int) {
        Task { @MainActor [weak self] in
            while let self, self.listening, mine == self.session {
                let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.processingFormat.sampleRate / 10))!
                if (try? f.read(into: b)) == nil || b.frameLength == 0 { b.frameLength = b.frameCapacity } // silence once the recording is over
                if self.testEcho > 0, let d = b.floatChannelData?[0] {
                    for (i, e) in self.player.echo(Int(b.frameLength), rate: f.processingFormat.sampleRate, late: 0.15).enumerated() { d[i] += e * self.testEcho }
                }
                self.feed.take(b)
                self.heard(Self.loudness(b))
                try? await Task.sleep(nanoseconds: 95_000_000)
            }
        }
    }

    private nonisolated static func tap(_ n: AVAudioInputNode, _ f: AVAudioFormat, _ feed: Feed,
                                        _ level: @escaping @Sendable (Double) -> Void) {
        n.installTap(onBus: 0, bufferSize: 2048, format: f) { b, _ in
            feed.take(b)
            level(loudness(b))
        }
    }
    private nonisolated static func loudness(_ b: AVAudioPCMBuffer) -> Double {
        guard let d = b.floatChannelData?[0], b.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(b.frameLength) { sum += d[i] * d[i] }
        return Double((sum / Float(b.frameLength)).squareRoot()) * 9
    }
    private nonisolated static func recognise(_ rec: SFSpeechRecognizer, _ req: SFSpeechAudioBufferRecognitionRequest,
                                              _ cb: @escaping @Sendable (String?, Double, Bool, String?) -> Void) -> SFSpeechRecognitionTask {
        rec.recognitionTask(with: req) { r, e in
            // Only the final result says how sure it is. Long words say more than short ones.
            let parts = r?.bestTranscription.segments ?? [], size = parts.reduce(0.0) { $0 + Double($1.substring.count) }
            let sure = size > 0 ? parts.reduce(0.0) { $0 + Double($1.confidence) * Double($1.substring.count) } / size : 0
            cb(r?.bestTranscription.formattedString, sure, e != nil || r?.isFinal == true, e?.localizedDescription)
        }
    }

    /// Ends the microphone session but leaves `watch` running.
    private func end() {
        guard listening else { return }
        listening = false; level = 0
        close()
        if testAudio == nil { engine.stop(); engine.inputNode.removeTap(onBus: 0) }
    }

    func stop() {
        session += 1
        ticker?.cancel(); ticker = nil
        end()
        over = nil; holding = false
    }
}

/// Passes sound to the recogniser. While that is off, it keeps the last second, so the first word is never missed.
private final class Feed: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recent: [AVAudioPCMBuffer] = [], length = 0.0
    private var whole: [AVAudioPCMBuffer] = []
    /// The sound of the sentence so far. Stays in memory and is gone once the sentence is done.
    var tape: [AVAudioPCMBuffer] { lock.withLock { whole } }
    func take(_ b: AVAudioPCMBuffer) {
        lock.withLock {
            if let request { request.append(b); if whole.count < 3000 { whole.append(b) }; return }
            recent.append(b); length += Double(b.frameLength) / b.format.sampleRate
            shorten(1)
        }
    }
    private func shorten(_ s: Double) { while length > s, let f = recent.first { recent.removeFirst(); length -= Double(f.frameLength) / f.format.sampleRate } }
    func trim(_ s: Double) { lock.withLock { shorten(s) } }
    func open(_ r: SFSpeechAudioBufferRecognitionRequest) { lock.withLock { recent.forEach(r.append); whole = recent; recent = []; length = 0; request = r } }
    func finish() { lock.withLock { request?.endAudio() } }
    func close() { lock.withLock { request?.endAudio(); request = nil; recent = []; whole = []; length = 0 } }
}

/// Tells the user's words from Orbyz's own voice, which the microphone hears too.
struct Barge {
    private let own: [String]
    /// Orbyz is silent, so a single word of the user is enough.
    var sure = false
    init(_ text: String) { own = Array(Set(Self.words(SpokenText.clean(text)))) }

    static func words(_ s: String) -> [String] { s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty } }
    private static let commands: Set<String> = ["stop", "wait", "pause", "quiet", "enough", "okay", "ok", "hey", "wacht", "stil", "genoeg", "warte", "attends", "espera"]
    static func onlyCommand(_ s: String) -> Bool { let w = words(s); return w.count <= 3 && w.contains { commands.contains($0) } }

    /// A word Orbyz is not saying. Numbers and tiny words are too easily misheard to count.
    private func foreign(_ w: String) -> Bool {
        guard w.count > 2, !w.contains(where: \.isNumber) else { return false }
        return !own.contains { $0 == w || (abs($0.count - w.count) <= 2 && Self.distance($0, w) <= max(1, w.count / 3)) || ($0.count > 3 && w.count > 3 && ($0.hasPrefix(w) || w.hasPrefix($0))) }
    }
    /// Where the user's words begin, if they said any.
    private func start(_ w: [String]) -> Int? {
        let new = w.map(foreign)
        return w.indices.first { i in
            guard new[i] else { return false }
            return sure || Self.commands.contains(w[i]) || new[i..<min(i + 5, w.count)].filter { $0 }.count >= 2
        }
    }
    func interrupts(_ heard: String, sure: Bool = false) -> Bool { var b = self; b.sure = sure; return b.start(Self.words(heard)) != nil }
    func user(_ heard: String) -> String {
        let parts = heard.split(separator: " ").map(String.init), w = parts.map { Self.words($0).joined() }
        return start(w).map { parts[$0...].joined(separator: " ") } ?? ""
    }
    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b); var row = Array(0...b.count)
        for i in a.indices { var last = row[0]; row[0] = i + 1
            for j in b.indices { let t = row[j + 1]; row[j + 1] = min(t + 1, row[j] + 1, last + (a[i] == b[j] ? 0 : 1)); last = t } }
        return row[b.count]
    }
}

/// What the user says while a task is paused.
/// The user sends the orb away. Only when that is all they say, so "close Safari" still goes to the model.
enum Goodbye {
    private static let words: Set<String> = ["close", "exit", "goodbye", "good bye", "bye", "bye bye", "by", "by by", "bye for now", "see you", "see you later", "go away", "dismiss", "close yourself", "you can go", "you can close", "that's all", "that is all",
                                             "sluit", "sluiten", "sluit af", "doei", "tot ziens", "ga weg", "dat is alles", "dat was alles", "je mag gaan"]
    private static let polite: Set<Substring> = ["orbyz", "hey", "ok", "okay", "please", "now", "thanks", "alsjeblieft", "nu", "oké", "bedankt"]
    /// The name is often misheard as "Orbis" or "orbits", and "bye" as "by".
    static func said(_ s: String) -> Bool {
        let w = s.lowercased().replacingOccurrences(of: "’", with: "'").split { !$0.isLetter && $0 != "'" }
        return w.count <= 6 && words.contains(w.filter { !polite.contains($0) && !$0.hasPrefix("orb") }.joined(separator: " "))
    }
}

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

// MARK: Two languages

/// What one language made of a sentence, and how sure it was.
struct Heard: Sendable {
    var text = "", language = "", sure = 0.0
    /// Words that also look like that language count for a little more.
    var score: Double {
        guard !text.isEmpty else { return -1 }
        let g = NLLanguageRecognizer(); g.processString(text)
        let fits = g.languageHypotheses(withMaximum: 5).first { language.hasPrefix($0.key.rawValue) }?.value ?? 0
        return sure + 0.2 * fits
    }
}

extension Voice {
    /// Reads a finished sentence again in another language. macOS can only do one language at a time, but this takes a moment only.
    nonisolated static func read(_ sound: [AVAudioPCMBuffer], in language: String) async -> Heard {
        final class Box: @unchecked Sendable {
            let lock = NSLock(); var held = "", now = "", sure = 0.0, waiting: CheckedContinuation<Heard, Never>?, job: SFSpeechRecognitionTask?
        }
        guard !sound.isEmpty, let rec = SFSpeechRecognizer(locale: Locale(identifier: language)), rec.isAvailable, rec.supportsOnDeviceRecognition else { return Heard(language: language) }
        let box = Box(), req = request()
        let finish: @Sendable () -> Void = {
            let c = box.lock.withLock { let c = box.waiting; box.waiting = nil; return c }
            c?.resume(returning: Heard(text: box.held + box.now, language: language, sure: box.sure))
        }
        let result = await withCheckedContinuation { (c: CheckedContinuation<Heard, Never>) in
            box.waiting = c
            box.job = recognise(rec, req) { text, sure, ended, _ in
                box.lock.withLock {
                    if let text, !text.isEmpty {
                        if startedOver(box.now, text) { box.held += box.now + " " }
                        box.now = text; if sure > 0 { box.sure = sure }
                    }
                }
                if ended { finish() }
            }
            sound.forEach(req.append); req.endAudio()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { finish() } // never keeps the user waiting
        }
        box.job?.cancel()
        return result
    }
    nonisolated static func request() -> SFSpeechAudioBufferRecognitionRequest {
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.requiresOnDeviceRecognition = true
        r.contextualStrings = ["Orbyz", "bye Orbyz", "doei", "doei Orbyz", "tot ziens", "sluit af"]
        return r
    }
}
