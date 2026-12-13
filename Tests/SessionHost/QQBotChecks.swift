import Foundation
import ApelinProtocol

func qqBotChecks() throws {
    let copilot = AgentAccount(provider: .githubCopilot, method: .deviceCode, signedIn: false, models: ["default"])
    let noModels = AgentAccount(provider: .openAICompatible, method: .apiKey, signedIn: true, models: [])
    let signedIn = AgentAccount(provider: .openAI, method: .apiKey, signedIn: true,
                                models: ["model-10", "model-2"], storeID: "openai-api-key#2")
    let candidates = WeChatChannel.channelModels(from: [copilot, noModels, signedIn])
    check(candidates.map(\.model) == ["model-2", "model-10"],
          "both channels fall back to the same sorted signed-in models")
    check(WeChatChannel.channelModels(from: [copilot, noModels]).isEmpty,
          "the shared model list excludes unsigned accounts and accounts without models")

    func frame(_ json: String) throws -> QQBotTransport.Frame {
        try JSONDecoder().decode(QQBotTransport.Frame.self, from: Data(json.utf8))
    }
    let direct = try frame(#"{"op":0,"t":"C2C_MESSAGE_CREATE","s":7,"d":{"id":"m1","author":{"user_openid":"owner"},"content":"  你好  "}}"#)
    check(direct.privateMessage(from: "owner")?.text == "你好", "the bound QQ owner can send a private text")
    check(direct.privateMessage(from: "owner")?.id == "m1", "a QQ reply keeps the incoming message ID")
    check(direct.privateMessage(from: "other") == nil, "another QQ account is not the bound sender")
    check(QQChannel.allowsDM(from: "owner", owner: "owner", unpaired: false),
          "disabling unpaired DMs keeps the paired account authorized")
    check(!QQChannel.allowsDM(from: "guest", owner: "owner", unpaired: nil),
          "old QQ records do not admit unpaired senders")
    check(!QQChannel.allowsDM(from: "guest", owner: nil, unpaired: false),
          "a manually connected bot still needs pairing by default")
    check(QQChannel.allowsDM(from: "guest", owner: nil, unpaired: true),
          "opt-in permits a private sender before the bot has an owner")
    check(QQChannel.allowsDM(from: "guest", owner: "owner", unpaired: true),
          "opt-in also admits a separate sender when a paired owner exists")
    let help = try frame(#"{"op":0,"t":"C2C_MESSAGE_CREATE","d":{"id":"help","author":{"user_openid":"owner"},"content":"  ／HELP  "}}"#)
    let english = QQChannel.helpReply(to: "/help", language: "en")
    check(english?.contains("Show this guide") == true, "QQ has its own English help")
    check(help.privateMessage().flatMap { QQChannel.helpReply(to: $0.text, language: "en") } == english,
          "a QQ private message recognizes uppercase help with a full-width slash")
    check(QQChannel.helpReply(to: "/?", language: "zh-Hans")?.contains("已配对") == true,
          "the QQ help alias explains pairing for notifications in Simplified Chinese")
    check(QQChannel.helpReply(to: "／？", language: "zh-Hant")?.contains("顯示本說明") == true,
          "QQ recognizes a full-width alias and replies in Traditional Chinese")
    for text in ["请解释 /help", "/helpful", "/sessions", "/pair code"] {
        check(QQChannel.helpReply(to: text, language: nil) == nil, "QQ does not intercept \(text) as help")
    }
    let guide = QQChannel.helpReply(to: "/help", language: "zh-Hans") ?? ""
    for command in ["/sessions", "/use", "/current", "/workspace", "/model", "/effort", "/send"] {
        check(guide.contains(command), "QQ help documents \(command)")
        check(ChannelCommands.parse(command) != nil, "QQ shares parsing for \(command)")
    }
    let files = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: files) }
    let outside = files.appendingPathComponent("outside.txt")
    let project = files.appendingPathComponent("project", isDirectory: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
    let bytes = Data("hello".utf8)
    try bytes.write(to: outside)
    try bytes.write(to: project.appendingPathComponent("ok.txt"))
    try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("link.txt"), withDestinationURL: outside)
    try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("directory-link"), withDestinationURL: files)
    let canonical = URL(fileURLWithPath: project.resolvingSymlinksInPath().path, isDirectory: true)
    for path in ["../outside.txt", outside.path, "link.txt", "directory-link/outside.txt", "ok.txt\u{0}ignored"] {
        check((try? QQChannel.readProjectFile(path, in: canonical)) == nil, "QQ file commands refuse unsafe paths")
    }
    if (try FileManager.default.attributesOfItem(atPath: canonical.appendingPathComponent("ok.txt").path)[.ownerAccountID] as? NSNumber)?.intValue == 501 {
        let accepted = try QQChannel.readProjectFile("ok.txt", in: canonical)
        check(accepted.name == "ok.txt" && accepted.data == bytes, "QQ can send a regular mobile-owned project file")
    }
    let oldState = try JSONDecoder().decode(ChannelState.self, from: Data(#"{"kind":"qqClawBot","phase":"off","enabled":false,"approvalMode":"confirm","listening":false}"#.utf8))
    check(oldState.qqAllowsUnpairedDMs == nil, "old hosts need not send the QQ DM policy")
    check(oldState.qqOpenID == nil, "an older host's state carries no paired OpenID")
    let paired = ChannelState(kind: .qqClawBot, phase: .signedIn, enabled: true, qqOpenID: "owner")
    let pairedRoundTrip = try JSONDecoder().decode(ChannelState.self, from: JSONEncoder().encode(paired))
    check(pairedRoundTrip.qqOpenID == "owner", "the page receives the paired account's OpenID")
    check(QQBotTransport.APIError(status: 400, code: 11244, message: "主动消息发送失败").detail
            == "11244: 主动消息发送失败",
          "a platform refusal keeps its own code and message")
    check(QQBotTransport.APIError(status: 502, code: nil, message: "Bad Gateway").detail == "HTTP 502: Bad Gateway",
          "a refusal with no platform code keeps the HTTP status")
    let request = ChannelConfigureRequest(kind: .qqClawBot, qqAllowsUnpairedDMs: false)
    let roundTrip = try JSONDecoder().decode(ChannelConfigureRequest.self, from: JSONEncoder().encode(request))
    check(roundTrip.kind == .qqClawBot && roundTrip.qqAllowsUnpairedDMs == false,
          "an explicit off request survives encoding and is scoped to QQ")
    let group = try frame(#"{"op":0,"t":"GROUP_AT_MESSAGE_CREATE","d":{"id":"m2","author":{"user_openid":"owner"},"content":"group"}}"#)
    check(group.privateMessage(from: "owner") == nil, "a QQ group cannot start a turn")
    check(group.privateMessage() == nil, "a QQ group cannot provide a pairing sender")
    check(direct.privateMessage()?.owner == "owner", "a pairing message carries the private sender's OpenID")
    let malformed = try frame(#"{"op":0,"t":"C2C_MESSAGE_CREATE","d":{"id":"m4","author":{"user_openid":"../other"},"content":"pair"}}"#)
    check(malformed.privateMessage() == nil, "a malformed private sender cannot pair")
    let bot = try frame(#"{"op":0,"t":"C2C_MESSAGE_CREATE","d":{"id":"m3","author":{"user_openid":"owner","bot":true},"content":"bot"}}"#)
    check(bot.privateMessage(from: "owner") == nil, "bot messages cannot start a turn")
    let control = try frame(#"{"op":9,"d":false}"#)
    check(control.op == 9, "a QQ gateway control frame need not carry an object")
    check(!QQBotTransport.validOwner("../other"), "QQ OpenIDs cannot change API paths")
    let chunks = QQBotTransport.replyChunks(String(repeating: "👩🏽‍💻", count: 6001))
    check(chunks.count == 4 && chunks.last?.last == "…", "long QQ replies are bounded and visibly truncated")
    check(chunks.first?.count == 1500, "QQ reply chunks keep composed characters intact")
}

func qqPushChecks() async throws {
    let markdown = "**标题**\n[详情](https://example.com) [帮助](https://example.com/help)"
    check(QQChannel.pushMarkdown(title: "任务通知", text: "摘要", content: markdown) == "任务通知\n" + markdown,
          "QQ notifications prefer the full Markdown over the short fallback")
    check(QQChannel.pushMarkdown(title: "", text: markdown, content: " ") == markdown,
          "QQ notifications can take Markdown from text when content is empty")
    check(QQChannel.pushMarkdown(title: "任务通知", text: "", content: nil) == nil,
          "a title-only QQ notification has no Markdown body")

    var requests: [[String: Any]] = []
    let proactiveID = try await QQBotTransport.sendPush("摘要", markdown: markdown, replyTo: nil) { payload in
        requests.append(payload)
        return "proactive"
    }
    check(proactiveID == "proactive" && requests.count == 1, "the accepted Markdown notification is sent once")
    let proactive = requests.first
    check(proactive?["msg_type"] as? Int == 2 && proactive?["content"] == nil,
          "the proactive notification uses only the Markdown body")
    check(proactive?["msg_id"] == nil && proactive?["msg_seq"] == nil,
          "the proactive notification does not need an incoming message")
    check((proactive?["markdown"] as? [String: String])?["content"] == markdown,
          "QQ Markdown is sent as written, with no link marker added")

    requests = []
    let marked = "**标题**\n[🔗帮助](https://example.com/help)"
    _ = try await QQBotTransport.sendPush("摘要", markdown: marked, replyTo: nil) { payload in
        requests.append(payload)
        return nil
    }
    check((requests.first?["markdown"] as? [String: String])?["content"] == marked,
          "a link marker the sender wrote itself is kept as written")

    requests = []
    let refused = QQBotTransport.APIError(status: 200, code: 123, message: "Markdown 不可用")
    let passiveID = try await QQBotTransport.sendPush("摘要", markdown: markdown, replyTo: "incoming") { payload in
        requests.append(payload)
        if requests.count == 1 { throw refused }
        return "fallback"
    }
    check(passiveID == "fallback" && requests.count == 2, "a QQ refusal retries once as text")
    check(requests.allSatisfy { $0["msg_id"] as? String == "incoming" }, "both passive requests keep the same reply target")
    let sequence = requests.first?["msg_seq"] as? Int
    check(sequence != nil && sequence == requests.last?["msg_seq"] as? Int, "text fallback keeps the passive sequence")
    check(requests.last?["msg_type"] as? Int == 0 && requests.last?["content"] as? String == "摘要"
          && requests.last?["markdown"] == nil, "the fallback uses the original plain text payload")

    requests = []
    let lastError = QQBotTransport.APIError(status: 400, code: 11244, message: "主动消息发送失败")
    do {
        _ = try await QQBotTransport.sendPush("摘要", markdown: markdown, replyTo: nil) { payload in
            requests.append(payload)
            throw requests.count == 1 ? refused : lastError
        }
        check(false, "failed fallback must throw")
    } catch let error as QQBotTransport.APIError {
        check(requests.count == 2 && error == lastError, "failed fallback keeps the platform error")
    }

    requests = []
    _ = try await QQBotTransport.sendPush("任务通知", markdown: " ", replyTo: nil) { payload in
        requests.append(payload)
        return nil
    }
    check(requests.count == 1 && requests.first?["msg_type"] as? Int == 0, "blank Markdown goes straight to text")

    requests = []
    do {
        _ = try await QQBotTransport.sendPush("摘要", markdown: markdown, replyTo: nil) { payload in
            requests.append(payload)
            throw URLError(.timedOut)
        }
        check(false, "a timeout must throw")
    } catch let error as URLError {
        check(error.code == .timedOut && requests.count == 1, "an ambiguous timeout must not send a duplicate")
    }
}

func qqImageChecks() async throws {
    let png = Data([137, 80, 78, 71, 13, 10, 26, 10, 0])
    let url = "https://example.com/news.png"
    let old = try JSONDecoder().decode(ChannelSendRequest.self, from: Data(#"{"channel":"qq","text":"fallback"}"#.utf8))
    check(old.image == nil && old.imageData == nil && old.imageReadFailed == nil, "old pushes have no image")
    let request = ChannelSendRequest(channel: "qq", title: "", text: "fallback", image: url, imageData: png)
    let decoded = try JSONDecoder().decode(ChannelSendRequest.self, from: JSONEncoder().encode(request))
    check(decoded.image == url && decoded.imageData == png, "the wire carries the URL and bytes without a file path")

    var calls: [(String, [String: Any])] = []
    let id = try await QQBotTransport.sendImage(png, url: url) { endpoint, payload in
        calls.append((endpoint, payload))
        return endpoint == "files" ? ["file_info": "image-token"] : ["id": "sent"]
    }
    check(id == "sent" && calls.map { $0.0 } == ["files", "messages"], "local upload sends only one media message")
    let file = calls.first?.1
    check(file?["file_type"] as? Int == 1 && file?["srv_send_msg"] as? Bool == false
          && file?["file_data"] as? String == png.base64EncodedString() && file?["url"] == nil,
          "local bytes win over the public URL and uploading does not send")
    let message = calls.last?.1
    check(message?["msg_type"] as? Int == 7 && message?["content"] as? String == " "
          && (message?["media"] as? [String: String])?["file_info"] == "image-token"
          && message?["msg_id"] == nil && message?["msg_seq"] == nil, "the image message is proactive")

    let refusal = QQBotTransport.APIError(status: 400, code: 11244, message: "发送失败")
    calls = []
    do {
        _ = try await QQBotTransport.sendImage(png, url: url) { endpoint, payload in
            calls.append((endpoint, payload))
            if calls.count == 1 || endpoint == "messages" { throw refusal }
            return ["file_info": "url-token"]
        }
        check(false, "a refused media message must fail")
    } catch let error as QQBotTransport.APIError {
        check(error == refusal && calls.map { $0.0 } == ["files", "files", "messages"],
              "retry the upload via URL, never retry the image message, preserve the platform error")
        check(calls.dropFirst().first?.1["url"] as? String == url, "the backup upload passes the HTTPS URL to QQ")
    }

    calls = []
    do {
        _ = try await QQBotTransport.sendImage(nil, url: "file:///tmp/image.png") { endpoint, payload in
            calls.append((endpoint, payload))
            return [:]
        }
        check(false, "a file URL must not be uploaded")
    } catch QQBotTransport.ImageError.noSource {
        check(calls.isEmpty, "a rejected source makes no requests")
    }
}
