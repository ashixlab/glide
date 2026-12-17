import Foundation
import Security

/// Which realtime backend drives the agent.
enum ProviderKind: String, CaseIterable, Identifiable, Codable {
    case openAIRealtime = "openai"
    case geminiLive = "gemini"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openAIRealtime: return "OpenAI Realtime API"
        case .geminiLive: return "Gemini Live API"
        }
    }

    var defaultModel: String {
        switch self {
        case .openAIRealtime: return "gpt-realtime"
        case .geminiLive: return "gemini-4-live"
        }
    }

    var suggestedModels: [String] {
        switch self {
        case .openAIRealtime: return ["gpt-realtime", "gpt-realtime-mini"]
        case .geminiLive: return [
            "gemini-4-live",
            "gemini-3.1-flash-live-preview",
            "gemini-3.8-live",
            "gemini-2.5-flash-native-audio-latest",
        ]
        }
    }

    var shortName: String { self == .openAIRealtime ? "OpenAI" : "Gemini" }
    /// Where people get a key.
    var keyURL: URL {
        URL(string: self == .openAIRealtime ? "https://platform.openai.com/api-keys" : "https://aistudio.google.com/apikey")!
    }
    var keyHint: String { self == .openAIRealtime ? "sk-…" : "AIza… or AQ.…" }

    var keychainAccount: String { "api-key-\(rawValue)" }
    var envVar: String {
        switch self {
        case .openAIRealtime: return "OPENAI_API_KEY"
        case .geminiLive: return "GEMINI_API_KEY"
        }
    }
}

/// How fast actions are physically performed.
enum ActionSpeed: String, CaseIterable, Identifiable, Codable {
    case deliberate, balanced, fastest
    var id: String { rawValue }
    var displayName: String { rawValue.capitalized }
    /// Delay between consecutive actions inside one batch.
    var interActionDelay: TimeInterval {
        switch self {
        case .deliberate: return 0.25
        case .balanced: return 0.06
        case .fastest: return 0.0
        }
    }
    /// Whether the cursor glides visibly to the target.
    var animateCursor: Bool { self == .deliberate }
}

/// Persisted user settings (UserDefaults) + API keys (Keychain).
final class SettingsStore: ObservableObject {
    private let defaults = UserDefaults.standard

    @Published var provider: ProviderKind { didSet { defaults.set(provider.rawValue, forKey: "provider") } }
    @Published var openAIModel: String { didSet { defaults.set(openAIModel, forKey: "openAIModel") } }
    @Published var geminiModel: String { didSet { defaults.set(geminiModel, forKey: "geminiModel") } }
    @Published var voice: String { didSet { defaults.set(voice, forKey: "voice") } }
    /// Off by default: the agent acts silently (replies still appear as text in the panel).
    @Published var speakReplies: Bool { didSet { defaults.set(speakReplies, forKey: "speakRepliesV2") } }
    @Published var actionSpeed: ActionSpeed { didSet { defaults.set(actionSpeed.rawValue, forKey: "actionSpeed") } }
    @Published var streamScreen: Bool { didSet { defaults.set(streamScreen, forKey: "streamScreen") } }
    @Published var streamFPS: Double { didSet { defaults.set(streamFPS, forKey: "streamFPS") } }
    /// Off by default: the panel shows only answers you asked for, errors and approvals. Everything goes to the session log.
    /// Model for the planner (empty = gemini-pro-latest, falling back to fast flash models when limited).
    @Published var plannerModel: String { didSet { defaults.set(plannerModel, forKey: "plannerModel") } }
    /// The glowing agent cursor that glides to each target before acting.
    @Published var showAgentCursor: Bool { didSet { defaults.set(showAgentCursor, forKey: "showAgentCursor") } }
    @Published var showActivity: Bool { didSet { defaults.set(showActivity, forKey: "showActivity") } }
    @Published var confirmRiskyActions: Bool { didSet { defaults.set(confirmRiskyActions, forKey: "confirmRisky") } }

    init() {
        provider = ProviderKind(rawValue: defaults.string(forKey: "provider") ?? "") ?? .openAIRealtime
        openAIModel = defaults.string(forKey: "openAIModel") ?? ProviderKind.openAIRealtime.defaultModel
        let savedGemini = defaults.string(forKey: "geminiModel") ?? ProviderKind.geminiLive.defaultModel
        geminiModel = Self.retiredModels.contains(savedGemini) ? ProviderKind.geminiLive.defaultModel : savedGemini
        voice = defaults.string(forKey: "voice") ?? ""
        speakReplies = defaults.object(forKey: "speakRepliesV2") as? Bool ?? false
        actionSpeed = ActionSpeed(rawValue: defaults.string(forKey: "actionSpeed") ?? "") ?? .balanced
        streamScreen = defaults.object(forKey: "streamScreen") as? Bool ?? true
        streamFPS = defaults.object(forKey: "streamFPS") as? Double ?? 1.0
        confirmRiskyActions = defaults.object(forKey: "confirmRisky") as? Bool ?? true
        showActivity = defaults.object(forKey: "showActivity") as? Bool ?? false
        plannerModel = defaults.string(forKey: "plannerModel") ?? ""
        showAgentCursor = defaults.object(forKey: "showAgentCursor") as? Bool ?? true
    }

    /// Model names Google has turned off ("Requested entity was not found"); fall back to the default.
    static let retiredModels: Set<String> = [
        "gemini-2.5-flash-native-audio-preview-09-2025",
        "gemini-live-2.5-flash-preview",
        "gemini-2.0-flash-live-001",
    ]

    func model(for kind: ProviderKind) -> String {
        let m = (kind == .openAIRealtime ? openAIModel : geminiModel).trimmingCharacters(in: .whitespaces)
        return m.isEmpty || Self.retiredModels.contains(m) ? kind.defaultModel : m
    }

    /// UI previews/snapshots: never touch the Keychain (a rebuilt binary would trigger a macOS prompt).
    /// Pretend a key ending in "1234" is saved for Gemini.
    static var previewMode = false

    /// Keychain first, then environment variable.
    func apiKey(for kind: ProviderKind) -> String? {
        if Self.previewMode { return kind == .geminiLive ? "preview-key-1234" : nil }
        if let k = Keychain.read(account: kind.keychainAccount), !k.isEmpty { return k }
        if let e = ProcessInfo.processInfo.environment[kind.envVar], !e.isEmpty { return e }
        return nil
    }

    func setAPIKey(_ key: String, for kind: ProviderKind) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { Keychain.delete(account: kind.keychainAccount) }
        else { Keychain.save(trimmed, account: kind.keychainAccount) }
        objectWillChange.send()
    }

    func hasKey(for kind: ProviderKind) -> Bool { apiKey(for: kind) != nil }

    enum KeySource: Equatable { case keychain(last4: String), environment, none }

    /// Where the key in use comes from, for display (only the last 4 characters are ever shown).
    func keySource(for kind: ProviderKind) -> KeySource {
        if Self.previewMode { return kind == .geminiLive ? .keychain(last4: "1234") : .none }
        if let k = Keychain.read(account: kind.keychainAccount), !k.isEmpty { return .keychain(last4: String(k.suffix(4))) }
        if let e = ProcessInfo.processInfo.environment[kind.envVar], !e.isEmpty { return .environment }
        return .none
    }

    /// Checks a key with a cheap, read-only request (lists models). Never logs the key.
    static func testKey(_ key: String, kind: ProviderKind) async -> (ok: Bool, message: String) {
        var req: URLRequest
        switch kind {
        case .geminiLive:
            req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=200")!)
            req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        case .openAIRealtime:
            req = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.timeoutInterval = 12
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200:
                let body = String(decoding: data, as: UTF8.self)
                let want = kind == .geminiLive ? "live" : "realtime"
                return body.localizedCaseInsensitiveContains(want)
                    ? (true, "Key works")
                    : (true, "Key works, but no \(want) model is listed for it")
            case 400, 401, 403: return (false, "Key was rejected (\(code)). Check it was copied in full.")
            case 429: return (false, "Key works but is over its quota right now (429).")
            default: return (false, "Unexpected reply (\(code)). Try again.")
            }
        } catch {
            return (false, "Couldn't reach \(kind.shortName): \(error.localizedDescription)")
        }
    }
}

enum Keychain {
    static let service = "com.ashixlab.glide"

    static func save(_ value: String, account: String) {
        delete(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
