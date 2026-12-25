import Foundation

enum ModelMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case local
    case online

    var id: String { rawValue }
    var title: String { self == .local ? "本地" : "在线" }
}

/// API wire format types (no vendor presets!).
enum APIFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case openaiChat = "openai-chat"
    case openaiAudio = "openai-audio"
    case anthropic = "anthropic"
    case gemini = "gemini"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openaiChat: return "OpenAI 兼容 (Chat Completions)"
        case .openaiAudio: return "OpenAI Audio (Transcriptions)"
        case .anthropic: return "Anthropic / A社 (Messages)"
        case .gemini: return "Gemini (generateContent)"
        }
    }

    static let asrFormats: [APIFormat] = [.openaiChat, .openaiAudio, .anthropic, .gemini]
    static let polishFormats: [APIFormat] = [.openaiChat, .anthropic, .gemini]
}

struct AppSettings: Equatable, Sendable {
    // Keychain accounts (no vendor-specific keys)
    static let asrKeyAccount = "asr-online"
    static let polishKeyAccount = "polish-online"

    // ASR
    var asrMode: ModelMode = .online
    var asrLocalModelID: String = ModelCatalog.asrModels[0].id
    var asrAPIFormat: APIFormat = .openaiChat
    var asrEndpoint: String = ""
    var asrModel: String = ""
    var asrExtraParams: String = ""

    // Polish
    var polishEnabled: Bool = true
    var polishMode: ModelMode = .online
    var polishLocalModelID: String = ModelCatalog.polishModels[0].id
    var polishAPIFormat: APIFormat = .openaiChat
    var polishEndpoint: String = ""
    var polishModel: String = ""
    var polishExtraParams: String = ""
    var polishLevel: SayItRules.PolishLevel = .medium
    var polishTemplate: SayItRules.PolishTemplate = .contextAwarePolish

    var asrLocalPack: ModelPackSpec? { ModelCatalog.pack(id: asrLocalModelID) }
    var polishLocalPack: ModelPackSpec? { ModelCatalog.pack(id: polishLocalModelID) }

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        var s = Self()
        if let raw = defaults.string(forKey: "asrMode"), let mode = ModelMode(rawValue: raw) { s.asrMode = mode }
        if let id = defaults.string(forKey: "asrLocalModelID"), ModelCatalog.asrModels.contains(where: { $0.id == id }) {
            s.asrLocalModelID = id
        }
        if let raw = defaults.string(forKey: "asrAPIFormat"), let fmt = APIFormat(rawValue: raw), APIFormat.asrFormats.contains(fmt) {
            s.asrAPIFormat = fmt
        }
        s.asrEndpoint = defaults.string(forKey: "asrEndpoint") ?? defaults.string(forKey: "onlineASREndpoint") ?? ""
        s.asrModel = defaults.string(forKey: "asrModel") ?? defaults.string(forKey: "onlineASRModel") ?? ""
        s.asrExtraParams = defaults.string(forKey: "asrExtraParams") ?? ""

        if defaults.object(forKey: "polishEnabled") != nil {
            s.polishEnabled = defaults.bool(forKey: "polishEnabled")
        }
        if let raw = defaults.string(forKey: "polishMode"), let mode = ModelMode(rawValue: raw) { s.polishMode = mode }
        if let id = defaults.string(forKey: "polishLocalModelID"), ModelCatalog.polishModels.contains(where: { $0.id == id }) {
            s.polishLocalModelID = id
        }
        if let raw = defaults.string(forKey: "polishAPIFormat"), let fmt = APIFormat(rawValue: raw), APIFormat.polishFormats.contains(fmt) {
            s.polishAPIFormat = fmt
        }
        s.polishEndpoint = defaults.string(forKey: "polishEndpoint") ?? ""
        s.polishModel = defaults.string(forKey: "polishModel") ?? ""
        s.polishExtraParams = defaults.string(forKey: "polishExtraParams") ?? ""
        if let raw = defaults.string(forKey: "polishLevel"), let lvl = SayItRules.PolishLevel(rawValue: raw) {
            s.polishLevel = lvl
        }
        if let raw = defaults.string(forKey: "polishTemplate"), let tpl = SayItRules.PolishTemplate(rawValue: raw) {
            s.polishTemplate = tpl
        }
        return s
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(asrMode.rawValue, forKey: "asrMode")
        defaults.set(asrLocalModelID, forKey: "asrLocalModelID")
        defaults.set(asrAPIFormat.rawValue, forKey: "asrAPIFormat")
        defaults.set(asrEndpoint, forKey: "asrEndpoint")
        defaults.set(asrModel, forKey: "asrModel")
        defaults.set(asrExtraParams, forKey: "asrExtraParams")

        defaults.set(polishEnabled, forKey: "polishEnabled")
        defaults.set(polishMode.rawValue, forKey: "polishMode")
        defaults.set(polishLocalModelID, forKey: "polishLocalModelID")
        defaults.set(polishAPIFormat.rawValue, forKey: "polishAPIFormat")
        defaults.set(polishEndpoint, forKey: "polishEndpoint")
        defaults.set(polishModel, forKey: "polishModel")
        defaults.set(polishExtraParams, forKey: "polishExtraParams")
        defaults.set(polishLevel.rawValue, forKey: "polishLevel")
        defaults.set(polishTemplate.rawValue, forKey: "polishTemplate")

        NotificationCenter.default.post(name: .onlineSettingsChanged, object: nil)
    }

    func validatedASRURL() throws -> URL {
        try Self.validatedURL(asrEndpoint, model: asrModel, label: "ASR")
    }

    func validatedPolishURL() throws -> URL {
        try Self.validatedURL(polishEndpoint, model: polishModel, label: "润色")
    }

    static func parseExtraParams(_ raw: String, label: String) throws -> [String: Any] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [:] }
        guard let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure("\(label) 其他参数必须是有效的 JSON 对象，例如 {\"temperature\": 0.2}。")
        }
        return obj
    }

    private static func validatedURL(_ endpoint: String, model: String, label: String) throws -> URL {
        let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: endpoint),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil,
              !model.isEmpty else {
            throw Failure("请填写有效的 \(label) 接口地址和模型名称。")
        }
        let isLocalHTTP = scheme == "http" && (host == "localhost" || host == "127.0.0.1" || host == "::1")
        guard scheme == "https" || isLocalHTTP else {
            throw Failure("\(label) 接口地址仅支持 HTTPS（或本地 localhost/127.0.0.1 HTTP）。")
        }
        return url
    }
}

extension Notification.Name {
    static let onlineSettingsChanged = Notification.Name("onlineSettingsChanged")
}
