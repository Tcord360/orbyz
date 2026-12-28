import Foundation
import Security

final class AppSettings: ObservableObject {
    private let d: UserDefaults
    @Published var provider: String { didSet { d.set(provider, forKey: "provider") } }
    @Published var geminiModel: String { didSet { d.set(geminiModel, forKey: "geminiModel") } }
    /// The model that works on the Mac, or "" for the same one.
    @Published var macModel: String { didSet { d.set(macModel, forKey: "macModel") } }
    @Published var thinking: String { didSet { d.set(thinking, forKey: "thinking") } }
    @Published var localBase: String { didSet { d.set(localBase, forKey: "localBase") } }
    @Published var localModel: String { didSet { d.set(localModel, forKey: "localModel") } }
    @Published var localFast: Bool { didSet { d.set(localFast, forKey: "localFast") } }
    @Published var askEveryStep: Bool { didSet { d.set(askEveryStep, forKey: "askEveryStep"); if askEveryStep, noWarnings { noWarnings = false } } }
    /// Sends, deletes and so on without asking first. Money and passwords are still asked about.
    @Published var noWarnings: Bool { didSet { d.set(noWarnings, forKey: "noWarnings"); if noWarnings, askEveryStep { askEveryStep = false } } }
    /// The orb listens as soon as it opens, and has no text field.
    @Published var voiceMode: Bool { didSet { d.set(voiceMode, forKey: "voiceMode") } }
    /// With voiceMode: the microphone stays on for as long as the orb is open.
    @Published var alwaysListen: Bool { didSet { d.set(alwaysListen, forKey: "alwaysListen") } }
    /// Only in the menu bar, not in the Dock or the app switcher.
    @Published var hideDock: Bool { didSet { d.set(hideDock, forKey: "hideDock") } }
    /// The orb never leaves by itself, only when the user closes it or says goodbye.
    @Published var stayOpen: Bool { didSet { d.set(stayOpen, forKey: "stayOpen") } }
    /// With voiceMode: the user can talk through an answer.
    @Published var interrupt: Bool { didSet { d.set(interrupt, forKey: "interrupt") } }
    /// Send the screen as text, and a picture only when that is not enough.
    @Published var textFirst: Bool { didSet { d.set(textFirst, forKey: "textFirst"); if textFirst { Task { @MainActor in ScreenText.prepare() } } } }
    @Published var speechLanguage: String { didSet { d.set(speechLanguage, forKey: "speechLanguage") } }
    @Published var voiceEngine: VoiceEngine { didSet { d.set(voiceEngine.rawValue, forKey: "voiceEngine") } }
    @Published var localVoice: Int { didSet { d.set(localVoice, forKey: "localVoice") } }
    @Published var cloudVoice: String { didSet { d.set(cloudVoice, forKey: "cloudVoice") } }
    @Published var showSettings = false // not saved
    @Published var speakReplies: Bool { didSet { d.set(speakReplies, forKey: "speakReplies") } }
    @Published var shortcut: Shortcut { didSet { d.set(try? JSONEncoder().encode(shortcut), forKey: "shortcut") } }
    @Published private(set) var keys: [String]

    init(loadKeys: Bool = true, defaults: UserDefaults = .standard) {
        d = defaults
        provider = d.string(forKey: "provider") ?? "gemini"
        geminiModel = d.string(forKey: "geminiModel") ?? "gemini-helium"
        macModel = d.string(forKey: "macModel") ?? ""
        thinking = d.string(forKey: "thinking") ?? "low"
        localBase = d.string(forKey: "localBase") ?? "http://127.0.0.1:1234/v1"
        localModel = d.string(forKey: "localModel") ?? ""
        localFast = d.bool(forKey: "localFast")
        noWarnings = d.bool(forKey: "noWarnings")
        askEveryStep = d.bool(forKey: "askEveryStep")
        voiceMode = d.bool(forKey: "voiceMode")
        alwaysListen = d.bool(forKey: "alwaysListen")
        voiceEngine = d.string(forKey: "voiceEngine").flatMap(VoiceEngine.init) ?? .mac
        localVoice = min(max(d.integer(forKey: "localVoice"), 0), LocalTalker.voices.count - 1)
        cloudVoice = d.string(forKey: "cloudVoice") ?? "Kore"
        textFirst = d.bool(forKey: "textFirst")
        hideDock = d.bool(forKey: "hideDock")
        stayOpen = d.bool(forKey: "stayOpen")
        interrupt = d.bool(forKey: "interrupt")
        speechLanguage = d.string(forKey: "speechLanguage") ?? ""
        speakReplies = d.bool(forKey: "speakReplies")
        shortcut = d.data(forKey: "shortcut").flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) } ?? .standard
        keys = loadKeys ? KeyStore().loadOrMigrate() : []
    }

    var talker: Talker? {
        switch voiceEngine {
        case .mac: return nil
        case .local: return VoiceModel.installed ? LocalTalker(voice: localVoice, language: speechLanguage == "auto" ? "" : speechLanguage) : nil
        case .cloud: return CloudTalker(keys: keys, voice: cloudVoice)
        }
    }

    /// Returns an error message if saving failed.
    func addKey(_ k: String) -> String? {
        let k = k.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty, !keys.contains(k) else { return nil }
        return save(keys + [k])
    }
    func removeKey(_ k: String) -> String? { save(keys.filter { $0 != k }) }
    private func save(_ new: [String]) -> String? {
        do { try KeyStore().save(new) } catch { return error.localizedDescription }
        keys = new
        return nil
    }

    var brainName: String { provider == "gemini" ? geminiModel : (localModel.isEmpty ? "no local model chosen" : localModel) }
    /// False when a "local" server is really another machine, because screenshots would leave this Mac.
    var localIsThisMac: Bool { ["127.0.0.1", "localhost", "::1", "[::1]"].contains(URL(string: LocalBrain.clean(localBase))?.host ?? "") }

    func makeBrain() -> Brain {
        provider == "gemini" ? GeminiBrain(keys: keys, model: geminiModel, thinking: thinking, textFirst: textFirst, free: noWarnings, worker: macModel) : LocalBrain(base: localBase, model: localModel, fast: localFast, textFirst: textFirst, free: noWarnings)
    }
}

/// Keys live in a file that only this user account can read. The Keychain ties an item to one exact build of an app
/// without a paid Apple developer account, so it would ask for the login password again after every update.
struct KeyStore {
    var file = URL.applicationSupportDirectory.appendingPathComponent("Deskhand/gemini-keys.json")

    func load() -> [String]? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode([String].self, from: data)
    }

    func save(_ keys: [String]) throws {
        let dir = file.deletingLastPathComponent(), fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Created private from the start, then swapped in, so the key is never readable by others or half written.
        let tmp = dir.appendingPathComponent(UUID().uuidString)
        guard fm.createFile(atPath: tmp.path, contents: try JSONEncoder().encode(keys), attributes: [.posixPermissions: 0o600])
        else { throw ControlError("The key file could not be written.") }
        guard rename(tmp.path, file.path) == 0 else { try? fm.removeItem(at: tmp); throw ControlError("The key file could not be written.") }
        var f = file, v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? f.setResourceValues(v)
    }

    /// First run after version 1.0: move the keys out of the Keychain. macOS asks for permission one last time.
    func loadOrMigrate() -> [String] {
        if let keys = load() { return keys }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Deskhand", kSecAttrAccount as String: "gemini-keys"]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &out)
        let keys = (out as? Data).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        // Written even when empty or refused, so the question never comes back.
        let saved = (try? save(keys)) != nil
        if status == errSecSuccess, saved, load() == keys { SecItemDelete(q as CFDictionary) }
        return keys
    }
}
