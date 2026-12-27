import Foundation

/// 降档依据一份 CPU + GPU 反馈以及独立的温度约束。执行器只看可用的档位。
struct Regulation {
    let power: PowerBudget
    let slope: Double
    let heat: Double
    let excess: Double
    let cool: Bool
    let ready: Bool
    let gpu: Double?
    let cpu: Double?
    let partial: Bool

    init(_ history: RollingWindow, _ s: Sample, _ c: Settings, partial: Bool, policy: ActivePolicy? = nil,
         confirmedHot: Bool = false) {
        self.partial = partial
        let window = Double(c[.window])
        let b = PowerBudget(history, config: c, sample: s, policy: policy)
        power = b
        excess = b.confirmedExcess
        var allowRaise = !partial && !b.readOnly.rising
        if let headroom = b.headroom, headroom < Double(c[.wattGap]) {
            allowRaise = false
        }
        gpu = history.average(\.gpu, seconds: min(2, window)) ?? s.gpu
        cpu = history.average(\.cpu, seconds: min(2, window)) ?? s.cpu
        let key: KeyPath<Sample, Double?> = partial ? \.gpuMean : \.temperature
        let complete = history.average(key, seconds: window)
        let past = history.average(key, seconds: window, until: s.time - 2)
        // max(CPU, GPU) 的时间均值必定不低于同时间段的 CPU 均值。
        // 在 GPU 已恢复但窗口里仍有缺样时，连续 CPU 读数只用于判定降档。
        let interruptedGPU = !partial && history.rows.contains {
            s.time - $0.time < window + 2 && $0.waitingForGPU
        }
        let cpuTrend = interruptedGPU && (complete == nil || past == nil)
            && (s.cpuMean ?? 0) >= (s.gpuMean ?? 0)
        let cpuNow = cpuTrend ? history.average(\.cpuMean, seconds: window) : nil
        let cpuBefore = cpuTrend ? history.average(\.cpuMean, seconds: window, until: s.time - 2) : nil
        let recent = complete ?? cpuNow
        let rate: Double
        if let cpuNow, let cpuBefore { rate = (cpuNow - cpuBefore) / 2 }
        else if let complete, let past { rate = (complete - past) / 2 }
        else { rate = 0 }
        slope = min(2, max(-2, rate))
        let thermal = c[.temperature]
        // 已知传感器短缺样恢复后，第一份完整高温读数可以启动持续超标计时，
        // 仍须通过持续时间、读回、在线和独立测温检查。参考温度不进入反馈。
        let verifiedHeat = confirmedHot && c.actuator == .domains && thermal.enabled && !partial
            && s.validCPU == 112 && s.validGPU == 44 && (s.temperature ?? 0) > thermal.amount + 0.35
        let returningHot = thermal.enabled && recent == nil && !partial
            && s.validCPU == 112 && s.validGPU == 44 && (s.temperature ?? 0) > thermal.amount + 0.35
            && history.rows.contains {
                s.time - $0.time < window && ($0.waitingForTemperature || $0.waitingForGPU)
            }
        if thermal.enabled && complete == nil { allowRaise = false }
        ready = verifiedHeat || b.ready && (!thermal.enabled || recent != nil || partial || returningHot || excess > 0)
        if thermal.enabled, let now = s[keyPath: key], recent != nil || returningHot || verifiedHeat {
            let actual = recent.map { 0.6 * $0 + 0.4 * now } ?? now
            let forecast = actual + slope * Double(c[.leadMS]) / 1000
            let error = actual - thermal.amount
            let near = error >= -2.75 && forecast >= thermal.amount + 0.3
            // 降温也有热惯性。预计已能回到目标附近时不继续追降。
            let projected = error + (forecast - actual) * 0.55
            heat = (error > 0.35 && projected > 0.35) || near ? max(0.01, projected) : 0
            if max(recent ?? now, now, forecast) > thermal.amount - Double(c[.tempGap]) { allowRaise = false }
        } else {
            heat = 0
            if thermal.enabled { allowRaise = false }
        }
        cool = allowRaise && ready
    }

    var lowering: Bool { heat > 0 || excess > 0 }
    var reason: String {
        if heat > 0 && excess > 0 { return "均温和功率" }
        if heat > 0 { return "均温或升温趋势" }
        return "CPU + GPU 功率"
    }

    /// 本机 P 核全负载的相对曲线来自 Research/Evidence/p-sweep.csv。
    /// 高频平台不能按 MHz 等比例外推。只用比例挑选首个候选，下一次仍以实测为准。
    private func weight(_ f: Double) -> Double {
        let reference = [7.76, 9.34, 11.43, 13.50, 15.86, 18.79, 21.33, 24.34,
                         26.97, 30.21, 33.82, 37.16, 40.73, 42.32]
        let index = Steps.p.firstIndex(where: { Double($0) >= f }) ?? Steps.p.count - 1
        return reference[min(index, reference.count - 1)]
    }

    func savings(from current: DomainRequest, to next: DomainRequest, sample s: Sample, pendingCPU: Bool) -> Double {
        var result = 0.0
        if !pendingCPU && next.p > 0 && next.p != current.p, let cpu, let f = s.performanceMHz, f > Double(next.p) {
            let ratio = weight(Double(next.p)) / weight(f)
            // 内存流量不会随 CPU 等比例降低。只给可控 CPU 部分计入预期收益。
            let streaming = (power.readOnly.dram ?? 0) > 5 && (gpu ?? 0) < 5
            let scale = streaming ? 0.85 : 1
            result += max(0, cpu * (1 - ratio) * scale)
        }
        if s.feedback?.phase != .readOnly, next.gpu.mW < current.gpu.mW, let gpu {
            result += max(0, gpu - Double(next.gpu.mW) / 1000)
        }
        return result
    }

    // 升档候选可能同时提高两类频率和 GPU 预算。回差已满足时仍需核对这一步
    // 能否放进剩余预算，避免跳过未饱和的 GPU 后反而抬升更昂贵的 CPU 档。
    private func fitsBudget(from current: DomainRequest, to next: DomainRequest,
                            sample s: Sample, margin: Double) -> Bool {
        guard let headroom = power.headroom else { return power.target == nil }
        guard let cpu, let gpu else { return false }
        var increase = 0.0
        if current.p > 0 && next.p > current.p {
            increase += cpu * (weight(Double(next.p)) / weight(Double(current.p)) - 1)
        } else if current.e > 0 && next.e > current.e {
            // E 单独变化时按活跃核数分摊。两者联动时 P 核实测表已包含整组 CPU。
            let e = 4 * max(0, min(1, s.e.active ?? 1))
            let p = 5 * (max(0, s.p0.active ?? 0) + max(0, s.p1.active ?? 0))
            let share = e + p > 0 ? e / (e + p) : 0
            increase += cpu * share * (Double(next.e) / Double(current.e) - 1)
        }
        if s.feedback?.phase != .readOnly, next.gpu.mW > current.gpu.mW {
            let utilization = min(1, gpu * 1000 / Double(current.gpu.mW))
            increase += utilization * Double(next.gpu.mW - current.gpu.mW) / 1000
        }
        return increase + margin <= headroom
    }

    /// 用近期实际 GPU 功率判断哪一档真的会起作用。CPU 和 GPU 的控制量不可直接相加。
    func minimumThermalStep(from current: DomainRequest, to next: DomainRequest,
                            steps: Int, coupled: Bool) -> Bool {
        guard heat > 0 else { return true }
        if coupled {
            if current.p == 0 || current.p > 3096 {
                // 联合负载超温时，首次落在同一条曲线的 2352 / 2352 / 19 W 位置。
                return next.p <= (heat >= 2 ? 2352 : 3096) && next.gpu.mW <= (heat >= 2 ? 19000 : 32000)
            }
            if current.p >= 2868 && slope > 0.4 { return next.p <= 2352 && next.gpu.mW <= 20000 }
            // 温度还在上升时，避免只动一个轻载 E 档，等待下个周期才改变主要热源。
            let rising = slope > 0.15 && current.p >= 2088
            let minimum = rising ? 4 : 1
            return steps >= min(13, max(minimum, Int(ceil(2.2 * heat))))
        }
        if next.p != 0, let cpu, cpu >= (gpu ?? 0) {
            let n = min(4, max(1, Int(ceil(0.75 * heat))))
            let i = Steps.p.firstIndex(of: current.p) ?? 12
            return next.p <= Steps.p[max(0, min(12, i) - n)]
        }
        if let gpu, gpu > 5 {
            let cut = min(13.0, max(1, ceil(6 * heat)))
            return Double(next.gpu.mW) <= max(5, gpu - cut) * 1000
        }
        return true
    }
}

extension Regulation {
    /// 只遍历同一条连续曲线量化后的不同组合。真实负载、原厂低请求和读回决定下一步。
    func candidate(config c: Settings, sample s: Sample, from current: DomainRequest,
                   position: Int?, pendingCPU: Bool = false,
                   previous: PowerBudget? = nil) -> (index: Int, request: DomainRequest)? {
        let table = JointLevels.all
        let top = table.count - 1
        let initial = position ?? top
        let down = lowering
        let start = down ? initial : initial + 1
        let stop = down ? -1 : table.count
        let pMHz = min(s.p0.mhz ?? 0, s.p1.mhz ?? 0)
        let eMHz = s.e.mhz ?? 0
        let hasP = current.p > 0
        let hasE = current.e > 0
        let gpuHeavy = (gpu ?? 0) > 5
        let cpuHeavy = (cpu ?? 1000) >= (gpu ?? 0) * 0.45
        let gpuWritable = s.feedback?.phase != .readOnly
        let needCPU = !gpuWritable || cpuHeavy || (current.gpu.index == 0 && excess > 0)
        let addCPU = down && !partial && needCPU && s.cpuMean != nil && s.cpuPeak != nil
        let askP = hasP || (addCPU && pMHz > Double(Steps.p[0]))
        let askE = hasE || (addCPU && eMHz > Double(Steps.e[0]))
        let margin = Double(c[.powerMargin])
        // 大步降档也会降低内存与供电损耗。按超额占实测功率的比例降低首步增益，
        // 防止把会随负载下降的差额全当成常量。两种口径共用这条响应曲线。
        let fraction = min(1, excess / max(1, power.measured ?? 0))
        let transition = position == nil ? min(1, power.recentBudgetDrop / max(1, excess)) : 0
        let gain = 0.9 - 0.4 * max(fraction, transition * 0.5)
        // 已确认的档位上，超额骤增时用相邻两次的平均值估算降幅。
        // 预算与超标判定仍使用这一帧，偏差缩小时立即按较小值计算。
        var sustained = excess
        if position != nil, !pendingCPU, c[.attack] > 0, let previous, previous.ready,
           previous.confirmedExcess > 0 {
            sustained = min(excess, (excess + previous.confirmedExcess) / 2)
        }
        let wattsNeeded = excess > 0 ? (sustained + margin) * gain : 0
        var best: (Int, DomainRequest)?
        for index in stride(from: start, to: stop, by: down ? -1 : 1) {
            let row = table[index]
            if !hasP && askP && Double(row.p) >= pMHz { continue }
            let next = JointLevels.projected(
                index, cap: c.gpuCap, pActive: askP,
                eActive: hasE || (askE && Double(row.e) <= eMHz))
            guard next != current else { continue }
            let cpuUseful: Bool
            if down {
                cpuUseful = (next.p > 0 && Double(next.p) < (hasP ? Double(current.p) : pMHz))
                    || (next.e > 0 && Double(next.e) < (hasE ? Double(current.e) : eMHz))
            } else {
                cpuUseful = next.p > current.p || next.e > current.e
            }
            let gpuUseful = gpuWritable && c.effectiveGPUChange(from: current.gpu, to: next.gpu, measuredW: s.gpu)
            guard (cpuUseful && !pendingCPU) || gpuUseful else {
                continue
            }
            if !down {
                guard fitsBudget(from: current, to: next, sample: s, margin: margin) else { return nil }
                return (index, next)
            }
            best = (index, next)
            if wattsNeeded > 0, cpu != nil, gpu != nil,
               savings(from: current, to: next, sample: s, pendingCPU: pendingCPU) < wattsNeeded { continue }
            if minimumThermalStep(from: current, to: next, steps: initial - index,
                                  coupled: gpuHeavy && askP && cpuHeavy) {
                return (index, next)
            }
        }
        return best
    }
}
