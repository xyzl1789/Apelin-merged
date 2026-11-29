import AuthenticationServices
import UIKit

/// 系统授权浏览器；普通登录可复用 Safari，会话隔离时不借用已有 Cookie。
/// 登录由设备码、轮询或本地回调结束，等待的自定义 scheme 不接收凭据。
/// 隔离会话启动失败时不得退回共享 Safari，以免添加账号再次复用旧身份。
final class SignInBrowser: NSObject {
    @objc dynamic var onClosedByUser: (() -> Void)?
    @objc dynamic var onFailedToStart: (() -> Void)?
    private let isolatedSession: Bool
    @objc private dynamic weak var anchor: UIView?
    @objc private dynamic var session: ASWebAuthenticationSession?

    /// Presents over `anchor`'s window.
    init(anchor: UIView, isolatedSession: Bool = false) {
        self.anchor = anchor
        self.isolatedSession = isolatedSession
    }

    @objc dynamic func open(_ page: URL) {
        close()
        var session: ASWebAuthenticationSession?
        session = ASWebAuthenticationSession(url: page, callbackURLScheme: "apelin-sign-in") { [weak self] _, _ in
            // closed here on purpose, the session is already let go
            guard let self, let current = session, self.session === current else { return }
            self.session = nil
            onClosedByUser?()
        }
        guard let session else { return }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = isolatedSession
        self.session = session
        if !session.start() {
            self.session = nil
            if isolatedSession { onFailedToStart?() }
            else { UIApplication.shared.open(page) }
        }
    }

    /// Let go first, then cancel: the session's own completion then knows
    /// it was closed from here.
    @objc dynamic func close() {
        let session = session
        self.session = nil
        session?.cancel()
    }
}

extension SignInBrowser: ASWebAuthenticationPresentationContextProviding {
    @objc dynamic func presentationAnchor(for _: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor?.window ?? ASPresentationAnchor()
    }
}
