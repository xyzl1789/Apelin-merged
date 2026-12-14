import Foundation

struct BuildResourceSample: Equatable {
    var cpuPercent: Double?
    var memoryUsed: UInt64
    var memoryTotal: UInt64

    var memoryFraction: Double {
        guard memoryTotal > 0 else { return 0 }
        return min(1, Double(memoryUsed) / Double(memoryTotal))
    }

    var memoryDescription: String {
        "\(Self.byteCount(memoryUsed)) / \(Self.byteCount(memoryTotal))"
    }

    static func byteCount(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
    }
}

enum BuildResourceMetrics {
    static func cpuPercent(previous: [UInt64], current: [UInt64], idleIndex: Int) -> Double? {
        guard previous.count == current.count, current.indices.contains(idleIndex) else { return nil }
        let deltas = zip(previous, current).map { pair in pair.1 &- pair.0 }
        let total = deltas.reduce(UInt64(0)) { $0 &+ $1 }
        guard total > 0 else { return nil }
        let idle = min(total, deltas[idleIndex])
        return min(100, max(0, Double(total - idle) / Double(total) * 100))
    }

    static func memoryUsed(totalBytes: UInt64, freePages: UInt64, purgeablePages: UInt64, pageSize: UInt64) -> UInt64? {
        guard totalBytes > 0, pageSize > 0 else { return nil }
        let pageLimit = totalBytes / pageSize
        let reclaimablePages = min(pageLimit, freePages &+ purgeablePages)
        let availableBytes = reclaimablePages * pageSize
        return totalBytes - min(totalBytes, availableBytes)
    }

    static func residentMemoryUsed(
        totalBytes: UInt64,
        internalPages: UInt64,
        purgeablePages: UInt64,
        wiredPages: UInt64,
        compressedPages: UInt64,
        pageSize: UInt64,
    ) -> UInt64? {
        guard totalBytes > 0, pageSize > 0 else { return nil }
        let pageLimit = totalBytes / pageSize
        var usedPages = min(internalPages > purgeablePages ? internalPages - purgeablePages : 0, pageLimit)
        usedPages += min(wiredPages, pageLimit - usedPages)
        usedPages += min(compressedPages, pageLimit - usedPages)
        return usedPages * pageSize
    }
}
