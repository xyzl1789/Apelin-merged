import ApelinCore
import ApelinProject
import Foundation

/// 每个项目自己的版本账本，存在 `Builds/versions/<项目ID>.json`：项目清单里的
/// `package.version` 是作者写下的基础版本，账本记着上一次发出去的版本和哪些构建
/// 已经用过它，于是同一个项目每出一次包，交付的文件名里就是一个更大的版本。
///
/// 为什么不把递增后的版本写回 `apelin-project.json`：那个文件每一处改动都会让
/// 构建与打包摘要变化，Strict 模式下每次构建都要重新批准，项目的 git 历史也会
/// 被构建弄脏。所以递增只体现在包本身和文件名上，作者的基础版本原样留着；作者
/// 自己把版本调高时，账本从那个更高的版本重新开始。
///
/// 账本只在打包完成、摘要复验通过、产物记录写盘之后才提交：构建失败或取消不占号。
public struct BuildVersionLedger: Sendable {
    /// 一次构建要用的版本，还没记进账本。
    public struct Issue: Sendable, Equatable {
        /// 这次构建的生效版本（写进 control、文件名和产物记录）。
        public var version: String
        /// 作者在清单里写的基础版本。
        public var base: String
        /// 这一次构建的配置（Debug／Release）：调试包与发行包各自一条递增链。
        public var configuration: String
        /// 这一次构建的越狱环境：同一轮发行的 roothide 与 rootless 共用一个
        /// 版本号，两个目标都出过包之后才进位。
        public var bootstrap: String
        /// 这次是不是给了一个新版本号（否则是复用同轮另一个目标的）。
        public var isNew: Bool
    }

    struct State: Codable, Equatable, Sendable {
        var version: String
        var base: String
        var configuration: String
        var consumed: [String]
    }

    public let directory: URL

    public init(buildsDirectory: URL) {
        directory = buildsDirectory.appendingPathComponent("versions", isDirectory: true)
    }

    public func url(of projectID: String) -> URL {
        directory.appendingPathComponent("\(projectID).json")
    }

    /// 读这个项目的账本；读不出来时当作还没有，绝不因为一个坏文件卡住构建
    /// （下一次成功打包会把它换掉）。
    func state(of projectID: String) -> State? {
        guard let data = try? Data(contentsOf: url(of: projectID)) else { return nil }
        return try? JSONCoding.decode(State.self, from: data)
    }

    /// 这次构建该用哪个版本：同轮另一个目标已经拿过这个版本就复用，否则在
    /// 账本上的版本基础上进位。只读，不写盘。
    public func issue(
        projectID: String,
        base: String,
        configuration: ConfigurationName,
        bootstrap: Bootstrap
    ) -> Issue {
        let config = configuration.rawValue
        let target = bootstrap.rawValue
        func fresh(_ version: String) -> Issue {
            Issue(version: version, base: base, configuration: config, bootstrap: target, isNew: true)
        }
        guard let state = state(of: projectID), state.base == base, state.configuration == config else {
            // 没有账本，或作者改了基础版本，或换了一种配置：从他的版本重新开始。
            return fresh(base)
        }
        if !state.consumed.contains(target) {
            return Issue(version: state.version, base: base, configuration: config, bootstrap: target, isNew: false)
        }
        return fresh(Self.increment(state.version))
    }

    /// 打包成功之后把这次用的版本记下来。一个写不进去的账本不影响已经做好的包：
    /// 下一个版本号最多重复一次，不会让构建失败。
    public func commit(_ issue: Issue, projectID: String) throws {
        let current = state(of: projectID)
        let sameRun = current.map {
            $0.version == issue.version && $0.base == issue.base && $0.configuration == issue.configuration
        } ?? false
        if sameRun, let current, current.consumed.contains(issue.bootstrap) {
            return
        }
        var consumed = sameRun ? (current?.consumed ?? []) : []
        consumed.append(issue.bootstrap)
        let state = State(
            version: issue.version,
            base: issue.base,
            configuration: issue.configuration,
            consumed: consumed.sorted()
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONCoding.encoder(pretty: true).encode(state).write(to: url(of: projectID), options: .atomic)
    }

    /// 把版本往上抬一格：Debian 修订号是数字就加一（`1.0-1` → `1.0-2`），
    /// 否则末段是数字就加一（`1.0.0` → `1.0.1`，`1.0` → `1.1`），再不然在末尾
    /// 补 `.1`。epoch（`1:`）原样留着。
    static func increment(_ version: String) -> String {
        let epoch: String
        let rest: String
        if let colon = version.firstIndex(of: ":") {
            epoch = String(version[...colon])
            rest = String(version[version.index(after: colon)...])
        } else {
            epoch = ""
            rest = version
        }
        if let dash = rest.lastIndex(of: "-") {
            let revision = rest[rest.index(after: dash)...]
            if !revision.isEmpty, revision.allSatisfy(\.isNumber), let value = Int(revision) {
                return epoch + String(rest[..<dash]) + "-" + String(value + 1)
            }
        }
        var parts = rest.components(separatedBy: ".")
        if let last = parts.last, !last.isEmpty, last.allSatisfy(\.isNumber), let value = Int(last) {
            parts[parts.count - 1] = String(value + 1)
            return epoch + parts.joined(separator: ".")
        }
        return epoch + rest + ".1"
    }
}