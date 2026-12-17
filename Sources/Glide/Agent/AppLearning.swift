import AppKit
import ApplicationServices

private let learnDir: URL = {
    let d = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Glide")
    try? FileManager.default.createDirectory(at: d.appendingPathComponent("apps"), withIntermediateDirectories: true)
    return d
}()

// MARK: - App profiles (built automatically, for any app)

struct AppProfile: Codable {
    var bundleID: String
    var name: String
    var kind: String
    var panels: [String]
    var topMenus: [String]
    var uses: Int
    var firstSeen: Date
    var lastUsed: Date

    var line: String {
        "App profile: \(name) is a \(kind) app" + (panels.isEmpty ? "" : "; panels: " + panels.prefix(10).joined(separator: ", "))
            + "; menus: " + topMenus.joined(separator: ", ") + "; used \(uses) time(s)."
    }
}

enum AppProfiles {
    private static func url(_ id: String) -> URL { learnDir.appendingPathComponent("apps/\(id).json") }

    static func load(_ id: String) -> AppProfile? {
        guard let d = try? Data(contentsOf: url(id)) else { return nil }
        return try? JSONDecoder().decode(AppProfile.self, from: d)
    }

    static func save(_ p: AppProfile) {
        if let d = try? JSONEncoder().encode(p) { try? d.write(to: url(p.bundleID)) }
    }

    /// Builds or refreshes the profile from what the app exposes right now. Cheap (~20–80 ms).
    static func observe(_ app: NSRunningApplication, snapshot: ScreenSnapshot) -> AppProfile {
        let id = app.bundleIdentifier ?? app.localizedName ?? "unknown"
        var p = load(id) ?? AppProfile(bundleID: id, name: app.localizedName ?? id, kind: "unknown", panels: [], topMenus: [],
                                       uses: 0, firstSeen: Date(), lastUsed: Date())
        p.uses += 1
        p.lastUsed = Date()
        let menus = MenuIndex.entries(pid: app.processIdentifier)
        var tops: [String] = []
        for e in menus where !tops.contains(e.path[0]) { tops.append(e.path[0]) }
        if !tops.isEmpty { p.topMenus = tops }
        let panels = namedPanels(app.processIdentifier)
        if !panels.isEmpty { p.panels = panels }
        p.kind = inferKind(app, snapshot: snapshot, menus: tops, menuItems: menus.map { $0.path.last ?? "" })
        save(p)
        return p
    }

    /// Generic guess at what kind of app this is, from its accessibility tree and menus.
    static func inferKind(_ app: NSRunningApplication, snapshot: ScreenSnapshot, menus: [String], menuItems: [String]) -> String {
        let id = app.bundleIdentifier ?? ""
        let text = snapshot.text.lowercased()
        let items = Set(menuItems.map { $0.lowercased() })
        if BrowserControl.chromium.contains(id) || id == "com.apple.Safari" || text.contains("address and search bar") { return "web browser" }
        if text.contains("textarea \"shell\"") || id.contains("Terminal") || id.contains("iterm") { return "terminal" }
        if menus.contains(where: { ["Game", "Moves"].contains($0) }) { return "game" }
        if menus.contains(where: { ["Playback", "Controls", "Sequence", "Clip", "Timeline"].contains($0) }) { return "media/video editor" }
        if snapshot.isThin { return "canvas (few accessible elements: use screenshots with marks and grid)" }
        if items.contains("go to definition") || menus.contains("Selection") && menus.contains("Go") { return "code editor" }
        if items.contains("save") && (items.contains("print…") || items.contains("print...")) { return "document editor" }
        return "general"
    }

    /// Names of the big areas of the focused window (side bars, editors, timelines, panels).
    static func namedPanels(_ pid: pid_t) -> [String] {
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.3)
        guard let w = WindowControl.focusedWindow(ax) else { return [] }
        var out: [String] = []
        func walk(_ e: AXUIElement, depth: Int) {
            guard depth < 6, out.count < 14 else { return }
            for c in WindowControl.childrenOf(e) {
                var role: CFTypeRef?, desc: CFTypeRef?, title: CFTypeRef?
                AXUIElementCopyAttributeValue(c, kAXRoleAttribute as CFString, &role)
                let r = role as? String ?? ""
                guard ["AXGroup", "AXSplitGroup", "AXScrollArea", "AXTabGroup", "AXList", "AXOutline", "AXTable", "AXToolbar", "AXWebArea"].contains(r)
                else { continue }
                AXUIElementCopyAttributeValue(c, kAXDescriptionAttribute as CFString, &desc)
                AXUIElementCopyAttributeValue(c, kAXTitleAttribute as CFString, &title)
                let n = ((desc as? String) ?? (title as? String) ?? "").trimmingCharacters(in: .whitespaces)
                if !n.isEmpty, n.count < 40, !out.contains(n) { out.append(n) }
                walk(c, depth: depth + 1)
            }
        }
        walk(w, depth: 0)
        return out
    }
}

// MARK: - Help menu search (every Mac app has one)

enum HelpSearch {
    /// Types `query` into the app's Help-menu search field and returns the matching menu commands and topics.
    /// `typeText` types through the agent's keyboard (the field is focused when the Help menu opens).
    static func run(pid: pid_t, query: String, typeText: (String) -> Void, pressEsc: () -> Void) -> String {
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 1.0)
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXMenuBarAttribute as CFString, &bar) == .success, let bar else { return "error: no menu bar" }
        let tops = WindowControl.childrenOf(bar as! AXUIElement)
        // The Help menu is the last menu-bar item (its title is localised).
        guard let help = tops.last else { return "error: no Help menu" }
        AXUIElementPerformAction(help, kAXPressAction as CFString)
        usleep(350_000)
        // Find the Help menu's search field; only type if it really has keyboard focus.
        func findField(_ e: AXUIElement, depth: Int) -> AXUIElement? {
            guard depth < 4 else { return nil }
            for c in WindowControl.childrenOf(e) {
                var role: CFTypeRef?
                AXUIElementCopyAttributeValue(c, kAXRoleAttribute as CFString, &role)
                if ["AXSearchField", "AXTextField"].contains(role as? String ?? "") { return c }
                if let f = findField(c, depth: depth + 1) { return f }
            }
            return nil
        }
        guard let field = findField(help, depth: 0) else {
            pressEsc()
            return "This app's Help menu has no search field."
        }
        var focused: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXFocusedAttribute as CFString, &focused)
        if (focused as? Bool) == true {
            typeText(query)
        } else {
            AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, query as CFString)
        }
        usleep(900_000)
        var results: [String] = []
        func collect(_ e: AXUIElement, depth: Int) {
            guard depth < 4, results.count < 25 else { return }
            for c in WindowControl.childrenOf(e) {
                var role: CFTypeRef?, title: CFTypeRef?
                AXUIElementCopyAttributeValue(c, kAXRoleAttribute as CFString, &role)
                AXUIElementCopyAttributeValue(c, kAXTitleAttribute as CFString, &title)
                if (role as? String) == "AXMenuItem", let t = title as? String, !t.isEmpty, t.lowercased() != "search" { results.append(t) }
                collect(c, depth: depth + 1)
            }
        }
        collect(help, depth: 0)
        pressEsc()
        usleep(100_000)
        pressEsc()
        let useful = results.filter { !$0.isEmpty }
        return useful.isEmpty ? "Help search for '\(query)' found nothing." :
            "Help search for '\(query)' (menu commands and help topics):\n" + useful.map { "- " + $0 }.joined(separator: "\n")
    }
}

// MARK: - Skills learned from experience

struct Skill: Codable {
    var id: String
    var bundleID: String
    var app: String
    var request: String
    var steps: [[String: String]]     // sanitized actions (string values only)
    var uses: Int
    var lastUsed: Date
}

enum Skills {
    private static let url = learnDir.appendingPathComponent("skills.json")
    private static let lock = NSLock()

    static func all() -> [Skill] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Skill].self, from: d)) ?? []
    }

    private static func write(_ s: [Skill]) {
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: url) }
    }

    static func words(_ s: String) -> Set<String> {
        let stop: Set<String> = ["the", "a", "an", "to", "in", "on", "of", "and", "it", "this", "that", "please", "can", "you", "my", "me", "for", "with", "is", "now", "just", "okay", "ok"]
        return Set(s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count > 1 && !stop.contains($0) })
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        let x = words(a), y = words(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        return Double(x.intersection(y).count) / Double(x.union(y).count)
    }

    /// Skills for this request (and app, if given), best first.
    static func matching(_ request: String, bundleID: String?) -> [Skill] {
        all().filter { bundleID == nil || $0.bundleID == bundleID }
            .map { ($0, similarity($0.request, request)) }
            .filter { $0.1 >= 0.6 }
            .sorted { $0.1 > $1.1 }
            .prefix(3).map { $0.0 }
    }

    /// Saves a skill (replacing one for the same app with a near-identical request).
    static func learn(request: String, bundleID: String, app: String, steps: [[String: String]]) {
        lock.lock(); defer { lock.unlock() }
        var list = all()
        if let i = list.firstIndex(where: { $0.bundleID == bundleID && similarity($0.request, request) > 0.8 }) {
            list[i].steps = steps; list[i].request = request; list[i].lastUsed = Date()
        } else {
            list.append(Skill(id: "S\((list.map { Int($0.id.dropFirst()) ?? 0 }.max() ?? 0) + 1)", bundleID: bundleID, app: app,
                              request: request, steps: steps, uses: 0, lastUsed: Date()))
        }
        if list.count > 300 { list = Array(list.sorted { $0.lastUsed > $1.lastUsed }.prefix(300)) }
        write(list)
    }

    static func get(_ id: String) -> Skill? { all().first { $0.id.lowercased() == id.lowercased() } }

    static func markUsed(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        var list = all()
        if let i = list.firstIndex(where: { $0.id == id }) { list[i].uses += 1; list[i].lastUsed = Date(); write(list) }
    }

    static func forget(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        write(all().filter { $0.id != id })
    }

    /// Turns an action that ran into a reusable step: refs become "find by role + label", coordinates are not reusable.
    static func sanitize(_ a: [String: Any], node: UINode?) -> [String: String]? {
        var out: [String: String] = [:]
        for (k, v) in a {
            if ["ref", "mark", "cell", "x", "y", "to_x", "to_y", "to_cell", "to_mark", "space", "window_id"].contains(k) { continue }
            if let s = v as? String { out[k] = s } else if let b = v as? Bool { out[k] = b ? "true" : "false" }
            else if let n = v as? NSNumber { out[k] = n.stringValue }
        }
        if a["ref"] != nil {
            guard let node, !node.label.isEmpty else { return nil }
            out["find_role"] = node.role
            out["find_label"] = node.label
        } else if a["mark"] != nil || a["cell"] != nil || a["x"] != nil || a["window_id"] != nil {
            return nil   // position-dependent: not safely repeatable
        }
        return out
    }
}
