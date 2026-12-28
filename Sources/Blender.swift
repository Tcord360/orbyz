import AppKit

/// Makes 3D models by running one script in Blender, instead of clicking through its window for minutes.
/// The script runs in the background without internet, and can only write to its own folder.
@MainActor
final class Blender {
    static let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.blenderfoundation.blender")
    static var version: String { app.flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleShortVersionString"] as? String } ?? "" }
    var folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Orbyz Models")
    /// The last model, so "make the wheels bigger" can build on it.
    private(set) var last: (script: String, file: URL)?

    static var rules: String { """
    You write Python scripts for Blender \(version) that build 3D models. Reply with one complete script and nothing else.
    - It runs in the background, in an empty scene, without internet, add-ons or image files. Do not save, render or quit: that is done for you.
    - Build what a person would recognise at once: right proportions, separate named parts, bevelled or smooth edges, sensible materials with colours (Principled BSDF). Use modifiers, bmesh, curves and loops to get detail without a long script. Z is up, the model stands on z = 0, sizes in metres.
    - Use bpy.data and bmesh where you can; operators that need a window fail. Look inputs up by name and check that they exist, because names differ between versions.
    - Finish with a camera that sees the whole model and a light.
    """ }

    func make(_ task: String, change: Bool, write: (String, String) async throws -> String) async throws -> URL {
        guard Self.app != nil else { throw ControlError("Blender isn’t installed.") }
        let old = change ? last?.script : nil
        var ask = old.map { "This script made the current model:\n\n\($0)\n\nChange it as follows and reply with the whole new script: \(task)" } ?? task
        var problem = ""
        for _ in 0..<2 { // one chance to repair a mistake
            let script = Self.clean(try await write(Self.rules, ask))
            try Task.checkCancellation()
            let file = try newFile(task)
            let (ok, output) = try await run(script, to: file)
            if ok { last = (script, file); return file }
            problem = output
            ask = "This script:\n\n\(script)\n\nstopped with this error:\n\(output)\n\nReply with the whole corrected script. The task was: \(task)"
        }
        throw ControlError("Blender could not run the script. \(problem.split(separator: "\n").last { $0.contains("Error") } ?? "")")
    }

    static func clean(_ s: String) -> String {
        guard let a = s.range(of: "```") else { return s }
        let rest = s[a.upperBound...], body = rest.firstIndex(of: "\n").map { rest[rest.index(after: $0)...] } ?? rest
        return String(body.range(of: "```", options: .backwards).map { body[..<$0.lowerBound] } ?? body)
    }

    private func newFile(_ task: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = task.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.prefix(5).joined(separator: " ")
        for n in 1... {
            let f = folder.appendingPathComponent("\(name.isEmpty ? "Model" : String(name.prefix(40)))\(n == 1 ? "" : " \(n)").blend")
            if !FileManager.default.fileExists(atPath: f.path) { return f } // never over an earlier model
        }
        fatalError()
    }

    func run(_ script: String, to file: URL) async throws -> (Bool, String) {
        let fm = FileManager.default
        let made = fm.temporaryDirectory.appendingPathComponent("orbyz-blender-\(UUID().uuidString)")
        try fm.createDirectory(at: made, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: made) }
        guard let real = realpath(made.path, nil) else { throw ControlError("No room to work in.") }
        let work = URL(fileURLWithPath: String(cString: real)); free(real)
        let result = work.appendingPathComponent("model.blend"), log = work.appendingPathComponent("log.txt")
        try "import bpy\nbpy.ops.wm.read_factory_settings(use_empty=True)\n".write(to: work.appendingPathComponent("first.py"), atomically: true, encoding: .utf8)
        try script.write(to: work.appendingPathComponent("model.py"), atomically: true, encoding: .utf8)
        try """
        import bpy
        if not any(o.type in {'MESH', 'CURVE', 'SURFACE', 'META', 'FONT'} for o in bpy.data.objects): raise RuntimeError('Error: the script made no objects')
        bpy.ops.wm.save_as_mainfile(filepath=r'\(result.path)')
        """.write(to: work.appendingPathComponent("last.py"), atomically: true, encoding: .utf8)
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let fence = """
        (version 1)(allow default)(deny network*)(deny appleevent-send)
        (deny file-write*)(allow file-write* (subpath \(q(work.path))) (literal "/dev/null") (literal "/dev/dtracehelper"))
        (deny file-read-data (subpath \(q(NSHomeDirectory()))) (subpath "/Volumes"))(allow file-read-data (subpath \(q(work.path))) (subpath \(q(Self.app!.path))))
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        p.arguments = ["-p", fence, Self.app!.appendingPathComponent("Contents/MacOS/Blender").path, "-b", "--factory-startup", "--python-exit-code", "7"]
            + ["first", "model", "last"].flatMap { ["--python", work.appendingPathComponent($0 + ".py").path] }
        p.environment = ["HOME": work.path, "TMPDIR": work.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        p.currentDirectoryURL = work
        fm.createFile(atPath: log.path, contents: nil)
        let out = try FileHandle(forWritingTo: log)
        p.standardOutput = out; p.standardError = out; p.standardInput = FileHandle.nullDevice
        try p.run()
        let start = Date()
        while p.isRunning {
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { kill(p.processIdentifier, SIGKILL); throw error } // the user said stop
            if Date().timeIntervalSince(start) > 90 { kill(p.processIdentifier, SIGKILL); return (false, "Error: it took longer than 90 seconds") }
        }
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        guard p.terminationStatus == 0, fm.fileExists(atPath: result.path) else { return (false, String(text.suffix(1500))) }
        try fm.moveItem(at: result, to: file)
        return (true, "")
    }

    /// In a window of its own, so work that is open in Blender is left alone.
    func show(_ file: URL) {
        let c = NSWorkspace.OpenConfiguration()
        c.createsNewApplicationInstance = true; c.arguments = [file.path]
        NSWorkspace.shared.openApplication(at: Self.app!, configuration: c)
    }
}
