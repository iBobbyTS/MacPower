import Foundation

// The worker closes its stream before the supervisor finishes checking
// restoration. Only the signed Helper's final result can confirm that return.
struct DomainPeerEnded: LocalizedError {
    var errorDescription: String? { "执行端连接结束，等待归还核验" }
}

// The reply acknowledges the governor's intent at a particular heartbeat.
// Only an owned reply and a matching live reading indicate a GPU write in force.
struct DomainFeedback: Equatable {
    enum Phase: Int {
        case released, owned, factory, readOnly, following
        var name: String {
            switch self {
            case .released: return "系统控制"
            case .owned: return "已下调"
            case .factory: return "原厂目标更低或相同"
            case .readOnly: return "仅观察"
            case .following: return "跟随中"
            }
        }
    }
    let stamp: UInt64
    let cap: GPUCap
    let phase: Phase
    let restricted: Bool
    let ceilingOnly: Bool
    let generation: UInt32
    var time: Double { Double(stamp) / 1e9 }
    static let tag: UInt64 = 1 << 63

    init?(stamp: UInt64, word: UInt64) {
        let mw = word & 0xfffff
        ceilingOnly = word & (1 << 57) != 0
        guard stamp > 0, word & Self.tag != 0, MPGPUAllowed(mw) != 0,
              let phase = Phase(rawValue: Int((word >> 20) & 15)),
              (phase == .released) == (mw == UInt64(MPGPUBase)),
              (!ceilingOnly || (phase == .released && word & (1 << 24) != 0)),
              (word & ~Self.tag) >> 58 == 0 else { return nil }
        self.stamp = stamp
        cap = GPUCap(mW: Int(mw))
        self.phase = phase
        restricted = word & (1 << 24) != 0
        generation = UInt32(truncatingIfNeeded: word >> 25)
    }
}

// A normal frame carries monotonic time, paired P MHz, E MHz and GPU mW.
// Zero GPU is reserved for the stock handback protocol in ControlSocket.h.
// The connected root peer alone can confirm that the requests were cleared.
final class DomainChannel {
    private let directory: URL
    let endpoint: String
    private var server: Int32 = -1
    private var peer: Int32 = -1
    private var latest: DomainFeedback?
    private var words: [UInt64] = [0, 0]
    private var buffered = 0
    private var sent = [UInt64]()
    private var receipt: StockReceipt?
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
        let command = resume == nil ? MPDomainPause : (resume?.cooling == true ? MPDomainResumeCooling : MPDomainResume)
        try write([UInt64(time * 1e9), UInt64(command), resume?.nanoseconds ?? 0, 0])
    }
    func receiveStock() throws -> StockReceipt? {
        guard connected else { throw ControlError.failure("归还通道未连接") }
        defer { receipt = nil }
        return receipt
    }
    func feedback(at now: Double, maxGap: Int) throws -> DomainFeedback? {
        guard connected else { return nil }
        while true {
            let count = words.withUnsafeMutableBytes {
                Darwin.recv(peer, $0.baseAddress!.advanced(by: buffered), $0.count - buffered, MSG_DONTWAIT)
            }
            if count < 0 && errno == EINTR { continue }
            if count == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) { break }
            if buffered == 0 && (count == 0 || (count < 0 && errno == ECONNRESET)) { throw DomainPeerEnded() }
            guard count > 0 else { throw ControlError.failure("执行端回执不完整") }
            buffered += count
            guard buffered == 16 else { continue }
            buffered = 0
            if words[1] & DomainFeedback.tag != 0 {
                guard sent.first == words[0], let reply = DomainFeedback(stamp: words[0], word: words[1]) else {
                    throw ControlError.failure("执行端反馈与请求不匹配")
                }
                sent.removeFirst()
                latest = reply
            } else {
                guard receipt == nil, let ack = StockReceipt(nanoseconds: words[0], reason: words[1]) else {
                    throw ControlError.failure("执行端归还回执异常")
                }
                receipt = ack
            }
        }
        if let first = sent.first, now - Double(first) / 1e9 > Double(maxGap) {
            throw SessionInterruption("执行端反馈超时")
        }
        guard let latest, now >= latest.time, now - latest.time <= Double(maxGap) else { return nil }
        return latest
    }
    private func write(_ frame: [UInt64]) throws {
        guard connected, frame.count == 4 else { throw ControlError.failure("归还通道不可用") }
        let sentBytes = frame.withUnsafeBytes { Darwin.write(peer, $0.baseAddress, $0.count) }
        if sentBytes < 0 && (errno == EPIPE || errno == ECONNRESET || errno == ENOTCONN) { throw DomainPeerEnded() }
        if sentBytes != 32 { throw ControlError.failure("执行端连接中断") }
        sent.append(frame[0])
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
