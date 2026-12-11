// 源自 Luros c440cad6527cf8c0ed8834ce7bc82dac0958c478；MIT 许可见 Licenses/LurosAndroid/LICENSE。
import Darwin
import ApelinCore
import QuartzCore
import UIKit

/// Pure-Swift VNC/RFB 3.8 client viewport for QEMU (`127.0.0.1:5900`) and
/// Kernarium VNC servers, streaming framebuffer updates into a `CGImage` layer
/// and forwarding aspect-fit touch pointer & Android hardware key events.
@MainActor
final class AndroidSurfaceViewportView: UIView {
    var onFrameRendered: ((Int, Int, Double) -> Void)?
    var onConnectionStateChanged: ((String) -> Void)?

    private let imageLayer = CALayer()
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var currentSurfaceSize: (w: Int, h: Int) = (540, 1170)

    private var client: VNCClient?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = false
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .linear
        layer.addSublayer(imageLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        client?.stop()
        client = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        CATransaction.commit()
    }

    func startDisplay() {
        guard client == nil else { return }
        let vnc = VNCClient(host: "127.0.0.1", port: 5900)
        vnc.onFrame = { [weak self] data, width, height, fps in
            Task { @MainActor [weak self] in
                self?.applyFrame(data: data, width: width, height: height, fps: fps)
            }
        }
        vnc.onStatus = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.onConnectionStateChanged?(message)
            }
        }
        client = vnc
        vnc.start()
    }

    func stopDisplay() {
        client?.stop()
        client = nil
        imageLayer.contents = nil
    }

    func sendKey(keysym: UInt32) {
        client?.sendKeyPressAndRelease(keysym: keysym)
    }

    private func applyFrame(data: Data, width: Int, height: Int, fps: Double) {
        let expectedBytes = width * height * 4
        guard width > 0, height > 0, data.count >= expectedBytes else { return }
        guard let provider = CGDataProvider(data: data as CFData) else { return }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        if let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.contents = image
            CATransaction.commit()
            currentSurfaceSize = (width, height)
            onFrameRendered?(width, height, fps)
        }
    }

    // MARK: - Touch Pointer Forwarding

    private func aspectFitRect() -> CGRect {
        let w = CGFloat(currentSurfaceSize.w)
        let h = CGFloat(currentSurfaceSize.h)
        guard w > 0, h > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / w, bounds.height / h)
        let rw = w * scale
        let rh = h * scale
        return CGRect(x: (bounds.width - rw) * 0.5, y: (bounds.height - rh) * 0.5, width: rw, height: rh)
    }

    private func sendTouch(_ touches: Set<UITouch>, buttonDown: Bool) {
        guard let touch = touches.first else { return }
        let rect = aspectFitRect()
        let sw = Double(max(1, currentSurfaceSize.w - 1))
        let sh = Double(max(1, currentSurfaceSize.h - 1))
        let pt = touch.location(in: self)
        let nx = min(1.0, max(0.0, Double(pt.x - rect.minX) / Double(max(1, rect.width))))
        let ny = min(1.0, max(0.0, Double(pt.y - rect.minY) / Double(max(1, rect.height))))
        let gx = UInt16((nx * sw).rounded())
        let gy = UInt16((ny * sh).rounded())
        client?.sendPointer(x: gx, y: gy, buttonMask: buttonDown ? 1 : 0)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        sendTouch(touches, buttonDown: true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        sendTouch(touches, buttonDown: true)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        sendTouch(touches, buttonDown: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        sendTouch(touches, buttonDown: false)
    }
}

// MARK: - RFB 3.8 Background Client

private final class VNCClient: @unchecked Sendable {
    var onFrame: ((Data, Int, Int, Double) -> Void)?
    var onStatus: ((String) -> Void)?

    private let host: String
    private let port: UInt16
    private let workerQueue = DispatchQueue(label: "wiki.qaq.apelin.android.vnc.rx", qos: .userInitiated)
    private let sendLock = NSLock()
    private let sendQueue = DispatchQueue(label: "wiki.qaq.apelin.android.vnc.tx", qos: .userInitiated)
    private let stateLock = NSLock()

    private var stopped = false
    private var sockFD: Int32 = -1
    private var fbWidth = 0
    private var fbHeight = 0
    private var pixelBuffer: [UInt8] = []

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    func start() {
        workerQueue.async { [weak self] in
            self?.runLoop()
        }
    }

    func stop() {
        stateLock.lock()
        stopped = true
        if sockFD >= 0 {
            // shutdown 与接收线程 close 共用状态锁，防止在这两步之间复用 fd。
            Darwin.shutdown(sockFD, SHUT_RDWR)
        }
        sockFD = -1
        stateLock.unlock()
    }

    func sendPointer(x: UInt16, y: UInt16, buttonMask: UInt8) {
        let pkt: [UInt8] = [
            5,
            buttonMask,
            UInt8((x >> 8) & 0xFF),
            UInt8(x & 0xFF),
            UInt8((y >> 8) & 0xFF),
            UInt8(y & 0xFF),
        ]
        sendBytes(pkt)
    }

    func sendKeyPressAndRelease(keysym: UInt32) {
        let b0 = UInt8((keysym >> 24) & 0xFF)
        let b1 = UInt8((keysym >> 16) & 0xFF)
        let b2 = UInt8((keysym >> 8) & 0xFF)
        let b3 = UInt8(keysym & 0xFF)
        sendBytes([4, 1, 0, 0, b0, b1, b2, b3])
        sendBytes([4, 0, 0, 0, b0, b1, b2, b3])
    }

    private func isStopped() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    private func runLoop() {
        while !isStopped() {
            onStatus?(String(localized: "Connecting to VM display (127.0.0.1:5900)…"))
            guard let fd = connectTCPLoopback(port: port) else {
                usleep(500_000)
                continue
            }

            stateLock.lock()
            if stopped {
                stateLock.unlock()
                Darwin.close(fd)
                return
            }
            sockFD = fd
            stateLock.unlock()

            do {
                try runSession(fd: fd)
            } catch {
                if !isStopped() {
                    onStatus?("VNC reconnecting: \(error.localizedDescription)")
                }
            }

            sendLock.lock()
            stateLock.lock()
            if sockFD == fd { sockFD = -1 }
            stateLock.unlock()
            Darwin.close(fd)
            sendLock.unlock()

            if !isStopped() {
                usleep(400_000)
            }
        }
    }

    private func connectTCPLoopback(port: UInt16) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private func runSession(fd: Int32) throws {
        // 1. Version handshake
        let srvVer = try readExact(fd: fd, count: 12)
        let verStr = String(decoding: srvVer, as: UTF8.self)
        guard verStr.hasPrefix("RFB ") else {
            throw NSError(domain: "VNC", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid RFB banner"])
        }
        try writeExact(fd: fd, bytes: Array("RFB 003.008\n".utf8))

        // 2. Security negotiation (None = 1)
        let nTypes = Int(try readU8(fd: fd))
        if nTypes == 0 {
            let reasonLen = Int(try readU32BE(fd: fd))
            _ = try readExact(fd: fd, count: min(reasonLen, 4096))
            throw NSError(domain: "VNC", code: 2, userInfo: [NSLocalizedDescriptionKey: "VNC handshake rejected"])
        }
        let secTypes = try readExact(fd: fd, count: nTypes)
        guard secTypes.contains(1) else {
            throw NSError(domain: "VNC", code: 3, userInfo: [NSLocalizedDescriptionKey: "VNC requires unsupported auth"])
        }
        try writeExact(fd: fd, bytes: [1])
        let secResult = try readU32BE(fd: fd)
        guard secResult == 0 else {
            throw NSError(domain: "VNC", code: 4, userInfo: [NSLocalizedDescriptionKey: "VNC security failed"])
        }

        // 3. ClientInit (shared = 1) + ServerInit
        try writeExact(fd: fd, bytes: [1])
        let srvInit = try readExact(fd: fd, count: 24)
        let w = Int(u16BE(srvInit, 0))
        let h = Int(u16BE(srvInit, 2))
        let nameLen = Int(u32BE(srvInit, 20))
        if nameLen > 0 {
            guard nameLen <= 65_536 else { throw POSIXError(.EMSGSIZE) }
            _ = try readExact(fd: fd, count: nameLen)
        }
        try resizeBacking(width: w, height: h)
        onStatus?("VNC connected (\(fbWidth)x\(fbHeight))")

        // 4. SetPixelFormat (32-bit little-endian RGBA8888: R@0, G@8, B@16)
        let setPF: [UInt8] = [
            0, 0, 0, 0,
            32, 24, 0, 1,
            0, 255, 0, 255, 0, 255,
            0, 8, 16,
            0, 0, 0,
        ]
        try writeExact(fd: fd, bytes: setPF)

        // 5. SetEncodings (Raw = 0, CopyRect = 1, DesktopSize = -223)
        let setEnc: [UInt8] = [2, 0, 0, 3]
            + i32BEBytes(0)
            + i32BEBytes(1)
            + i32BEBytes(-223)
        try writeExact(fd: fd, bytes: setEnc)

        var needFull = true
        var lastPresent = DispatchTime.now().uptimeNanoseconds
        var emaFPS = 30.0

        while !isStopped() {
            let reqW = UInt16(clamping: fbWidth)
            let reqH = UInt16(clamping: fbHeight)
            let req: [UInt8] = [
                3,
                needFull ? 0 : 1,
                0, 0, 0, 0,
                UInt8((reqW >> 8) & 0xFF), UInt8(reqW & 0xFF),
                UInt8((reqH >> 8) & 0xFF), UInt8(reqH & 0xFF),
            ]
            needFull = false
            try writeExact(fd: fd, bytes: req)

            // Wait for messages; retry loop keeps timing responsive on idle timeouts.
            var gotFramebuffer = false
            while !gotFramebuffer, !isStopped() {
                let msgType: UInt8
                do {
                    msgType = try readU8(fd: fd)
                } catch let err as NSError where err.domain == NSPOSIXErrorDomain && (err.code == EAGAIN || err.code == EWOULDBLOCK) {
                    continue
                }

                switch msgType {
                case 0: // FramebufferUpdate
                    _ = try readU8(fd: fd)
                    let rectCount = Int(try readU16BE(fd: fd))
                    for _ in 0 ..< rectCount {
                        let hdr = try readExact(fd: fd, count: 12)
                        let rx = Int(u16BE(hdr, 0))
                        let ry = Int(u16BE(hdr, 2))
                        let rw = Int(u16BE(hdr, 4))
                        let rh = Int(u16BE(hdr, 6))
                        let enc = i32BE(hdr, 8)

                        if enc == 0 || enc == 1 {
                            guard rx <= fbWidth, ry <= fbHeight,
                                  rw <= fbWidth - rx, rh <= fbHeight - ry else { throw POSIXError(.EINVAL) }
                        }
                        if enc == 0 { // Raw
                            let byteCount = rw * rh * 4
                            if byteCount > 0 {
                                let raw = try readExact(fd: fd, count: byteCount)
                                blitRaw(raw: raw, rx: rx, ry: ry, rw: rw, rh: rh)
                            }
                        } else if enc == 1 { // CopyRect
                            let cp = try readExact(fd: fd, count: 4)
                            let sx = Int(u16BE(cp, 0))
                            let sy = Int(u16BE(cp, 2))
                            copyRect(sx: sx, sy: sy, dx: rx, dy: ry, rw: rw, rh: rh)
                        } else if enc == -223 { // DesktopSize
                            try resizeBacking(width: rw, height: rh)
                            needFull = true
                        } else {
                            throw NSError(domain: "VNC", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unsupported RFB encoding \(enc)"])
                        }
                    }

                    let now = DispatchTime.now().uptimeNanoseconds
                    let dt = Double(now - lastPresent) / 1_000_000_000.0
                    lastPresent = now
                    if dt > 0.001, dt < 2.0 {
                        let instant = min(120.0, 1.0 / dt)
                        emaFPS = emaFPS * 0.8 + instant * 0.2
                    }
                    let snap = Data(pixelBuffer)
                    onFrame?(snap, fbWidth, fbHeight, emaFPS)
                    gotFramebuffer = true

                case 1: // SetColourMapEntries
                    _ = try readU8(fd: fd)
                    _ = try readU16BE(fd: fd)
                    let nColors = Int(try readU16BE(fd: fd))
                    if nColors > 0 { _ = try readExact(fd: fd, count: nColors * 6) }

                case 2: // Bell
                    break

                case 3: // ServerCutText
                    _ = try readExact(fd: fd, count: 3)
                    let len = Int(try readU32BE(fd: fd))
                    guard len <= 1_048_576 else { throw POSIXError(.EMSGSIZE) }
                    if len > 0 { _ = try readExact(fd: fd, count: len) }

                default:
                    throw NSError(domain: "VNC", code: 6, userInfo: [NSLocalizedDescriptionKey: "Unknown RFB message \(msgType)"])
                }
            }
            usleep(16_000)
        }
    }

    private func resizeBacking(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= 8192, height <= 8192,
              width * height <= 16_777_216 else { throw POSIXError(.EMSGSIZE) }
        fbWidth = width
        fbHeight = height
        pixelBuffer = [UInt8](repeating: 0, count: width * height * 4)
    }

    private func blitRaw(raw: [UInt8], rx: Int, ry: Int, rw: Int, rh: Int) {
        let copyW = min(rw, max(0, fbWidth - rx))
        let copyH = min(rh, max(0, fbHeight - ry))
        guard copyW > 0, copyH > 0 else { return }
        let srcStride = rw * 4
        let dstStride = fbWidth * 4
        let rowBytes = copyW * 4
        pixelBuffer.withUnsafeMutableBytes { dstBuf in
            raw.withUnsafeBytes { srcBuf in
                guard let dp = dstBuf.baseAddress, let sp = srcBuf.baseAddress else { return }
                for row in 0 ..< copyH {
                    let sOff = row * srcStride
                    let dOff = (ry + row) * dstStride + rx * 4
                    memcpy(dp.advanced(by: dOff), sp.advanced(by: sOff), rowBytes)
                }
            }
        }
    }

    private func copyRect(sx: Int, sy: Int, dx: Int, dy: Int, rw: Int, rh: Int) {
        let copyW = min(rw, min(max(0, fbWidth - sx), max(0, fbWidth - dx)))
        let copyH = min(rh, min(max(0, fbHeight - sy), max(0, fbHeight - dy)))
        guard copyW > 0, copyH > 0 else { return }
        let stride = fbWidth * 4
        let rowBytes = copyW * 4
        var scratch = [UInt8](repeating: 0, count: rowBytes * copyH)
        pixelBuffer.withUnsafeMutableBytes { buf in
            scratch.withUnsafeMutableBytes { tmp in
                guard let bp = buf.baseAddress, let tp = tmp.baseAddress else { return }
                for row in 0 ..< copyH {
                    memcpy(tp.advanced(by: row * rowBytes), bp.advanced(by: (sy + row) * stride + sx * 4), rowBytes)
                }
                for row in 0 ..< copyH {
                    memcpy(bp.advanced(by: (dy + row) * stride + dx * 4), tp.advanced(by: row * rowBytes), rowBytes)
                }
            }
        }
    }

    private func sendBytes(_ bytes: [UInt8]) {
        stateLock.lock()
        let fd = sockFD
        stateLock.unlock()
        guard fd >= 0 else { return }
        sendQueue.async { [weak self] in try? self?.writeExact(fd: fd, bytes: bytes) }
    }

    private func readU8(fd: Int32) throws -> UInt8 {
        try readExact(fd: fd, count: 1)[0]
    }

    private func readU16BE(fd: Int32) throws -> UInt16 {
        u16BE(try readExact(fd: fd, count: 2), 0)
    }

    private func readU32BE(fd: Int32) throws -> UInt32 {
        u32BE(try readExact(fd: fd, count: 4), 0)
    }

    private func readExact(fd: Int32, count: Int) throws -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if n > 0 {
                offset += n
            } else if n == 0 {
                throw NSError(domain: "VNC", code: Int(ECONNRESET), userInfo: [NSLocalizedDescriptionKey: "EOF"])
            } else if errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return buf
    }

    private func writeExact(fd: Int32, bytes: [UInt8]) throws {
        sendLock.lock()
        defer { sendLock.unlock() }
        stateLock.lock()
        let active = !stopped && sockFD == fd
        stateLock.unlock()
        guard active else { throw POSIXError(.ECANCELED) }
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
            }
            if n > 0 {
                offset += n
            } else if n < 0, errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private func u16BE(_ b: [UInt8], _ off: Int) -> UInt16 {
        (UInt16(b[off]) << 8) | UInt16(b[off + 1])
    }

    private func u32BE(_ b: [UInt8], _ off: Int) -> UInt32 {
        (UInt32(b[off]) << 24) | (UInt32(b[off + 1]) << 16) | (UInt32(b[off + 2]) << 8) | UInt32(b[off + 3])
    }

    private func i32BE(_ b: [UInt8], _ off: Int) -> Int32 {
        Int32(bitPattern: u32BE(b, off))
    }

    private func i32BEBytes(_ v: Int32) -> [UInt8] {
        let u = UInt32(bitPattern: v)
        return [
            UInt8((u >> 24) & 0xFF),
            UInt8((u >> 16) & 0xFF),
            UInt8((u >> 8) & 0xFF),
            UInt8(u & 0xFF),
        ]
    }
}
