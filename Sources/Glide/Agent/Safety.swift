import AppKit
import ApplicationServices

/// Cheap, synchronous risk rules applied to every action before it runs.
enum Safety {
    private static let riskyWords = [
        "send", "delete", "remove", "erase", "empty trash", "pay", "purchase", "buy", "checkout",
        "check out", "place order", "order now", "submit", "transfer", "publish", "post", "tweet",
        "sign out", "log out", "uninstall", "format", "confirm", "move to trash", "discard", "reply all",
        "don't save", "dont save", "replace", "overwrite", "reset", "unsubscribe", "share", "invite", "accept invitation",
        "permanently", "revoke", "deactivate", "close account", "pay now", "donate", "book now", "reserve",
    ]

    /// True when the app has a window with unsaved changes (generic: AXDocumentEdited / dirty close button).
    static func hasUnsavedWork(pid: pid_t, onlyFocused: Bool = false) -> Bool {
        let ax = AXUIElementCreateApplication(pid)
        let wins = onlyFocused ? (WindowControl.focusedWindow(ax).map { [$0] } ?? []) : WindowControl.windows(ax)
        for w in wins {
            var edited: CFTypeRef?
            if AXUIElementCopyAttributeValue(w, "AXDocumentEdited" as CFString, &edited) == .success, (edited as? Bool) == true { return true }
            var title: CFTypeRef?
            AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &title)
            if let t = title as? String, t.hasPrefix("● ") || t.hasSuffix(" ●") || t.hasPrefix("*") { return true }   // VS Code / editors mark dirty titles
        }
        return false
    }
    private static let messagingApps: Set<String> = [
        "Messages", "Mail", "Slack", "WhatsApp", "Discord", "Telegram", "Microsoft Teams", "Signal",
        "Outlook", "Microsoft Outlook", "Messenger", "Spark", "Superhuman",
    ]
    private static let riskyKeys: Set<String> = ["cmd+delete", "cmd+backspace", "cmd+shift+delete", "cmd+option+delete"]

    /// Returns a human description if the action needs approval, else nil.
    static func review(kind: String, label: String? = nil, keys: String? = nil, text: String? = nil, submit: Bool = false, app: String) -> String? {
        if kind == "write_file", submit { return "Overwrite the file \(text ?? "")" }
        if kind == "delete_file" { return "Move \(text ?? "the file") to the Trash" }
        if let label, !label.isEmpty, ["click", "double_click", "menu"].contains(kind) {
            let l = (kind == "menu" ? (label.split(separator: ">").last.map(String.init) ?? label) : label)
                .lowercased().replacingOccurrences(of: "…", with: "").trimmingCharacters(in: .whitespaces)
            if riskyWords.contains(where: { l == $0 || l.hasPrefix($0 + " ") || l.hasSuffix(" " + $0) || l.contains(" " + $0 + " ") }) {
                return kind == "menu" ? "Choose menu “\(label)” in \(app)" : "Click “\(label)” in \(app)"
            }
        }
        if kind == "key", let keys {
            let combos = keys.lowercased().split(separator: " ").map(String.init)
            if combos.contains(where: riskyKeys.contains) { return "Press \(keys) in \(app)" }
            if messagingApps.contains(app), combos.contains(where: { $0 == "enter" || $0 == "return" || $0 == "cmd+enter" || $0 == "cmd+return" }) {
                return "Press \(keys) in \(app) (may send a message)"
            }
        }
        if kind == "type", messagingApps.contains(app), submit || (text?.contains("\n") ?? false) {
            return "Type and send “\(text?.prefix(60) ?? "")” in \(app)"
        }
        return nil
    }

    /// Label of whatever element sits under a raw coordinate click.
    static func labelAt(_ p: CGPoint) -> String? {
        let sys = AXUIElementCreateSystemWide()
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(sys, Float(p.x), Float(p.y), &el) == .success, let el else { return nil }
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let s = v as? String, !s.isEmpty { return s }
        }
        return nil
    }
}

/// Thread-safe flag.
final class AtomicFlag {
    private var value = false
    private let lock = NSLock()
    func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
