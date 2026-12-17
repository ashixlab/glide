import Foundation

/// "Plan once, act fast": a stronger model looks at the screen and writes a short step-by-step plan
/// with a check after each step. The fast realtime model then carries it out with verified actions.
/// Used for multi-step tasks, unfamiliar apps, and after repeated failures.
enum Planner {
    static let defaultModels = ["gemini-pro-latest", "gemini-3.5-flash-lite", "gemini-flash-latest"]
    /// Models Google said are retired for this key ("no longer available"): skipped from then on.
    private static var retired = Set<String>()

    static let system = """
    You plan computer tasks on a Mac for a fast executor agent. You get the user's goal, what is on screen \
    (windows, an element list with refs, app profile, menus) and a screenshot with numbered text marks.
    Write a SHORT plan: 2–8 numbered steps. Each step = one line: the action(s) in the executor's vocabulary, then \
    "check:" what should be visible afterwards. Executor actions: open_app, open_url (in_window), window (window_id, \
    position, new_window), menu "Menu > Item", key "cmd+…", type (ref/text/submit), click (ref | mark mN | cell C4), \
    drag (cell/to_cell), scroll, system (volume_set, play_pause, next_desktop…), write_file/open_file/create_folder/ \
    delete_file, help (search the app's Help). Prefer menu commands and refs over coordinates; ALWAYS use write_file for \
    file content (never echo/cat code into a terminal); use the terminal only to run commands. Never include anything the user didn't ask for. If a step is risky (delete/send/pay), say so. \
    If the goal is impossible or unclear, say what to ask the user. No preamble.
    Write steps exactly like: `click ref e12` · `drag from (500,400) to (620,520)` · `drag cell C4 to_cell E6` · \
    `key cmd+s` · `menu "File > Export…"` · `type ref e5 "hello" submit`. Drags that draw shapes must be at least 60 px. \
    In drawing apps (Excalidraw, Figma, Canva…) the tool usually resets after each shape: select the tool again before \
    every shape, or use its keyboard shortcut.
    """

    /// Returns the plan text, or an error string starting with "error:". Blocking; call off the main thread.
    static func plan(goal: String, context: String, screenshot: Data?, apiKey: String, models: [String] = defaultModels) -> String {
        var parts: [[String: Any]] = [["text": "Goal: \(goal)\n\n\(context.prefix(24_000))"]]
        if let screenshot { parts.append(["inline_data": ["mime_type": "image/jpeg", "data": screenshot.base64EncodedString()]]) }
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": system]]],
            "contents": [["role": "user", "parts": parts]],
            "generationConfig": ["temperature": 0.2, "maxOutputTokens": 1500],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return "error: could not encode request" }
        var lastError = "error: no planner model available"
        let deadline = Date().addingTimeInterval(25)
        var attempt = 0
        // Google's endpoint sometimes answers with empty 404s / 503s under load: retry across models within the budget.
        while Date() < deadline {
            let usable = models.filter { !retired.contains($0) }
            guard !usable.isEmpty else { break }
            let model = usable[attempt % usable.count]
            attempt += 1
            let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent")!
            var req = URLRequest(url: url, timeoutInterval: min(15, max(3, deadline.timeIntervalSinceNow)))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            req.httpBody = data
            let sem = DispatchSemaphore(value: 0)
            var out: (Data?, Int) = (nil, 0)
            URLSession.shared.dataTask(with: req) { d, r, _ in
                out = (d, (r as? HTTPURLResponse)?.statusCode ?? 0); sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 16)
            if let d = out.0, let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                if let err = json["error"] as? [String: Any] {
                    let msg = err["message"] as? String ?? "failed"
                    if msg.contains("no longer available") || msg.contains("not found for API version") { retired.insert(model) }
                    lastError = "error: planner \(model): \(msg.prefix(160))"
                } else {
                    let parts = ((json["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]]
                    let plan = parts?.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !plan.isEmpty { return "Plan from \(model):\n" + plan }
                    lastError = "error: planner \(model) returned nothing"
                }
            } else {
                lastError = "error: planner \(model) unavailable (HTTP \(out.1))"
            }
            usleep(useconds_t(min(1.5, max(0, deadline.timeIntervalSinceNow)) * 1_000_000))
        }
        return lastError
    }
}
