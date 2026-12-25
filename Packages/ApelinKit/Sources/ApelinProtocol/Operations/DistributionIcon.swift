import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// The one local filename and repository path a package's icon can take.
/// Shared by the app and the environment worker so neither accepts a path
/// of the other's choice.
public enum DistributionIcon {
    public static let side = 256
    public static let maximumBytes = 1 << 20

    public static func filename(for packageID: String) -> String? {
        let parts = packageID.split(separator: ".", omittingEmptySubsequences: false)
        guard (2 ... 255).contains(packageID.utf8.count),
              parts.allSatisfy({ part in
                  guard let first = part.utf8.first, isAlphanumeric(first) else { return false }
                  return part.utf8.allSatisfy { isAlphanumeric($0) || $0 == 45 || $0 == 43 }
              }),
              let suffix = parts.last, suffix.utf8.count <= 251
        else { return nil }
        return "\(suffix).png"
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (97 ... 122).contains(byte)
    }

    /// Do not let a file claiming to be a PNG start another decoder, or let
    /// an oversized image reach decoding. The first frame must decode fully.
    public static func validatedPNG(_ data: Data) -> CGImage? {
        guard data.count <= maximumBytes,
              data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10] as [UInt8]),
              data.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130] as [UInt8]), // IEND
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.png",
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] as? Int == side,
              properties[kCGImagePropertyPixelHeight] as? Int == side,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == side, image.height == side,
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { return nil }
        return image
    }

    /// The object ID GitHub's Contents API uses, not a hash of the bytes
    /// alone: SHA-1 over the Git blob header and the bytes together.
    public static func blobSHA(_ png: Data) -> String {
        var hash = Insecure.SHA1()
        hash.update(data: Data("blob \(png.count)\0".utf8))
        hash.update(data: png)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Only the app reads the state of a package icon on the linked repository's
/// default branch. This checks that the linked workspace still exists but
/// does not read its checked-out icon or write on GitHub.
public struct DistributionIconStatusRequest: OperationRequest {
    public typealias Response = DistributionIconStatus
    public static let operation = AppOperation.distributionIconStatus
    public var packageID: String

    public init(packageID: String) {
        self.packageID = packageID
    }
}

/// The exact repository, default branch and blob that the app confirms.
/// A nil blob SHA means the path did not exist when it was checked.
public struct DistributionIconStatus: Codable, Sendable, Equatable {
    public var packageID: String
    public var repository: String
    public var branch: String
    public var path: String
    public var blobSHA: String?

    public init(packageID: String, repository: String, branch: String, path: String, blobSHA: String?) {
        self.packageID = packageID
        self.repository = repository
        self.branch = branch
        self.path = path
        self.blobSHA = blobSHA
    }
}

/// The App's confirmed write of one PNG. The worker checks the snapshot and
/// exact image again before it writes, and does not build or change a `.deb`.
public struct DistributionPublishIconRequest: OperationRequest {
    public typealias Response = DistributionIconStatus
    public static let operation = AppOperation.distributionPublishIcon
    public var packageID: String
    public var expected: DistributionIconStatus
    public var image: Data
    public var imageSHA: String

    public init(packageID: String, expected: DistributionIconStatus, image: Data, imageSHA: String) {
        self.packageID = packageID
        self.expected = expected
        self.image = image
        self.imageSHA = imageSHA
    }
}

// 读取和撤回分开建模；读取请求永远不能触发写入。
public struct DistributionInventoryRequest: OperationRequest {
    public typealias Response = [DistributionIconStatus]
    public static let operation = AppOperation.distributionInventory
    public let packageID: String
    public init(packageID: String) { self.packageID = packageID }
}

public struct DistributionWithdrawRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.distributionWithdraw
    public let expected: DistributionIconStatus
    public init(expected: DistributionIconStatus) { self.expected = expected }
}

public extension ApelinService {
    func distributionInventory(packageID: String) async throws -> [DistributionIconStatus] {
        try await send(DistributionInventoryRequest(packageID: packageID))
    }

    func distributionWithdraw(_ expected: DistributionIconStatus) async throws {
        _ = try await send(DistributionWithdrawRequest(expected: expected))
    }

    func distributionIconStatus(packageID: String) async throws -> DistributionIconStatus {
        try await send(DistributionIconStatusRequest(packageID: packageID))
    }

    func distributionPublishIcon(_ request: DistributionPublishIconRequest) async throws -> DistributionIconStatus {
        try await send(request)
    }
}
