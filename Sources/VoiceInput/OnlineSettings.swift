import Foundation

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

struct OnlineSettings: Equatable, Sendable {
    var asrProviderID = ASRProvider.mimo.id
    var asrEndpoint = ASRProvider.mimo.endpoint
    var asrModel = ASRProvider.mimo.model

    var asrProvider: ASRProvider {
        ASRProvider.presets.first(where: { $0.id == asrProviderID }) ?? .mimo
    }
    var asrKeyAccount: String { asrProvider.keyAccount }

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        var settings = Self()
        settings.asrProviderID = ASRProvider.presets.contains(where: {
            $0.id == defaults.string(forKey: "onlineASRProvider")
        }) ? defaults.string(forKey: "onlineASRProvider")! : Self().asrProviderID
        settings.asrEndpoint = defaults.string(forKey: "onlineASREndpoint") ?? Self().asrEndpoint
        settings.asrModel = defaults.string(forKey: "onlineASRModel") ?? Self().asrModel
        return settings
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(asrProviderID, forKey: "onlineASRProvider")
        defaults.set(asrEndpoint, forKey: "onlineASREndpoint")
        defaults.set(asrModel, forKey: "onlineASRModel")
        NotificationCenter.default.post(name: .onlineSettingsChanged, object: nil)
    }

    mutating func selectASR(_ provider: ASRProvider) {
        asrProviderID = provider.id
        asrEndpoint = provider.endpoint
        asrModel = provider.model
    }

    func validatedASRURL() throws -> URL {
        try Self.validatedURL(asrEndpoint, model: asrModel)
    }

    private static func validatedURL(_ endpoint: String, model: String) throws -> URL {
        let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: endpoint), url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil, url.query == nil, !model.isEmpty else {
            throw Failure("请填写有效的 HTTPS 接口地址和模型名称。")
        }
        return url
    }
}

extension Notification.Name {
    static let onlineSettingsChanged = Notification.Name("onlineSettingsChanged")
}
