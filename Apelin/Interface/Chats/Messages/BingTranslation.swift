import Foundation

/// iOS 16/17 系统没有 TranslationSession 时使用的 Edge 翻译端点。
enum BingTranslation {
    static let endpoint = URL(string: "https://edge.microsoft.com/translate/translatetext")!
    /// 端点单次请求的分段上限。
    static let maximumCharacters = 4000
    /// 限制响应体大小，避免异常响应占用过多内存。
    static let maximumResponseBytes = 1 << 20

    /// 逐段请求翻译；每段完成后回传当前完整文本。
    static func translate(
        _ text: String,
        to language: String,
        onChunk: @escaping (String) -> Void,
        onFinish: @escaping (Bool) -> Void,
    ) {
        Task { @MainActor in
            let target = languageCode(language)
            guard !target.isEmpty else {
                onFinish(true)
                return
            }
            let chunks = ThinkingTranslation.chunks(of: text, limit: maximumCharacters)
            var slots = chunks
            for (index, chunk) in chunks.enumerated() {
                do {
                    slots[index] = try await one(chunk, to: target)
                    onChunk(slots.joined(separator: "\n\n"))
                } catch {
                    onFinish(true)
                    return
                }
            }
            onFinish(false)
        }
    }

    /// 将中文语言标签转换成端点使用的形式。
    static func languageCode(_ tag: String) -> String {
        switch tag.lowercased() {
        case "zh", "zh-cn", "zh-sg", "zh-hans":
            return "zh-Hans"
        case "zh-tw", "zh-hk", "zh-mo", "zh-hant":
            return "zh-Hant"
        default:
            return tag
        }
    }

    static func request(for text: String, to target: String) throws -> URLRequest {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "to", value: target),
            URLQueryItem(name: "isEnterpriseClient", value: "false"),
        ]
        guard let url = components?.url else { throw TranslationServiceError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [text])
        return request
    }

    private static func one(_ text: String, to target: String) async throws -> String {
        let (data, response) = try await URLSession.shared.data(for: request(for: text, to: target))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= maximumResponseBytes
        else {
            throw TranslationServiceError.unavailable
        }
        return try parse(data)
    }

    /// 解析端点返回的 translations 数组。
    static func parse(_ data: Data) throws -> String {
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let translations = rows.first?["translations"] as? [[String: Any]],
              let translated = translations.first?["text"] as? String,
              !translated.isEmpty
        else {
            throw TranslationServiceError.invalidResponse
        }
        return translated
    }
}

enum TranslationServiceError: Error {
    case unavailable
    case invalidResponse
}
