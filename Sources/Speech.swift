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
        self.done = done; waiting = 0; made = false; firstSound = nil; seconds = 0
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
        waiting += 1; seconds += Double(s.samples.count) / s.rate
        node.scheduleBuffer(b, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, mine == self.run else { return }
                self.waiting -= 1
                if self.made, self.waiting == 0 { self.finish(nil, "") }
            }
        }
        if !node.isPlaying { node.play() }
    }

    private func finish(_ error: String?, _ rest: String) {
        let d = done
        stop()
        d?(error, rest)
    }
    func stop() {
        run += 1; done = nil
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
            Engine.queue.async { c.resume(with: Result { try Engine.speak(text, lang, sid, cancelled) }) }
        }
    }
    /// Loads the voice ahead of time, so the first answer starts quickly.
    static func warm() { if VoiceModel.installed { Engine.queue.async { _ = try? Engine.load() } } }
    static func unload() { Engine.queue.async { Engine.unload() } }

    /// Only used on its own queue.
    private enum Engine {
        static let queue = DispatchQueue(label: "voice", qos: .userInitiated)
        nonisolated(unsafe) private static var tts: OpaquePointer?
        nonisolated(unsafe) private static var lib: UnsafeMutableRawPointer?
        nonisolated(unsafe) private static var used = Date()

        private static func f<T>(_ name: String, _ t: T.Type) throws -> T {
            if lib == nil { lib = dlopen(Bundle.main.bundlePath + "/Contents/Frameworks/libsherpa-onnx-c-api.dylib", RTLD_NOW | RTLD_LOCAL) }
            guard let lib, let p = dlsym(lib, name) else { throw ControlError("The local voice engine could not start.") }
            return unsafeBitCast(p, to: t)
        }
        static func load() throws -> OpaquePointer {
            used = Date()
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
            c.model.num_threads = 4; c.model.provider = s("cpu"); c.max_num_sentences = 1; c.silence_scale = 0.2
            guard let t = create(&c) else { throw ControlError("The local voice could not be loaded. Delete it in Settings and download it again.") }
            tts = t
            rest()
            return t
        }
        static func speak(_ text: String, _ lang: String, _ sid: Int32, _ cancelled: @escaping @Sendable () -> Bool) throws -> Sound {
            if cancelled() { throw CancellationError() }
            let t = try load()
            let make = try f("SherpaOnnxOfflineTtsGenerateWithConfig", (@convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<SherpaOnnxGenerationConfig>?,
                SherpaOnnxGeneratedAudioProgressCallbackWithArg?, UnsafeMutableRawPointer?) -> UnsafePointer<SherpaOnnxGeneratedAudio>?).self)
            let drop = try f("SherpaOnnxDestroyOfflineTtsGeneratedAudio", (@convention(c) (UnsafePointer<SherpaOnnxGeneratedAudio>?) -> Void).self)
            var g = SherpaOnnxGenerationConfig()
            g.sid = sid; g.speed = 1.1; g.num_steps = 8; g.silence_scale = 0.2
            let out = "{\"lang\":\"\(lang)\"}".withCString { extra in g.extra = extra; return make(t, text, &g, nil, nil) }
            used = Date()
            guard let out, out.pointee.n > 0, let p = out.pointee.samples else { throw ControlError("The local voice made no sound.") }
            defer { drop(out) }
            return Sound(samples: Array(UnsafeBufferPointer(start: p, count: Int(out.pointee.n))), rate: Double(out.pointee.sample_rate))
        }
        /// Gives the memory back after five quiet minutes.
        private static func rest() {
            queue.asyncAfter(deadline: .now() + 60) { if tts == nil { return }; if Date().timeIntervalSince(used) > 300 { unload() } else { rest() } }
        }
        static func unload() {
            guard let t = tts, let drop = try? f("SherpaOnnxDestroyOfflineTts", (@convention(c) (OpaquePointer?) -> Void).self) else { return }
            drop(t); tts = nil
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
