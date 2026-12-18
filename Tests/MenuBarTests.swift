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
    return sample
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
    for key: Rule in [.pAbove, .eAbove, .package, .adapterMargin] { auto[key].enabled = true }
    check(
        auto.controlSummary
            == "较高均温 80 °C, 整机功率 60 W, 封装功率 35 W, 充电器预留 5 W, P 核超过 3756 MHz 达 65 %, E 核超过 2592 MHz 达 65 %",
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
    c[.package].enabled = true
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
    hot.cpuPeak = 111
    hot.time += 1
    check(g.update(hot).stop && g.update(hot).request == .stock, "手动仍受热点保护")
    c.mode = .automatic
    check(c.actuator == .system && c.activeTargets.contains(.pAbove), "自动恢复整机设置")
    check(c.machineBudget(hot) == nil, "启用预留时不猜测未知额定功率")
    c[.machine].value = 55
    check(c.machineBudget(fixture()) == 55, "整机目标更低")
    c[.machine].value = 85
    check(c.machineBudget(fixture()) == 60, "预留目标更低")
    c.automaticActuator = .gpu
    check(c.gpuCap == .stock && c.manualGPU == .balanced, "自动上限独立于手动档")
    c = defaults
    for rule in c.activeTargets { c[rule].enabled = false }
    c.gpu = .economy
    check(Governor.canStart(fixture(), c, now: 0) != nil, "无目标不启动自动调节")
    let url = dir.appendingPathComponent("legacy.json")
    var previous = try JSONSerialization.jsonObject(with: JSONEncoder().encode(defaults)) as! [String: Any]
    var priorLimits = previous["limits"] as! [String: Any]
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
        check(step == (i < 18 ? 0 : i < 22 ? 1 : 2), "持续满载仍逐档回升")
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
        { $0.thermal = 1 }, { $0.source = "battery" }, { $0.batteryFault = true },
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
        { $0.cpuPeak = 110 }, { $0.gpuPeak = 104 }, { $0.batteryMax = 46 },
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
    check(g.update(s).stop, "PD 改变退出")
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
    check(c.threshold(.adapterMargin, sample: base) == 60, "65W 预留 5W")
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
    for test in ["exit", "release", "foreign", "expired", "fail", "auto", "continuous"] {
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
              elif [ "$1" = -g ]; then echo "AC Power"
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
        if test == "foreign" || test == "fail" {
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
        { $0.visiblePeak = 110 }, { $0.warning = true }, { $0.batteryMax = 46 },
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
    s.visiblePeak = 108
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

func indicatorTests() {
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
    check(status.indicator == .yielded, "同一拍低电量和外部改值")
}

func domainTests(_ defaults: Settings) throws {
    var guards = defaults
    guards[.followMean].value = 82
    guards[.followPeak].enabled = false
    guards[.battery].value = 39
    guards.lidGuard = false
    let params = DomainChannel.parameters(guards).map { $0.intValue }
    check(params == [guards[.heartbeat], guards.supportsBattery ? 1 : 0, 82, 0, 39, 0], "后台服务传递独立保护和关闭状态")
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
    let first = g.update(fixture(1, w: 88)).request
    check(first == DomainRequest(p: 3300, e: 2532, gpu: GPUCap(mW: 34000)), "首次只要 CPU 降档即可，不强求 GPU 一起触顶")
    check(JointLevels.all.contains(first), "三域使用同一位置")
    for i in 2...3 { check(g.update(fixture(Double(i), w: 90)).request == first, "防振荡") }
    let lower = g.update(fixture(4, w: 90)).request
    check(lower == DomainRequest(p: 3096, e: 2532, gpu: .balanced), "跳过 33 W 和 32 W 的纯 GPU 调整")
    var idle = fixture(5, w: 10)
    idle.e.active = 0.01
    idle.p0.active = 0.05
    idle.p1.active = 0.01
    idle.gpu = 1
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
    check(status.indicator == .yielded, "三域退让")
    var bad = fixture()
    bad.cpuPeak = 110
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
        { $0.cpuPeak = 111 }, { $0.gpuPeak = 101 }, { $0.lidClosed = true },
        { $0.batterySpread = 6 }, { $0.lowPower = true }, { $0.source = "battery" },
        { $0.adapter = 75 }, { $0.gpuPPM = 20000 },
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
    for cap in [GPUCap.stock, .economy, GPUCap(mW: 5000)] {
        c.automaticGPU = cap
        var target = [DomainRequest]()
        for var row in rows {
            if row.gpu.mW > cap.mW { row.gpu = cap }
            if target.last != row { target.append(row) }
        }
        var t = 0.0
        func next(_ hot: Bool) -> Sample {
            var s = fixture(t, w: hot ? 100 : 20)
            t += 1
            s.p0.mhz = 4512
            s.p1.mhz = 4512
            s.gpu = 50
            s.p0.active = hot ? 0.01 : 1
            s.p1.active = hot ? 0.01 : 1
            s.e.active = hot ? 0 : 1
            s.gpuActive = hot ? 0 : 1
            return s
        }
        let initial = next(true)
        var g = Governor(c, initial: initial)
        _ = g.update(initial)
        var actual = [DomainRequest]()
        for _ in 0...target.count * 4 {
            let a = g.update(next(true))
            check(!a.stop && a.request.gpu.mW <= cap.mW, "联合档位受用户上限约束")
            if actual.last != a.request { actual.append(a.request) }
        }
        check(actual == Array(target.reversed().drop(while: { $0.p == 4512 })), "持续超标不跳过有效档")
        actual = [actual.last!]
        for _ in 0...target.count * 4 {
            let a = g.update(next(false))
            check(!a.stop && a.request.p != 0 && a.request.e != 0 && a.request.gpu != .stock, "回升保持控制")
            if actual.last != a.request { actual.append(a.request) }
        }
        check(actual == target, "满载冷却逐档回升，跳过封顶重复值")
    }
    c.automaticGPU = .stock
    var sparse = fixture(0, w: 90)
    sparse.p0.mhz = nil
    sparse.p1.mhz = nil
    sparse.e.mhz = nil
    sparse.gpu = 5.2
    var g = Governor(c, initial: sparse)
    _ = g.update(sparse)
    sparse.time = 1
    check(g.update(sparse).request == DomainRequest(gpu: GPUCap(mW: 5000)), "缺频时只控制 GPU")
    check(g.update(fixture(2, w: 90)).request == rows.first!, "最低档可加入恢复读数的簇")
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
    var controller = Governor(c, initial: first)
    for t in 0...2 {
        first.time = Double(t)
        let result = controller.update(first)
        if t < 2 {
            check(result.request == .stock, "完整窗口和持续超标前不介入")
        } else {
            check(
                result.request == DomainRequest(p: 4416, e: 2532, gpu: GPUCap(mW: 49000)), "轻载 GPU 不把首次 CPU 请求拉到最低档"
            )
        }
    }
    let original = DomainRequest(p: 4416, e: 2532, gpu: GPUCap(mW: 49000))
    for t in 3...5 {
        check(
            controller.update(sample(t, 79, 5, p: 4416, e: 2532, cap: 49000)).request == original,
            "40 W CPU 与 5 W GPU 目标内保持")
    }
    var guardTest = controller
    var emergency = sample(6, 83, 5, p: 4416, e: 2532, cap: 49000)
    emergency.cpuPeak = 106
    let stopped = guardTest.update(emergency)
    check(stopped.stop && stopped.request == .stock && stopped.state == .safety, "热点保护优先于档位搜索")
    check(controller.update(sample(6, 83, 5, p: 4416, e: 2532, cap: 49000)).request == original, "单次升温不调档")
    let cooled = controller.update(sample(7, 83, 5, p: 4416, e: 2532, cap: 49000))
    check(cooled.request == DomainRequest(p: 4104, e: 2532, gpu: GPUCap(mW: 47000)), "同一决策跳过纯 GPU 档，降低 P 核")
    print("PASS  合成温度序列 CPU 40 W / GPU 5 W，目标 80°C，79°C 保持、83°C 持续超标 P 4416→4104、热点 106°C 归还")

    // 独立验证 20 W 附近的量化边界。这里仅测试选择，不推断给定频点的实际发热。
    c[.attack] = 0
    var entry = fixture(0, temp: 83)
    entry.p0.mhz = 2400
    entry.p1.mhz = 2400
    entry.e.mhz = 2352
    entry.gpu = 22
    entry.cpu = 17
    var g = Governor(c, initial: entry)
    _ = g.update(entry)
    entry.time = 1
    let initialRequest = g.update(entry).request
    check(initialRequest == DomainRequest(p: 2352, e: 2352, gpu: GPUCap(mW: 22000)), "联合表进入 22 W 档")
    func reading(_ t: Int, _ temp: Double, _ gpu: Double?, _ cap: Int = 20000) -> Sample {
        var s = sample(t, temp, gpu, p: 2352, e: 2352, cap: cap)
        s.cpu = 17
        return s
    }
    for t in 2...4 {
        let a = g.update(reading(t, 83, 20.5, 22000))
        check(a.request.gpu.mW == (t < 4 ? 22000 : 20000), "首次有效候选 20 W，遵守换档间隔")
    }
    for gpu: Double? in [5, 19, 19.001, nil, .nan, 0] {
        var low = g
        for t in 5...7 {
            let a = low.update(reading(t, 83, gpu))
            if t < 7 {
                check(a.request.gpu.mW == 20000, "跳档不绕过换档间隔")
                continue
            }
            let expectedE = gpu == 19.001 ? 2352 : 2112
            check(
                a.request == DomainRequest(p: 2352, e: expectedE, gpu: GPUCap(mW: 19000)), "实测严格高于 19 W 才允许只改 GPU")
        }
    }
    for gpu: Double? in [5, 18.999, 19, 19.99, nil] {
        var up = g
        for t in 5...7 {
            let a = up.update(reading(t, 70, gpu))
            if t < 7 {
                check(a.request.gpu.mW == 20000, "回升等待")
                continue
            }
            let near = (gpu ?? 0) >= 19
            check(
                a.request == DomainRequest(p: 2352, e: near ? 2352 : 2532, gpu: GPUCap(mW: near ? 21000 : 22000)),
                "回升达 95% 可单升 GPU，否则找下一 CPU 档")
        }
    }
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
    check(c.machineBudget(ac) == 60 && c.machineBudget(battery) == 75, "离电目标替换通用值")
    check(c.targets(for: battery) == [.temperature, .batteryMachine], "离电不使用预留")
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
    check(g.update(ac).state == .warming, "识别充电器后重建窗口")
    ac.time = 5
    check(g.update(ac).state == .high, "接电目标生效")
    battery.time = 6
    battery.lowPower = true
    check(g.update(battery).stop, "低电量优先")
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
        check(!standby.stop && standby.request == .stock && c.machineBudget(ac) == nil, "仅离电目标接电待命")
        battery.time += 2
        let resumed = g.update(battery)
        check(!resumed.stop && resumed.request.gpu == .economy, "拔电自动恢复原离电目标")
        battery.time += 1
        battery.batteryFault = true
        check(g.update(battery).stop, "电池告警退出")
        battery.batteryFault = false
    }
    c.automaticActuator = .system
    check(!c.supportsBattery && Governor.canStart(battery, c, now: battery.time) != nil, "整机模式不改电池策略")
    print("PASS  接电离电切换、离电覆盖、仅离电待命、低电量与电池保护")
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
        effectiveStepTests(config)
        jointTests(config)
        supplyTests(config)
        try domainTests(config)
        try settingsTests(config, folder)
        try modeSelectionTests(config, folder)
        policyTests(config)
        indicatorTests()
        resultTests()
        standbyTests(config)
        partialTemperatureTests(config)
        try modeTests(folder)
        print("PASS  \(checks) 项菜单栏策略、配置、会话与原厂模式模拟检查，未调用硬件写入")
    }
}
