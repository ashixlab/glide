import Foundation

/// OpenAI Realtime API over WebSocket (speech-to-speech + function calling + image input).
/// Handles both GA (`response.output_audio.*`) and beta (`response.audio.*`) event names.
final class OpenAIRealtimeProvider: RealtimeProvider {
    let kind: ProviderKind = .openAIRealtime
    let inputSampleRate: Double = 24_000
    let outputSampleRate: Double = 24_000
    let supportsLiveVideo = false
    var onEvent: ((ProviderEvent) -> Void)?

    private let ws = WebSocketClient()
    private var config: SessionConfig?
    private let q = DispatchQueue(label: "openai.realtime")

    // Function calls emitted by the current response that still need results.
    private var seenCalls = Set<String>()
    private var outstanding = Set<String>()
    private var responseActive = false
    private var pendingImages: [(Data, String?)] = []
    private var userTranscript = ""
    private var assistantTranscript = ""

    func connect(_ config: SessionConfig) {
        self.config = config
        var comps = URLComponents(string: "wss://api.openai.com/v1/realtime")!
        comps.queryItems = [URLQueryItem(name: "model", value: config.model)]
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 15

        ws.onOpen = { [weak self] in self?.sendSessionUpdate() }
        ws.onMessage = { [weak self] d in self?.q.async { self?.handle(d) } }
        ws.onClose = { [weak self] why in self?.emit(.disconnected(why)) }
        ws.connect(req)
    }

    func disconnect() { ws.close() }

    private func sendSessionUpdate() {
        guard let c = config else { return }
        let tools: [[String: Any]] = c.tools.map {
            ["type": "function", "name": $0.name, "description": $0.description, "parameters": $0.parameters]
        }
        var output: [String: Any] = ["format": ["type": "audio/pcm", "rate": 24000]]
        if let v = c.voice, !v.isEmpty { output["voice"] = v }
        let session: [String: Any] = [
            "type": "realtime",
            "instructions": c.instructions,
            "output_modalities": [c.speak ? "audio" : "text"],
            "audio": [
                "input": [
                    "format": ["type": "audio/pcm", "rate": 24000],
                    "transcription": ["model": "gpt-4o-mini-transcribe"],
                    "turn_detection": [
                        "type": "server_vad",
                        "threshold": 0.55,
                        "prefix_padding_ms": 250,
                        "silence_duration_ms": 350,
                        "create_response": true,
                        "interrupt_response": true,
                    ],
                ],
                "output": output,
            ],
            "tools": tools,
            "tool_choice": "auto",
        ]
        send(["type": "session.update", "session": session])
    }

    func sendAudio(_ pcm16: Data) {
        guard ws.isOpen else { return }
        send(["type": "input_audio_buffer.append", "audio": pcm16.base64EncodedString()])
    }

    func sendText(_ text: String) {
        q.async {
            self.send(["type": "conversation.item.create",
                       "item": ["type": "message", "role": "user",
                                "content": [["type": "input_text", "text": text]]]])
            self.createResponse()
        }
    }

    func sendImage(jpeg: Data, note: String?) {
        q.async { self.appendImageItem(jpeg, note: note) }
    }

    func addContext(_ text: String) {
        q.async {
            self.send(["type": "conversation.item.create",
                       "item": ["type": "message", "role": "user",
                                "content": [["type": "input_text", "text": text]]]])
        }
    }

    func sendToolResult(_ call: ToolCall, output: String, image: Data?) {
        q.async {
            self.send(["type": "conversation.item.create",
                       "item": ["type": "function_call_output", "call_id": call.id, "output": output]])
            if let image { self.pendingImages.append((image, "Screenshot after `\(call.name)`.")) }
            self.outstanding.remove(call.id)
            self.maybeContinue()
        }
    }

    func cancelResponse() {
        q.async {
            if self.responseActive { self.send(["type": "response.cancel"]) }
            self.outstanding.removeAll()
            self.pendingImages.removeAll()
        }
    }

    // MARK: - Internals (on q)

    private func appendImageItem(_ jpeg: Data, note: String?) {
        var content: [[String: Any]] = []
        if let note { content.append(["type": "input_text", "text": note]) }
        content.append(["type": "input_image", "image_url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"])
        send(["type": "conversation.item.create", "item": ["type": "message", "role": "user", "content": content]])
    }

    /// After every call of a response has a result, let the model continue.
    private func maybeContinue() {
        guard outstanding.isEmpty, !responseActive else { return }
        guard !seenCalls.isEmpty else { return }
        for (img, note) in pendingImages { appendImageItem(img, note: note) }
        pendingImages.removeAll()
        seenCalls.removeAll()
        createResponse()
    }

    private func createResponse() {
        send(["type": "response.create"])
    }

    private func handle(_ data: Data) {
        guard let m = JSON.decode(data), let type = m["type"] as? String else { return }
        switch type {
        case "session.created":
            break
        case "session.updated":
            emit(.connected)
        case "error":
            let msg = (m["error"] as? [String: Any])?["message"] as? String ?? "Unknown error"
            // Cancelling with no active response is harmless.
            if !msg.contains("no active response") { emit(.error(msg)) }
        case "input_audio_buffer.speech_started":
            emit(.userSpeechStarted)
        case "input_audio_buffer.speech_stopped":
            emit(.userSpeechStopped)
        case "conversation.item.input_audio_transcription.delta":
            userTranscript += m["delta"] as? String ?? ""
            emit(.userTranscript(userTranscript, final: false))
        case "conversation.item.input_audio_transcription.completed":
            let t = m["transcript"] as? String ?? userTranscript
            userTranscript = ""
            emit(.userTranscript(t.trimmingCharacters(in: .whitespacesAndNewlines), final: true))
        case "response.created":
            responseActive = true
            assistantTranscript = ""
        case "response.output_audio.delta", "response.audio.delta":
            if let b = m["delta"] as? String, let d = Data(base64Encoded: b) { emit(.assistantAudio(d)) }
        case "response.output_audio_transcript.delta", "response.audio_transcript.delta",
             "response.output_text.delta", "response.text.delta":
            assistantTranscript += m["delta"] as? String ?? ""
            emit(.assistantTranscript(assistantTranscript, final: false))
        case "response.output_audio_transcript.done", "response.audio_transcript.done",
             "response.output_text.done", "response.text.done":
            if !assistantTranscript.isEmpty { emit(.assistantTranscript(assistantTranscript, final: true)) }
            assistantTranscript = ""
        case "response.output_item.done":
            if let item = m["item"] as? [String: Any], item["type"] as? String == "function_call" {
                dispatchCall(id: item["call_id"] as? String, name: item["name"] as? String,
                             args: item["arguments"] as? String)
            }
        case "response.function_call_arguments.done":
            dispatchCall(id: m["call_id"] as? String, name: m["name"] as? String, args: m["arguments"] as? String)
        case "response.done":
            responseActive = false
            if let r = m["response"] as? [String: Any], let status = r["status"] as? String,
               status == "failed", let details = r["status_details"] as? [String: Any] {
                let err = (details["error"] as? [String: Any])?["message"] as? String
                emit(.error(err ?? "Response failed"))
            }
            if seenCalls.isEmpty { emit(.turnDone) } else { maybeContinue() }
        default:
            break
        }
    }

    private func dispatchCall(id: String?, name: String?, args: String?) {
        guard let id, let name, !seenCalls.contains(id) else { return }
        seenCalls.insert(id)
        outstanding.insert(id)
        let parsed = JSON.decode(args ?? "{}") ?? [:]
        emit(.toolCall(ToolCall(id: id, name: name, arguments: parsed)))
    }

    private func send(_ obj: [String: Any]) {
        guard let s = JSON.encode(obj) else { return }
        ws.send(s)
    }

    private func emit(_ e: ProviderEvent) {
        DispatchQueue.main.async { self.onEvent?(e) }
    }
}
