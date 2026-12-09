import Darwin
import Foundation

/// 宿主与反向执行器共用的有界帧编解码；回归直接编译此生产实现。
enum PluginRPCFraming {
    static let maximumPayload = 16 * 1024 * 1024

    static func readFrame(fd: Int32) -> Data? {
        var header = [UInt8](repeating: 0, count: 4)
        guard readExact(fd: fd, into: &header, count: 4) else { return nil }
        let length = (Int(header[0]) << 24) | (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
        guard length > 0, length <= maximumPayload else { return nil }
        var body = [UInt8](repeating: 0, count: length)
        guard readExact(fd: fd, into: &body, count: length) else { return nil }
        return Data(body)
    }

    @discardableResult
    static func writeFrame(fd: Int32, payload: Data) -> Bool {
        guard !payload.isEmpty, payload.count <= maximumPayload else { return false }
        let len = UInt32(payload.count)
        var framed = Data(capacity: 4 + payload.count)
        framed.append(UInt8((len >> 24) & 0xff))
        framed.append(UInt8((len >> 16) & 0xff))
        framed.append(UInt8((len >> 8) & 0xff))
        framed.append(UInt8(len & 0xff))
        framed.append(payload)
        return framed.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < framed.count {
                let n = write(fd, base.advanced(by: sent), framed.count - sent)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private static func readExact(fd: Int32, into buffer: inout [UInt8], count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = buffer.withUnsafeMutableBytes { raw in
                read(fd, raw.baseAddress!.advanced(by: offset), count - offset)
            }
            if n <= 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += n
        }
        return true
    }
}
