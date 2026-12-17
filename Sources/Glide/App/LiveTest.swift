import AppKit

/// `Glide --live-test gemini|openai`: connects to the real API with the key from
/// GEMINI_API_KEY / OPENAI_API_KEY, sends a typed request with a fake screen, and checks
/// that the model answers with a tool call. Prints timings. Does not touch the UI.
enum LiveTest {
    static func run(_ kindArg: String) -> Int32 {
        let kind: ProviderKind = kindArg.hasPrefix("o") ? .openAIRealtime : .geminiLive
        guard let key = ProcessInfo.processInfo.environment[kind.envVar], !key.isEmpty else {
            print("Set \(kind.envVar) first."); return 2
        }
        let model = ProcessInfo.processInfo.environment["GLIDE_MODEL"] ?? kind.defaultModel
        let p = ProviderFactory.make(kind)
        var t0 = Date(), tSend = Date()
        var gotTool = false, finished = false, failed: String?
        var audioBytes = 0, transcript = ""
        var toolCalls = 0, lastResultAt: Date?
        print("Connecting to \(kind.displayName) model=\(model)…")

        p.onEvent = { e in
            switch e {
            case .connected:
                print(String(format: "connected in %.0f ms", Date().timeIntervalSince(t0) * 1000))
                tSend = Date()
                let request = ProcessInfo.processInfo.environment["GLIDE_LIVE_PROMPT"] ?? "open the Calculator app"
                let screen = Fixtures.screen(ProcessInfo.processInfo.environment["GLIDE_LIVE_SCREEN"] ?? "")
                p.sendText("Current screen:\n\(screen)\n\nUser request: \(request)")
            case .toolCall(let c):
                gotTool = true
                toolCalls += 1
                print(String(format: "TOOL CALL after %.0f ms: %@ %@", Date().timeIntervalSince(tSend) * 1000,
                             c.name, JSON.encode(c.arguments) ?? "{}"))
                tSend = Date()
                let acts = (c.arguments["actions"] as? [[String: Any]]) ?? []
                let lines = acts.enumerated().map { "\($0.offset + 1). done: \($0.element["do"] as? String ?? "?")" }
                p.sendToolResult(c, output: "Results:\n" + lines.joined(separator: "\n") +
                    "\n\nIf the user's request is now complete, say \"Done.\" and end your turn. Never repeat an action that succeeded.",
                    image: nil)
                lastResultAt = Date()
            case .assistantTranscript(let t, _):
                transcript = t
            case .assistantAudio(let d): audioBytes += d.count
            case .turnDone:
                if !transcript.isEmpty { print("assistant said: \(transcript)"); transcript = "" }
                if gotTool {
                    print(String(format: "turn done %.0f ms after tool result", Date().timeIntervalSince(tSend) * 1000))
                }
            case .error(let m): print("ERROR: \(m)"); failed = m
            case .disconnected(let why): print("DISCONNECTED: \(why ?? "")"); failed = failed ?? why ?? "disconnected"
            default: break
            }
        }
        t0 = Date()
        p.connect(SessionConfig(model: model, apiKey: key, instructions: AgentTools.instructions(provider: kind),
                                tools: AgentTools.all, voice: nil, speak: true))
        let deadline = Date().addingTimeInterval(40)
        // Keep listening 4 s after the last tool result, to catch the model repeating itself.
        while !finished && failed == nil && Date() < deadline {
            if let r = lastResultAt, Date().timeIntervalSince(r) > 4 { finished = true; break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        p.disconnect()
        if !transcript.isEmpty && !finished { print("assistant (partial): \(transcript)") }
        print("audio received: \(audioBytes / 1024) KB, tool calls: \(toolCalls)")
        let ok = gotTool && failed == nil
        print(ok ? "LIVE TEST PASSED" : "LIVE TEST FAILED\(finished ? "" : " (no tool call / timeout)")")
        return ok ? 0 : 1
    }
}
