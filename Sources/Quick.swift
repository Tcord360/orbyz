import AppKit

/// "Open Safari" needs no AI: it is understood here, at once and for free. Anything less obvious goes to the model.
enum Quick {
    private static let verbs: [(String, String)] = [
        ("switch to", "open_app"), ("open", "open_app"), ("launch", "open_app"), ("go to", "open_url"), ("ga naar", "open_url"),
        ("quit", "quit_app"), ("hide", "hide_app"), ("minimize", "hide_app"), ("minimise", "hide_app"), ("verberg", "hide_app"), ("minimaliseer", "hide_app")]
    private static let sites = ["youtube": "youtube.com", "gmail": "mail.google.com", "google": "google.com", "netflix": "netflix.com", "github": "github.com", "wikipedia": "wikipedia.org"]
    private static let before = ["hey orbyz", "orbyz", "please", "can you", "could you", "kun je", "kan je"], after = ["please", "for me", "alsjeblieft", "voor mij", "app"]

    static func parse(_ text: String, apps: [String: String]) -> ToolCall? {
        var t = text.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?")))
        guard t.count < 60 else { return nil }
        while let b = before.first(where: { t.hasPrefix($0 + " ") || t.hasPrefix($0 + ", ") }) { t = String(t.dropFirst(b.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ,")) }
        while let a = after.first(where: { t.hasSuffix(" " + $0) }) { t = String(t.dropLast(a.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ,")) }
        guard let (verb, tool) = verbs.first(where: { t.hasPrefix($0.0 + " ") }) else { return nil }
        var name = String(t.dropFirst(verb.count + 1))
        for the in ["the ", "de ", "het "] where apps[name] == nil && name.hasPrefix(the) { name = String(name.dropFirst(the.count)) }
        if tool != "open_url", let app = apps[name] { return ToolCall(id: "quick", name: tool, args: ["app_name": app]) }
        guard tool == "open_url" || verb == "open" else { return nil }
        let site = sites[name] ?? name
        guard site.range(of: #"^([a-z0-9-]+\.)+(com|org|net|nl|be|de|eu|io|dev|ai|app|co\.uk)$"#, options: .regularExpression) != nil else { return nil }
        return ToolCall(id: "quick", name: "open_url", args: ["url": "https://" + site])
    }

    /// Installed apps, by their English name and the name shown in Finder.
    static func apps() -> [String: String] {
        let fm = FileManager.default
        var found: [String: String] = [:]
        for dir in ["/System/Applications", "/System/Applications/Utilities", "/Applications", "/Applications/Utilities", NSHomeDirectory() + "/Applications", "/System/Volumes/Preboot/Cryptexes/App/System/Applications"] {
            for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".app") {
                let name = String(f.dropLast(4))
                found[name.lowercased()] = name
                found[fm.displayName(atPath: dir + "/" + f).replacingOccurrences(of: ".app", with: "").lowercased()] = name
            }
        }
        found["finder"] = "Finder"
        if let s = found["system settings"] { found["settings"] = found["settings"] ?? s }
        return found
    }
}
