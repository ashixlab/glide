import Foundation

/// A function the model can call.
struct ToolSpec {
    let name: String
    let description: String
    /// JSON-schema object for parameters.
    let parameters: [String: Any]
}

struct ToolCall {
    let id: String
    let name: String
    let arguments: [String: Any]
}

/// Events a provider pushes up to the agent. All are delivered on the main queue.
enum ProviderEvent {
    case connected
    case disconnected(String?)
    case error(String)
    case userSpeechStarted
    case userSpeechStopped
    case userTranscript(String, final: Bool)
    case assistantTranscript(String, final: Bool)
    case assistantAudio(Data)
    case toolCall(ToolCall)
    case turnDone
}

struct SessionConfig {
    var model: String
    var apiKey: String
    var instructions: String
    var tools: [ToolSpec]
    var voice: String?
    var speak: Bool
}

/// Common interface for streaming speech+vision+tool-calling backends.
protocol RealtimeProvider: AnyObject {
    var kind: ProviderKind { get }
    /// PCM16 mono sample rates the provider expects / produces.
    var inputSampleRate: Double { get }
    var outputSampleRate: Double { get }
    /// True if the provider takes continuous video frames natively.
    var supportsLiveVideo: Bool { get }

    var onEvent: ((ProviderEvent) -> Void)? { get set }

    func connect(_ config: SessionConfig)
    func disconnect()
    func sendAudio(_ pcm16: Data)
    func sendText(_ text: String)
    /// Attach a screen image to the conversation (as context for the next turn).
    func sendImage(jpeg: Data, note: String?)
    /// Add silent context (e.g. the current element list) without asking for a reply.
    func addContext(_ text: String)
    /// Return a tool result; `image` is attached right after if provided.
    func sendToolResult(_ call: ToolCall, output: String, image: Data?)
    /// Stop the model's current response (user barge-in / stop).
    func cancelResponse()
}

enum ProviderFactory {
    static func make(_ kind: ProviderKind) -> RealtimeProvider {
        switch kind {
        case .openAIRealtime: return OpenAIRealtimeProvider()
        case .geminiLive: return GeminiLiveProvider()
        }
    }
}

// MARK: - Small JSON helpers shared by providers

enum JSON {
    static func encode(_ obj: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(obj),
              let d = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func decode(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func decode(_ s: String) -> [String: Any]? { decode(Data(s.utf8)) }
}

/// Thin wrapper over URLSessionWebSocketTask with ordered sends and a receive loop.
final class WebSocketClient: NSObject, URLSessionWebSocketDelegate {
    private var task: URLSessionWebSocketTask?
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    var onOpen: (() -> Void)?
    var onMessage: ((Data) -> Void)?
    var onClose: ((String?) -> Void)?
    private(set) var isOpen = false
    private var reportedClose = false

    func connect(_ request: URLRequest) {
        reportedClose = false
        task = session.webSocketTask(with: request)
        task?.maximumMessageSize = 64 * 1024 * 1024
        task?.resume()
        receive()
    }

    func send(_ text: String) {
        task?.send(.string(text)) { [weak self] err in
            if let err { self?.fail(err.localizedDescription) }
        }
    }

    func close() {
        isOpen = false
        reportedClose = true
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }

    private func receive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let msg):
                switch msg {
                case .string(let s): self.onMessage?(Data(s.utf8))
                case .data(let d): self.onMessage?(d)
                @unknown default: break
                }
                self.receive()
            case .failure(let err):
                self.fail(err.localizedDescription)
            }
        }
    }

    /// A receive error usually arrives just before the close frame that carries the real
    /// reason (e.g. quota errors), so give the close frame a moment to win.
    private func fail(_ why: String) {
        guard task != nil else { return }
        isOpen = false
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.reportClose(why) }
    }

    private func reportClose(_ why: String?) {
        guard !reportedClose else { return }
        reportedClose = true
        task = nil
        onClose?(why)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        isOpen = true
        onOpen?()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let why = reason.flatMap { String(data: $0, encoding: .utf8) }
        isOpen = false
        reportClose(why?.isEmpty == false ? "\(why!) (code \(closeCode.rawValue))" : "closed (code \(closeCode.rawValue))")
    }
}
