import SwiftUI
import Translation
import UIKit

/// 按思考步骤标识缓存翻译结果，避免列表重建行时丢失内容。
@MainActor
enum ChatThoughtTranslation {
    struct State: Equatable {
        /// 已翻译的文本；流式翻译期间逐段替换原文。
        var text: String
        /// 当前是否切回显示原文。
        var showingOriginal: Bool
        var running: Bool
        var failed: Bool
        /// 当前请求的代次；取消或重试后，旧回调不得再写状态。
        var generation: UUID
        /// 每次状态改变递增，确保复用行能识别更新。
        var revision: Int
    }

    private static var states: [UUID: State] = [:]
    private static var operations: [UUID: ThinkingTranslationOperation] = [:]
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

    @discardableResult
    static func begin(_ id: UUID) -> UUID {
        operations.removeValue(forKey: id)?.cancel()
        let generation = UUID()
        let next = (states[id]?.revision ?? 0) + 1
        set(id, State(
            text: "",
            showingOriginal: false,
            running: true,
            failed: false,
            generation: generation,
            revision: next,
        ))
        return generation
    }

    static func attach(_ operation: ThinkingTranslationOperation, to id: UUID, generation: UUID) {
        guard let state = states[id], state.running, state.generation == generation else {
            operation.cancel()
            return
        }
        operations[id] = operation
    }

    @discardableResult
    static func setText(_ id: UUID, generation: UUID, _ text: String) -> Bool {
        guard var state = states[id], state.running, state.generation == generation else { return false }
        state.text = text
        state.failed = false
        state.revision += 1
        states[id] = state
        return true
    }

    @discardableResult
    static func finish(_ id: UUID, generation: UUID, failed: Bool) -> Bool {
        guard var state = states[id], state.running, state.generation == generation else { return false }
        operations.removeValue(forKey: id)?.finish()
        state.running = false
        state.failed = failed
        state.revision += 1
        states[id] = state
        return true
    }

    static func cancel(_ id: UUID) {
        guard var state = states[id], state.running else { return }
        state.generation = UUID()
        state.text = ""
        state.showingOriginal = false
        state.running = false
        state.failed = false
        state.revision += 1
        states[id] = state
        operations.removeValue(forKey: id)?.cancel()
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
            operations.removeValue(forKey: oldest)?.cancel()
            states[oldest] = nil
        }
    }
}

@MainActor
final class ThinkingTranslationOperation {
    private var cancellationHandler: (() -> Void)?
    private(set) var isCancelled = false
    private(set) var isFinished = false

    func setCancellationHandler(_ handler: @escaping () -> Void) {
        if isCancelled {
            handler()
        } else if !isFinished {
            cancellationHandler = handler
        }
    }

    func clearCancellationHandler() {
        guard !isCancelled, !isFinished else { return }
        cancellationHandler = nil
    }

    func cancel() {
        guard !isCancelled, !isFinished else { return }
        isCancelled = true
        let handler = cancellationHandler
        cancellationHandler = nil
        handler?()
    }

    func finish() {
        guard !isCancelled else { return }
        isFinished = true
        cancellationHandler = nil
    }
}

/// 把快速完成的段落合并为有间隔的正文快照，避免每段都完整重排长文本。
@MainActor
final class TranslationProgress {
    private let originalChunks: [String]
    private var translatedChunks: [String?]
    private let onChunk: (String) -> Void
    private var flushTask: Task<Void, Never>?
    private var cancelled = false

    init(chunks: [String], onChunk: @escaping (String) -> Void) {
        originalChunks = chunks
        translatedChunks = Array(repeating: nil, count: chunks.count)
        self.onChunk = onChunk
    }

    func setChunk(_ index: Int, to text: String) {
        guard !cancelled, translatedChunks.indices.contains(index) else { return }
        translatedChunks[index] = text
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
            } catch {
                return
            }
            guard let self, !self.cancelled else { return }
            self.flushTask = nil
            self.emit()
        }
    }

    func finish() {
        guard !cancelled else { return }
        flushTask?.cancel()
        flushTask = nil
        emit()
    }

    func cancel() {
        cancelled = true
        flushTask?.cancel()
        flushTask = nil
    }

    private func emit() {
        guard translatedChunks.contains(where: { $0 != nil }) else { return }
        let snapshot = originalChunks.indices.map { index in
            translatedChunks[index] ?? originalChunks[index]
        }
        onChunk(snapshot.joined(separator: "\n\n"))
    }
}

@MainActor
private final class WeakTranslationHost {
    weak var value: UIViewController?

    func take() -> UIViewController? {
        defer { value = nil }
        return value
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

    @discardableResult
    static func translate(
        _ text: String,
        onChunk: @escaping (String) -> Void,
        onFinish: @escaping (Bool) -> Void,
    ) -> ThinkingTranslationOperation {
        let operation = ThinkingTranslationOperation()
        if #available(iOS 18.0, *) {
            let chunks = Self.chunks(of: text)
            let progress = TranslationProgress(chunks: chunks, onChunk: onChunk)
            translateWithSystem(text, into: targetLanguage, progress: progress, operation: operation) { failed in
                guard !operation.isCancelled else { return }
                if failed {
                    progress.cancel()
                    BingTranslation.translate(
                        text,
                        to: targetCode,
                        operation: operation,
                        onChunk: onChunk,
                        onFinish: onFinish,
                    )
                } else {
                    progress.finish()
                    operation.finish()
                    onFinish(false)
                }
            }
        } else {
            BingTranslation.translate(
                text,
                to: targetCode,
                operation: operation,
                onChunk: onChunk,
                onFinish: onFinish,
            )
        }
        return operation
    }

    @available(iOS 18.0, *)
    private static func translateWithSystem(
        _ text: String,
        into target: Locale.Language,
        progress: TranslationProgress,
        operation: ThinkingTranslationOperation,
        onFinish: @escaping (Bool) -> Void,
    ) {
        guard let root = rootViewController() else {
            onFinish(true)
            return
        }
        let hostReference = WeakTranslationHost()
        let host = UIHostingController(rootView: ThinkingTranslationHost(
            text: text,
            target: target,
            progress: progress,
            onFinish: { failed in
                if let host = hostReference.take() { teardown(host: host) }
                operation.clearCancellationHandler()
                onFinish(failed)
            },
        ))
        hostReference.value = host
        operation.setCancellationHandler {
            progress.cancel()
            if let host = hostReference.take() { teardown(host: host) }
        }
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
    let progress: TranslationProgress
    let onFinish: (Bool) -> Void

    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .translationTask(configuration) { session in
                do {
                    try Task.checkCancellation()
                    try await session.prepareTranslation()
                    let chunks = ThinkingTranslation.chunks(of: text)
                    for (index, chunk) in chunks.enumerated() {
                        try Task.checkCancellation()
                        let response = try await session.translate(chunk)
                        try Task.checkCancellation()
                        progress.setChunk(index, to: response.targetText)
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
