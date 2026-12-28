import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// Never takes the keyboard from the app being operated, except when the user should type.
final class OrbPanel: NSPanel {
    var wantsKeyboard = true
    override var canBecomeKey: Bool { wantsKeyboard }
}
/// Buttons react to the first click, even though the panel is not the active window.
final class FirstClickView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Without a Dock icon there is nothing to minimise into, so the window just goes away. The menu bar brings it back.
final class ChatWindow: NSWindow {
    var dockless: () -> Bool = { false }
    override func miniaturize(_ sender: Any?) { if dockless() { orderOut(sender) } else { super.miniaturize(sender) } }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    let settings: AppSettings
    let history: History?
    lazy var agent = Agent(settings: settings, history: history)
    let voice = Voice(), updater = Updater(), state = OrbState()
    var window: NSWindow!, panel: OrbPanel!, statusItem: NSStatusItem!
    private var fromOrb = false
    private var lastApp: NSRunningApplication?
    private var bag = Set<AnyCancellable>()
    private var lastEsc = Date.distantPast
    private var travel = 0.0, travelStart = Date.distantPast
    private var dragFrom: (mouse: NSPoint, origin: NSPoint)?
    private var gliding = 0
    private var cardSize = CGSize(width: 340, height: 90)
    /// Top right point of the card in the corner. Follows the user when they drag it.
    private var anchor: NSPoint?

    init(settings: AppSettings = AppSettings(), history: History? = nil) { self.settings = settings; self.history = history; super.init() }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.mainMenu = makeMenu()
        window = ChatWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 580),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Orbyz"
        window.isReleasedWhenClosed = false
        (window as? ChatWindow)?.dockless = { [weak self] in self?.settings.hideDock == true }
        window.contentView = NSHostingView(rootView: MainView(agent: agent, settings: settings, voice: voice, updater: updater))
        window.center()
        window.setFrameAutosaveName("main")
        window.subtitle = settings.brainName
        settings.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in
            guard let self else { return }
            self.window.subtitle = self.settings.brainName
        }.store(in: &bag)

        voice.talker = { [weak self] in self?.settings.talker }
        settings.$speechLanguage.sink { [weak self] in self?.voice.language = $0 }.store(in: &bag)
        settings.$alwaysListen.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] on in if on { self?.listenOn() } }.store(in: &bag)
        settings.$hideDock.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] hide in
            guard let self else { return }
            let open = self.window.isVisible || self.window.isMiniaturized
            if self.window.isMiniaturized { self.window.deminiaturize(nil) }
            NSApp.setActivationPolicy(hide ? .accessory : .regular)
            if open { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.show() } }
            // macOS puts the windows of an app away when it leaves the Dock
        }.store(in: &bag)
        if settings.textFirst { ScreenText.prepare() }
        if let history {
            func tidy() { Task.detached(priority: .background) { history.tidy() } }
            tidy()
            let t = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { _ in tidy() }
            t.tolerance = 1800
        }
        makePanel()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Icons.menuBar()
        statusItem.menu = makeStatusMenu()

        agent.onControl = { [weak self] in self?.controlStarted() }
        agent.onFinish = { [weak self] in self?.finished() }
        agent.clickThrough = { [weak self] in self?.panel.ignoresMouseEvents = $0 }
        agent.$question.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] in self?.questionChanged($0) }.store(in: &bag)
        agent.$phase.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] in self?.phaseChanged($0) }.store(in: &bag)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification).sink { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if let app, app.processIdentifier != getpid() { self?.lastApp = app }
        }.store(in: &bag)
        lastApp = NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == getpid() ? nil : $0 }


        HotKey.shared.action = { [weak self] in self?.toggleOrb() }
        if !HotKey.shared.register(settings.shortcut) {
            agent.log.append(LogLine(kind: .error, text: "The shortcut \(settings.shortcut.label) is taken by another app. Choose a new one in Settings."))
        }
        show()
    }

    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows f: Bool) -> Bool { show(); return false }
    func applicationWillTerminate(_ n: Notification) { agent.stop(); agent.mac.releaseAll() }

    private var monitors: [Any] = []
    /// Orbyz only follows the mouse and keyboard while it is busy.
    private func watchInput(_ on: Bool) {
        guard on == monitors.isEmpty else { return }
        monitors.forEach(NSEvent.removeMonitor); monitors = []
        guard on else { return }
        let mask: NSEvent.EventTypeMask = [.keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown]
        monitors = [NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] e in self?.watch(e) },
                    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in self?.watch(e); return e }].compactMap { $0 }
    }

    /// The user's own input always wins: Esc twice stops, moving the mouse pauses.
    private func watch(_ e: NSEvent) {
        guard agent.running, e.cgEvent?.getIntegerValueField(.eventSourceUserData) != syntheticTag else { return }
        if e.type == .keyDown {
            guard e.keyCode == UInt16(kVK_Escape), !e.isARepeat else { return }
            if Date().timeIntervalSince(lastEsc) < 0.6 { agent.stop() }
            lastEsc = Date()
            return
        }
        guard agent.controlling, agent.phase == .thinking || agent.phase == .acting, Date() > agent.ignoreMouseUntil else { return }
        if e.type != .mouseMoved { agent.pause(); return }
        if Date().timeIntervalSince(travelStart) > 0.5 { travel = 0; travelStart = Date() }
        travel += hypot(e.deltaX, e.deltaY)
        if travel > 60 { travel = 0; agent.pause() }
    }

    // MARK: The orb

    private func makePanel() {
        panel = OrbPanel(contentRect: NSRect(origin: .zero, size: OrbCard.window), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let actions = OrbActions(submit: { [weak self] in self?.submit(self?.state.text ?? "") }, talk: { [weak self] in self?.talk() },
                                 openChat: { [weak self] in self?.closeOrb(); self?.show() }, close: { [weak self] in self?.closeOrb() },
                                 drag: { [weak self] in self?.drag(ended: $0) }, resized: { [weak self] in self?.resized($0) })
        let host = FirstClickView(rootView: OrbCard(state: state, agent: agent, settings: settings, voice: voice, act: actions))
        host.sizingOptions = []
        panel.contentView = host
        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: panel).sink { [weak self] _ in
            guard let self, self.state.answer.isEmpty, !self.state.corner, !self.agent.running, !self.voice.requesting else { return }
            if self.stays { self.tuck() } else { self.closeOrb() } // an answer stays until it is closed
        }.store(in: &bag)
    }

    private func toggleOrb() {
        if agent.controlling { return }
        if state.open, panel.isKeyWindow, !state.corner { closeOrb(); return }
        openOrb()
    }

    func openOrb() {
        let glide = state.open && state.corner
        if !agent.running { state.text = ""; state.answer = ""; agent.newChat() }
        if settings.voiceEngine == .local, settings.voiceMode || settings.speakReplies { LocalTalker.warm() }
        if settings.provider == "gemini", !settings.keys.isEmpty { GeminiBrain.connect() }
        let mouse = NSEvent.mouseLocation
        let f = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame ?? .zero
        let target = NSRect(x: f.midX - OrbCard.window.width / 2, y: f.maxY - f.height * 0.08 - OrbCard.window.height, width: OrbCard.window.width, height: OrbCard.window.height)
        if glide { growAround(); move(to: target) } else { gliding += 1; panel.setFrame(target, display: true) }
        state.corner = false
        panel.wantsKeyboard = true
        panel.makeKeyAndOrderFront(nil)
        state.open = true
        state.focusTick += 1
        if settings.voiceMode, !muted { listen() }
    }

    /// Lets the closing animation finish before the window goes away.
    private func closeOrb() {
        guard state.open, !agent.controlling else { return }
        if agent.running, fromOrb { agent.stop() }
        voice.stop(); voice.hush()
        state.open = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { [self] in if !state.open { panel.orderOut(nil) } }
    }

    private func talk() {
        if agent.question != nil { voice.listening ? voice.stop() : answerByVoice(); return }
        guard settings.voiceMode, !agent.running else { return }
        if voice.speaking { voice.stop(); voice.hush(); listen(); return }
        voice.listening ? voice.stop() : listen()
    }

    /// The microphone stays on for as long as the orb is open.
    private var always: Bool { settings.voiceMode && settings.alwaysListen }

    private var stays: Bool { always || settings.stayOpen }

    private func listen() { voice.hear(forever: always) { [weak self] in if !$0.isEmpty { self?.submit($0) } } }

    func answerAloud(_ text: String) {
        guard settings.voiceMode || settings.speakReplies else { return }
        voice.canBeInterrupted = settings.voiceMode && settings.interrupt && !muted
        voice.say(text) { [weak self] in self?.listenOn() }
        if settings.voiceMode, settings.interrupt, !muted { voice.hear(forever: always, over: text) { [weak self] in if !$0.isEmpty { self?.submit($0) } } }
    }

    /// After an answer: wait for the next thing the user says.
    private func listenOn() {
        guard settings.voiceMode, !muted, state.open, !agent.running, !voice.listening, !voice.speaking else { return }
        listen()
    }

    /// Out of the way in the corner, but still open and listening.
    private func tuck() {
        guard state.open, !state.corner else { return }
        releaseKeyboard()
        growAround()
        state.corner = true
        move(to: cornerFrame(OrbCard.window))
    }

    func submit(_ raw: String) {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        state.text = ""
        if agent.question != nil { agent.answer(t); return }
        guard !agent.running else { return }
        if Goodbye.said(t) { closeOrb(); return }
        voice.stop(); voice.hush()
        state.asked = t; state.answer = ""
        fromOrb = true
        agent.run(t)
    }

    /// The model wants to use the Mac: glide to the corner and give the keyboard back.
    func controlStarted() {
        window.orderOut(nil)
        releaseKeyboard()
        let was = state.open
        if was, !state.corner { growAround() }
        state.answer = ""; state.corner = true; state.open = true
        let target = cornerFrame(OrbCard.window)
        if was { move(to: target) } else { panel.setFrame(target, display: true); trimSoon() }
        panel.orderFrontRegardless()
        // From the chat window, focus must go back to the app the user was in.
        if NSApp.isActive {
            let app = lastApp.flatMap { $0.isTerminated ? nil : $0 } ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
            if let app { NSApp.yieldActivation(to: app); app.activate() }
        }
        phaseChanged(agent.phase)
    }

    private func releaseKeyboard() {
        panel.wantsKeyboard = false
        if panel.isKeyWindow { panel.orderOut(nil); panel.orderFrontRegardless() }
    }

    private func finished() {
        voice.stop(); ear = .off
        let last = agent.log.last, text = last?.text ?? ""
        if fromOrb {
            fromOrb = false
            guard state.open else { return } // closed while thinking
            state.failed = last?.kind == .error
            state.answer = text
            panel.wantsKeyboard = true // available again, but not taken: the user may be typing elsewhere
            if agent.wasDirect, !state.failed {
                // The app that just opened gets the keyboard, and the orb leaves by itself.
                if stays { tuck(); releaseKeyboard(); listenOn(); return }
                releaseKeyboard()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [self] in
                    if state.answer == text, !agent.running, !voice.listening, !stays { closeOrb() }
                }
                return
            }
            answerAloud(text)
        } else if agent.wasDirect, last?.kind != .error {
            return // do not jump in front of the app that just opened
        } else {
            closeOrb(); show()
            if settings.speakReplies { voice.say(text) }
        }
    }

    private func questionChanged(_ q: String?) {
        guard let q else { voice.stop(); voice.hush(); ear = .off; if agent.controlling { releaseKeyboard() }; phaseChanged(agent.phase); return }
        if settings.voiceMode { voice.say(q) { [weak self] in self?.answerByVoice() } }
        else {
            panel.wantsKeyboard = true; panel.makeKeyAndOrderFront(nil); state.focusTick += 1
            if settings.speakReplies { voice.say(q) }
        }
    }

    private func answerByVoice() {
        voice.hear(forever: always) { [weak self] t in if !t.isEmpty, self?.agent.question != nil { self?.agent.answer(t) } }
    }

    private enum Ear { case off, resume, interrupt }
    private var ear = Ear.off
    var muted = false // the demo leaves the microphone alone
    private func phaseChanged(_ p: Agent.Phase) {
        watchInput(p != .idle)
        let working = agent.controlling && (p == .thinking || p == .acting)
        let want: Ear = muted ? .off : p == .paused && (settings.voiceMode || Voice.allowed) ? .resume : working && always ? .interrupt : .off
        guard want != ear else { return }
        let had = ear
        ear = want
        if want == .off { if had != .off { voice.stop() }; return }
        voice.watch { [weak self] said in
            guard let self, let command = want == .resume ? PauseCommand.parse(said) : PauseCommand.interrupt(said) else { return false }
            DispatchQueue.main.async {
                switch command { case .resume: self.agent.resume(); case .pause: self.agent.pause(); case .stop: self.agent.stop() }
            }
            return true
        }
    }

    // MARK: Moving the panel

    private func cornerFrame(_ size: CGSize) -> NSRect {
        let main = (NSScreen.screens.first ?? NSScreen.main)?.visibleFrame ?? .zero
        var a = anchor ?? NSPoint(x: main.maxX - 14, y: main.maxY - 14)
        if !NSScreen.screens.contains(where: { $0.frame.contains(NSPoint(x: a.x - 40, y: a.y - 40)) }) { a = NSPoint(x: main.maxX - 14, y: main.maxY - 14) }
        return NSRect(x: a.x + OrbCard.margin - size.width, y: a.y + OrbCard.margin - size.height, width: size.width, height: size.height)
    }
    private var trimmed: CGSize { CGSize(width: cardSize.width + OrbCard.margin * 2, height: cardSize.height + OrbCard.margin * 2) }

    /// Full size window around the card where it is now, so nothing is cut off while it changes shape.
    private func growAround() {
        gliding += 1
        guard panel.frame.size != OrbCard.window else { return }
        let f = panel.frame
        panel.setFrame(NSRect(x: f.maxX - OrbCard.window.width, y: f.maxY - OrbCard.window.height, width: OrbCard.window.width, height: OrbCard.window.height), display: true)
    }

    private func move(to f: NSRect) {
        gliding += 1
        let calm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { c in
            c.duration = calm ? 0 : 0.7
            c.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0.0, 0.1, 1.0)
            panel.animator().setFrame(f, display: true)
        }
        trimSoon()
    }

    /// Once still, shrink the invisible part of the window so it never blocks clicks.
    private func trimSoon() {
        gliding += 1
        let mine = gliding
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            guard mine == gliding else { return }
            gliding = 0
            if state.corner, dragFrom == nil { panel.setFrame(cornerFrame(trimmed), display: true) }
        }
    }

    private func resized(_ s: CGSize) {
        cardSize = s
        guard state.corner, gliding == 0, dragFrom == nil else { return }
        // Grow at once, but wait for the animation before shrinking.
        let now = panel.frame.size
        if trimmed.height > now.height || trimmed.width > now.width {
            panel.setFrame(cornerFrame(CGSize(width: max(now.width, trimmed.width), height: max(now.height, trimmed.height))), display: true)
        }
        trimSoon(); gliding = max(gliding, 1)
    }

    private func drag(ended: Bool) {
        let m = NSEvent.mouseLocation
        if dragFrom == nil { gliding += 1; dragFrom = (m, panel.frame.origin) }
        if let d = dragFrom { panel.setFrameOrigin(NSPoint(x: d.origin.x + m.x - d.mouse.x, y: d.origin.y + m.y - d.mouse.y)) }
        guard ended else { return }
        dragFrom = nil
        if state.corner { anchor = NSPoint(x: panel.frame.maxX - OrbCard.margin, y: panel.frame.maxY - OrbCard.margin) }
        trimSoon()
    }

    // MARK: Menus

    @objc func show() {
        // Without a Dock icon, the polite way of asking is often ignored by macOS.
        if settings.hideDock || !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) } else { NSApp.activate() }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil); window.orderFrontRegardless()
    }
    @objc private func openSettings() { show(); settings.showSettings = true }
    @objc private func askOrb() { DispatchQueue.main.async { self.openOrb() } }
    @objc private func checkForUpdates() {
        Task {
            await updater.check()
            let a = NSAlert()
            switch updater.state {
            case .available(let r):
                a.messageText = "Orbyz \(r.version) is available"
                a.informativeText = "You have \(Updater.version). Your settings, keys and shortcut are kept."
                a.addButton(withTitle: "Install and Reopen"); a.addButton(withTitle: "Later")
                NSApp.activate()
                guard a.runModal() == .alertFirstButtonReturn else { return }
                await updater.install(r)
                if case .failed(let m) = updater.state { tell("The update was not installed", m) }
            case .failed(let m): tell("Updates could not be checked", m)
            default: tell("You have the latest version", "Orbyz \(Updater.version)")
            }
        }
    }
    private func tell(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        NSApp.activate(); a.runModal()
    }

    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        if i.action == #selector(askOrb) { return !agent.running }
        if i.action == #selector(checkForUpdates) { return !agent.running && updater.state != .checking && updater.state != .installing }
        if i.action == #selector(show) || i.action == #selector(openSettings) { return !agent.controlling }
        return true
    }

    private func makeStatusMenu() -> NSMenu {
        let m = NSMenu()
        func add(_ t: String, _ a: Selector) { let i = m.addItem(withTitle: t, action: a, keyEquivalent: ""); i.target = self }
        add("Ask…", #selector(askOrb))
        add("Open Orbyz", #selector(show))
        m.addItem(.separator())
        add("Settings…", #selector(openSettings))
        add("Check for Updates…", #selector(checkForUpdates))
        m.addItem(.separator())
        m.addItem(withTitle: "Quit Orbyz", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        return m
    }

    private func makeMenu() -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String)]) {
            let m = NSMenu(title: title), i = NSMenuItem()
            items.forEach { m.addItem(withTitle: $0.0, action: $0.1, keyEquivalent: $0.2) }
            i.submenu = m; bar.addItem(i)
        }
        add("Orbyz", [("Settings…", #selector(openSettings), ","), ("Check for Updates…", #selector(checkForUpdates), ""),
                         ("Hide Orbyz", #selector(NSApplication.hide(_:)), "h"), ("Quit Orbyz", #selector(NSApplication.terminate(_:)), "q")])
        add("Edit", [("Undo", Selector(("undo:")), "z"), ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
                     ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")])
        add("Window", [("Close", #selector(NSWindow.performClose(_:)), "w"), ("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
        return bar
    }
}

if CommandLine.arguments.contains("--voice-helper") { LocalTalker.serve() }
if CommandLine.arguments.contains("--selftest"), !CommandLine.arguments.contains("demo") {
    Task { @MainActor in exit(await SelfTest.run(CommandLine.arguments) ? 0 : 1) }
    RunLoop.main.run()
} else {
    MainActor.assumeIsolated {
        let demo = CommandLine.arguments.contains("demo")
        let delegate = AppDelegate(settings: demo ? AppSettings(loadKeys: false, defaults: UserDefaults(suiteName: "local.deskhand.app.test")!) : AppSettings(), history: demo ? nil : History())
        NSApplication.shared.delegate = delegate // weak, but run() below keeps `delegate` alive
        NSApplication.shared.setActivationPolicy(delegate.settings.hideDock ? .accessory : .regular)
        if CommandLine.arguments.contains("voice") { Task { @MainActor in await SelfTest.talk(delegate, CommandLine.arguments) } }
        else if demo { Task { @MainActor in await SelfTest.demo(delegate, to: CommandLine.arguments.last!) } }
        withExtendedLifetime(delegate) { NSApplication.shared.run() }
    }
}
