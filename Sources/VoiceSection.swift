import SwiftUI

/// Settings: who reads the answers aloud.
struct VoiceSection: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var voice: Voice
    @ObservedObject var model: VoiceModel

    var body: some View {
        Section("Voice") {
            Picker("Answers spoken by", selection: $settings.voiceEngine) {
                Text("This Mac’s voice").tag(VoiceEngine.mac)
                Text("AI voice on this Mac").tag(VoiceEngine.local)
                Text("AI voice in the cloud").tag(VoiceEngine.cloud)
            }
            switch settings.voiceEngine {
            case .mac: EmptyView()
            case .local: local
            case .cloud:
                Picker("Voice", selection: $settings.cloudVoice) { ForEach(CloudTalker.voices, id: \.self) { Text($0).tag($0) } }
                note(settings.keys.isEmpty ? "Add a Gemini key above to use this voice." : "Uses your Gemini key and counts toward its limits. The text of each answer is sent to Google.")
            }
            if settings.voiceEngine != .local || model.state == .ready {
                Button(voice.speaking ? "Stop" : "Play a sample") {
                    voice.speechNote = nil
                    if voice.speaking { voice.hush() } else { voice.say("Hi, I’m Orbyz. This is how I sound when I read your answers aloud.") }
                }
            }
            if let n = voice.speechNote { Text(n).font(.caption).foregroundStyle(.red) }
        }
    }

    @ViewBuilder private var local: some View {
        switch model.state {
        case .none, .failed:
            LabeledContent("Supertonic 3") { Button("Download and use (\(VoiceModel.megabytes) MB)") { model.download { LocalTalker.warm() } } }
            if case .failed(let why) = model.state { Text(why).font(.caption).foregroundStyle(.red) }
            note("Speaks 31 languages and works offline. Until it is downloaded, this Mac’s own voice is used.")
        case .downloading(let part):
            HStack { ProgressView(value: part); Text(part, format: .percent.precision(.fractionLength(0))).monospacedDigit(); Button("Cancel") { model.cancel() } }
        case .checking:
            HStack { ProgressView().controlSize(.small); Text("Installing…") }
        case .ready:
            Picker("Voice", selection: $settings.localVoice) { ForEach(LocalTalker.voices.indices, id: \.self) { Text(LocalTalker.voices[$0]).tag($0) } }
            LabeledContent("Supertonic 3 is installed") { Button("Delete") { voice.hush(); model.delete() } }
            note("Runs entirely on this Mac. Nothing it reads aloud is sent anywhere.")
        }
    }
    private func note(_ s: String) -> some View { Text(s).font(.caption).foregroundStyle(.secondary) }
}
