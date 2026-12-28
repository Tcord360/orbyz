import Combine
import SwiftUI

struct MainView: View {
    @ObservedObject var agent: Agent
    @ObservedObject var settings: AppSettings
    @ObservedObject var voice: Voice
    @State private var text = ""
    @ObservedObject var updater: Updater
    @State private var canControl = MacControl.canControl
    @State private var canSee = MacControl.canSee
    @State private var showHistory = false
    @FocusState private var typing: Bool
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            if !canControl || !canSee { permissions; Divider() }
            conversation
            Divider()
            composer
        }
        .frame(minWidth: 420, minHeight: 460)
        .toolbar {
            ToolbarItemGroup {
                Button { agent.newChat() } label: { Label("New chat", systemImage: "square.and.pencil") }.disabled(agent.running)
                if agent.history != nil { Button { showHistory = true } label: { Label("History", systemImage: "clock") }.help("Earlier conversations") }
                Button { settings.showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
            }
        }
        .sheet(isPresented: $settings.showSettings) { SettingsView(settings: settings, updater: updater, voice: voice) }
        .sheet(isPresented: $showHistory) { if let h = agent.history { HistoryView(history: h, agent: agent) } }
        .onReceive(tick) { _ in canControl = MacControl.canControl; canSee = MacControl.canSee }
        .onReceive(voice.$transcript) { if voice.listening { text = $0 } }
        .onAppear { typing = true }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Two permissions are needed").font(.headline)
            row("Accessibility", "to use the mouse and keyboard", canControl) { MacControl.askControl() }
            row("Screen Recording", "to see the screen", canSee) { MacControl.askSee() }
            Text("Switch Orbyz on in the list that opens. If it isn’t listed, click + there and choose Orbyz, or drag it in from Finder. Then quit and reopen Orbyz.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Show Orbyz in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }.controlSize(.small)
        }
        .padding().frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.4))
    }

    private func row(_ name: String, _ why: String, _ ok: Bool, _ ask: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok ? .green : .secondary)
            Text("\(name) ").bold() + Text(why)
            Spacer()
            if !ok { Button("Allow…", action: ask) }
        }
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if agent.log.isEmpty {
                        Text("What should I do on your Mac?").font(.title2.bold())
                        Text("For example: “Open Calculator and work out 18% of 240”, or “Make a note with a packing list for three days in Rome”.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(agent.log) { line($0).id($0.id) }
                }
                .padding().frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: agent.log.count) { if let id = agent.log.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
        }
    }

    @ViewBuilder private func line(_ l: LogLine) -> some View {
        switch l.kind {
        case .user:
            Text(l.text).textSelection(.enabled).padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant: Text(l.text).textSelection(.enabled).padding(.vertical, 4)
        case .step: Text(l.text).font(.callout).foregroundStyle(.secondary).lineLimit(3)
        case .error: Label(l.text, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let e = voice.error { Text(e).font(.caption).foregroundStyle(.red) }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Ask or give a task", text: $text, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...6).focused($typing).onSubmit(send).padding(.vertical, 5)
                Button { voice.toggle() } label: {
                    Image(systemName: voice.listening ? "mic.fill" : "mic").foregroundStyle(voice.listening ? .red : .primary)
                }
                .help(voice.listening ? "Stop listening" : "Speak").accessibilityLabel(voice.listening ? "Stop listening" : "Speak")
                if agent.running { Button("Stop") { agent.stop() } }
                else { Button("Start", action: send).buttonStyle(.borderedProminent).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty) }
            }
        }
        .padding(12)
    }

    private func send() {
        guard !agent.running else { return }
        voice.stop()
        let t = text; text = ""
        agent.run(t)
    }
}

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var updater: Updater
    let voice: Voice
    @Environment(\.dismiss) private var dismiss
    @StateObject private var voiceModel = VoiceModel()
    @State private var newKey = ""
    @State private var keyError: String?
    @State private var localModels: [String] = []
    @State private var localNote = ""

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker("Model runs", selection: $settings.provider) {
                    Text("With Gemini").tag("gemini"); Text("On a local server").tag("local")
                }.pickerStyle(.segmented)

                if settings.provider == "gemini" { gemini } else { local }

                Section("Orb") {
                    ShortcutRecorder(settings: settings)
                    Toggle("Talk instead of typing", isOn: $settings.voiceMode)
                        .onChange(of: settings.voiceMode) { if settings.voiceMode { voice.requestAccess() } }
                    Text("The orb starts listening as soon as you open it, answers aloud, and has no text field. Your speech is turned into text on this Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                    if settings.voiceMode {
                        Toggle("Interrupt by talking", isOn: $settings.interrupt)
                        Text("Start talking while the orb reads an answer and it falls silent and listens. Saying “stop” or “wait” only silences it. Works best with headphones or at a normal volume.")
                            .font(.caption).foregroundStyle(.secondary)
                        Toggle("Always listening", isOn: $settings.alwaysListen)
                        Text("The orb stays open and keeps listening until you close it, except while it talks. Anything it hears nearby is treated as a request and sent to your model.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Only close when I say so", isOn: $settings.stayOpen)
                    Text("The orb never closes by itself. Click elsewhere and it waits in the corner. Close it with ×, Esc or your shortcut, or say or type “close” or “goodbye”.")
                        .font(.caption).foregroundStyle(.secondary)
                    if Voice.languages.count > 1 {
                        Picker("I speak", selection: $settings.speechLanguage) {
                            Text("Same as this Mac").tag("")
                            Text("Automatic: " + Voice.languages.prefix(2).map { Locale.current.localizedString(forLanguageCode: String($0.prefix(2))) ?? $0 }.joined(separator: " or ")).tag("auto")
                            ForEach(Voice.languages, id: \.self) { Text(Locale.current.localizedString(forIdentifier: $0) ?? $0).tag($0) }
                        }
                    }
                }

                VoiceSection(settings: settings, voice: voice, model: voiceModel)

                Section("Control") {
                    Toggle("Read the screen as text first", isOn: $settings.textFirst)
                    Text("Faster steps. Your Mac reads the words and buttons itself, and a screenshot is only sent when that isn’t enough.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Ask before every step", isOn: $settings.askEveryStep)
                    Toggle("Work without asking first", isOn: $settings.noWarnings)
                    Text(settings.noWarnings ? "Orbyz sends, deletes, changes settings and uses the terminal without asking. Mistakes may be impossible to undo. It still asks about purchases and passwords, and when Google requires it."
                        : "Orbyz asks before steps that look risky, such as sending, buying, deleting or using a terminal. It can miss some, so watch it work.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Read answers aloud", isOn: $settings.speakReplies)
                }

                Section("App") {
                    Toggle("Hide from the Dock", isOn: $settings.hideDock)
                    Text("Orbyz stays in the menu bar and your shortcut keeps working. Open the chat or settings, or quit, from the menu bar icon.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("Updates") { updates }
            }
            .formStyle(.grouped)
            HStack { Spacer(); Button("Done") { addKey(); if keyError == nil { dismiss() } }.keyboardShortcut(.defaultAction) }.padding()
        }
        .frame(width: 480, height: 540)
    }

    @ViewBuilder private var updates: some View {
        LabeledContent("Version \(Updater.version)") {
            switch updater.state {
            case .checking: ProgressView().controlSize(.small)
            case .installing: HStack { Text("Installing…"); ProgressView().controlSize(.small) }
            case .available(let r): Button("Install \(r.version) and reopen") { Task { await updater.install(r) } }.buttonStyle(.borderedProminent)
            default: Button("Check for updates") { Task { await updater.check() } }
            }
        }
        switch updater.state {
        case .current: Text("You have the latest version.").font(.caption).foregroundStyle(.secondary)
        case .available: Text("Your settings, keys and shortcut are kept.").font(.caption).foregroundStyle(.secondary)
        case .failed(let m): Text(m).font(.caption).foregroundStyle(.red)
        default: EmptyView()
        }
    }

    @ViewBuilder private var gemini: some View {
        Section("Gemini API keys") {
            ForEach(settings.keys, id: \.self) { k in
                HStack {
                    Text("Key ending in \(String(k.suffix(4)))")
                    Spacer()
                    Button("Remove") { keyError = settings.removeKey(k) }
                }
            }
            HStack {
                SecureField("Add a key", text: $newKey, prompt: Text("Paste your key")).onSubmit(addKey)
                Button("Add", action: addKey).disabled(newKey.isEmpty)
            }
            if let keyError { Text(keyError).font(.caption).foregroundStyle(.red) }
            Text("Keys are kept in a file on this Mac that only your account can read. With several keys, the next one is used when one is rejected or reaches its limit. Get a key at aistudio.google.com.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("Gemini model") {
            Picker("Model", selection: $settings.geminiModel) { ForEach(GeminiBrain.models, id: \.self) { Text($0) } }
                .onChange(of: settings.geminiModel) { if settings.thinking == "minimal", !GeminiBrain.quick.contains(settings.geminiModel) { settings.thinking = "low" } }
            Picker("For tasks on your Mac", selection: $settings.macModel) {
                Text("Same model").tag(""); Text("\(GeminiBrain.cheap) (cheapest)").tag(GeminiBrain.cheap)
            }
            Picker("Thinking", selection: $settings.thinking) {
                if GeminiBrain.quick.contains(settings.geminiModel) { Text("Minimal (fastest, aims less well)").tag("minimal") }
                Text("Low (faster)").tag("low"); Text("Medium").tag("medium"); Text("High (more careful)").tag("high"); Text("Model default").tag("default")
            }
            Text("Your messages are sent to Google. Screenshots are sent only while Orbyz uses your Mac. On Google’s free tier they may be used to improve its products.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var local: some View {
        Section("Local server") {
            TextField("Address", text: $settings.localBase)
            HStack {
                Button("LM Studio") { settings.localBase = "http://127.0.0.1:1234/v1" }
                Button("Ollama") { settings.localBase = "http://127.0.0.1:11434/v1" }
                Spacer()
                Button("Refresh") { Task { await refresh() } }
            }
            Picker("Model", selection: $settings.localModel) {
                Text("Choose…").tag("")
                ForEach(Array(Set(localModels + [settings.localModel])).filter { !$0.isEmpty }.sorted(), id: \.self) { Text($0) }
            }
            Toggle("Skip thinking (faster, aims less well)", isOn: $settings.localFast)
            if !localNote.isEmpty { Text(localNote).font(.caption).foregroundStyle(.secondary) }
            if !settings.localIsThisMac {
                Text("This address is not on this Mac, so screenshots will be sent to that machine.").font(.caption).foregroundStyle(.orange)
            }
            Text("Choose a model that can see images and use tools, with a context length of at least 16,000.").font(.caption).foregroundStyle(.secondary)
        }
        .task(id: settings.localBase) { await refresh() }
    }

    private func addKey() {
        guard !newKey.isEmpty else { keyError = nil; return }
        keyError = settings.addKey(newKey)
        if keyError == nil { newKey = "" }
    }

    private func refresh() async {
        do {
            localModels = try await LocalBrain.listModels(base: settings.localBase)
            localNote = localModels.isEmpty ? "The server is running but has no models." : ""
            if settings.localModel.isEmpty, localModels.count == 1 { settings.localModel = localModels[0] }
        } catch { localModels = []; localNote = "No server answered at this address. Start the server in LM Studio (Developer tab) or open Ollama, then refresh." }
    }
}
