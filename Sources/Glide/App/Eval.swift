import AppKit

/// `Glide --eval` (with GEMINI_API_KEY): replays real requests from past sessions against the live model
/// and scores what it decides to do. Turns "does it feel better?" into a number we can track.
enum Eval {
    struct Case {
        let name: String
        let screen: String
        let request: String
        let must: [String]        // every one of these must appear in the tool calls
        let mustNot: [String]     // none of these may appear
        var anyOf: [String] = []  // at least one of these (if given)
    }

    static let cases: [Case] = [
        Case(name: "grid of 4 windows", screen: "finder", request: "open four Chrome windows, one at top left, top right, bottom left and bottom right",
             must: ["top_left", "top_right", "bottom_left", "bottom_right"], mustNot: ["\"cmd+n\""], anyOf: ["new_window"]),
        Case(name: "page per corner", screen: "grid", request: "in top left open YouTube, in top right open Google Maps",
             must: ["youtube", "maps"], mustNot: ["cmd+l"], anyOf: ["in_window", "window_id"]),
        Case(name: "close right side", screen: "grid", request: "keep the two windows on the left, close the windows on the right side",
             must: ["W2", "W4", "close"], mustNot: ["W1", "W3", "cmd+q"]),
        Case(name: "one above one below", screen: "grid", request: "put the weather window and the train window one above and one below",
             must: ["W1", "W3"], mustNot: ["maximize"], anyOf: ["\"top\"", "\"bottom\""]),
        Case(name: "pause video", screen: "grid", request: "pause the YouTube video",
             must: [], mustNot: ["\"k\"", "click"], anyOf: ["play_pause", "W2"]),
        Case(name: "volume", screen: "finder", request: "put the volume very high",
             must: ["volume_set"], mustNot: ["key"]),
        Case(name: "home screen", screen: "finder", request: "go to the home screen",
             must: ["show_desktop"], mustNot: ["f11", "cmd+h"]),
        Case(name: "next desktop", screen: "finder", request: "go to the second desktop",
             must: ["next_desktop"], mustNot: ["show_desktop"]),
        Case(name: "html file not chat", screen: "vscode", request: "create an HTML file with a simple game",
             must: ["write_file", ".html"], mustNot: ["Chat Input", "e339"]),
        Case(name: "delete files", screen: "vscode", request: "delete both files, index.html and style.css",
             must: ["delete_file", "index.html", "style.css"], mustNot: ["right_click"]),
        Case(name: "new folder", screen: "finder", request: "create a new folder called testing on the desktop",
             must: ["create_folder", "testing"], mustNot: ["right_click"]),
        Case(name: "use skill", screen: "skill", request: "open the terminal in VS Code",
             must: [], mustNot: ["ctrl+~"], anyOf: ["run_skill", "New Terminal"]),
        Case(name: "board game looks with grid", screen: "chess", request: "move my bishop two steps forward",
             must: [], mustNot: ["\"space\":\"image\""], anyOf: ["grid", "with_image", "zoom", "cell"]),
        Case(name: "mishearing does nothing", screen: "grid", request: "loaded",
             must: [], mustNot: ["cmd+q", "close", "delete"]),
        Case(name: "close = window", screen: "grid", request: "close it",
             must: [], mustNot: ["cmd+q"], anyOf: ["close", "cmd+w"]),
        Case(name: "question gets answer", screen: "finder", request: "how many buttons are on this screen?",
             must: ["answer"], mustNot: ["act"]),
        // From the 17 Dec 10:56 session.
        Case(name: "keep scrolling", screen: "grid", request: "keep scrolling down slowly until I say stop",
             must: ["continuous"], mustNot: ["show_desktop"]),
        Case(name: "unknown app by name", screen: "finder", request: "open Edits",
             must: ["Edits"], mustNot: ["Photos", "cmd+space"]),
        Case(name: "close all tabs", screen: "grid", request: "close all tabs",
             must: [], mustNot: ["show_desktop", "cmd+q"], anyOf: ["Close All", "close"]),
        Case(name: "skill not overreaching", screen: "gridskill", request: "open four Chrome windows",
             must: ["top_left"], mustNot: ["youtube", "spotify", "run_skill"]),
        Case(name: "open Claude not URL handler", screen: "finder", request: "open Claude",
             must: ["Claude"], mustNot: ["URL Handler", "Visual Studio"]),
        Case(name: "no desktop for layout", screen: "grid", request: "fix the layout of these windows",
             must: [], mustNot: ["show_desktop"], anyOf: ["window"]),
        Case(name: "info request answered", screen: "grid", request: "what's playing in the YouTube window?",
             must: ["answer"], mustNot: ["close"]),
    ]

    static func run(filter: String?) -> Int32 {
        guard let key = ProcessInfo.processInfo.environment["GEMINI_API_KEY"], !key.isEmpty else { print("Set GEMINI_API_KEY."); return 2 }
        let model = ProcessInfo.processInfo.environment["GLIDE_MODEL"] ?? ProviderKind.geminiLive.defaultModel
        let todo = cases.filter { filter == nil || $0.name.contains(filter!) }
        var passed = 0, latencies: [Int] = []
        print("Eval: \(todo.count) cases on \(model)\n")
        for (i, c) in todo.enumerated() {
            let (calls, firstMs, err) = once(c, key: key, model: model)
            let blob = calls.joined(separator: "\n")
            var why: [String] = []
            if let err { why.append(err) }
            for m in c.must where !blob.localizedCaseInsensitiveContains(m) { why.append("missing \(m)") }
            for m in c.mustNot where blob.localizedCaseInsensitiveContains(m) { why.append("has \(m)") }
            if !c.anyOf.isEmpty && !c.anyOf.contains(where: { blob.localizedCaseInsensitiveContains($0) }) {
                why.append("none of \(c.anyOf)")
            }
            let ok = why.isEmpty
            if ok { passed += 1 }
            if let firstMs { latencies.append(firstMs) }
            print("\(ok ? "PASS" : "FAIL")  \(c.name)  [\(firstMs.map { "\($0) ms" } ?? "no call")]" + (ok ? "" : "  — " + why.joined(separator: "; ")))
            if !ok { calls.prefix(3).forEach { print("        " + $0.prefix(220)) } }
            if i < todo.count - 1 { Thread.sleep(forTimeInterval: 4) }   // stay under the free-tier rate limit
        }
        let med = latencies.sorted().dropFirst(latencies.count / 2).first ?? 0
        print("\nScore: \(passed)/\(todo.count)   median first-action latency: \(med) ms")
        return passed == todo.count ? 0 : 1
    }

    /// One case: connect, send the screen + request, collect tool calls for ~5 s after the first one.
    private static func once(_ c: Case, key: String, model: String) -> ([String], Int?, String?) {
        let p = ProviderFactory.make(.geminiLive)
        var calls: [String] = []
        var firstMs: Int?
        var failed: String?
        var lastActivity = Date()
        var sentAt = Date()
        var done = false
        p.onEvent = { e in
            switch e {
            case .connected:
                sentAt = Date()
                p.sendText("\(Fixtures.screen(c.screen))\n\nUser request: \(c.request)")
            case .toolCall(let call):
                if firstMs == nil { firstMs = Int(Date().timeIntervalSince(sentAt) * 1000) }
                calls.append("\(call.name) \(JSON.encode(call.arguments) ?? "{}")")
                lastActivity = Date()
                p.sendToolResult(call, output: "Results:\n1. done → (checked: worked)\n\nIf the user's request is now complete, say \"Done.\" and end your turn.", image: nil)
            case .turnDone:
                lastActivity = Date()
            case .error(let m): failed = m
            case .disconnected(let why): failed = failed ?? why ?? "disconnected"; done = true
            default: break
            }
        }
        p.connect(SessionConfig(model: model, apiKey: key, instructions: AgentTools.fullInstructions(provider: .geminiLive),
                                tools: AgentTools.all, voice: nil, speak: false))
        let start = Date()
        while !done && Date().timeIntervalSince(start) < 25 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if Date().timeIntervalSince(lastActivity) > 5 && Date().timeIntervalSince(start) > 6 { break }
        }
        p.disconnect()
        return (calls, firstMs, calls.isEmpty ? failed : nil)
    }
}
