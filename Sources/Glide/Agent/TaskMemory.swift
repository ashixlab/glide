import Foundation

/// Short-term working memory for the session: what the user asked recently, what was done,
/// and the things "it", "both", "the project" refer to. Shown to the model with every request.
final class TaskMemory {
    private let lock = NSLock()
    private var recent: [(request: String, outcome: String)] = []
    private(set) var projectFolder: String?
    private var lastRequest = ""

    func newRequest(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        lastRequest = text
        recent.append((text, "(in progress)"))
        if recent.count > 6 { recent.removeFirst(recent.count - 6) }
    }

    /// Record the outcome of the latest action batch for the current request.
    func record(_ outcome: String) {
        lock.lock(); defer { lock.unlock() }
        guard !recent.isEmpty else { return }
        let prev = recent[recent.count - 1].outcome
        let joined = prev == "(in progress)" ? outcome : prev + "; " + outcome
        recent[recent.count - 1].outcome = String(joined.suffix(300))
    }

    /// Spoken requests arrive in pieces: keep the latest full text.
    func updateCurrent(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        guard !recent.isEmpty else { return }
        recent[recent.count - 1].request = text
        lastRequest = text
    }

    var currentRequest: String { lock.lock(); defer { lock.unlock() }; return lastRequest }

    func setProject(_ folder: String) {
        lock.lock(); projectFolder = folder; lock.unlock()
    }

    /// Text block for the model.
    func context() -> String {
        lock.lock(); defer { lock.unlock() }
        var out: [String] = []
        let done = recent.dropLast()
        if !done.isEmpty {
            out.append("Recent requests (oldest first):")
            out += done.map { "  - \"\($0.request.prefix(90))\" → \($0.outcome.prefix(160))" }
        }
        if let p = projectFolder { out.append("Current project folder: \(p)") }
        return out.joined(separator: "\n")
    }
}
