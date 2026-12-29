import Foundation

/// OpenAI 兼容 API 客户端。
/// 默认仅发送文字与必要上下文；当某个配置显式开启「视觉识图（supportsVision）」时，
/// 单次截图翻译会发送带编号标框的截图图片由多模态模型直接识图翻译。
final class APITranslator: Sendable {

    struct Request {
        var system: String
        var user: String
        var temperature: Double
        var maxTokens: Int
    }

    struct VisionRequest {
        var system: String
        var userText: String
        var imageDataURLs: [String]
        var temperature: Double
        var maxTokens: Int
    }

    enum APIError: LocalizedError {
        case invalidURL(String)
        case missingKey
        case http(Int, String)
        case badResponse(String)
        case empty

        var errorDescription: String? {
            switch self {
            case .invalidURL(let u): return "Base URL 无效：\(u)"
            case .missingKey: return "未配置 API Key"
            case .http(let code, let body):
                return "API 返回 HTTP \(code)：\(body.prefix(300))"
            case .badResponse(let s): return "API 响应格式异常：\(s.prefix(300))"
            case .empty: return "API 返回了空内容"
            }
        }
    }

    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 180
        cfg.waitsForConnectivity = true
        session = URLSession(configuration: cfg)
    }

    /// 发送翻译请求，返回模型原始输出
    func translate(_ req: Request, config: APIConfig) async throws -> String {
        guard let url = config.endpoint else {
            throw APIError.invalidURL(config.baseURL)
        }
        guard let key = config.apiKey, !key.isEmpty else {
            throw APIError.missingKey
        }

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "POST"
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let body: [String: Any] = [
            "model": config.modelID,
            "messages": [
                ["role": "system", "content": req.system],
                ["role": "user", "content": req.user],
            ],
            "temperature": req.temperature,
            "max_tokens": req.maxTokens,
            "stream": false,
        ]
        urlReq.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])

        let (data, response) = try await session.data(for: urlReq)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw APIError.http(http.statusCode, text)
        }

        return try Self.responseText(data)
    }

    /// 发送多模态视觉翻译请求（OpenAI 兼容 image_url 格式），返回模型原始输出
    func translateVision(_ req: VisionRequest, config: APIConfig) async throws -> String {
        guard let url = config.endpoint else {
            throw APIError.invalidURL(config.baseURL)
        }
        guard let key = config.apiKey, !key.isEmpty else {
            throw APIError.missingKey
        }

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "POST"
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        var userParts: [[String: Any]] = [
            ["type": "text", "text": req.userText]
        ]
        for dataURL in req.imageDataURLs {
            userParts.append([
                "type": "image_url",
                "image_url": [
                    "url": dataURL,
                    "detail": "high",
                ],
            ])
        }

        let body: [String: Any] = [
            "model": config.modelID,
            "messages": [
                ["role": "system", "content": req.system],
                ["role": "user", "content": userParts],
            ],
            "temperature": req.temperature,
            "max_tokens": req.maxTokens,
            "stream": false,
        ]
        urlReq.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])

        let (data, response) = try await session.data(for: urlReq)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw APIError.http(http.statusCode, text)
        }

        return try Self.responseText(data)
    }

    private static func responseText(_ data: Data) throws -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.badResponse(String(data: data.prefix(300), encoding: .utf8) ?? "")
        }
        // 兼容 OpenAI / 多数第三方实现（含多模态接口可能返回的 content 数组结构）
        if let choices = obj["choices"] as? [[String: Any]],
           let first = choices.first {
            if let message = first["message"] as? [String: Any] {
                if let content = message["content"] as? String {
                    return content
                }
                if let parts = message["content"] as? [[String: Any]] {
                    let joined = parts.compactMap { $0["text"] as? String }.joined()
                    if !joined.isEmpty { return joined }
                }
            }
            if let text = first["text"] as? String { return text }
        }
        // 兼容 Ollama 风格
        if let message = obj["message"] as? [String: Any],
           let content = message["content"] as? String {
            return content
        }
        if let content = obj["content"] as? String { return content }
        throw APIError.badResponse(String(data: data.prefix(300), encoding: .utf8) ?? "")
    }

    /// 测试连接（开启视觉识图时同时附带一张极小图片验证多模态兼容性）
    func test(config: APIConfig, apiKey: String?) async -> Result<String, Error> {
        guard let url = config.endpoint else {
            return .failure(APIError.invalidURL(config.baseURL))
        }
        let key = apiKey ?? config.apiKey ?? ""
        guard !key.isEmpty else { return .failure(APIError.missingKey) }

        var urlReq = URLRequest(url: url)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = 30
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let userContent: Any
        let probingVision = config.supportsVision
        if probingVision, let probeURL = VisionSetOfMark.tinyProbeImageDataURL() {
            userContent = [
                ["type": "text", "text": "Reply with OK."],
                ["type": "image_url", "image_url": ["url": probeURL]],
            ]
        } else {
            userContent = "Reply with OK."
        }
        let body: [String: Any] = [
            "model": config.modelID,
            "messages": [["role": "user", "content": userContent]],
            "max_tokens": 128,
            "stream": false,
        ]
        urlReq.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])
        do {
            let (data, response) = try await session.data(for: urlReq)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let text = String(data: data, encoding: .utf8) ?? ""
                return .failure(APIError.http(http.statusCode, text))
            }
            let content = try Self.responseText(data)
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(APIError.empty)
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 200
            let suffix = probingVision ? "，支持视觉识图" : ""
            return .success("连接成功\(suffix)（HTTP \(code)）")
        } catch {
            return .failure(error)
        }
    }

    /// 获取模型列表（部分服务端支持）
    func listModels(config: APIConfig, apiKey: String?) async -> [String] {
        guard let url = config.modelsEndpoint else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        let key = apiKey ?? config.apiKey ?? ""
        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = obj["data"] as? [[String: Any]] else { return [] }
        return arr.compactMap { $0["id"] as? String }
    }
}
