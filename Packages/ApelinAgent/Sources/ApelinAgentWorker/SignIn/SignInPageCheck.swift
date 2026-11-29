import ApelinProtocol
import Foundation

/// 仅检查 Trae CN 官方授权页已知的区域拒绝；不代理网页、不换域名、不交换凭据。
enum SignInPageCheck {
    struct Reply: Sendable {
        let status: Int
        let contentType: String
        let prefix: String
    }

    static func validate(
        provider: AgentProvider,
        url: URL,
        probe: @Sendable (URL) async throws -> Reply = { try await fetch($0) }
    ) async throws {
        guard provider == .trae, url.scheme == "https", url.host == "www.trae.cn",
              url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, url.path == "/authorization"
        else { return }
        let reply: Reply
        do { reply = try await probe(url) }
        catch is CancellationError { throw CancellationError() }
        catch {
            // 探测超时或网络错误不是登录失败的证据，仍允许系统浏览器正常尝试。
            try Task.checkCancellation()
            return
        }
        try Task.checkCancellation()
        if isRegionDenial(reply) {
            throw ApelinError(.unavailable, "Trae CN 授权网站拒绝了当前网络区域的访问，并将错误内容标为文件，因此未打开登录页。这不是账号或密码错误；请确认当前网络是否处于 Trae CN 官方支持的区域后重试。已有登录凭据未更改。")
        }
    }

    static func isRegionDenial(_ reply: Reply) -> Bool {
        let type = reply.contentType.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
        return reply.status == 403 && type == "application/octet-stream"
            && reply.prefix.contains("当前区域不支持访问")
    }

    private static func fetch(_ url: URL) async throws -> Reply {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration, delegate: NoPageRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else {
            return Reply(status: 0, contentType: "", prefix: "")
        }
        let type = response.value(forHTTPHeaderField: "Content-Type") ?? ""
        guard response.statusCode == 403, type.lowercased().hasPrefix("application/octet-stream") else {
            return Reply(status: response.statusCode, contentType: type, prefix: "")
        }
        // 错误只读前 1024 字节；不下载文件，也不把网页或授权查询写入日志。
        var prefix = Data()
        for try await byte in bytes {
            prefix.append(byte)
            if prefix.count >= 1024 { break }
        }
        return Reply(status: response.statusCode, contentType: type, prefix: String(decoding: prefix, as: UTF8.self))
    }
}

/// 探测请求绝不把含 PKCE/回调参数的地址带到其他主机。
private final class NoPageRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
