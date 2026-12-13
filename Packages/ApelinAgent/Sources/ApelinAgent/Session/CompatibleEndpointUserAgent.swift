import Foundation
import KWWKAI

/// 自建/中转 OpenAI 兼容端点的客户端标识。
///
/// 这类中转站按客户端白名单放行请求，缺少可识别标识时会以
/// “仅支持最新版官方编程客户端”为由拒绝。`Minis`、旧版客户端和脚本直连
/// 都不在白名单内；默认的 Codex CLI 身份在白名单内，与官方 Codex 请求的
/// `User-Agent` / `Originator` 一致。只用于自建/中转端点：Codex、Claude、
/// Gemini 等 OAuth/CLI 登录自带强制 UA，绝不改写。
public enum CompatibleEndpointUserAgent {
    /// 与 Codex CLI 一致的客户端标识。白名单按客户端名放行，所以固定取值，
    /// 不随 App 营销版本或系统版本变化。
    public static var `default`: String { "codex_cli_rs" }

    /// 给端点的模型带上标识；模型已有的 User-Agent（不论大小写）原样保留，
    /// 这样调用方显式指定的 UA 仍然优先。`customUserAgent` 非空时用它替代
    /// 默认标识；只有走默认 Codex 身份时才补 `Originator`，自定义 UA 不被
    /// 额外的 Codex 头污染。
    public static func applying(to model: Model, customUserAgent: String? = nil) -> Model {
        var model = model
        var headers = model.headers ?? [:]
        let hasUserAgent = headers.keys.contains { $0.lowercased() == "user-agent" }
        if !hasUserAgent {
            let trimmed = customUserAgent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            headers["User-Agent"] = trimmed.isEmpty ? `default` : trimmed
            if trimmed.isEmpty,
               !headers.keys.contains(where: { $0.lowercased() == "originator" })
            {
                headers["Originator"] = `default`
            }
        }
        model.headers = headers
        return model
    }
}
