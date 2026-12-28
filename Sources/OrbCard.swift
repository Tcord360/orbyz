import SwiftUI

@MainActor
final class OrbState: ObservableObject {
    @Published var open = false
    /// Small, in the corner of the screen, while the assistant uses the Mac.
    @Published var corner = false
    @Published var text = ""
    @Published var asked = ""
    @Published var answer = ""
    @Published var failed = false
    @Published var focusTick = 0
}

struct OrbActions {
    var submit: () -> Void = {}, talk: () -> Void = {}, openChat: () -> Void = {}, close: () -> Void = {}
    var drag: (Bool) -> Void = { _ in } // true when the drag ends
    var resized: (CGSize) -> Void = { _ in }
}

/// Much easier to hit than the small symbol, and it lights up when the mouse is on it.
private struct BigTarget: ViewModifier {
    @State private var on = false
    func body(content: Content) -> some View {
        content.font(.system(size: 14, weight: .semibold)).frame(width: 44, height: 44)
            .background(Circle().fill(.white.opacity(on ? 0.16 : 0)).padding(5))
            .contentShape(Rectangle()).onHover { on = $0 }
    }
}

/// The black card with the orb. One view for every situation, so it can change shape instead of being swapped.
struct OrbCard: View {
    static let window = NSSize(width: 520, height: 700)
    static let margin = 30.0 // room for the shadow
    @ObservedObject var state: OrbState
    @ObservedObject var agent: Agent
    @ObservedObject var settings: AppSettings
    @ObservedObject var voice: Voice
    var act = OrbActions()
    @FocusState private var typing: Bool
    @State private var kick = 0.0
    @State private var hovering = false
    @State private var answerHeight = 20.0
    @Environment(\.accessibilityReduceMotion) private var calm

    private var answered: Bool { !state.answer.isEmpty }
    private var canType: Bool { !settings.voiceMode || voice.error != nil }
    private var orbSize: CGFloat { state.corner ? 84 : 330 }
    private var spring: Animation? { calm ? nil : .spring(duration: 0.65, bounce: 0.14) }
    private var hearing: Bool { voice.listening && !voice.speaking && (!agent.controlling || agent.phase == .paused) }
    private var energy: Double {
        if calm { return 0 }
        if hearing { return 0.35 }
        if voice.speaking { return 0.7 }
        switch agent.phase {
        case .thinking: return 0.75
        case .acting: return 1
        case .paused, .waiting: return 0.1
        case .idle: return min(1, 0.3 + kick)
        }
    }

    var body: some View {
        card
            .scaleEffect(state.open || calm ? 1 : 0.55)
            .blur(radius: state.open || calm ? 0 : 14)
            .opacity(state.open ? 1 : 0)
            .padding(Self.margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: state.corner ? .topTrailing : .top)
            .animation(calm ? .easeOut(duration: 0.15) : state.open ? .spring(duration: 0.55, bounce: 0.28) : .smooth(duration: 0.24), value: state.open)
            .animation(spring, value: state.corner)
            .animation(spring, value: state.answer)
            .animation(spring, value: agent.approval)
            .animation(spring, value: agent.question)
            .environment(\.colorScheme, .dark)
    }

    private var card: some View {
        // Switching the layout keeps the orb the same view, so it shrinks rather than blinks.
        let layout = state.corner ? AnyLayout(HStackLayout(alignment: .top, spacing: 10)) : AnyLayout(VStackLayout(spacing: 0))
        let shape = RoundedRectangle(cornerRadius: state.corner ? 26 : 34, style: .continuous)
        return layout {
            orb
            details.frame(maxWidth: .infinity, alignment: state.corner ? .leading : .center)
        }
        .padding(state.corner ? 12 : 0)
        .frame(width: state.corner ? 340 : 440)
        .fixedSize(horizontal: false, vertical: true)
        .background(.black, in: shape)
        .overlay(shape.strokeBorder(.white.opacity(0.1)))
        .clipShape(shape)
        .overlay(alignment: .topTrailing) { if !state.corner { corners.padding(6) } }
        .contentShape(shape)
        .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global).onChanged { _ in act.drag(false) }.onEnded { _ in act.drag(true) })
        .shadow(color: .black.opacity(0.45), radius: 16, y: 6)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { act.resized($0) }
        .onHover { h in withAnimation(.easeOut(duration: 0.2)) { hovering = h } }
        .onExitCommand(perform: act.close)
        .onChange(of: state.focusTick) { focus() }
        .onChange(of: state.text) { kick = min(0.7, kick + 0.22) } // the orb stirs as you type
        .task(id: state.text) {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if !Task.isCancelled { kick = 0 }
        }
    }

    /// When the field is replaced, SwiftUI still believes the old one has focus, so let go first.
    private func focus() {
        typing = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { typing = true }
    }

    private var orb: some View {
        ZStack {
            Color.black.opacity(0.001)
            OrbView(energy: energy, running: state.open && !calm, live: hearing && !calm ? { [weak voice] in MainActor.assumeIsolated { voice?.level ?? 0 } } : nil).allowsHitTesting(false)
        }
        .frame(width: orbSize, height: orbSize)
        .contentShape(Circle())
        .onTapGesture(perform: act.talk)
        .padding(.top, state.corner ? 0 : 6)
        .accessibilityElement().accessibilityLabel(voice.listening ? "Stop listening" : "Talk").accessibilityAddTraits(.isButton)
        .accessibilityAction { act.talk() }
    }

    private var corners: some View {
        HStack(spacing: 0) {
            Button(action: act.openChat) { Image(systemName: "macwindow").modifier(BigTarget()) }.help("Open the full chat").accessibilityLabel("Open the full chat")
            Button(action: act.close) { Image(systemName: "xmark").modifier(BigTarget()) }.help("Close").accessibilityLabel("Close")
        }
        .buttonStyle(.plain).foregroundStyle(.white.opacity(hovering || answered ? 0.75 : 0.35))
    }

    // MARK: Words next to the orb

    @ViewBuilder private var details: some View {
        if let a = agent.approval { approval(a) }
        else if let q = agent.question { question(q) }
        else if agent.controlling { progress }
        else { conversation }
    }

    private func approval(_ a: String) -> some View {
        let parts = a.split(separator: "\n", omittingEmptySubsequences: false)
        return VStack(alignment: .leading, spacing: 8) {
            Text(parts.first.map(String.init) ?? "").font(.headline).lineLimit(6)
            Text(parts.dropFirst().joined(separator: "\n")).font(.callout).foregroundStyle(.secondary).lineLimit(8)
            HStack {
                Button("Allow once") { agent.resolveApproval(true) }.buttonStyle(.borderedProminent)
                Button("Don’t allow") { agent.resolveApproval(false) }
            }
            Button("Stop task") { agent.stop() }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func question(_ q: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(q).font(.headline).fixedSize(horizontal: false, vertical: true)
            input("Your answer")
            Button("Stop task") { agent.stop() }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(agent.phase == .paused ? "Paused" : agent.status).lineLimit(2).frame(minHeight: 20)
            if agent.phase == .paused, voice.listening {
                Text(voice.transcript.isEmpty ? "Say “continue” to go on" : voice.transcript).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack {
                if agent.phase == .paused { Button("Continue") { agent.resume() }.buttonStyle(.borderedProminent) }
                Button("Stop") { agent.stop() }.help("Or press Esc twice")
            }
            .controlSize(.small)
        }
    }

    private var conversation: some View {
        VStack(alignment: state.corner || answered ? .leading : .center, spacing: 8) {
            if agent.running {
                Text(state.asked).foregroundStyle(.white.opacity(0.75)).lineLimit(3).multilineTextAlignment(.center)
                Text(agent.status.isEmpty ? "Thinking…" : agent.status).font(.callout).foregroundStyle(.secondary)
            } else {
                if answered {
                    HStack(alignment: .top) {
                        Text(state.asked).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                        if state.corner { Spacer(minLength: 4); corners.padding(-12) }
                    }
                    ScrollView {
                        Text(state.answer).foregroundStyle(state.failed ? Color(red: 1, green: 0.5, blue: 0.45) : .white).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { answerHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(max(answerHeight, 20), state.corner ? 200 : 170))
                }
                if let n = voice.speechNote { Text(n).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                HStack(alignment: .top) {
                    input(answered ? "Ask a follow-up" : "Ask or give a task")
                    if state.corner, !answered { Spacer(minLength: 4); corners.padding(-12) }
                }
            }
        }
        .padding(.horizontal, state.corner ? 0 : 26).padding(.bottom, state.corner ? 0 : 26).padding(.top, state.corner ? 0 : 6)
    }

    /// Either a text field or what the microphone hears, never both.
    @ViewBuilder private func input(_ hint: String) -> some View {
        let centred = !state.corner && !answered
        if let e = voice.error, settings.voiceMode { Text(e).font(.caption).foregroundStyle(Color(red: 1, green: 0.5, blue: 0.45)).fixedSize(horizontal: false, vertical: true) }
        if canType {
            TextField("", text: $state.text, axis: .vertical)
                .accessibilityLabel(hint)
                .background(alignment: centred ? .center : .leading) {
                    if state.text.isEmpty { Text(hint).foregroundStyle(.white.opacity(0.55)).allowsHitTesting(false).accessibilityHidden(true) }
                }
                .textFieldStyle(.plain).font(state.corner ? .body : .title3).foregroundStyle(.white).tint(Color(red: 1, green: 0.5, blue: 0.6))
                .multilineTextAlignment(centred ? .center : .leading)
                .lineLimit(1...4).focused($typing).onSubmit(act.submit)
                .onAppear { focus() }
                .id(centred) // a fresh field, or the cursor keeps its old alignment
        } else {
            Text(voice.speaking ? (voice.listening ? "Start talking to interrupt" : "Click the orb to interrupt") : voice.listening ? (voice.said.isEmpty ? "Listening…" : voice.said) : "Click the orb to talk")
                .font(state.corner ? .body : .title3)
                .foregroundStyle(.white.opacity(voice.speaking || voice.said.isEmpty || !voice.listening ? 0.55 : 1))
                .multilineTextAlignment(centred ? .center : .leading).lineLimit(4)
                .contentTransition(.opacity).animation(.easeOut(duration: 0.15), value: voice.transcript)
        }
    }
}
