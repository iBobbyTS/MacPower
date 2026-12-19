import Foundation

/// 同一帧上的保护判断。调节器负责跨帧计时，执行端还需在实际写入前独立复查。
struct Protection {
    static let temperatures: [Rule] = [.cpuMean, .cpuPeak, .gpuMean, .gpuPeak]
    static let monitoredByHelper: [Rule] = [.cpuMean, .cpuPeak, .battery]

    let settings: Settings
    let sample: Sample
    let plan: ActivePolicy

    init(_ settings: Settings, _ sample: Sample) {
        self.settings = settings
        self.sample = sample
        self.plan = ActivePolicy(settings, sample)
    }

    enum Event {
        case blocked(String)
        case danger(String)
        case heat(Rule)
        case lowPower

        func description(_ settings: Settings) -> String {
            switch self {
            case .blocked(let message), .danger(let message): return message
            case .lowPower: return "系统低电量模式，保留设置待命"
            case .heat(let key): return "\(key.field.name)达到 \(settings[key].display) °C"
            }
        }
    }

    // 采样与原生通知共用同一个判据。仅原厂整机执行器可能自己请求低电量。
    static func systemLimit(thermal: Int, warning: Bool, lowPower: Bool, allowLowPower: Bool) -> Event? {
        if thermal > 0 { return .danger("系统热压力升高") }
        if warning { return .danger("系统正在限制 CPU 性能") }
        if lowPower && !allowLowPower { return .lowPower }
        return nil
    }

    var partialCPU: Bool { sample.waitingForCPU || sample.canOnlyLower(settings) }
    var draining: Bool {
        settings[.drain].enabled && sample.source == "AC"
            && sample.batteryCurrent.map { -$0 >= settings[.drain].amount } == true
    }

    /// 启动、运行、恢复都执行。没有启用的可选测量不作为门禁。
    func event(starting: Bool) -> Event? {
        let c = settings, s = sample
        guard s.supported else { return .blocked("暂时无法获取调节所需的读数") }
        guard s.source == "AC" || s.source == "battery" else { return .blocked("供电来源未知") }
        guard s.batteryPresent == true, !s.batteryFault else { return .blocked("电池状态异常或未知") }
        guard let state = s.thermal, (0...3).contains(state), let low = s.lowPower else {
            return .blocked("电源或热状态缺失")
        }
        let system = Self.systemLimit(thermal: state, warning: s.warning, lowPower: low,
                                      allowLowPower: c.actuator == .system && !starting)
        if case .danger = system { return system }
        if (starting || c.actuator != .domains) && s.fixedConflict {
            return .blocked("CPU 固定请求非零或 P 簇读回缺失")
        }
        guard !c.lidGuard || s.lidClosed == false else { return .blocked("合盖或开盖状态未知") }
        guard let target = s.gpuTarget, s.gpuMax == Int(MPGPUBase) else { return .blocked("GPU 读回不完整") }
        if !low && (starting || c.actuator != .system) && !s.gpuAvailable {
            return .blocked("原厂 GPU 预算或性能限制已变化")
        }
        if (starting || c.actuator == .system) && target != Int(MPGPUBase) {
            return .blocked("已有其他 GPU 目标，不接管")
        }
        if c.mode == .automatic && c.activeTargets.isEmpty { return .blocked("请至少勾选一个自动调整条件") }
        if c.mode == .manual && c.manual == .stock { return .blocked("请至少选择一个非原厂档位") }
        if c.actuator == .domains && ((s.p0Fixed == nil && !s.p0Unpublished)
            || (s.p1Fixed == nil && !s.p1Unpublished)) { return .blocked("P 核请求读回缺失") }
        if c[.batterySpread].enabled, let spread = s.batterySpread, spread >= c[.batterySpread].amount {
            return .danger("电池通道差异过大")
        }
        if c[.battery].enabled, let t = s.batteryMax, t >= c[.battery].amount {
            return .danger("电池最高温度达到 \(c[.battery].display) °C")
        }
        if c[.fanHot].enabled, let a = s.fan0, let b = s.fan1,
           max(s.cpuMean ?? 0, s.gpuMean ?? 0) >= c[.fanHot].amount, min(a,b) < Double(c[.fanMin]) {
            return .danger("均温偏高且风扇转速偏低，检查通风")
        }
        if let key = temperatureLimit() { return .heat(key) }
        return system
    }

    func temperatureLimit(margin: Double = 0) -> Rule? {
        Self.temperatures.first { rule in
            let limit = settings[rule]
            guard limit.enabled else { return false }
            let value: Double?
            switch rule {
            case .cpuPeak: value = sample.cpuPeak ?? sample.visiblePeak
            case .gpuPeak: value = sample.gpuPeak ?? sample.gpuVisiblePeak
            default: value = sample.measurement(rule, settings)
            }
            return value.map { $0 >= limit.amount - margin } == true
        }
    }

    func missing(allowKnownGPU: Bool = false) -> String? {
        let s = sample, c = settings
        if plan.requiresPower && s.processorWatts == nil { return "CPU 或 GPU 功率" }
        var fields = plan.targets + Self.temperatures + [.battery, .batterySpread, .fanHot]
        if s.source == "AC" { fields.append(.drain) }
        for key in fields where c[key].enabled && s.measurement(key,c) == nil {
            if partialCPU && [.temperature, .cpuPeak, .cpuMean, .fanHot].contains(key) { continue }
            if allowKnownGPU && s.waitingForGPU && [.gpuMean, .gpuPeak, .temperature, .fanHot].contains(key) {
                continue
            }
            return c.label(key)
        }
        if c[.fanHot].enabled && (s.fan0 == nil || s.fan1 == nil) { return "双风扇" }
        return nil
    }

    func startProblem(now: Double, allowStandby: Bool = false) -> String? {
        guard sample.isFresh(at: now, settings) else { return "读数已过期" }
        if let cause = event(starting: true) {
            if case .lowPower = cause, allowStandby { return nil }
            return cause.description(settings)
        }
        if settings.actuator == .domains && settings.mode == .manual
            && !sample.waitingForTemperature && sample.canOnlyLower(settings) {
            return "接管前需要完整 CPU 温度"
        }
        if let field = missing() { return "等待" + field + "读数" }
        return nil
    }

    enum GPUOwnership { case verified, preparingCPU, unconfirmed }

    // 双簇和 E 尚在预检时，已生效的 GPU 与待确认的 CPU 分开核对。
    // 执行端也在首次开放 CPU 写入前独立核对 44 路 GPU 传感器。
    func gpuOwnership(_ request: DomainRequest, awaitingCPU: Bool) -> GPUOwnership {
        let s = sample
        if request != .stock && s.matches(request) { return .verified }
        guard awaitingCPU, request.gpu != .stock, s.cpuPending(request),
              s.clusterHold == 0 || s.clusterHold == 1, s.validCPU == 112,
              s.cpuMean != nil, s.cpuPeak != nil else { return .unconfirmed }
        return .preparingCPU
    }

    // 只维持已核对的请求，不能用缺失均温授权升档。
    func mayHoldGPU(after prior: Sample?, ownership: GPUOwnership) -> Bool {
        let s = sample
        let grace = min(settings[.missingGrace], settings[.maxGap])
        guard grace > 0, s.waitingForGPU, let prior, prior.validGPU == 44,
              let oldMean = prior.gpuMean, let oldPeak = prior.gpuPeak,
              let visible = s.gpuVisiblePeak,
              s.time > prior.time, s.time - prior.time <= Double(grace),
              ownership != .unconfirmed, !draining else { return false }
        if ownership == .preparingCPU && prior.hasCPURequest { return false }
        let margin = Double(settings[.handbackGap])
        if temperatureLimit(margin: margin) != nil { return false }
        if settings[.gpuPeak].enabled, max(oldPeak, visible) >= settings[.gpuPeak].amount - margin { return false }
        // 已读到的通道按真实温度求和，只有缺失通道使用采集器上界。
        // 这项证明只用于在短缺样时维持已核对的档位，不能据此升档或恢复。
        if settings[.gpuMean].enabled || settings[.fanHot].enabled {
            guard let bound = s.gpuMeanUpper, bound.isFinite, bound > 0 else { return false }
            if settings[.gpuMean].enabled, max(oldMean, bound) >= settings[.gpuMean].amount - margin {
                return false
            }
            if settings[.fanHot].enabled, bound >= settings[.fanHot].amount,
               min(s.fan0 ?? 0, s.fan1 ?? 0) < Double(settings[.fanMin]) { return false }
        }
        return true
    }
}

extension Sample {
    func isFresh(at now: Double, _ settings: Settings) -> Bool {
        now >= time && now - time <= Double(settings[.maxGap])
    }
}
