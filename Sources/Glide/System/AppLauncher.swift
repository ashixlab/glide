import AppKit

/// Finds apps by loose spoken names ("chrome" -> Google Chrome) and makes sure they
/// end up frontmost with a window, so the agent has something to act on.
enum AppLauncher {
    private static let aliases: [String: String] = [
        "chrome": "Google Chrome", "google": "Google Chrome",
        "vs code": "Visual Studio Code", "vscode": "Visual Studio Code", "code": "Visual Studio Code",
        "settings": "System Settings", "system preferences": "System Settings", "preferences": "System Settings",
        "word": "Microsoft Word", "excel": "Microsoft Excel", "powerpoint": "Microsoft PowerPoint",
        "outlook": "Microsoft Outlook", "teams": "Microsoft Teams", "whatsapp": "WhatsApp",
        "mail": "Mail", "email": "Mail", "messages": "Messages", "imessage": "Messages",
        "terminal": "Terminal", "finder": "Finder", "calculator": "Calculator",
    ]

    private static var installedCache: [URL]?

    static func installedApps() -> [URL] {
        if let c = installedCache { return c }
        let fm = FileManager.default
        let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications",
                    "/System/Applications/Utilities", fm.homeDirectoryForCurrentUser.path + "/Applications"]
        var out: [URL] = []
        for d in dirs {
            let items = (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: d), includingPropertiesForKeys: nil)) ?? []
            out += items.filter { $0.pathExtension == "app" }
        }
        installedCache = out
        return out
    }

    private static func norm(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: ".app", with: "").trimmingCharacters(in: .whitespaces)
    }

    /// Best match: exact name, then alias, then "contains" (shortest name wins).
    static func resolve(_ spoken: String) -> (running: NSRunningApplication?, url: URL?, name: String) {
        var want = norm(spoken)
        if let a = aliases[want] { want = norm(a) }
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let installed = installedApps()
        let runningFor = { (url: URL) in running.first { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL } }
        // 1) Exact name, running or installed ("Claude Code URL Handler" must never become "Code").
        if let r = running.first(where: { norm($0.localizedName ?? "") == want }) { return (r, r.bundleURL, r.localizedName ?? spoken) }
        if let u = installed.first(where: { norm($0.deletingPathExtension().lastPathComponent) == want }) {
            return (runningFor(u), u, u.deletingPathExtension().lastPathComponent)
        }
        // 2) The request is part of an app name ("chrome" -> "Google Chrome"): shortest such name.
        let wantWords = Set(want.split(separator: " ").map(String.init))
        func isWordPart(_ name: String) -> Bool {
            let nw = name.split(separator: " ").map(String.init)
            return name.contains(want) && (nw.contains(where: { $0.hasPrefix(want) }) || want.contains(" "))
        }
        if let r = running.filter({ isWordPart(norm($0.localizedName ?? "")) }).min(by: { ($0.localizedName ?? "").count < ($1.localizedName ?? "").count }) {
            return (r, r.bundleURL, r.localizedName ?? spoken)
        }
        if let u = installed.filter({ isWordPart(norm($0.deletingPathExtension().lastPathComponent)) })
            .min(by: { $0.lastPathComponent.count < $1.lastPathComponent.count }) {
            return (runningFor(u), u, u.deletingPathExtension().lastPathComponent)
        }
        // 3) An app name inside a longer request ("open claude please"): the longest whole-word name wins.
        func containedName(_ n: String) -> Bool {
            let nw = Set(n.split(separator: " ").map(String.init))
            return n.count >= 3 && !nw.isEmpty && nw.isSubset(of: wantWords)
        }
        if let r = running.filter({ containedName(norm($0.localizedName ?? "")) }).max(by: { ($0.localizedName ?? "").count < ($1.localizedName ?? "").count }) {
            return (r, r.bundleURL, r.localizedName ?? spoken)
        }
        if let u = installed.filter({ containedName(norm($0.deletingPathExtension().lastPathComponent)) })
            .max(by: { $0.lastPathComponent.count < $1.lastPathComponent.count }) {
            return (runningFor(u), u, u.deletingPathExtension().lastPathComponent)
        }
        return (nil, nil, spoken)
    }

    /// On-screen normal windows owned by `pid`.
    static func windowCount(_ pid: pid_t) -> Int {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return 0 }
        return list.filter {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
        }.count
    }

    /// Launches or re-opens (which makes apps like Chrome create a window). Blocks up to ~2 s. Call off the main thread.
    static func open(url: URL) -> NSRunningApplication? {
        let sem = DispatchSemaphore(value: 0)
        var app: NSRunningApplication?
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { a, _ in app = a; sem.signal() }
        _ = sem.wait(timeout: .now() + 2)
        return app
    }

    static func waitFor(_ pid: pid_t, timeout: TimeInterval, until: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if until() { return true }
            usleep(30_000)
        }
        return until()
    }
}
