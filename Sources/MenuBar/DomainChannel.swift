import Foundation

// A normal frame carries monotonic time, paired P MHz, E MHz and GPU mW.
// Zero GPU is reserved for the stock handback protocol in ControlSocket.h.
// The connected root peer alone can confirm that the requests were cleared.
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
        try write(frame)
    }
    func observeStock(at time: Double, resume: StockReceipt? = nil) throws {
        let command = resume == nil ? MPDomainPause : MPDomainResume
        try write([UInt64(time * 1e9), UInt64(command), resume?.nanoseconds ?? 0, 0])
    }
    func receiveStock() throws -> StockReceipt? {
        guard connected else { throw ControlError.failure("归还通道未连接") }
        var words: [UInt64] = [0, 0]
        let count = words.withUnsafeMutableBytes { Darwin.recv(peer, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        if count == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) { return nil }
        if count == 0 { return nil } // The terminal outcome arrives through XPC.
        guard count == 16, let receipt = StockReceipt(nanoseconds: words[0], reason: words[1]) else {
            throw ControlError.failure("执行端归还回执不完整")
        }
        return receipt
    }
    private func write(_ frame: [UInt64]) throws {
        guard connected, frame.count == 4 else { throw ControlError.failure("归还通道不可用") }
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
        // XPC 仅传整数。保留旧版的整度表示，小数用微摄氏度，无歧义地校验范围。
        let limits = Protection.monitoredByHelper.map { rule -> Int in
            let limit = c[rule]
            guard limit.enabled else { return 0 }
            return limit.amount == Double(limit.value) ? limit.value : Int((limit.amount * 1e6).rounded())
        }
        // 三域在接电和电池下都可执行。离电专项目标只影响策略选择。
        let flags = 1 | (c.mode == .automatic ? 2 : 0) | (c.automaticReentry ? Int(MPDomainObserveReturns) : 0)
        return ([c[.heartbeat], flags] + limits + [c.lidGuard ? 1 : 0])
            .map { NSNumber(value: $0) }
    }
}
