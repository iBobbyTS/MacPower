import Foundation

enum Indicator: String, CaseIterable {
    case idle = "未控制"
    case applied = "调节生效"
    case yielded = "系统接管"
}

// 颜色只来自本会话对硬件状态的观察，启动按钮、模拟决策和单独的超温读数不染色。
struct ControlStatus {
    private(set) var holding = false
    private(set) var waitingCPU = false
    var label: String {
        if waitingCPU && systemReason == nil { return holding ? "仅 GPU 生效 · CPU 预检中" : "CPU 预检中" }
        return indicator.rawValue
    }
    private(set) var systemReason: String?
    var indicator: Indicator { systemReason != nil ? .yielded : (holding ? .applied : .idle) }

    mutating func observe(_ sample: Sample, domains: DomainRequest) {
        waitingCPU = sample.supported && sample.cpuPending(domains)
        let gpuConfirmed = domains.gpu != .stock && waitingCPU
        holding = sample.supported && domains != .stock && (sample.matches(domains) || gpuConfirmed)
    }
    mutating func observe(_ sample: Sample, actuator: Actuator, requested step: Int) {
        waitingCPU = false
        guard sample.supported else { holding = false; return }
        if actuator == .system {
            holding = sample.source == "AC" && step == 0 && sample.lowPower == true
        } else if GPUCap.allCases.indices.contains(step) {
            let requested = GPUCap.allCases[step]
            holding = requested != .stock && sample.gpuTarget == requested.mW
        } else { holding = false }
    }
    mutating func markYield(_ reason: String, confirmed: Bool = false) {
        waitingCPU = false
        guard holding || confirmed else { return }
        if systemReason == nil { systemReason = reason }
        holding = false
    }
    mutating func release() { holding = false; waitingCPU = false }
    mutating func acknowledge() { systemReason = nil }
}
