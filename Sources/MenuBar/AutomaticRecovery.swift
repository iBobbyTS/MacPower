import Foundation

/// N 次重试占用 N+1 个观察周期，最密集的连续失败至少多等一个周期。
/// 只记录实际发起的恢复。时间自然过期，长时间运行不会用完全部机会。
struct RecoveryCadence {
    private var attempts: [Double] = []

    func earliest(_ config: Settings) -> Double {
        let limit = config[.retryLimit]
        guard limit > 0, attempts.count >= limit else { return 0 }
        return attempts[attempts.count - limit] + Double((limit + 1) * config[.recoveryDelay])
    }

    mutating func resumed(at time: Double, config: Settings) {
        attempts.append(time)
        attempts = Array(attempts.suffix(config[.retryLimit]))
    }
}

/// 确认硬件原值后才计入冷却。仅被动跟踪允许沿用同一连接，重启和睡眠会使回执失效。
struct AutomaticRecovery {
    enum Decision: Equatable { case wait, resume, disconnect(String), cancel(String) }
    let config: Settings
    let returnedAt: Double
    let powerStandby: Bool
    let receipt: StockReceipt?
    let earliestRetry: Double
    private var last: Double?
    private var hotStart: (time: Double, mean: Double)?
    private(set) var reducingHeat = false
    private var full = CoolingWindow()
    private var graphics = CoolingWindow()
    private(set) var cpuPending = false
    private var generation: UInt32?
    private(set) var waitingForFactory = false
    private(set) var waitingForReadings = false
    private(set) var rateLimited = false
    private(set) var obstacle: String?

    private mutating func restartWindow() {
        hotStart = nil
        reducingHeat = false
        full = CoolingWindow()
        graphics = CoolingWindow()
        cpuPending = false
    }

    init(config: Settings, returnedAt: Double, powerStandby: Bool = false, receipt: StockReceipt? = nil,
         cadence: RecoveryCadence = RecoveryCadence()) {
        self.receipt = receipt
        self.config = config
        self.returnedAt = returnedAt
        self.powerStandby = powerStandby
        // A verified pause keeps the same healthy worker. Only new worker
        // attempts consume the restart budget.
        earliestRetry = powerStandby || receipt != nil ? 0 : cadence.earliest(config)
        waitingForFactory = receipt?.reason == .factoryLimit
    }

    static func eligible(_ result: Outcome, localEvent: Bool) -> Bool {
        if localEvent && result.actuator != .system && result.verified { return true }
        if result.actuator == .gpu { return result.returned && [16, 23].contains(result.status) }
        guard result.actuator == .domains, result.returned, let end = result.domainResult else { return false }
        // 80 is reserved for a missed heartbeat. A signal, crash or unconfirmed
        // worker must not restart. Require a verified, previously active session.
        if end[0] == 80 && end[1] != 1 { return false }
        // 16/23 and 40–43 require a new subscription and full preflight.
        // Mismatched ownership, driver faults, audit failure and crashes stay terminal.
        return [16, 23, 40, 41, 42, 43, 45, 46, 47, 48, 80, Int(MPPlatformPressure)].contains(end[0]) && result.status == Int32(end[0])
            && result.trace.split(whereSeparator: \.isNewline).last == "domain_status \(end[0])"
    }

    mutating func interrupted(_ reason: String? = nil) {
        restartWindow()
        obstacle = reason
        rateLimited = false
    }

    mutating func update(_ s: Sample, at time: Double, helperGPU: Bool = false) -> Decision {
        guard s.time > returnedAt else { return .wait }
        let gap = Double(config[.maxGap])
        let prior = last ?? returnedAt
        guard s.time > prior, s.time - prior <= gap, s.isFresh(at: time, config) else {
            if s.time > prior { last = s.time }
            interrupted("恢复观察期间采样超时")
            return receipt == nil ? .wait : .disconnect("恢复观察期间采样超时")
        }
        last = s.time
        obstacle = nil
        guard !s.hasCPURequest, s.clusterHold == nil || s.clusterHold == 0 else {
            return .cancel("原厂读回已变化")
        }
        guard s.clusterHold == 0, !s.fixedConflict, (s.gpuTarget ?? 0) > 0 else {
            interrupted("等待原厂读回")
            return .wait
        }
        waitingForReadings = false
        rateLimited = false
        let protection = Protection(config, s, helperGPU: s.expectsFeedback || helperGPU)
        // A dark wake with the lid closed cannot authorize a new session.
        if powerStandby && config.lidGuard && s.lidClosed != false { return .wait }
        if let event = protection.event(starting: true) {
            switch event {
            case .lowPower, .pressure, .heat, .unavailable, .danger:
                interrupted(event.description(config))
                if case .danger = event, receipt != nil { return .disconnect(event.description(config)) }
                return .wait
            case .blocked: return .cancel(event.description(config))
            }
        }
        if let receipt, s.expectsFeedback || receipt.reason == .factoryLimit {
            // A receipt can arrive asynchronously between heartbeats. Wait for
            // an observation taken after the release, not the former cap's ack.
            guard let feedback = s.feedback, feedback.time > receipt.time,
                  feedback.phase == .released, feedback.cap == .stock else {
                restartWindow()
                return .wait
            }
            if generation != feedback.generation { restartWindow() }
            generation = feedback.generation
            waitingForFactory = feedback.restricted
            if waitingForFactory && !feedback.ceilingOnly { restartWindow(); return .wait }
        } else if !s.matches(.stock) && (receipt != nil || (config.actuator != .domains && !helperGPU)) {
            return .cancel("原厂读回已变化")
        }
        if powerStandby {
            // 低电量模式结束后再校验，绝不写系统电量模式。允许轻载成组停报时回到待命。
            if s.waitingForGPU || protection.missing() != nil { waitingForReadings = true; return .wait }
            if let problem = protection.startProblem(now: time) { interrupted(problem); return .wait }
            return .resume
        }
        // 只对已知 CPU 成组停报分开计时。完整窗口尚未通过时，即使 GPU
        // 可以恢复，也要在后续调节中单独拦截 P、E 请求。
        // A cooling margin is necessary to relax caps, but waiting for stock
        // cooling can starve a lower temperature target under continuous load.
        // All hard limits, factory restrictions and receipt checks ran above.
        reducingHeat = false
        if config.actuator == .domains, config[.temperature].enabled,
           s.validGPU == 44, s.gpuPeak != nil, protection.coolingCPU != nil,
           let mean = s.temperature, mean > config[.temperature].amount,
           !protection.draining, protection.missing() == nil {
            if let first = hotStart {
                reducingHeat = mean != first.mean && s.time - first.time >= Double(config[.attack])
            } else { hotStart = (s.time, mean) }
        } else { hotStart = nil }
        if waitingForFactory && !reducingHeat {
            full = CoolingWindow()
            graphics = CoolingWindow()
            return .wait
        }
        let ready = full.update(protection) || reducingHeat
        let gpuReady = graphics.update(protection, gpuOnly: true)
        waitingForReadings = s.validGPU != 44 || protection.visibleCPUForGPU == nil || protection.missing() != nil
        guard ready || (s.waitingForCPU && gpuReady) else { return .wait }
        cpuPending = !ready && config.actuator == .domains
        rateLimited = s.time < earliestRetry
        return rateLimited ? .wait : .resume
    }
}
