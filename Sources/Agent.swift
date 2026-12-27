import AppKit
import SwiftUI

struct LogLine: Identifiable {
    enum Kind { case user, assistant, step, error }
    let id = UUID(); let kind: Kind; let text: String
}

@MainActor
final class Agent: ObservableObject {
    enum Phase: Equatable { case idle, thinking, acting, paused, waiting }
    @Published var phase = Phase.idle
    @Published var status = ""
    @Published var log: [LogLine] = []
    @Published var approval: String?
    @Published var question: String?

    let mac = MacControl()
    let settings: AppSettings
    var onStart: () -> Void = {}
    var onFinish: () -> Void = {}
    /// Lets our own floating bar pass clicks through while the assistant is clicking.
    var clickThrough: (Bool) -> Void = { _ in }
    var speak: (String) -> Void = { _ in }

    private var brain: Brain?
    private var brainID = ""
    private var task: Task<Void, Never>?
    private var approvalWait: CheckedContinuation<Bool, Never>?
    private var questionWait: CheckedContinuation<String?, Never>?
    private var resumeWait: CheckedContinuation<Void, Never>?
    private(set) var ignoreMouseUntil = Date.distantPast

    init(settings: AppSettings) { self.settings = settings }
    var running: Bool { phase != .idle }

    func newChat() { guard !running else { return }; log = []; brain = nil }

    func run(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !running, !text.isEmpty else { return }
        log.append(LogLine(kind: .user, text: text))
        guard MacControl.canControl, MacControl.canSee else {
            log.append(LogLine(kind: .error, text: "Allow Accessibility and Screen Recording first (see the top of this window), then reopen the app."))
            return
        }
        phase = .thinking; status = "Looking at the screen…"
        ignoreMouseUntil = Date().addingTimeInterval(1.5)
        onStart()
        task = Task {
            var last = ""
            do { last = try await loop(text); log.append(LogLine(kind: .assistant, text: last)) }
            catch {
                // A failed or stopped turn leaves half a history behind; start clean next time.
                brain = nil
                let stopped = Task.isCancelled || error is CancellationError
                last = stopped ? "Stopped." : error.localizedDescription
                log.append(LogLine(kind: stopped ? .step : .error, text: last))
            }
            mac.releaseAll()
            clickThrough(false)
            phase = .idle; status = ""
            onFinish()
            speak(last)
        }
    }

    private func loop(_ text: String) async throws -> String {
        let id = settings.brainID
        if brain == nil || brainID != id { brain = settings.makeBrain(); brainID = id }
        guard let brain else { throw ControlError("No model is set up") }
        try await Task.sleep(nanoseconds: 400_000_000) // let the previous app come forward
        var reply = try await brain.ask(text, observe(brain))
        var steps = 0
        while true {
            if reply.calls.isEmpty { return reply.text }
            if !reply.text.isEmpty { log.append(LogLine(kind: .step, text: reply.text)) }
            steps += 1
            if steps % 60 == 0 {
                let more = await approve("Keep going?\nThis task has taken \(steps) steps so far.")
                if !more { throw CancellationError() }
            }
            var results: [ToolResult] = [], skip: String?
            for call in reply.calls {
                if let skip { results.append(ToolResult(call: call, note: skip)); continue }
                let r = try await handle(call)
                results.append(r)
                if r.note != "done", call.name != "ask_user" { skip = "Skipped, because an earlier step did not go through." }
            }
            if phase != .paused { phase = .thinking; status = "Thinking…" }
            try await Task.sleep(nanoseconds: 700_000_000) // let the screen settle
            reply = try await brain.report(results, observe(brain))
        }
    }

    private func observe(_ b: Brain) async throws -> Observation {
        let mac = self.mac, limit = b.elementLimit
        let image = try await mac.screenshot(maxWidth: b.maxImageWidth, png: b.wantsPNG)
        let list = await Task.detached { mac.describeScreen(limit: limit) }.value
        return Observation(image: image, elements: list)
    }

    private func handle(_ call: ToolCall) async throws -> ToolResult {
        try Task.checkCancellation()
        if phase == .paused {
            await withCheckedContinuation { resumeWait = $0 }
            try Task.checkCancellation()
            return ToolResult(call: call, note: "Not done: the user took over the mouse for a moment. The screen may have changed, so look again.")
        }
        if call.name == "ask_user" {
            let answer = await ask(call.args["question"] as? String ?? "How should I continue?")
            try Task.checkCancellation()
            return ToolResult(call: call, note: "The user answered: \(answer ?? "(no answer)")")
        }

        let mac = self.mac
        let x = (call.args["x"] ?? call.args["end_x"]) as? NSNumber, y = (call.args["y"] ?? call.args["end_y"]) as? NSNumber
        let (target, focus) = await Task.detached { () -> (UIElementInfo?, UIElementInfo) in
            var t: UIElementInfo?
            if let x, let y { t = mac.element(x: x.doubleValue, y: y.doubleValue) }
            return (t, mac.focused())
        }.value
        let what = Agent.describe(call, target)

        var reasons: [String] = [], acknowledged = false
        switch Safety.check(call.name, call.args, target: target, focus: focus) {
        case .allow: break
        case .confirm(let r): reasons.append(r)
        case .refuse(let r): return ToolResult(call: call, note: "Not done: \(r)")
        }
        if let d = call.args["safety_decision"] as? [String: Any] {
            let decision = (d["decision"] as? String ?? "").lowercased()
            if decision.contains("block") {
                log.append(LogLine(kind: .step, text: "Gemini blocked: \(what)"))
                return ToolResult(call: call, note: "Not done: blocked by the safety system.")
            }
            if !["regular", "allowed", "allow"].contains(decision) {
                reasons.append(d["explanation"] as? String ?? "Gemini asks you to confirm this"); acknowledged = true
            }
        }
        if settings.askEveryStep, !["wait", "take_screenshot"].contains(call.name), reasons.isEmpty { reasons.append("You chose to approve every step") }

        if !reasons.isEmpty {
            let ok = await approve("\(what)\n\(reasons.joined(separator: "\n"))")
            try Task.checkCancellation()
            if !ok {
                log.append(LogLine(kind: .step, text: "You declined: \(what)"))
                return ToolResult(call: call, note: "The user declined this. Do not try it another way. Ask what they want instead, or finish.")
            }
        }

        if phase == .paused { return try await handle(call) } // paused while we were checking
        phase = .acting; status = what
        log.append(LogLine(kind: .step, text: what))
        clickThrough(true)
        defer { clickThrough(false) }
        try await Task.sleep(nanoseconds: 60_000_000)
        do { return ToolResult(call: call, note: try await mac.perform(call.name, call.args), acknowledged: acknowledged) }
        catch let e as ControlError { return ToolResult(call: call, note: "Failed: \(e.message)") }
    }

    static func describe(_ c: ToolCall, _ t: UIElementInfo?) -> String {
        let on = t.map { $0.label.isEmpty ? "" : " “\($0.label.prefix(60))”" } ?? ""
        func s(_ k: String) -> String { c.args[k] as? String ?? "" }
        switch c.name {
        case "click": return "Click\(on)"
        case "type": return "Type “\(s("text"))”" + ((c.args["press_enter"] as? Bool) == true ? " and press Return" : "")
        case "press_key", "key_down", "key_up": return "Press \(s("key"))"
        case "hotkey": return "Press " + ((c.args["keys"] as? [String])?.joined(separator: "+") ?? s("keys"))
        case "scroll": return "Scroll \(s("direction"))"
        case "drag_and_drop": return "Drag onto\(on.isEmpty ? " another spot" : on)"
        case "open_app": return "Open \(s("app_name"))"
        case "open_url": return "Open \(s("url"))"
        default: return c.name.replacingOccurrences(of: "_", with: " ").capitalized + on
        }
    }

    // MARK: Waiting for the user

    private func approve(_ text: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        phase = .waiting; approval = text
        NSSound(named: "Tink")?.play()
        return await withCheckedContinuation { approvalWait = $0 }
    }

    private func ask(_ text: String) async -> String? {
        guard !Task.isCancelled else { return nil }
        phase = .waiting; question = text
        log.append(LogLine(kind: .assistant, text: text))
        speak(text)
        return await withCheckedContinuation { questionWait = $0 }
    }

    func resolveApproval(_ ok: Bool) {
        ignoreMouseUntil = Date().addingTimeInterval(1.5)
        approval = nil
        let w = approvalWait; approvalWait = nil
        w?.resume(returning: ok)
    }

    func answer(_ text: String?) {
        ignoreMouseUntil = Date().addingTimeInterval(1.5)
        if let text { log.append(LogLine(kind: .user, text: text)) }
        question = nil
        let w = questionWait; questionWait = nil
        w?.resume(returning: text)
    }

    func pause() {
        guard phase == .thinking || phase == .acting else { return }
        phase = .paused; status = "Paused: you moved the mouse"
    }

    func resume() {
        guard phase == .paused else { return }
        ignoreMouseUntil = Date().addingTimeInterval(1.5)
        phase = .thinking; status = "Thinking…"
        let w = resumeWait; resumeWait = nil
        w?.resume()
    }

    func stop() {
        guard running else { return }
        task?.cancel()
        resolveApproval(false)
        if questionWait != nil { answer(nil) }
        let w = resumeWait; resumeWait = nil
        w?.resume()
    }
}
