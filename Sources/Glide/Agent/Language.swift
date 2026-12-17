import Foundation
import NaturalLanguage

/// Background audio (a video, a call, people nearby) reaches the mic and gets transcribed as if the user said it.
/// Speech clearly in a language the user doesn't use is treated as background and never acted on.
enum Language {
    /// Languages the user speaks (ISO codes). Hinglish is transcribed as English or Hindi.
    static var allowed: Set<String> = {
        let saved = UserDefaults.standard.string(forKey: "allowedLanguages") ?? "en,hi"
        return Set(saved.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
    }()

    static let commandWords: Set<String> = [
        "open", "close", "quit", "scroll", "create", "play", "pause", "stop", "go", "search", "volume", "window", "windows",
        "tab", "tabs", "click", "type", "write", "delete", "move", "show", "find", "check", "start", "run", "launch",
        "maximize", "minimize", "expand", "desktop", "chrome", "youtube", "spotify", "terminal", "code", "finder", "file",
        "folder", "next", "previous", "mute", "unmute", "undo", "save", "copy", "paste", "select", "zoom", "reload",
    ]

    /// The dominant language of `text` and how sure the recognizer is.
    static func detect(_ text: String) -> (code: String, confidence: Double)? {
        let r = NLLanguageRecognizer()
        r.processString(text)
        guard let best = r.languageHypotheses(withMaximum: 1).first else { return nil }
        return (best.key.rawValue, best.value)
    }

    /// False only when the text is clearly (confidently, and long enough to judge) in a language not allowed.
    static func isAllowed(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Non-Latin scripts other than Devanagari (e.g. 找我找我) are never the user here.
        let scalars = t.unicodeScalars.filter { $0.properties.isAlphabetic }
        if !scalars.isEmpty {
            let latinOrDevanagari = scalars.filter { $0.value < 0x0250 || (0x0900...0x097F).contains($0.value) }.count
            if Double(latinOrDevanagari) / Double(scalars.count) < 0.5 { return false }
        }
        // A clear English command word means the user is talking to us, whatever the detector thinks.
        let words = Set(t.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty })
        if !words.isDisjoint(with: commandWords) { return true }
        guard t.split(separator: " ").count >= 2, let d = detect(t) else { return true }
        let code = String(d.code.prefix(2))
        if allowed.contains(code) { return true }
        return d.confidence < 0.7
    }
}
