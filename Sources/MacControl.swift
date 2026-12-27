import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit

/// Stamped on every event we create, so we can tell our input from the user's.
let syntheticTag: Int64 = 0x4445534B

struct ControlError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

struct UIElementInfo {
    var role = "", subrole = "", label = "", app = ""
}

/// Sees and operates the Mac: screenshots, mouse, keyboard, apps, accessibility tree.
/// All coordinates coming from models are normalised 0...1000 over `bounds`.
final class MacControl {
    private(set) var bounds = CGDisplayBounds(CGMainDisplayID())
    private let source = CGEventSource(stateID: .hidSystemState)
    private var heldKeys: [CGKeyCode: CGEventFlags] = [:]
    private var mouseHeld = false
    private let layout: [Character: CGKeyCode]

    /// Must be created on the main thread (keyboard layout lookup requires it).
    init() { layout = MacControl.readLayout() }

    // MARK: Permissions

    static var canControl: Bool { AXIsProcessTrusted() }
    static var canSee: Bool { CGPreflightScreenCaptureAccess() }
    static func askControl() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        openPrivacy("Privacy_Accessibility")
    }
    static func askSee() {
        _ = CGRequestScreenCaptureAccess()
        openPrivacy("Privacy_ScreenCapture")
    }
    /// macOS may show its own prompt only once, so always open the settings page too.
    private static func openPrivacy(_ page: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(page)")!)
    }

    // MARK: Seeing

    /// Picks the screen with the front window.
    func aim() async throws -> SCContentFilter {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let wanted = displayOfFrontWindow()
        guard let display = content.displays.first(where: { $0.displayID == wanted }) ?? content.displays.first
        else { throw ControlError("No display found") }
        bounds = CGDisplayBounds(display.displayID)
        return SCContentFilter(display: display, excludingApplications: content.applications.filter { $0.processID == getpid() }, exceptingWindows: [])
    }

    /// Goes on as soon as the screen stops changing, instead of always waiting the same time.
    func settle(after action: String) async throws {
        if ["wait", "take_screenshot", "ask_user"].contains(action) { return }
        let opens = action.hasPrefix("open_"), start = Date()
        try await pause(opens ? 0.5 : 0.25)
        guard let filter = try? await aim() else { return try await pause(0.4) }
        var before = await thumbnail(filter)
        while Date().timeIntervalSince(start) < (opens ? 1.4 : 0.65) {
            try await pause(0.1)
            let now = await thumbnail(filter)
            if let a = before, let b = now, Self.same(a, b) { return }
            before = now
        }
    }
    /// A blinking cursor, a clock or a small animation does not count as change.
    private static func same(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return false }
        var different = 0, seen = 0
        for i in stride(from: 1, to: a.count, by: 4) { seen += 1; if abs(Int(a[i]) - Int(b[i])) > 24 { different += 1 } }
        return different * 100 < seen
    }
    private func thumbnail(_ filter: SCContentFilter) async -> Data? {
        let cfg = SCStreamConfiguration()
        cfg.width = 320; cfg.height = 200; cfg.showsCursor = false
        return (try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg))?.dataProvider?.data as Data?
    }

    func capture(_ filter: SCContentFilter, width: Double) async throws -> CGImage {
        let cfg = SCStreamConfiguration()
        let scale = width / bounds.width
        cfg.width = Int(bounds.width * scale)
        cfg.height = Int(bounds.height * scale)
        cfg.showsCursor = true
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }

    func screenshot(_ filter: SCContentFilter, maxWidth: Int, png: Bool) async throws -> Data {
        let image = try await capture(filter, width: min(bounds.width, Double(maxWidth)))
        if png, let d = smallPNG(image) { return d }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = png ? rep.representation(using: .png, properties: [:]) : rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
        else { throw ControlError("Could not encode the screenshot") }
        return data
    }

    private func displayOfFrontWindow() -> CGDirectDisplayID {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let win: AXUIElement = attr(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute),
              let f = frame(win) else { return CGMainDisplayID() }
        var id = CGDirectDisplayID(), n: UInt32 = 0
        CGGetDisplaysWithPoint(CGPoint(x: f.midX, y: f.midY), 1, &id, &n)
        return n > 0 ? id : CGMainDisplayID()
    }

    /// A short text list of what can be clicked, with coordinates. Helps every model aim.
    func describeScreen(limit: Int) -> String {
        guard let app = NSWorkspace.shared.frontmostApplication else { return "" }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.3)
        // Electron apps only expose their contents when asked.
        AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var lines = ["Frontmost app: \(app.localizedName ?? "?")"]
        guard let win: AXUIElement = attr(root, kAXFocusedWindowAttribute) else { return lines[0] }
        if let t: String = attr(win, kAXTitleAttribute), !t.isEmpty { lines[0] += ", window: \"\(t.prefix(80))\"" }
        let useful: Set<String> = ["AXButton", "AXLink", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton",
                                   "AXPopUpButton", "AXMenuItem", "AXMenuButton", "AXComboBox", "AXSlider", "AXTab", "AXSwitch"]
        var queue = [win], seen = 0
        let deadline = Date().addingTimeInterval(0.8)
        while !queue.isEmpty, seen < 1500, lines.count <= limit, Date() < deadline {
            let e = queue.removeFirst(); seen += 1
            let info = describe(e)
            if useful.contains(info.role), let f = frame(e), f.width > 3, f.height > 3,
               bounds.contains(CGPoint(x: f.midX, y: f.midY)),
               !info.label.isEmpty || info.role.hasPrefix("AXText") {
                let x = Int((f.midX - bounds.minX) / bounds.width * 1000)
                let y = Int((f.midY - bounds.minY) / bounds.height * 1000)
                lines.append("\(info.role.dropFirst(2)) \"\(info.label.prefix(50))\" x=\(x) y=\(y)")
            }
            if let kids: [AXUIElement] = attr(e, kAXChildrenAttribute) { queue += kids.prefix(200) }
        }
        return lines.joined(separator: "\n")
    }

    func element(x: Double, y: Double) -> UIElementInfo {
        let p = point(x, y)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var hit: AXUIElement?
        AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &hit)
        var pid: pid_t = 0
        if let h = hit { AXUIElementGetPid(h, &pid) }
        if hit == nil || pid == getpid(), let front = NSWorkspace.shared.frontmostApplication {
            hit = nil
            pid = front.processIdentifier
            AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(p.x), Float(p.y), &hit)
        }
        guard var e = hit else { return UIElementInfo() }
        var info = describe(e)
        // The hit is often the text inside a button; walk up to the control itself.
        let controls: Set<String> = ["AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXSwitch", "AXPopUpButton", "AXMenuButton", "AXRadioButton"]
        let inner = info
        for _ in 0..<4 where !controls.contains(info.role) {
            guard let parent: AXUIElement = attr(e, kAXParentAttribute) else { break }
            e = parent; info = describe(e)
        }
        if !controls.contains(info.role) { info = inner }
        if info.label.isEmpty { info.label = inner.label }
        info.app = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        return info
    }

    func focused() -> UIElementInfo {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var info = UIElementInfo()
        if let e: AXUIElement = attr(system, kAXFocusedUIElementAttribute) { info = describe(e) }
        info.app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        return info
    }

    private func describe(_ e: AXUIElement) -> UIElementInfo {
        var i = UIElementInfo()
        i.role = attr(e, kAXRoleAttribute) ?? ""
        i.subrole = attr(e, kAXSubroleAttribute) ?? ""
        let title: String? = attr(e, kAXTitleAttribute)
        let desc: String? = attr(e, kAXDescriptionAttribute)
        i.label = [title, desc].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        if i.label.isEmpty, i.subrole != kAXSecureTextFieldSubrole as String {
            let value: String? = attr(e, kAXValueAttribute)
            let help: String? = attr(e, kAXHelpAttribute)
            i.label = [value, help].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        }
        if i.label.isEmpty {
            // The coloured window buttons have no name of their own.
            i.label = ["AXCloseButton": "Close window", "AXMinimizeButton": "Minimize window", "AXFullScreenButton": "Full screen", "AXZoomButton": "Zoom window"][i.subrole] ?? ""
        }
        i.label = i.label.replacingOccurrences(of: "\n", with: " ")
        return i
    }

    private func attr<T>(_ e: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success, let v else { return nil }
        if T.self == AXUIElement.self, CFGetTypeID(v) != AXUIElementGetTypeID() { return nil }
        return v as? T
    }

    private func frame(_ e: AXUIElement) -> CGRect? {
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &sv) == .success,
              let pv, let sv, CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    // MARK: Acting

    func point(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: bounds.minX + min(max(x, 0), 999) / 1000 * bounds.width,
                y: bounds.minY + min(max(y, 0), 999) / 1000 * bounds.height)
    }

    /// Runs one action. Returns a short note for the model.
    func perform(_ name: String, _ a: [String: Any]) async throws -> String {
        func num(_ k: String) throws -> Double {
            if let n = a[k] as? NSNumber { return n.doubleValue }
            if let s = a[k] as? String, let d = Double(s) { return d }
            throw ControlError("Missing number '\(k)'")
        }
        func str(_ k: String) throws -> String {
            guard let s = a[k] as? String, !s.isEmpty else { throw ControlError("Missing text '\(k)'") }
            return s
        }
        func at() throws -> CGPoint { point(try num("x"), try num("y")) }

        switch name {
        case "click": try await click(at(), .left, 1)
        case "double_click": try await click(at(), .left, 2)
        case "triple_click": try await click(at(), .left, 3)
        case "right_click": try await click(at(), .right, 1)
        case "middle_click": try await click(at(), .center, 1)
        case "move": try await glide(to: at())
        case "mouse_down":
            let p = try at(); try await glide(to: p)
            mouse(.leftMouseDown, p); mouseHeld = true
        case "mouse_up":
            let p = try at(); try await glide(to: p)
            mouse(.leftMouseUp, p); mouseHeld = false
        case "drag_and_drop":
            let from = point(try num("start_x"), try num("start_y")), to = point(try num("end_x"), try num("end_y"))
            try await glide(to: from)
            mouse(.leftMouseDown, from); mouseHeld = true
            defer { mouse(.leftMouseUp, CGEvent(source: nil)?.location ?? to); mouseHeld = false }
            try await pause(0.15)
            try await glide(to: to)
            try await pause(0.2)
        case "scroll":
            if a["x"] != nil, a["y"] != nil { try await glide(to: at()) }
            let amount = Int32((try? num("magnitude_in_pixels")) ?? 300)
            let dir = (a["direction"] as? String) ?? "down"
            let dy = dir == "up" ? amount : dir == "down" ? -amount : 0
            let dx = dir == "left" ? amount : dir == "right" ? -amount : 0
            for _ in 0..<10 {
                post(CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy / 10, wheel2: dx / 10, wheel3: 0))
                try await pause(0.015)
            }
        case "type":
            try await type(str("text"))
            if (a["press_enter"] as? Bool) == true { try await tap(CGKeyCode(kVK_Return)) }
        case "press_key":
            // Models sometimes send "cmd+c" here.
            let k = try str("key")
            try await chord(k.count > 1 && k.contains("+") ? k.split(separator: "+").map(String.init) : [k])
        case "hotkey":
            if let keys = a["keys"] as? [String] { try await chord(keys) }
            else { try await chord(str("keys").split(separator: "+").map(String.init)) }
        case "key_down":
            let (code, flag) = try key(str("key"))
            heldKeys[code] = flag
            keyEvent(code, true, currentFlags())
        case "key_up":
            let (code, _) = try key(str("key"))
            heldKeys[code] = nil
            keyEvent(code, false, currentFlags())
        case "wait": try await pause(min(max((try? num("seconds")) ?? 1, 0), 30))
        case "take_screenshot": break
        case "open_app": try openApp(str("app_name"))
        case "open_url": try openURL(str("url"))
        case "quit_app": try running(str("app_name")).terminate()
        case "hide_app": try running(str("app_name")).hide()
        default: throw ControlError("Unknown action '\(name)'")
        }
        return "done"
    }

    /// Never leave a button or key stuck down.
    func releaseAll() {
        if mouseHeld { mouse(.leftMouseUp, CGEvent(source: nil)?.location ?? .zero); mouseHeld = false }
        for code in heldKeys.keys { keyEvent(code, false, []) }
        heldKeys = [:]
    }

    private func post(_ e: CGEvent?) {
        e?.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
        e?.post(tap: .cghidEventTap)
    }

    private func pause(_ s: Double) async throws { try await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    private func mouse(_ t: CGEventType, _ p: CGPoint, _ b: CGMouseButton = .left, clicks: Int64 = 1) {
        let e = CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: p, mouseButton: b)
        if t != .mouseMoved { e?.setIntegerValueField(.mouseEventClickState, value: clicks) }
        e?.flags = currentFlags()
        post(e)
    }

    private func glide(to p: CGPoint) async throws {
        let start = CGEvent(source: nil)?.location ?? p
        let steps = max(4, min(24, Int(hypot(p.x - start.x, p.y - start.y) / 40)))
        for i in 1...steps {
            let t = Double(i) / Double(steps), k = t * t * (3 - 2 * t)
            let q = CGPoint(x: start.x + (p.x - start.x) * k, y: start.y + (p.y - start.y) * k)
            mouse(mouseHeld ? .leftMouseDragged : .mouseMoved, q)
            try await pause(0.01)
        }
    }

    private func click(_ p: CGPoint, _ b: CGMouseButton, _ count: Int64) async throws {
        try await glide(to: p)
        try await pause(0.05)
        let (down, up): (CGEventType, CGEventType) = b == .left ? (.leftMouseDown, .leftMouseUp)
            : b == .right ? (.rightMouseDown, .rightMouseUp) : (.otherMouseDown, .otherMouseUp)
        for i in 1...count {
            mouse(down, p, b, clicks: i)
            usleep(30_000) // not cancellable: the matching "up" must always follow
            mouse(up, p, b, clicks: i)
            try await pause(0.05)
        }
    }

    private func currentFlags() -> CGEventFlags { heldKeys.values.reduce(CGEventFlags()) { $0.union($1) } }

    private func keyEvent(_ code: CGKeyCode, _ down: Bool, _ flags: CGEventFlags) {
        let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
        e?.flags = flags
        post(e)
    }

    private func tap(_ code: CGKeyCode, _ flags: CGEventFlags = []) async throws {
        let f = flags.union(currentFlags())
        keyEvent(code, true, f); usleep(20_000); keyEvent(code, false, f)
        try await pause(0.03)
    }

    private func type(_ text: String) async throws {
        for ch in text.replacingOccurrences(of: "\r\n", with: "\n") {
            if ch == "\n" { try await tap(CGKeyCode(kVK_Return)); continue }
            if ch == "\t" { try await tap(CGKeyCode(kVK_Tab)); continue }
            let units = Array(String(ch).utf16)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                e?.flags = []
                e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                post(e)
            }
            try await pause(0.012)
        }
    }

    private func chord(_ names: [String]) async throws {
        var flags = CGEventFlags(), main: CGKeyCode?
        for n in names {
            let (code, flag) = try key(n)
            if flag.isEmpty { main = code } else { flags.formUnion(flag) }
            if main == nil, names.count == 1 { main = code }
        }
        guard let main else { throw ControlError("A shortcut needs a non-modifier key") }
        try await tap(main, flags)
    }

    static func normalise(_ key: String) -> String {
        if key == " " { return "space" }
        let k = key.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "_", with: "")
        switch k {
        case "cmd", "command", "meta", "super", "win", "windows": return "cmd"
        case "ctrl", "control": return "ctrl"
        case "alt", "option", "opt": return "alt"
        case "enter", "return", "numpadenter": return "return"
        case "esc", "escape": return "escape"
        case "backspace": return "delete"
        case "del", "forwarddelete": return "forwarddelete"
        default: return k.hasPrefix("arrow") ? String(k.dropFirst(5)) : k
        }
    }

    private func key(_ raw: String) throws -> (CGKeyCode, CGEventFlags) {
        let k = MacControl.normalise(raw)
        let special: [String: Int] = [
            "return": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "delete": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
            "escape": kVK_Escape, "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
            "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12]
        switch k {
        case "cmd": return (CGKeyCode(kVK_Command), .maskCommand)
        case "ctrl": return (CGKeyCode(kVK_Control), .maskControl)
        case "alt": return (CGKeyCode(kVK_Option), .maskAlternate)
        case "shift": return (CGKeyCode(kVK_Shift), .maskShift)
        default: break
        }
        if let c = special[k] { return (CGKeyCode(c), []) }
        if k.count == 1, let c = layout[Character(k)] { return (c, []) }
        throw ControlError("Unknown key '\(raw)'")
    }

    /// Character -> key code for the user's own keyboard layout, not just US.
    private static func readLayout() -> [Character: CGKeyCode] {
        var map: [Character: CGKeyCode] = [:]
        guard let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return map }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        data.withUnsafeBytes { raw in
            let kb = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!
            for code in UInt16(0)..<128 where !(65...92).contains(code) { // skip the keypad
                var dead: UInt32 = 0, n = 0, buf = [UniChar](repeating: 0, count: 4)
                UCKeyTranslate(kb, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                               OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, 4, &n, &buf)
                if n == 1, let c = String(utf16CodeUnits: buf, count: 1).first, map[c] == nil { map[c] = code }
            }
        }
        return map
    }

    private func running(_ name: String) throws -> NSRunningApplication {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let n = name.lowercased().replacingOccurrences(of: ".app", with: "")
        guard let app = apps.first(where: { $0.localizedName?.lowercased() == n }) ?? apps.first(where: { $0.localizedName?.lowercased().contains(n) == true })
        else { throw ControlError("\(name) isn’t open") }
        return app
    }

    private func openApp(_ name: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", name]
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        if p.terminationStatus != 0 { throw ControlError("No app named '\(name)' was found") }
    }

    private func openURL(_ s: String) throws {
        guard let u = URL(string: s.contains("://") ? s : "https://" + s), ["http", "https"].contains(u.scheme?.lowercased() ?? "")
        else { throw ControlError("Only web addresses can be opened") }
        NSWorkspace.shared.open(u)
    }
}
