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
            LabeledContent("Shortcut") {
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
