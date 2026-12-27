import Foundation

private var checks = 0
private func check(_ yes: Bool, _ label: String, line: Int = #line) {
    if !yes {
        FileHandle.standardError.write(Data("FAIL \(line) \(label)\n".utf8))
        exit(1)
    }
    checks += 1
}
private func rejects(_ label: String, _ operation: () throws -> Void) {
    do {
        try operation()
        check(false, label)
    } catch { check(true, label) }
}

func fixture(_ t: Double = 0, w: Double = 33, temp: Double = 66) -> Sample {
    let f: [String: Any] = ["active": 0.8, "meanMHz": 3384, "ticksByMHz": ["4512": 1, "2256": 1]]
    let e: [String: Any] = ["active": 0.6, "meanMHz": 2592, "ticksByMHz": ["2592": 20]]
    var sample = Sample(
        [
            "source": "AC", "adapterRatedW": 65, "lowPower": false, "thermal": 0,
            "batteryPresent": true, "batteryMaxC": 33, "batteryPairDeltaC": 0.1, "batteryCurrentMA": 0,
            "lidClosed": false, "P0Fixed": 0, "P1Fixed": 0, "fan0RPM": 1340, "fan1RPM": 1460,
            "systemW": w, "packageW": 18, "cpuMeanC": temp, "gpuMeanC": 58, "cpuPeakC": temp + 4, "gpuPeakC": 65,
            "MaxGPUAbsolutePower": 112899, "GPUMaxPower": 112899, "PPMGPUPowerMax": 112899,
            "PPMPerfMax": 65536, "CLTMPerfMax": 65536, "gpuActive": 0.2, "P0": f, "P1": f, "E": e,
        ], time: t)
    sample.gpu = 26
    sample.cpu = 24
    return sample
}

// 反馈发生在上次请求的实际读回之后，测试必须显式给出硬件响应。
private func acknowledged(_ sample: Sample, _ request: DomainRequest) -> Sample {
    var r = sample
    r.p0Fixed = request.p
    r.p1Fixed = request.p
    r.eFixed = request.e
    r.gpuTarget = request.gpu.mW
    r.clusterHold = (request.p == 0 && request.e == 0) ? 0 : 1
    return r
}

func settingsTests(_ c: Settings, _ dir: URL) throws {
    let folder = dir.appendingPathComponent("logs-" + UUID().uuidString)
    let logger = DiagnosticLog(directory: folder, limit: 100)
    logger.write("first " + String(repeating: "a", count: 55))
    logger.write("second " + String(repeating: "b", count: 55))
    logger.flush()
    check(try String(contentsOf: folder.appendingPathComponent("MacPower.log.1"), encoding: .utf8).contains("first"), "日志归档")
    check(try String(contentsOf: folder.appendingPathComponent("MacPower.log"), encoding: .utf8).contains("second"), "日志轮转")
    for i in 0..<10 {
        try Data().write(to: folder.appendingPathComponent("follow-100\(i)-10-0.log"))
    }
    try DiagnosticLog.prepareSession(folder)
    check(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 8, "只保留最近六份会话历史和两份应用记录")
    var reading = fixture()
    let cap = DomainRequest(p: 3096, e: 0, gpu: .stock)
    reading.p0Fixed = 1260
    reading.p1Fixed = 3096
    check(!reading.matches(cap), "缺少在线确认不标为生效")
    reading.clusterHold = 1
    check(reading.matches(cap), "两簇不同且在上限内")
    reading.p1Fixed = 3300
    check(!reading.matches(cap), "高于软件上限")
    reading.p1Fixed = 3000
    check(!reading.matches(cap), "拒绝表外值")
    let pending = Pending(actuator: .domains, originalAC: nil, originalBattery: nil,
                          originalGPU: Int(MPGPUBase), started: Date(), initiallyUnpublishedE: true)
    reading.p0Fixed = 0
    reading.p1Fixed = 0
    check(!pending.matches(reading, modes: nil), "保持在线开关未恢复")
    reading.clusterHold = 0
    var published = pending
    published.initiallyUnpublishedE = false
    check(!published.matches(reading, modes: nil), "已发布的 E 请求缺失时不能确认归还")
    check(pending.matches(reading, modes: nil), "开关及请求均已归还")
    check(reading.diagnosticLine.contains("rpm=1340.0,1460.0"), "双风扇日志")
    var auto = c
    auto.automaticActuator = .system
    for key: Rule in [.pAbove, .eAbove, .adapterMargin] { auto[key].enabled = true }
    check(
        auto.controlSummary
            == "较高均温 80 °C, 整机功率 60 W, 充电器预留 5 W, P 核超过 3756 MHz 达 65 %, E 核超过 2592 MHz 达 65 %",
        "全部自动条件按顺序列出")
    auto[.drain].enabled = true
    auto[.drainDelay] = 2
    var manual = auto
    manual.mode = .manual
    manual.eMHz = 1788
    check(manual.controlSummary == "E 上限 1788 MHz" && manual.activeTargets.isEmpty, "手动只显示自定义项")
    var edited = manual
    edited[.temperature].value += 1
    check(edited.sameControl(as: manual) && !edited.sameControl(as: auto), "另一页草稿不参与比较")
    var sample = fixture()
    sample.batteryCurrent = -1200
    var controller = Governor(manual, initial: sample)
    check(!controller.update(sample).stop, "持续放电开始计时")
    sample.time = 1
    controller = Governor(auto, initial: sample, continuing: controller)
    check(!controller.update(sample).stop, "模式替换延续计时")
    sample.time = 2
    check(controller.update(sample).stop, "放电保护跨模式生效")
    var cfg = c
    cfg.link = true
    var p = 0
    var e = 0
    var g = -1
    var ps = Set<Int>()
    var es = Set<Int>()
    var gs = Set<GPUCap>()
    for i in 0...100 {
        cfg.level = i
        check((cfg.p == 0 || cfg.p >= p) && (cfg.e == 0 || cfg.e >= e) && cfg.manualGPU.index >= g, "逐档单调")
        p = cfg.p
        e = cfg.e
        g = cfg.manualGPU.index
        ps.insert(p)
        es.insert(e)
        gs.insert(cfg.manualGPU)
    }
    check(ps.count == 21 && es.count == 7 && gs.count == 47, "联动覆盖所有离散档")
    check(ps.contains(3096) && ps.contains(3756) && es.contains(2532) && es.contains(0), "频点")
    cfg.link = false
    check(cfg.p == c.p && cfg.e == c.e && cfg.manualGPU == c.manualGPU, "解除联动回到独立档")
    for rule in Rule.allCases {
        cfg = c
        cfg[rule].value = rule.field.range.upperBound + 1
        rejects("门禁上界 \(rule)") { _ = try cfg.validated() }
        cfg[rule].value = rule.field.range.lowerBound - 1
        rejects("门禁下界 \(rule)") { _ = try cfg.validated() }
    }
    for t in Tuning.allCases {
        cfg = c
        cfg[t] = t.field.range.lowerBound - 1
        rejects("参数下界 \(t)") { _ = try cfg.validated() }
        cfg[t] = t.field.range.upperBound + 1
        rejects("参数上界 \(t)") { _ = try cfg.validated() }
    }
    let store = PreferencesStore(home: dir, defaults: c)
    try c.save(store.file)
    check(try store.read() == c, "JSON 回读")
    var dict = try JSONSerialization.jsonObject(with: Data(contentsOf: store.file)) as! [String: Any]
    dict["enableWrites"] = true
    try JSONSerialization.data(withJSONObject: dict).write(to: store.file)
    rejects("未知配置不生效") { _ = try store.read() }
    try c.save(store.file)
    let record = Pending(actuator: .system, originalAC: 2, originalBattery: 1, originalGPU: 112899, started: Date())
    try store.mark(record)
    rejects("残留记录不能覆盖") { try store.mark(record) }
    check(try store.pendingRecord().matches(fixture(), modes: PowerModes(ac: 2, battery: 1)), "原模式相符")
    check(!record.matches(fixture(), modes: PowerModes(ac: 2, battery: 0)), "电池模式变化")
    try store.clear()
    check(!store.pending, "异常记录清除")
}

func modeSelectionTests(_ defaults: Settings, _ dir: URL) throws {
    var c = defaults
    c.mode = .manual
    c.automaticActuator = .system
    c.gpu = .balanced
    c[.adapterMargin] = Limit(enabled: true, value: 5)
    c[.pAbove].enabled = true
    check(c.activeTargets.isEmpty && c.actuator == .gpu, "手动隔离全部反馈条件和整机路径")
    var hot = fixture(0, w: 120, temp: 85)
    hot.adapter = nil
    check(Governor.canStart(hot, c, now: 0) == nil, "手动模式不依赖充电器额定功率")
    var g = Governor(c, initial: hot)
    for i in 0...12 {
        hot.time = Double(i)
        let a = g.update(hot)
        check(a.request.gpu == .balanced && a.state == .manual, "手动模式不会因自动目标降档")
    }
    hot.cpuPeak = 114
    hot.time += 1
    check(g.update(hot).stop && g.update(hot).request == .stock, "手动仍受热点保护")
    c.mode = .automatic
    check(c.actuator == .system && c.activeTargets.contains(.pAbove), "自动恢复整机设置")
    check(ActivePolicy(c, hot).displayTarget == 60, "未知额定功率不干扰明确功率目标")
    c[.machine].value = 55
    check(ActivePolicy(c, fixture()).displayTarget == 55, "整机目标更低")
    c[.machine].value = 85
    check(ActivePolicy(c, fixture()).displayTarget == 60, "预留目标更低")
    c.automaticActuator = .gpu
    check(c.gpuCap == .stock && c.manualGPU == .balanced, "自动上限独立于手动档")
    c = defaults
    for rule in c.activeTargets { c[rule].enabled = false }
    c.gpu = .economy
    check(Governor.canStart(fixture(), c, now: 0) != nil, "无目标不启动自动调节")
    let url = dir.appendingPathComponent("legacy.json")
    var previous = try JSONSerialization.jsonObject(with: JSONEncoder().encode(defaults)) as! [String: Any]
    // 旧版三域同时启用两个热点保护时，保留已启用的更严格阈值。
    var v8 = previous
    var older = v8["limits"] as! [String: Any]
    older["followMean"] = older.removeValue(forKey: "cpuMean")
    v8["version"] = 8
    for (general, following, enabled, value) in [(true,true,true,94), (false,true,true,94),
                                                  (true,false,true,108), (false,false,false,108)] {
        older["cpuPeak"] = ["enabled": general, "value": 108]
        older["followPeak"] = ["enabled": following, "value": 94]
        v8["limits"] = older
        try JSONSerialization.data(withJSONObject: v8).write(to: url)
        let migrated = try Settings.load(url)
        check(migrated[.cpuPeak] == Limit(enabled: enabled, value: value), "旧热点设置合并")
        check(DomainChannel.parameters(migrated)[3].intValue == (enabled ? value : 0), "工作进程接收同一阈值")
    }
    previous.removeValue(forKey: "powerScope")
    var legacy = previous["tuning"] as! [String: Int]
    for key in ["handbackGap", "recoveryDelay", "retryLimit", "meterLagMS", "powerMargin", "leadMS"] {
        legacy.removeValue(forKey: key)
    }
    previous["tuning"] = legacy
    var priorLimits = previous["limits"] as! [String: Any]
    priorLimits["followMean"] = priorLimits.removeValue(forKey: "cpuMean")
    priorLimits["followPeak"] = priorLimits["cpuPeak"]
    priorLimits.removeValue(forKey: "gpuMean")
    priorLimits["package"] = ["enabled": false, "value": 35]
    previous["version"] = 7
    previous["limits"] = priorLimits
    try JSONSerialization.data(withJSONObject: previous).write(to: url)
    check(try Settings.load(url) == defaults, "旧版已关闭的封装功率不参与新版反馈")
    var combined = previous
    var enabled = priorLimits
    enabled["package"] = ["enabled": true, "value": 35]
    enabled["machine"] = ["enabled": false, "value": 60]
    combined["limits"] = enabled
    try JSONSerialization.data(withJSONObject: combined).write(to: url)
    let converted = try Settings.load(url)
    check(converted.powerScope == .cpuGPU && converted[.machine].value == 35, "旧封装单目标转为可控域功率")
    priorLimits.removeValue(forKey: "followMean")
    priorLimits.removeValue(forKey: "followPeak")
    previous["limits"] = priorLimits
    previous["version"] = 6
    try JSONSerialization.data(withJSONObject: previous).write(to: url)
    check(try Settings.load(url) == defaults, "旧版自动补充跟随保护")
    var oldTuning = previous["tuning"] as! [String: Int]
    oldTuning.removeValue(forKey: "gpuRaisePercent")
    previous["version"] = 5
    previous["tuning"] = oldTuning
    try JSONSerialization.data(withJSONObject: previous).write(to: url)
    check(try Settings.load(url) == defaults && defaults[.gpuRaisePercent] == 95, "旧版默认 GPU 回升占比")
    var oldLimits = previous["limits"] as! [String: Any]
    oldLimits.removeValue(forKey: "cpuMean")
    oldLimits.removeValue(forKey: "gpuMean")
    oldLimits.removeValue(forKey: "followMean")
    oldLimits.removeValue(forKey: "followPeak")
    oldLimits.removeValue(forKey: "batteryMachine")
    oldLimits["busy"] = ["enabled": true, "value": 75]
    var priorTuning = previous["tuning"] as! [String: Int]
    priorTuning["activeMin"] = 50
    previous["tuning"] = priorTuning
    previous["limits"] = oldLimits
    previous["version"] = 4
    try JSONSerialization.data(withJSONObject: previous).write(to: url)
    check(try Settings.load(url) == defaults, "旧配置迁移，离电默认关闭")
    var tuning = previous["tuning"] as! [String: Int]
    tuning["sessionMinutes"] = 15
    previous["tuning"] = tuning
    previous["pMHz"] = 3756
    previous["eMHz"] = 2592
    previous["referenceP"] = nil
    previous["referenceE"] = nil
    previous["automaticActuator"] = "gpu"
    previous["version"] = 2
    try JSONSerialization.data(withJSONObject: previous).write(to: url)
    let migrated = try Settings.load(url)
    check(migrated == defaults, "旧版调节设置保留其他参数")
    try migrated.save(url)
    check(!String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("sessionMinutes"), "新配置删除旧时长")
    previous["version"] = 1
    previous["actuator"] = previous.removeValue(forKey: "automaticActuator")
    previous.removeValue(forKey: "mode")
    previous.removeValue(forKey: "automaticGPU")
    try JSONSerialization.data(withJSONObject: previous).write(to: url)
    check(try Settings.load(url) == defaults, "旧版默认设置无损迁移")
    oldLimits =
        (try JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as! [String: Any])["limits"]
        as! [String: Any]
    oldLimits.removeValue(forKey: "cpuMean")
    oldLimits.removeValue(forKey: "gpuMean")
    oldLimits.removeValue(forKey: "followMean")
    oldLimits.removeValue(forKey: "followPeak")
    oldLimits.removeValue(forKey: "batteryMachine")
    previous["limits"] = oldLimits
    previous["gpu"] = "balanced"
    try JSONSerialization.data(withJSONObject: previous).write(to: url)
    let old = try Settings.load(url)
    check(old.mode == .manual && old.gpuCap == .balanced, "旧版手动档保持选择")
    previous["mode"] = "automatic"
    try JSONSerialization.data(withJSONObject: previous).write(to: url)
    rejects("旧版混入新版字段") { _ = try Settings.load(url) }
}

func policyTests(_ defaults: Settings) {
    var c = defaults
    c[.window] = 2
    c[.attack] = 1
    c[.release] = 3
    c[.gpuDwell] = 3
    c.automaticActuator = .gpu
    c.automaticGPU = GPUCap(mW: 7000)
    var gov = Governor(c, initial: fixture())
    for i in 0...6 {
        let result = gov.update(fixture(Double(i), w: 80))
        check(result.step == (i < 3 ? 2 : (i < 6 ? 1 : 0)), "连续压力 \(i)")
    }
    check(gov.update(fixture(7, w: 70)).state == .floor, "最低仍超标")
    for i in 8...14 { check(gov.update(fixture(Double(i), w: 58)).step == 0, "回差") }
    for i in 15...24 {
        var s = fixture(Double(i), w: 40)
        s.gpuActive = 1
        let step = gov.update(s).step
        check(step == (i < 19 ? 0 : i < 23 ? 1 : 2), "持续满载仍逐档回升")
    }
    var recovered = c
    recovered[.temperature].enabled = false
    recovered.automaticGPU = GPUCap(mW: 6000)
    var existing = Governor(recovered, initial: fixture())
    for i in 0...5 {
        var reading = fixture(Double(i), w: 75)
        if i == 3 { reading.cpuPeak = nil }
        let a = existing.update(reading)
        check(!a.stop && a.step == (i == 5 ? 0 : 1), "短暂缺项保持后仍能按实测降档")
    }
    var window = RollingWindow()
    for s in [fixture(0, w: 5), fixture(1, w: 40), fixture(2.5, w: 80)] { window.add(s, maxGap: 3) }
    check(window.mean(.machine, c) == 70, "不等间隔截断加权")
    var hole = fixture(3)
    hole.system = nil
    window.add(hole, maxGap: 3)
    check(window.mean(.machine, c) == nil, "不能用 0 填缺项")
    window.add(fixture(10), maxGap: 3)
    check(window.rows.count == 1, "清空过期")
    let base = fixture()
    check(base.p0.above(3756) == 40 && base.e.above(2112) == 60, "超档占整个窗口")
    check(Governor.canStart(base, c, now: 0) == nil && Governor.canStart(base, c, now: 6) != nil, "起始时效")
    var s = base
    s.gpuMean = 84
    check(s.temperature == 84, "温度取较高的一组")
    for edit: (inout Sample) -> Void in [
        { $0.thermal = 1 }, { $0.source = "UPS" }, { $0.batteryFault = true },
        { $0.fixedConflict = true }, { $0.gpuPPM = 4500 }, { $0.gpuTarget = 20000 },
        { $0.gpuPPMPerf = 128 }, { $0.lidClosed = true }, { $0.batterySpread = 3 },
        { $0.supported = false }, { $0.lowPower = true }, { $0.gpuPeak = nil },
        { $0.batteryPresent = nil }, { $0.thermal = nil }, { $0.warning = true },
    ] {
        var bad = base
        edit(&bad)
        check(Governor.canStart(bad, c, now: 0) != nil, "不可启动")
    }
    for edit: (inout Sample) -> Void in [
        { $0.cpuPeak = 114 }, { $0.gpuPeak = 105 }, { $0.batteryMax = 46 },
        {
            $0.fan1 = 0
            $0.gpuMean = 96
            $0.gpuPeak = 97
        },
    ] {
        var bad = base
        edit(&bad)
        var g = Governor(c, initial: base)
        let action = g.update(bad)
        check(action.stop && action.request == .stock && action.state == .safety, "热点或低风扇归还")
    }
    s = base
    s.fan0 = 0
    var g = Governor(c, initial: base)
    check(g.update(s).state != .safety, "低温停扇")
    s = fixture(1)
    s.cpuPeak = nil
    check(g.update(s).missing, "单窗缺样暂停")
    s.time = 2
    check(!g.update(s).stop, "宽限")
    s.time = 3
    check(g.update(s).stop, "持续缺样退出")
    check(g.update(fixture(4)).stop, "退出后不自动重开")
    g = Governor(c, initial: base)
    s = base
    s.adapter = 96
    check(!g.update(s).stop, "额定功率变化不退出")
    g = Governor(c, initial: base)
    _ = g.update(base)
    check(g.update(fixture(10)).stop, "时钟跨越")
    c[.drain].enabled = true
    c[.drainDelay] = 2
    g = Governor(c, initial: base)
    for i in 0...2 {
        var d = fixture(Double(i))
        d.batteryCurrent = -700
        check((g.update(d).state == .safety) == (i == 2), "持续放电")
    }
    c[.adapterMargin].enabled = true
    check(ActivePolicy(c, base).chargerBudget == 60, "65W 预留 5W")
    c[.cpuPeak].enabled = false
    c[.fanHot].enabled = false
    c.lidGuard = false
    s = base
    s.cpuPeak = 114
    s.lidClosed = true
    s.fan0 = nil
    g = Governor(c, initial: base)
    check(!g.update(s).stop && g.step == 2, "调试开关不写死")
    c.automaticGPU = GPUCap(mW: 6000)
    g = Governor(c, initial: base)
    for i in 0...20 { check(g.update(fixture(Double(i))).step == 1, "手动上限") }
    c.automaticActuator = .system
    c[.eAbove].enabled = true
    c[.eAbove].value = 45
    c.referenceE = 2112
    g = Governor(c, initial: base)
    for i in 0...3 { _ = g.update(fixture(Double(i))) }
    check(g.step == 0, "E 超档可请求整机低电量")
    var limited = fixture(4)
    limited.lowPower = true
    limited.gpuPPM = 3000
    check(!g.update(limited).stop, "接受原厂模式下 PPM 降低")
    limited.time = 5
    limited.thermal = 2
    check(g.update(limited).state == .safety, "原厂热压力触发保守模式")
    c[.eAbove].enabled = false
    c[.pAbove].enabled = true
    c[.pAbove].value = 25
    g = Governor(c, initial: base)
    for i in 0...3 { _ = g.update(fixture(Double(i))) }
    check(g.step == 0, "P 超档触发")
}

func modeTests(_ home: URL) throws {
    let mode = PowerModes(ac: 2, battery: 1)
    check(PowerModes.parse("Battery Power:\n powermode 1\nAC Power:\n powermode 2\n") == mode, "分别识别电源配置")
    check(PowerModes.parse("AC Power:\n lowpowermode 2") == nil, "拒绝沙盒残缺记录")
    for test in ["exit", "release", "foreign", "expired", "fail", "auto", "continuous", "unplug"] {
        let channel = try ACChannel(parent: home)
        try channel.beat(lowPower: true)
        let ac = test == "auto" ? 0 : 2
        let initial = PowerModes(ac: ac, battery: 1)
        let program = try channel.shell(initial: initial, heartbeat: 4)
        check(!program.contains(" -a ") && !program.contains(" -b ") && !program.contains("sudo"), "不改电池或全部")
        rejects("不能接管低电量") {
            _ = try channel.shell(initial: PowerModes(ac: 1, battery: 1), heartbeat: 4)
        }
        let script = program
        check(!script.contains("with timeout") && script.contains("while alive; do"), "接电控制只依赖存活检查")
        // 替换全部写入点，在无特权 sh 中只操作模拟值。脚本无权调用真实的 pmset。
        let fixture = """
            state=\(ac)
            step=0
            pm_mock() {
              if [ "$1" = -g ] && [ "$2" = custom ]; then
                printf 'Battery Power:\\n powermode 1\\nAC Power:\\n powermode %s\\n' "$state"
              elif [ "$1" = -g ]; then
                if [ '\(test)' = unplug ] && [ "$step" = 1 ]; then echo "Battery Power"; else echo "AC Power"; fi
              elif [ "$1" = -c ] && [ "$2" = powermode ]; then
                echo "write=$3"
                if [ '\(test)' = fail ]; then return 1; fi
                state=$3
              else exit 96
              fi
            }
            advance() {
              step=$((step+1))
              if [ '\(test)' = continuous ]; then
                if [ "$step" = 2 ]; then echo "still-running=$state"; fi
                if [ "$step" -gt 2 ]; then exit 97; fi
                return 0
              fi
              if [ '\(test)' = unplug ] && [ "$step" -lt 3 ]; then return 0; fi
              if [ '\(test)' = foreign ]; then state=0; return 0; fi
              if [ '\(test)' = release ] && [ "$step" = 1 ]; then /bin/rmdir "$channel/low"; return 0; fi
              exit 0
            }
            """
        var sanitized = program.replacingOccurrences(of: "/usr/bin/pmset", with: "pm_mock")
            .replacingOccurrences(of: "/bin/sleep 1", with: "advance")
        if test == "continuous" {
            // 模拟正常心跳跨过一小时，然后让心跳超时。不能提前停止或反复写入。
            sanitized = sanitized.replacingOccurrences(
                of: "current=$(/bin/date +%s)", with: "current=$((step * 3700 + 100))"
            )
            .replacingOccurrences(
                of: "changed=$(/usr/bin/stat -f %m \"$channel\")",
                with: "changed=$current; if [ \"$step\" = 2 ]; then changed=$((current-4)); fi")
        }
        check(!sanitized.contains("pmset"), "确认隔离")
        if test == "expired" { channel.close() }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", fixture + "\n" + sanitized]
        let result = Pipe()
        task.standardOutput = result
        try task.run()
        let text = String(decoding: result.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        task.waitUntilExit()
        let changes = text.split(separator: "\n").filter { $0.hasPrefix("write=") }.map(String.init)
        if test == "continuous" {
            check(text.contains("still-running=1"), "跨过原截止时间仍有效，心跳中断时归还")
        }
        if test == "unplug" {
            check(task.terminationStatus == 0 && changes == ["write=1", "write=\(ac)", "write=1", "write=\(ac)"]
                && text.contains("verified"), "仅接电执行器拔电还原原 AC 设置，插回按原心跳继续")
        } else if test == "foreign" || test == "fail" {
            check(task.terminationStatus != 0 && changes == ["write=1"], "不覆盖他人修改或失败 \(text)")
        } else if test == "expired" {
            check(task.terminationStatus == 30 && changes.isEmpty, "过期授权不写")
        } else {
            check(
                task.terminationStatus == 0 && changes == ["write=1", "write=\(ac)"] && text.contains("verified"),
                "归还 \(test) \(text)")
        }
        channel.close()
    }
}

func standbyTests(_ defaults: Settings) {
    var s = fixture()
    s.cpuMean = nil
    s.cpuPeak = nil
    s.visiblePeak = 79
    s.cpuSensorTotal = 112
    s.validCPU = 61
    s.trustedCount = 61
    s.unavailableTp = 51
    s.referenceCPU = 63
    s.knownGap = true
    s.validGPU = 44
    check(s.temperature == nil && s.displayTemperature == 63, "参考值仅显示")
    var c = defaults
    c.mode = .manual
    c.pMHz = 3096
    c.gpu = .balanced
    for plan in [defaults, c] {
        check(Governor.canStart(s,plan,now:s.time) == nil, "待命可应用")
        var g = Governor(plan,initial:s)
        for i in 0...20 {
            s.time = Double(i)
            let a = g.update(s)
            check(!a.stop && !a.missing && a.request == .stock, "已知缺样持续待命，不发新请求")
        }
        if plan.mode == .manual {
            check(g.update(fixture(21)).request == c.manual, "完整后自动准备")
            s.time = 22
            check(g.update(s).request == c.manual, "预检中不反复清零")
            s.time = 23
            s.p0Fixed = 3096
            check(g.update(s).stop && g.update(fixture(24)).stop, "失去受控簇测温锁存退出")
            s.p0Fixed = 0
        }
    }
    for mutate: (inout Sample) -> Void in [
        { $0.visiblePeak = 114 }, { $0.warning = true }, { $0.batteryMax = 46 },
        { $0.gpuPeak = 110 }, { $0.lidClosed = true }
    ] {
        var g = Governor(c, initial:s)
        var unsafe = s
        mutate(&unsafe)
        check(g.update(unsafe).stop, "待命也服从保护")
    }
    c.pMHz = 0
    var gpu = Governor(c,initial:s)
    check(gpu.update(s).request == c.manual, "GPU 独立手动控制")
    s.time += 1
    s.knownGap = false
    check(gpu.update(s).missing, "未知缺失宽限")
    s.time += 2
    check(gpu.update(s).stop, "未知缺失仍退出")
}

func partialTemperatureTests(_ defaults: Settings) {
    var c = defaults
    c[.window] = 2
    c[.attack] = 0
    c[.release] = 2
    c[.gpuDwell] = 3
    c.automaticActuator = .gpu
    c.automaticGPU = GPUCap(mW: 7000)
    var s = fixture(0, w: 70)
    s.cpuMean = nil
    s.cpuPeak = nil
    s.visiblePeak = 94
    s.cpuSensorTotal = 112
    s.validCPU = 76
    s.unavailableTp = 36
    s.validGPU = 44
    check(!s.canOnlyLower(c) && Governor.canStart(s, c, now: 0) != nil, "缺项默认严格拒绝")
    c[.partialCPU].enabled = true
    check(s.canOnlyLower(c) && Governor.canStart(s, c, now: 0) == nil, "主动选择部分温度只降档")
    check(s.temperature == nil && s.measurement(.temperature, c) == nil, "部分温度不计入均温")
    var g = Governor(c, initial: s)
    for i in 0...7 {
        s.time = Double(i)
        _ = g.update(s)
    }
    check(g.step == 0, "部分温度下整机功耗单独触发")
    s.system = 10
    for i in 8...24 {
        s.time = Double(i)
        check(g.update(s).step == 0, "部分温度不升档")
    }
    for i in 25...32 { _ = g.update(fixture(Double(i))) }
    check(g.step == 2, "数据恢复后等待完整窗口及回差")
    for edit: (inout Sample) -> Void in [
        { $0.validCPU = 75 }, { $0.unavailableTp = 35 }, { $0.cpuSensorTotal = 111 },
        { $0.validGPU = 43 }, { $0.visiblePeak = nil }, { $0.gpuMean = nil },
        {
            $0.validCPU = 58
            $0.unavailableTp = 54
        },
    ] {
        var bad = s
        edit(&bad)
        check(!bad.canOnlyLower(c) && Governor.canStart(bad, c, now: bad.time) != nil, "非特定缺项继续拒绝")
    }
    s.visiblePeak = 114
    g = Governor(c, initial: s)
    check(g.update(s).stop, "可见热点保护退出")
    c[.partialCPU].value = 75
    check(!s.canOnlyLower(c), "覆盖门槛生效")
}

func resultTests() {
    let original = PowerModes(ac: 2, battery: 1)
    let normal = Outcome(
        actuator: .system, status: 0, trace: "lowered\rreturned\rverified\n", before: original, after: original)
    check(normal.verified && normal.returned, "实际系统脚本回显")
    let foreign = Outcome(
        actuator: .system, status: 0, trace: "verified", before: original, after: PowerModes(ac: 0, battery: 1))
    check(!foreign.returned, "模式回显仍须对照真实值")
    let cancelled = Outcome(
        actuator: .system, status: 1, trace: "User canceled. (-128)", before: original, after: original)
    check(cancelled.returned && !cancelled.verified, "取消认证确认无变化")
    let helper = Outcome(
        actuator: .gpu, status: 0,
        trace:
            "verified 176632627120083 target=112899 chip=112899 ppm=112899 cltm=65536 ppmp=65536 ac=1 normal=1\n",
        before: nil, after: nil)
    check(helper.verified, "实际 GPU 归还格式")
    let warning = Outcome(actuator: .gpu, status: 16, trace: helper.trace, before: nil, after: nil)
    check(!warning.verified && warning.returned, "受限停止和原值归还分开")
    let failed = Outcome(
        actuator: .gpu, status: 20, trace: helper.trace + "verified 8 target=17500 chip=112899", before: nil,
        after: nil)
    check(!failed.returned, "不相信先前成功的读回")
}

func indicatorTests(_ defaults: Settings) {
    var status = ControlStatus()
    var sample = fixture()
    check(status.indicator == .idle, "启动白色")
    status.observe(sample, actuator: .gpu, requested: GPUCap.balanced.index)
    check(status.indicator == .idle, "尚未读回不变黄")
    sample.gpuTarget = 32000
    status.observe(sample, actuator: .gpu, requested: GPUCap.balanced.index)
    check(status.indicator == .applied, "GPU 已读回黄")
    sample.gpuTarget = 9750
    status.observe(sample, actuator: .gpu, requested: GPUCap.balanced.index)
    check(status.indicator == .idle, "外部改值来源不明")
    sample.gpuTarget = 20000
    status.observe(sample, actuator: .gpu, requested: GPUCap.economy.index)
    sample.gpuPPM = 5000
    status.observe(sample, actuator: .gpu, requested: GPUCap.economy.index)
    check(status.systemReason == nil, "读回只负责判定持有状态")
    var guardState = Governor(defaults, initial: fixture())
    let yielded = guardState.update(sample)
    check(yielded.stop && yielded.reason.contains("原厂 GPU"), "控制器识别原厂 GPU 约束")
    status.markYield(yielded.reason, confirmed: true)
    status.release()
    check(status.indicator == .yielded, "原厂目标收紧后退出仍保留红色")
    status.acknowledge()
    check(status.indicator == .idle, "确认后回到白色")
    sample = fixture()
    status.observe(sample, actuator: .system, requested: 0)
    check(status.indicator == .idle, "等待系统模式读回")
    sample.lowPower = true
    sample.gpuPPM = 3900
    status.observe(sample, actuator: .system, requested: 0)
    check(status.indicator == .applied, "主动低电量不误报")
    sample.lowPower = false
    status.observe(sample, actuator: .system, requested: 1)
    check(status.indicator == .idle, "归还后白色")
    status.markYield("没有控制")
    check(status.indicator == .idle, "没有控制时的系统提示不标红")
    status.markYield("执行端采到", confirmed: true)
    check(status.indicator == .yielded, "两次采样间的原厂接管")
    status = ControlStatus()
    sample = fixture()
    sample.gpuTarget = 32000
    status.observe(sample, actuator: .gpu, requested: GPUCap.balanced.index)
    sample.lowPower = true
    sample.gpuTarget = 112899
    status.observe(sample, actuator: .gpu, requested: GPUCap.balanced.index)
    check(status.indicator == .idle && status.systemReason == nil, "外部改值先取消持有状态")
    var gov = Governor(defaults, initial: fixture())
    let end = gov.update(sample)
    check(end.stop && end.reason.contains("低电量"), "同一拍低电量由统一判据报告")
    status.markYield(end.reason, confirmed: true)
    check(status.indicator == .yielded && status.systemReason == end.reason, "状态显示保留实际退让原因")
}

func gpuFeedbackTests(_ defaults: Settings) {
    func reply(_ cap: UInt32, _ phase: UInt32) -> DomainFeedback? {
        DomainFeedback(stamp: 1_000_000_000, word: MPFeedbackWord(cap, phase, 0, 12))
    }
    check(reply(21001, 1) == nil && reply(21000, 0) == nil && reply(112899, 1) == nil &&
          reply(21000, 11) == nil, "回执拒绝无效档位、状态和归还组合")
    check(DomainFeedback(stamp: 1, word: 49) == nil, "归还凭证不能被解成反馈")
    var s = fixture(1, w: 95, temp: 87)
    s.validCPU = 112
    s.validGPU = 44
    s.gpuTarget = 22086
    let cap = GPUCap(mW: 21000)
    let cpu = DomainRequest(p: 3096, e: 1788, gpu: cap)
    var only = defaults
    only.mode = .manual
    only.gpu = cap
    var scoped = s
    scoped.gpuTarget = GPUCap.stock.mW
    scoped.cpuLimited = true
    check(Governor.canStart(scoped, only, now: 1) == nil, "CPU 独立性能限制不阻止仅 GPU")
    check(Governor.canStart(scoped, defaults, now: 1) != nil, "接管 CPU 前仍核对性能限制")
    scoped.warning = true
    check(Governor.canStart(scoped, only, now: 1) != nil, "整机热警告始终生效")
    scoped.warning = false
    scoped.cpuPeak = 114
    check(Governor.canStart(scoped, only, now: 1) != nil, "CPU 热点硬保护始终生效")
    scoped = s
    scoped.validGPU = 16
    scoped.gpuMean = nil
    scoped.gpuPeak = nil
    scoped.gpuVisiblePeak = 1.8
    var interrupted = Governor(defaults, initial: s)
    let handback = interrupted.update(scoped)
    check(handback.stop && handback.recovery == .coverage && handback.request == .stock,
          "GPU 仅余 16 路时不猜测温度、不写入，保留自动恢复")
    check(Governor.canStart(s, defaults, now: 1) == nil, "独立原厂 GPU 预算不再阻止三域预检")
    check(Governor.canStart(s, only, now: 1) != nil &&
          Protection(only, s, helperGPU: true).startProblem(now: 1) == nil, "独立 GPU 需要可验证跟随路径")
    var bad = s
    bad.gpuTarget = 0
    check(Governor.canStart(bad, defaults, now: 1) != nil, "GPU 读值无效仍不可启动")
    bad = s
    bad.gpuPPM = 4500
    check(Governor.canStart(bad, defaults, now: 1) != nil, "独立 PPM 收紧仍阻止所有域")
    s.expectsFeedback = true
    s.gpuTarget = 21000
    var status = ControlStatus()
    status.observe(s, domains: DomainRequest(gpu: cap))
    check(!status.holding && !s.matches(DomainRequest(gpu: cap)), "恰好同值不能冒领")
    s.feedback = reply(21000, 2)
    status.observe(s, domains: DomainRequest(gpu: cap))
    check(!status.holding && s.acceptsGPU(cap), "原厂同值不是应用持有")
    s.feedback = reply(21000, 1)
    status.observe(s, domains: DomainRequest(gpu: cap))
    check(status.holding && s.cpuPending(cpu), "GPU 已回读，CPU 继续预检")
    s = acknowledged(s, cpu)
    s.gpuTarget = 19104
    s.feedback = reply(21000, 2)
    status.observe(s, domains: cpu)
    check(status.holding && s.matches(cpu) && !s.holdsGPU(cap), "GPU 跟随更低原厂目标，CPU 仍生效")
    s.feedback = reply(21000, 3)
    s.gpuTarget = 20999
    check(!s.holdsGPU(cap) && s.matches(cpu) && !s.matches(.stock), "仅观察时确认 CPU，不误报归还")
    var history = RollingWindow()
    for time in 0...5 {
        s.time = Double(time)
        history.add(s, maxGap: 3)
    }
    let decision = Regulation(history,s,defaults,partial:false)
    let gpuOnly = DomainRequest(p: 3096, e: 1788, gpu: .economy)
    check(decision.savings(from:cpu,to:gpuOnly,sample:s,pendingCPU:false) == 0, "未核对来源的 GPU 不计入调档收益")
    let index = JointLevels.all.firstIndex { $0.gpu == cap }!
    let level = JointLevels.all[index]
    let next = decision.candidate(config:defaults,sample:s,from:level,position:index)
    check(next != nil && (next!.request.p < level.p || next!.request.e < level.e), "只读 GPU 不消耗 CPU 降档机会")
    check(decision.candidate(config:defaults,sample:s,from:level,position:index,pendingCPU:true) == nil,
          "GPU 不可写且 CPU 未预检时无虚假降档")
    print("PASS  GPU 跟随反馈、控制权、独立限制、仅观察及 CPU 联动")
}

func domainTests(_ defaults: Settings) throws {
    gpuFeedbackTests(defaults)
    var guards = defaults
    guards[.cpuMean].value = 82
    guards[.cpuPeak].enabled = false
    guards[.battery].value = 39
    guards.lidGuard = false
    let params = DomainChannel.parameters(guards).map { $0.intValue }
    check(params == [guards[.heartbeat], 7, 82, 0, 39, 0], "后台服务传递独立保护及自动归还确认")
    guards[.retryLimit] = 0
    check(DomainChannel.parameters(guards)[1].intValue == 3, "禁用重试后不保留观察连接")
    guards.mode = .manual
    check(DomainChannel.parameters(guards)[1].intValue == 1, "手动调节不支持自动重试")
    check(StockReceipt(nanoseconds: 0, reason: 0) == nil && StockReceipt(nanoseconds: 1, reason: 16) == nil,
          "无效时间戳或原厂限制不能充当可恢复回执")
    let lost = Outcome(actuator: .domains, status: 90, trace: "Helper 连接或签名校验失败", before: nil, after: nil)
    check(!lost.returned && !lost.verified, "失去后台服务回复不能宣称已归还")
    let failed = Outcome(actuator: .system, status: 90, trace: "", before: nil, after: nil)
    check(!failed.returned && !failed.verified, "接电会话通信失败保留复核记录")

    var c = defaults
    check(c.actuator == .domains && c.manual == .stock, "默认三域，手动无固定请求")
    c.mode = .manual
    for p in Steps.manualP {
        for e in Steps.manualE {
            c.pMHz = p
            c.eMHz = e
            for gpu in GPUCap.allCases {
                c.gpu = gpu
                let s = fixture()
                if c.manual == .stock {
                    check(Governor.canStart(s, c, now: 0) != nil, "原厂不写")
                    continue
                }
                check(Governor.canStart(s, c, now: 0) == nil, "允许有效档位")
                var g = Governor(c, initial: s)
                check(g.update(s).request == c.manual, "三域请求一致")
            }
        }
    }
    c = defaults
    c[.window] = 1
    c[.attack] = 0
    c[.release] = 2
    c[.gpuDwell] = 3
    var g = Governor(c, initial: fixture())
    check(g.update(fixture()).request == .stock, "自动冷启动")
    let first = g.update(fixture(1, w: 61)).request
    check(first == DomainRequest(p: 3300, e: 2532, gpu: GPUCap(mW: 34000)), "首次只要 CPU 降档即可，不强求 GPU 一起触顶")
    check(JointLevels.all.contains(first), "三域使用同一位置")
    for i in 2...3 { check(g.update(acknowledged(fixture(Double(i), w: 61), first)).request == first, "防振荡") }
    let lower = g.update(acknowledged(fixture(4, w: 61), first)).request
    check(lower == DomainRequest(p: 3096, e: 2532, gpu: .balanced), "跳过 33 W 和 32 W 的纯 GPU 调整")
    var idle = acknowledged(fixture(5, w: 10), lower)
    idle.e.active = 0.01
    idle.p0.active = 0.05
    idle.p1.active = 0.01
    idle.gpu = 1
    idle.cpu = 5
    check(g.update(idle).request == lower, "轻载保留当前控制")
    for i in 6...7 {
        idle.time = Double(i)
        let action = g.update(idle)
        check(action.request == (i == 7 ? DomainRequest(p: 3300, e: 2532, gpu: .balanced) : lower), "逐档回升，不直接归还")
    }
    var active = fixture()
    active.clusterHold = 1
    active.p0Fixed = first.p
    active.p1Fixed = first.p
    active.eFixed = first.e
    active.gpuTarget = first.gpu.mW
    active.fixedConflict = true
    var status = ControlStatus()
    status.observe(active, domains: first)
    check(status.indicator == .applied, "三域读回")
    active.eFixed = 1020
    check(active.matches(first), "自动调节接受更低的 E 核原厂档位")
    for bad in [0, 1200, 2592] {
        active.eFixed = bad
        check(!active.matches(first), "E 核读回必须是上限以内的有效档位")
    }
    active.eFixed = nil
    check(!active.matches(first), "不能将缺少读回当作正在跟随")
    active.eFixed = first.e
    active.thermal = 1
    status.observe(active, domains: first)
    active.time = 9
    let cause = g.update(active)
    check(cause.stop && cause.reason.contains("系统热压力"), "控制器优先识别原厂限制")
    status.markYield(cause.reason, confirmed: true)
    check(status.indicator == .yielded, "三域退让")
    var bad = fixture()
    bad.cpuPeak = 114
    bad.system = nil
    var probe = Governor(c, initial: fixture())
    check(probe.update(bad).stop, "已见保护优先于其他传感器缺项")
    check(Governor.canStart(bad, c, now: 0) != nil, "保护状态不能启动")
    var manual = defaults
    manual.mode = .manual
    manual.pMHz = 3096
    manual.eMHz = 1788
    for edit: (inout Sample) -> Void in [
        { $0.thermal = 1 }, { $0.warning = true }, { $0.batteryMax = 43 },
        { $0.cpuPeak = 114 }, { $0.gpuPeak = 105 }, { $0.lidClosed = true },
        { $0.batterySpread = 6 }, { $0.lowPower = true }, { $0.source = "UPS" },
        { $0.source = nil }, { $0.gpuPPM = 20000 },
    ] {
        var test = Governor(manual, initial: fixture())
        _ = test.update(fixture())
        var x = fixture(1)
        edit(&x)
        let advice = test.update(x)
        check(advice.stop && advice.request == .stock && test.update(fixture(2)).stop, "保护退出且不重启")
    }
    manual[.partialCPU].enabled = true
    var guardCPU = Governor(manual, initial: fixture())
    _ = guardCPU.update(fixture())
    var sparse = fixture(1)
    sparse.cpuMean = nil
    sparse.cpuPeak = nil
    sparse.visiblePeak = 81
    sparse.validCPU = 76
    sparse.validGPU = 44
    sparse.cpuSensorTotal = 112
    sparse.unavailableTp = 36
    check(guardCPU.update(sparse).stop, "部分温度不能维持固定频率")
    check(Sample(["lowBatteryWarning": 2]).batteryFault, "系统低电池警告")
    let ok = Outcome(
        actuator: .domains, status: 0, trace: "domain_end 0 1 1\rdomain_status 0", before: nil, after: nil)
    check(ok.verified, "三域终态")
    let err = Outcome(
        actuator: .domains, status: 0, trace: "domain_end 18 1 0\rdomain_status 22", before: nil, after: nil)
    check(!err.returned, "冲突不可宣称已归还")
}

func jointTests(_ defaults: Settings) {
    let rows = JointLevels.all
    check(rows.first == DomainRequest(p: 1260, e: 1020, gpu: GPUCap(mW: 5000)), "最低档")
    check(rows.last == DomainRequest(p: 4512, e: 2532, gpu: GPUCap(mW: 50000)), "最高档")
    check(Set(rows.map(\.p)) == Set(Steps.p) && Set(rows.map(\.e)) == Set(Steps.e.dropLast()), "覆盖 P E")
    check(Set(rows.map(\.gpu)) == Set(GPUCap.allCases.dropLast()), "每瓦可达")
    var sampled = [DomainRequest]()
    for i in 0...100000 {
        let l = Double(i) / 100000
        let row = JointLevels.request(at: l)
        if sampled.last != row { sampled.append(row) }
        if i % 100 == 0 {
            let f = 1260 + 3252 * l
            let e = 1020 + 1512 * min(1, (f - 1260) / 1272)
            check(Steps.p.allSatisfy { abs(Double($0) - f) >= abs(Double(row.p) - f) - 1e-8 }, "P 独立取最近档")
            check(
                Steps.e.dropLast().allSatisfy { abs(Double($0) - e) >= abs(Double(row.e) - e) - 1e-8 }, "E 独立取最近档")
            check(abs(Double(row.gpu.mW) / 1000 - (5 + 45 * l)) <= 0.5000001, "GPU 独立取整")
        }
    }
    check(sampled == rows, "分界点合并不丢档")
    for (a, b) in zip(rows, rows.dropFirst()) {
        check(a != b && a.p <= b.p && a.e <= b.e && a.gpu.mW <= b.gpu.mW, "相邻档非空且单调")
    }
    var c = defaults
    c[.window] = 1
    c[.attack] = 0
    c[.release] = 2
    c[.gpuDwell] = 3
    c[.cpuDwell] = 3
    c.powerScope = .cpuGPU
    c[.machine].value = 86
    for cap in [GPUCap.stock, .economy, GPUCap(mW: 5000)] {
        c.automaticGPU = cap
        var target = [DomainRequest]()
        for var row in rows {
            if row.gpu.mW > cap.mW { row.gpu = cap }
            if target.last != row { target.append(row) }
        }
        var t = 0.0
        var confirmed = DomainRequest.stock
        func next(_ hot: Bool) -> Sample {
            var s = fixture(t, w: hot ? 100 : 20)
            t += 1
            s.p0.mhz = 4512
            s.p1.mhz = 4512
            s.gpu = 50
            s.cpu = hot ? 48 : 28
            s.p0.active = hot ? 0.01 : 1
            s.p1.active = hot ? 0.01 : 1
            s.e.active = hot ? 0 : 1
            s.gpuActive = hot ? 0 : 1
            return acknowledged(s, confirmed)
        }
        let initial = next(true)
        var g = Governor(c, initial: initial)
        _ = g.update(initial)
        var actual = [DomainRequest]()
        for _ in 0...target.count * 4 {
            let a = g.update(next(true))
            confirmed = a.request
            check(!a.stop && a.request.gpu.mW <= cap.mW, "联合档位受用户上限约束")
            if actual.last != a.request { actual.append(a.request) }
        }
        check(actual.last == target.first && actual.allSatisfy { target.contains($0) }, "跨档仍在曲线上且能到最低")
        for (a, b) in zip(actual, actual.dropFirst()) {
            check(a.p >= b.p && a.e >= b.e && a.gpu.mW >= b.gpu.mW && a != b, "持续压力单调降低")
        }
        actual = [actual.last!]
        for _ in 0...target.count * 4 {
            let a = g.update(next(false))
            confirmed = a.request
            check(!a.stop && a.request.p != 0 && a.request.e != 0 && a.request.gpu != .stock, "回升保持控制")
            if actual.last != a.request { actual.append(a.request) }
        }
        check(actual == target, "满载冷却逐档回升，跳过封顶重复值")
    }
    c.automaticGPU = .stock
    c.powerScope = .machine
    c[.machine].value = 60
    var sparse = fixture(0, w: 90)
    sparse.p0.mhz = nil
    sparse.p1.mhz = nil
    sparse.e.mhz = nil
    sparse.gpu = 5.2
    var g = Governor(c, initial: sparse)
    _ = g.update(sparse)
    sparse.time = 1
    check(g.update(sparse).request == DomainRequest(gpu: GPUCap(mW: 5000)), "缺频时只控制 GPU")
    let gpuFloor = DomainRequest(gpu: GPUCap(mW: 5000))
    check(g.update(acknowledged(fixture(2, w: 90), gpuFloor)).request == gpuFloor, "读回当拍不重复按旧功率降档")
    check(g.update(acknowledged(fixture(3, w: 90), gpuFloor)).request == gpuFloor, "整机差额仍包含换档前的读数")
    check(g.update(acknowledged(fixture(4, w: 90), gpuFloor)).request == rows.first!, "整机表追上后最低档可加入恢复读数的簇")
    c.automaticActuator = .gpu
    var top = fixture(0, w: 90)
    top.gpu = 55
    g = Governor(c, initial: top)
    _ = g.update(top)
    top.time = 1
    check(g.update(top).request.gpu.mW == 50000, "仅 GPU 进入最高自定义档")
    for i in 2...8 {
        check(g.update(fixture(Double(i))).request.gpu.mW == 50000, "仅 GPU 回升不突然解除")
    }
    print("PASS  联合调节 \(rows.count) 档，全范围双向遍历与封顶检查")
}

func effectiveStepTests(_ defaults: Settings) {
    var c = defaults
    c[.machine].enabled = false
    c[.window] = 1
    c[.attack] = 1
    c[.release] = 2
    c[.cpuDwell] = 3
    c[.gpuDwell] = 3
    func sample(_ t: Int, _ temp: Double, _ gpu: Double?, p: Int, e: Int, cap: Int) -> Sample {
        var s = fixture(Double(t), w: 58, temp: temp)
        s.cpu = 40
        s.gpu = gpu
        s.p0.mhz = Double(p)
        s.p1.mhz = Double(p)
        s.e.mhz = Double(e)
        s.gpuTarget = cap
        s.p0Fixed = p
        s.p1Fixed = p
        s.eFixed = e
        s.fixedConflict = true
        return s
    }
    // 功耗不是降档指令。相同的处理器读数在不同温度下应有不同的处理结果。
    var first = fixture(0, w: 58, temp: 83)
    first.p0.mhz = 4512
    first.p1.mhz = 4512
    first.cpu = 40
    first.gpu = 5
    first.package = 50
    var controller = Governor(c, initial: first)
    var original = DomainRequest.stock
    for t in 0...2 {
        first.time = Double(t)
        let result = controller.update(first)
        if t < 2 {
            check(result.request == .stock, "完整窗口和持续超标前不介入")
        } else {
            original = result.request
            check(original.p == 3468 && JointLevels.all.contains(original), "超出 3°C，从实测有效档跨档降温")
        }
    }
    var pending = controller
    for t in 3...5 {
        first.time = Double(t)
        check(pending.update(first).request == original, "执行端尚在预检，不连续追降")
    }
    func settled(_ t: Int, _ temp: Double) -> Sample {
        var s = sample(t, temp, 5, p: original.p, e: original.e, cap: original.gpu.mW)
        s.clusterHold = 1
        s.package = 50
        return s
    }
    for t in 3...5 {
        check(controller.update(settled(t, 79)).request == original, "40 W CPU 与 5 W GPU 目标内保持")
    }
    var guardTest = controller
    var emergency = settled(6, 83)
    emergency.cpuPeak = c[.cpuPeak].amount
    let stopped = guardTest.update(emergency)
    check(stopped.stop && stopped.request == .stock && stopped.state == .safety, "热点保护优先于档位搜索")
    check(controller.update(settled(6, 83)).request == original, "单次升温不调档")
    let cooled = controller.update(settled(7, 83))
    check(cooled.request.p > 0 && cooled.request.p < original.p, "同一决策跳过纯 GPU 档，降低 P 核")
    print("PASS  合成温度序列 CPU 40 W / GPU 5 W，目标 80°C，79°C 保持、83°C 持续超标降低 CPU、热点保护优先")

    // 从 20 W 档直接测量量化边界。把功率误差控制在 0.1 mW 内，避免混入大步温控。
    c[.attack] = 0
    c[.powerMargin] = 0
    c[.temperature].enabled = false
    c.powerScope = .cpuGPU
    c[.machine] = Limit(enabled: true, value: 42)
    let from = DomainRequest(p: 2352, e: 2352, gpu: GPUCap(mW: 20000))
    func adjacent(_ gpu: Double?, down: Bool) -> DomainRequest? {
        var history = RollingWindow()
        var s = sample(0, 70, gpu, p: 2352, e: 2352, cap: 20000)
        s.cpu = (down ? 42.0001 : 36) - (gpu ?? 0)
        s.package = 58
        s.clusterHold = 1
        history.add(s, maxGap: 3)
        s.time = 1
        history.add(s, maxGap: 3)
        let answer = Regulation(history, s, c, partial: false)
        return answer.candidate(config: c, sample: s, from: from, position: JointLevels.all.firstIndex(of: from))?.request
    }
    for gpu: Double? in [5, 19, 19.001, 0] {
        let next = adjacent(gpu, down: true)!
        if gpu == 19.001 {
            check(next.gpu.mW == 19000 && next.p == from.p && next.e == from.e, "低于实测才允许单降 GPU")
        } else {
            check(next.p < from.p || next.e < from.e, "低功耗、缺样或刚好相等时须降低 CPU")
        }
    }
    for gpu: Double? in [5, 18.999, 19, 19.99] {
        let up = adjacent(gpu, down: false)!
        let near = (gpu ?? 0) >= 19
        check(up == DomainRequest(p: 2352, e: near ? 2352 : 2532, gpu: GPUCap(mW: near ? 21000 : 22000)),
              "回升达 95% 可单升 GPU，否则找下一 CPU 档")
    }
    var entry = fixture(0, temp: 83)
    entry.gpu = 22
    c[.machine].enabled = false
    c[.temperature].enabled = true
    c[.gpuRaisePercent] = 80
    c.automaticGPU = GPUCap(mW: 22000)
    c.automaticActuator = .gpu
    var only = Governor(c, initial: entry)
    for t in 0...4 {
        var s = fixture(Double(t), temp: 83)
        s.gpu = t == 0 ? nil : t == 1 ? 5 : 20.5
        let request = only.update(s).request
        check(request.gpu.mW == (t < 2 ? 22000 : 20000), "无可用档时保持，下一次有效降档不额外等换档间隔")
    }
    for t in 5...8 {
        var s = fixture(Double(t), temp: 70)
        s.gpu = t < 8 ? 15.999 : 16
        check(only.update(s).request.gpu.mW == (t < 8 ? 20000 : 21000), "回升占比配置生效，保持不消耗回升计时")
    }
    print("PASS  GPU 降档严格小于实测，回升 95% 和 80% 边界，缺测、间隔与无效档跳过")
}

func sourceSelectionTests(_ defaults: Settings) {
    var connected = fixture(0, w: 68)
    connected.adapter = 96
    var battery = fixture(1, w: 68)
    battery.source = "battery"
    battery.adapter = nil
    battery.batteryCurrent = -2400
    for mode in [Actuator.domains, .gpu] {
        var c = defaults
        c.automaticActuator = mode
        c[.temperature].enabled = false
        c[.machine] = Limit(enabled: true, value: 100)
        c[.adapterMargin] = Limit(enabled: true, value: 5)
        check(ActivePolicy(c, battery).displayTarget == 100, "没有离电专项目标时沿用通用功率")
        check(Governor.canStart(battery, c, now: 1) == nil, "通用目标可在电池供电时直接应用")
        var g = Governor(c, initial: connected)
        for (i, rating) in [96, 96, 96, 96, 94, 45, 140, nil, 20].enumerated() {
            var s = connected
            s.time = Double(i)
            s.adapter = rating
            let a = g.update(s)
            let expected = min(100, (rating ?? 105) - 5)
            check(!a.stop && ActivePolicy(c, s).displayTarget == Double(expected), "小幅变动和更换充电器都只更新预算")
            if i >= 3 {
                check(a.budget?.target == max(0, Double(expected - 18)), "充电器变化不清空连续功率窗口")
            }
        }
        c.powerScope = .cpuGPU
        c[.adapterMargin].enabled = false
        c[.machine].value = 40
        var direct = Governor(c, initial: connected)
        for (i, rating) in [96, nil, 18, 140, 94, 60, 96].enumerated() {
            var s = connected
            s.time = Double(i)
            s.adapter = rating
            let a = direct.update(s)
            check(!a.stop && a.budget?.target == 40, "纯 CPU + GPU 目标忽略额定功率变化与缺失")
        }
        var automatic = Governor(c, initial: connected)
        for i in 0...8 {
            var s = i % 2 == 1 ? battery : connected
            s.time = Double(i)
            check(!automatic.update(s).stop, "连续插拔不触发保护")
        }
        c[.machine].enabled = false
        c[.adapterMargin].enabled = true
        var only = Governor(c, initial: battery)
        let idle = only.update(battery)
        check(!idle.stop && idle.request == .stock && idle.state == .holding, "仅预留的策略拔电待命")
        var unknown = connected
        unknown.adapter = nil
        unknown.time = 2
        let waiting = only.update(unknown)
        check(!waiting.stop && waiting.request == .stock && waiting.reason.contains("额定"), "协商时只暂停未就绪的目标")
        unknown.time = 3
        unknown.adapter = 96
        check(!only.update(unknown).stop && ActivePolicy(c, unknown).chargerBudget == 91, "插回恢复预留")
        c[.adapterMargin].value = 100
        check(ActivePolicy(c, unknown).resolve(outside: 8) == 0, "预留超过额定值仍能给出零预算")
    }
    var manual = defaults
    manual.mode = .manual
    manual.pMHz = 3096
    manual.eMHz = 1788
    manual.gpu = .balanced
    check(DomainChannel.parameters(manual)[1].intValue & 1 == 1 && DomainChannel.parameters(defaults)[1].intValue & 1 == 1,
          "手动和自动都允许电池供电，不依赖离电条件")
    var g = Governor(manual, initial: connected)
    for i in 0...6 {
        var s = i % 2 == 1 ? battery : connected
        s.time = Double(i)
        let a = g.update(s)
        check(!a.stop && a.request == manual.manual, "手动设置跨插拔保持")
    }
    var acOnly = defaults
    acOnly.automaticActuator = .system
    var system = Governor(acOnly, initial: connected)
    let paused = system.update(battery)
    check(!paused.stop && paused.step == 1 && paused.request == .stock, "原厂接电模式离电时保留会话")
    var plugged = connected
    plugged.time = 2
    check(!system.update(plugged).stop, "原厂接电模式重新接电后继续观察")
    print("PASS  额定功率实时生效、手动跨供电保持、自动目标选择、预留待命与 AC 模式复用")
}

func supplyTests(_ defaults: Settings) {
    var c = defaults
    c[.batteryMachine] = Limit(enabled: true, value: 75)
    c[.adapterMargin].enabled = true
    c[.drain].enabled = true
    c[.drainDelay] = 1
    c[.window] = 1
    c[.attack] = 0
    var ac = fixture(0, w: 70)
    var battery = fixture(1, w: 70)
    battery.source = "battery"
    battery.adapter = nil
    battery.batteryCurrent = -3000
    check(ActivePolicy(c, ac).displayTarget == 60 && ActivePolicy(c, battery).displayTarget == 75, "离电目标替换通用值")
    check(ActivePolicy(c, battery).targets == [.temperature, .batteryMachine], "离电不使用预留")
    check(Governor.canStart(battery, c, now: 1) == nil, "允许已选择离电的自动控制")
    var g = Governor(c, initial: ac)
    _ = g.update(ac)
    check(g.update(battery).state == .warming, "供电切换重建窗口")
    battery.time = 2
    check(g.update(battery).request == .stock, "离电正常放电不触发接电保护")
    ac.time = 3
    ac.adapter = nil
    check(!g.update(ac).stop, "插电等待额定瓦数")
    ac.time = 4
    ac.adapter = 65
    let firstOnAC = g.update(ac)
    check(firstOnAC.state == .high && firstOnAC.request != .stock, "充电器额定功率一旦可用即参加判断")
    ac.time = 5
    let after = g.update(ac)
    check(!after.stop && after.request == firstOnAC.request && after.budget?.target == 40,
          "接电目标生效，读回以前不重复降档")
    battery.time = 6
    battery.lowPower = true
    let sleeping = g.update(battery)
    check(sleeping.stop && sleeping.request == .stock && sleeping.recovery == .lowPower,
          "低电量优先，保留待命原因")
    let checkMode = Protection(c, battery)
    check(checkMode.startProblem(now: 6, allowStandby: true) == nil
        && checkMode.startProblem(now: 6) != nil, "可保留意图，禁止低电量下实际接管")
    battery.batteryFault = true
    check(Protection(c, battery).startProblem(now: 6, allowStandby: true) != nil,
          "电池故障优先于低电量待命")
    battery.batteryFault = false
    battery.lowPower = false
    c[.temperature].enabled = false
    c[.machine].enabled = false
    c[.adapterMargin].enabled = false
    battery.system = 95
    c.automaticGPU = .economy
    for actuator: Actuator in [.domains, .gpu] {
        c.automaticActuator = actuator
        g = Governor(c, initial: battery)
        _ = g.update(battery)
        battery.time += 1
        check(g.update(battery).request != .stock, "离电调节")
        ac.time = battery.time + 1
        let standby = g.update(ac)
        check(!standby.stop && standby.request == .stock && ActivePolicy(c, ac).displayTarget == nil, "仅离电目标接电待命")
        battery.time += 2
        let resumed = g.update(battery)
        check(!resumed.stop && resumed.request.gpu == .economy, "拔电自动恢复原离电目标")
        battery.time += 1
        battery.batteryFault = true
        check(g.update(battery).stop, "电池告警退出")
        battery.batteryFault = false
    }
    c.automaticActuator = .system
    check(!c.hasBatteryTarget && Governor.canStart(battery, c, now: battery.time) != nil, "整机模式不改电池策略")
    print("PASS  接电离电切换、离电覆盖、仅离电待命、低电量与电池保护")
}

func topologyWaitTests(_ defaults: Settings) {
    var c = defaults
    c.powerScope = .cpuGPU
    c[.machine].value = 45
    c[.window] = 1
    c[.attack] = 0
    func input(_ t: Double) -> Sample {
        var s = fixture(t, w: 116)
        s.cpu = 38
        s.gpu = 35
        s.p0.mhz = 4512
        s.p1.mhz = 4512
        s.clusterHold = 0
        return s
    }
    var controller = Governor(c, initial: input(0))
    _ = controller.update(input(0))
    let initial = controller.update(input(1)).request
    check(initial.p > 0 && initial.gpu != .stock, "需要两个域")
    var gpuActive = input(2)
    gpuActive.gpuTarget = initial.gpu.mW
    gpuActive.gpu = Double(initial.gpu.mW) / 1000
    var indicator = ControlStatus()
    indicator.observe(gpuActive, domains: initial)
    check(indicator.holding && !gpuActive.matches(initial), "只显示已核对的 GPU，CPU 仍未生效")
    check(indicator.waitingCPU && indicator.label == "仅 GPU 生效 · CPU 预检中", "部分接管不能显示全部生效")
    var confirmed = gpuActive
    confirmed.clusterHold = 1
    confirmed.p0Fixed = initial.p
    confirmed.p1Fixed = initial.p
    confirmed.eFixed = initial.e
    indicator.observe(confirmed, domains: initial)
    check(!indicator.waitingCPU && indicator.label == "调节生效", "CPU 实际读回才显示调节生效")
    var busyCPU = controller
    var retained = initial
    for t in 2...6 {
        gpuActive.time = Double(t)
        let a = controller.update(gpuActive)
        if a.request != initial { retained = a.request; break }
    }
    check(retained.gpu.mW < initial.gpu.mW, "未获得 CPU 在线事件时仍可收紧已确认的 GPU")
    gpuActive.gpu = 1
    gpuActive.cpu = 52
    for t in 2...8 {
        gpuActive.time = Double(t)
        check(busyCPU.update(gpuActive).request == initial, "CPU 待命时不能把名义降频作为实际收益")
    }
}

// 负载中途叠加 GPU 计算，短暂少一路温度不等于功率计也断开。
// 固定相邻帧间隔，覆盖首次超标不足 1 秒、下帧仅温度缺样、再下一帧恢复。
func powerDuringTemperatureGapTests(_ defaults: Settings) {
    for scope in [PowerScope.cpuGPU, .machine] {
        var config = defaults
        config.powerScope = scope
        config[.machine] = Limit(enabled: true, value: scope == .machine ? 50 : 40)
        config[.temperature].enabled = false
        config[.meterLagMS] = 0
        config.automaticGPU = .economy
        let held = DomainRequest(p: 0, e: 0, gpu: .economy)
        func frame(_ time: Double, _ cpu: Double, _ gpu: Double, gap: Bool = false) -> Sample {
            var s = acknowledged(fixture(time, w: cpu + gpu + 10, temp: 82), held)
            s.cpu = cpu
            s.gpu = gpu
            s.cpuSensorTotal = 112
            s.validCPU = 112
            s.validGPU = gap ? 43 : 44
            s.gpuKnownGap = gap
            s.gpuVisiblePeak = 84
            s.gpuMeanUpper = gap ? 80 : nil
            s.gpuPeak = gap ? nil : 84
            s.gpuMean = gap ? nil : 77
            s.p0.mhz = 3756
            s.p1.mhz = 3756
            return s
        }
        var rising = Governor(config, initial: frame(0, 24, 14))
        for t in 0...3 {
            check(rising.update(frame(Double(t), 24, 14)).request == held, "目标内维持已核对的 GPU")
        }
        for s in [frame(4, 37, 13), frame(4.94, 38, 16)] {
            let a = rising.update(s)
            check(a.state == .high && a.request == held, "功率超标尚未持续一秒")
        }
        var interrupted = rising
        var missingMeter = rising
        let gap = frame(5.96, 38.7, 25.4, gap: true)
        let pause = rising.update(gap)
        check(pause.missing && !pause.stop && pause.request == held, "缺温度的这一帧不能发出降档")
        let resumed = rising.update(frame(6.95, 39.1, 17.1))
        check(!resumed.stop && resumed.state == .high && resumed.request != held,
              "温度恢复时功率已持续超标，不重新计时")
        check((pause.budget?.measured ?? 0) > 40, "保持时仍记录真实能量反馈")
        let dip = interrupted.update(frame(5.96, 4, 1, gap: true))
        check(dip.missing && dip.request == held && (dip.budget?.measured ?? 100) < 40,
              "保持时的实际功率回落也必须可见")
        let restart = interrupted.update(frame(6.95, 39, 30))
        check(restart.state == .high && restart.request == held, "缺样期间功率回落，超标必须重新计时")
        var invalid = gap
        invalid.gpu = nil
        check(missingMeter.update(invalid).stop, "温度缺样不能掩盖功率计失效")
    }
}


func powerTransitionTests(_ defaults: Settings) {
    // 重放持续 CPU 负载中图形任务结束前后的 PSTR、CPU、GPU 三组读数。
    // 末帧 GPU 已空闲，整机电表仍在报告上一秒的功率。
    let samples: [(Double, Double, Double)] = [
        (111.0, 19.5, 23.4), (84.9, 20.1, 24.4), (86.5, 20.0, 21.7),
        (77.4, 19.8, 23.1), (81.1, 19.9, 0)
    ]
    var history = RollingWindow()
    for (i, values) in samples.enumerated() {
        var s = fixture(Double(i), w: values.0, temp: 83.4)
        s.cpu = values.1
        s.gpu = values.2
        history.add(s, maxGap: 3)
    }
    var whole = defaults
    whole[.temperature].enabled = false
    let end = history.last!
    let falling = Regulation(history, end, whole, partial: false)
    check(falling.ready && falling.power.measured! > falling.power.target! && end.processorWatts! < falling.power.target!,
          "图形任务结束后，滚动平均仍超额且最新处理器功率已经回落")
    check(!falling.lowering && !falling.cool, "避免沿用已结束任务的功耗继续降档，也不可提前升档")
    let heat = Regulation(history, end, defaults, partial: false)
    check(heat.lowering && heat.heat > 0, "功率回落不阻止独立温度降档")

    var c = whole
    c.powerScope = .cpuGPU
    c[.machine].value = 40
    func interval(_ t: Int, cpu: Double, gpu: Double) -> Sample {
        var s = fixture(Double(t), w: cpu + gpu + 15)
        s.cpu = cpu
        s.gpu = gpu
        s.p0.mhz = 4512
        s.p1.mhz = 4512
        s.validCPU = 112
        s.validGPU = 44
        s.cpuSensorTotal = 112
        return s
    }
    var surge = RollingWindow()
    for t in 0...3 { surge.add(interval(t, cpu: 20, gpu: t == 3 ? 24 : 0), maxGap: 3) }
    let rising = Regulation(surge, surge.last!, c, partial: false)
    check(rising.ready && !rising.lowering && !rising.cool, "突然升高的实测功率阻止放宽，单帧不追降")

    // 首次预检耗时较长，完整新窗口和超标持续时间并行确认。
    var controller = Governor(c, initial: interval(0, cpu: 43, gpu: 0))
    var cap = DomainRequest.stock
    for t in 0...7 {
        let a = controller.update(interval(t, cpu: 43, gpu: 0))
        check(!a.stop, "正常等待首次读回")
        cap = a.request
    }
    check(cap.p > 0 && cap.p < 4512, "已发出 CPU 上限")
    func observed(_ t: Int, gpu: Double = 24) -> Sample {
        var s = acknowledged(interval(t, cpu: 37, gpu: gpu), cap)
        s.p0.mhz = Double(cap.p)
        s.p1.mhz = Double(cap.p)
        return s
    }
    for t in 8...9 {
        check(controller.update(observed(t)).request == cap, "等待新窗口时不提前换档")
    }
    var intermittent = controller
    check(controller.update(observed(10)).request == cap, "持续超额也必须取得完整窗口")
    let lowered = controller.update(observed(11))
    check(!lowered.stop && lowered.request.p > 0 && lowered.request.p < cap.p,
          "完整的新功率窗口已连续超额，避免重复等待")
    _ = intermittent.update(observed(10, gpu: 0))
    let first = intermittent.update(observed(11))
    check(!first.stop && first.request == cap, "新窗口中途回落，应重新确认持续时间")
    check(intermittent.update(observed(12)).request.p < cap.p, "再次持续超标后仍能正常降档")
}


func returningTemperatureTests(_ defaults: Settings) {
    var c = defaults
    c[.machine].enabled = false
    func warm(_ i: Int, _ temperature: Double?) -> Sample {
        var s = fixture(Double(i), w: 133, temp: temperature ?? 65)
        s.cpu = 43
        s.gpu = 34
        s.p0.mhz = 4512
        s.p1.mhz = 4512
        s.validGPU = 44
        s.cpuSensorTotal = 112
        s.validCPU = temperature == nil ? 61 : 112
        if temperature == nil {
            s.cpuMean = nil
            s.cpuPeak = nil
            s.visiblePeak = 93
            s.knownGap = true
            s.referenceCPU = 83
            s.trustedCount = 61
            s.unavailableTp = 51
        }
        return s
    }
    var hotConfig = c
    hotConfig[.adapterMargin].enabled = true
    var resumed = Governor(hotConfig, initial: warm(0, 93), confirmedHot: true)
    var cooled = resumed
    var unsafe = resumed
    check(resumed.update(warm(1, 94)).request.p > 0, "高温已确认，下一份完整样本立即送出降档，不等待功率窗口")
    check(cooled.update(warm(1, 72)).request == .stock, "恢复后温度回落不沿用超温判定")
    check(unsafe.update(warm(1, 102)).stop, "高温恢复仍执行硬保护")
    var g = Governor(c, initial: warm(0, nil))
    for i in 0...5 {
        let a = g.update(warm(i, nil))
        check(!a.stop && a.request == .stock, "参考温度即使很高也不代表完整均温")
    }
    var blip = g
    check(blip.update(warm(6, 85)).request == .stock && blip.update(warm(7, 76)).request == .stock,
          "刚恢复的一次热读数不绕过持续时间")
    check(g.update(warm(6, 80.4)).request == .stock, "恢复首个完整读数开始确认趋势")
    let request = g.update(warm(7, 82.8)).request
    check(request == DomainRequest(p: 2352, e: 2352, gpu: GPUCap(mW: 19000)),
          "持续升温时使用联合负载的低热量入口")
    var trace = RollingWindow()
    let falling = [85.0, 84, 83, 81.6, 80.6, 80.1]
    for (i, temp) in falling.enumerated() { trace.add(warm(i, temp), maxGap: 3) }
    let response = Regulation(trace, warm(5, 80.1), c, partial: false)
    check(response.slope < 0 && !response.lowering && !response.cool, "已快速降温时既不追降也不立即回升")
    var afterGPU = RollingWindow()
    for i in 0...5 {
        var frame = warm(i, i >= 4 ? 82 : 78)
        if i == 3 {
            frame.validGPU = 43
            frame.gpuPeak = nil
            frame.gpuMean = nil
            frame.gpuVisiblePeak = 77
            frame.gpuKnownGap = true
        }
        afterGPU.add(frame, maxGap: 3)
    }
    let recoveredHeat = Regulation(afterGPU, warm(5,82), c, partial:false)
    check(recoveredHeat.ready && recoveredHeat.lowering && !recoveredHeat.cool,
          "GPU 完整读数恢复后不必等缺样离开窗口才响应高温")
    var limit = defaults
    limit[.machine] = Limit(enabled: true, value: 40)
    let sample = warm(0, nil)
    var power = Governor(limit, initial: sample)
    for t in 0...4 {
        let y = power.update(warm(t, nil))
        check(y.request.p == 0 && y.request.e == 0, "测温不足不启动 CPU")
        if t == 4 { check(y.request.gpu.mW < 34000, "功率信号完整时允许单独降低 GPU") }
    }
    var matched = c
    matched.automaticGPU = .economy
    var holding = Governor(matched, initial: warm(0, 75))
    _ = holding.update(warm(0,75))
    var valid = warm(1, 75)
    valid.gpuTarget = 20000
    valid.clusterHold = 0
    _ = holding.update(valid)
    var brief = valid
    brief.time = 2
    brief.validGPU = 43
    brief.gpuPeak = nil
    brief.gpuMean = nil
    brief.gpuVisiblePeak = 72
    brief.gpuKnownGap = true
    brief.gpuMeanUpper = 73
    var continuing = holding
    let current = continuing.update(brief)
    check(current.missing && !current.stop && current.request.gpu == .economy, "已核对且有充分温度余量的单帧缺样原档等待")
    valid.time = 3
    check(!continuing.update(valid).stop, "正常刷新后不重启控制")
    var localized = holding
    var gradient = brief
    gradient.gpuVisiblePeak = 96
    gradient.gpuMeanUpper = (42.0 * 85 + 96 + 160) / 44
    let preserved = localized.update(gradient)
    check(!preserved.stop && preserved.missing && preserved.request.gpu == .economy,
          "一个 96°C 可见热点不能代替剩余 42 个 85°C 的实际读数")
    check(gradient.gpuMean == nil && gradient.temperature == nil && gradient.displayTemperature == nil,
          "安全上界不能用来显示均温或进入反馈")
    for invalid: Double? in [nil, 0, .nan, .infinity, defaults[.gpuMean].amount - Double(defaults[.handbackGap])] {
        var risk = holding
        gradient.gpuMeanUpper = invalid
        check(risk.update(gradient).stop, "未取得均温上界或上界触及回差立即归还")
    }
    var tooHot = holding
    brief.gpuVisiblePeak = 101
    check(tooHot.update(brief).stop, "靠近保护值不能依靠缺项宽限继续")
    brief.gpuVisiblePeak = 72
    var notOurs = holding
    brief.gpuTarget = 21000
    let foreign = notOurs.update(brief)
    check(foreign.stop && foreign.recovery == nil, "硬件读回冲突不得当作普通缺样自动接管")
    brief.gpuTarget = 20000
    _ = holding.update(brief)
    brief.time = 3.1
    let expired = holding.update(brief)
    check(expired.stop && expired.request == .stock && expired.recovery == .coverage, "超时则归还，由会话统一决定是否重试")
    var recovered = continuing
    var high = valid
    high.time = 4
    high.cpuMean = 81
    high.cpuPeak = 90
    _ = recovered.update(high)
    high.time = 5
    high.validGPU = 43
    high.gpuPeak = nil
    high.gpuMean = nil
    high.gpuKnownGap = true
    high.gpuVisiblePeak = 77
    high.gpuMeanUpper = 78
    check(recovered.update(high).missing, "缺样帧保留原档")
    high.time = 5.99999
    high.validGPU = 44
    high.gpuPeak = 79
    high.gpuMean = 76
    high.gpuKnownGap = false
    high.cpuMean = 82
    high.gpu = 20
    let lower = recovered.update(high)
    check(lower.request.p > 0 || lower.request.gpu.mW < 20000,
          "一秒内持续升温，GPU 恢复时利用完整 CPU 趋势及时降档")
    var lowerBound = RollingWindow()
    for (i,temperature) in [78.0,78.3,78.7,79.1,79.5,79.9].enumerated() {
        var f = warm(i,temperature)
        if i == 4 {
            f.gpuMean = nil
            f.gpuPeak = nil
            f.gpuVisiblePeak = 82
            f.gpuKnownGap = true
            f.validGPU = 43
        }
        lowerBound.add(f, maxGap: 3)
    }
    let predictive = Regulation(lowerBound, warm(5,79.9), c, partial:false)
    check(predictive.slope > 0.3 && predictive.lowering && !predictive.cool, "单路停报不能破坏连续 CPU 升温证据")
    var pause = Governor(c, initial: warm(0, 75))
    var gap = warm(0, 75)
    gap.gpuMean = nil
    gap.gpuPeak = nil
    gap.gpuKnownGap = true
    gap.gpuVisiblePeak = 75
    gap.validGPU = 43
    gap.clusterHold = 0
    check(pause.update(gap).awaitingCoverage, "已知 GPU 缺样先撤回请求")
    for t in 1...5 {
        var x = warm(t, 85)
        x.clusterHold = 0
        let action = pause.update(x)
        check(action.awaitingCoverage && action.request == .stock, "缓存的 GPU 均温不能充当新快照")
    }
    var x = warm(6, 85)
    x.clusterHold = 0
    x.gpuMean = 60
    _ = pause.update(x)
    x.time = 7
    check(!pause.update(x).awaitingCoverage, "原厂已归还且 GPU 读数刷新才重新调节")
    gap.gpuVisiblePeak = 105
    var hot = Governor(c, initial: gap)
    check(hot.update(gap).stop, "部分 GPU 的可见热点仍触发硬保护")
    gap.gpuVisiblePeak = 75
    gap.gpuTarget = 20000
    c[.retryLimit] = 0
    var noRetry = Governor(c, initial: gap)
    check(noRetry.update(gap).stop, "关闭重试时失去受控 GPU 测温立即停止")
    // 14 线程 + Metal 冷启动实测的两种缺样时序。
    var watts = defaults
    watts[.temperature].enabled = false
    watts.powerScope = .cpuGPU
    watts[.machine].value = 40
    func loaded(_ i: Int, gap: Bool = false) -> Sample {
        var s = warm(i, 80)
        s.clusterHold = 0
        s.gpuMean = Double(66 + i)
        if gap {
            s.gpuKnownGap = true
            s.validGPU = 43
            s.gpuMean = nil
            s.gpuPeak = nil
            s.gpuVisiblePeak = 79
            s.gpuMeanUpper = 80
        }
        return s
    }
    var starting = Governor(watts, initial: loaded(0))
    for t in 0...2 { _ = starting.update(loaded(t)) }
    check(starting.update(loaded(3, gap:true)).awaitingCoverage, "接管前缺样要等 GPU 刷新")
    check(starting.update(loaded(4)).request == .stock, "第一份新快照不能单独批准写入")
    let fresh = starting.update(loaded(5))
    check(fresh.budget?.measured == 77 && fresh.request == .stock, "测温缺样不会抹掉有效的功率窗口")
    let first = starting.update(loaded(6)).request
    check(first.p > 0 && first.gpu != .stock, "读数恢复并满足持续时间后不多等一个功率窗口")
    var firstGPU = loaded(7)
    firstGPU.gpuTarget = first.gpu.mW
    firstGPU.clusterHold = 1
    check(starting.update(firstGPU).request == first, "GPU 已生效且 CPU 在预检")
    var pending = loaded(8, gap:true)
    pending.gpuTarget = first.gpu.mW
    pending.clusterHold = 1
    var wrong = starting
    var mismatch = pending
    mismatch.p0Fixed = 4512
    check(wrong.update(mismatch).stop, "只读回一个 CPU 簇不能误当成未接管")
    var hotPending = starting
    var tooClose = pending
    tooClose.gpuVisiblePeak = 102
    check(hotPending.update(tooClose).stop, "预检也需要 GPU 热点余量")
    let held = starting.update(pending)
    check(!held.stop && held.missing && held.request == first && held.reason.contains("预检"),
          "预检中出现单帧已知 GPU 缺样，保持已核对的 GPU，不提升任何上限")
    let confirmed = starting.update(acknowledged(loaded(9), first))
    check(!confirmed.stop && confirmed.request == first, "完整读数与 CPU 读回恢复后继续")
    var cpuLoss = starting
    var idle = acknowledged(warm(10, nil), first)
    idle.visiblePeak = 80
    let keptGPU = cpuLoss.update(idle)
    check(!keptGPU.stop && keptGPU.request == DomainRequest(gpu: first.gpu) && cpuLoss.waitingForCPUCooling,
          "已知 CPU 成组停报仅撤回 CPU，保留已核对 GPU 目标")
    var split = starting
    var loss = acknowledged(loaded(10), first)
    loss.validGPU = 41
    loss.gpuMean = nil
    loss.gpuPeak = nil
    loss.gpuVisiblePeak = 66.39
    let cpuOnly = DomainRequest(p: first.p, e: first.e)
    let isolated = split.update(loss)
    check(!isolated.stop && isolated.request == cpuOnly && isolated.missing, "41/44 路仅撤回 GPU，保持双 P 和 E 上限")
    var conflict = starting
    var foreignCPU = loss
    foreignCPU.clusterHold = 0
    check(conflict.update(foreignCPU).stop, "不能在核心簇保持失效时保留 CPU")
    var danger = starting
    loss.gpuVisiblePeak = 109
    check(danger.update(loss).stop, "缺样不能屏蔽可见热点硬保护")
    check(split.update(acknowledged(loaded(11), cpuOnly)).request == cpuOnly, "单帧恢复不能重写 GPU")
    check(split.update(acknowledged(loaded(12), cpuOnly)).request == first, "核对并刷新后只恢复 GPU")
    print("PASS  已知停报和实测连续高温分开判断，恢复后仍执行回差与确认")
}

func powerBudgetTests(_ defaults: Settings) {
    var whole = defaults
    whole[.machine].value = 50
    whole[.temperature].enabled = false
    var direct = whole
    direct.powerScope = .cpuGPU
    direct[.machine].value = 40
    var sameNumbers = whole
    sameNumbers.powerScope = .cpuGPU
    check(!whole.sameControl(as: sameNumbers), "口径不同必须重新应用")
    func reading(_ t: Int, chip: Double = 46, external: Double = 10) -> Sample {
        var s = fixture(Double(t), w: chip + external)
        s.package = chip + 5
        s.gpu = min(12, chip / 2)
        s.cpu = chip - (s.gpu ?? 0)
        s.p0.mhz = 4512
        s.p1.mhz = 4512
        s.e.mhz = 2592
        s.cpuDeltaMJ = t % 2 == 0 ? 44000 : 0
        s.aneDeltaMJ = t % 2 == 0 ? 4000 : 0
        s.dramDeltaMJ = t % 2 == 0 ? 6000 : 0
        return s
    }
    var a = Governor(whole, initial: reading(0))
    var b = Governor(direct, initial: reading(0))
    for i in 0...4 {
        let x = a.update(reading(i))
        let y = b.update(reading(i, external: 77))
        if i >= 3 {
            check(x.budget?.target == 40 && y.budget?.target == 40, "整机扣除外部消耗一次，CPU + GPU 完全独立")
            check(x.budget?.outside == 10 && y.budget?.outside == nil, "输入口径隔离")
            check(x.budget?.measured == 46 && x.budget?.readOnly.dram == 3 && x.budget?.readOnly.ane == 2,
                  "已包含的 ANE 和内存不二次扣账")
        }
        check(x.request == y.request && x.state == y.state && !x.stop && !y.stop, "相同 CPU + GPU 预算共用响应")
        if i == 4 { check(x.request.p != 0 && x.request.p < 4512, "持续超标产生真实降档") }
    }
    var missing = reading(0)
    missing.system = nil
    check(Governor.canStart(missing, direct, now: 0) == nil, "纯 CPU + GPU 不依赖 PSTR")
    check(Governor.canStart(missing, whole, now: 0) != nil, "整机不能在缺 PSTR 时套用原瓦数")
    missing = reading(0)
    missing.package = nil
    for mode in [whole, direct] {
        check(Governor.canStart(missing, mode, now: 0) == nil, "两种口径均不依赖封装功率")
        for key in [\Sample.cpu, \Sample.gpu] {
            for invalid: Double? in [nil, .nan, -1, .infinity] {
                var s = reading(0)
                s[keyPath: key] = invalid
                check(Governor.canStart(s, mode, now: 0) != nil, "CPU 或 GPU 缺失时不拼接虚假功率")
            }
        }
    }
    direct[.adapterMargin] = Limit(enabled: true, value: 5)
    check(ActivePolicy(direct, reading(0)).resolve(outside: 30) == 30, "65 W 充电器减预留再扣外部开销")
    check(ActivePolicy(direct, reading(0)).resolve(outside: 10) == 40, "充电器有余量时更低的 CPU + GPU 上限生效")
    check(ActivePolicy(whole, reading(0)).resolve(outside: 55) == 0, "其他负载已超标，预算不能为负数")
    var battery = reading(0)
    battery.source = "battery"
    battery.adapter = nil
    direct[.batteryMachine] = Limit(enabled: true, value: 28)
    check(ActivePolicy(direct, battery).resolve(outside: nil) == 28 && direct.label(.batteryMachine) == "离电 CPU + GPU 功率",
          "离电目标同步切换口径且不减充电器预留")
    var h = RollingWindow()
    for t in 0...14 {
        let chip: Double = (4...8).contains(t) ? 60 : 12
        var s = reading(t, chip: chip)
        s.system = (5...9).contains(t) ? 70 : 22
        h.add(s, maxGap: 3)
        if t >= 3 { check(h.outsideWatts(lag: 1.5) == 10, "延迟的负载边缘不进入外部估计") }
    }
    var s = reading(15)
    s.source = "battery"
    h.add(s, maxGap: 3)
    check(h.outsideWatts(lag: 1.5) == nil, "切换供电后无陈旧外部负载")
    var varied = RollingWindow()
    for i in 0...10 {
        var x = reading(i, chip: 36, external: i < 6 ? 10 : 17)
        x.cpu = 28
        x.gpu = 8
        x.package = i % 2 == 0 ? 81 : 9
        varied.add(x, maxGap: 3)
        let m = PowerBudget(varied, config: whole, sample: x)
        let p = PowerBudget(varied, config: direct, sample: x)
        if i >= 4 {
            check(p.measured == 36 && p.target == 40, "CPU + GPU 直接目标不受其他负载或封装读数影响")
            check(m.measured == 36 && m.target == (i < 7 ? 40 : 33), "整机目标实时扣减其他负载，忽略单帧尖峰")
        }
    }
    // 真实采样间隔的微小抖动曾让三秒窗口包含四个等权值。
    // 旧帧只覆盖约三微秒，应由最近两份完整读数决定中位数。
    for offset in [-0.00001, 0, 0.00001] {
        var edge = RollingWindow()
        for (i, time) in [0.0, 1, 2, 3.000013958, 3.999992541, 4.999997208, 6.000010833 + offset].enumerated() {
            var r = reading(i, chip: 33, external: i <= 4 ? 52 : 34)
            r.time = time
            edge.add(r, maxGap: 3)
        }
        check(abs((edge.outsideWatts(lag: 1.5) ?? 0) - 34) < 0.001,
              "整机差额中位数依据实际覆盖时长，不受三秒边界抖动影响")
        let forward = PowerBudget(edge, config: whole, sample: edge.last!)
        check(abs((forward.target ?? 0) - 16) < 0.001 && abs(forward.recentBudgetDrop) < 0.001,
              "上个档位的高差额退窗后，立即使用新预算")
    }
    var bursts = RollingWindow()
    for (i,time) in [0.0, 1, 2, 3, 4, 4.1, 4.2, 4.3, 4.4].enumerated() {
        var r = reading(i, chip: 25, external: i < 5 ? 19 : 44)
        r.time = time
        bursts.add(r, maxGap: 3)
    }
    check(abs((bursts.outsideWatts(lag: 1.5) ?? 0) - 19) < 0.001,
          "短时间成批采样的尖峰不主导三秒窗口")
    var ramp = RollingWindow()
    var rising = reading(0)
    for t in 0...10 {
        let hot = t >= 5
        rising = reading(t, chip: hot ? 80 : 5, external: hot ? 59 : 13)
        rising.cpu = hot ? 42 : 4
        rising.gpu = hot ? 38 : 1
        ramp.add(rising, maxGap: 3)
        if t == 7 {
            var limit = whole
            limit[.machine].value = 90
            let first = Regulation(ramp, rising, limit, partial: false)
            check(first.power.target == 31 && first.power.recentBudgetDrop == 46, "预算跟随其他负载实时下调")
            let movement = first.candidate(config: limit, sample: rising, from: .stock, position: nil)
            check((movement?.request.p ?? 0) >= 2616, "预算同时急降时避免过度压低首档")
        }
    }
    var stable = whole
    stable[.machine].value = 90
    let settled = Regulation(ramp, rising, stable, partial: false)
    check(settled.power.target == 31 && settled.power.recentBudgetDrop == 0, "差额稳定后恢复正常增益")
    let reduction = settled.candidate(config: stable, sample: rising, from: .stock, position: nil)?.request
    let expectedSaving = reduction.map { settled.savings(from: .stock, to: $0, sample: rising, pendingCPU: false) }
    check((32.75...33.75).contains(expectedSaving ?? 0) && reduction?.p == 2868 && reduction?.gpu.mW == 26000,
          "超额 49 W 时以 32.75 W 为本轮削减目标，选到首个足够的有效档位")

    // 单线程加图形满载。模拟完整 GPU 读数及 CPU 低负载时的已知分组停报。
    var machine60 = whole
    machine60[.machine].value = 60
    func gpuLoad(_ t: Int, _ watts: Double, _ total: Double, _ current: DomainRequest) -> Sample {
        var s = reading(t, chip: 10 + watts)
        s.gpu = watts
        s.cpu = 10
        s.system = total
        s.cpuMean = nil
        s.cpuPeak = nil
        s.knownGap = true
        s.referenceCPU = 78
        s.visiblePeak = 94
        s.validCPU = 67
        s.cpuSensorTotal = 112
        s.unavailableTp = 45
        s.validGPU = 44
        s.gpuMean = 83
        s.gpuPeak = 91
        return acknowledged(s, current)
    }
    var limited = Governor(machine60, initial: gpuLoad(0, 44, 106, .stock))
    var target = DomainRequest.stock
    for t in 0...4 { target = limited.update(gpuLoad(t, 44, 106, .stock)).request }
    check(target.p == 0 && target.e == 0 && (16000...19000).contains(target.gpu.mW),
          "整机 106 W 超出 60 W，CPU 待测时首步只收紧 GPU，留出次轮修正空间")
    let level = Double(target.gpu.mW) / 1000
    var highPower = limited
    for t in 5...7 {
        let old = limited.update(gpuLoad(t, t == 5 ? 37 : level, t <= 6 ? 106 : 57, target))
        check(old.request == target && !old.stop, "新档完整窗口到来前，旧读数不能造成重复追降")
        if t == 5 {
            var thermal = limited
            var danger = gpuLoad(6, level, 57, target)
            danger.gpuPeak = machine60[.gpuPeak].amount
            check(thermal.update(danger).stop, "读回后一秒仍在等待功率窗口，硬保护立即触发")
        }
        let persistent = highPower.update(gpuLoad(t, level, 76, target))
        check(persistent.request == target && !persistent.stop, "超额持续时也等待窗口更新")
    }
    let settledGPU = limited.update(gpuLoad(8, level, 57, target))
    check(settledGPU.request == target && (settledGPU.budget?.target ?? 0) > 10 + level,
          "实测已回落，新的差额使当前档位满足目标")
    let aligned = highPower.update(gpuLoad(8, level, 76, target))
    check(aligned.budget?.alignmentDelayMS == 1000 && aligned.request == target, "额外等待整机计量对齐，避免追降")
    let persistent = highPower.update(gpuLoad(9, level, 76, target))
    check(persistent.request.gpu.mW < target.gpu.mW, "完整窗口后超额仍在则继续降档")
    var directOnly = machine60
    directOnly.powerScope = .cpuGPU
    let testMeter = PowerBudget(ramp, config: directOnly, sample: rising)
    check(testMeter.alignmentDelayMS == 0, "纯 CPU + GPU 目标不等待整机表")
    // 14 线程联合负载。第二次超额突然放大时应及时降低有效档，但不按单拍峰值连跨到底。
    let both = DomainRequest(p: 2352, e: 2532, gpu: GPUCap(mW: 22000))
    func atPower(_ other: Double, _ hot: Bool = false) -> (Sample, Regulation) {
        var h = RollingWindow()
        for t in 0...5 {
            var s = acknowledged(reading(t, chip: 40, external: other), both)
            s.cpu = 17
            s.gpu = 23
            s.cpuMean = hot ? 87 : 75
            s.p0.mhz = 2352
            s.p1.mhz = 2352
            s.e.mhz = 2532
            h.add(s, maxGap: 3)
        }
        var config = machine60
        config[.temperature].enabled = hot
        return (h.last!,Regulation(h,h.last!,config,partial:false))
    }
    let (_,minor) = atPower(23)
    let (busy,wave) = atPower(46)
    let pos = JointLevels.all.firstIndex(of: both)!
    let smoothed = wave.candidate(config: machine60, sample: busy, from: both, position: pos, previous: minor.power)!
    let continued = wave.candidate(config: machine60, sample: busy, from: both, position: pos, previous: wave.power)!
    let unfiltered = wave.candidate(config: machine60, sample: busy, from: both, position: pos)!
    check(smoothed.index < pos && smoothed.index > continued.index && unfiltered.index == continued.index,
          "3 W 到 26 W 的超额仍按时降档，下一拍持续超额才使用全幅")
    let (_,shrinking) = atPower(25)
    check(shrinking.candidate(config: machine60, sample: busy, from: both, position: pos, previous: wave.power)?.index ==
          shrinking.candidate(config: machine60, sample: busy, from: both, position: pos)?.index,
          "偏差已下降时不追赶历史峰值")
    let (heating,thermalRise) = atPower(46, true)
    let thermalStep = thermalRise.candidate(config: machine60, sample: heating, from: both, position: pos,
                                            previous: minor.power)!
    check(thermalStep.index <= smoothed.index && thermalRise.heat > 0, "独立温度降档不被功率平滑阻止")
    // 10 线程 + Metal 实测。剩余约 3.3 W 时，若单升 GPU 的 95% 条件未满足，
    // 下一候选会同时提高 P 核和 GPU。组合成本超过余量，不能按单个 1 W 步长判断。
    let held = DomainRequest(p: 2088, e: 2112, gpu: GPUCap(mW: 16000))
    func raiseDecision(_ cpu: Double, _ gpu: Double, target: Int) -> DomainRequest? {
        var policy = machine60
        policy.powerScope = .cpuGPU
        policy[.machine].value = target
        var window = RollingWindow()
        for t in 0...3 {
            var s = acknowledged(reading(t), held)
            s.cpu = cpu
            s.gpu = gpu
            s.p0.mhz = 2088
            s.p1.mhz = 2088
            s.e.mhz = 2112
            window.add(s, maxGap: 3)
        }
        let s = window.last!
        let decision = Regulation(window, s, policy, partial: false)
        check(decision.cool, "功率回差满足，独立检验下一档的增量")
        return decision.candidate(config: policy, sample: s, from: held, position: JointLevels.all.firstIndex(of: held))?.request
    }
    check(raiseDecision(13.5, 15.15, target: 32) == nil, "余量不足，避免联合升档后反复超额")
    check(raiseDecision(13.5, 15.15, target: 36)?.p == 2352, "功率回落后可以通过同一候选升档")
    check(raiseDecision(13.5, 15.3, target: 32) == DomainRequest(p: 2088, e: 2112, gpu: GPUCap(mW: 17000)),
          "GPU 达到回升条件后仍可单升 1 W")
    let parameters = DomainChannel.parameters(whole).map(\.intValue)
    check(parameters[2...3] == [99819759, 113625000], "实机保护精度传递")
    for key in [Rule.cpuMean, .cpuPeak, .gpuMean, .gpuPeak] {
        var over = reading(0)
        let threshold = whole[key].amount
        switch key {
        case .cpuMean: over.cpuMean = threshold
        case .cpuPeak: over.cpuPeak = threshold
        case .gpuMean: over.gpuMean = threshold
        default: over.gpuPeak = threshold
        }
        var safety = Governor(whole, initial: over)
        let action = safety.update(over)
        check(action.recovery == .temperature && action.stop && action.request == .stock, "四个小数保护值含等号")
    }
    print("PASS  整机和 CPU + GPU 统一控制、错时抑制、只读功耗、充电器、四项精确保护")
}

@main struct MenuBarTests {
    static func main() throws {
        let args = CommandLine.arguments
        let config = try Settings.load(URL(fileURLWithPath: args[1]))
        if args.count == 4 {
            // Raw lab snapshots lack AGX ownership fields. Supply only these
            // from the healthy fixture, preserving the recorded platform data.
            let records = try String(contentsOfFile: args[3],encoding: .utf8).split(separator: "\n")
            var controller: Governor?
            var waiting = 0
            var requests = 0
            for line in records {
                var values = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String:Any]
                let stamp = values["time"] as! Double
                values.merge(["MaxGPUAbsolutePower":112899, "GPUMaxPower":112899, "PPMGPUPowerMax":112899,
                              "PPMPerfMax":65536, "CLTMPerfMax":65536]) { original,_ in original }
                let sample = Sample(values,time:stamp)
                if controller == nil { controller = Governor(config,initial:sample) }
                let advice = controller!.update(sample)
                if sample.waitingForTemperature { waiting += 1 }
                if advice.request != .stock { requests += 1 }
                check(!advice.stop && !advice.missing && sample.displayTemperature != nil, advice.reason)
            }
            check(waiting > 0 && waiting < records.count, "回放应覆盖缺样与恢复")
            print("PASS",config.controlSummary,records.count,"次，参考温度",waiting,"次，非原厂请求",requests,"次")
            return
        }
        let folder = URL(fileURLWithPath: args[2]).appendingPathComponent("preferences-tests")
        topologyWaitTests(config)
        returningTemperatureTests(config)
        powerDuringTemperatureGapTests(config)
        powerTransitionTests(config)
        powerBudgetTests(config)
        effectiveStepTests(config)
        jointTests(config)
        sourceSelectionTests(config)
        supplyTests(config)
        try domainTests(config)
        try settingsTests(config, folder)
        try modeSelectionTests(config, folder)
        policyTests(config)
        indicatorTests(config)
        resultTests()
        standbyTests(config)
        partialTemperatureTests(config)
        try modeTests(folder)
        print("PASS  \(checks) 项菜单栏策略、配置、会话与原厂模式模拟检查，未调用硬件写入")
    }
}
