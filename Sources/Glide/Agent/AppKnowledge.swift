import AppKit

/// Per-app knowledge given to the model when an app comes to the front: short built-in notes,
/// lessons learned from the user's corrections, and app facts (like VS Code's open folder).
enum AppKnowledge {
    /// Built-in notes for common apps, keyed by bundle id.
    static let notes: [String: String] = [
        "com.microsoft.VSCode": """
        VS Code has separate areas: the EDITOR (code files), the CHAT/Copilot panel (AI chat, usually right side), the \
        TERMINAL panel (⌃` toggles) and the side bar (Explorer ⇧⌘E). Requests to create/write code or files mean a FILE in \
        the open folder, never the chat. Best way: write_file with the full path inside the open folder, then open_file it \
        in VS Code. To open a folder: menu "File > Open Folder…". Command palette: ⇧⌘P. Check "Keyboard focus" before typing: \
        if it says chat, you are in the wrong place.
        """,
        "com.google.Chrome": """
        Address bar ⌘L, new tab ⌘T, close tab ⌘W, reopen tab ⇧⌘T, new window ⌘N. Load pages with open_url (in_window for \
        tiled windows). Prefer search URLs (https://www.google.com/search?q=…, https://www.youtube.com/results?search_query=…).
        """,
        "com.brave.Browser": "Same shortcuts as Chrome: ⌘L address bar, ⌘T new tab, ⌘W close tab. Use open_url for pages.",
        "com.apple.Safari": "⌘L address bar, ⌘T new tab, ⌘W close tab. Use open_url for pages.",
        "com.apple.finder": """
        Finder: new folder ⇧⌘N, go to folder ⇧⌘G, rename = select + Return. For creating files with content use write_file.
        """,
        "com.spotify.client": "Play/pause, next and previous: use system play_pause / next_track / previous_track. Search: ⌘L then type.",
        "com.apple.PhotoBooth": "The big red camera button at the bottom takes a photo (or menu \"File > Take Photo\" if present).",
        "com.apple.Terminal": "Type commands into the window and press Return. Never quit Terminal unless asked.",
        "com.apple.TextEdit": "New document ⌘N, save ⌘S. Plain text: menu \"Format > Make Plain Text\" before saving code.",
        "com.apple.Notes": "New note ⌘N. Type the title on the first line.",
    ]

    // MARK: lessons

    private static let lessonsURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Glide")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("lessons.json")
    }()

    static func lessons(_ bundleId: String) -> [String] {
        guard let d = try? Data(contentsOf: lessonsURL),
              let all = try? JSONSerialization.jsonObject(with: d) as? [String: [String]] else { return [] }
        return all[bundleId] ?? []
    }

    /// Saves one short lesson for an app (newest 8 kept).
    static func remember(_ lesson: String, bundleId: String) {
        var all: [String: [String]] = [:]
        if let d = try? Data(contentsOf: lessonsURL),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String]] { all = j }
        var list = all[bundleId] ?? []
        list.removeAll { $0.lowercased() == lesson.lowercased() }
        list.append(lesson)
        all[bundleId] = Array(list.suffix(8))
        if let d = try? JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted]) { try? d.write(to: lessonsURL) }
    }

    static func forget(bundleId: String) {
        guard let d = try? Data(contentsOf: lessonsURL),
              var all = try? JSONSerialization.jsonObject(with: d) as? [String: [String]] else { return }
        all[bundleId] = nil
        if let d = try? JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted]) { try? d.write(to: lessonsURL) }
    }

    // MARK: app facts

    /// VS Code's open folder for the window titled `windowTitle` ("index.html — my-site").
    static func vscodeFolder(windowTitle: String) -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Code/User/globalStorage/storage.json")
        guard let d = try? Data(contentsOf: url),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        var folders: [String] = []
        if let ws = j["windowsState"] as? [String: Any] {
            if let last = ws["lastActiveWindow"] as? [String: Any], let f = last["folder"] as? String { folders.append(f) }
            for w in (ws["openedWindows"] as? [[String: Any]]) ?? [] { if let f = w["folder"] as? String { folders.append(f) } }
        }
        if let bw = j["backupWorkspaces"] as? [String: Any] {
            for f in (bw["folders"] as? [[String: Any]]) ?? [] { if let u = f["folderUri"] as? String { folders.append(u) } }
        }
        let paths = folders.compactMap { URL(string: $0)?.path }.filter { !$0.isEmpty }
        let name = windowTitle.components(separatedBy: " — ").last?.trimmingCharacters(in: .whitespaces) ?? ""
        return paths.first { ($0 as NSString).lastPathComponent == name } ?? (name.isEmpty ? paths.first : nil)
    }

    /// Everything the model should know about `app` right now.
    static func context(for app: NSRunningApplication, windowTitle: String) -> String {
        let id = app.bundleIdentifier ?? ""
        var out: [String] = []
        if let n = notes[id] { out.append("App notes (\(app.localizedName ?? id)): " + n.replacingOccurrences(of: "\n", with: " ")) }
        if id == "com.microsoft.VSCode" {
            if let f = vscodeFolder(windowTitle: windowTitle) { out.append("VS Code open folder: \(f)") }
            else { out.append("VS Code has no folder open (or it is unknown). Ask which folder, or use ~/Desktop.") }
        }
        let l = lessons(id)
        if !l.isEmpty { out.append("Lessons from this user for this app: " + l.map { "- \($0)" }.joined(separator: " ")) }
        return out.joined(separator: "\n")
    }
}
