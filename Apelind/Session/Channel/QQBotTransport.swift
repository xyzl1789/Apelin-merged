import CryptoKit
import Foundation
import ApelinProtocol
import Security

/// Native subset of qqbot-connector 1.2.0 and qqbot-nodejs 1.0.4:
/// QR binding, the official gateway, and passive C2C text replies.
struct QQBotTransport: Sendable {
    struct Credential: Codable, Sendable {
        let appID: String
        let secret: String
        var owner: String?
    }

    struct Binding: Sendable {
        let id: String
        let key: Data
        var qr: String? {
            var url = URLComponents(string: "https://q.qq.com/qqbot/openclaw/connect.html")
            url?.queryItems = [.init(name: "task_id", value: id), .init(name: "source", value: "openclaw"), .init(name: "_wv", value: "2")]
            return url?.url?.absoluteString
        }
    }

    enum Failure: Error { case response, binding, disconnected }
    enum Poll { case pending, expired, bound(Credential) }

    /// A refusal from the platform itself, kept as it came: a plugin shows
    /// the code and the message, so a missing permission reads differently
    /// from a rate limit or an expired reply window.
    struct APIError: Error, Sendable, Equatable {
        /// The HTTP status; 0 when no response arrived.
        let status: Int
        /// The platform's own error code, when it gave one.
        let code: Int?
        /// The platform's own message, verbatim.
        let message: String

        var isRejection: Bool {
            if status == 408 { return false }
            return (400..<500).contains(status) || ((200..<300).contains(status) && code != nil)
        }

        /// One line for `ChannelSendResult.detail`: the platform's code and
        /// message, or the HTTP status when it gave neither.
        var detail: String {
            if let code { return "\(code): \(message)" }
            return status > 0 ? "HTTP \(status): \(message)" : message
        }
    }

    struct Frame: Decodable {
        struct Body: Decodable {
            struct Author: Decodable {
                let user_openid: String?
                let bot: Bool?
            }
            let heartbeat_interval: Int?
            let author: Author?
            let id: String?
            let content: String?
        }

        let op: Int
        let t: String?
        let s: Int?
        let d: Body?

        private enum CodingKeys: String, CodingKey { case op, t, s, d }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            op = try values.decode(Int.self, forKey: .op)
            t = try values.decodeIfPresent(String.self, forKey: .t)
            s = try values.decodeIfPresent(Int.self, forKey: .s)
            // Control frames may carry a boolean or null instead of an object.
            d = try? values.decode(Body.self, forKey: .d)
        }

        func privateMessage(from owner: String) -> (id: String, text: String)? {
            guard let message = privateMessage(), message.owner == owner else { return nil }
            return (message.id, message.text)
        }

        func privateMessage() -> (owner: String, id: String, text: String)? {
            guard op == 0, t == "C2C_MESSAGE_CREATE", let d, let author = d.author,
                  let owner = author.user_openid, QQBotTransport.validOwner(owner), author.bot != true,
                  let id = d.id, !id.isEmpty,
                  let text = d.content?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
            else { return nil }
            return (owner, id, String(text.prefix(8000)))
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        @objc dynamic func urlSession(
            _: URLSession,
            task _: URLSessionTask,
            willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest,
        ) async -> URLRequest? { nil }
    }

    private let http = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    private let bindBase = URL(string: "https://q.qq.com")!
    private let api = URL(string: "https://api.sgroup.qq.com")!

    func createBinding() async throws -> Binding {
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Failure.binding }
        let body = try await request(bindBase.appendingPathComponent("lite/create_bind_task"), post: ["key": key.base64EncodedString()])
        guard (body["retcode"] as? Int) == 0,
              let result = body["data"] as? [String: Any], let id = result["task_id"] as? String, !id.isEmpty
        else { throw Failure.binding }
        return Binding(id: id, key: key)
    }

    func poll(_ binding: Binding) async throws -> Poll {
        let body = try await request(bindBase.appendingPathComponent("lite/poll_bind_result"), post: ["task_id": binding.id])
        guard (body["retcode"] as? Int) == 0 else { throw Failure.binding }
        guard let result = body["data"] as? [String: Any] else { return .pending }
        switch result["status"] as? Int {
        case 3: return .expired
        case 2:
            let appID = (result["bot_appid"] as? String) ?? (result["bot_appid"] as? NSNumber)?.stringValue
            guard let appID, !appID.isEmpty, let owner = result["user_openid"] as? String,
                  Self.validOwner(owner), let secret = result["bot_encrypt_secret"] as? String,
                  let encrypted = Data(base64Encoded: secret), encrypted.count > 28,
                  let decoded = String(data: try AES.GCM.open(
                    AES.GCM.SealedBox(combined: encrypted), using: SymmetricKey(data: binding.key)
                  ), encoding: .utf8), !decoded.isEmpty
            else { throw Failure.binding }
            return .bound(Credential(appID: appID, secret: decoded, owner: owner))
        default: return .pending
        }
    }

    static func validOwner(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func token(_ credential: Credential) async throws -> (String, Date) {
        let body = try await request(URL(string: "https://bots.qq.com/app/getAppAccessToken")!, post: [
            "appId": credential.appID, "clientSecret": credential.secret,
        ])
        guard let token = body["access_token"] as? String, !token.isEmpty else { throw Failure.response }
        let lifetime = (body["expires_in"] as? Int) ?? (body["expires_in"] as? String).flatMap(Int.init) ?? 7200
        return (token, Date().addingTimeInterval(Double(max(1, lifetime - 30))))
    }

    func gateway(token: String) async throws -> URLSessionWebSocketTask {
        let body = try await request(api.appendingPathComponent("gateway"), token: token)
        guard let address = body["url"] as? String, let url = URL(string: address), url.scheme == "wss",
              let host = url.host?.lowercased(), host.hasSuffix(".qq.com"),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443
        else { throw Failure.response }
        let socket = http.webSocketTask(with: url)
        socket.maximumMessageSize = 256 * 1024
        return socket
    }

    func send(_ text: String, owner: String, replyTo id: String, token: String) async throws {
        guard Self.validOwner(owner) else { throw Failure.response }
        // QQ limits each passive reply to a small number of messages.
        let parts = Self.replyChunks(text)
        for part in parts {
            try Task.checkCancellation()
            _ = try await request(api.appendingPathComponent("v2/users/\(owner)/messages"), token: token, post: [
                "content": part, "msg_type": 0, "msg_id": id, "msg_seq": Int.random(in: 1...65535),
            ])
        }
    }

    func uploadFile(_ data: Data, name: String, owner: String, token: String) async throws -> String {
        guard Self.validOwner(owner) else { throw Failure.response }
        let body = try await post(api.appendingPathComponent("v2/users/\(owner)/files"), token: token, json: [
            "file_type": 4, "file_name": name, "file_data": data.base64EncodedString(), "srv_send_msg": false,
        ])
        guard let info = body["file_info"] as? String, !info.isEmpty else { throw Failure.response }
        return info
    }

    func sendFile(_ info: String, owner: String, replyTo id: String, token: String) async throws {
        guard Self.validOwner(owner) else { throw Failure.response }
        _ = try await post(api.appendingPathComponent("v2/users/\(owner)/messages"), token: token, json: [
            "msg_type": 7, "media": ["file_info": info], "msg_id": id, "msg_seq": Int.random(in: 1...65535),
        ])
    }

    /// Only retry a definite refusal; a timeout or an unreadable success
    /// response does not tell us whether the notification was delivered.
    func sendPush(_ text: String, markdown: String?, owner: String, replyTo id: String? = nil,
                  token: String) async throws -> String? {
        guard Self.validOwner(owner) else {
            throw APIError(status: 0, code: nil, message: "The paired QQ OpenID is not valid.")
        }
        let endpoint = api.appendingPathComponent("v2/users/\(owner)/messages")
        return try await Self.sendPush(text, markdown: markdown, replyTo: id) { payload in
            let body = try await post(endpoint, token: token, json: payload)
            return (body["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    static func sendPush(_ text: String, markdown: String?, replyTo id: String?,
                         post: ([String: Any]) async throws -> String?) async throws -> String? {
        var payload: [String: Any] = [:]
        if let id {
            payload["msg_id"] = id
            payload["msg_seq"] = Int.random(in: 1...65535)
        }
        try Task.checkCancellation()
        if let markdown, !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["msg_type"] = 2
            payload["markdown"] = ["content": markdown]
            do {
                return try await post(payload)
            } catch let error as APIError where error.isRejection {
                payload.removeValue(forKey: "markdown")
            }
        }
        try Task.checkCancellation()
        payload["msg_type"] = 0
        payload["content"] = text
        return try await post(payload)
    }

    func sendImage(_ data: Data?, url: String?, owner: String, token: String) async throws -> String? {
        guard Self.validOwner(owner) else { throw Failure.response }
        let base = api.appendingPathComponent("v2/users/\(owner)")
        return try await Self.sendImage(data, url: url) { endpoint, payload in
            try await post(base.appendingPathComponent(endpoint), token: token, json: payload)
        }
    }

    static func sendImage(_ data: Data?, url: String?,
                          post: (String, [String: Any]) async throws -> [String: Any]) async throws -> String? {
        try Task.checkCancellation()
        let remote: [String: Any]? = validImageURL(url).map { ["file_type": 1, "url": $0, "srv_send_msg": false] }
        func upload(_ payload: [String: Any]) async throws -> String {
            try Task.checkCancellation()
            let response = try await post("files", payload)
            guard let info = response["file_info"] as? String, !info.isEmpty else {
                throw ImageError.missingFileInfo
            }
            return info
        }
        let info: String
        if let data, !data.isEmpty, data.count <= ChannelSendRequest.imageByteLimit {
            do {
                info = try await upload(["file_type": 1, "file_data": data.base64EncodedString(), "srv_send_msg": false])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Neither upload publishes a message, so switching sources here is safe.
                guard let remote else { throw error }
                info = try await upload(remote)
            }
        } else if let remote {
            info = try await upload(remote)
        } else {
            throw ImageError.noSource
        }
        try Task.checkCancellation()
        let response = try await post("messages", ["content": " ", "msg_type": 7, "media": ["file_info": info]])
        return (response["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    enum ImageError: Error { case noSource, missingFileInfo }

    private static func validImageURL(_ address: String?) -> String? {
        guard let address, address.utf8.count <= 4096, !address.contains("\0"),
              let url = URLComponents(string: address), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased(), !host.hasSuffix("."),
              host.range(of: #"^(?:[a-z0-9-]+\.)+[a-z][a-z0-9-]*$"#, options: .regularExpression) != nil,
              !host.hasSuffix(".local"), !host.hasSuffix(".localhost"), !host.hasSuffix(".internal"),
              let validated = url.url else { return nil }
        // Give QQ the public URL; the device makes no request to the supplied host.
        return validated.absoluteString
    }

    static func replyChunks(_ text: String) -> [String] {
        var remaining = text[...]
        var parts: [String] = []
        while !remaining.isEmpty, parts.count < 4 {
            let part = remaining.prefix(1500)
            remaining = remaining.dropFirst(part.count)
            let suffix = parts.count == 3 && !remaining.isEmpty ? "…" : ""
            parts.append(String(part) + suffix)
        }
        return parts
    }

    static func receive(_ socket: URLSessionWebSocketTask) async throws -> Frame {
        let data: Data
        switch try await socket.receive() {
        case let .data(bytes): data = bytes
        case let .string(text): data = Data(text.utf8)
        @unknown default: throw Failure.response
        }
        return try JSONDecoder().decode(Frame.self, from: data)
    }

    static func sendFrame(_ socket: URLSessionWebSocketTask, op: Int, data: Any) async throws {
        let bytes = try JSONSerialization.data(withJSONObject: ["op": op, "d": data])
        try await socket.send(.string(String(decoding: bytes, as: UTF8.self)))
    }

    private func request(_ url: URL, token: String? = nil, post: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        if let token { request.setValue("QQBot \(token)", forHTTPHeaderField: "Authorization") }
        if let post {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: post)
        }
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              data.count <= 256 * 1024,
              let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw Failure.response }
        return result
    }

    /// A POST that keeps the platform's own refusal: a message endpoint
    /// answers a refusal with a JSON body carrying `code` and `message`, and
    /// that pair is what a plugin has to see.
    private func post(_ url: URL, token: String, json: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("QQBot \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        let (data, response) = try await http.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        var body: [String: Any]?
        if data.count <= 256 * 1024 {
            body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        let code = (body?["code"] as? Int) ?? (body?["err_code"] as? Int)
        let message = (body?["message"] as? String) ?? (body?["err_msg"] as? String)
        guard (200..<300).contains(status) else {
            throw APIError(status: status, code: code, message: message ?? "HTTP \(status)")
        }
        guard let body else {
            throw APIError(status: status, code: nil, message: "The reply was not JSON.")
        }
        // Some endpoints answer 200 with the refusal in the body alone.
        if let code, code != 0 {
            throw APIError(status: status, code: code, message: message ?? "The platform refused the message.")
        }
        return body
    }
}
