import Foundation

/// 已应用的设置与当前供电共同决定目标。面板、采样检查与控制器使用同一份选择逻辑。
struct ActivePolicy {
    let targets: [Rule]
    let machine: Double?
    let cpuGPU: Double?
    let standby: String?
    let waitingForRating: Bool
    let chargerBudget: Double?
    let usesBatteryTarget: Bool
    let scope: PowerScope

    init(_ config: Settings, _ sample: Sample) {
        scope = config.powerScope
        let requested = config.activeTargets
        let onAC = sample.source == "AC"
        let onBattery = sample.source == "battery"
        let acOnly = config.actuator == .system && !onAC
        let batteryTarget = onBattery && requested.contains(.batteryMachine)
        usesBatteryTarget = batteryTarget
        let needsRating = onAC && requested.contains(.adapterMargin)
        let charger: Double?
        if needsRating, let rating = sample.adapter, rating > 0 {
            charger = max(0, Double(rating) - config[.adapterMargin].amount)
        } else {
            charger = nil
        }
        chargerBudget = charger
        waitingForRating = needsRating && charger == nil

        let selected = requested.filter { rule in
            if acOnly { return false }
            switch rule {
            case .batteryMachine: return batteryTarget
            case .machine: return !batteryTarget
            case .adapterMargin: return charger != nil
            default: return true
            }
        }
        targets = selected
        let power = selected.first { $0 == .machine || $0 == .batteryMachine }.map { config[$0].amount }
        if config.powerScope == .machine {
            machine = [power, charger].compactMap { $0 }.min()
            cpuGPU = nil
        } else {
            machine = charger
            cpuGPU = power
        }
        if config.mode == .automatic && selected.isEmpty {
            standby = waitingForRating ? "等待充电器额定功率" : (onBattery ? "离电待命" : "接电待命")
        } else { standby = nil }
    }

    var requiresPower: Bool { machine != nil || cpuGPU != nil }
    var displayTarget: Double? { scope == .machine ? machine : cpuGPU }
    var powerLabel: String {
        if let standby { return standby }
        if let machine, let cpuGPU { return "整机 \(Int(machine)) W · CPU + GPU \(Int(cpuGPU)) W" }
        if let machine { return "整机功耗 \(Int(machine)) W" }
        if let cpuGPU { return "CPU + GPU 功耗 \(Int(cpuGPU)) W" }
        return waitingForRating ? "等待充电器额定功率" : "功耗未设限"
    }

    // 其他负载已含风扇、屏幕、内存、ANE 等全部差额。只扣一次。
    func resolve(outside: Double?) -> Double? {
        guard let machine else { return cpuGPU }
        guard let outside, outside.isFinite, outside >= 0 else { return nil }
        return min(cpuGPU ?? .infinity, max(0, machine - outside))
    }
}


struct ReadOnlyPower {
    var ane: Double?
    var dram: Double?
    var age: Double?
    var rising = false

    /// PMGR 的 mJ 计数分批刷新。在两次发布之间积分，缺失或过期不按零瓦记。
    init(_ rows: [Sample]) {
        guard let now = rows.last?.time else { return }
        let publications = rows.indices.filter { i in
            let s = rows[i]
            return now - s.time <= 13 &&
                ((s.cpuDeltaMJ ?? 0) >= 2000 || (s.aneDeltaMJ ?? 0) >= 1500 || (s.dramDeltaMJ ?? 0) >= 500)
        }
        guard let end = publications.last, now - rows[end].time <= 4,
              let start = publications.last(where: { rows[end].time - rows[$0].time >= 1 }) else { return }
        func average(_ from: Int, _ to: Int, _ key: KeyPath<Sample, Double?>) -> Double? {
            let span = rows[to].time - rows[from].time
            guard (1...5).contains(span) else { return nil }
            var total = 0.0
            for row in rows[(from + 1)...to] {
                guard let n = row[keyPath: key], n >= 0 else { return nil }
                total += n
            }
            let watts = total / (1000 * span)
            return watts < 1000 ? watts : nil
        }
        ane = average(start, end, \.aneDeltaMJ)
        dram = average(start, end, \.dramDeltaMJ)
        if ane != nil || dram != nil { age = now - rows[end].time }
        if let prior = publications.last(where: { rows[start].time - rows[$0].time >= 1 }) {
            let before = [average(prior, start, \.aneDeltaMJ), average(prior, start, \.dramDeltaMJ)]
            rising = zip([ane, dram], before).contains { x, y in
                guard let x, let y else { return false }
                return x - y > 2 && x > y * 1.25
            }
        }
    }
}

extension RollingWindow {
    /// 能量差对应以当前样本结束的区间。缺一项就拒绝该窗口。
    func average(_ key: KeyPath<Sample, Double?>, seconds: Double, until: Double? = nil) -> Double? {
        guard let last, let first = rows.first, seconds > 0 else { return nil }
        let end = until ?? last.time, start = end - seconds
        guard end <= last.time, start >= first.time - 1e-6 else { return nil }
        var total = 0.0
        for i in rows.indices.dropFirst().reversed() {
            let row = rows[i]
            if row.time <= start { break }
            let span = min(row.time, end) - max(start, rows[i - 1].time)
            guard span > 0 else { continue }
            guard let w = row[keyPath: key], w.isFinite else { return nil }
            total += w * span
        }
        return total / seconds
    }

    /// PSTR 比 CPU 与 GPU 能量慢约一至两帧。配对后取按覆盖时间加权的中位数。
    func outsideWatts(lag: Double, endingAt time: Double? = nil) -> Double? {
        let end = time ?? .infinity
        guard let index = rows.lastIndex(where: { (($0.time - end) * 1000).rounded() <= 0 }) else { return nil }
        let last = rows[index]
        guard last.system != nil, last.processorWatts != nil else { return nil }
        var estimates = [(watts: Double, weight: Double)]()
        for i in (0...index).dropFirst().reversed() {
            let row = rows[i]
            if last.time - row.time >= 3 { break }
            guard let w = row.system, let active = row.processorWatts else { break }
            let span = row.time - rows[i - 1].time
            // 窗口边缘只覆盖几微秒的旧帧不能与完整的一秒等权。
            let overlap = row.time - max(last.time - 3, rows[i - 1].time)
            let center = row.time - max(span * 0.5, lag)
            let aligned = average(\.processorWatts, seconds: span, until: center + span * 0.5)
            if let aligned {
                estimates.append((max(0, w - aligned), overlap))
            } else if lag == 0 || (rows.first?.processorWatts.map { abs($0 - active) <= 1 } ?? false) {
                estimates.append((max(0, w - active), overlap))
            }
        }
        guard !estimates.isEmpty else { return nil }
        estimates.sort { $0.watts < $1.watts }
        let half = estimates.reduce(0.0) { $0 + $1.weight } * 0.5
        var covered = 0.0
        for (i, pair) in estimates.enumerated() {
            covered += pair.weight
            if covered == half && i + 1 < estimates.count {
                return (pair.watts + estimates[i + 1].watts) * 0.5
            }
            if covered > half { return pair.watts }
        }
        return nil
    }
}

struct PowerBudget {
    let target: Double?
    let outside: Double?
    let measured: Double?
    let recentBudgetDrop: Double
    let alignmentDelayMS: Int
    let readOnly: ReadOnlyPower
    let ready: Bool

    // 同一预算比较最新能量区间和滚动窗口。可用余量取两者较小值，
    // 避免在负载刚开始时升档，或在任务结束后继续按旧负载降档。
    let latest: Double?

    var aboveTargetNow: Bool {
        guard let target, let latest else { return false }
        return latest > target
    }

    var confirmedExcess: Double {
        guard let target, let measured, let latest else { return 0 }
        return max(0, min(measured, latest) - target)
    }

    var headroom: Double? {
        guard let target, let measured, let latest else { return nil }
        return target - max(measured, latest)
    }

    init(_ window: RollingWindow, config: Settings, sample: Sample, policy: ActivePolicy? = nil) {
        let demand = policy ?? ActivePolicy(config, sample)
        let seconds = Double(config[.window])
        let lag = Double(config[.meterLagMS]) / 1000
        // The paired interval ends before the processor interval by lag minus
        // half the sample period. Do not charge that old interval to a new cap.
        let span = window.rows.dropLast().last.map { sample.time - $0.time } ?? 0
        alignmentDelayMS = demand.machine == nil ? 0 : Int((max(0, lag - 0.5 * span) * 1000).rounded())
        outside = demand.machine == nil ? nil : window.outsideWatts(lag: lag)
        target = demand.resolve(outside: outside)
        // 处理器负载刚上升时，内存和供电损耗也会上升。只缓和第一步，不放宽预算。
        if let target, demand.machine != nil,
           let past = window.outsideWatts(lag: lag, endingAt: sample.time - 3),
           let previous = demand.resolve(outside: past) {
            recentBudgetDrop = max(0, previous - target)
        } else { recentBudgetDrop = 0 }
        latest = sample.processorWatts
        measured = window.average(\.processorWatts, seconds: seconds)
        ready = !demand.requiresPower || (target != nil && measured != nil)
        readOnly = ReadOnlyPower(window.rows)
    }

    var diagnostic: String {
        func fmt(_ x: Double?) -> String { x.map { String(format: "%.2f", $0) } ?? "-" }
        return "cpuGpuW=\(fmt(measured)) budgetW=\(fmt(target)) outsideW=\(fmt(outside))"
            + " latestW=\(fmt(latest)) budgetDropW=\(fmt(recentBudgetDrop)) aneW=\(fmt(readOnly.ane)) dramW=\(fmt(readOnly.dram))"
            + " batchAge=\(fmt(readOnly.age)) rising=\(readOnly.rising)"
    }
}
