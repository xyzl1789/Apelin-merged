import SwiftUI
import Translation
import UIKit

/// 按思考步骤标识缓存翻译结果，避免列表重建行时丢失内容。
enum ChatThoughtTranslation {
    struct State: Equatable {
        /// 已翻译的文本；流式翻译期间逐段替换原文。
        var text: String
        /// 当前是否切回显示原文。
        var showingOriginal: Bool
        var running: Bool
        var failed: Bool
        /// 每次状态改变递增，确保复用行能识别更新。
        var revision: Int
    }

    private static var states: [UUID: State] = [:]
    private static var order: [UUID] = []
    private static let limit = 64

    static func state(for id: UUID) -> State? {
        states[id]
    }

    /// 当前行应显示的文本。
    static func text(for id: UUID, original: String) -> String {
        guard let state = states[id], !state.showingOriginal, !state.text.isEmpty else {
            return original
        }
        return state.text
    }

    /// 尚未翻译时为 0。
    static func revision(for id: UUID) -> Int {
        states[id]?.revision ?? 0
    }

    static func begin(_ id: UUID) {
        let next = (states[id]?.revision ?? 0) + 1
        set(id, State(text: "", showingOriginal: false, running: true, failed: false, revision: next))
    }

    static func setText(_ id: UUID, _ text: String) {
        guard var state = states[id] else { return }
        state.text = text
        state.running = true
        state.failed = false
        state.revision += 1
        states[id] = state
    }

    static func finish(_ id: UUID, failed: Bool) {
        guard var state = states[id] else { return }
        state.running = false
        state.failed = failed
        state.revision += 1
        states[id] = state
    }

    /// 在原文和译文间切换；只有成功得到译文才允许切换。
    static func toggle(_ id: UUID) -> Bool {
        guard var state = states[id], !state.failed, !state.text.isEmpty else { return false }
        state.showingOriginal.toggle()
        state.revision += 1
        states[id] = state
        return true
    }

    private static func set(_ id: UUID, _ state: State) {
        if states[id] == nil {
            order.append(id)
        }
        states[id] = state
        while order.count > limit, let oldest = order.first {
            order.removeFirst()
            states[oldest] = nil
        }
    }
}

/// 按段落翻译完成的思考内容；请求在窗口中的隐形 SwiftUI 宿主里运行，
/// 因此消息行被列表重建时不会取消。
@MainActor
enum ThinkingTranslation {
    /// 翻译到界面所用语言；未指定时采用系统首选语言。
    static var targetCode: String {
        Bundle.main.preferredLocalizations.first ?? "en"
    }

    @available(iOS 18.0, *)
    static var targetLanguage: Locale.Language {
        Locale.Language(identifier: targetCode)
    }

    static func translate(
        _ text: String,
        onChunk: @escaping (String) -> Void,
        onFinish: @escaping (Bool) -> Void,
    ) {
        if #available(iOS 18.0, *) {
            translateWithSystem(text, into: targetLanguage, onChunk: onChunk) { failed in
                if failed {
                    BingTranslation.translate(text, to: targetCode, onChunk: onChunk, onFinish: onFinish)
                } else {
                    onFinish(false)
                }
            }
        } else {
            BingTranslation.translate(text, to: targetCode, onChunk: onChunk, onFinish: onFinish)
        }
    }

    @available(iOS 18.0, *)
    private static func translateWithSystem(
        _ text: String,
        into target: Locale.Language,
        onChunk: @escaping (String) -> Void,
        onFinish: @escaping (Bool) -> Void,
    ) {
        guard let root = rootViewController() else {
            onFinish(true)
            return
        }
        var host: UIHostingController<ThinkingTranslationHost>!
        host = UIHostingController(rootView: ThinkingTranslationHost(
            text: text,
            target: target,
            onChunk: onChunk,
            onFinish: { failed in
                teardown(host: host)
                onFinish(failed)
            },
        ))
        host.view.backgroundColor = .clear
        host.view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        host.view.isUserInteractionEnabled = false
        root.addChild(host)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
    }

    /// 优先按空行切段；过长段落再按行拆分，限制单次翻译输入。
    static func chunks(of text: String, limit: Int = 1200) -> [String] {
        var chunks: [String] = []
        for paragraph in text.components(separatedBy: "\n\n") {
            let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.count <= limit {
                chunks.append(trimmed)
                continue
            }
            var current = ""
            for line in trimmed.components(separatedBy: "\n") {
                if !current.isEmpty, current.count + line.count + 1 > limit {
                    chunks.append(current)
                    current = line
                } else {
                    current = current.isEmpty ? line : current + "\n" + line
                }
            }
            if !current.isEmpty { chunks.append(current) }
        }
        return chunks.isEmpty ? [text] : chunks
    }

    @available(iOS 18.0, *)
    private static func rootViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        var root = window?.rootViewController
        while let presented = root?.presentedViewController { root = presented }
        return root
    }

    @available(iOS 18.0, *)
    private static func teardown(host: UIViewController) {
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
    }
}

/// TranslationSession 只能从 SwiftUI 的 translationTask 获取，使用不可见宿主承载。
@available(iOS 18.0, *)
private struct ThinkingTranslationHost: View {
    let text: String
    let target: Locale.Language
    let onChunk: (String) -> Void
    let onFinish: (Bool) -> Void

    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .translationTask(configuration) { session in
                do {
                    try await session.prepareTranslation()
                    let chunks = ThinkingTranslation.chunks(of: text)
                    var slots = chunks
                    for (index, chunk) in chunks.enumerated() {
                        let response = try await session.translate(chunk)
                        slots[index] = response.targetText
                        onChunk(slots.joined(separator: "\n\n"))
                    }
                    onFinish(false)
                } catch {
                    onFinish(true)
                }
            }
            .onAppear {
                configuration = TranslationSession.Configuration(source: nil, target: target)
            }
    }
}
