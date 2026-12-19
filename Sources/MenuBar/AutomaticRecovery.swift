import Foundation

/// 确认硬件原值后才计入冷却。仅被动跟踪允许沿用同一连接，重启和睡眠会使回执失效。
struct AutomaticRecovery {
    enum Decision: Equatable { case wait, resume, cancel(String) }
    let config: Settings
    let returnedAt: Double
    let powerStandby: Bool
    let receipt: StockReceipt?
    private var last: Double?
    private var belowSince: Double?
    private var firstCPU: Double?
    private var firstGPU: Double?
    private var cpuChanged = false
    private var gpuChanged = false

    private mutating func restartWindow() {
        belowSince = nil
        firstCPU = nil
        firstGPU = nil
        cpuChanged = false
        gpuChanged = false
    }

    init(config: Settings, returnedAt: Double, powerStandby: Bool = false, receipt: StockReceipt? = nil) {
        self.receipt = receipt
        self.config = config
        self.returnedAt = returnedAt
        self.powerStandby = powerStandby
    }

    static func eligible(_ result: Outcome, localEvent: Bool) -> Bool {
        guard result.actuator == .domains, result.returned, let end = result.domainResult else { return false }
        if localEvent && result.verified { return true }
        return [46, 47].contains(end[0]) && result.status == Int32(end[0])
            && result.trace.split(whereSeparator: \.isNewline).last == "domain_status \(end[0])"
    }

    mutating func update(_ s: Sample, at time: Double) -> Decision {
        guard s.time > returnedAt else { return .wait }
        let gap = Double(config[.maxGap])
        let prior = last ?? returnedAt
        guard s.time > prior, s.time - prior <= gap, s.isFresh(at: time, config) else {
            return .cancel("恢复观察期间采样超时")
        }
        last = s.time
        guard s.clusterHold == 0, s.matches(.stock) else {
            return .cancel("原厂读回已变化")
        }
        let protection = Protection(config, s)
        if let event = protection.event(starting: true) {
            if case .lowPower = event { restartWindow(); return .wait }
            if case .heat = event, !powerStandby { restartWindow(); return .wait }
            return .cancel(event.description(config))
        }
        if powerStandby {
            // 低电量模式结束后再校验，绝不写系统电量模式。允许轻载成组停报时回到待命。
            if s.waitingForGPU { return .wait }
            if let problem = protection.startProblem(now: time) { return .cancel(problem) }
            return .resume
        }
        if s.waitingForCPU || s.waitingForGPU {
            restartWindow()
            return .wait
        }
        guard s.validCPU == 112, s.validGPU == 44,
              s.cpuMean != nil, s.cpuPeak != nil, s.gpuMean != nil, s.gpuPeak != nil,
              protection.missing() == nil else { return .cancel("恢复测温或功率读数不完整") }
        if protection.draining || protection.temperatureLimit(margin: Double(config[.handbackGap])) != nil {
            restartWindow()
            return .wait
        }
        if belowSince == nil {
            belowSince = s.time
            firstCPU = s.cpuMean
            firstGPU = s.gpuMean
        }
        // 多次读到同一个 SMC 缓存帧不能证明测温已恢复。
        cpuChanged = cpuChanged || firstCPU != s.cpuMean
        gpuChanged = gpuChanged || firstGPU != s.gpuMean
        guard cpuChanged && gpuChanged else { return .wait }
        // 使用保护值的回差。若要求回到用户设定的 80°C，原厂可能永久无法交回。
        return s.time - (belowSince ?? s.time) >= Double(config[.recoveryDelay]) ? .resume : .wait
    }
}
