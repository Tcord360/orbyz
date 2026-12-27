import Foundation

enum Gate: Equatable { case allow, confirm(String), refuse(String) }

/// Local rules, applied to every model. They do not depend on the model behaving well.
enum Safety {
    static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
                                         "net.kovidgoyal.kitty", "org.alacritty", "com.apple.ScriptEditor2"]
    static let chats: Set<String> = ["com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "net.whatsapp.WhatsApp", "com.hnc.Discord",
                                     "ru.keepcoder.Telegram", "org.telegram.desktop", "org.whispersystems.signal-desktop",
                                     "com.microsoft.teams2", "com.apple.mail"]
    static let vaults: Set<String> = ["com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password", "com.bitwarden.desktop"]
    static let settings = "com.apple.systempreferences"

    static let risky = try! NSRegularExpression(pattern: "\\b(" + [
        "send", "post", "publish", "submit", "share", "reply", "tweet", "delete", "remove", "erase", "trash", "empty", "discard", "buy",
        "purchase", "pay", "place order", "order", "checkout", "check out", "subscribe", "unsubscribe", "transfer", "book", "confirm",
        "install", "uninstall", "allow", "agree", "accept", "authori[sz]e", "approve", "sign out", "log out", "shut down", "restart",
        "reset", "create account", "sign up", "overwrite", "replace", "don[’']t save",
        // Dutch, German, French, Spanish
        "verzend(en)?", "verstuur", "versturen", "plaats(en)?", "verwijder(en)?", "wis(sen)?", "koop", "kopen", "betaal", "betalen",
        "bestel(len)?", "bevestig(en)?", "akkoord", "sta toe", "delen", "senden", "löschen", "kaufen", "bezahlen", "bestellen",
        "zustimmen", "envoyer", "supprimer", "acheter", "payer", "commander", "accepter", "enviar", "eliminar", "borrar", "comprar",
        "pagar", "aceptar"].joined(separator: "|") + ")\\b", options: .caseInsensitive)

    static func isRisky(_ label: String) -> Bool {
        label.count <= 80 && risky.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil
    }

    private static let money = try! NSRegularExpression(pattern: "\\b(buy|purchase|pay|order|check ?out|subscribe|transfer|koop|kopen|betaal|betalen|bestel(len)?|kaufen|bezahlen|bestellen|acheter|payer|commander|comprar|pagar)\\b", options: .caseInsensitive)
    /// Asked even when the user switched the warnings off: money and passwords.
    static func alwaysAsks(target: UIElementInfo?, focus: UIElementInfo) -> Bool {
        if vaults.contains(target?.app ?? "") || vaults.contains(focus.app) || focus.subrole == "AXSecureTextField" { return true }
        guard let l = target?.label, l.count <= 80 else { return false }
        return money.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)) != nil
    }

    static func check(_ name: String, _ args: [String: Any], target: UIElementInfo?, focus: UIElementInfo) -> Gate {
        if ["wait", "take_screenshot", "move", "scroll"].contains(name) { return .allow }
        let app = target?.app.isEmpty == false ? target!.app : focus.app
        let typing = ["type", "press_key", "hotkey", "key_down"].contains(name)
        let secure = focus.subrole == "AXSecureTextField"

        if name == "type", secure {
            return .refuse("This is a password field. Never type passwords. Use ask_user to ask the user to type it themselves, then continue.")
        }
        if vaults.contains(app) { return .confirm("It wants to act in your password manager") }

        if let t = target {
            if isRisky(t.label) { return .confirm("“\(t.label)” may be hard to undo") }
            if t.app == settings, ["AXCheckBox", "AXSwitch", "AXPopUpButton", "AXRadioButton"].contains(t.role) {
                return .confirm("It wants to change a system setting")
            }
        }
        guard typing else { return .allow }

        var keys = (args["keys"] as? [String]) ?? []
        for k in ["key", "keys"] { if let s = args[k] as? String { keys += s == "+" ? [s] : s.split(separator: "+").map(String.init) } }
        let set = Set(keys.map(MacControl.normalise))
        let text = args["text"] as? String ?? ""
        let enter = set.contains("return") || (args["press_enter"] as? Bool) == true || text.contains(where: \.isNewline)

        if terminals.contains(app) { return .confirm("It wants to type in a terminal, which can run any command") }
        if enter, secure { return .confirm("It wants to submit a password") }
        if enter, chats.contains(app) { return .confirm("Pressing Return here may send a message") }
        if enter, focus.role == "AXTextArea", !["com.apple.TextEdit", "com.apple.Notes"].contains(app) {
            return .confirm("Pressing Return here may send or post the text")
        }
        if set.contains("cmd") {
            if set.contains("return") { return .confirm("⌘Return often sends or submits") }
            if set.contains("delete") || set.contains("forwarddelete") { return .confirm("⌘Delete can delete files or messages") }
            if set.isSuperset(of: ["shift", "q"]) { return .confirm("This shortcut logs you out") }
            if set.isSuperset(of: ["shift", "d"]), app == "com.apple.mail" { return .confirm("This shortcut sends the email") }
        }
        return .allow
    }
}
