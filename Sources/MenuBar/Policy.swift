import Foundation

// 在连续时钟上按实际样本间隔加权，边界窗口截短。缺项不补零、不延长旧读数。
struct RollingWindow {
    private(set) var rows: [Sample] = []
    var last: Sample? { rows.last }

    mutating func add(_ sample: Sample, maxGap: Int) {
        if let last,
            sample.time <= last.time || sample.time - last.time > Double(maxGap)
                || last.source != sample.source || last.adapter != sample.adapter
        {
            rows.removeAll(keepingCapacity: true)
        }
        rows.append(sample)
        while rows.count > 2, sample.time - rows[1].time > 60 { rows.removeFirst() }
    }

    func mean(_ rule: Rule, _ settings: Settings) -> Double? {
        let seconds = Double(settings[.window])
        guard let end = last?.time, let first = rows.first, end - first.time + 1e-6 >= seconds else {
            return nil
        }
        let start = end - seconds
        var total = 0.0
        for index in (1..<rows.count).reversed() {
            let entry = rows[index]
            if entry.time <= start { break }
            guard let value = entry.measurement(rule, settings) else { return nil }
            total += value * (entry.time - max(start, rows[index - 1].time))
        }
        return total / seconds
    }
}

struct Advice {
    enum State: String {
        case warming = "采集中"
        case steady = "目标内"
        case high = "超出目标"
        case floor = "已到最低档"
        case safety = "保护退出"
        case holding = "保持"
        case blocked = "已暂停"
        case manual = "手动"
    }
    var state: State
    var step: Int
    var reason: String
    var stop: Bool = false
    var missing = false
    var request = DomainRequest.stock
    func title(_ config: Settings) -> String {
        config.actuator == .domains ? request.title : config.stepName(step)
    }
    var tag: String { state.rawValue }
}

extension Settings {
    func machineBudget(_ sample: Sample) -> Double? {
        let targets = targets(for: sample)
        if targets.contains(.adapterMargin), threshold(.adapterMargin, sample: sample) == nil { return nil }
        return targets.filter { $0 == .machine || $0 == .batteryMachine || $0 == .adapterMargin }
            .compactMap { threshold($0, sample: sample) }.min()
    }
    func threshold(_ rule: Rule, sample: Sample) -> Double? {
        if rule == .batteryMachine && sample.source != "battery" { return nil }
        guard rule == .adapterMargin else { return Double(self[rule].value) }
        guard sample.source == "AC", let rating = sample.adapter, rating > self[rule].value else { return nil }
        return Double(rating - self[rule].value)
    }
    // 只改变 GPU 的候选档共用这一判据。使用本次未舍入的能耗读数，不把缺样当零。
    func effectiveGPUChange(from current: GPUCap, to candidate: GPUCap, measuredW: Double?) -> Bool {
        guard let watts = measuredW, watts.isFinite, watts >= 0 else { return false }
        if candidate.mW < current.mW { return Double(candidate.mW) / 1000 < watts }
        return candidate.mW > current.mW && watts >= Double(current.mW * self[.gpuRaisePercent]) / 100_000
    }

    func hysteresis(_ rule: Rule) -> Double {
        switch rule {
        case .temperature: return Double(self[.tempGap])
        case .eAbove, .pAbove: return Double(self[.activityGap])
        default: return Double(self[.wattGap])
        }
    }
}

struct Governor {
    let config: Settings
    private var supply: Sample
    private var jointIndex: Int?
    private(set) var step: Int
    private var overSince: Double?
    private var coolSince: Double?
    private var drainSince: Double?
    private var missingSince: Double?
    private var lastTime: Double?
    private var lastMove: Double?
    private var lastCPU: Double?
    private var desired = DomainRequest.stock
    private var ended: String?
    private(set) var window = RollingWindow()

    // 等待认证和替换策略时仅重置调节历史，持续放电计时独立于控制方式。
    init(_ config: Settings, initial: Sample, continuing previous: Governor? = nil) {
        drainSince = previous?.drainSince
        self.config = config
        supply = initial
        step = config.maxStep
    }

    static func restriction(_ s: Sample, _ c: Settings, starting: Bool) -> String? {
        guard s.supported else { return "暂时无法获取调节所需的读数" }
        guard s.source == "AC" || (s.source == "battery" && c.supportsBattery) else {
            return s.source == "battery" && c.mode == .automatic && c.actuator != .system
                ? "离电时请勾选离电整机功率" : "需要接入电源"
        }
        guard s.batteryPresent == true, !s.batteryFault else { return "电池状态异常或未知" }
        guard let state = s.thermal, (0...3).contains(state), s.lowPower != nil else {
            return "电源或热状态缺失"
        }
        guard (!starting && c.actuator == .domains) || !s.fixedConflict else { return "CPU 固定请求非零或 P 簇读回缺失" }
        guard !c.lidGuard || s.lidClosed == false else { return "合盖或开盖状态未知" }
        guard let target = s.gpuTarget, s.gpuMax == Int(MPGPUBase) else { return "GPU 读回不完整" }
        if starting || c.actuator != .system {
            guard s.lowPower == false else { return s.source == "battery" ? "请先将电池模式设为自动" : "系统已开启低电量模式" }
            guard state == 0, !s.warning else {
                return state > 0 ? "系统热压力为\(s.thermalName)，请稍后再试" : "系统正在限制性能，请稍后再试"
            }
            guard s.gpuAvailable else { return "原厂 GPU 预算或性能限制已变化" }
        }
        if starting || c.actuator == .system {
            guard target == Int(MPGPUBase) else { return "已有其他 GPU 目标，不接管" }
        }
        if c.targets(for: s).contains(.adapterMargin) && c.threshold(.adapterMargin, sample: s) == nil
            && (starting || !c.supportsBattery || s.adapter != nil)
        {
            return "适配器瓦数未知或预留过大"
        }
        if c.mode == .automatic && c.activeTargets.isEmpty { return "请至少勾选一个自动调整条件" }
        if c.mode == .manual && c.manual == .stock { return "请至少选择一个非原厂档位" }
        if c.actuator == .domains && ((s.p0Fixed == nil && !s.p0Unpublished) || (s.p1Fixed == nil && !s.p1Unpublished)) { return "P 核请求读回缺失" }
        return nil
    }

    static func missing(_ s: Sample, _ c: Settings) -> String? {
        let partial = s.waitingForTemperature || s.canOnlyLower(c)
        var fields = c.targets(for: s) + [.cpuPeak, .gpuPeak, .battery, .batterySpread, .fanHot]
        if s.source == "AC" { fields.append(.drain) }
        for key in fields
        where c[key].enabled && s.measurement(key, c) == nil {
            if partial && [.temperature, .cpuPeak, .fanHot].contains(key) { continue }
            return key.field.name
        }
        if c[.fanHot].enabled && (s.fan0 == nil || s.fan1 == nil) { return "双风扇" }
        return nil
    }

    static func canStart(_ s: Sample, _ c: Settings, now: Double) -> String? {
        guard now >= s.time, now - s.time <= Double(c[.maxGap]) else { return "读数已过期" }
        if let reason = restriction(s, c, starting: true) { return reason }
        var probe = Governor(c, initial: s)
        if let reason = probe.protect(s) { return reason }
        if c.actuator == .domains && c.mode == .manual && !s.waitingForTemperature && s.canOnlyLower(c) { return "接管前需要完整 CPU 温度" }
        if let field = missing(s, c) { return "等待" + field + "读数" }
        if c[.batterySpread].enabled, let spread = s.batterySpread,
            spread >= Double(c[.batterySpread].value)
        {
            return "电池通道差异过大"
        }
        return nil
    }

    private mutating func halt(_ message: String) -> Advice {
        ended = message
        return Advice(state: .blocked, step: step, reason: message, stop: true)
    }

    private mutating func move(to next: Int, now: Double) {
        if step != next {
            step = next
            lastMove = now
        }
        overSince = nil
        coolSince = nil
    }

    private mutating func protect(_ s: Sample) -> String? {
        if let state = s.thermal, state > 0 || s.warning { return "原厂热压力或 CPU 限制" }
        for rule: Rule in [.cpuPeak, .gpuPeak, .battery] where config[rule].enabled {
            let value =
                rule == .cpuPeak ? (s.cpuPeak ?? s.visiblePeak) : s.measurement(rule, config)
            if let value, value >= Double(config[rule].value) {
                return "\(rule.field.name)达到 \(config[rule].value) °C"
            }
        }
        // 缺样时可见最高温只作为提前降档的单向证据，绝不代替健康的温度均值。
        let fanRisk = s.temperature ?? max(s.visiblePeak ?? 0, s.gpuMean ?? 0)
        if config[.fanHot].enabled, let a = s.fan0, let b = s.fan1,
            fanRisk >= Double(config[.fanHot].value), min(a, b) < Double(config[.fanMin])
        {
            return "均温偏高且风扇转速偏低，检查通风"
        }
        if s.source == "AC", config[.drain].enabled, let current = s.batteryCurrent,
            -current >= Double(config[.drain].value)
        {
            let since = drainSince ?? s.time
            drainSince = since
            if s.time - since >= Double(config[.drainDelay]) { return "接电时电池持续放电" }
        } else {
            drainSince = nil
        }
        return nil
    }

    mutating func update(_ s: Sample) -> Advice {
        var action = decide(s)
        let waiting = config.mode == .manual && config.actuator == .domains && desired == .stock
        action.request =
            action.stop || waiting
            ? .stock
            : DomainRequest(
                p: desired.p, e: desired.e,
                gpu: config.actuator == .system ? .stock : GPUCap.allCases[step])
        return action
    }

    private mutating func decide(_ s: Sample) -> Advice {
        if let ended { return halt(ended) }
        let now = s.time
        if let t = lastTime, now <= t || now - t > Double(config[.maxGap]) { return halt("采样间断或时钟异常") }
        lastTime = now
        if s.source != supply.source || s.adapter != supply.adapter {
            guard config.permitsTransition(from: supply, to: s) else { return halt("供电条件变化") }
            supply = s
            window = RollingWindow()
            overSince = nil
            coolSince = nil
            drainSince = nil
        }
        if let reason = Self.restriction(s, config, starting: false) { return halt(reason) }
        if config[.batterySpread].enabled, let spread = s.batterySpread,
            spread >= Double(config[.batterySpread].value)
        {
            return halt("电池通道差异过大，读数失去可信度")
        }
        if let reason = protect(s) {
            ended = reason
            return Advice(state: .safety, step: step, reason: reason, stop: true)
        }
        // The helper independently enforces continuous coverage once armed.
        // Do not mistake a pending command during warmup for a CPU write.
        if config.actuator == .domains && s.hasCPURequest && (s.cpuMean == nil || s.cpuPeak == nil) {
            return halt("受控 CPU 测温不完整")
        }
        let targets = config.targets(for: s)
        let awaitingAdapter = targets.contains(.adapterMargin) && s.adapter == nil
        if config.mode == .automatic && (targets.isEmpty || awaitingAdapter) {
            // 仅离电目标时，接电期间撤销全部自定义请求，保留已应用的会话。
            desired = .stock
            jointIndex = nil
            step = GPUCap.stock.index
            overSince = nil
            coolSince = nil
        }
        window.add(s, maxGap: config[.maxGap])
        if let field = Self.missing(s, config) {
            let since = missingSince ?? now
            missingSince = since
            overSince = nil
            coolSince = nil
            if now - since >= Double(config[.missingGrace]) { return halt(field + "持续缺失") }
            return Advice(state: .holding, step: step, reason: field + "缺失，暂不调节", missing: true)
        }
        missingSince = nil
        if s.waitingForTemperature {
            coolSince = nil
            // Keep heartbeat and existing budgets. No new CPU request from
            // a partial temperature sample, even when a manual cap is set.
            if (config.mode == .manual && config.actuator == .domains)
                || (config.mode == .automatic && (!s.canOnlyLower(config) || desired.p != 0 || desired.e != 0)) {
                overSince = nil
                return Advice(state: .holding, step: step, reason: "等待完整测温")
            }
        }
        if config.actuator == .domains && s.canOnlyLower(config) && (desired.p != 0 || desired.e != 0) {
            return halt("CPU 调节期间测温不完整")
        }
        if config.mode == .manual {
            desired = config.manual
            return Advice(state: .manual, step: step, reason: "按手动档位调节")
        }
        if targets.isEmpty || awaitingAdapter {
            return Advice(state: .holding, step: step, reason: awaitingAdapter ? "等待充电器额定功率" : "接电待命")
        }
        if jointIndex == nil && step > config.maxStep { step = config.maxStep }
        var partial = s.canOnlyLower(config)
        var hot: [String] = []
        var cool = true
        for key in targets {
            guard let value = window.mean(key, config), let goal = config.threshold(key, sample: s) else {
                if key == .temperature,
                    let initial = window.rows.first, now - initial.time >= Double(config[.window]),
                    window.rows.contains(where: {
                        now - $0.time < Double(config[.window]) && ($0.waitingForTemperature || $0.canOnlyLower(config))
                    })
                {
                    partial = true
                    continue
                }
                overSince = nil
                coolSince = nil
                return Advice(state: .warming, step: step, reason: "等待完整的 \(config[.window]) 秒数据")
            }
            if value > goal { hot.append(key == .adapterMargin ? "适配器预算" : key.field.name) }
            if value > max(0, goal - config.hysteresis(key)) { cool = false }
        }
        if config.actuator == .domains {
            return coordinate(s, hot: hot, cool: cool, partial: partial)
        }
        let dwell = Double(config[config.actuator == .gpu ? .gpuDwell : .systemDwell])
        let ready = now - (lastMove ?? -Double.infinity) >= dwell
        if !hot.isEmpty {
            coolSince = nil
            let since = overSince ?? now
            overSince = since
            let reason = hot.joined(separator: "、")
            if step == 0 { return Advice(state: .floor, step: step, reason: "\(reason)仍超标，请减轻负载") }
            if ready && now - since >= Double(config[.attack]) {
                if config.actuator == .gpu {
                    let caps = GPUCap.allCases
                    guard
                        let next = caps[..<step].lastIndex(where: {
                            config.effectiveGPUChange(from: caps[step], to: $0, measuredW: s.gpu)
                        })
                    else {
                        return Advice(state: .holding, step: step, reason: "当前没有可压低实测功耗的 GPU 档位")
                    }
                    move(to: next, now: now)
                } else {
                    move(to: step - 1, now: now)
                }
                return Advice(state: .high, step: step, reason: "\(reason)超标，降档")
            }
            return Advice(state: .high, step: step, reason: "\(reason)超标，等待持续时间或换档间隔")
        }
        overSince = nil
        if partial {
            coolSince = nil
            return Advice(state: .holding, step: step, reason: "CPU 温度不完整，保持或降档，不升档")
        }
        let ceiling = config.actuator == .gpu ? min(config.maxStep, GPUCap.stock.index - 1) : config.maxStep
        if step < ceiling {
            if !cool {
                coolSince = nil
                return Advice(state: .holding, step: step, reason: "未低于回差，保持当前档")
            }
            let since = coolSince ?? now
            coolSince = since
            if ready && now - since >= Double(config[.release]) {
                if config.actuator == .gpu
                    && !config.effectiveGPUChange(
                        from: GPUCap.allCases[step], to: GPUCap.allCases[step + 1], measuredW: s.gpu)
                {
                    return Advice(state: .holding, step: step, reason: "GPU 预算尚有余量")
                }
                move(to: step + 1, now: now)
                return Advice(state: .steady, step: step, reason: "持续低于目标，放宽一档")
            }
            return Advice(state: .holding, step: step, reason: "等待持续回落和换档间隔")
        }
        coolSince = nil
        return Advice(
            state: targets.isEmpty ? .manual : .steady, step: step,
            reason: targets.isEmpty ? "按手动上限运行" : "滚动均值在目标内")
    }

    private mutating func coordinate(_ s: Sample, hot: [String], cool: Bool, partial: Bool) -> Advice {
        let now = s.time
        let lowering = !hot.isEmpty
        let reason = hot.joined(separator: "、")
        if lowering {
            coolSince = nil
            if overSince == nil { overSince = now }
            if now - (overSince ?? now) < Double(config[.attack]) {
                return Advice(state: .high, step: step, reason: reason + "超标，等待持续时间")
            }
        } else {
            overSince = nil
            guard jointIndex != nil, cool, !partial else {
                coolSince = nil
                return Advice(state: .holding, step: step, reason: partial ? "测温不完整，不升档" : "保持当前档位")
            }
            if coolSince == nil { coolSince = now }
            if now - (coolSince ?? now) < Double(config[.release]) {
                return Advice(state: .holding, step: step, reason: "等待持续回落")
            }
        }

        // 首次降档以可见频率约束入口，避免首帧反向升频。没有活跃率门槛。
        // 已介入的簇之后只沿表移动，轻载和回升均不直接清零。
        let pFrequency = min(s.p0.mhz ?? 0, s.p1.mhz ?? 0)
        let eFrequency = s.e.mhz ?? 0
        let engageP = lowering && !partial && pFrequency >= Double(Steps.p[0])
        let engageE = lowering && !partial && eFrequency >= Double(Steps.e[0])
        let current = DomainRequest(p: desired.p, e: desired.e, gpu: GPUCap.allCases[step])
        let table = JointLevels.all
        // 降档时也检查当前行，首帧缺少频率读数的簇可在最低档加入。
        let start = jointIndex.map { lowering ? $0 : $0 + 1 } ?? (table.count - 1)
        let end = lowering ? -1 : table.count
        var skippedGPU = false
        for index in stride(from: start, to: end, by: lowering ? -1 : 1) {
            let row = table[index]
            if jointIndex == nil {
                if engageP && Double(row.p) >= pFrequency && row.p > Steps.p[0] { continue }
                if engageE && Double(row.e) > eFrequency { continue }
            }
            let next = JointLevels.projected(
                index, cap: config.gpuCap,
                pActive: current.p != 0 || (engageP && Double(row.p) <= pFrequency),
                eActive: current.e != 0 || (engageE && Double(row.e) <= eFrequency))
            if next == current { continue }
            let cpuChange = next.p != current.p || next.e != current.e
            let gpuChange = next.gpu != current.gpu
            // 从原厂开始时，0 表示自动，不能把相同实测频率的固定请求算作降频。
            let cpuEffective =
                lowering
                ? ((next.p > 0 && Double(next.p) < (current.p == 0 ? pFrequency : Double(current.p)))
                    || (next.e > 0 && Double(next.e) < (current.e == 0 ? eFrequency : Double(current.e))))
                : (next.p > current.p || next.e > current.e)
            guard
                cpuEffective
                    || config.effectiveGPUChange(
                        from: current.gpu, to: next.gpu, measuredW: s.gpu)
            else {
                skippedGPU = skippedGPU || gpuChange
                continue
            }
            if (cpuChange && now - (lastCPU ?? -.infinity) < Double(config[.cpuDwell]))
                || (gpuChange && now - (lastMove ?? -.infinity) < Double(config[.gpuDwell]))
            {
                return Advice(state: .holding, step: step, reason: "等待换档间隔")
            }
            if cpuChange { lastCPU = now }
            if gpuChange { lastMove = now }
            desired = next
            jointIndex = index
            step = next.gpu.index
            overSince = nil
            coolSince = nil
            return Advice(
                state: lowering ? .high : .steady, step: step,
                reason: lowering ? reason + "超标，联合降档" : "持续回落，联合升档")
        }
        if skippedGPU {
            return Advice(
                state: .holding, step: step,
                reason: lowering
                    ? "无有效降档，等待 GPU 功耗或 CPU 频率变化" : "GPU 预算尚有余量")
        }
        return Advice(
            state: lowering ? .floor : .steady, step: step,
            reason: lowering ? "已到最低可用档" : "已到最高可用档")
    }
}
