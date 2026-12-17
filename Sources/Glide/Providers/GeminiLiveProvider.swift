import Foundation

/// Gemini Live API (BidiGenerateContent) over WebSocket.
/// Natively accepts a continuous stream of audio + video frames.
final class GeminiLiveProvider: RealtimeProvider {
    let kind: ProviderKind = .geminiLive
    let inputSampleRate: Double = 16_000
    let outputSampleRate: Double = 24_000
    let supportsLiveVideo = true
    var onEvent: ((ProviderEvent) -> Void)?

    private let ws = WebSocketClient()
    private var config: SessionConfig?
    private var ready = false
    private var dropAudioUntilTurnEnd = false
    private var userTranscript = ""
    private var assistantTranscript = ""
    private let q = DispatchQueue(label: "gemini.live")

    func connect(_ config: SessionConfig) {
        self.config = config
        var comps = URLComponents(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
        comps.queryItems = [URLQueryItem(name: "key", value: config.apiKey)]
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = 15
        ws.onOpen = { [weak self] in self?.sendSetup() }
        ws.onMessage = { [weak self] d in self?.q.async { self?.handle(d) } }
        ws.onClose = { [weak self] why in
            self?.ready = false
            self?.emit(.disconnected(why))
        }
        ws.connect(req)
    }

    func disconnect() {
        ready = false
        ws.close()
    }

    private func sendSetup() {
        guard let c = config else { return }
        let model = c.model.hasPrefix("models/") ? c.model : "models/\(c.model)"
        var gen: [String: Any] = ["responseModalities": ["AUDIO"]]
        if let v = c.voice, !v.isEmpty {
            gen["speechConfig"] = ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": v]]]
        }
        let decls: [[String: Any]] = c.tools.map {
            ["name": $0.name, "description": $0.description, "parameters": Self.geminiSchema($0.parameters)]
        }
        var setup: [String: Any] = [
            "model": model,
            "generationConfig": gen,
            "systemInstruction": ["parts": [["text": c.instructions]]],
            "tools": [["functionDeclarations": decls]],
            "inputAudioTranscription": [String: Any](),
            "outputAudioTranscription": [String: Any](),
            "contextWindowCompression": ["slidingWindow": [String: Any]()],
            "realtimeInputConfig": [
                "automaticActivityDetection": [
                    "silenceDurationMs": 550,
                    "prefixPaddingMs": 200,
                    // Background audio (videos, other people) shouldn't count as the user starting to speak.
                    "startOfSpeechSensitivity": "START_SENSITIVITY_LOW",
                ],
            ],
        ]
        // Lets the model stay silent on speech that isn't meant for it (background talk, TV, other people).
        if ProcessInfo.processInfo.environment["GLIDE_NO_PROACTIVE"] == nil {
            setup["proactivity"] = ["proactiveAudio": true]
        }
        send(["setup": setup])
    }

    func sendAudio(_ pcm16: Data) {
        guard ready else { return }
        send(["realtimeInput": ["audio": ["mimeType": "audio/pcm;rate=16000", "data": pcm16.base64EncodedString()]]])
    }

    func sendText(_ text: String) {
        guard ready else { return }
        dropAudioUntilTurnEnd = false
        send(["clientContent": ["turns": [["role": "user", "parts": [["text": text]]]], "turnComplete": true]])
    }

    func sendImage(jpeg: Data, note: String?) {
        guard ready else { return }
        send(["realtimeInput": ["video": ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]]])
    }

    func addContext(_ text: String) {
        // Gemini sees the live screen stream; the element list arrives through `look`/`act` results.
    }

    func sendToolResult(_ call: ToolCall, output: String, image: Data?) {
        guard ready else { return }
        send(["toolResponse": ["functionResponses": [
            ["id": call.id, "name": call.name, "response": ["result": output]],
        ]]])
        if let image { sendImage(jpeg: image, note: nil) }
    }

    func cancelResponse() {
        // The Live API has no explicit cancel; drop the rest of this turn's audio.
        dropAudioUntilTurnEnd = true
    }

    private func handle(_ data: Data) {
        guard let m = JSON.decode(data) else { return }

        if m["setupComplete"] != nil {
            ready = true
            emit(.connected)
            return
        }
        if let err = m["error"] as? [String: Any] {
            emit(.error(err["message"] as? String ?? "Gemini error"))
            return
        }
        if let tc = m["toolCall"] as? [String: Any], let calls = tc["functionCalls"] as? [[String: Any]] {
            for c in calls {
                let id = c["id"] as? String ?? UUID().uuidString
                let name = c["name"] as? String ?? ""
                emit(.toolCall(ToolCall(id: id, name: name, arguments: c["args"] as? [String: Any] ?? [:])))
            }
            return
        }
        if m["goAway"] != nil {
            emit(.error("Gemini session is ending soon (server goAway). Restart the session to continue."))
        }
        guard let sc = m["serverContent"] as? [String: Any] else { return }

        if let it = sc["inputTranscription"] as? [String: Any], let t = it["text"] as? String, !t.isEmpty {
            if userTranscript.isEmpty { emit(.userSpeechStarted) }
            userTranscript += t
            emit(.userTranscript(userTranscript, final: false))
        }
        if sc["interrupted"] as? Bool == true {
            emit(.userSpeechStarted)
        }
        if let ot = sc["outputTranscription"] as? [String: Any], let t = ot["text"] as? String {
            if !userTranscript.isEmpty {
                emit(.userTranscript(userTranscript.trimmingCharacters(in: .whitespaces), final: true))
                userTranscript = ""
            }
            assistantTranscript += t
            emit(.assistantTranscript(assistantTranscript, final: false))
        }
        if let turn = sc["modelTurn"] as? [String: Any], let parts = turn["parts"] as? [[String: Any]] {
            for p in parts {
                if let inline = p["inlineData"] as? [String: Any], let b64 = inline["data"] as? String,
                   !dropAudioUntilTurnEnd, let d = Data(base64Encoded: b64) {
                    emit(.assistantAudio(d))
                }
                if let text = p["text"] as? String, p["thought"] as? Bool != true {
                    assistantTranscript += text
                    emit(.assistantTranscript(assistantTranscript, final: false))
                }
            }
        }
        if sc["turnComplete"] as? Bool == true {
            if !userTranscript.isEmpty {
                emit(.userTranscript(userTranscript.trimmingCharacters(in: .whitespaces), final: true))
                userTranscript = ""
            }
            if !assistantTranscript.isEmpty { emit(.assistantTranscript(assistantTranscript, final: true)) }
            assistantTranscript = ""
            dropAudioUntilTurnEnd = false
            emit(.turnDone)
        }
    }

    /// Gemini's function schemas use upper-case OpenAPI type names.
    static func geminiSchema(_ s: Any) -> Any {
        if var d = s as? [String: Any] {
            for (k, v) in d {
                if k == "type", let t = v as? String { d[k] = t.uppercased() }
                else { d[k] = geminiSchema(v) }
            }
            return d
        }
        if let a = s as? [Any] { return a.map(geminiSchema) }
        return s
    }

    private func send(_ obj: [String: Any]) {
        guard let s = JSON.encode(obj) else { return }
        ws.send(s)
    }

    private func emit(_ e: ProviderEvent) {
        DispatchQueue.main.async { self.onEvent?(e) }
    }
}
