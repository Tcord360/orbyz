import SwiftUI

struct Conversation: Codable, Identifiable, Sendable {
    struct Line: Codable, Sendable { let kind: String, text: String }
    let id: UUID
    var changed: Date
    var lines: [Line]
    var title: String { String((lines.first { $0.kind == "user" }?.text ?? "Conversation").prefix(80)) }
}

/// Conversations as text files that only this user can read. Old ones go after 30 days, and the oldest go first above 5 GB.
struct History: Sendable {
    static let days = 30.0, limit = 5_000_000_000
    var folder = URL.applicationSupportDirectory.appendingPathComponent("Deskhand/history")

    private func file(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }

    func save(_ c: Conversation) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: folder.path) {
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var f = folder, v = URLResourceValues(); v.isExcludedFromBackup = true // deleted should mean deleted
            try? f.setResourceValues(v)
        }
        guard let d = try? JSONEncoder().encode(c) else { return }
        let tmp = folder.appendingPathComponent(UUID().uuidString)
        guard fm.createFile(atPath: tmp.path, contents: d, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(tmp.path, file(c.id).path) != 0 { try? fm.removeItem(at: tmp) }
    }
    func all() -> [Conversation] {
        files().compactMap { try? JSONDecoder().decode(Conversation.self, from: Data(contentsOf: $0.url)) }
    }
    func delete(_ id: UUID) { try? FileManager.default.removeItem(at: file(id)) }
    func deleteAll() { files().forEach { try? FileManager.default.removeItem(at: $0.url) } }

    /// Newest first.
    private func files() -> [(url: URL, date: Date, size: Int)] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        return ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []).filter { $0.pathExtension == "json" }
            .compactMap { u in (try? u.resourceValues(forKeys: keys)).map { (u, $0.contentModificationDate ?? .distantPast, $0.fileSize ?? 0) } }
            .sorted { $0.1 > $1.1 }
    }
    func tidy(now: Date = Date(), limit: Int = History.limit) {
        var total = 0
        for f in files() {
            total += f.size
            if now.timeIntervalSince(f.date) > Self.days * 86400 || total > limit { try? FileManager.default.removeItem(at: f.url) }
        }
    }
}

struct HistoryView: View {
    let history: History
    @ObservedObject var agent: Agent
    @Environment(\.dismiss) private var dismiss
    @State private var items: [Conversation]?
    @State private var search = ""
    @State private var sure = false

    private var shown: [Conversation] {
        let s = search.trimmingCharacters(in: .whitespaces)
        return (items ?? []).filter { s.isEmpty || $0.lines.contains { $0.text.localizedCaseInsensitiveContains(s) } }
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search conversations", text: $search).textFieldStyle(.roundedBorder).padding()
            if items?.isEmpty == true { ContentUnavailableView("No conversations yet", systemImage: "clock") }
            else {
                List(shown) { c in
                    HStack {
                        Button { agent.open(c); dismiss() } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(c.title).lineLimit(1)
                                Text(c.changed, format: .dateTime.weekday().day().month().hour().minute()).font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(agent.running)
                        Button { delete(c) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                            .help("Delete").accessibilityLabel("Delete \(c.title)")
                    }
                }
            }
            Divider()
            HStack {
                Text("Kept on this Mac for 30 days, 5 GB at most.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Delete All…") { sure = true }.disabled(items?.isEmpty != false || agent.running)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 480, height: 460)
        .task { let h = history; items = await Task.detached { h.all() }.value }
        .confirmationDialog("Delete all conversations?", isPresented: $sure) {
            Button("Delete All", role: .destructive) { history.deleteAll(); agent.newChat(saving: false); items = [] }
        } message: { Text("This can’t be undone.") }
    }

    private func delete(_ c: Conversation) {
        history.delete(c.id); items?.removeAll { $0.id == c.id }
        if agent.conversation == c.id { agent.newChat(saving: false) }
    }
}
