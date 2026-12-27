import AppKit
import Carbon.HIToolbox
import SwiftUI

struct Shortcut: Codable, Equatable {
    var keyCode: UInt32, modifiers: UInt32, label: String
    static let standard = Shortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey), label: "⌃⌥Space")

    init(keyCode: UInt32, modifiers: UInt32, label: String) { (self.keyCode, self.modifiers, self.label) = (keyCode, modifiers, label) }

    /// Nil when the keys would get in the way of normal typing.
    init?(_ e: NSEvent) {
        let f = e.modifierFlags.intersection([.command, .option, .control, .shift])
        let names: [Int: String] = [kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete", kVK_LeftArrow: "←",
                                    kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3",
                                    kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
                                    kVK_F11: "F11", kVK_F12: "F12"]
        let name = names[Int(e.keyCode)] ?? (e.charactersIgnoringModifiers ?? "").uppercased()
        let isF = name.count > 1 && name.hasPrefix("F")
        guard !name.isEmpty, isF || !f.intersection([.command, .option, .control]).isEmpty else { return nil }
        var m = 0, s = ""
        if f.contains(.control) { m |= controlKey; s += "⌃" }
        if f.contains(.option) { m |= optionKey; s += "⌥" }
        if f.contains(.shift) { m |= shiftKey; s += "⇧" }
        if f.contains(.command) { m |= cmdKey; s += "⌘" }
        self.init(keyCode: UInt32(e.keyCode), modifiers: UInt32(m), label: s + name)
    }
}

/// One system-wide shortcut.
@MainActor
final class HotKey {
    static let shared = HotKey()
    var action: () -> Void = {}
    private var ref: EventHotKeyRef?
    private var installed = false

    func register(_ s: Shortcut) -> Bool {
        unregister()
        if !installed {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { HotKey.shared.action() } }
                return noErr
            }, 1, &type, nil, nil)
            installed = true
        }
        return RegisterEventHotKey(s.keyCode, s.modifiers, EventHotKeyID(signature: 0x4445534B, id: 1), GetApplicationEventTarget(), 0, &ref) == noErr
    }
    func unregister() { if let ref { UnregisterEventHotKey(ref) }; ref = nil }
}

/// Click, then press the keys you want.
struct ShortcutRecorder: View {
    @ObservedObject var settings: AppSettings
    @State private var monitor: Any?
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Quick ask shortcut") {
                Button(monitor == nil ? settings.shortcut.label : "Press the new keys…") { monitor == nil ? start() : finish(nil) }
            }
            Text(note.isEmpty ? "Click it, then press the keys you want. Press Esc to cancel." : note)
                .font(.caption).foregroundStyle(note.isEmpty ? Color.secondary : .red)
        }
        .onDisappear { if monitor != nil { finish(nil) } }
    }

    private func start() {
        note = ""
        HotKey.shared.unregister() // so the current shortcut can be pressed again
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == UInt16(kVK_Escape) { finish(nil) }
            else if let s = Shortcut(e) { finish(s) }
            else { note = "Include ⌘, ⌥ or ⌃, or use a function key." }
            return nil
        }
    }

    private func finish(_ new: Shortcut?) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil; note = ""
        if let new, HotKey.shared.register(new) { settings.shortcut = new; return }
        if new != nil { note = "Another app already uses that shortcut." }
        _ = HotKey.shared.register(settings.shortcut)
    }
}

@MainActor
final class QuickState: ObservableObject {
    @Published var text = ""
    @Published var asked = ""
    @Published var answer = ""
    @Published var failed = false
    @Published var focusTick = 0
    @Published var open = false
}

/// Black card with the orb. The window around it never changes size: everything moves inside it, which keeps the motion smooth.
struct QuickView: View {
    static let window = NSSize(width: 520, height: 700)
    @ObservedObject var state: QuickState
    var submit: () -> Void
    var openChat: () -> Void
    var close: () -> Void
    @FocusState private var typing: Bool
    @State private var kick = 0.0
    @State private var hovering = false
    @State private var answerHeight = 20.0
    @Environment(\.accessibilityReduceMotion) private var calm

    private var answered: Bool { !state.answer.isEmpty }

    var body: some View {
        card
            .scaleEffect(state.open || calm ? 1 : 0.55, anchor: .center)
            .blur(radius: state.open || calm ? 0 : 14)
            .opacity(state.open ? 1 : 0)
            .padding(.top, 30)
            .frame(width: Self.window.width, height: Self.window.height, alignment: .top)
            .animation(calm ? .easeOut(duration: 0.15) : state.open ? .spring(duration: 0.55, bounce: 0.28) : .smooth(duration: 0.24), value: state.open)
            .animation(calm ? nil : .spring(duration: 0.6, bounce: 0.18), value: state.answer)
            .environment(\.colorScheme, .dark)
    }

    private var card: some View {
        VStack(spacing: 0) {
            OrbView(energy: calm ? 0 : min(1, 0.3 + kick), running: state.open && !calm)
                .frame(width: answered ? 130 : 330, height: answered ? 130 : 330)
                .padding(.top, answered ? 14 : 6)
            if answered {
                VStack(alignment: .leading, spacing: 8) {
                    Text(state.asked).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    ScrollView {
                        answer.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { answerHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(max(answerHeight, 20), 300))
                }
                .padding(.horizontal, 26).padding(.top, 6).padding(.bottom, 14)
                .transition(calm ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
            TextField("", text: $state.text, axis: .vertical)
                .accessibilityLabel("Ask or give a task")
                .background(alignment: answered ? .leading : .center) {
                    if state.text.isEmpty {
                        Text(answered ? "Ask a follow-up" : "Ask or give a task").foregroundStyle(.white.opacity(0.55)).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .textFieldStyle(.plain).font(.title3).foregroundStyle(.white).tint(Color(red: 1, green: 0.5, blue: 0.6))
                .multilineTextAlignment(answered ? .leading : .center)
                .lineLimit(1...4).focused($typing).onSubmit(submit)
                .padding(.horizontal, 26).padding(.bottom, 26)
        }
        .frame(width: 440)
        .background(.black, in: RoundedRectangle(cornerRadius: 34, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 34, style: .continuous).strokeBorder(.white.opacity(0.08)))
        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 14) {
                Button(action: openChat) { Image(systemName: "macwindow") }.help("Open the full chat").accessibilityLabel("Open the full chat")
                Button(action: close) { Image(systemName: "xmark") }.help("Close").accessibilityLabel("Close")
            }
            .buttonStyle(.plain).foregroundStyle(.white.opacity(hovering || answered ? 0.75 : 0.35)).padding(18)
        }
        .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
        .onHover { h in withAnimation(.easeOut(duration: 0.2)) { hovering = h } }
        .onExitCommand(perform: close)
        .onChange(of: state.focusTick) { typing = true }
        .onAppear { typing = true }
        .onChange(of: state.text) { kick = min(0.7, kick + 0.22) } // the orb stirs as you type
        .task(id: state.text) {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if !Task.isCancelled { kick = 0 }
        }
    }

    private var answer: some View {
        Text(state.answer).foregroundStyle(state.failed ? Color(red: 1, green: 0.5, blue: 0.45) : .white).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}
