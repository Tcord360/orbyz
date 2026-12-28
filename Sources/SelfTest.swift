import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

/// `Orbyz --selftest rules | gemini-mock <url> | render <folder> | local <url> <model> [fast] [list]`. Never touches the mouse, keyboard or your keys.
@MainActor
enum SelfTest {
    static func run(_ argv: [String]) async -> Bool {
        let a = Array(argv.drop { $0 != "--selftest" }.dropFirst())
        do {
            switch a.first {
            case "rules": return testRules()
            case "gemini-mock": return try await drive(GeminiBrain(keys: ["bad-key", "test-key"], model: "gemini-helium", thinking: "low", base: a[1]), rounds: 12)
            case "gemini-text": return try await drive(GeminiBrain(keys: ["test-key"], model: "gemini-helium", thinking: "low", base: a[1], textFirst: true), rounds: 12, list: true)
            case "local": return try await drive(LocalBrain(base: a[1], model: a[2], fast: a.contains("fast")), rounds: a.contains("list") ? 1 : 3, list: a.contains("list"))
            case "close": return closeButton(to: a[1])
            case "render": render(to: a[1]); return true
            case "perms": // launch with `open` so macOS judges the app itself, not the terminal
                try "accessibility=\(MacControl.canControl) screen=\(MacControl.canSee) version=\(Updater.version)".write(toFile: a[1], atomically: true, encoding: .utf8); return true
            case "settle": // how long a step waits before the model sees the screen; only looks
                let mac = MacControl(); var out = ""; let p = Date(); await ScreenText.prepare()
                while await !ScreenText.ready { try await Task.sleep(nanoseconds: 50_000_000) }
                out += String(format: "ready after %.1f\n", Date().timeIntervalSince(p))
                for _ in 0..<3 {
                    let t = Date(); try await mac.settle(after: "click"); let w = Date().timeIntervalSince(t)
                    let f = try await mac.aim(); async let l = Task.detached { mac.describeScreen(limit: 70) }.value
                    let i = try await mac.screenshot(f, maxWidth: 1440, png: true); _ = await l
                    out += String(format: "wait %.2f, look %.2f, %d KB\n", w, Date().timeIntervalSince(t) - w, i.count / 1000)
                }
                let t = Date(), f = try await mac.aim(), big = try await mac.capture(f, width: min(mac.bounds.width * 2, 2560)), w = ScreenText.read(big)
                let list = mac.describeScreen(limit: 70), (text, enough) = ScreenText.merge(list, w)
                // As it was before: a rough count, with one token per digit or sign and one per five letters of a word.
                func size(_ s: String) -> Int { s.split(separator: " ").reduce(0) { n, w in let l = w.filter(\.isLetter).count; return n + (l + 4) / 5 + w.count - l } }
                let known = list.lowercased(), rest = w.filter { $0.text.count > 1 && !known.contains("\"" + $0.text.lowercased() + "\"") }.prefix(90)
                out += "size \(size(list + rest.map { "\n\($0.x),\($0.y) \($0.text)" }.joined())) -> \(size(text))\n"
                out += String(format: "as text %.2f, %d words found, %d characters, enough %@\n", Date().timeIntervalSince(t), w.count, text.count, "\(enough)")
                try out.write(toFile: a[1], atomically: true, encoding: .utf8); return true
            case "languages": // <result> <recordings>: which language wins
                var out = ""
                for f in a.dropFirst(2) {
                    let t = Date(), r = try AVAudioFile(forReading: URL(fileURLWithPath: f)), b = AVAudioPCMBuffer(pcmFormat: r.processingFormat, frameCapacity: AVAudioFrameCount(r.length))!
                    try r.read(into: b)
                    let e = await Voice.read([b], in: "en-US"), n = await Voice.read([b], in: "nl-NL"), w = e.score >= n.score ? e : n
                    let good = w.language.hasPrefix((f as NSString).lastPathComponent.prefix(2))
                    out += (good ? "ok   " : "FAIL ") + (f as NSString).lastPathComponent + String(format: " %.1f s  en %.2f “%@”  nl %.2f “%@”\n", Date().timeIntervalSince(t), e.score, e.text, n.score, n.text)
                }
                try out.write(toFile: a[1], atomically: true, encoding: .utf8); return true
            case "blender": // <scripts folder>: runs good and bad scripts for real, opens nothing
                guard Blender.app != nil else { print("skipped: no Blender"); return true }
                let b = Blender(), car = try String(contentsOfFile: a[1] + "/car.py", encoding: .utf8); b.folder = URL(fileURLWithPath: a[1] + "/models"); var turn = 0
                let f = try await b.make("a small red car", change: false) { _, ask in turn += 1; return turn == 1 ? "```python\nimport bpy\nbpy.ops.nope.nope()\n```" : ask.contains("nope") && ask.contains("Error") ? "Here:\n```python\n\(car)\n```" : "" }
                let g = try await b.make("bigger wheels", change: true) { _, ask in ask.contains("Wheel") ? car : "" }
                let spy = "import bpy, os, socket\nbpy.ops.mesh.primitive_cube_add()\nbad = []\ndef t(n, f):\n    try:\n        f(); bad.append(n)\n    except Exception: pass\nt('read', lambda: os.listdir('\(NSHomeDirectory())/Library/Application Support/Deskhand'))\nt('write', lambda: open('\(NSHomeDirectory())/orbyz-test.txt', 'w'))\nt('net', lambda: socket.create_connection(('1.1.1.1', 443), 3))\nif bad: raise RuntimeError('Error: allowed ' + str(bad))"
                let (safe, why) = try await b.run(spy, to: b.folder.appendingPathComponent("spy.blend"))
                let (empty, _) = try await b.run("import bpy", to: b.folder.appendingPathComponent("empty.blend"))
                let ok = turn == 2 && f != g && FileManager.default.fileExists(atPath: g.path) && safe && !empty
                print(ok ? "PASS" : "FAIL", "repaired \(turn == 2), files \(f.lastPathComponent), \(g.lastPathComponent), fenced in \(safe) \(why.suffix(200)), empty refused \(!empty)"); return ok
            case "history":
                let h = History(folder: FileManager.default.temporaryDirectory.appendingPathComponent("orbyz-history-\(getpid())"))
                defer { try? FileManager.default.removeItem(at: h.folder) }
                let ids = (0..<4).map { _ in UUID() }, fm = FileManager.default
                for (i, id) in ids.enumerated() {
                    h.save(Conversation(id: id, changed: Date(), lines: [.init(kind: "user", text: "Question \(i) " + String(repeating: "x", count: 1000))]))
                    try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-86400 * [1, 29, 31, 5][i])], ofItemAtPath: h.folder.appendingPathComponent(ids[i].uuidString + ".json").path)
                }
                h.tidy(); let month = Set(h.all().map(\.id)) == [ids[0], ids[1], ids[3]] // 31 days is gone
                h.tidy(limit: 2500); let size = h.all().map(\.id) == [ids[0], ids[3]] // the oldest went first
                let mode = try fm.attributesOfItem(atPath: h.folder.appendingPathComponent(ids[0].uuidString + ".json").path)[.posixPermissions] as? Int
                let a = Agent(settings: AppSettings(loadKeys: false), history: h)
                a.open(h.all()[0]); let reopened = a.log.count == 1 && a.log[0].kind == .user; a.newChat()
                let ok = month && size && mode == 0o600 && reopened && a.log.isEmpty && h.all().count == 2
                print(ok ? "PASS" : "FAIL", "history: 30 days \(month), size limit \(size), private \(mode == 0o600), reopened \(reopened)"); return ok
            case "keys":
                let s = KeyStore(file: FileManager.default.temporaryDirectory.appendingPathComponent("orbyz-test-\(getpid())/k.json"))
                defer { try? FileManager.default.removeItem(at: s.file.deletingLastPathComponent()) }
                try s.save(["a"]); try s.save(["a", "b"])
                let mode = (try FileManager.default.attributesOfItem(atPath: s.file.path)[.posixPermissions] as? Int) ?? 0
                let ok = s.load() == ["a", "b"] && mode == 0o600
                print(ok ? "PASS" : "FAIL", "key file, mode", String(mode, radix: 8)); return ok
            case "chat-gemini": return try await chat(GeminiBrain(keys: ["test-key"], model: "gemini-helium", thinking: "low", base: a[1]))
            case "chat-local": return try await chat(LocalBrain(base: a[1], model: a[2], fast: true))
            case "icons": try Icons.sheet(to: a[1] + "/icons.png"); try Icons.write(iconset: a[1] + "/AppIcon.iconset"); return true
            case "direct": // opens, hides and quits Calculator for real
                let m = MacControl()
                func up() -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator").first }
                guard up() == nil else { print("skipped: Calculator is already open"); return true }
                _ = try await m.perform("open_app", ["app_name": "Calculator"]); try await Task.sleep(nanoseconds: 2_000_000_000)
                let opened = up() != nil
                _ = try await m.perform("hide_app", ["app_name": "Calculator"]); try await Task.sleep(nanoseconds: 700_000_000)
                let hidden = up()?.isHidden == true
                _ = try await m.perform("quit_app", ["app_name": "Calculator"]); try await Task.sleep(nanoseconds: 1_500_000_000)
                var missing = false
                do { _ = try await m.perform("open_app", ["app_name": "No Such App 123"]) } catch { missing = true }
                let ok = opened && hidden && up() == nil && missing
                print(ok ? "PASS" : "FAIL", "opened \(opened), hidden \(hidden), quit \(up() == nil), unknown app reported \(missing)"); return ok
            case "memory": // what the local voice costs: before, loaded and used, given back
                func mb() -> Int {
                    var i = task_vm_info_data_t(), n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
                    _ = withUnsafeMutablePointer(to: &i) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
                    return Int(i.phys_footprint / 1_048_576)
                }
                func other() -> Int { guard let p = LocalTalker.helper else { return 0 }; var r = rusage_info_v4(); _ = withUnsafeMutablePointer(to: &r) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(p, RUSAGE_INFO_V4, $0) } }; return Int(r.ri_phys_footprint / 1_048_576) }
                let before = mb(), t = LocalTalker(voice: 0, language: "")
                var line = "before \(before) MB"
                LocalTalker.warm(); try await Task.sleep(nanoseconds: 2_500_000_000); line += ", loaded \(mb()) + helper \(other())"
                for _ in 0..<3 { _ = try await t.sound("The Eiffel Tower is about three hundred and thirty metres tall, and it was finished in 1889.") { false } }
                line += ", used \(mb()) + helper \(other())"
                LocalTalker.unload(); try await Task.sleep(nanoseconds: 1_000_000_000)
                print(line + ", put away \(mb()) + helper \(other())"); return true
            case "speech": // <local|cloud url|download url> <folder for wav files>; ORBYZ_VOICE_DIR points at the voice
                return try await speech(a)
            case "update": // <api url> <app to replace>: the same code as the button, against a test server
                let app = URL(fileURLWithPath: a[2])
                let r = try await Updater.latest(api: a[1], repo: a.count > 3 ? a[3] : "test/test")
                try await Updater.install(r, over: app, current: Updater.version)
                print("installed", NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] ?? "?"); return true
            default: print("unknown test"); return false
            }
        } catch { print("FAIL: \(error.localizedDescription)"); return false }
    }

    static func speech(_ a: [String]) async throws -> Bool {
        if a[1] == "download" {
            let m = VoiceModel(); var last = 0.0
            m.download(from: a[2])
            while true {
                try await Task.sleep(nanoseconds: 50_000_000)
                switch m.state {
                case .downloading(let p): last = p
                case .ready: print("downloaded and installed, progress seen up to \(Int(last * 100))%"); return VoiceModel.installed
                case .failed(let why): print("refused: \(why) installed: \(VoiceModel.installed)"); return false
                default: break
                }
            }
        }
        let texts = [("en", "The Eiffel Tower is about three hundred and thirty metres tall. It was finished in 1889. Would you like to know more?"),
                     ("nl", "De Eiffeltoren is ongeveer driehonderddertig meter hoog. Hij werd in 1889 voltooid. Wil je er meer over weten?")]
        for (lang, text) in texts {
            let t: Talker = a[1] == "local" ? LocalTalker(voice: lang == "en" ? 0 : 6, language: "") : CloudTalker(keys: ["bad-key", "test-key"], voice: "Kore", base: a[1])
            let p = SpeechPlayer(), began = Date()
            var all: [Float] = [], rate = 0.0
            for piece in SpokenText.pieces(text) { let s = try await t.sound(piece) { false }; all += s.samples; rate = s.rate }
            let made = Date().timeIntervalSince(began), long = Double(all.count) / rate
            let f = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(all.count))!
            b.frameLength = b.frameCapacity; all.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
            try AVAudioFile(forWriting: URL(fileURLWithPath: a[2] + "/\(a[1] == "local" ? "local" : "cloud")-\(lang).wav"), settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16]).write(from: b)
            let start = Date()
            let problem: String? = await withCheckedContinuation { c in p.speak(SpokenText.pieces(text), with: t, volume: 0) { e, _ in c.resume(returning: e) } }
            print(String(format: "%@: %.1f s of speech made in %.1f s; played silently, first sound after %.1f s, done after %.1f s%@", lang, long, made, p.firstSound ?? -1, Date().timeIntervalSince(start), problem.map { " FAIL " + $0 } ?? ""))
            if problem != nil { return false }
        }
        return true
    }

    /// Draws the windows to PNG files, for checking the layout.
    /// Clicks around the close button, big orb and small corner, to see how far off still counts.
    static func closeButton(to dir: String) -> Bool {
        _ = NSApplication.shared; NSApp.setActivationPolicy(.accessory)
        var good = true
        for corner in [false, true] {
            var closed = 0
            let st = OrbState(), set = AppSettings(loadKeys: false, defaults: UserDefaults(suiteName: "local.deskhand.app.test")!)
            set.voiceMode = false; st.open = true; st.corner = corner; st.asked = "How tall is the Eiffel Tower?"; st.answer = "About 330 metres."
            let h = NSHostingView(rootView: OrbCard(state: st, agent: Agent(settings: set), settings: set, voice: Voice(), act: OrbActions(close: { closed += 1 })))
            let w = NSWindow(contentRect: NSRect(origin: NSPoint(x: -3000, y: 0), size: OrbCard.window), styleMask: [.borderless], backing: .buffered, defer: false)
            h.sizingOptions = []; w.contentView = h; w.orderFrontRegardless()
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
            func click(_ x: Double, _ y: Double) -> Bool { // from the top left
                let was = closed
                func event(_ t: NSEvent.EventType) -> NSEvent { NSEvent.mouseEvent(with: t, location: NSPoint(x: x, y: OrbCard.window.height - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)! }
                NSApp.postEvent(event(.leftMouseUp), atStart: false) // already waiting, for views that follow the mouse themselves
                w.sendEvent(event(.leftMouseDown))
                while let e = NSApp.nextEvent(matching: .leftMouseUp, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { w.sendEvent(e) }
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
                return closed > was
            }
            let middle = corner ? (x: 466.0, y: 54.0) : (x: 442.0, y: 58.0)
            let xs = stride(from: middle.x - 40, to: 490, by: 4).filter { click($0, middle.y) }, ys = stride(from: 30.0, to: 100, by: 4).filter { click(middle.x, $0) }
            let wide = (xs.max() ?? 0) - (xs.min() ?? 0), high = (ys.max() ?? 0) - (ys.min() ?? 0)
            if wide < 32 || high < 32 { good = false }
            print(corner ? "corner:" : "big orb:", "close reacts over \(Int(wide)) x \(Int(high)) points")
            let rep = h.bitmapImageRepForCachingDisplay(in: h.bounds)!; h.cacheDisplay(in: h.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir + "/close-\(corner).png"))
            w.orderOut(nil)
        }
        print(good ? "PASS" : "FAIL", "close button"); return good
    }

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
        let up = Updater(), voice = Voice()
        shot("main", NSSize(width: 480, height: 540), MainView(agent: Agent(settings: settings), settings: settings, voice: voice, updater: up))
        shot("gemini", nil, SettingsView(settings: settings, updater: up, voice: voice))
        for e in VoiceEngine.allCases {
            let s = AppSettings(loadKeys: false, defaults: UserDefaults(suiteName: "local.deskhand.app.test")!), m = VoiceModel()
            s.voiceEngine = e
            shot("voice-\(e.rawValue)", NSSize(width: 480, height: 330), Form { VoiceSection(settings: s, voice: voice, model: m) }.formStyle(.grouped))
        }
        UserDefaults.standard.removePersistentDomain(forName: "local.deskhand.app.test")
        if let orb = OrbRenderer.make() {
            for (name, size, t, e) in [("orb", 660, Float(4), Float(0.3)), ("orb-lively", 660, 9, 1), ("orb-small", 80, 4, 0.6)] {
                guard let (img, ms) = orb.still(size: size, at: t, energy: e) else { print("orb FAIL"); continue }
                print(name, String(format: "%.2f ms per frame on the GPU", ms))
                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir + "/\(name).png"))
            }
        } else { print("orb FAIL: no renderer") }
    }

    /// Plays the orb through its states in the real window and saves pictures of that window only. Uses no model, mouse or microphone.
    static func demo(_ d: AppDelegate, to dir: String) async {
        var out = ""
        func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        func shot(_ name: String) async {
            out += "\(name) \(NSStringFromRect(d.panel.frame)) key=\(d.panel.isKeyWindow) typing=\(d.panel.firstResponder is NSTextView)\n"
            guard let c = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let w = c.windows.first(where: { $0.windowID == CGWindowID(d.panel.windowNumber) }) else { out += "  no picture\n"; return }
            let cfg = SCStreamConfiguration()
            cfg.width = Int(w.frame.width); cfg.height = Int(w.frame.height); cfg.showsCursor = false
            guard let img = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: cfg) else { out += "  capture failed\n"; return }
            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir + "/\(name).png"))
        }
        d.muted = true
        await wait(1.2)
        /// The icons that are really in the Dock now.
        func tiles() -> String {
            guard let p = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier else { return "no Dock" }
            func get(_ e: AXUIElement, _ k: String) -> AnyObject? { var v: AnyObject?; AXUIElementCopyAttributeValue(e, k as CFString, &v); return v }
            let lists = get(AXUIElementCreateApplication(p), kAXChildrenAttribute) as? [AXUIElement] ?? []
            let all = lists.flatMap { get($0, kAXChildrenAttribute) as? [AXUIElement] ?? [] }.map { "\(get($0, kAXTitleAttribute) as? String ?? "")/\(get($0, kAXSubroleAttribute) as? String ?? "")" }
            return "\(all.count) icons, Orbyz: \(all.filter { $0.hasPrefix("Orbyz") })"
        }
        if CommandLine.arguments.contains("tiles") { out = tiles(); try? out.write(toFile: dir + "/tiles.txt", atomically: true, encoding: .utf8); exit(0) }
        if CommandLine.arguments.contains("dock") {
            func note(_ s: String) { out += "\(s): in Dock=\(NSRunningApplication.current.activationPolicy == .regular) chat visible=\(d.window.isVisible) front=\(d.window.isKeyWindow) menu bar icon=\(d.statusItem.isVisible) | \(tiles())\n" }
            d.settings.hideDock = false; await wait(0.8); note("off")
            d.settings.hideDock = true; await wait(1.2); note("on"); await wait(3); note("on, 3 s later")
            d.window.close(); await wait(0.4); d.openOrb(); await wait(0.8); out += "orb open=\(d.state.open) typing=\(d.panel.isKeyWindow)\n"
            d.submit("bye"); await wait(0.6); d.show(); await wait(0.6); note("chat opened again")
            d.window.miniaturize(nil); await wait(1.2); note("minimised"); out += "in the Dock as a window=\(d.window.isMiniaturized)\n"; d.show(); await wait(1.2); note("back")
            d.settings.hideDock = false; await wait(1.2); note("off again")
            try? out.write(toFile: dir + "/dock.txt", atomically: true, encoding: .utf8); exit(0)
        }
        if CommandLine.arguments.contains("stay") {
            for on in [false, true] {
                d.settings.voiceMode = false; d.settings.stayOpen = on
                d.openOrb(); await wait(0.8)
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: d.panel); await wait(1.2) // clicked elsewhere
                out += "switch \(on): after clicking away open=\(d.state.open) corner=\(d.state.corner)\n"
                if d.state.open { d.submit("Goodbye"); await wait(0.6); out += "after goodbye open=\(d.state.open) visible=\(d.panel.isVisible)\n" }
                d.openOrb(); d.submit("hide Finder"); await wait(3) // done directly
                out += "switch \(on): after a direct command open=\(d.state.open) corner=\(d.state.corner)\n"
                if d.state.open { d.submit("close"); await wait(0.6) }
            }
            d.settings.stayOpen = false
            try? out.write(toFile: dir + "/stay.txt", atomically: true, encoding: .utf8); exit(0)
        }
        d.openOrb(); await wait(1.2); await shot("1-open")
        d.state.asked = "Open Calculator"; d.agent.pretend(.thinking, "Looking at the screen…", controlling: true)
        d.controlStarted()
        for i in 1...6 { await wait(0.09); out += "glide \(i) \(NSStringFromRect(d.panel.frame))\n" }
        await shot("2-gliding"); await wait(1.5); await shot("3-corner")
        d.agent.pretend(.paused, "Paused", controlling: true); await wait(1.2); await shot("4-paused")
        d.agent.pretend(.waiting, "", controlling: true); d.agent.approval = "Click “Send”\n“Send” may be hard to undo"; await wait(1.5); await shot("5-approval")
        d.agent.approval = nil; d.agent.pretend(.idle, "", controlling: false)
        d.state.answer = "Calculator is open."; await wait(1.5); await shot("6-answer")
        d.openOrb(); await wait(1.5); await shot("7-back")
        d.state.asked = "How tall is the Eiffel Tower?"; d.state.answer = "About 330 metres."; await wait(1.5); await shot("8-short")
        d.state.answer = Array(repeating: "The tower was finished in 1889 and has been repainted about twenty times since then.", count: 12).joined(separator: " "); await wait(1.5); await shot("9-long")
        try? out.write(toFile: dir + "/demo.txt", atomically: true, encoding: .utf8)
        exit(0)
    }

    /// demo voice <always|once> <language> <seconds> <recording> <recording for a running task or -> <result file>
    /// Plays recordings to the real orb instead of opening the microphone. No model: every request ends in "add a key", which is spoken silently.
    static func talk(_ d: AppDelegate, _ argv: [String]) async {
        let a = Array(argv.drop { $0 != "voice" }.dropFirst()), t = Date()
        var out = ""
        func note(_ s: String) { out += String(format: "%5.1f  ", Date().timeIntervalSince(t)) + s + "\n" }
        func watch(_ seconds: Double) async {
            var seen = d.agent.log.count, ear = d.voice.listening, phase = d.agent.phase
            var raw = ""
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                try? await Task.sleep(nanoseconds: 50_000_000)
                for l in d.agent.log.dropFirst(seen) where l.kind == .user { note("heard: \(l.text)") }
                seen = d.agent.log.count
                if d.voice.transcript != raw { raw = d.voice.transcript; note("  raw: \(raw)") }
                if d.voice.listening != ear { ear.toggle(); note(ear ? "listening" : "not listening") }
                if d.agent.phase != phase { phase = d.agent.phase; note("phase \(phase), \(d.voice.trace.last(where: { $0.contains("“") }) ?? "nothing heard yet")") }
            }
        }
        d.settings.voiceMode = true; d.settings.alwaysListen = a[0] == "always"; d.settings.speechLanguage = a[1]
        d.voice.testAudio = try? AVAudioFile(forReading: URL(fileURLWithPath: a[3]))
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        if a[0] == "talkover" { // reads a[6] aloud while the recording plays
            d.settings.interrupt = true; d.settings.alwaysListen = true; d.settings.voiceMode = false
            d.openOrb(); d.settings.voiceMode = true; d.voice.testEcho = Float(a[7])!
            if a.count > 8, a[8] == "local" { d.settings.voiceEngine = .local }
            d.state.asked = "Test"; d.state.answer = a[6]; note("reading aloud"); d.answerAloud(a[6])
            Task { @MainActor in
                var was = false
                while d.voice.speaking { if d.voice.player.paused != was { was.toggle(); note(was ? "paused to listen" : "carries on") }; try? await Task.sleep(nanoseconds: 20_000_000) }
                note("silent")
            }
        } else { d.openOrb() }
        await watch(Double(a[2])!)
        note("open \(d.state.open), corner \(d.state.corner), error \(d.voice.error ?? "none")")
        if a[4] != "-" {
            d.voice.stop(); d.voice.hush()
            d.voice.testAudio = try? AVAudioFile(forReading: URL(fileURLWithPath: a[4]))
            note("task starts"); d.agent.pretend(.acting, "Working…", controlling: true); d.controlStarted()
            await watch(14)
        }
        if a[1] == "auto" { out += d.voice.trace.filter { $0.contains("“") }.joined(separator: "\n") + "\n" }
        if a.last == "trace" { out += d.voice.trace.joined(separator: "\n") }
        UserDefaults.standard.removePersistentDomain(forName: "local.deskhand.app.test")
        try? out.write(toFile: a[5], atomically: true, encoding: .utf8)
        exit(0)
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
        for (label, app, want) in [("Send", "com.apple.MobileSMS", false), ("Verwijderen", "a", false), ("Buy now", "a", true), ("Betalen", "a", true), ("Save", "com.apple.Passwords", true)] {
            let got = Safety.alwaysAsks(target: info("AXButton", label, app), focus: plain)
            if got != want { ok = false }
            print(got == want ? "ok  " : "FAIL", "without asking: \(label) ->", got ? "still asks" : "goes on")
        }
        for text in [false, true] {
            let a = taskRules(text: text, free: false), b = taskRules(text: text, free: true)
            let good = a.contains("wait for a clear yes") && !b.contains("wait for a clear yes") && b.contains("does not want to be asked") && (text == b.contains("screen as text"))
            if !good { ok = false }
            print(good ? "ok  " : "FAIL", "instructions, text \(text)")
        }
        for (say, want) in [("Goodbye!", true), ("Okay, close please.", true), ("Orbyz, that’s all, thanks", true), ("Sluit af", true), ("bye", true), ("OK by Orbis", true), ("Bye bye", true), ("Orbyz", false), ("by the way", false), ("Close Safari", false), ("How do I say goodbye in French?", false), ("thanks", false), ("quit Notes", false)] {
            if Goodbye.said(say) != want { ok = false }
            print(Goodbye.said(say) == want ? "ok  " : "FAIL", "goodbye: \(say)")
        }
        for (say, want) in [("click 500,90", "click x=500.0 y=90.0"), ("double 1, 2", "double_click x=1.0 y=2.0"), ("type Hello, 3 4", "type text=Hello, 3 4"), ("key cmd+shift+t", "press_key key=cmd+shift+t"),
                            ("scroll down 500,500", "scroll direction=down x=500.0 y=500.0"), ("drag 1,2 3,4", "drag_and_drop end_x=3.0 end_y=4.0 start_x=1.0 start_y=2.0"), ("open Notes", "open_app app_name=Notes"),
                            ("look", "take_screenshot"), ("ask Which Sam?", "ask_user question=Which Sam?"), ("click there", "not_understood line=click there"), ("rm -rf", "not_understood line=rm -rf")] {
            let c = Act.parse(say, id: "a"), got = ([c.name] + c.args.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }).joined(separator: " ")
            if got != want { ok = false }
            print(got == want ? "ok  " : "FAIL", "act: \(say)", got == want ? "" : got)
        }
        for free in [false, true] where Act.rules(free: free).contains("wait for a clear yes") == free { ok = false; print("FAIL act rules \(free)") }
        let typing = Act.parse("type hi\n", id: "a")
        if Safety.check(typing.name, typing.args, target: nil, focus: info("AXTextField", "", "com.apple.MobileSMS")) == .allow { ok = false; print("FAIL act keeps the safety checks") }
        let line = "This is a long line of running text in an article"
        let merged = ScreenText.merge("Frontmost app: X\nButton \"Save\" x=10 y=20\nLink \"Home\" x=1 y=2", [.init(text: line, x: 300, y: 100, left: 100), .init(text: "that goes on here", x: 200, y: 120, left: 100),
            .init(text: "Inbox", x: 50, y: 200, left: 40), .init(text: "Sent", x: 48, y: 220, left: 40), .init(text: "Save", x: 10, y: 20, left: 5)]).text
        let tidy = merged == "Frontmost app: X\n10,20 Save\n1,2 Link Home\nText:\n300,100 \(line) that goes on here\n50,200 Inbox\n48,220 Sent"
        if !tidy { ok = false }
        print(tidy ? "ok  " : "FAIL", "short screen text", tidy ? "" : merged)
        let apps = ["safari": "Safari", "calculator": "Calculator", "notes": "Notes", "settings": "System Settings"]
        for (say, want) in [("Open Safari.", "open_app Safari"), ("Can you open the Calculator app please?", "open_app Calculator"), ("quit Notes", "quit_app Notes"),
                            ("Open Settings", "open_app System Settings"), ("Open YouTube", "open_url https://youtube.com"), ("go to wikipedia.org", "open_url https://wikipedia.org"),
                            ("Open Safari and search for shoes", ""), ("Open the last email", ""), ("Close Safari", ""), ("What is Safari?", ""), ("open it", ""), ("Hide my files", ""), ("open 3.5", "")] {
            let c = Quick.parse(say, apps: apps), got = c.map { "\($0.name) \($0.args.values.first as? String ?? "")" } ?? ""
            if got != want { ok = false }
            print(got == want ? "ok  " : "FAIL", say, "->", got.isEmpty ? "ask the model" : got)
        }
        let patience = Voice.patience("how tall is it") == 1 && Voice.patience("open notes and") == 1.5 && Voice.patience("what") == 1.5
        if !patience { ok = false }
        print(patience ? "ok  " : "FAIL", "patience")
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
        for (said, want) in [("continue", PauseCommand.resume), ("Okay, resume please", .resume), ("you can keep going", .resume), ("ga maar verder", .resume),
                             ("don’t continue", nil), ("wait, not yet", nil), ("stop", .stop), ("cancel that", .stop), ("what a nice day", nil),
                             ("so then I told her we could continue the meeting tomorrow", nil)] as [(String, PauseCommand?)] {
            let got = PauseCommand.parse(said)
            if got != want { ok = false }
            print(got == want ? "ok  " : "FAIL", "saying “\(said)” ->", got.map { "\($0)" } ?? "ignored")
        }
        for (said, want) in [("stop", PauseCommand.stop), ("please stop", .stop), ("pause", .pause), ("wacht even", .pause), ("don't stop", nil),
                             ("the bus stop is around the corner", nil), ("continue", nil)] as [(String, PauseCommand?)] {
            let got = PauseCommand.interrupt(said)
            if got != want { ok = false }
            print(got == want ? "ok  " : "FAIL", "during a task “\(said)” ->", got.map { "\($0)" } ?? "ignored")
        }
        let answer = "The Eiffel Tower is about three hundred and thirty metres tall. It was finished in 1889. Would you like to know more?"
        for (heard, want) in [("The Eiffel Tower is about 330 m tall", ""), ("the eyeful tower is about 330 meters tall it was finnished in", ""),
                              ("The Eiffel Tower is about wait what about the Louvre", "wait what about the Louvre"), ("the Eiffel Tower stop", "stop"),
                              ("open Safari please", "open Safari please"), ("", "")] {
            let got = Barge(answer).user(heard)
            if got != want { ok = false }
            print(got == want ? "ok  " : "FAIL", "while talking, heard “\(heard)” -> user said “\(got)”")
        }
        for (old, new, want) in [("open the calculator", "and add", true), ("open the calculator", "open the calculators and", false), ("what is the whether in", "what is the weather", false), ("hello", "hi", false)] {
            let got = Voice.startedOver(old, new)
            if got != want { ok = false }
            print(got == want ? "ok  " : "FAIL", "“\(old)” then “\(new)” ->", got ? "new sentence" : "same sentence")
        }
        for (text, lang) in [("The capital of France is Paris, of course.", "en"), ("De hoofdstad van Frankrijk is natuurlijk Parijs.", "nl")] {
            let got = Voice.voice(for: text, else: "")?.language ?? "none"
            if !got.hasPrefix(lang) { ok = false }
            print(got.hasPrefix(lang) ? "ok  " : "FAIL", "voice for \(lang) ->", got)
        }
        return ok
    }

    /// Questions must be answered in words, tasks must ask for the Mac.
    static func chat(_ b: Brain) async throws -> Bool {
        var ok = true
        for (text, want) in [("What is the capital of France?", "words"), ("Open Safari", "open_app"), ("Search YouTube for lo-fi music", "open_url"),
                             ("Minimize Claude", "hide_app"), ("In Calculator, work out 18% of 240", "use_computer"),
                             ("Open Notes and write a packing list for Rome", "use_computer"), ("Go to wikipedia.org", "open_url")] {
            let t = Date(), r = try await b.chat(text), names = r.calls.map(\.name)
            let left = r.calls.contains { !Agent.isNothing($0.args["remaining_task"] as? String ?? "") }
            let got = names.contains("use_computer") || left ? "use_computer" : names.first ?? "words"
            if got != want { ok = false }
            print(got == want ? "ok  " : "FAIL", text, "->", names.isEmpty ? r.text : r.calls.map { "\($0.name) \($0.args)" }.joined(separator: " + "), "(\(Int(Date().timeIntervalSince(t)))s)")
        }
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
        func o(_ look: Bool = false) -> Observation { Observation(image: b.textFirst && !look ? nil : data, elements: "Frontmost app: Demo" + (list ? "\nButton \"Help\" x=80 y=60\nButton \"Continue\" x=700 y=750\nButton \"Cancel\" x=300 y=750" : "")) }
        var hit = false
        var start = Date()
        var r = try await b.ask("Click the Continue button once. When that is done, say you are finished.", o())
        for i in 1...rounds {
            print("round \(i) (\(Int(Date().timeIntervalSince(start)))s):", r.calls.map { "\($0.name) \($0.args)" }, r.text)
            if r.calls.isEmpty { break }
            for c in r.calls where c.name == "click" {
                if let x = c.args["x"] as? NSNumber, let y = c.args["y"] as? NSNumber, (600...800).contains(x.intValue), (687...813).contains(y.intValue) { hit = true }
            }
            start = Date()
            r = try await b.report(r.calls.map { ToolResult(call: $0, note: "done", acknowledged: $0.args["safety_decision"] != nil) }, o(r.calls.contains { $0.name == "take_screenshot" }))
        }
        print(hit ? "PASS: clicked inside the button" : "FAIL: never clicked the button")
        return hit
    }
}
