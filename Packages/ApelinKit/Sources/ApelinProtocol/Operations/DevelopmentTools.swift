import Foundation

/// 程序存在即可用。包管理器可能未记录它的版本。
public struct DevelopmentToolRow: Codable, Sendable, Hashable {
    public var packageID: String
    public var program: String
    public var path: String?
    public var version: String?
    public var present: Bool { path != nil }

    public init(packageID: String, program: String, path: String? = nil, version: String? = nil) {
        self.packageID = packageID
        self.program = program
        self.path = path
        self.version = version
    }
}

/// 固定工具列表，客户端不能指定宿主检查的路径或可执行文件。
public struct DevelopmentToolsRequest: OperationRequest {
    public typealias Response = DevelopmentToolsResponse
    public static let operation = AppOperation.developmentTools
    public init() {}
}

public struct DevelopmentToolsResponse: Codable, Sendable, Equatable {
    public var tools: [DevelopmentToolRow]
    public init(tools: [DevelopmentToolRow] = []) { self.tools = tools }
}

public extension ApelinService {
    func developmentTools() async throws -> DevelopmentToolsResponse {
        try await send(DevelopmentToolsRequest())
    }
}
