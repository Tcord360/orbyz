import AppKit
import SwiftUI

struct LogLine: Identifiable {
    enum Kind: String { case user, assistant, step, error }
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
    let blender = Blender()
    let settings: AppSettings
    /// Called when a task starts using the Mac. Plain questions never do.
    var onControl: () -> Void = {}
    var onFinish: () -> Void = {}
    /// Lets our own floating bar pass clicks through while the assistant is clicking.
    var clickThrough: (Bool) -> Void = { _ in }

    @Published private(set) var controlling = false
    /// The last request was finished with direct commands, such as opening an app.
    private(set) var wasDirect = false
    private var task: Task<Void, Never>?
    private var approvalWait: CheckedContinuation<Bool, Never>?
    private var questionWait: CheckedContinuation<String?, Never>?
    private var resumeWait: CheckedContinuation<Void, Never>?
    private(set) var ignoreMouseUntil = Date.distantPast

    let history: History?
    init(settings: AppSettings, history: History? = nil) { self.settings = settings; self.history = history }
    var running: Bool { phase != .idle }

    private(set) var conversation = UUID()
    /// Every conversation is saved, so starting a new one loses nothing.
    func newChat(saving: Bool = true) {
        guard !running else { return }
        if saving { save() }
        log = []; conversation = UUID()
    }
    /// Continues an earlier conversation.
    func open(_ c: Conversation) {
        guard !running else { return }
        save()
        conversation = c.id
        log = c.lines.map { LogLine(kind: LogLine.Kind(rawValue: $0.kind) ?? .step, text: $0.text) }
    }
    func save() {
        guard let history, log.contains(where: { $0.kind == .user }) else { return }
        history.save(Conversation(id: conversation, changed: Date(), lines: log.map { .init(kind: $0.kind.rawValue, text: $0.text) }))
    }

    func run(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !running, !text.isEmpty else { return }
        let prompt = withHistory(text), quick = Quick.parse(text, apps: Quick.apps())
        wasDirect = false
        log.append(LogLine(kind: .user, text: text))
        save()
        phase = .thinking; status = "Thinking…"
        task = Task {
            var last = ""
            do { last = try await quick != nil ? doNow(quick!) : respond(prompt); log.append(LogLine(kind: .assistant, text: last)) }
            catch {
                let stopped = Task.isCancelled || error is CancellationError
                last = stopped ? "Stopped." : error.localizedDescription
                log.append(LogLine(kind: stopped ? .step : .error, text: last))
            }
            save()
            mac.releaseAll()
            clickThrough(false)
            controlling = false; phase = .idle; status = ""
            onFinish()
        }
    }

    /// Recent turns as text, so a question and a task can follow on from each other.
    private func withHistory(_ text: String) -> String {
        let recent = log.filter { $0.kind == .user || $0.kind == .assistant }.suffix(12)
        let turns = recent.enumerated().map { ($1.kind == .user ? "User: " : "You: ") + $1.text.prefix(recent.count - $0 <= 4 ? 1500 : 300) }
        return turns.isEmpty ? text : "[Earlier in this conversation]\n" + turns.joined(separator: "\n") + "\n\n[New message]\n" + text
    }

    private func doNow(_ c: ToolCall) async throws -> String {
        _ = try await mac.perform(c.name, c.args)
        wasDirect = true
        return Agent.describe(c, nil)
    }

    private func respond(_ prompt: String) async throws -> String {
        let brain = settings.makeBrain()
        let reply = try await brain.chat(prompt)
        try Task.checkCancellation()
        if let c = reply.calls.first(where: { $0.name == "make_3d_model" }), let what = c.args["task"] as? String {
            status = "Modelling in Blender…"
            log.append(LogLine(kind: .step, text: "Make in Blender: \(what)"))
            let file = try await blender.make(what, change: c.args["change_last"] as? Bool == true) { try await brain.write($0, $1) }
            try Task.checkCancellation()
            blender.show(file)
            return reply.text.isEmpty ? "It’s open in Blender. I saved it as \(file.deletingPathExtension().lastPathComponent)." : reply.text
        }
        let direct = reply.calls.filter { directTools.contains($0.name) }
        var did: [String] = []
        for c in direct {
            let what = Agent.describe(c, nil)
            _ = try await mac.perform(c.name, c.args)
            did.append(what)
        }
        let left = direct.compactMap { $0.args["remaining_task"] as? String }.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !Agent.isNothing($0) }
        let asked = reply.calls.first { $0.name == "use_computer" }?.args["task"] as? String
        guard let task = asked ?? left ?? (reply.calls.contains { $0.name == "use_computer" } ? "" : nil) else {
            if !did.isEmpty {
                wasDirect = true
                return reply.text.isEmpty ? did.joined(separator: ", then ") : reply.text
            }
            if reply.text.isEmpty { throw ControlError("The model gave no answer. Try again.") }
            return reply.text
        }
        try Task.checkCancellation()
        guard MacControl.canControl, MacControl.canSee else {
            throw ControlError("To use your Mac, I need Accessibility and Screen Recording. Open the Orbyz window to allow them, then reopen the app.")
        }
        controlling = true; status = "Looking at the screen…"
        ignoreMouseUntil = Date().addingTimeInterval(2)
        onControl()
        return try await loop(prompt + (task.isEmpty ? "" : "\n\n[Your task now]\n" + task)
            + (did.isEmpty ? "" : "\n\n[Already done: \(did.joined(separator: ", "))]"), brain, opened: !did.isEmpty)
    }

    private func loop(_ text: String, _ brain: Brain, opened: Bool) async throws -> String {
        try await mac.settle(after: opened ? "open_app" : "") // let the app come forward
        lastScreen = ""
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
            for (i, call) in reply.calls.enumerated() {
                // Several steps from one look: give each a moment to land before the next.
                if i > 0, skip == nil { try await reply.calls[i - 1].name.hasPrefix("open_") ? mac.settle(after: "open_app") : Task.sleep(nanoseconds: 150_000_000) }
                if let skip { results.append(ToolResult(call: call, note: skip)); continue }
                let r = try await handle(call)
                results.append(r)
                if r.note != "done", call.name != "ask_user" { skip = "Skipped, because an earlier step did not go through." }
            }
            if phase != .paused { phase = .thinking; status = "Thinking…" }
            try await mac.settle(after: reply.calls.last?.name ?? "")
            reply = try await brain.report(results, observe(brain, after: reply.calls))
        }
    }

    private var lastScreen = ""
    private func observe(_ b: Brain, after calls: [ToolCall] = []) async throws -> Observation {
        let mac = self.mac, limit = b.elementLimit
        let filter = try await mac.aim() // first, because the list needs to know which screen it is
        async let list = Task.detached { mac.describeScreen(limit: limit) }.value
        guard b.textFirst, ScreenText.ready else {
            if b.textFirst { ScreenText.prepare() }
            let image = try await mac.screenshot(filter, maxWidth: b.maxImageWidth, png: b.wantsPNG)
            return Observation(image: image, elements: await list)
        }
        let big = try await mac.capture(filter, width: min(mac.bounds.width * 2, 2560))
        let words = await Task.detached { ScreenText.read(big) }.value
        let controls = await list, (text, some) = ScreenText.merge(controls, words)
        // Apps such as Blender and games draw everything themselves: without a picture the model would be guessing.
        let enough = some && controls.split(separator: "\n").count > 4
        // A picture only when words are not enough: asked for, hardly any text, or the last steps seem to have done nothing.
        let stuck = text == lastScreen && calls.contains { !["wait", "ask_user"].contains($0.name) }
        lastScreen = text
        let look = !enough || stuck || calls.contains { $0.name == "take_screenshot" }
        return Observation(image: look ? try await mac.screenshot(filter, maxWidth: b.maxImageWidth, png: b.wantsPNG) : nil, elements: text)
    }

    private func handle(_ call: ToolCall) async throws -> ToolResult {
        try Task.checkCancellation()
        if phase == .paused {
            await withCheckedContinuation { resumeWait = $0 }
            try Task.checkCancellation()
            return ToolResult(call: call, note: "Not done: the user took over the mouse for a moment. The screen may have changed, so look again.")
        }
        if call.name == "not_understood" {
            return ToolResult(call: call, note: "Failed: “\(call.args["line"] as? String ?? "")” is not one of the forms.")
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
        case .confirm(let r): if !settings.noWarnings || Safety.alwaysAsks(target: target, focus: focus) { reasons.append(r) }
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
        case "open_url": return "Open \(URL(string: s("url"))?.host ?? s("url"))"
        case "quit_app": return "Quit \(s("app_name"))"
        case "hide_app": return "Hide \(s("app_name"))"
        default: return c.name.replacingOccurrences(of: "_", with: " ").capitalized + on
        }
    }

    /// Small models write "none" where they should leave the field empty.
    static func isNothing(_ s: String) -> Bool {
        ["", "none", "nothing", "n/a", "na", "null", "empty", "-", "\"\"", "no", "none."].contains(s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// For the demo in SelfTest only.
    func pretend(_ p: Phase, _ s: String, controlling c: Bool) { controlling = c; phase = p; status = s }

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
        guard controlling, phase == .thinking || phase == .acting else { return }
        phase = .paused; status = "Paused"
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
