import Foundation

/// Writes one plain-text file per session to ~/Library/Logs/Glide/sessions/,
/// and keeps ~/Library/Logs/Glide/latest.log pointing at the newest one.
/// Records text only: what was said (transcribed), replies, actions and timings. Never audio or screenshots.
final class SessionLog {
    static let shared = SessionLog()

    static let dir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Glide/sessions")
    static let latest: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Glide/latest.log")

    private let queue = DispatchQueue(label: "glide.sessionlog")
    private var handle: FileHandle?
    private var started = Date()
    private(set) var currentFile: URL?

    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()

    func begin(provider: String, model: String) {
        queue.async {
            self.close()
            let fm = FileManager.default
            try? fm.createDirectory(at: Self.dir, withIntermediateDirectories: true)
            let name = DateFormatter()
            name.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let url = Self.dir.appendingPathComponent("session-\(name.string(from: Date())).log")
            fm.createFile(atPath: url.path, contents: nil)
            self.handle = try? FileHandle(forWritingTo: url)
            self.currentFile = url
            self.started = Date()
            try? fm.removeItem(at: Self.latest)
            try? fm.createSymbolicLink(at: Self.latest, withDestinationURL: url)
            self.pruneOld()
            self.raw("# Glide session \(Date())\n# provider=\(provider) model=\(model)\n")
        }
    }

    /// `kind` is a short tag like USER, ASSISTANT, TOOL, RESULT, EVENT, ERROR.
    func write(_ kind: String, _ text: String) {
        let now = Date()
        queue.async {
            guard self.handle != nil else { return }
            let ms = Int(now.timeIntervalSince(self.started) * 1000)
            let body = text.replacingOccurrences(of: "\n", with: "\n" + String(repeating: " ", count: 32))
            let line = "\(Self.stamp.string(from: now)) +\(String(format: "%7.2fs", Double(ms) / 1000)) "
                + kind.padding(toLength: 9, withPad: " ", startingAt: 0) + " " + body + "\n"
            self.raw(line)
        }
    }

    func end(_ reason: String) {
        write("EVENT", "session ended: \(reason)")
        queue.async { self.close() }
    }

    private func raw(_ s: String) {
        guard let h = handle, let d = s.data(using: .utf8) else { return }
        h.seekToEndOfFile(); h.write(d)
    }

    private func close() {
        try? handle?.close()
        handle = nil
    }

    /// Keep the newest 50 session files.
    private func pruneOld() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: Self.dir, includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension == "log" })
            .sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) else { return }
        files.dropFirst(50).forEach { try? fm.removeItem(at: $0) }
    }

    /// Short JSON for tool arguments.
    static func json(_ v: Any) -> String {
        guard JSONSerialization.isValidJSONObject(v),
              let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys]) else { return "\(v)" }
        return String(decoding: d, as: UTF8.self)
    }

    static func clip(_ s: String, _ n: Int = 1500) -> String {
        s.count > n ? String(s.prefix(n)) + " …[\(s.count - n) more chars]" : s
    }
}
