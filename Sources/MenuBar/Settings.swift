import Foundation

enum ControlMode: String, Codable, CaseIterable {
    case manual, automatic
    var title: String { self == .manual ? "手动控制" : "自动调整" }
}

enum Actuator: String, Codable, CaseIterable {
    case domains, gpu, system
    var title: String { self == .domains ? "三域联调" : self == .gpu ? "仅 GPU" : "原厂整机模式" }
}

enum PowerScope: String, Codable, CaseIterable {
    case machine, cpuGPU
    var title: String { self == .machine ? "整机" : "CPU + GPU" }
    var label: String { self == .machine ? "整机功率" : "CPU + GPU 功率" }
    func watts(_ sample: Sample?) -> Double? { self == .machine ? sample?.system : sample?.processorWatts }
}

enum MenuMetric: String, Codable, CaseIterable {
    case watts, temperature, both, icon
    var name: String {
        switch self {
        case .watts: return "功率"
        case .temperature: return "较高均温"
        case .both: return "功率与温度"
        case .icon: return "仅图标"
        }
    }
}

// 顺序即档位顺序。原厂是一种归还操作，不是按比例外推出的功率。
struct GPUCap: Hashable, Codable, CaseIterable {
    let mW: Int
    static let stock = Self(mW: Int(MPGPUBase))
    static let economy = Self(mW: Int(MPGPULow))
    static let balanced = Self(mW: Int(MPGPUMid))
    static let allCases = (Int(MPGPUFloorW)...Int(MPGPUCeilingW)).map { Self(mW: $0 * 1000) } + [.stock]
    var name: String { self == .stock ? "原厂" : "\(mW / 1000) W" }
    var index: Int { Self.allCases.firstIndex(of: self)! }
    init(mW: Int) { self.mW = mW }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if (try? c.decode(String.self)) == "stock" {
            self = .stock
            return
        }
        let watts = try c.decode(Int.self)
        guard (Int(MPGPUFloorW)...Int(MPGPUCeilingW)).contains(watts) else { throw SettingsError.invalid("GPU") }
        self.init(mW: watts * 1000)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        if self == .stock { try c.encode("stock") } else { try c.encode(mW / 1000) }
    }
}

struct DomainRequest: Equatable {
    var p = 0
    var e = 0
    var gpu = GPUCap.stock
    static let stock = Self()
    var title: String { "P \(Self.frequency(p)) · E \(Self.frequency(e)) · GPU \(gpu.name)" }
    static func frequency(_ value: Int) -> String { value == 0 ? "原厂" : "\(String(value)) MHz" }
}

enum Steps {
    static let p = MPLocalTelemetry.clusterFrequencies(true).map(\.intValue)
    static let e = MPLocalTelemetry.clusterFrequencies(false).map(\.intValue)
    static let manualP = p + [0]
    static let manualE = Array(e.dropLast()) + [0]
    static func nearest<T>(_ choices: [T], _ level: Int) -> T {
        let i = (min(100, max(0, level)) * (choices.count - 1) + 50) / 100
        return choices[i]
    }
}

struct Limit: Codable, Equatable {
    var enabled: Bool
    // 仅温度保护保留小数。其他选项在 validated() 中要求整数。
    var amount: Double
    enum CodingKeys: String, CodingKey { case enabled, amount = "value" }
    var value: Int {
        get { Int(exactly: amount.rounded(.towardZero)) ?? Int.min }
        set { amount = Double(newValue) }
    }
    init(enabled: Bool, value: Int) {
        self.enabled = enabled
        amount = Double(value)
    }
    var display: String { amount == Double(value) ? String(value) : amount.formatted(.number.precision(.fractionLength(0...3))) }
}

struct Field {
    let name: String
    let unit: String
    let range: ClosedRange<Int>
    init(_ name: String, _ unit: String, _ range: ClosedRange<Int>) {
        self.name = name
        self.unit = unit
        self.range = range
    }
}

enum Rule: String, CaseIterable {
    case temperature, machine, batteryMachine, adapterMargin, pAbove, eAbove
    case cpuMean, cpuPeak, gpuMean, gpuPeak, battery, batterySpread, drain, fanHot, partialCPU

    var field: Field {
        switch self {
        case .temperature: return Field("较高均温", "°C", 35...115)
        case .machine: return Field("整机功率", "W", 5...250)
        case .batteryMachine: return Field("离电整机功率", "W", 5...250)
        case .adapterMargin: return Field("适配器预留", "W", 0...100)
        case .pAbove: return Field("P 核超档占比", "%", 1...100)
        case .eAbove: return Field("E 核超档占比", "%", 1...100)
        case .cpuMean: return Field("CPU 均温", "°C", 40...115)
        case .cpuPeak: return Field("CPU 热点", "°C", 40...125)
        case .gpuMean: return Field("GPU 均温", "°C", 40...115)
        case .gpuPeak: return Field("GPU 热点", "°C", 40...125)
        case .battery: return Field("电池最高温度", "°C", 20...65)
        case .batterySpread: return Field("电池通道温差", "°C", 1...15)
        case .drain: return Field("接电时持续放电", "mA", 1...10000)
        case .fanHot: return Field("均温达到且风扇低速", "°C", 40...120)
        case .partialCPU: return Field("缺样只降档，至少有效", "%", 50...100)
        }
    }
}

extension Rule {
    var precise: Bool { Protection.temperatures.contains(self) }
}

enum Tuning: String, CaseIterable {
    case window, attack, release, tempGap, wattGap, activityGap, gpuDwell, systemDwell
    case gpuRaisePercent, cpuDwell, maxGap, missingGrace, fanMin, drainDelay, heartbeat
    case handbackGap, recoveryDelay, retryLimit, meterLagMS, powerMargin, leadMS
    var field: Field {
        switch self {
        case .handbackGap: return Field("重试前低于保护值", "°C", 2...25)
        case .recoveryDelay: return Field("恢复观察", "秒", 3...180)
        case .retryLimit: return Field("自动重试上限", "次", 0...5)
        case .meterLagMS: return Field("整机读数延迟", "ms", 0...3000)
        case .powerMargin: return Field("功率余量", "W", 0...8)
        case .leadMS: return Field("温度预测提前", "ms", 0...4000)
        case .window: return Field("滚动平均", "秒", 1...60)
        case .attack: return Field("超标持续", "秒", 0...30)
        case .release: return Field("回落持续", "秒", 2...300)
        case .tempGap: return Field("温度回差", "°C", 1...20)
        case .wattGap: return Field("功率回差", "W", 1...30)
        case .activityGap: return Field("超档回差", "%", 1...40)
        case .gpuRaisePercent: return Field("GPU 回升所需预算占比", "%", 1...100)
        case .cpuDwell: return Field("CPU 换档间隔", "秒", 1...120)
        case .gpuDwell: return Field("GPU 换档间隔", "秒", 3...120)
        case .systemDwell: return Field("整机换档间隔", "秒", 10...300)
        case .maxGap: return Field("采样超时", "秒", 2...8)
        case .missingGrace: return Field("缺项宽限", "秒", 0...5)
        case .fanMin: return Field("任一风扇低于", "RPM", 1...5000)
        case .drainDelay: return Field("放电持续", "秒", 1...120)
        case .heartbeat: return Field("执行端心跳超时", "秒", 3...10)
        }
    }
}

enum SettingsError: Error, LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self {
        case .invalid(let key): return "配置无效，检查 \(key)"
        }
    }
}

struct Settings: Codable, Equatable {
    var version: Int
    var mode: ControlMode
    var automaticActuator: Actuator
    var automaticGPU: GPUCap
    var actuator: Actuator {
        mode == .manual ? ((p != 0 || e != 0) ? .domains : .gpu) : automaticActuator
    }
    var referenceP: Int
    var referenceE: Int
    var manual: DomainRequest { DomainRequest(p: p, e: e, gpu: manualGPU) }
    var link: Bool
    var level: Int
    var pMHz: Int
    var eMHz: Int
    var gpu: GPUCap
    var menu: MenuMetric
    var powerScope: PowerScope
    var lidGuard: Bool
    private var limits: [String: Limit]
    private var tuning: [String: Int]

    subscript(_ rule: Rule) -> Limit {
        get { limits[rule.rawValue]! }
        set { limits[rule.rawValue] = newValue }
    }

    subscript(_ key: Tuning) -> Int {
        get { tuning[key.rawValue]! }
        set { tuning[key.rawValue] = newValue }
    }

    func label(_ rule: Rule) -> String {
        switch rule {
        case .machine: return powerScope.label
        case .batteryMachine: return powerScope == .machine ? "离电整机功率" : "离电 CPU + GPU 功率"
        default: return rule.field.name
        }
    }
    var p: Int { link ? Steps.nearest(Steps.manualP, level) : pMHz }
    var e: Int { link ? Steps.nearest(Steps.manualE, level) : eMHz }
    var manualGPU: GPUCap { link ? Steps.nearest(GPUCap.allCases, level) : gpu }
    var gpuCap: GPUCap { mode == .manual ? manualGPU : automaticGPU }

    // 单独拖动时先把当前联动结果作为起点，其余两档不会跳回旧值。
    mutating func unlinkForEditing() {
        guard link else { return }
        pMHz = p
        eMHz = e
        gpu = manualGPU
        link = false
    }
    var maxStep: Int { actuator == .system ? 1 : gpuCap.index }
    func stepName(_ step: Int) -> String {
        if actuator == .system { return step == 0 ? "低电量" : "原模式" }
        return GPUCap.allCases[step].name
    }
    var automaticReentry: Bool {
        mode == .automatic && actuator == .domains && self[.retryLimit] > 0
    }
    var activeTargets: [Rule] {
        guard mode == .automatic else { return [] }
        var keys: [Rule] = [.temperature, .machine, .adapterMargin]
        if actuator == .system { keys += [.pAbove, .eAbove] } else { keys.append(.batteryMachine) }
        return keys.filter { self[$0].enabled }
    }
    var hasBatteryTarget: Bool { activeTargets.contains(.batteryMachine) }

    var returnsToSystem: Bool {
        mode == .manual ? manual == .stock : activeTargets.isEmpty
    }

    // 限于首页可编辑的设置。另一页的草稿与已关闭的目标不参与比较。
    func sameControl(as other: Settings) -> Bool {
        guard mode == other.mode else { return false }
        if mode == .manual { return manual == other.manual }
        return (!(activeTargets.contains(.machine) || activeTargets.contains(.batteryMachine))
            || powerScope == other.powerScope)
            && actuator == other.actuator && (actuator == .system || automaticGPU == other.automaticGPU)
            && activeTargets == other.activeTargets && activeTargets.allSatisfy { self[$0] == other[$0] }
            && (!activeTargets.contains(.pAbove) || referenceP == other.referenceP)
            && (!activeTargets.contains(.eAbove) || referenceE == other.referenceE)
    }

    var controlSummary: String {
        var parts: [String] = []
        if mode == .manual {
            if p != 0 { parts.append("P 上限 \(p) MHz") }
            if e != 0 { parts.append("E 上限 \(e) MHz") }
            if manualGPU != .stock { parts.append("GPU " + manualGPU.name) }
        } else {
            parts = activeTargets.map { key in
                let value = "\(self[key].value) \(key.field.unit)"
                switch key {
                case .adapterMargin: return "充电器预留 " + value
                case .pAbove: return "P 核超过 \(referenceP) MHz 达 " + value
                case .eAbove: return "E 核超过 \(referenceE) MHz 达 " + value
                default: return label(key) + " " + value
                }
            }
        }
        return parts.joined(separator: ", ")
    }

    func validated() throws -> Self {
        guard version == 9, (0...100).contains(level), Steps.manualP.contains(pMHz), Steps.manualE.contains(eMHz),
            Steps.p.contains(referenceP), Steps.e.contains(referenceE),
            GPUCap.allCases.contains(gpu), GPUCap.allCases.contains(automaticGPU)
        else {
            throw SettingsError.invalid("版本或档位")
        }
        guard Set(limits.keys) == Set(Rule.allCases.map(\.rawValue)),
            Set(tuning.keys) == Set(Tuning.allCases.map(\.rawValue))
        else {
            throw SettingsError.invalid("门禁或时间参数不完整")
        }
        for key in Rule.allCases {
            let n = self[key].amount
            let range = key.field.range
            guard n >= Double(range.lowerBound), n <= Double(range.upperBound),
                  key.precise ? abs(n * 1e6 - (n * 1e6).rounded()) < 1e-6 : Double(self[key].value) == n
            else { throw SettingsError.invalid(label(key)) }
        }
        for key in Tuning.allCases where !key.field.range.contains(self[key]) {
            throw SettingsError.invalid(key.field.name)
        }
        return self
    }

    static func load(_ url: URL) throws -> Self {
        var data = try Data(contentsOf: url)
        if var previous = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            previous["version"] as? Int == 1
        {
            guard previous["mode"] == nil, previous["automaticGPU"] == nil,
                previous["automaticActuator"] == nil, let old = previous.removeValue(forKey: "actuator") as? String,
                let limits = previous["limits"] as? [String: [String: Any]],
                let gpu = previous["gpu"] as? String, let level = previous["level"] as? Int
            else { throw SettingsError.invalid("旧配置") }
            let automatic =
                old == Actuator.system.rawValue
                || ["machine", "temperature", "package", "adapterMargin"].contains {
                    limits[$0]?["enabled"] as? Bool == true
                }
            previous["version"] = 2
            previous["mode"] = (automatic ? ControlMode.automatic : .manual).rawValue
            previous["automaticActuator"] = old
            previous["automaticGPU"] =
                previous["link"] as? Bool == true ? Steps.nearest(["economy", "balanced", "stock"], level) : gpu
            data = try JSONSerialization.data(withJSONObject: previous)
        }
        if var previous = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            previous["version"] as? Int == 2, var tuning = previous["tuning"] as? [String: Any]
        {
            tuning.removeValue(forKey: "sessionMinutes")
            previous["version"] = 3
            previous["tuning"] = tuning
            data = try JSONSerialization.data(withJSONObject: previous)
        }
        if var old = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            old["version"] as? Int == 3, var timing = old["tuning"] as? [String: Any]
        {
            guard let p = old["pMHz"] as? Int, let e = old["eMHz"] as? Int,
                let level = old["level"] as? Int, let link = old["link"] as? Bool,
                Steps.p.contains(p), Steps.e.contains(e)
            else { throw SettingsError.invalid("旧参考档") }
            old["referenceP"] = link ? Steps.nearest(Steps.p, level) : p
            old["referenceE"] = link ? Steps.nearest(Steps.e, level) : e
            // 旧参考频率没有得到用户的硬件写入确认。
            old["pMHz"] = 0
            old["eMHz"] = 0
            old["link"] = false
            if link { old["gpu"] = Steps.nearest(["economy", "balanced", "stock"], level) }
            for key in ["gpu", "automaticGPU"] {
                if let value = old[key] as? String {
                    if value == "economy" { old[key] = 20 }
                    if value == "balanced" { old[key] = 32 }
                }
            }
            if old["automaticActuator"] as? String == "gpu" { old["automaticActuator"] = "domains" }
            timing["cpuDwell"] = 3
            old["version"] = 4
            old["tuning"] = timing
            data = try JSONSerialization.data(withJSONObject: old)
        }
        if var old = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            old["version"] as? Int == 4, var limits = old["limits"] as? [String: Any],
            limits["batteryMachine"] == nil, let machine = limits["machine"] as? [String: Any],
            let watts = machine["value"] as? Int
        {
            limits.removeValue(forKey: "busy")
            if var timing = old["tuning"] as? [String: Any] {
                timing.removeValue(forKey: "activeMin")
                old["tuning"] = timing
            }
            limits["batteryMachine"] = ["enabled": false, "value": watts]
            old["limits"] = limits
            old["version"] = 5
            data = try JSONSerialization.data(withJSONObject: old)
        }
        if var old = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            old["version"] as? Int == 5, var timing = old["tuning"] as? [String: Any],
            timing["gpuRaisePercent"] == nil
        {
            timing["gpuRaisePercent"] = 95
            old["tuning"] = timing
            old["version"] = 6
            data = try JSONSerialization.data(withJSONObject: old)
        }
        if var old = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            old["version"] as? Int == 6, var limits = old["limits"] as? [String: Any],
            limits["followMean"] == nil, limits["followPeak"] == nil
        {
            limits["followMean"] = ["enabled": true, "value": 85]
            limits["followPeak"] = ["enabled": true, "value": 95]
            old["limits"] = limits
            old["version"] = 7
            data = try JSONSerialization.data(withJSONObject: old)
        }
        if var old = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            old["version"] as? Int == 7, old["powerScope"] == nil,
            var timing = old["tuning"] as? [String: Any],
            var limits = old["limits"] as? [String: [String: Any]], limits["gpuMean"] == nil
        {
            // 旧瓦数属于整机。仅升级旧的默认校准值，保留用户自定阈值和开关。
            for (name, before, after) in [
                ("followMean", 85, 99.819759), ("followPeak", 95, 113.625),
                ("cpuPeak", 105, 113.625), ("gpuPeak", 100, 104.237671)
            ] where limits[name]?["value"] as? Int == before { limits[name]?["value"] = after }
            limits["gpuMean"] = ["enabled": true, "value": 97.564806]
            for (name, before, after) in [
                ("window", 5, 3), ("attack", 2, 1), ("release", 20, 5),
                ("tempGap", 3, 2), ("wattGap", 5, 3), ("gpuDwell", 5, 3)
            ] where timing[name] as? Int == before { timing[name] = after }
            for (key, value) in ["handbackGap": 5, "recoveryDelay": 8, "retryLimit": 2,
                                  "meterLagMS": 1500, "powerMargin": 1, "leadMS": 2100] {
                guard timing[key] == nil else { throw SettingsError.invalid(key) }
                timing[key] = value
            }
            // 原先的整机瓦数不改变含义。旧版单独开启封装上限时迁移到可控功率。
            // 两个旧约束冲突时保留较低的整机上限，避免无提示放宽旧设置。
            var scope = PowerScope.machine
            if let package = limits.removeValue(forKey: "package") {
                guard Set(package.keys) == ["enabled", "value"], let enabled = package["enabled"] as? Bool,
                      let watts = package["value"] as? Int, (5...180).contains(watts) else {
                    throw SettingsError.invalid("旧版封装目标")
                }
                if enabled {
                    if limits["machine"]?["enabled"] as? Bool != true
                       && limits["batteryMachine"]?["enabled"] as? Bool != true {
                        scope = .cpuGPU
                        limits["machine"] = package
                    } else {
                        for name in ["machine", "batteryMachine"] {
                            guard let oldValue = limits[name]?["value"] as? Int else { continue }
                            if limits[name]?["enabled"] as? Bool == true {
                                limits[name]?["value"] = min(oldValue, watts)
                            } else if name == "machine" { limits[name] = package }
                        }
                    }
                }
            }
            old["tuning"] = timing
            old["limits"] = limits
            old["version"] = 8
            old["powerScope"] = scope.rawValue
            data = try JSONSerialization.data(withJSONObject: old)
        }
        if var old = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           old["version"] as? Int == 8, var limits = old["limits"] as? [String: Any] {
            guard limits["cpuMean"] == nil, let mean = limits.removeValue(forKey: "followMean"),
                  let following = limits.removeValue(forKey: "followPeak"),
                  let general = limits["cpuPeak"] else { throw SettingsError.invalid("旧版 CPU 温度保护") }
            // 两个旧热点门槛合并成一个。仅在已开启项之间取更保守的值，不复活已关闭的项。
            let peaks = try [general, following].map { raw -> Limit in
                guard let dict = raw as? [String: Any], Set(dict.keys) == ["enabled", "value"] else {
                    throw SettingsError.invalid("旧版热点保护")
                }
                let limit = try JSONDecoder().decode(Limit.self, from: JSONSerialization.data(withJSONObject: dict))
                guard (40...125).contains(limit.amount) else { throw SettingsError.invalid("旧版热点保护") }
                return limit
            }
            let merged = peaks.filter(\.enabled).min { $0.amount < $1.amount } ?? peaks[0]
            limits["cpuPeak"] = ["enabled": merged.enabled, "value": merged.amount]
            limits["cpuMean"] = mean
            old["limits"] = limits
            old["version"] = 9
            data = try JSONSerialization.data(withJSONObject: old)
        }
        let values = try JSONDecoder().decode(Self.self, from: data).validated()
        let original = try JSONSerialization.jsonObject(with: data) as? NSDictionary
        let canonical =
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(values)) as? NSDictionary
        guard original == canonical else { throw SettingsError.invalid("未知配置项") }
        return values
    }
    func save(_ url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(validated())
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
