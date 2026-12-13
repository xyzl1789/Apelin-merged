import ApelinCore
import ApelinProtocol
import Foundation

/// Settings ▸ Plugins: the host owns the WeChat and QQ ClawBot channels.
/// This handler routes status, sign-in, settings and plugin notifications.
/// The verification-code operation remains WeChat-only.
///
/// The project a request names is checked here, before the channel keeps it:
/// a name nothing is stored under would open a conversation nowhere.
enum ChannelHandler: DomainHandler {
    static func handle(_ request: HostRequest, host: SessionHost) async -> HostReply {
        switch request.operation {
        case .channelStatus:
            return await request.serve(ChannelStatusRequest.self) { status in
                if status.kind == .qqClawBot { return await host.qqChannel.state() }
                return await host.weChatChannel.state()
            }
        case .channelSignIn:
            return await request.serve(ChannelSignInRequest.self) { signIn in
                if let credentials = signIn.qqCredentials {
                    guard signIn.kind == .qqClawBot else { throw ApelinError(.badRequest) }
                    return try await host.qqChannel.signIn(appID: credentials.appID, secret: credentials.appSecret)
                }
                if signIn.kind == .qqClawBot { return try await host.qqChannel.signIn() }
                return await host.weChatChannel.signIn()
            }
        case .channelVerifyCode:
            return await request.serve(ChannelVerifyCodeRequest.self) { code in
                await host.weChatChannel.verify(code.code)
            }
        case .channelConfigure:
            return await request.serve(ChannelConfigureRequest.self) { change in
                let project = try ChannelProjects.resolve(home: host.home, name: change.projectName)
                if change.kind == .qqClawBot {
                    return try await host.qqChannel.configure(
                        enabled: change.enabled, project: project,
                        clearsProject: change.clearsProject == true, language: change.language,
                        approvalMode: change.approvalMode, qqAllowsUnpairedDMs: change.qqAllowsUnpairedDMs
                    )
                }
                return await host.weChatChannel.configure(
                    enabled: change.enabled,
                    projectName: project,
                    approvalMode: change.approvalMode,
                    enabledModels: change.enabledModels,
                    language: change.language,
                    clearsProject: change.clearsProject == true
                )
            }
        case .channelSignOut:
            return await request.serve(ChannelSignOutRequest.self) { signOut in
                if signOut.kind == .qqClawBot { return try await host.qqChannel.signOut() }
                return await host.weChatChannel.signOut()
            }
        case .channelSend:
            return await request.serve(ChannelSendRequest.self) { push in
                switch push.channel {
                case ChatChannel.weChat, ChannelKind.weChatClawBot.rawValue:
                    return await host.weChatChannel.sendPush(push)
                case ChatChannel.qq, ChannelKind.qqClawBot.rawValue:
                    return await host.qqChannel.sendPush(push)
                default:
                    return .failed("“\(push.channel)” is not a channel Apelin can send through.")
                }
            }
        default:
            return request.fail(ApelinError(.badRequest, "\(request.operation.rawValue) is not a channel operation"))
        }
    }
}

/// Which project a channel's conversations live in.
enum ChannelProjects {
    /// The project's folder name, checked against `Projects/`; nil stays nil
    /// (a temporary chat).
    static func resolve(home: String, name: String?) throws -> String? {
        guard let name else { return nil }
        guard ProjectName.validate(name) == nil, let url = DataFolder(home: home).project(named: name) else {
            throw ApelinError(.badRequest, "“\(name)” is not a project name.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ApelinError(.notFound, "There is no project named “\(name)”.")
        }
        return name
    }
}
