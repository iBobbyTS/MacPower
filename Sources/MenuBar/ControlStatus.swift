import Foundation

enum Indicator: String, CaseIterable {
    case idle = "未控制"
    case applied = "调节生效"
    case yielded = "系统接管"
}

// 颜色只来自本会话对硬件状态的观察，启动按钮、模拟决策和单独的超温读数不染色。
struct ControlStatus {
    private(set) var holding = false
    private(set) var systemReason: String?
    var indicator: Indicator { systemReason != nil ? .yielded : (holding ? .applied : .idle) }

    mutating func observe(_ sample: Sample, domains: DomainRequest) {
        let previous = holding
        holding = sample.supported && domains != .stock && sample.matches(domains)
        if (previous || holding)
            && (sample.lowPower == true || sample.warning || (sample.thermal ?? 0) > 0 || sample.lowerGPUConstraint)
        {
            markYield("原厂限制介入", confirmed: true)
        }
    }
    mutating func observe(_ sample: Sample, actuator: Actuator, requested step: Int) {
        let wasHolding = holding
        guard sample.supported else {
            holding = false
            return
        }
        if actuator == .system {
            // 自己申请的低电量模式会产生低 PPM 读数，这本身不是接管。
            holding = step == 0 && sample.lowPower == true
            if (wasHolding || holding) && sample.warning { markYield("系统发出热警告或 CPU 限制", confirmed: wasHolding) }
            return
        }
        guard GPUCap.allCases.indices.contains(step) else {
            holding = false
            return
        }
        let requested = GPUCap.allCases[step]
        holding = requested != .stock && sample.gpuTarget == requested.mW
        if holding || wasHolding {
            if sample.lowPower == true {
                markYield("系统进入低电量模式", confirmed: wasHolding)
            } else if let thermal = sample.thermal, thermal > 0 || sample.warning {
                markYield("系统热压力或性能限制触发退让", confirmed: wasHolding)
            } else if sample.lowerGPUConstraint {
                markYield("原厂 GPU 预算或性能限制收紧", confirmed: wasHolding)
            }
        }
    }
    mutating func markYield(_ reason: String, confirmed: Bool = false) {
        guard holding || confirmed else { return }
        if systemReason == nil { systemReason = reason }
        holding = false
    }
    mutating func release() { holding = false }
    mutating func acknowledge() { systemReason = nil }
}

extension Sample {
    var lowerGPUConstraint: Bool {
        if let gpuPPM, gpuPPM >= 0 && gpuPPM < Int(MPGPUBase) { return true }
        return [gpuPPMPerf, gpuCLTMPerf].compactMap { $0 }.contains { $0 >= 0 && $0 < Int(MPGPUUnrestricted) }
    }
}
