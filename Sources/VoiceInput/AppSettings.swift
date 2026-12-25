import Foundation

enum RecognitionMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case online
    case local

    var id: String { rawValue }
    var title: String { self == .local ? "本地" : "在线" }
}

enum PolishAPIFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case openaiChat = "openai-chat"
    case anthropic
    case gemini

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openaiChat: return "OpenAI 兼容（Chat Completions）"
        case .anthropic: return "Anthropic（Messages）"
        case .gemini: return "Gemini（generateContent）"
        }
    }
}

struct ASRProvider: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let title: String
    let endpoint: String
    let model: String

    var keyAccount: String { "asr-" + id }

    static let mimo = Self(
        id: "mimo",
        title: "MiMo ASR",
        endpoint: "https://api.xiaomimimo.com/v1/chat/completions",
        model: "mimo-v2.5-asr"
    )
    static let qwen = Self(
        id: "qwen",
        title: "Qwen ASR",
        endpoint: "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions",
        model: "qwen3-asr-flash"
    )

    static let presets = [mimo, qwen]
}

enum PolishDefaults {
    static let endpoint = "https://api.xiaomimimo.com/v1/chat/completions"
    static let model = "mimo-v2.6-flash"
    static let extraParams = #"{"temperature":0.2,"max_completion_tokens":4096,"thinking":{"type":"disabled"}}"#

    static let anthropicEndpoint = "https://api.xiaomimimo.com/anthropic/v1/messages"
    static let anthropicExtraParams = #"{"temperature":0.2,"max_tokens":4096,"thinking":{"type":"disabled"}}"#

    static let geminiEndpoint = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent"
    static let geminiModel = "gemini-2.5-flash"
    static let geminiExtraParams = #"{"generationConfig":{"temperature":0.2,"maxOutputTokens":4096}}"#
}

/// All persisted choices for speech recognition and the optional online polisher.
struct AppSettings: Equatable, Sendable {
    static let polishKeyAccount = "polish-online"

    // ASR
    var recognitionMode: RecognitionMode = .online
    var localModel: LocalModel = .qwen
    var asrProviderID = ASRProvider.mimo.id
    var asrEndpoint = ASRProvider.mimo.endpoint
    var asrModel = ASRProvider.mimo.model

    // Online polishing only
    var polishEnabled = false
    var polishAPIFormat: PolishAPIFormat = .openaiChat
    var polishEndpoint = PolishDefaults.endpoint
    var polishModel = PolishDefaults.model
    var polishExtraParams = PolishDefaults.extraParams

    var asrProvider: ASRProvider {
        ASRProvider.presets.first(where: { $0.id == asrProviderID }) ?? .mimo
    }
    var asrKeyAccount: String { asrProvider.keyAccount }

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        var settings = Self()
        if let raw = defaults.string(forKey: "asrModeV2"), let mode = RecognitionMode(rawValue: raw) {
            settings.recognitionMode = mode
        }
        if let raw = defaults.string(forKey: "localModel"), let model = LocalModel(rawValue: raw) {
            settings.localModel = model
        }
        if let raw = defaults.string(forKey: "onlineASRProvider"), ASRProvider.presets.contains(where: { $0.id == raw }) {
            settings.asrProviderID = raw
        }
        settings.asrEndpoint = defaults.string(forKey: "onlineASREndpoint") ?? Self().asrEndpoint
        settings.asrModel = defaults.string(forKey: "onlineASRModel") ?? Self().asrModel

        if defaults.object(forKey: "onlinePolishEnabled") != nil {
            settings.polishEnabled = defaults.bool(forKey: "onlinePolishEnabled")
        }
        if let raw = defaults.string(forKey: "onlinePolishAPIFormat"),
           let format = PolishAPIFormat(rawValue: raw) {
            settings.polishAPIFormat = format
        }
        settings.polishEndpoint = defaults.string(forKey: "onlinePolishEndpoint") ?? Self().polishEndpoint
        settings.polishModel = defaults.string(forKey: "onlinePolishModel") ?? Self().polishModel
        settings.polishExtraParams = defaults.string(forKey: "onlinePolishExtraParams") ?? Self().polishExtraParams
        return settings
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(recognitionMode.rawValue, forKey: "asrModeV2")
        defaults.set(localModel.rawValue, forKey: "localModel")
        defaults.set(asrProviderID, forKey: "onlineASRProvider")
        defaults.set(asrEndpoint, forKey: "onlineASREndpoint")
        defaults.set(asrModel, forKey: "onlineASRModel")

        defaults.set(polishEnabled, forKey: "onlinePolishEnabled")
        defaults.set(polishAPIFormat.rawValue, forKey: "onlinePolishAPIFormat")
        defaults.set(polishEndpoint, forKey: "onlinePolishEndpoint")
        defaults.set(polishModel, forKey: "onlinePolishModel")
        defaults.set(polishExtraParams, forKey: "onlinePolishExtraParams")
        NotificationCenter.default.post(name: .onlineSettingsChanged, object: nil)
    }

    mutating func selectASR(_ provider: ASRProvider) {
        asrProviderID = provider.id
        asrEndpoint = provider.endpoint
        asrModel = provider.model
    }

    /// Selecting an API standard fills the matching wire-format defaults.
    /// OpenAI-compatible is the default and uses Xiaomi MiMo v2.6 Flash.
    mutating func selectPolishAPIFormat(_ format: PolishAPIFormat) {
        polishAPIFormat = format
        switch format {
        case .openaiChat:
            polishEndpoint = PolishDefaults.endpoint
            polishModel = PolishDefaults.model
            polishExtraParams = PolishDefaults.extraParams
        case .anthropic:
            polishEndpoint = PolishDefaults.anthropicEndpoint
            polishModel = PolishDefaults.model
            polishExtraParams = PolishDefaults.anthropicExtraParams
        case .gemini:
            polishEndpoint = PolishDefaults.geminiEndpoint
            polishModel = PolishDefaults.geminiModel
            polishExtraParams = PolishDefaults.geminiExtraParams
        }
    }

    func validatedASRURL() throws -> URL {
        try Self.validatedURL(asrEndpoint, model: asrModel, label: "ASR")
    }

    func validatedPolishURL() throws -> URL {
        try Self.validatedURL(polishEndpoint, model: polishModel, label: "润色")
    }

    func validatedPolishExtraParams() throws -> [String: Any] {
        let raw = polishExtraParams.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [:] }
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("润色其他参数必须是有效的 JSON 对象，例如 {\"temperature\": 0.2}。")
        }
        return object
    }

    private static func validatedURL(_ endpoint: String, model: String, label: String) throws -> URL {
        let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: endpoint), url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil, url.query == nil, !model.isEmpty else {
            throw Failure("请填写有效的 \(label) HTTPS 接口地址和模型名称。")
        }
        return url
    }
}

typealias OnlineSettings = AppSettings

extension Notification.Name {
    static let onlineSettingsChanged = Notification.Name("onlineSettingsChanged")
}
