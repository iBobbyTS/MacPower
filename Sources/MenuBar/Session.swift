import Foundation

struct Outcome {
    let actuator: Actuator
    let status: Int32
    let trace: String
    let before: PowerModes?
    let after: PowerModes?
    var domainResult: [Int]? {
        let lines = trace.split(whereSeparator: \.isNewline)
        guard actuator == .domains, lines.count >= 2, lines.last?.hasPrefix("domain_status ") == true else {
            return nil
        }
        let parts = lines[lines.count - 2].split(separator: " ")
        guard parts.count == 4, parts[0] == "domain_end", let reason = Int(parts[1]),
            let held = Int(parts[2]), let restored = Int(parts[3])
        else { return nil }
        return [reason, held, restored]
    }
    var returned: Bool {
        let lines = trace.split(whereSeparator: \.isNewline)
        if actuator == .domains {
            if let domainResult { return domainResult[2] == 1 }
            return trace.contains("(-128)")
                || [
                    "domain_status 30", "domain_status 31", "domain_status 11", "domain_status 65",
                    "domain_status 44", "domain_status 66", "domain_status 67",
                ].contains(String(lines.last ?? ""))
        }
        if actuator == .system {
            return before != nil && before == after && (lines.contains("verified") || trace.contains("(-128)"))
        }
        // 非零退出码也可能已完成安全归还。必须核对最后一次读回，避免把错误
        // 路径中的同名日志（例如第二次读回不符）误判为成功。
        guard let last = lines.last, last.hasPrefix("verified ") || last.hasPrefix("unchanged ") else {
            return false
        }
        return last.split(separator: " ").contains(Substring("target=\(MPGPUBase)"))
    }
    var verified: Bool {
        returned && status == 0
            && (actuator != .domains
                || (domainResult?.first == 0 && trace.split(whereSeparator: \.isNewline).last == "domain_status 0"))
    }
    var explanation: String {
        if actuator != .gpu && status == 90 { return "后台服务连接失败，请复核原值和服务签名" }
        if actuator != .gpu && status == 75 { return "后台服务正在处理其他会话，请复核当前设置" }
        if actuator == .domains {
            if verified { return "已核对，应用请求均已撤销" }
            if trace.contains("(-128)") { return "已取消系统授权" }
            if !returned { return "归还未确认，请核对核心簇在线开关和三域读回" }
            if trace.contains("domain_status 44") { return "无法写入控制日志" }
            switch domainResult?.first {
            case 11: return "原始请求或簇在线开关未通过检查"
            case 40: return "无法启动 CLPC 跟踪"
            case 41: return "簇在线或跟踪状态改变，已停止"
            case 42: return "温度、合盖或驻留检查未通过"
            case 43: return "原厂选档缺失或过期"
            case 44: return "控制日志写入失败"
            case 45: return "未能确认双簇在线和连续完整采样"
            case 46: return "CPU 达到跟随保护温度"
            case 47: return "CPU 温度通道暂时停报"
            case 48: return "执行端安全检查超时"
            case Int(MPPlatformPressure): return "系统热压力或性能限制介入"
            case 80: return "执行端心跳超时，独立监护已核对归还"
            case 81: return "执行端异常退出，已停止自动调节"
            case 13: return "驱动未完整接受请求"
            case 16: return "原厂约束变化，已停止调节"
            case 18: return "目标被修改或读回缺失"
            case 23: return "三域心跳超时"
            default: return returned ? "执行端未启动或已撤销" : "归还未确认，请核对三域读回"
            }
        }
        if verified { return actuator == .gpu ? "GPU 原目标已核对" : "接电与电池模式已核对" }
        if actuator == .system {
            if trace.contains("-128") || trace.contains("User canceled") { return "已取消系统授权" }
            if status == 34 || status == 39 { return "模式被外部更改，已停止写入" }
            if before != after { return "模式读回与开始时不同，请检查系统设置" }
            return "接电模式会话异常结束，请核对当前模式"
        }
        switch status {
        case 11, 12, 65, 66: return "执行端未通过设备或起始状态检查"
        case 13: return "GPU 驱动拒绝请求或目标没有生效"
        case 15, 16: return "原厂约束发生变化，已停止调节"
        case 18: return "GPU 目标已被改动或失去读回，不再写入"
        case 19, 20, 22: return "GPU 归还未确认，请检查当前目标"
        case 23: return "心跳超时，已结束调节"
        default: return "GPU 会话异常终止，状态码 \(status)"
        }
    }
}

// 单次用户发起的会话。调用者必须串行发送策略结果。执行端独立检查心跳与请求归属。
struct SessionInterruption: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

protocol SessionDriver: AnyObject {
    var config: Settings { get }
    func updateGoals(from governor: Governor)
    var requiresFeedback: Bool { get }
    func feedback(at time: Double) throws -> DomainFeedback?
    var before: PowerModes? { get }
    var waitingForAuthorization: Bool { get }
    var lastRequest: DomainRequest? { get }
    var lastStep: Int? { get }
    func send(_ advice: Advice, sample: Sample) throws
    func close()
}

struct StockReceipt: Equatable {
    enum Reason: UInt64 { case requested = 0, cpuHot = 46, cpuCoverage = 47, factoryLimit = 49 }
    var cooling = false
    let nanoseconds: UInt64
    let reason: Reason
    var time: Double { Double(nanoseconds) / 1e9 }

    init?(nanoseconds: UInt64, reason: UInt64) {
        guard nanoseconds > 0, let result = Reason(rawValue: reason) else { return nil }
        self.nanoseconds = nanoseconds
        self.reason = result
    }
}

// On a recoverable thermal handback only the event subscription and the
// authenticated connection survive. A receipt cannot authorize a setpoint.
protocol ObservingSession: SessionDriver {
    var supportsObservation: Bool { get }
    func receiveStock() throws -> StockReceipt?
    func observeStock(_ sample: Sample, resume: StockReceipt?) throws
}

final class ControlSession: ObservingSession {
    private(set) var config: Settings
    func updateGoals(from governor: Governor) { config = governor.config }
    let process = Process()
    let before: PowerModes?
    private let command: FileHandle?
    private let channel: ACChannel?
    private var domains: DomainChannel?
    var requiresFeedback: Bool { domains != nil }
    func feedback(at time: Double) throws -> DomainFeedback? {
        try domains?.feedback(at: time, maxGap: config[.maxGap])
    }
    var waitingForAuthorization: Bool { domains?.connected == false }
    private(set) var lastRequest: DomainRequest?
    private(set) var closed = false
    private(set) var lastStep: Int?
    private(set) var changedAt: Double?
    private let output = Pipe()

    init(
        settings: Settings, sample: Sample, gpuExecutable: URL, parent: URL,
        completion: @escaping (Outcome) -> Void
    ) throws {
        let c = try settings.validated()
        let viaHelper = c.actuator == .gpu && HelperService.canFollowGPU
        if let reason = Protection(c, sample, helperGPU: viaHelper).startProblem(now: continuousTime()) {
            throw SessionInterruption(reason)
        }
        config = c
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        var request: (String, String, [NSNumber])?
        let backend: Actuator = viaHelper ? .domains : c.actuator
        switch backend {
        case .domains:
            before = nil
            channel = nil
            command = nil
            let io = try DomainChannel(parent: parent)
            try DiagnosticLog.prepareSession(DiagnosticLog.folder)
            domains = io
            request = ("domains", io.endpoint, DomainChannel.parameters(c))
        case .gpu:
            before = nil
            channel = nil
            command = input.fileHandleForWriting
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw ControlError.failure("无法建立 GPU 管道")
            }
            process.executableURL = gpuExecutable
            process.arguments = [String(c[.heartbeat]), "1"]
        case .system:
            guard let modes = PowerModes.read(), modes.ac != 1 else {
                throw ControlError.failure("未确认接电配置，或已开启低电量模式")
            }
            let signal = try ACChannel(parent: parent)
            channel = signal
            command = nil
            before = modes
            request = ("ac", signal.directory.path, [NSNumber(value: c[.heartbeat]), NSNumber(value: modes.ac)])
            try signal.beat(lowPower: false)
        }
        if let request {
            let original = before
            guard MPRequest(request.0, request.1, request.2, { code, trace in
                let after = c.actuator == .system ? PowerModes.read() : nil
                completion(Outcome(actuator: backend, status: code, trace: trace, before: original, after: after))
            }) else { throw ControlError.failure("无法校验后台服务签名") }
            return
        }
        try process.run()
        let child = process
        let reader = output.fileHandleForReading
        let original = before
        DispatchQueue.global(qos: .utility).async {
            var trace = Data()
            while let next = try? reader.read(upToCount: 8192), !next.isEmpty {
                trace.append(next)
                if trace.count > 16384 { trace = Data(trace.suffix(16384)) }
            }
            child.waitUntilExit()
            let after = c.actuator == .system ? PowerModes.read() : nil
            completion(
                Outcome(
                    actuator: c.actuator, status: child.terminationStatus,
                    trace: String(decoding: trace, as: UTF8.self), before: original, after: after))
        }
    }

    var supportsObservation: Bool {
        config.automaticReentry && domains?.connected == true && !closed
    }
    func receiveStock() throws -> StockReceipt? {
        guard supportsObservation, let domains else { throw ControlError.failure("未连接三域执行端") }
        return try domains.receiveStock()
    }
    func observeStock(_ sample: Sample, resume: StockReceipt?) throws {
        guard supportsObservation, let domains, sample.isFresh(at: continuousTime(), config) else {
            throw ControlError.failure("无法核对观察会话")
        }
        if let resume {
            guard sample.time > resume.time, sample.matches(.stock), sample.clusterHold == 0 else {
                throw ControlError.failure("没有新的原厂读回")
            }
        }
        try domains.observeStock(at: sample.time, resume: resume)
        lastRequest = .stock
        lastStep = GPUCap.stock.index
        changedAt = nil
    }

    func send(_ advice: Advice, sample: Sample) throws {
        let now = continuousTime()
        guard sample.isFresh(at: now, config) else { throw SessionInterruption("样本过期") }
        guard !closed, (command == nil || process.isRunning), !advice.stop,
            (0...config.maxStep).contains(advice.step)
                || (config.mode == .automatic && config.actuator != .system && advice.step == GPUCap.stock.index
                    && (advice.request == .stock || (config.actuator == .domains && advice.missing
                        && advice.request.gpu == .stock && lastRequest?.p == advice.request.p
                        && lastRequest?.e == advice.request.e)))
        else {
            close()
            throw ControlError.failure("会话结束或请求无效")
        }
        if let domains {
            guard try domains.connectIfReady() else { return }
            if lastRequest == nil {
                guard !advice.missing, Protection(config, sample, helperGPU: true).startProblem(now: now) == nil else {
                    throw SessionInterruption("连接后启动条件已变化")
                }
            }
            guard config.actuator != .gpu || (advice.request.p == 0 && advice.request.e == 0) else {
                throw ControlError.failure("仅 GPU 会话不能调整 CPU")
            }
            try domains.send(advice.request, sampledAt: sample.time)
        } else if let command {
            let goal = GPUCap.allCases[advice.step].mW
            let frame: [UInt64] = [clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW), UInt64(goal)]
            try frame.withUnsafeBytes { bytes in try command.write(contentsOf: bytes) }
        } else if let channel {
            try channel.beat(lowPower: advice.step == 0)
        }
        if lastStep != advice.step || lastRequest != advice.request {
            lastRequest = advice.request
            changedAt = now
            lastStep = advice.step
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        domains?.close()
        try? command?.close()
        channel?.close()
    }

    deinit { close() }
}
