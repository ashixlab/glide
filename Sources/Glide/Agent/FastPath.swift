import Foundation

/// "L0" commands handled locally with zero model calls (< 50 ms).
enum FastPath {
    /// Returns `act` actions for a typed command, or nil if the model should handle it.
    static func match(_ raw: String) -> [[String: Any]]? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
        let lower = s.lowercased()

        if let url = urlTarget(lower, original: s) { return [["do": "open_url", "url": url]] }

        for verb in ["open ", "launch ", "start ", "switch to ", "go to "] where lower.hasPrefix(verb) {
            let name = String(s.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, name.split(separator: " ").count <= 3, !name.contains(" and ") {
                return [["do": "open_app", "app": name]]
            }
        }

        let simple: [String: [String: Any]] = [
            "scroll down": ["do": "scroll", "direction": "down", "amount": 8],
            "scroll up": ["do": "scroll", "direction": "up", "amount": 8],
            "new tab": ["do": "key", "keys": "cmd+t"],
            "close tab": ["do": "key", "keys": "cmd+w"],
            "close window": ["do": "key", "keys": "cmd+w"],
            "new window": ["do": "key", "keys": "cmd+n"],
            "go back": ["do": "key", "keys": "cmd+["],
            "back": ["do": "key", "keys": "cmd+["],
            "go forward": ["do": "key", "keys": "cmd+]"],
            "reload": ["do": "key", "keys": "cmd+r"],
            "refresh": ["do": "key", "keys": "cmd+r"],
            "undo": ["do": "key", "keys": "cmd+z"],
            "redo": ["do": "key", "keys": "cmd+shift+z"],
            "save": ["do": "key", "keys": "cmd+s"],
            "copy": ["do": "key", "keys": "cmd+c"],
            "paste": ["do": "key", "keys": "cmd+v"],
            "select all": ["do": "key", "keys": "cmd+a"],
            "quit": ["do": "key", "keys": "cmd+q"],
            "minimize": ["do": "key", "keys": "cmd+m"],
            "spotlight": ["do": "key", "keys": "cmd+space"],
        ]
        if let a = simple[lower] { return [a] }
        return nil
    }

    private static func urlTarget(_ lower: String, original: String) -> String? {
        var rest = lower
        for verb in ["open ", "go to ", "visit ", "navigate to "] where rest.hasPrefix(verb) {
            rest = String(rest.dropFirst(verb.count))
        }
        rest = rest.trimmingCharacters(in: .whitespaces)
        guard !rest.contains(" ") else { return nil }
        if rest.hasPrefix("http://") || rest.hasPrefix("https://") { return rest }
        let tlds = [".com", ".org", ".net", ".io", ".dev", ".ai", ".app", ".co", ".in", ".edu", ".gov"]
        if tlds.contains(where: { rest.hasSuffix($0) || rest.contains($0 + "/") }) { return "https://" + rest }
        return nil
    }
}
