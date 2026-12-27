import AVFoundation
import CryptoKit
import NaturalLanguage

/// Who reads the answers aloud.
enum VoiceEngine: String, CaseIterable { case mac, local, cloud }

struct Sound { let samples: [Float]; let rate: Double }

/// Something that turns one piece of text into sound. Runs off the main thread.
protocol Talker: Sendable { func sound(_ text: String, cancelled: @escaping @Sendable () -> Bool) async throws -> Sound }

// MARK: Playing

/// Plays pieces as soon as they are ready, so speech starts after the first sentence.
@MainActor
final class SpeechPlayer {
    private let engine = AVAudioEngine(), node = AVAudioPlayerNode()
    private var job: Task<Void, Never>?
    private var run = 0, waiting = 0, made = false
    private var done: ((String?, String) -> Void)?
    private var rate = 0.0
    private var moved: NSObjectProtocol?
    private(set) var firstSound: Double? // seconds until speech began, for tests
    private(set) var seconds = 0.0
    private(set) var paused = false
    /// How loud each twentieth of a second is, so the microphone knows what to expect.
    private var loud: [Float] = [], end = 0.0
    /// Tests keep the sound itself, to play it back into the pretend microphone.
    var keep = false
    private var kept: [Float] = []

    /// Seconds into the speech.
    private var now: Double {
        guard !paused, let t = node.lastRenderTime, t.isSampleTimeValid, let p = node.playerTime(forNodeTime: t) else { return 0 }
        return max(0, Double(p.sampleTime) / p.sampleRate)
    }
    var position: Double { now }
    /// The loudest it was just now. Wireless speakers can be up to half a second late.
    var loudness: Double {
        let i = Int(now * 20), a = max(0, i - 10), b = min(loud.count, i + 2)
        return a < b ? Double(loud[a..<b].max() ?? 0) : 0
    }
    func echo(_ n: Int, rate r: Double, late: Double) -> [Float] {
        let t = now - late
        guard !paused, job != nil, t > 0 else { return [] }
        return (0..<n).map { let i = Int((t + Double($0) / r) * rate); return i < kept.count ? kept[i] : 0 }
    }
    func pause() { guard job != nil, !paused else { return }; paused = true; node.pause() }
    func resume() { guard paused else { return }; paused = false; node.play() }

    init() {
        engine.attach(node)
        // Headphones were connected or removed: carry on with the new output.
        moved = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.job != nil else { return }
                if (try? self.engine.start()) != nil { self.node.play() } else { self.finish("The sound output changed.", "") }
            }
        }
    }

    /// `done` gets an error and the text that was not spoken, if any.
    func speak(_ pieces: [String], with t: Talker, volume: Float = 1, done: @escaping (String?, String) -> Void) {
        stop()
        run += 1
        let mine = run, began = Date(), flag = Flag()
        self.done = done; waiting = 0; made = false; firstSound = nil; seconds = 0; loud = []; end = 0; kept = []
        engine.mainMixerNode.outputVolume = volume
        job = Task { @MainActor [weak self] in
            await withTaskCancellationHandler {
                for (i, p) in pieces.enumerated() {
                    do {
                        let s = try await t.sound(p) { flag.on }
                        guard let self, !Task.isCancelled, mine == self.run else { return }
                        if self.firstSound == nil { self.firstSound = Date().timeIntervalSince(began) }
                        try self.enqueue(s, mine)
                    } catch {
                        guard let self, !Task.isCancelled, mine == self.run else { return }
                        let rest = pieces[i...].joined(separator: " ")
                        // Let what is already playing finish first.
                        while self.waiting > 0 { try? await Task.sleep(nanoseconds: 50_000_000); if Task.isCancelled || mine != self.run { return } }
                        self.finish(error.localizedDescription, rest)
                        return
                    }
                }
                guard let self, !Task.isCancelled, mine == self.run else { return }
                self.made = true
                if self.waiting == 0 { self.finish(nil, "") }
            } onCancel: { flag.set() }
        }
    }

    private func enqueue(_ s: Sound, _ mine: Int) throws {
        guard !s.samples.isEmpty else { return }
        let f = AVAudioFormat(standardFormatWithSampleRate: s.rate, channels: 1)!
        if rate != s.rate { engine.stop(); engine.connect(node, to: engine.mainMixerNode, format: f); rate = s.rate }
        if !engine.isRunning { try engine.start() }
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(s.samples.count))!
        b.frameLength = b.frameCapacity
        s.samples.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
        end = max(end, now) // it may have run dry while waiting for this piece
        let step = max(1, Int(s.rate / 20))
        while loud.count < Int(end * 20) { loud.append(0) }
        for i in stride(from: 0, to: s.samples.count, by: step) { let p = s.samples[i..<min(i + step, s.samples.count)]; loud.append((p.reduce(0) { $0 + $1 * $1 } / Float(p.count)).squareRoot() * 9) }
        if keep { while kept.count < Int(end * s.rate) { kept.append(0) }; kept += s.samples }
        end += Double(s.samples.count) / s.rate
        waiting += 1; seconds += Double(s.samples.count) / s.rate
        node.scheduleBuffer(b, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, mine == self.run else { return }
                self.waiting -= 1
                if self.made, self.waiting == 0 { self.finish(nil, "") }
            }
        }
        if !node.isPlaying, !paused { node.play() }
    }

    private func finish(_ error: String?, _ rest: String) {
        let d = done
        stop()
        d?(error, rest)
    }
    func stop() {
        run += 1; done = nil; paused = false
        job?.cancel(); job = nil
        node.stop()
        if engine.isRunning { engine.stop() }
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock(); private var v = false
    var on: Bool { lock.withLock { v } }
    func set() { lock.withLock { v = true } }
}

enum SpokenText {
    /// Without the marks that are meant for the eye.
    static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"https?://(www\.)?([^\s/)]+)\S*"#, with: "$2", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?m)^\s*([-*•]|#+|>)\s+"#, with: "", options: .regularExpression)
        return t.replacingOccurrences(of: #"[*_`<>|]"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// Sentences, with very short ones joined and very long ones cut.
    static func pieces(_ s: String, atMost: Int = 280) -> [String] {
        let t = clean(s), k = NLTokenizer(unit: .sentence)
        k.string = t
        var out: [String] = []
        k.enumerateTokens(in: t.startIndex..<t.endIndex) { r, _ in
            var words = t[r].split(whereSeparator: \.isWhitespace).map(String.init)[...]
            while !words.isEmpty {
                var line = words.removeFirst()
                while let w = words.first, line.count + w.count < atMost { line += " " + w; words.removeFirst() }
                if let last = out.last, last.count < 25 || line.count < 12, last.count + line.count < atMost { out[out.count - 1] = last + " " + line } else { out.append(line) }
            }
            return true
        }
        return out.filter { $0.contains { $0.isLetter || $0.isNumber } }
    }
}

/// The Mac's own voice as sound, for when Orbyz must know what it is playing.
final class MacTalker: NSObject, Talker, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let language: String, speaker = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var samples: [Float] = [], rate = 22050.0, waiting: CheckedContinuation<Sound, Never>?

    init(language: String) { self.language = language; super.init(); speaker.delegate = self }

    func sound(_ text: String, cancelled: @escaping @Sendable () -> Bool) async throws -> Sound {
        let u = AVSpeechUtterance(string: text)
        u.voice = await Voice.voice(for: text, else: language)
        return await withCheckedContinuation { c in
            lock.withLock { samples = []; waiting = c }
            speaker.write(u) { [weak self] b in
                guard let self, let b = b as? AVAudioPCMBuffer, b.frameLength > 0 else { return }
                let n = Int(b.frameLength)
                self.lock.withLock {
                    self.rate = b.format.sampleRate
                    if let f = b.floatChannelData?[0] { self.samples += UnsafeBufferPointer(start: f, count: n) }
                    else if let i = b.int16ChannelData?[0] { self.samples += UnsafeBufferPointer(start: i, count: n).map { Float($0) / 32768 } }
                }
            }
        }
    }
    // macOS does not always send the empty last buffer, but it does say when it is done.
    private func over() {
        let (c, s) = lock.withLock { let r = (waiting, Sound(samples: samples, rate: rate)); waiting = nil; return r }
        c?.resume(returning: s)
    }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { over() }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { over() }
}

// MARK: Local voice

/// Supertonic 3 through sherpa-onnx, all on this Mac.
final class LocalTalker: Talker, @unchecked Sendable {
    static let voices = ["Woman 1", "Woman 2", "Woman 3", "Woman 4", "Woman 5", "Man 1", "Man 2", "Man 3", "Man 4", "Man 5"]
    static let languages: Set<String> = ["en", "ko", "ja", "ar", "bg", "cs", "da", "de", "el", "es", "et", "fi", "fr", "hi", "hr", "hu",
                                         "id", "it", "lt", "lv", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "tr", "uk", "vi"]
    static func language(_ text: String, own: String) -> String? {
        let g = NLLanguageRecognizer(); g.processString(text)
        let mine = String((own.isEmpty ? Locale.preferredLanguages.first ?? "en" : own).prefix(2))
        guard text.count > 12, let (l, sure) = g.languageHypotheses(withMaximum: 1).first, sure > 0.6 else { return languages.contains(mine) ? mine : "en" }
        let code = String(l.rawValue.prefix(2))
        return languages.contains(code) ? code : nil
    }

    let voice: Int, language: String
    init(voice: Int, language: String) { self.voice = voice; self.language = language }

    func sound(_ text: String, cancelled: @escaping @Sendable () -> Bool) async throws -> Sound {
        let lang = Self.language(text, own: language) ?? "en", sid = Int32(voice)
        return try await withCheckedThrowingContinuation { c in
            Helper.queue.async { c.resume(with: Result { if cancelled() { throw CancellationError() }; return try Helper.speak(text, lang, sid) }) }
        }
    }
    /// Loads the voice ahead of time, so the first answer starts quickly.
    static func warm() { if VoiceModel.installed { Helper.queue.async { try? Helper.start() } } }
    static func unload() { Helper.queue.async { Helper.end() } }
    static var helper: Int32? { Helper.queue.sync { Helper.pid } }

    /// The voice runs in a second copy of Orbyz that quits when it is quiet, because only then does macOS get all of its memory back.
    private enum Helper {
        static let queue = DispatchQueue(label: "voice", qos: .userInitiated)
        nonisolated(unsafe) private static var p: Process?
        nonisolated(unsafe) private static var to: FileHandle?, from: FileHandle?
        nonisolated(unsafe) private static var used = Date()
        static var pid: Int32? { p.flatMap { $0.isRunning ? $0.processIdentifier : nil } }

        static func start() throws {
            used = Date()
            if pid != nil { return }
            end()
            signal(SIGPIPE, SIG_IGN) // a helper that died must not take the app with it
            let n = Process(), i = Pipe(), o = Pipe()
            n.executableURL = Bundle.main.executableURL; n.arguments = ["--voice-helper"]
            n.standardInput = i; n.standardOutput = o; n.standardError = FileHandle.nullDevice
            try n.run()
            p = n; to = i.fileHandleForWriting; from = o.fileHandleForReading
            rest()
        }
        static func speak(_ text: String, _ lang: String, _ sid: Int32) throws -> Sound {
            guard VoiceModel.installed else { throw ControlError("The local voice isn’t downloaded.") }
            for attempt in 0..<2 {
                do {
                    try start()
                    try to!.write(contentsOf: JSONSerialization.data(withJSONObject: ["text": text, "lang": lang, "sid": Int(sid)]) + Data([10]))
                    let head = try read(8).withUnsafeBytes { ($0.loadUnaligned(fromByteOffset: 0, as: Int32.self), $0.loadUnaligned(fromByteOffset: 4, as: Int32.self)) }
                    used = Date()
                    guard head.0 > 0 else { throw ControlError("The local voice could not read this. If it keeps happening, delete it in Settings and download it again.") }
                    let d = try read(Int(head.0) * 4)
                    return Sound(samples: d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }, rate: Double(head.1))
                } catch let e as ControlError where attempt == 1 || pid != nil { throw e } catch { end(); if attempt == 1 { throw error } }
            }
            throw ControlError("The local voice stopped working.")
        }
        private static func read(_ n: Int) throws -> Data {
            var d = Data(); d.reserveCapacity(n)
            while d.count < n { guard let more = try from!.read(upToCount: n - d.count), !more.isEmpty else { throw ControlError("The local voice stopped working.") }; d += more }
            return d
        }
        /// Quits after 45 quiet seconds.
        private static func rest() {
            let mine = pid
            queue.asyncAfter(deadline: .now() + 15) { guard mine != nil, mine == pid else { return }; if Date().timeIntervalSince(used) > 45 { end() } else { rest() } }
        }
        static func end() { try? to?.close(); try? from?.close(); if p?.isRunning == true { p?.terminate() }; p = nil; to = nil; from = nil }
    }

    /// The helper itself: one request per line in, sound out. It ends when Orbyz does.
    static func serve() -> Never {
        _ = try? Engine.load()
        while let line = readLine() {
            guard let j = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], let text = j["text"] as? String else { continue }
            let s = try? Engine.speak(text, j["lang"] as? String ?? "en", Int32(j["sid"] as? Int ?? 0))
            var head = [Int32(s?.samples.count ?? 0), Int32(s?.rate ?? 0)]
            var out = Data(bytes: &head, count: 8)
            s?.samples.withUnsafeBufferPointer { out.append(Data(buffer: $0)) }
            guard (try? FileHandle.standardOutput.write(contentsOf: out)) != nil else { break }
        }
        exit(0)
    }

    /// Only used inside the helper.
    private enum Engine {
        nonisolated(unsafe) private static var tts: OpaquePointer?
        nonisolated(unsafe) private static var lib: UnsafeMutableRawPointer?

        private static func f<T>(_ name: String, _ t: T.Type) throws -> T {
            if lib == nil { lib = dlopen(Bundle.main.bundlePath + "/Contents/Frameworks/libsherpa-onnx-c-api.dylib", RTLD_NOW | RTLD_LOCAL) }
            guard let lib, let p = dlsym(lib, name) else { throw ControlError("The local voice engine could not start.") }
            return unsafeBitCast(p, to: t)
        }
        static func load() throws -> OpaquePointer {
            if let tts { return tts }
            guard VoiceModel.installed else { throw ControlError("The local voice isn’t downloaded.") }
            let create = try f("SherpaOnnxCreateOfflineTts", (@convention(c) (UnsafePointer<SherpaOnnxOfflineTtsConfig>?) -> OpaquePointer?).self)
            var strings: [UnsafeMutablePointer<CChar>] = []
            defer { strings.forEach { free($0) } }
            func s(_ v: String) -> UnsafePointer<CChar> { let p = strdup(v)!; strings.append(p); return UnsafePointer(p) }
            func file(_ n: String) -> UnsafePointer<CChar> { s(VoiceModel.folder.appendingPathComponent(n).path) }
            var c = SherpaOnnxOfflineTtsConfig()
            c.model.supertonic.duration_predictor = file("duration_predictor.int8.onnx")
            c.model.supertonic.text_encoder = file("text_encoder.int8.onnx")
            c.model.supertonic.vector_estimator = file("vector_estimator.int8.onnx")
            c.model.supertonic.vocoder = file("vocoder.int8.onnx")
            c.model.supertonic.tts_json = file("tts.json")
            c.model.supertonic.unicode_indexer = file("unicode_indexer.bin")
            c.model.supertonic.voice_style = file("voice.bin")
            c.model.num_threads = Int32(ProcessInfo.processInfo.environment["ORBYZ_THREADS"] ?? "") ?? 2; c.model.provider = s("cpu"); c.max_num_sentences = 1; c.silence_scale = 0.2
            guard let t = create(&c) else { throw ControlError("The local voice could not be loaded. Delete it in Settings and download it again.") }
            tts = t
            return t
        }
        static func speak(_ text: String, _ lang: String, _ sid: Int32) throws -> Sound {
            let t = try load()
            let make = try f("SherpaOnnxOfflineTtsGenerateWithConfig", (@convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<SherpaOnnxGenerationConfig>?,
                SherpaOnnxGeneratedAudioProgressCallbackWithArg?, UnsafeMutableRawPointer?) -> UnsafePointer<SherpaOnnxGeneratedAudio>?).self)
            let drop = try f("SherpaOnnxDestroyOfflineTtsGeneratedAudio", (@convention(c) (UnsafePointer<SherpaOnnxGeneratedAudio>?) -> Void).self)
            var g = SherpaOnnxGenerationConfig()
            g.sid = sid; g.speed = 1.1; g.num_steps = 8; g.silence_scale = 0.2
            let out = "{\"lang\":\"\(lang)\"}".withCString { extra in g.extra = extra; return make(t, text, &g, nil, nil) }
            guard let out, out.pointee.n > 0, let p = out.pointee.samples else { throw ControlError("The local voice made no sound.") }
            defer { drop(out) }
            return Sound(samples: Array(UnsafeBufferPointer(start: p, count: Int(out.pointee.n))), rate: Double(out.pointee.sample_rate))
        }
    }
}

/// Downloading and keeping the local voice.
@MainActor
final class VoiceModel: NSObject, ObservableObject, URLSessionDownloadDelegate {
    enum State: Equatable { case none, downloading(Double), checking, ready, failed(String) }
    @Published var state: State = VoiceModel.installed ? .ready : .none

    nonisolated static let name = "sherpa-onnx-supertonic-3-tts-int8-2026-05-11"
    nonisolated static let source = "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/\(name).tar.bz2"
    nonisolated static let sum = "82fa96f91c4ef8abaae3a14a3f4153facf88bed821d1f7331cec2700f432c427"
    nonisolated static let megabytes = 122
    nonisolated static var parent: URL {
        if let test = ProcessInfo.processInfo.environment["ORBYZ_VOICE_DIR"] { return URL(fileURLWithPath: test) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Deskhand/voice")
    }
    nonisolated static var folder: URL { parent.appendingPathComponent(name) }
    nonisolated static var installed: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("voice.bin").path) }

    private var task: URLSessionDownloadTask?
    private var whenReady: (() -> Void)?

    func download(from: String = VoiceModel.source, then: @escaping () -> Void = {}) {
        switch state { case .downloading, .checking: return; default: break }
        if Self.installed { state = .ready; then(); return }
        whenReady = then
        state = .downloading(0)
        let s = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        task = s.downloadTask(with: URL(string: from)!)
        task?.resume()
        s.finishTasksAndInvalidate()
    }
    func cancel() { task?.cancel(); task = nil; state = .none }
    func delete() {
        LocalTalker.unload()
        try? FileManager.default.removeItem(at: Self.folder)
        state = .none
    }

    nonisolated func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData: Int64, totalBytesWritten n: Int64, totalBytesExpectedToWrite all: Int64) {
        let part = all > 0 ? Double(n) / Double(all) : 0
        Task { @MainActor in if case .downloading(let old) = self.state, part - old > 0.005 { self.state = .downloading(part) } }
    }
    nonisolated func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo tmp: URL) {
        // The file disappears when this returns, so check and unpack it here.
        Task { @MainActor in if self.task != nil { self.state = .checking } }
        var problem: String?
        do {
            if let code = (t.response as? HTTPURLResponse)?.statusCode, code != 200 { throw ControlError("The download failed (\(code)).") }
            try Self.unpack(tmp)
        } catch { problem = error.localizedDescription }
        Task { @MainActor in
            self.task = nil
            if let problem { self.state = .failed(problem) } else { self.state = .ready; self.whenReady?() }
            self.whenReady = nil
        }
    }
    nonisolated func urlSession(_ s: URLSession, task t: URLSessionTask, didCompleteWithError e: Error?) {
        guard let e, (e as? URLError)?.code != .cancelled else { return }
        Task { @MainActor in self.task = nil; self.state = .failed(e.localizedDescription) }
    }

    nonisolated private static func unpack(_ file: URL) throws {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var sha = SHA256()
        while let d = try h.read(upToCount: 4 << 20), !d.isEmpty { sha.update(data: d) }
        guard sha.finalize().map({ String(format: "%02x", $0) }).joined() == sum else { throw ControlError("The downloaded voice was damaged, so it was thrown away. Try again.") }
        let fm = FileManager.default, work = parent.appendingPathComponent("new-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar"); p.arguments = ["-xjf", file.path, "-C", work.path]
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ControlError("The voice could not be unpacked. Is the disk full?") }
        try? fm.removeItem(at: folder)
        try fm.moveItem(at: work.appendingPathComponent(name), to: folder)
    }
}

// MARK: Cloud voice

/// Google's voices, with the user's own Gemini key.
struct CloudTalker: Talker {
    static let model = "gemini-3.8-flash-lite-tts"
    static let voices = ["Kore", "Puck", "Zephyr", "Charon", "Leda", "Fenrir"]
    let keys: [String], voice: String
    var base = "https://generativelanguage.googleapis.com"

    func sound(_ text: String, cancelled: @escaping @Sendable () -> Bool) async throws -> Sound {
        guard !keys.isEmpty else { throw ControlError("The cloud voice needs a Gemini key.") }
        let said: [String: Any] = ["type": "text", "text": text, "annotations": [["type": "speech_metadata", "style": "warm, relaxed and conversational"]]]
        let body: [String: Any] = ["model": Self.model, "store": false, "input": [["type": "user_input", "content": [said]]],
                                   "response_format": ["type": "audio"], "generation_config": ["speech_config": [["voice": voice]]]]
        var problem = "The cloud voice did not answer."
        for key in keys {
            var r = URLRequest(url: URL(string: base + "/v1beta/interactions")!, timeoutInterval: 25)
            r.httpMethod = "POST"
            r.setValue(key, forHTTPHeaderField: "x-goog-api-key"); r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (d, resp) = try await URLSession.shared.data(for: r)
            let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 {
                let all = (j["steps"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "model_output" }.flatMap { $0["content"] as? [[String: Any]] ?? [] }
                guard let a = all.last(where: { $0["type"] as? String == "audio" })?["data"] as? String, let raw = Data(base64Encoded: a) else { throw ControlError("The cloud voice sent no sound.") }
                return Self.decode(raw)
            }
            let why = ((j["error"] as? [String: Any])?["message"] as? String).map { String($0.prefix(160)) } ?? "error \(code)"
            problem = code == 429 ? "The cloud voice reached its limit." : "The cloud voice failed: \(why)"
            // Another key can only help when this one was refused or used up.
            guard [400, 401, 403, 429].contains(code) else { break }
        }
        throw ControlError(problem)
    }

    /// 16-bit mono, either a WAV file or bare samples at 24 kHz.
    static func decode(_ d: Data) -> Sound {
        let b = [UInt8](d)
        func u32(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24 }
        var start = 0, end = b.count, rate = 24000
        if b.count > 44, b[0...3].elementsEqual("RIFF".utf8) {
            var i = 12
            while i + 8 <= b.count {
                let size = u32(i + 4)
                if b[i..<i + 4].elementsEqual("fmt ".utf8), i + 16 <= b.count { rate = u32(i + 12) }
                if b[i..<i + 4].elementsEqual("data".utf8) { start = i + 8; end = min(b.count, size > 0 ? start + size : b.count); break }
                i += 8 + max(0, size) + size % 2
            }
        }
        var out: [Float] = []; out.reserveCapacity((end - start) / 2)
        var i = start
        while i + 1 < end { out.append(Float(Int16(bitPattern: UInt16(b[i]) | UInt16(b[i + 1]) << 8)) / 32768); i += 2 }
        return Sound(samples: out, rate: Double(rate))
    }
}
