import Foundation

/// OpenAI 兼容 API 客户端。
/// 只发送 OCR 识别出的文字与必要的上下文，**不发送原始截图图片**。
final class APITranslator: Sendable {

    struct Request {
        var system: String
        var user: String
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

    private static func responseText(_ data: Data) throws -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.badResponse(String(data: data.prefix(300), encoding: .utf8) ?? "")
        }
        // 兼容 OpenAI / 多数第三方实现
        if let choices = obj["choices"] as? [[String: Any]],
           let first = choices.first {
            if let message = first["message"] as? [String: Any],
               let content = message["content"] as? String {
                return content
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

    /// 测试连接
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
        let body: [String: Any] = [
            "model": config.modelID,
            "messages": [["role": "user", "content": "Reply with OK."]],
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
            return .success("连接成功（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 200)）")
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
