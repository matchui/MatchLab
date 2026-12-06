import Foundation

struct LabConfig: Codable, Equatable {
    var apiKey: String
    var baseUrl: String
    var modelId: String
    var scribeUrl: String
    var scribeToken: String

    static let defaultBaseUrl = "https://api.fireworks.ai/inference/v1"
    static let defaultModelId = "auto"
    static let defaultScribeUrl = "ws://QQSs-Laptop.local:8723/v2/aiservices/scribe/live"

    private static let defaultsKey = "matchlab.config.v2"

    init(
        apiKey: String,
        baseUrl: String = defaultBaseUrl,
        modelId: String = defaultModelId,
        scribeUrl: String = defaultScribeUrl,
        scribeToken: String = ""
    ) {
        self.apiKey = apiKey
        self.baseUrl = baseUrl
        self.modelId = modelId
        self.scribeUrl = scribeUrl
        self.scribeToken = scribeToken
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        baseUrl = try c.decodeIfPresent(String.self, forKey: .baseUrl) ?? Self.defaultBaseUrl
        modelId = try c.decodeIfPresent(String.self, forKey: .modelId) ?? Self.defaultModelId
        scribeUrl = try c.decodeIfPresent(String.self, forKey: .scribeUrl) ?? Self.defaultScribeUrl
        scribeToken = try c.decodeIfPresent(String.self, forKey: .scribeToken) ?? ""
    }

    static func load() -> LabConfig {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let saved = try? JSONDecoder().decode(LabConfig.self, from: data),
           !saved.apiKey.isEmpty {
            return saved
        }
        if let url = Bundle.main.url(forResource: "local-config", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let bundled = try? JSONDecoder().decode(LabConfig.self, from: data) {
            return bundled
        }
        let env = ProcessInfo.processInfo.environment
        return LabConfig(
            apiKey: env["FIREWORKS_API_KEY"] ?? "",
            baseUrl: env["FIREWORKS_BASE_URL"] ?? defaultBaseUrl,
            modelId: env["FIREWORKS_MODEL_ID"] ?? defaultModelId,
            scribeUrl: env["APPY_SCRIBE_URL"] ?? defaultScribeUrl,
            scribeToken: env["APPY_SCRIBE_TOKEN"] ?? ""
        )
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}
