import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

/// Never takes the keyboard away from the app being operated, except to answer a question.
final class HUDPanel: NSPanel {
    var wantsKeyboard = false
    override var canBecomeKey: Bool { wantsKeyboard }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let settings = AppSettings()
    lazy var agent = Agent(settings: settings)
    let voice = Voice()
    let quick = QuickState()
    var fromQuick = false
    var window: NSWindow!, hud: HUDPanel!, quickPanel: HUDPanel!, statusItem: NSStatusItem!
    var lastApp: NSRunningApplication?
    var bag = Set<AnyCancellable>()
    var lastEsc = Date.distantPast
    var travel = 0.0, travelStart = Date.distantPast

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.mainMenu = makeMenu()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 580),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Deskhand"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainView(agent: agent, settings: settings, voice: voice))
        window.center()
        window.setFrameAutosaveName("main")

        hud = HUDPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        hud.level = .statusBar
        hud.isOpaque = false; hud.backgroundColor = .clear; hud.hasShadow = true
        hud.hidesOnDeactivate = false
        hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let host = NSHostingController(rootView: HUDView(agent: agent))
        host.sizingOptions = [.preferredContentSize]
        hud.contentViewController = host

        quickPanel = HUDPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        quickPanel.wantsKeyboard = true
        quickPanel.level = .floating
        quickPanel.isOpaque = false; quickPanel.backgroundColor = .clear; quickPanel.hasShadow = false
        quickPanel.hidesOnDeactivate = false
        quickPanel.isMovableByWindowBackground = true
        quickPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let quickHost = NSHostingController(rootView: QuickView(state: quick, submit: { [weak self] in self?.quickSubmit() },
            openChat: { [weak self] in self?.closeQuick(); self?.show() }, close: { [weak self] in self?.closeQuick() }))
        quickHost.sizingOptions = []
        quickPanel.contentViewController = quickHost
        quickPanel.setContentSize(QuickView.window)
        NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: quickPanel).sink { [weak self] _ in
            guard let self, self.quick.answer.isEmpty else { return } // an answer stays until it is closed
            self.closeQuick()
        }.store(in: &bag)
        settings.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in
            guard let self else { return }
            self.window.subtitle = self.settings.brainName
        }.store(in: &bag)
        window.subtitle = settings.brainName

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Deskhand")
        statusItem.button?.action = #selector(statusClicked); statusItem.button?.target = self

        agent.onStart = { [weak self] in self?.started() }
        agent.onFinish = { [weak self] in self?.finished() }
        agent.clickThrough = { [weak self] in self?.hud.ignoresMouseEvents = $0 }
        agent.speak = { [weak self] in if self?.settings.speakReplies == true { self?.voice.say($0) } }
        agent.$question.dropFirst().removeDuplicates().sink { [weak self] q in self?.keyboardToHUD(q != nil) }.store(in: &bag)
        agent.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.placeHUD() }.store(in: &bag)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification).sink { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if let app, app.processIdentifier != getpid() { self?.lastApp = app }
        }.store(in: &bag)
        lastApp = NSWorkspace.shared.frontmostApplication.flatMap { $0.processIdentifier == getpid() ? nil : $0 }

        let mask: NSEvent.EventTypeMask = [.keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown]
        NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] e in self?.watch(e) }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in self?.watch(e); return e }

        HotKey.shared.action = { [weak self] in self?.toggleQuick() }
        if !HotKey.shared.register(settings.shortcut) {
            agent.log.append(LogLine(kind: .error, text: "The shortcut \(settings.shortcut.label) is taken by another app. Choose a new one in Settings."))
        }
        show()
    }

    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows f: Bool) -> Bool { show(); return false }
    func applicationWillTerminate(_ n: Notification) { agent.stop(); agent.mac.releaseAll() }

    /// The user's own input always wins: Esc twice stops, moving the mouse pauses.
    private func watch(_ e: NSEvent) {
        guard agent.running, e.cgEvent?.getIntegerValueField(.eventSourceUserData) != syntheticTag else { return }
        if e.type == .keyDown {
            guard e.keyCode == UInt16(kVK_Escape), !e.isARepeat else { return }
            if Date().timeIntervalSince(lastEsc) < 0.6 { agent.stop() }
            lastEsc = Date()
            return
        }
        guard agent.phase == .thinking || agent.phase == .acting, Date() > agent.ignoreMouseUntil else { return }
        if e.type != .mouseMoved { agent.pause(); return }
        if Date().timeIntervalSince(travelStart) > 0.5 { travel = 0; travelStart = Date() }
        travel += hypot(e.deltaX, e.deltaY)
        if travel > 100 { travel = 0; agent.pause() }
    }

    private func started() {
        window.orderOut(nil); closeQuick()
        placeHUD(); hud.orderFrontRegardless()
        // Hand focus back, or the assistant would type into its own window.
        let target = lastApp.flatMap { $0.isTerminated ? nil : $0 }
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        if let target { NSApp.yieldActivation(to: target); target.activate() }
    }

    private func finished() {
        hud.orderOut(nil)
        if fromQuick { showAnswer() } else { show() }
    }

    private func keyboardToHUD(_ on: Bool) {
        hud.wantsKeyboard = on
        guard hud.isVisible else { return }
        if on { hud.makeKeyAndOrderFront(nil) } else { hud.orderOut(nil); hud.orderFrontRegardless() }
    }

    private func placeHUD() {
        DispatchQueue.main.async { [self] in
            guard let screen = NSScreen.screens.first, let size = hud.contentViewController?.preferredContentSize, size.width > 0 else { return }
            let f = screen.visibleFrame
            hud.setFrame(NSRect(x: f.midX - size.width / 2, y: f.maxY - size.height - 8, width: size.width, height: size.height), display: true)
        }
    }

    private func show() { NSApp.activate(); window.makeKeyAndOrderFront(nil) }

    @objc private func statusClicked() {
        if agent.running { return }
        if window.isVisible, NSApp.isActive { window.orderOut(nil); NSApp.hide(nil) } else { show() }
    }

    // MARK: Quick ask

    private func toggleQuick() {
        guard !agent.running else { return }
        if quick.open, quickPanel.isKeyWindow { closeQuick(); return }
        if !quick.open {
            quick.text = ""; quick.answer = ""
            let mouse = NSEvent.mouseLocation
            if let f = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame {
                quickPanel.setFrameTopLeftPoint(NSPoint(x: f.midX - QuickView.window.width / 2, y: f.maxY - f.height * 0.08))
            }
        }
        quickPanel.makeKeyAndOrderFront(nil)
        quick.open = true
        quick.focusTick += 1
    }

    /// Lets the closing animation finish before the window goes away.
    private func closeQuick() {
        guard quick.open else { return }
        quick.open = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { [self] in if !quick.open { quickPanel.orderOut(nil) } }
    }

    private func quickSubmit() {
        let t = quick.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !agent.running else { return }
        quick.asked = t; quick.text = ""
        fromQuick = true
        agent.run(t)
        if !agent.running { showAnswer() } // for example, a missing permission
    }

    private func showAnswer() {
        fromQuick = false
        quick.failed = agent.log.last?.kind == .error
        quick.answer = agent.log.last?.text ?? ""
        quick.open = true
        quickPanel.orderFrontRegardless() // without taking the keyboard: the user may be typing elsewhere
    }

    private func makeMenu() -> NSMenu {
        let bar = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String)]) {
            let m = NSMenu(title: title), i = NSMenuItem()
            items.forEach { m.addItem(withTitle: $0.0, action: $0.1, keyEquivalent: $0.2) }
            i.submenu = m; bar.addItem(i)
        }
        add("Deskhand", [("Hide Deskhand", #selector(NSApplication.hide(_:)), "h"), ("Quit Deskhand", #selector(NSApplication.terminate(_:)), "q")])
        add("Edit", [("Undo", Selector(("undo:")), "z"), ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
                     ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")])
        add("Window", [("Close", #selector(NSWindow.performClose(_:)), "w"), ("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
        return bar
    }
}

if CommandLine.arguments.contains("--selftest") {
    Task { @MainActor in exit(await SelfTest.run(CommandLine.arguments) ? 0 : 1) }
    RunLoop.main.run()
} else {
    MainActor.assumeIsolated {
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate // weak, but run() below keeps `delegate` alive
        NSApplication.shared.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { NSApplication.shared.run() }
    }
}
