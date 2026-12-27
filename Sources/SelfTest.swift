import AppKit
import SwiftUI

/// `Deskhand --selftest rules | gemini-mock <url> | render <folder> | local <url> <model> [fast] [list]`. Never touches the mouse, keyboard or your keys.
@MainActor
enum SelfTest {
    static func run(_ argv: [String]) async -> Bool {
        let a = Array(argv.drop { $0 != "--selftest" }.dropFirst())
        do {
            switch a.first {
            case "rules": return testRules()
            case "gemini-mock": return try await drive(GeminiBrain(keys: ["bad-key", "test-key"], model: "gemini-helium", thinking: "low", base: a[1]), rounds: 12)
            case "local": return try await drive(LocalBrain(base: a[1], model: a[2], fast: a.contains("fast")), rounds: a.contains("list") ? 1 : 3, list: a.contains("list"))
            case "render": render(to: a[1]); return true
            case "perms": // launch with `open` so macOS judges the app itself, not the terminal
                try "accessibility=\(MacControl.canControl) screen=\(MacControl.canSee) version=\(Updater.version)".write(toFile: a[1], atomically: true, encoding: .utf8); return true
            case "keys":
                let s = KeyStore(file: FileManager.default.temporaryDirectory.appendingPathComponent("deskhand-test-\(getpid())/k.json"))
                defer { try? FileManager.default.removeItem(at: s.file.deletingLastPathComponent()) }
                try s.save(["a"]); try s.save(["a", "b"])
                let mode = (try FileManager.default.attributesOfItem(atPath: s.file.path)[.posixPermissions] as? Int) ?? 0
                let ok = s.load() == ["a", "b"] && mode == 0o600
                print(ok ? "PASS" : "FAIL", "key file, mode", String(mode, radix: 8)); return ok
            case "update": // <api url> <app to replace>: the same code as the button, against a test server
                let app = URL(fileURLWithPath: a[2])
                let r = try await Updater.latest(api: a[1], repo: "test/test")
                try await Updater.install(r, over: app, current: Updater.version)
                print("installed", NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] ?? "?"); return true
            default: print("unknown test"); return false
            }
        } catch { print("FAIL: \(error.localizedDescription)"); return false }
    }

    /// Draws the windows to PNG files, for checking the layout.
    static func render(to dir: String) {
        _ = NSApplication.shared
        let settings = AppSettings(loadKeys: false)
        func shot(_ name: String, _ size: NSSize?, _ view: some View) {
            let h = NSHostingView(rootView: view)
            h.appearance = NSAppearance(named: .aqua)
            h.setFrameSize(size ?? h.fittingSize)
            let w = NSWindow(contentRect: h.frame, styleMask: [.titled], backing: .buffered, defer: false)
            w.contentView = h; w.layoutIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            let rep = h.bitmapImageRepForCachingDisplay(in: h.bounds)!
            h.cacheDisplay(in: h.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir + "/\(name).png"))
        }
        shot("main", NSSize(width: 480, height: 540), MainView(agent: Agent(settings: settings), settings: settings, voice: Voice()))
        let provider = settings.provider
        settings.provider = "gemini"; shot("gemini", nil, SettingsView(settings: settings))
        settings.provider = "local"; shot("local", nil, SettingsView(settings: settings))
        settings.provider = provider
        if let orb = OrbRenderer.make() {
            for (name, size, t, e) in [("orb", 660, Float(4), Float(0.3)), ("orb-lively", 660, 9, 1), ("orb-small", 80, 4, 0.6)] {
                guard let (img, ms) = orb.still(size: size, at: t, energy: e) else { print("orb FAIL"); continue }
                print(name, String(format: "%.2f ms per frame on the GPU", ms))
                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir + "/\(name).png"))
            }
        } else { print("orb FAIL: no renderer") }
        let q = QuickState(); q.open = true
        shot("quick", nil, QuickView(state: q, submit: {}, openChat: {}, close: {}))
        q.asked = "What is 18% of 240?"; q.answer = "18% of 240 is 43.2."
        shot("quick-answer", nil, QuickView(state: q, submit: {}, openChat: {}, close: {}))
        let a = Agent(settings: settings)
        a.approval = "Click “Send”\n“Send” may be hard to undo"; shot("approve", nil, HUDView(agent: a))
        a.approval = nil; a.question = "Which Anna should I write to?"; shot("question", nil, HUDView(agent: a))
        a.question = nil; a.phase = .paused; a.status = "Paused: you moved the mouse"; shot("paused", nil, HUDView(agent: a))
    }

    static func testRules() -> Bool {
        var ok = true
        func info(_ role: String = "AXButton", _ label: String = "", _ app: String = "com.apple.Safari", _ sub: String = "") -> UIElementInfo {
            UIElementInfo(role: role, subrole: sub, label: label, app: app)
        }
        func expect(_ kind: String, _ name: String, _ g: Gate) {
            let got: String
            switch g { case .allow: got = "allow"; case .confirm: got = "confirm"; case .refuse: got = "refuse" }
            if got != kind { ok = false }
            print(got == kind ? "ok  " : "FAIL", name, "->", got)
        }
        let plain = info("AXTextField")
        expect("allow", "click Search", Safety.check("click", [:], target: info("AXButton", "Search"), focus: plain))
        expect("confirm", "click Send", Safety.check("click", [:], target: info("AXButton", "Send"), focus: plain))
        expect("confirm", "click Verwijderen", Safety.check("click", [:], target: info("AXButton", "Verwijderen"), focus: plain))
        expect("allow", "click Sender (not Send)", Safety.check("click", [:], target: info("AXButton", "Sender"), focus: plain))
        expect("confirm", "drag onto Trash", Safety.check("drag_and_drop", [:], target: info("AXDockItem", "Trash", "com.apple.dock"), focus: plain))
        expect("confirm", "settings switch", Safety.check("click", [:], target: info("AXSwitch", "Wi-Fi", Safety.settings), focus: plain))
        expect("refuse", "type in password field", Safety.check("type", ["text": "x"], target: nil, focus: info("AXTextField", "", "a", "AXSecureTextField")))
        expect("confirm", "type in Terminal", Safety.check("type", ["text": "ls"], target: nil, focus: info("AXTextArea", "", "com.apple.Terminal")))
        expect("allow", "type in Safari field", Safety.check("type", ["text": "hi", "press_enter": true], target: nil, focus: plain))
        expect("confirm", "Return in Messages", Safety.check("press_key", ["key": "Enter"], target: nil, focus: info("AXTextField", "", "com.apple.MobileSMS")))
        expect("confirm", "newline inside text, Messages", Safety.check("type", ["text": "hi\n"], target: nil, focus: info("AXTextField", "", "com.apple.MobileSMS")))
        expect("confirm", "cmd+backspace", Safety.check("hotkey", ["keys": ["Meta", "Backspace"]], target: nil, focus: plain))
        expect("confirm", "cmd+enter as string", Safety.check("press_key", ["key": "cmd+enter"], target: nil, focus: plain))
        expect("allow", "cmd+c", Safety.check("hotkey", ["keys": ["cmd", "c"]], target: nil, focus: plain))
        return ok
    }

    /// A drawn fake dialog with one blue button centred at about x=700 y=750.
    static func drive(_ b: Brain, rounds: Int, list: Bool = false) async throws -> Bool {
        let img = NSImage(size: NSSize(width: 1000, height: 640), flipped: true) { r in
            NSColor.white.setFill(); r.fill()
            ("Welcome to the demo app" as NSString).draw(at: NSPoint(x: 300, y: 150), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 34)])
            NSColor.systemBlue.setFill(); NSRect(x: 600, y: 440, width: 200, height: 80).fill()
            ("Continue" as NSString).draw(at: NSPoint(x: 640, y: 462), withAttributes: [.font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor.white])
            return true
        }
        let data = NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: b.wantsPNG ? .png : .jpeg, properties: [:])!
        let o = Observation(image: data, elements: "Frontmost app: Demo" + (list ? "\nButton \"Help\" x=80 y=60\nButton \"Continue\" x=700 y=750\nButton \"Cancel\" x=300 y=750" : ""))
        var hit = false
        var start = Date()
        var r = try await b.ask("Click the Continue button once. When that is done, say you are finished.", o)
        for i in 1...rounds {
            print("round \(i) (\(Int(Date().timeIntervalSince(start)))s):", r.calls.map { "\($0.name) \($0.args)" }, r.text)
            if r.calls.isEmpty { break }
            for c in r.calls where c.name == "click" {
                if let x = c.args["x"] as? NSNumber, let y = c.args["y"] as? NSNumber, (600...800).contains(x.intValue), (687...813).contains(y.intValue) { hit = true }
            }
            start = Date()
            r = try await b.report(r.calls.map { ToolResult(call: $0, note: "done", acknowledged: $0.args["safety_decision"] != nil) }, o)
        }
        print(hit ? "PASS: clicked inside the button" : "FAIL: never clicked the button")
        return hit
    }
}
