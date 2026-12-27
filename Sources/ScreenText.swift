import AppKit
import Vision

/// Reads the words on a screenshot on this Mac, with where they are (0 to 1000).
enum ScreenText {
    struct Word { let text: String; let x: Int, y: Int }

    /// After an install macOS prepares its text recognition, which can take a minute. Until then Orbyz uses screenshots.
    @MainActor private(set) static var ready = false
    @MainActor private static var preparing = false
    @MainActor static func prepare() {
        guard !ready, !preparing else { return }
        preparing = true
        Task.detached(priority: .utility) {
            // A real word, so that every part of it gets loaded.
            let word = NSImage(size: NSSize(width: 300, height: 80), flipped: false) { r in
                NSColor.white.setFill(); r.fill()
                ("Hello Orbyz" as NSString).draw(at: NSPoint(x: 20, y: 20), withAttributes: [.font: NSFont.systemFont(ofSize: 32), .foregroundColor: NSColor.black])
                return true
            }
            if let i = word.cgImage(forProposedRect: nil, context: nil, hints: nil) { _ = read(i) }
            await MainActor.run { ready = true; preparing = false }
        }
    }

    static func read(_ image: CGImage) -> [Word] {
        let r = VNRecognizeTextRequest()
        r.recognitionLevel = .accurate; r.usesLanguageCorrection = false
        let can = (try? r.supportedRecognitionLanguages()) ?? []
        let mine = Locale.preferredLanguages.compactMap { l in can.first { $0.hasPrefix(l.prefix(2)) } }
        r.recognitionLanguages = mine.contains { $0.hasPrefix("en") } ? mine : mine + ["en-US"]
        try? VNImageRequestHandler(cgImage: image).perform([r])
        return (r.results ?? []).compactMap { o in
            guard let t = o.topCandidates(1).first, t.confidence > 0.3 else { return nil }
            return Word(text: String(t.string.prefix(120)), x: Int(o.boundingBox.midX * 1000), y: Int((1 - o.boundingBox.midY) * 1000))
        }.sorted { ($0.y / 8, $0.x) < ($1.y / 8, $1.x) }
    }

    /// The controls, then the words that are not already in there.
    static func merge(_ controls: String, _ words: [Word], limit: Int = 90) -> (text: String, enough: Bool) {
        let known = controls.lowercased()
        let new = words.filter { $0.text.count > 1 && !known.contains("\"" + $0.text.lowercased() + "\"") }
        var out = controls
        if !new.isEmpty { out += "\nText (x,y):\n" + new.prefix(limit).map { "\($0.x),\($0.y) \($0.text)" }.joined(separator: "\n") }
        if new.count > limit { out += "\n(\(new.count - limit) more lines not shown)" }
        return (out, words.count >= 8)
    }
}
