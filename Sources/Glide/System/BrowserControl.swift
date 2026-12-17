import AppKit

/// Loads URLs into a specific browser window by asking the browser directly (Apple Events),
/// instead of raising the window and typing into it — keystrokes go to whatever window
/// Chrome considers active, which is often not the one we raised.
enum BrowserControl {
    static let chromium: Set<String> = ["com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac",
                                        "com.vivaldi.Vivaldi", "company.thebrowser.Browser", "com.operasoftware.Opera"]

    enum Outcome { case ok(String), notFound, notAllowed(String), failed(String) }

    /// Sets the URL of the active tab of the browser window whose centre lies in `region` (AX coordinates).
    static func load(_ url: String, app: NSRunningApplication, region: CGRect) -> Outcome {
        guard let id = app.bundleIdentifier, let name = app.localizedName else { return .failed("unknown browser") }
        let tab: String
        if chromium.contains(id) { tab = "active tab of w" }
        else if id == "com.apple.Safari" { tab = "current tab of w" }
        else { return .failed("\(name) can't be controlled directly") }
        let safeURL = url.replacingOccurrences(of: "\\", with: "%5C").replacingOccurrences(of: "\"", with: "%22")
        let script = """
        tell application "\(name)"
            repeat with w in windows
                set b to bounds of w
                set cx to ((item 1 of b) + (item 3 of b)) / 2
                set cy to ((item 2 of b) + (item 4 of b)) / 2
                if cx ≥ \(Int(region.minX)) and cx ≤ \(Int(region.maxX)) and cy ≥ \(Int(region.minY)) and cy ≤ \(Int(region.maxY)) then
                    set URL of \(tab) to "\(safeURL)"
                    return "ok"
                end if
            end repeat
            return "none"
        end tell
        """
        var result = ""
        var errInfo: NSDictionary?
        // NSAppleScript must run on the main thread; callers are on the executor queue.
        let run = {
            let s = NSAppleScript(source: script)
            result = s?.executeAndReturnError(&errInfo).stringValue ?? ""
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.sync(execute: run) }
        if let errInfo {
            let code = errInfo[NSAppleScript.errorNumber] as? Int ?? 0
            let msg = errInfo[NSAppleScript.errorMessage] as? String ?? "AppleScript error"
            return code == -1743 || code == -1744 ? .notAllowed(msg) : .failed("\(msg) (\(code))")
        }
        return result == "ok" ? .ok(name) : .notFound
    }

    /// Title of the active tab of the window in `region` (to verify a load).
    static func title(app: NSRunningApplication, region: CGRect) -> String? {
        guard let id = app.bundleIdentifier, let name = app.localizedName else { return nil }
        let tab = chromium.contains(id) ? "active tab of w" : "current tab of w"
        let prop = chromium.contains(id) ? "title" : "name"
        let script = """
        tell application "\(name)"
            repeat with w in windows
                set b to bounds of w
                set cx to ((item 1 of b) + (item 3 of b)) / 2
                set cy to ((item 2 of b) + (item 4 of b)) / 2
                if cx ≥ \(Int(region.minX)) and cx ≤ \(Int(region.maxX)) and cy ≥ \(Int(region.minY)) and cy ≤ \(Int(region.maxY)) then
                    return \(prop) of \(tab) & " | " & URL of \(tab)
                end if
            end repeat
            return ""
        end tell
        """
        var out: String?
        let run = { out = NSAppleScript(source: script)?.executeAndReturnError(nil).stringValue }
        if Thread.isMainThread { run() } else { DispatchQueue.main.sync(execute: run) }
        return out.flatMap { $0.isEmpty ? nil : $0 }
    }
}
