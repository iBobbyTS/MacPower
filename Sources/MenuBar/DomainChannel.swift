import Foundation

// The socket carries only monotonic time, paired P MHz, E MHz and GPU mW.
// A cancelled or late authentication cannot replay queued control commands.
final class DomainChannel {
    private let directory: URL
    let endpoint: String
    private var server: Int32 = -1
    private var peer: Int32 = -1
    private(set) var closed = false
    var connected: Bool { peer >= 0 && !closed }

    init(parent: URL) throws {
        directory = parent.appendingPathComponent("mp-" + UUID().uuidString.prefix(20))
        endpoint = directory.appendingPathComponent("s").path
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        server = MPControlSocket(endpoint, 1)
        if server < 0 {
            close()
            throw ControlError.failure("无法建立本地调节连接")
        }
    }

    func connectIfReady() throws -> Bool {
        if connected { return true }
        guard !closed else { throw ControlError.failure("连接已关闭") }
        peer = MPAcceptHelper(server)
        if peer == -2 { return false }
        guard peer >= 0 else { throw ControlError.failure("无法核对执行端身份") }
        // Only the connected pair is needed now. A later abrupt client exit
        // must not strand a listener pathname or a private directory.
        _ = Darwin.close(server)
        server = -1
        _ = unlink(endpoint)
        _ = rmdir(directory.path)
        return true
    }

    func send(_ target: DomainRequest, sampledAt: Double) throws {
        guard connected, Steps.manualP.contains(target.p), Steps.manualE.contains(target.e),
            GPUCap.allCases.contains(target.gpu)
        else { throw ControlError.failure("请求无效") }
        let frame: [UInt64] = [UInt64(sampledAt * 1e9), UInt64(target.p), UInt64(target.e), UInt64(target.gpu.mW)]
        let ok = frame.withUnsafeBytes { Darwin.write(peer, $0.baseAddress, $0.count) == $0.count }
        if !ok { throw ControlError.failure("执行端连接中断") }
    }

    func close() {
        if closed { return }
        closed = true
        if peer >= 0 { _ = Darwin.close(peer) }
        if server >= 0 || peer < 0 {
            if server >= 0 { _ = Darwin.close(server) }
            _ = unlink(endpoint)
            _ = rmdir(directory.path)
        }
    }
    deinit { close() }

    static func parameters(_ c: Settings) -> [NSNumber] {
        let limits = [Rule.followMean, .followPeak, .battery].map { c[$0].enabled ? c[$0].value : 0 }
        return ([c[.heartbeat], c.supportsBattery ? 1 : 0] + limits + [c.lidGuard ? 1 : 0])
            .map { NSNumber(value: $0) }
    }
}
