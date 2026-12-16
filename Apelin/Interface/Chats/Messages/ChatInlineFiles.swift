import ApelinProtocol
import Foundation

/// 模型在回复正文里写的 `![描述](文件.png)`、`[文件](报告.md)` 引用：
/// 指向会话目录内文件的，解析成消息附件，走现有的相册与文件卡片管线；
/// http(s) 等外链、锚点与代码块里的引用都不算。
enum ChatInlineFiles {
    /// 扫描正文，返回每处文件引用与其在文本里的 NSRange（供移除）。
    /// 逐行扫，跳过围栏代码块；行内代码里的引用不算。既收 `![描述](文件)`
    /// 也收 `[文件](报告.md)`——预览是所有文件的，纯文本的 `[..](..)`
    /// 引用也会被解析成附件并从正文移除。
    static func imageReferences(in text: String) -> [(range: NSRange, path: String)] {
        var results: [(range: NSRange, path: String)] = []
        var fence: (marker: Character, count: Int)?
        var offset = 0
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let marker = trimmed.first
            let count = marker.map { value in trimmed.prefix(while: { $0 == value }).count } ?? 0
            if let current = fence {
                if marker == current.marker, count >= current.count,
                   trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty {
                    fence = nil
                }
            } else if (marker == "`" || marker == "~"), count >= 3 {
                fence = (marker!, count)
            } else {
                let ns = line as NSString
                var position = 0
                while position < ns.length {
                    let character = ns.character(at: position)
                    if character == 0x5C { position += 2; continue }
                    if character == 0x60 {
                        let start = position
                        while position < ns.length, ns.character(at: position) == 0x60 { position += 1 }
                        let delimiter = ns.substring(with: NSRange(location: start, length: position - start))
                        var scan = position
                        while scan < ns.length {
                            let close = ns.range(of: delimiter, range: NSRange(location: scan, length: ns.length - scan))
                            guard close.location != NSNotFound else { break }
                            let end = NSMaxRange(close)
                            if (close.location == 0 || ns.character(at: close.location - 1) != 0x60),
                               (end == ns.length || ns.character(at: end) != 0x60) {
                                position = end
                                break
                            }
                            scan = end
                        }
                        continue
                    }
                    guard character == 0x5B, let reference = reference(in: ns, at: position) else {
                        position += 1
                        continue
                    }
                    position = NSMaxRange(reference.range)
                    if let path = localPath(reference.destination) {
                        results.append((NSRange(location: offset + reference.range.location, length: reference.range.length), path))
                    }
                }
            }
            offset += (line as NSString).length + 1
        }
        return results
    }

    /// 从当前位置读取完整链接；外链也消耗其范围，继续寻找后面的本地交付。
    private static func reference(in text: NSString, at start: Int) -> (range: NSRange, destination: String)? {
        var cursor = start + 1
        var depth = 1
        while cursor < text.length {
            let value = text.character(at: cursor)
            if value == 0x5C { cursor += 2; continue }
            if value == 0x5B { depth += 1 }
            if value == 0x5D { depth -= 1 }
            cursor += 1
            if depth == 0 { break }
        }
        guard depth == 0, cursor < text.length, text.character(at: cursor) == 0x28 else { return nil }
        cursor += 1
        let destinationStart = cursor
        let angled = cursor < text.length && text.character(at: cursor) == 0x3C
        depth = 1
        while cursor < text.length {
            let value = text.character(at: cursor)
            if value == 0x5C { cursor += 2; continue }
            if angled {
                if value == 0x3E {
                    guard cursor + 1 < text.length, text.character(at: cursor + 1) == 0x29 else { return nil }
                    cursor += 1
                    break
                }
            } else {
                if value == 0x28 { depth += 1 }
                if value == 0x29 { depth -= 1 }
                if depth == 0 { break }
            }
            cursor += 1
        }
        guard cursor < text.length else { return nil }
        let destination = text.substring(with: NSRange(location: destinationStart, length: cursor - destinationStart))
        let image = start > 0 && text.character(at: start - 1) == 0x21
            && (start < 2 || text.character(at: start - 2) != 0x5C)
        let begin = image ? start - 1 : start
        return (NSRange(location: begin, length: cursor + 1 - begin), destination)
    }

    private static func localPath(_ destination: String) -> String? {
        var path = destination.trimmingCharacters(in: .whitespaces)
        if path.hasPrefix("<"), path.hasSuffix(">") { path = String(path.dropFirst().dropLast()) }
        // 只还原 Markdown 转义，不把普通路径中的反斜杠当目录分隔符。
        for character in ["\\", "(", ")", "[", "]", "<", ">", " "] {
            path = path.replacingOccurrences(of: "\\" + character, with: character)
        }
        path = path.removingPercentEncoding ?? path
        guard !path.isEmpty, !path.contains("\0"), !path.hasPrefix("#"), !path.hasPrefix("//"),
              URLComponents(string: path)?.scheme == nil else { return nil }
        return path
    }

    /// 引用的扩展名是不是系统可直接显示的图片（PNG/JPG/GIF/WebP/SVG 等）。
    static func isImagePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        let imageExts = ["png", "jpg", "jpeg", "gif", "webp", "svg", "heic", "heif", "bmp", "tiff", "ico"]
        return imageExts.contains(ext)
    }

    /// 真正该落成文档卡片的纯文本文件：markdown、代码、数据格式这些
    /// 直接把开头几行当预览比 Quick Look 缩略图更有用。目录、无扩展名
    /// 的文件不算——它们照样走缩略图预览。
    static func isTextPath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        let textExts = [
            "md", "markdown", "txt", "text", "log", "csv", "tsv", "json", "yaml", "yml", "toml",
            "xml", "plist", "entitlements", "html", "htm", "css", "js", "ts", "jsx", "tsx",
            "swift", "m", "mm", "h", "hpp", "c", "cpp", "py", "rb", "go", "rs", "java",
            "kt", "sh", "bash", "zsh", "fish", "sql", "lua", "php", "ini", "conf", "diff", "patch",
        ]
        return textExts.contains(ext)
    }

    /// 把正文里已解析成附件的图片引用整条移除（连同行尾换行），
    /// 避免相册下面再出现一行死路径；留下的连续空行合并掉。
    static func removingImageReferences(_ text: String, ranges: [NSRange]) -> String {
        guard !ranges.isEmpty else { return text }
        let ns = NSMutableAttributedString(string: text)
        for range in ranges.sorted(by: { $0.location > $1.location }) {
            guard range.location != NSNotFound, NSMaxRange(range) <= ns.length else { continue }
            var deletion = range
            if NSMaxRange(range) < ns.length, (ns.string as NSString).character(at: NSMaxRange(range)) == 0x0A {
                deletion.length += 1
            }
            ns.deleteCharacters(in: deletion)
        }
        var result = ns.string
        while result.contains("\n\n\n") {
            result = result.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        if result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ""
        }
        // 引用常在段落结尾：收掉尾部的空行与空白。
        return result.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\r"))
    }
}
