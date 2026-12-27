import Foundation

// 在连续时钟上按实际样本间隔加权，边界窗口截短。缺项不补零、不延长旧读数。
struct RollingWindow {
    private(set) var rows: [Sample] = []
    var last: Sample? { rows.last }

    @discardableResult
    mutating func add(_ sample: Sample, maxGap: Int) -> Bool {
        let reset = last.map {
            sample.time <= $0.time || sample.time - $0.time > Double(maxGap) || $0.source != sample.source
        } ?? false
        if reset { rows.removeAll(keepingCapacity: true) }
        rows.append(sample)
        while rows.count > 2, sample.time - rows[1].time > 60 { rows.removeFirst() }
        return reset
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
        case limited = "暂无有效档位"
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
    var budget: PowerBudget?
    enum Recovery { case temperature, coverage, pressure, lowPower, restart }
    var recovery: Recovery?
    var awaitingCoverage = false
    func title(_ config: Settings) -> String {
        config.actuator == .domains ? request.title : config.stepName(step)
    }
    var tag: String { state.rawValue }
}

extension Settings {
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
    private(set) var config: Settings
    private var jointIndex: Int?
    private(set) var step: Int
    private var overSince: Double?
    private var hotConfirmation: Double?
    private var coolSince: Double?
    private var drainSince: Double?
    private var missingSince: Double?
    private var lastTime: Double?
    private var lastMove: Double?
    private var lastCPU: Double?
    private var desired = DomainRequest.stock
    private var ended: String?
    private var isolatedGPU: GPUCap?
    private var awaitingGPU = false
    private var firstRecoveredGPU: Double?
    private var waitingForAck = false
    private var issuedAt = 0.0
    private var acknowledgedAt: Double?
    private var lastChangeWasDown = false
    private var power: PowerBudget?
    private var lastFullGPU: Sample?
    private var cpuCooling: CoolingWindow?
    var waitingForCPUCooling: Bool { cpuCooling != nil }
    private(set) var window = RollingWindow()

    // 等待认证和替换策略时仅重置调节历史，持续放电计时独立于控制方式。
    init(_ config: Settings, initial: Sample, continuing previous: Governor? = nil, waitForCPU: Bool = false,
         confirmedHot: Bool = false) {
        hotConfirmation = confirmedHot ? initial.time : nil
        drainSince = initial.source == "AC" ? previous?.drainSince : nil
        if config.mode == .automatic && config.actuator == .domains &&
            (waitForCPU || previous?.waitingForCPUCooling == true) {
            cpuCooling = CoolingWindow()
        }
        self.config = config
        step = config.maxStep
    }

    // Only the four home-page goals are mutable during an automatic session.
    // Keep the applied joint position, ack, sensor window and all safety timers.
    mutating func retarget(_ draft: Settings) -> Bool {
        guard ended == nil, config.mode == .automatic, draft.mode == .automatic,
              draft.actuator == config.actuator, draft.actuator != .system,
              !draft.returnsToSystem, (try? draft.validated()) != nil else { return false }
        var updated = config
        for key: Rule in [.temperature, .machine, .batteryMachine, .adapterMargin] {
            updated[key] = draft[key]
        }
        guard updated.sameControl(as: draft) else { return false }
        config = updated
        power = nil
        overSince = nil
        coolSince = nil
        return true
    }

    static func canStart(_ s: Sample, _ c: Settings, now: Double) -> String? {
        Protection(c, s).startProblem(now: now)
    }

    private mutating func halt(_ message: String) -> Advice {
        ended = message
        return Advice(state: .blocked, step: step, reason: message, stop: true)
    }

    // 普通调档按毫秒比较，防止 0.99999 秒的定时器间隔被计作还差一整拍。
    // 采样超时、独立监护、热保护和读回核验仍使用原始时钟。
    private func elapsed(_ now: Double, since: Double?, seconds: Int) -> Bool {
        guard let since else { return true }
        return ((now - since) * 1000).rounded() >= Double(seconds * 1000)
    }

    private mutating func move(to next: Int, now: Double) {
        if step != next {
            step = next
            lastMove = now
        }
        overSince = nil
        coolSince = nil
    }

    private mutating func withdraw() {
        if isolatedGPU != nil { firstRecoveredGPU = nil }
        isolatedGPU = nil
        desired = .stock
        jointIndex = nil
        waitingForAck = false
        acknowledgedAt = nil
        step = config.actuator == .system ? config.maxStep : GPUCap.stock.index
        overSince = nil
        coolSince = nil
    }

    private mutating func release(_ message: String, retry: Advice.Recovery? = nil) -> Advice {
        ended = message
        return Advice(state: .safety, step: step, reason: message, stop: true, recovery: retry)
    }

    mutating func update(_ s: Sample) -> Advice {
        defer { hotConfirmation = nil }
        let previous = power
        power = nil
        var action = decide(s, previous: previous)
        action.budget = power
        let waiting = config.mode == .manual && config.actuator == .domains && desired == .stock
        action.request =
            action.stop || waiting
            ? .stock
            : DomainRequest(
                p: desired.p, e: desired.e,
                gpu: config.actuator == .system ? .stock : GPUCap.allCases[step])
        return action
    }

    private mutating func decide(_ s: Sample, previous: PowerBudget?) -> Advice {
        if let ended { return halt(ended) }
        let now = s.time
        if let t = lastTime, now <= t || now - t > Double(config[.maxGap]) { return release("采样间断或时钟异常", retry: .restart) }
        lastTime = now
        // 供电切换只重置跨电源的计时。读数窗口由 RollingWindow 清理。
        // 充电器标称值随时可变，同一供电来源不打断采样与调节。
        if window.add(s, maxGap: config[.maxGap]) {
            lastFullGPU = nil
            overSince = nil
            coolSince = nil
            drainSince = nil
        }
        let protection = Protection(config, s)
        if let event = protection.event(starting: false) {
            let reason = event.description(config)
            switch event {
            case .blocked: return halt(reason)
            case .danger, .unavailable: return release(reason, retry: .restart)
            case .pressure: return release(reason, retry: .pressure)
            case .heat: return release(reason, retry: .temperature)
            case .lowPower: return release(reason, retry: .lowPower)
            }
        }
        // GPU may have recovered while an idle CPU bank was unavailable.
        // Do not allow either CPU cluster until both sensor sets have been
        // complete, changing, and below their margins for the whole window.
        if cpuCooling?.update(protection) == true {
            cpuCooling = nil
            overSince = nil
            coolSince = nil
        }
        if protection.draining {
            let since = drainSince ?? now
            drainSince = since
            if now - since >= Double(config[.drainDelay]) { return release("接电时电池持续放电", retry: .restart) }
        } else { drainSince = nil }

        // 已经接管的 CPU 必须始终完整测温。待命与执行端预检不等于已有写入。
        if config.actuator == .domains && s.hasCPURequest && (s.cpuMean == nil || s.cpuPeak == nil) {
            // An identified idle CPU bank may leave a verified GPU goal in
            // place. The worker can still end the session on its own checks.
            if config.automaticReentry, s.waitingForCPU, desired.gpu != .stock,
               s.matches(desired), protection.coolingGPU != nil, protection.visibleCPUForGPU != nil {
                desired = DomainRequest(gpu: desired.gpu)
                cpuCooling = CoolingWindow()
                waitingForAck = true
                issuedAt = now
                overSince = nil
                coolSince = nil
                return Advice(state: .holding, step: step, reason: "CPU 成组停报，撤回 CPU 上限，保留 GPU 目标")
            }
            return release("受控 CPU 测温不完整", retry: s.waitingForCPU ? .coverage : .restart)
        }
        let plan = protection.plan
        if plan.standby != nil { withdraw() }
        // Only a confirmed, already running CPU cap can survive an unbounded
        // GPU reading. Relinquish AGX through its normal ownership check.
        if config.automaticReentry, config.actuator == .domains, plan.standby == nil,
           isolatedGPU != nil || (s.hasCPURequest && (s.gpuMean == nil || s.gpuPeak == nil)) {
            let current = DomainRequest(p: desired.p, e: desired.e, gpu: GPUCap.allCases[step])
            guard s.hasCPURequest, s.matches(current) else { return halt("分域保护时请求读回不符") }
            guard s.validCPU == 112, s.cpuMean != nil, s.cpuPeak != nil,
                  protection.missing(excludingGPUHeat: true) == nil else {
                return release("分域保护所需读数不完整", retry: .restart)
            }
            coolSince = nil
            if s.validGPU != 44 || s.gpuMean == nil || s.gpuPeak == nil {
                // A fully blind sensor bank is not evidence of a safe package.
                guard s.gpuVisiblePeak != nil || lastFullGPU.map({
                    now - $0.time <= Double(min(config[.missingGrace], config[.maxGap]))
                }) == true else { return release("GPU 测温全部中断", retry: .coverage) }
                firstRecoveredGPU = nil
                if isolatedGPU != nil || !protection.mayHoldGPU(after: lastFullGPU, ownership: .verified) {
                    if isolatedGPU == nil { isolatedGPU = current.gpu }
                    desired.gpu = .stock
                    step = GPUCap.stock.index
                    waitingForAck = false
                    overSince = nil
                    return Advice(state: .holding, step: step, reason: "GPU 测温缺失，仅归还 GPU，保留 CPU 上限", missing: true)
                }
            } else if let saved = isolatedGPU, let mean = s.gpuMean {
                guard let prior = firstRecoveredGPU, prior != mean else {
                    firstRecoveredGPU = mean
                    return Advice(state: .holding, step: step, reason: "CPU 继续受控，等待 GPU 测温刷新", missing: true)
                }
                firstRecoveredGPU = nil
                isolatedGPU = nil
                lastFullGPU = s
                desired.gpu = saved
                step = saved.index
                waitingForAck = true
                issuedAt = now
                lastMove = now
                return Advice(state: .holding, step: step, reason: "GPU 测温已恢复，重新核对 GPU 上限")
            }
        }
        if config.automaticReentry && !s.waitingForGPU &&
            (s.gpuMean == nil || s.gpuPeak == nil) && protection.missing() != nil {
            return release("GPU 测温中断，等待恢复", retry: .coverage)
        }
        if config.mode == .automatic && config.actuator == .domains {
            if s.waitingForGPU {
                if let field = protection.missing(excludingGPUHeat: true) { return release(field + "缺失", retry: .restart) }
                let held = DomainRequest(p: desired.p, e: desired.e, gpu: GPUCap.allCases[step])
                if plan.standby == nil && (s.hasCPURequest || held.gpu != .stock ||
                    (!s.expectsFeedback && s.gpuTarget != GPUCap.stock.mW)) {
                    coolSince = nil
                    let ownership = protection.gpuOwnership(held, awaitingCPU: waitingForAck)
                    guard ownership != .unconfirmed else {
                        return release("GPU 缺样时无法核对已应用的请求")
                    }
                    if protection.mayHoldGPU(after: lastFullGPU, ownership: ownership) {
                        // 缺少温度不影响独立的能量读数。只更新超标计时，保持原档。
                        let budget = PowerBudget(window, config: config, sample: s, policy: plan)
                        power = budget
                        let overPower = budget.confirmedExcess > 0
                        let cpuHot = config[.temperature].enabled && s.validCPU == 112
                            && (s.cpuMean ?? 0) > config[.temperature].amount
                        overSince = cpuHot || overPower ? (overSince ?? now) : nil
                        let reason = ownership == .preparingCPU
                            ? "GPU 短时缺样，保持已核对的 GPU，CPU 仍需通过预检"
                            : "GPU 短时缺样，仅维持已核对的上限"
                        return Advice(state: .holding, step: step, reason: reason, missing: true)
                    }
                    return release("GPU 测温超时或距保护值过近", retry: .coverage)
                }
                // 尚未控制时仅待命。清除尚未完成的请求，等温度真正刷新。
                awaitingGPU = true
                firstRecoveredGPU = nil
                lastFullGPU = nil
                // 温度无效不会使同期能量增量失效。温度窗口仍保留缺口，
                // 已核对原值且 GPU 均温刷新后才能使用各自连续、有效的读数。
            } else if awaitingGPU {
                if s.expectsFeedback && s.feedback == nil {
                    withdraw()
                    return Advice(state: .holding, step: step, reason: "等待执行端确认", awaitingCoverage: true)
                }
                guard s.matches(.stock), s.clusterHold == 0 else { return halt("未能核对原值") }
                guard protection.missing() == nil, s.validGPU == 44, let mean = s.gpuMean, s.gpuPeak != nil else {
                    return release("测温不完整", retry: .restart)
                }
                if let first = firstRecoveredGPU { awaitingGPU = first == mean }
                else { firstRecoveredGPU = mean }
            }
            if s.validGPU == 44, s.gpuMean != nil, s.gpuPeak != nil { lastFullGPU = s }
            if awaitingGPU {
                withdraw()
                return Advice(state: .holding, step: step, reason: "等待 GPU 测温刷新", awaitingCoverage: true)
            }
        }
        if let field = protection.missing() {
            let since = missingSince ?? now
            missingSince = since
            overSince = nil
            coolSince = nil
            if now - since >= Double(config[.missingGrace]) {
                if config.automaticReentry && s.waitingForGPU {
                    return release("GPU 测温超时", retry: .coverage)
                }
                return release(field + "持续缺失", retry: .restart)
            }
            return Advice(state: .holding, step: step, reason: field + "缺失，暂不调节", missing: true)
        }
        missingSince = nil
        if let reason = plan.standby {
            return Advice(state: .holding, step: step, reason: reason)
        }
        if s.waitingForTemperature {
            coolSince = nil
            // Keep heartbeat and existing budgets. No new CPU request from
            // a partial temperature sample, even when a manual cap is set.
            if (config.mode == .manual && config.actuator == .domains)
                || (config.mode == .automatic && config.actuator == .system && !s.canOnlyLower(config))
                || desired.p != 0 || desired.e != 0 {
                overSince = nil
                return Advice(state: .holding, step: step, reason: "等待完整测温")
            }
        }
        if config.actuator == .domains && s.canOnlyLower(config) && (desired.p != 0 || desired.e != 0) {
            return release("CPU 调节期间测温不完整", retry: .restart)
        }
        if config.mode == .manual {
            desired = config.manual
            return Advice(state: .manual, step: step, reason: "按手动档位调节")
        }
        if jointIndex == nil && step > config.maxStep { step = config.maxStep }
        let partial = protection.partialCPU || waitingForCPUCooling
        // Reuse only a verified thermal decision, never a stale power sample or cap.
        let resumeHot = hotConfirmation.map { now >= $0 && now - $0 <= Double(config[.maxGap]) } == true
        let response = Regulation(window, s, config, partial: partial, policy: plan, confirmedHot: resumeHot)
        if resumeHot && response.heat > 0 && !partial && s.validCPU == 112 && s.validGPU == 44 {
            overSince = now - Double(config[.attack])
        }
        power = response.power
        guard response.ready else {
            // 读回新档后，功率窗口与超标计时可以同时积累。这里不能换档，
            // 也不使用预检前、未核对或已经回落的功率确认持续时间。
            let confirming = config.actuator == .domains && acknowledgedAt != nil
                && !waitingForAck && s.matches(desired) && response.power.measured == nil
                && response.power.aboveTargetNow
            overSince = confirming ? (overSince ?? now) : nil
            coolSince = nil
            return Advice(state: .warming, step: step, reason: "等待连续的温度或功率读数")
        }
        if response.cool && protection.temperatureLimit(margin: Double(config[.handbackGap])) != nil {
            coolSince = nil
            return Advice(state: .holding, step: step, reason: "接近保护温度，禁止升档")
        }
        if config.actuator == .domains { return coordinate(s, response, previous: previous) }
        if config.actuator == .gpu && s.feedback?.phase == .readOnly {
            overSince = nil
            coolSince = nil
            return Advice(state: .holding, step: step, reason: "GPU 目标来源待核对，仅观察 GPU")
        }
        var hot = response.lowering ? [response.reason] : []
        var cool = response.cool
        for key in plan.targets where key == .pAbove || key == .eAbove {
            let goal = config[key].amount
            guard let value = window.mean(key, config) else {
                overSince = nil
                coolSince = nil
                return Advice(state: .warming, step: step, reason: "等待完整的 \(config[.window]) 秒数据")
            }
            if value > goal { hot.append(key.field.name) }
            if value > max(0, goal - config.hysteresis(key)) { cool = false }
        }
        let dwell = config[config.actuator == .gpu ? .gpuDwell : .systemDwell]
        let ready = elapsed(now, since: lastMove, seconds: dwell)
        if !hot.isEmpty {
            coolSince = nil
            let since = overSince ?? now
            overSince = since
            let reason = hot.joined(separator: "、")
            if step == 0 { return Advice(state: .floor, step: step, reason: "\(reason)仍超标，请减轻负载") }
            if ready && elapsed(now, since: since, seconds: config[.attack]) {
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
            if ready && elapsed(now, since: since, seconds: config[.release]) {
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
        return Advice(state: .steady, step: step, reason: "滚动均值在目标内")
    }

    private mutating func coordinate(_ s: Sample, _ response: Regulation, previous: PowerBudget?) -> Advice {
        let now = s.time
        let current = DomainRequest(p: desired.p, e: desired.e, gpu: GPUCap.allCases[step])
        let down = response.lowering
        let pendingCPU = waitingForAck && s.clusterHold == 0 && s.cpuPending(current)
        if waitingForAck && !s.matches(current) {
            // CPU 仍在等在线事件。仅当 GPU 已核对且能实际降档时，允许继续收紧。
            guard pendingCPU, down, elapsed(now, since: issuedAt, seconds: config[.gpuDwell]) else {
                return Advice(state: .holding, step: step, reason: pendingCPU ? "CPU 等待在线确认" : "等待执行端确认上次请求")
            }
        } else if waitingForAck {
            waitingForAck = false
            acknowledgedAt = now
            // 启动时有数秒的在线预检。预检中的功率不可归功于尚未生效的 CPU 上限。
            if now - issuedAt > 2 {
                window = RollingWindow()
                window.add(s, maxGap: config[.maxGap])
                lastCPU = now
                overSince = nil
                coolSince = nil
                return Advice(state: .holding, step: step, reason: "已核对，等待新功率窗口")
            }
        }
        if down {
            coolSince = nil
            if overSince == nil { overSince = now }
            if !elapsed(now, since: overSince, seconds: config[.attack]) {
                return Advice(state: .high, step: step, reason: response.reason + "偏高，确认趋势")
            }
        } else {
            overSince = nil
            guard jointIndex != nil, response.cool else {
                coolSince = nil
                return Advice(state: .steady, step: step, reason: response.partial ? "CPU 待测，仅允许 GPU 降档" : "保持当前档位")
            }
            if coolSince == nil { coolSince = now }
            if !elapsed(now, since: coolSince, seconds: config[.release]) {
                return Advice(state: .holding, step: step, reason: "等待持续回落")
            }
        }
        // 读回前的功率属于上一档。纯功率反馈须等换档后的完整窗口，
        // 否则整机表的延迟和上一档的功耗会造成连续追降。独立温控与保护不等待。
        if response.heat == 0, response.power.target != nil, let acknowledgedAt {
            let extra = lastChangeWasDown && down ? response.power.alignmentDelayMS : 0
            if ((now - acknowledgedAt) * 1000).rounded() < Double(config[.window] * 1000 + extra) {
                return Advice(state: .holding, step: step, reason: "等待换档后的完整功率窗口")
            }
        }
        guard let (index, next) = response.candidate(
            config: config, sample: s, from: current, position: jointIndex, pendingCPU: pendingCPU,
            previous: previous)
        else {
            if pendingCPU { return Advice(state: .holding, step: step, reason: "CPU 等待在线确认") }
            if down {
                if power?.target == 0 {
                    return Advice(state: .floor, step: step, reason: "其他负载已用完整机预算")
                }
                if jointIndex == 0 {
                    return Advice(state: .floor, step: step, reason: "已到最低档，当前目标暂不可达")
                }
                let why = response.partial ? "CPU 测温不完整，GPU 已无有效降档" : "等待有调节余量的 CPU 或 GPU"
                return Advice(state: .limited, step: step, reason: why)
            }
            return Advice(state: .holding, step: step, reason: "没有有效的升档")
        }
        let cpuChange = next.p != current.p || next.e != current.e
        let gpuChange = next.gpu != current.gpu
        if (cpuChange && !elapsed(now, since: lastCPU, seconds: config[.cpuDwell]))
            || (gpuChange && !elapsed(now, since: lastMove, seconds: config[.gpuDwell])) {
            return Advice(state: .holding, step: step, reason: "等待换档间隔")
        }
        if cpuChange { lastCPU = now }
        if gpuChange { lastMove = now }
        desired = next
        jointIndex = index
        step = next.gpu.index
        issuedAt = now
        lastChangeWasDown = down
        waitingForAck = true
        overSince = nil
        coolSince = nil
        return Advice(state: down ? .high : .steady, step: step,
                      reason: down ? response.reason + "偏高，降档" : "回落后逐档放宽")
    }
}
