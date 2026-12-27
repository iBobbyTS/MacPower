import Foundation

func continuousTime() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
}

struct Cluster {
    var mhz: Double?
    var active: Double?
    var ticks: [Int: Double] = [:]

    init(_ entry: [String: Any]?) {
        mhz = (entry?["meanMHz"] as? NSNumber)?.doubleValue
        active = (entry?["active"] as? NSNumber)?.doubleValue
        if let counts = entry?["ticksByMHz"] as? [String: NSNumber] {
            for (key, value) in counts {
                guard let f = Int(key), value.doubleValue >= 0 else { continue }
                ticks[f] = value.doubleValue
            }
        }
    }

    // 分母含空闲和停核时间。空闲时不把缺少活跃均频误判为数据缺失。
    func above(_ mhz: Int) -> Double? {
        guard let active, (0...1).contains(active) else { return nil }
        if active == 0 { return 0 }
        let total = ticks.values.reduce(0, +)
        guard total > 0 else { return nil }
        let high = ticks.reduce(0.0) { $0 + ($1.key > mhz ? $1.value : 0) }
        return 100 * active * high / total
    }
}

struct Sample {
    var time: Double
    var date: Date
    var supported: Bool
    var thermal: Int?
    var lowPower: Bool?
    var source: String?
    var adapter: Int?
    var lidClosed: Bool?
    var batteryFault: Bool
    var batteryPresent: Bool?
    var batteryPercent: Double?
    var batteryCurrent: Double?
    var batteryMax: Double?
    var batterySpread: Double?
    var fan0: Double?
    var fan1: Double?
    var system: Double?
    var package: Double?
    var cpu: Double?
    var gpu: Double?
    var activeCores: Double?
    var cpuDeltaMJ, aneDeltaMJ, dramDeltaMJ: Double?
    var gpuKnownGap: Bool
    var gpuVisiblePeak: Double?
    var gpuMeanUpper: Double?
    // 两路均为本次采样区间的能量差。缺任一项都不拿封装或旧值代替。
    var processorWatts: Double? {
        guard let cpu, let gpu, cpu.isFinite, gpu.isFinite, cpu >= 0, gpu >= 0 else { return nil }
        return cpu + gpu
    }
    var cpuSensorTotal: Int?
    var validCPU: Int?
    var validGPU: Int?
    var unavailableTp: Int?
    var referenceCPU: Double?
    var trustedCount: Int?
    var uniformTp: Int?
    var knownGap: Bool
    var visiblePeak: Double?
    var cpuMean: Double?
    var cpuPeak: Double?
    var gpuMean: Double?
    var gpuPeak: Double?
    var gpuMHz: Double?
    var gpuActive: Double?
    var p0, p1, e: Cluster
    var p0Fixed, p1Fixed, eFixed: Int?
    var clusterHold: Int? = nil
    var p0Unpublished, p1Unpublished: Bool
    var fixedConflict: Bool
    var gpuTarget: Int?
    var feedback: DomainFeedback?
    var expectsFeedback = false
    var gpuMax: Int?
    var gpuPPM: Int?
    var gpuCLTMPerf: Int?
    var gpuPPMPerf: Int?
    var readMS: Double?
    var warning: Bool
    var cpuLimited: Bool

    init(_ d: [String: Any], supported: Bool = true, time: Double = continuousTime(), date: Date = Date()) {
        func number(_ key: String) -> NSNumber? {
            guard let value = d[key] as? NSNumber, value.doubleValue.isFinite else { return nil }
            return value
        }
        self.time = time
        self.date = date
        self.supported = supported
        thermal = number("thermal")?.intValue
        lowPower = (number("lowPowerMode") ?? number("lowPower"))?.boolValue
        source = d["source"] as? String
        adapter = number("adapterRatedW")?.intValue
        lidClosed = number("lidClosed")?.boolValue
        batteryFault =
            number("batteryFailure")?.boolValue == true || (number("lowBatteryWarning")?.intValue ?? 0) >= 2
        batteryPresent = number("batteryPresent")?.boolValue
        batteryPercent = number("batteryPercent")?.doubleValue
        batteryCurrent = number("batteryCurrentMA")?.doubleValue
        batteryMax = number("batteryMaxC")?.doubleValue
        batterySpread = number("batteryPairDeltaC")?.doubleValue
        fan0 = number("fan0RPM")?.doubleValue
        fan1 = number("fan1RPM")?.doubleValue
        func power(_ key: String) -> Double? {
            guard let w = number(key)?.doubleValue, (0..<1000).contains(w) else { return nil }
            return w
        }
        system = power("systemW")
        package = power("packageW")
        cpu = power("cpuW")
        gpu = power("gpuEnergyW")
        if let cores = d["coreActive"] as? [String: NSNumber], cores.count == 14,
           cores.values.allSatisfy({ (0...1).contains($0.doubleValue) }) {
            activeCores = cores.values.reduce(0) { $0 + $1.doubleValue }
        }
        cpuDeltaMJ = number("cpuDeltaMJ")?.doubleValue
        aneDeltaMJ = number("aneDeltaMJ")?.doubleValue
        dramDeltaMJ = number("dramDeltaMJ")?.doubleValue
        gpuKnownGap = number("gpuKnownGap")?.boolValue == true
        gpuVisiblePeak = number("gpuVisiblePeakC")?.doubleValue
        gpuMeanUpper = number("gpuMeanUpperC")?.doubleValue
        cpuSensorTotal = number("sensorCount")?.intValue
        validCPU = number("validSensors")?.intValue
        validGPU = number("gpuSensorCount")?.intValue
        unavailableTp = number("cpuUnavailableTp")?.intValue
        referenceCPU = number("cpuReferenceC")?.doubleValue
        trustedCount = number("cpuTrustedCount")?.intValue
        uniformTp = number("cpuUniformTp")?.intValue
        knownGap = number("cpuKnownGap")?.boolValue == true
        visiblePeak = number("cpuVisiblePeakC")?.doubleValue
        cpuMean = number("cpuMeanC")?.doubleValue
        cpuPeak = number("cpuPeakC")?.doubleValue
        gpuMean = number("gpuMeanC")?.doubleValue
        gpuPeak = number("gpuPeakC")?.doubleValue
        gpuMHz = number("gpuMeanMHz")?.doubleValue
        gpuActive = number("gpuActive")?.doubleValue
        p0 = Cluster(d["P0"] as? [String: Any])
        p1 = Cluster(d["P1"] as? [String: Any])
        e = Cluster(d["E"] as? [String: Any])
        p0Fixed = number("P0Fixed")?.intValue
        p1Fixed = number("P1Fixed")?.intValue
        eFixed = number("EFixed")?.intValue
        clusterHold = number("clusterHold")?.intValue
        p0Unpublished = number("P0Unpublished")?.boolValue == true && p0Fixed == nil
        p1Unpublished = number("P1Unpublished")?.boolValue == true && p1Fixed == nil
        fixedConflict =
            (!p0Unpublished && p0Fixed != 0) || (!p1Unpublished && p1Fixed != 0)
            || (number("EFixed")?.intValue ?? 0) != 0
        gpuTarget = number("MaxGPUAbsolutePower")?.intValue
        gpuMax = number("GPUMaxPower")?.intValue
        gpuPPM = number("PPMGPUPowerMax")?.intValue
        gpuCLTMPerf = number("CLTMPerfMax")?.intValue
        gpuPPMPerf = number("PPMPerfMax")?.intValue
        readMS = number("readMS")?.doubleValue
        warning = (number("thermalWarning")?.intValue ?? 0) != 0
        cpuLimited =
            (number("speedLimitPct")?.intValue ?? 100) < 100
            || (number("schedulerLimitPct")?.intValue ?? 100) < 100
            || (number("availableCPUs")?.intValue ?? 14) < 14
    }
    func cpuPending(_ request: DomainRequest) -> Bool {
        (request.p != 0 || request.e != 0) && !hasCPURequest
            && matches(DomainRequest(gpu: request.gpu))
    }
    func holdsGPU(_ cap: GPUCap) -> Bool {
        guard cap != .stock, gpuTarget == cap.mW else { return false }
        guard let feedback else { return !expectsFeedback }
        return feedback.phase == .owned && feedback.cap == cap
    }
    // A domain acknowledgement accepts the cap for following. The actual
    // AGX field may already hold a newer factory value. Do not infer ownership.
    func acceptsGPU(_ cap: GPUCap) -> Bool {
        guard let feedback else { return !expectsFeedback && gpuTarget == cap.mW }
        return feedback.cap == cap && (gpuTarget ?? 0) > 0
    }
    func matches(_ request: DomainRequest) -> Bool {
        func follows(_ v: Int?) -> Bool {
            guard let v else { return false }
            return request.p == 0 ? v == 0 : Steps.p.contains(v) && v <= request.p
        }
        if (request.p != 0 || request.e != 0) && clusterHold != 1 { return false }
        let efficiencyMatches = request.e == 0
            ? (eFixed ?? 0) == 0
            : eFixed.map { Steps.e.contains($0) && $0 <= request.e } == true
        return (follows(p0Fixed) || (request.p == 0 && p0Unpublished))
            && (follows(p1Fixed) || (request.p == 0 && p1Unpublished)) && efficiencyMatches
            && acceptsGPU(request.gpu)
    }
    // A recognized group pattern permits waiting, never authorizes a CPU write.
    var waitingForGPU: Bool {
        gpuKnownGap && gpuMean == nil && gpuPeak == nil && gpuVisiblePeak != nil
            && (validGPU == 42 || validGPU == 43)
    }
    var waitingForTemperature: Bool {
        waitingForCPU && validGPU == 44 && gpuMean != nil && gpuPeak != nil
    }
    var waitingForCPU: Bool {
        knownGap && referenceCPU != nil && visiblePeak != nil && cpuMean == nil && cpuPeak == nil
            && cpuSensorTotal == 112
            && validCPU.map { $0 > 0 && $0 < 112 && unavailableTp == 112 - $0 } == true
    }
    var displayTemperature: Double? {
        if let temperature { return temperature }
        guard waitingForTemperature, let referenceCPU, let gpuMean else { return nil }
        return max(referenceCPU, gpuMean)
    }
    var hasCPURequest: Bool { (p0Fixed ?? 0) != 0 || (p1Fixed ?? 0) != 0 || (eFixed ?? 0) != 0 }
    func canOnlyLower(_ config: Settings) -> Bool {
        guard (trustedCount == nil || knownGap), config[.partialCPU].enabled, cpuMean == nil, cpuPeak == nil, visiblePeak != nil,
            cpuSensorTotal == 112, let validCPU, (1..<112).contains(validCPU),
            unavailableTp == 112 - validCPU, validGPU == 44, gpuPeak != nil, gpuMean != nil
        else {
            return false
        }
        return validCPU * 100 >= config[.partialCPU].value * 112
    }

    // P0、P1 每簇核心数相同，按采样窗口内各簇的活跃时间加权。
    var performanceMHz: Double? {
        var numerator = 0.0
        var duration = 0.0
        for cluster in [p0, p1] {
            guard let active = cluster.active, (0...1).contains(active) else { return nil }
            if active == 0 { continue }
            guard let mhz = cluster.mhz, mhz.isFinite, mhz > 0 else { return nil }
            numerator += active * mhz
            duration += active
        }
        return duration > 0 ? numerator / duration : nil
    }
    var temperature: Double? {
        guard let cpuMean, let gpuMean else { return nil }
        return max(cpuMean, gpuMean)
    }
    var thermalName: String {
        switch thermal {
        case 0: return "正常"
        case 1: return "轻度"
        case 2: return "严重"
        case 3: return "危急"
        default: return "未知"
        }
    }
    var sourceName: String {
        switch source {
        case "AC": return "接电"
        case "battery": return "电池"
        case "UPS": return "UPS"
        default: return "未知"
        }
    }
    var gpuAvailable: Bool {
        gpuMax == Int(MPGPUBase) && gpuPPM == gpuMax && gpuCLTMPerf == Int(MPGPUUnrestricted)
            && gpuPPMPerf == Int(MPGPUUnrestricted)
    }
    func measurement(_ rule: Rule, _ config: Settings) -> Double? {
        switch rule {
        case .temperature: return temperature
        case .machine, .batteryMachine: return config.powerScope.watts(self)
        case .adapterMargin: return system
        case .eAbove: return e.above(config.referenceE)
        case .pAbove:
            guard let a = p0.above(config.referenceP), let b = p1.above(config.referenceP) else { return nil }
            return max(a, b)
        case .cpuMean: return cpuMean
        case .cpuPeak: return cpuPeak
        case .gpuMean: return gpuMean
        case .gpuPeak: return gpuPeak
        case .battery: return batteryMax
        case .batterySpread: return batterySpread
        case .drain: return batteryCurrent.map { -$0 }
        case .fanHot: return temperature
        case .partialCPU: return validCPU.map { Double($0) / 112 * 100 }
        }
    }
}

// 所有私有接口和共享 SMC 连接只在这条串行队列上使用。
final class Meter: @unchecked Sendable {
    private var reader: MPDomainTelemetry?
    private var lastConnection = -Double.infinity

    func reset() {
        reader = nil
        lastConnection = -Double.infinity
    }
    func prepare() {
        if reader == nil && continuousTime() - lastConnection > 10 {
            lastConnection = continuousTime()
            reader = MPDomainTelemetry()
        }
    }
    func sample() -> Sample {
        let start = continuousTime()
        let info = NSMutableDictionary()
        MPReadSystemSnapshot(info)
        var values = info as? [String: Any] ?? [:]
        var local: [String: Any]?
        if let reader, reader.status == 0 {
            local = reader.snapshot()
            if let local { values.merge(local) { _, new in new } }
        }
        if let reader, reader.status != 0 && reader.status != 65 { self.reader = nil }
        if reader == nil { prepare() }
        values["readMS"] = (continuousTime() - start) * 1000
        return Sample(values, supported: local != nil, time: start)
    }
}
