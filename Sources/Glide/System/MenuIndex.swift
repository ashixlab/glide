import AppKit
import ApplicationServices

/// Reads an app's menu bar: every command with its keyboard shortcut. This is the app's own list of
/// what it can do, so the agent can learn an unfamiliar app in ~100 ms instead of guessing shortcuts.
enum MenuIndex {
    struct Entry {
        let path: [String]        // ["File", "New File…"]
        let shortcut: String      // "⌘N" or ""
        let enabled: Bool
        let element: AXUIElement
        var line: String { path.joined(separator: " > ") + (shortcut.isEmpty ? "" : "  \(shortcut)") + (enabled ? "" : "  [disabled]") }
    }

    private static var cache: [pid_t: (Date, [Entry])] = [:]
    private static let lock = NSLock()

    /// All menu items of `pid` (cached for 20 s; menus change with context).
    static func entries(pid: pid_t, fresh: Bool = false) -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        if !fresh, let (t, e) = cache[pid], Date().timeIntervalSince(t) < 20 { return e }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &bar) == .success, let bar else { return [] }
        var out: [Entry] = []
        let tops = children(bar as! AXUIElement)
        for top in tops.dropFirst() {          // skip the Apple menu
            let title = string(top, kAXTitleAttribute)
            guard !title.isEmpty else { continue }
            for menu in children(top) { walk(menu, path: [title], depth: 0, into: &out) }
        }
        cache[pid] = (Date(), out)
        return out
    }

    private static func walk(_ menu: AXUIElement, path: [String], depth: Int, into out: inout [Entry]) {
        guard depth < 3, out.count < 1500 else { return }
        for item in children(menu) {
            let title = string(item, kAXTitleAttribute)
            guard !title.isEmpty else { continue }   // separators
            let p = path + [title]
            let sub = children(item)
            if let submenu = sub.first(where: { string($0, kAXRoleAttribute) == "AXMenu" }) {
                walk(submenu, path: p, depth: depth + 1, into: &out)
                continue
            }
            var enabled: CFTypeRef?
            AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabled)
            out.append(Entry(path: p, shortcut: shortcut(item), enabled: (enabled as? Bool) ?? true, element: item))
        }
    }

    /// Compact overview for the model: each menu with its commands.
    static func summary(pid: pid_t, maxChars: Int = 2200) -> String {
        let all = entries(pid: pid).filter { $0.enabled }
        guard !all.isEmpty else { return "" }
        var byMenu: [(String, [String])] = []
        for e in all {
            let top = e.path[0]
            let rest = e.path.dropFirst().joined(separator: " > ") + (e.shortcut.isEmpty ? "" : " \(e.shortcut)")
            if let i = byMenu.firstIndex(where: { $0.0 == top }) { byMenu[i].1.append(rest) } else { byMenu.append((top, [rest])) }
        }
        var out = ""
        for (top, items) in byMenu {
            let line = "\(top): " + items.joined(separator: "; ") + "\n"
            if out.count + line.count > maxChars {
                out += "\(top): (\(items.count) items, use menus query to search)\n"
            } else {
                out += line
            }
        }
        return out
    }

    /// Items whose path contains every word of `query`.
    static func search(pid: pid_t, query: String, limit: Int = 40) -> [Entry] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        return entries(pid: pid).filter { e in
            let hay = e.path.joined(separator: " ").lowercased()
            return words.allSatisfy { hay.contains($0) }
        }.prefix(limit).map { $0 }
    }

    /// Presses the item at `path` ("File > New File…"). Matching ignores case and trailing "…"/"...".
    static func press(pid: pid_t, path: String) -> String {
        // Compare letters and digits only: titles can carry invisible marks, odd spaces or "…".
        func norm(_ s: String) -> String {
            String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == " " }.map(Character.init))
                .split(separator: " ").joined(separator: " ")
        }
        let want = path.split(separator: ">").map { norm(String($0)) }
        let all = entries(pid: pid, fresh: true)
        let hit = all.first { $0.path.map(norm) == want }
            ?? all.first { e in want.last.map { norm(e.path.last ?? "") == $0 } ?? false && (want.count < 2 || norm(e.path[0]) == want[0]) }
        guard let hit else {
            let near = search(pid: pid, query: want.last ?? path, limit: 6).map(\.line)
            return "error: no menu item '\(path)'" + (near.isEmpty ? "" : ". Similar: " + near.joined(separator: " | "))
        }
        guard hit.enabled else { return "error: '\(hit.path.joined(separator: " > "))' is disabled right now" }
        let r = AXUIElementPerformAction(hit.element, kAXPressAction as CFString)
        return r == .success ? "chose menu \(hit.path.joined(separator: " > "))" : "error: menu item refused to press"
    }

    // MARK: - AX helpers

    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &v)
        return (v as? [AXUIElement]) ?? []
    }

    private static func string(_ e: AXUIElement, _ a: String) -> String {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(e, a as CFString, &v)
        return (v as? String) ?? ""
    }

    /// AXMenuItemCmdChar + AXMenuItemCmdModifiers -> "⌃⌥⇧⌘N".
    private static func shortcut(_ item: AXUIElement) -> String {
        let ch = string(item, "AXMenuItemCmdChar")
        guard !ch.isEmpty else { return "" }
        var m: CFTypeRef?
        AXUIElementCopyAttributeValue(item, "AXMenuItemCmdModifiers" as CFString, &m)
        let mods = (m as? Int) ?? 0
        var s = ""
        if mods & 4 != 0 { s += "⌃" }
        if mods & 2 != 0 { s += "⌥" }
        if mods & 1 != 0 { s += "⇧" }
        if mods & 8 == 0 { s += "⌘" }
        return s + ch.uppercased()
    }
}
