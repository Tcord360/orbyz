import AppKit
import Security

/// Updates from the project's GitHub releases. Settings live in UserDefaults and Application Support, outside the app, so they are untouched.
@MainActor
final class Updater: ObservableObject {
    struct Release: Equatable { let version: String; let zip: URL }
    enum State: Equatable { case idle, checking, current, available(Release), installing, failed(String) }
    @Published var state = State.idle

    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }
    static var repo: String { Bundle.main.infoDictionary?["DeskhandRepo"] as? String ?? "" }

    func check() async {
        state = .checking
        do {
            let r = try await Self.latest(api: "https://api.github.com", repo: Self.repo)
            state = Self.isNewer(r.version, than: Self.version) ? .available(r) : .current
        } catch { state = .failed(error.localizedDescription) }
    }

    func install(_ r: Release) async {
        state = .installing
        do {
            let app = Bundle.main.bundleURL
            try await Self.install(r, over: app, current: Self.version)
            Self.relaunch(app)
        } catch { state = .failed(error.localizedDescription) }
    }

    nonisolated static func isNewer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }

    nonisolated static func latest(api: String, repo: String) async throws -> Release {
        guard !repo.isEmpty, let url = URL(string: "\(api)/repos/\(repo)/releases/latest") else { throw ControlError("This copy isn’t linked to a GitHub project.") }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { throw ControlError("No public release was found. The GitHub project may still be private.") }
        guard status == 200, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tag = j["tag_name"] as? String
        else { throw ControlError("GitHub could not be checked (\(status)). Try again later.") }
        let asset = (j["assets"] as? [[String: Any]])?.first { $0["name"] as? String == "Deskhand.zip" }
        guard let s = asset?["browser_download_url"] as? String, let zip = URL(string: s) else { throw ControlError("The latest release has no Deskhand.zip.") }
        return Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, zip: zip)
    }

    /// Downloads, checks, and only then swaps the app. Any failure leaves the current app as it was.
    nonisolated static func install(_ r: Release, over app: URL, current: String) async throws {
        let fm = FileManager.default
        let (file, resp) = try await URLSession.shared.download(from: r.zip)
        defer { try? fm.removeItem(at: file) }
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw ControlError("The download failed. Try again later.") }
        let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? fm.removeItem(at: dir) }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", file.path, dir.path]
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        let new = dir.appendingPathComponent("Deskhand.app")
        guard p.terminationStatus == 0, fm.fileExists(atPath: new.path) else { throw ControlError("The download is damaged. Nothing was changed.") }

        try verify(new)
        // Read the version from the signed app itself, not from the web page.
        let info = NSDictionary(contentsOf: new.appendingPathComponent("Contents/Info.plist"))
        guard let v = info?["CFBundleShortVersionString"] as? String, isNewer(v, than: current) else {
            throw ControlError("The download isn’t newer than this version. Nothing was changed.")
        }
        _ = try fm.replaceItemAt(app, withItemAt: new)
    }

    /// The new app must carry the same identity and certificate as the one that is running.
    nonisolated private static func verify(_ app: URL) throws {
        var me: SecCode?, mine: SecStaticCode?, need: SecRequirement?, theirs: SecStaticCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &mine) == errSecSuccess, let mine,
              SecCodeCopyDesignatedRequirement(mine, [], &need) == errSecSuccess, let need,
              SecStaticCodeCreateWithPath(app as CFURL, [], &theirs) == errSecSuccess, let theirs
        else { throw ControlError("The update’s signature could not be read. Nothing was changed.") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(theirs, flags, need) == errSecSuccess
        else { throw ControlError("The update isn’t signed by the same developer as this app. Nothing was changed.") }
    }

    private static func relaunch(_ app: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; open \"$2\"", "sh", String(getpid()), app.path]
        try? p.run()
        NSApp.terminate(nil)
    }
}
