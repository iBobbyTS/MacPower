import AppKit
import SwiftUI

// 只在独立的界面验证可执行文件内链接。重放历史观测，不接收或发出硬件命令。
@main @MainActor
struct PanelSnapshots {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let args = CommandLine.arguments
        let folder = URL(fileURLWithPath: args[1])
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("preview-preferences")
        let config = try Settings.load(URL(fileURLWithPath: "Resources/MenuBar/Defaults.json"))
        let store = PreferencesStore(home: url, defaults: config)
        var drivers: [PanelDriver] = []
        let model = Monitor(store: store, preview: true) { settings, complete in
            let driver = PanelDriver(settings, complete)
            drivers.append(driver)
            return driver
        }
        if let img = NSImage(contentsOfFile: args[3]) { app.applicationIconImage = img }
        let rows = try String(contentsOfFile: args[2], encoding: .utf8).split(separator: "\n")
        var samples: [Sample] = []
        var trace: [Sample] = []
        for row in rows {
            var data = try JSONSerialization.jsonObject(with: Data(row.utf8)) as! [String: Any]
            guard let run = data["run"] as? String, let time = (data["t"] as? NSNumber)?.doubleValue else {
                continue
            }
            let includeCPU = run == "crossover" && (32...39).contains(data["index"] as? Int ?? -1)
            guard run == "factory-low" || includeCPU else { continue }
            data["source"] = "AC"
            data["adapterRatedW"] = 96
            data["batteryPresent"] = true
            data["batteryPercent"] = 42
            data["batteryCurrentMA"] = 0
            data["batteryMaxC"] = 33.7
            data["batteryPairDeltaC"] = 0.1
            data["lidClosed"] = false
            if includeCPU {
                trace.append(Sample(data, time: time))
            } else {
                samples.append(Sample(data, time: time))
            }
        }
        // 只重放已有传感器序列，判定首次请求后即止，不伪造硬件对换档的响应。
        precondition(trace.count == 8)
        for goal in [82, 85] {
            var policy = config
            policy[.window] = 1
            policy[.attack] = 0
            policy[.machine].enabled = false
            policy[.temperature].value = goal
            var governor = Governor(policy, initial: trace[0])
            for (i, s) in trace.enumerated() {
                let a = governor.update(s)
                precondition(!a.stop)
                if i == 7 && goal == 82 {
                    precondition(a.request.p == 3756 && JointLevels.all.contains(a.request))
                } else {
                    precondition(a.request == .stock)
                }
            }
        }
        print("PASS  历史 CPU 温度与频率 8 个连续窗口，82°C 触发首次降档、85°C 保持")
        precondition(model.measuredText == "P — · E — · GPU —")
        guard let end = samples.last else { throw ControlError.failure("未取得历史回放样本") }
        for sample in samples where end.time - sample.time <= 60 { model.receive(sample) }
        print("界面回放 \(model.history.rows.count) 条，电池与适配器字段为样例。")
        app.finishLaunching()
        let legend = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 480, pixelsHigh: 156, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: legend)!
        let transform = NSAffineTransform()
        transform.scale(by: 2)
        transform.concat()
        NSColor(srgbRed: 0.06, green: 0.10, blue: 0.14, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 120, height: 78).fill()
        NSColor(srgbRed: 0.89, green: 0.92, blue: 0.94, alpha: 1).setFill()
        NSRect(x: 120, y: 0, width: 120, height: 78).fill()
        for (i, tone) in Indicator.allCases.enumerated() {
            let icon = tone.statusImage("58W 79°")
            precondition(!icon.isTemplate)
            for x in [12, 132] {
                icon.draw(
                    at: NSPoint(x: x, y: 55 - i * 26), from: .zero, operation: .sourceOver, fraction: 1)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        try legend.representation(using: .png, properties: [:])!.write(
            to: folder.appendingPathComponent("menu-colors.png"))
        for (i, tone) in Indicator.allCases.enumerated() {
            for left in [24, 264] {
                var icon = 0
                var text = 0
                for x in left..<left + 182 {
                    for y in i * 52..<i * 52 + 52 {
                        guard let color = legend.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        if abs(color.redComponent - tone.ink.redComponent) < 0.07
                            && abs(color.greenComponent - tone.ink.greenComponent) < 0.07
                            && abs(color.blueComponent - tone.ink.blueComponent) < 0.07
                        {
                            if x < left + 38 { icon += 1 } else { text += 1 }
                        }
                    }
                }
                print("颜色 \(tone.rawValue) \(left) 图标像素 \(icon) 数字像素 \(text)")
                guard icon > 12 && text > 50 else { throw ControlError.failure("菜单栏配色不正确") }
            }
        }
        func draw(_ name: String, dark: Bool = false, maximum: CGFloat = 600) throws {
            let window = NSWindow(
                contentRect: .zero, styleMask: [.borderless], backing: .buffered,
                defer: false)
            let panel = Panel(model: model, maximumHeight: maximum) { [weak window] size in
                window?.setContentSize(size)
            }
            let size = panel.size
            let host = NSHostingController(rootView: panel)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.backgroundColor = .windowBackgroundColor
            window.setContentSize(size)
            window.contentViewController = host
            host.sizingOptions = []
            host.view.frame.size = size
            window.setContentSize(size)
            window.setFrameOrigin(NSPoint(x: -16000, y: -16000))
            window.orderFrontRegardless()
            RunLoop.main.run(until: Date().addingTimeInterval(0.19))
            host.view.layoutSubtreeIfNeeded()
            let bounds = host.view.bounds
            guard let bitmap = host.view.bitmapImageRepForCachingDisplay(in: bounds) else {
                throw ControlError.failure("未取得位图")
            }
            host.view.cacheDisplay(in: bounds, to: bitmap)
            let output = folder.appendingPathComponent(name + ".png")
            try bitmap.representation(using: .png, properties: [:])!.write(to: output)
            print("\(name) \(bounds.width) x \(bounds.height)")
            guard bounds.size == size else { throw ControlError.failure("窗口尺寸不匹配") }
            if name == "overview" || name == "unavailable" {
                func click(_ x: CGFloat, _ y: CGFloat, count: Int = 1) {
                    let point = NSPoint(x: x, y: host.view.bounds.height - y)
                    let time = ProcessInfo.processInfo.systemUptime
                    for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                        let event = NSEvent.mouseEvent(
                            with: kind, location: point, modifierFlags: [], timestamp: time,
                            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: count,
                            pressure: 1)!
                        app.postEvent(event, atStart: false)
                    }
                    let deadline = Date().addingTimeInterval(0.12)
                    while let event = app.nextEvent(
                        matching: .any, until: deadline, inMode: .default, dequeue: true)
                    {
                        app.sendEvent(event)
                        if Date() > deadline { break }
                    }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.07))
                    print(
                        "控件", x, y, model.page.rawValue, model.config.gpu.name, model.config.link,
                        model.config[.temperature].enabled, host.view.bounds.size)
                    fflush(stdout)
                    precondition(host.view.bounds.size == panel.size)
                    precondition(!store.pending && !store.exists)
                }
                if name == "unavailable" {
                    click(278, host.view.bounds.height - 26)
                    precondition(model.page == .home)
                    window.close()
                    return
                }
                precondition(
                    model.startProblem == nil && model.config.controlSummary == "较高均温 80 °C, 整机功率 60 W"
                        && model.canApply)
                click(26, 294)
                precondition(!model.config[.batteryMachine].enabled && !model.canEditBatteryTarget)
                var off = end
                off.source = "battery"
                off.adapter = nil
                model.receive(off)
                click(26, 294)
                precondition(model.config[.batteryMachine].enabled && model.canEditBatteryTarget)
                model.config[.batteryMachine].value = 37
                model.receive(end)
                click(26, 294)
                precondition(model.config[.batteryMachine] == Limit(enabled: true, value: 37))
                model.receive(off)
                precondition(ActivePolicy(model.config, off).displayTarget == 37)
                click(26, 294)
                model.receive(end)
                precondition(!model.config[.batteryMachine].enabled)
                click(220, 72)
                precondition(model.page == .readings)
                click(317, 23)
                precondition(model.path == [.readings, .help])
                click(24, 23)
                precondition(model.page == .readings)
                click(24, 23)
                click(285, 23)
                precondition(model.page == .help)
                let escape = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
                    isARepeat: false, keyCode: 53)!
                if !window.performKeyEquivalent(with: escape) { window.sendEvent(escape) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                print("Esc", model.page.rawValue)
                fflush(stdout)
                precondition(model.page == .home)
                precondition(model.config.mode == .automatic)
                click(26, 189)
                precondition(!model.config[.temperature].enabled)
                click(26, 224)
                precondition(model.config.activeTargets.isEmpty && model.startProblem != nil)
                click(26, 259)
                precondition(
                    model.config.activeTargets == [.adapterMargin] && ActivePolicy(model.config, end).displayTarget == 91)
                click(26, 224)
                click(254, 224)
                guard let editor = window.firstResponder as? NSTextView else {
                    preconditionFailure("没有进入数值编辑")
                }
                editor.selectAll(nil)
                editor.insertText("999", replacementRange: editor.selectedRange())
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                precondition(!model.canApply)
                editor.selectAll(nil)
                editor.insertText("55", replacementRange: editor.selectedRange())
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                precondition(model.config[.machine].value == 55 && model.canApply)
                click(125, 148)
                print("切换后功率目标", model.config[.machine].value)
                fflush(stdout)
                precondition(model.config.mode == .manual && model.config[.machine].value == 55)
                precondition(model.config.activeTargets.isEmpty && model.startProblem != nil)
                click(105, 189)
                let p = model.config.p
                precondition(p != config.p && Steps.p.contains(p) && model.config.e == config.e)
                click(138, 224)
                let e = model.config.e
                precondition(e != config.e && Steps.e.contains(e) && model.config.p == p)
                click(94, 259)
                let low = model.config.gpuCap
                precondition(low != .stock)
                click(163, 259)
                let mid = model.config.gpuCap
                precondition(mid.index > low.index && mid != .stock && model.startProblem == nil)
                click(215, 148)
                precondition(model.config.mode == .automatic && model.config.gpuCap == .stock)
                precondition(ActivePolicy(model.config, end).displayTarget == 55 && !model.config[.temperature].enabled)
                click(125, 148)
                precondition(model.config.p == p && model.config.e == e && model.config.gpuCap == mid)
                precondition(model.canApply && model.effectiveText == "系统控制")
                click(172, host.view.bounds.height - 26)
                precondition(model.page == .home && model.running && !model.canApply && drivers.count == 1)
                var read = end
                read.time += 0.1
                read.clusterHold = 1
                read.p0Fixed = p
                read.p1Fixed = p
                read.eFixed = e
                read.fixedConflict = true
                read.gpuTarget = mid.mW
                model.receive(read)
                let active = model.effectiveText
                precondition(active == model.config.controlSummary)
                click(215, 148)
                precondition(model.config.mode == .automatic && model.canApply && model.effectiveText == active)
                click(125, 148)
                precondition(!model.canApply)
                click(100, 259)
                precondition(model.canApply && model.effectiveText == active)
                click(215, 148)
                click(255, host.view.bounds.height - 26)
                precondition(model.stopping && model.replacing && drivers[0].closed && drivers.count == 1)
                drivers[0].finish()
                precondition(model.replacing && drivers.count == 1)
                var next = end
                next.time += 0.2
                model.receive(next)
                precondition(drivers.count == 2 && model.running && !model.canApply)
                precondition(drivers[1].lastRequest == .stock && model.effectiveText == "整机功耗 55 W")
                click(26, 189)
                precondition(model.canApply && !model.effectiveText.contains("均温"))
                click(80, host.view.bounds.height - 26)
                precondition(drivers[1].closed && !model.replacing)
                drivers[1].finish()
                precondition(!model.running && model.effectiveText == "系统控制")
                click(80, host.view.bounds.height - 26, count: 2)
                precondition(!model.running && drivers.count == 2)
                model.clearMessage()
                click(125, 148)
                click(317, 23)
                precondition(model.page == .settings)
                click(291, 96)
                precondition(model.config.powerScope == .cpuGPU)
                click(185, 96)
                precondition(model.config.powerScope == .machine)
                click(100, 253)
                precondition(model.page == .protection)
                click(26, 90)
                precondition(!model.config[.cpuMean].enabled)
                click(26, 121)
                precondition(!model.config[.cpuPeak].enabled && DomainChannel.parameters(model.config)[3] == 0)
                click(24, 23)
                click(100, 186)
                precondition(model.page == .domains)
                click(145, 60)
                precondition(model.config.link)
                click(145, 90)
                precondition(model.config.level > 0 && model.config.level < 100)
                print("联动滑杆", model.config.level)
                click(24, 23)
                click(24, 23)
                let beforeDrag = model.config
                click(224, 189)
                precondition(
                    !model.config.link && model.config.e == beforeDrag.e
                        && model.config.manualGPU == beforeDrag.manualGPU)
                click(317, 23)
                click(100, 151)
                precondition(model.page == .goals)
                click(24, 23)
                click(24, 23)
                precondition(model.page == .home)

                model.config = config
            }
            window.close()
        }
        let systemReading = model.measuredText
        precondition(systemReading.contains("MHz") && systemReading.hasSuffix(" W"))
        try draw("overview")
        try draw("overview-dark", dark: true)
        for (page, name) in [
            (Page.goals, "goals"), (.settings, "settings"), (.protection, "protection"),
            (.response, "response"), (.help, "help"), (.readings, "readings"), (.domains, "domains"),
            (.diagnostics, "diagnostics"),
        ] {
            model.show(page)
            precondition(model.page == page)
            try draw(name)
            model.home()
        }
        model.config.powerScope = .cpuGPU
        try draw("cpu-gpu")
        model.show(.settings)
        try draw("settings-cpu-gpu", dark: true)
        model.home()
        model.config = config
        model.config.mode = .manual
        try draw("manual-stock")
        model.config.pMHz = 3096
        model.config.eMHz = 1788
        model.config.gpu = GPUCap(mW: 25000)
        try draw("manual")
        try draw("manual-dark", dark: true)
        var clock = end.time + 1
        func tick(_ update: (inout Sample) -> Void = { _ in }) {
            var next = end
            next.time = clock
            clock += 0.25
            update(&next)
            model.receive(next)
        }
        tick()
        model.applyDraft()
        let manual = drivers.last!
        precondition(model.effectiveText == "正在核对 CPU 状态…")
        tick { s in
            s.clusterHold = 1
            s.p0Fixed = 3096
            s.p1Fixed = 3096
            s.eFixed = 1404
            s.fixedConflict = true
            s.gpuTarget = 25000
            s.p0.mhz = 3096
            s.p1.mhz = 3096
            s.p0.active = 0.9
            s.p1.active = 0.8
            s.e.mhz = 1404
            s.e.active = 0.7
            s.gpu = 1.7
        }
        precondition(model.effectiveText == "P 上限 3096 MHz, E 上限 1788 MHz, GPU 25 W")
        precondition(model.measuredText == "P 3096 MHz · E 1404 MHz · GPU 1.7 W")
        try draw("manual-active")
        model.config = config
        model.config[.adapterMargin].enabled = true
        model.config[.batteryMachine] = Limit(enabled: true, value: 37)
        try draw("switch-mode", dark: true)
        model.applyDraft()
        precondition(manual.closed)
        manual.finish()
        tick()
        let auto = drivers.last!
        precondition(model.effectiveText == "整机功耗 60 W")
        tick { $0.adapter = 94 }
        precondition(model.running && !auto.closed && !model.stopping)
        tick { $0.adapter = 45 }
        precondition(model.effectiveText == "整机功耗 40 W" && !auto.closed)
        tick { $0.adapter = nil }
        precondition(model.effectiveText == "整机功耗 60 W" && !auto.closed)
        tick { sample in
            sample.clusterHold = 1
            sample.p0Fixed = 3096
            sample.p1Fixed = 3096
            sample.eFixed = 2532
            sample.gpuTarget = 30000
            sample.p0.mhz = 3000
            sample.p0.active = 0.75
            sample.p1.mhz = 2800
            sample.p1.active = 0.25
            sample.e.mhz = 2352
            sample.e.active = 0.5
            sample.gpu = 5.2
        }
        precondition(model.measuredText == "P 2950 MHz · E 2352 MHz · GPU 5.2 W")
        try draw("automatic-active")
        tick { sample in
            sample.source = "battery"
            sample.adapter = nil
            sample.clusterHold = 1
            sample.p0Fixed = 2352
            sample.p1Fixed = 2352
            sample.eFixed = 2352
            sample.gpuTarget = 20000
        }
        precondition(model.running && !model.stopping && model.effectiveText == "整机功耗 37 W")
        precondition(model.measuredText == systemReading)
        try draw("battery-active", dark: true)
        tick()
        precondition(model.running && !model.stopping && model.effectiveText == "整机功耗 60 W")
        precondition(model.liveConfig[.batteryMachine] == Limit(enabled: true, value: 37))
        model.config.mode = .manual
        model.config.gpu = .balanced
        precondition(model.config.controlSummary == "GPU 32 W")
        model.applyDraft()
        let count = drivers.count
        tick { $0.batteryMax = 45 }
        auto.finish()
        tick()
        precondition(model.status.indicator == .yielded && !model.running && drivers.count == count)
        precondition(model.measuredText == systemReading)
        try draw("protection-return")
        model.acknowledgeYield()
        model.clearMessage()
        model.applyDraft()
        let gpu = drivers.last!
        tick { $0.gpuTarget = GPUCap.balanced.mW }
        precondition(model.effectiveText == "GPU 32 W")
        model.config.gpu = .stock
        precondition(model.canApply)
        model.applyDraft()
        precondition(!model.replacing && gpu.closed)
        gpu.finish()
        tick()
        precondition(!model.running && !model.canApply)
        model.clearMessage()
        model.config.link = true
        model.config.level = 44
        model.show(.domains)
        try draw("linked", dark: true)
        model.home()
        model.config = config
        model.config[.adapterMargin].enabled = true
        try draw("adapter")
        model.config.automaticActuator = .system
        model.show(.goals)
        try draw("system-goals")
        model.home()
        model.config = config
        model.applyDraft()
        model.config.mode = .manual
        model.config.pMHz = 3096
        model.applyDraft()
        precondition(model.running && model.replacing && model.stopping)
        drivers.last!.finish(ok: false)
        precondition(model.session == nil && model.issue != nil, "归还失败应清空执行端并提示")
        tick()
        precondition(!model.running && !model.replacing && model.issue != nil)
        model.clearMessage()
        model.applyDraft()
        let delayed = drivers.last!
        delayed.waitingForAuthorization = true
        model.config = config
        tick()
        precondition(model.advice?.request.p == 3096 && model.liveConfig.mode == .manual)
        delayed.waitingForAuthorization = false
        tick { $0.cpuPeak = 114 }
        precondition(delayed.closed && !model.replacing)
        delayed.finish()
        model.acknowledgeYield()
        model.clearMessage()
        tick()
        model.applyDraft()
        model.config[.machine].value += 1
        model.applyDraft()
        drivers.last!.finish()
        model.stop()
        tick()
        precondition(!model.running && !model.replacing)
        model.clearMessage()
        precondition(!store.pending && !store.exists && model.page == .home)
        print("PASS  草稿隔离、互斥切换、取消、保护中断和失败归还")
        model.config = config
        model.config.mode = .manual
        model.config.pMHz = 3096
        func gap(_ sample: inout Sample) {
            sample.cpuMean = nil
            sample.cpuPeak = nil
            sample.visiblePeak = 81
            sample.knownGap = true
            sample.referenceCPU = 61
            sample.trustedCount = 61
            sample.cpuSensorTotal = 112
            sample.validCPU = 61
            sample.validGPU = 44
            sample.unavailableTp = 51
        }
        tick(gap)
        precondition(model.canApply)
        model.applyDraft()
        for _ in 0..<16 { tick(gap) }
        precondition(model.running && model.status.indicator == .idle && drivers.last!.lastRequest == .stock)
        precondition(model.effectiveText.contains("等待完整测温"))
        try draw("sensor-standby")
        tick()
        precondition(drivers.last!.lastRequest?.p == 3096)
        model.stop()
        drivers.last!.finish()
        model.clearMessage()
        model.config = config
        tick(gap)
        model.applyDraft()
        let budget = model.effectiveText
        precondition(model.running && budget.hasPrefix("整机功耗"))
        tick()
        precondition(model.effectiveText == budget)
        model.stop()
        drivers.last!.finish()
        model.clearMessage()
        // 自动调整可以观察后重试。恢复条件与用户设定的 80°C 目标分开。
        model.config = config
        model.config[.recoveryDelay] = 3
        model.config[.retryLimit] = 1
        func returned(_ s: inout Sample) {
            s.clusterHold = 0
            s.p0Fixed = 0
            s.p1Fixed = 0
            s.eFixed = 0
            s.gpuTarget = GPUCap.stock.mW
            s.validCPU = 112
            s.validGPU = 44
            s.cpuMean = 89 + clock.truncatingRemainder(dividingBy: 1)
            s.cpuPeak = 101
            s.gpuMean = 74 + clock.truncatingRemainder(dividingBy: 1)
            s.gpuPeak = 81
            s.fan0 = 1600
            s.fan1 = 1700
        }
        var reference = end
        returned(&reference)
        reference.time = 0
        var unneeded = model.config
        unneeded[.fanHot].enabled = false
        unneeded[.batterySpread].enabled = false
        unneeded[.battery].enabled = false
        var optional = AutomaticRecovery(config: unneeded, returnedAt: 0)
        var missing = reference
        missing.fan0 = nil
        missing.batteryMax = nil
        missing.batterySpread = nil
        missing.time = 1
        precondition(optional.update(missing, at: 1) == .wait, "已关闭的门禁不再单独阻止恢复")
        missing.time = 2
        missing.batteryFault = true
        guard case .cancel = optional.update(missing, at: 2) else { preconditionFailure("系统实际故障始终优先") }
        var frozen = AutomaticRecovery(config: model.config, returnedAt: 0)
        for i in 1...12 {
            reference.time = Double(i)
            precondition(frozen.update(reference, at: reference.time) == .wait, "重复快照不能证明已恢复")
        }
        reference.time = 13
        reference.source = "battery"
        reference.adapter = nil
        reference.gpuMean = 73
        precondition(frozen.update(reference, at: 13) == .wait)
        reference.time = 14
        reference.source = "AC"
        reference.adapter = 45
        reference.cpuMean = 87
        precondition(frozen.update(reference, at: 14) == .resume)
        for (code, restored, allowed) in [(46,1,true), (47,1,true), (46,0,false), (42,1,false), (16,1,false)] {
            let result = Outcome(actuator: .domains, status: Int32(code),
                                 trace: "domain_end \(code) 1 \(restored)\ndomain_status \(code)",
                                 before: nil, after: nil)
            precondition(AutomaticRecovery.eligible(result, localEvent: false) == allowed)
        }
        tick(returned)
        model.applyDraft()
        let beforeRecovery = drivers.count
        tick { returned(&$0); $0.cpuPeak = 114 }
        precondition(drivers.last!.closed)
        drivers.last!.finish()
        precondition(model.running && model.recovery != nil && model.status.indicator == .yielded)
        try draw("waiting-for-recovery")
        tick(returned)
        tick(returned)
        tick { returned(&$0); $0.cpuPeak = 110 }
        // 录制样本间隔为 250 ms。观察连续 3 秒须跨过 12 个间隔。
        for _ in 0..<12 { tick(returned) }
        precondition(drivers.count == beforeRecovery && model.recovery != nil)
        tick(returned)
        precondition(drivers.count == beforeRecovery + 1 && model.running && model.recovery == nil)
        tick { returned(&$0); $0.gpuPeak = 105 }
        drivers.last!.finish()
        precondition(!model.running && model.recovery == nil, "连续触发达到配置上限后停止")
        model.acknowledgeYield()
        model.clearMessage()
        tick(returned)
        model.applyDraft()
        tick { returned(&$0); $0.cpuPeak = 114 }
        drivers.last!.finish()
        precondition(model.recovery != nil)
        model.stop()
        precondition(!model.running && model.recovery == nil)
        model.acknowledgeYield()
        model.clearMessage()
        for _ in 0..<5 { tick(returned) }
        precondition(!model.running)
        print("PASS  独立保护回差、重新计时、恢复上限及手动取消")

        // 同一条连续订阅只保留观察权。演练应用先触发、执行端先触发及中途取消。
        func observedDriver() -> PanelDriver {
            model.acknowledgeYield()
            model.clearMessage()
            tick(returned)
            precondition(model.canApply)
            model.applyDraft()
            let driver = drivers.last!
            driver.supportsObservation = true
            return driver
        }
        func receipt(_ reason: UInt64 = 0) -> StockReceipt {
            StockReceipt(nanoseconds: UInt64((clock - 0.1) * 1e9), reason: reason)!
        }
        let warm = observedDriver()
        let sessions = drivers.count
        tick { returned(&$0); $0.gpuPeak = 106 }
        precondition(warm.observing && warm.lastRequest == .stock && !warm.closed)
        precondition(model.editingLocked && !model.canApply && model.status.indicator == .yielded)
        tick(returned)
        precondition(model.recovery == nil && warm.stockFrames == 2, "没有归还回执不能开始冷却")
        let actualReceipt = receipt()
        warm.receipt = actualReceipt
        tick(returned)
        precondition(model.recovery?.receipt == actualReceipt)
        for _ in 0..<5 { tick(returned) }
        tick { returned(&$0); $0.cpuPeak = 110 }
        for _ in 0..<12 { tick(returned) }
        precondition(warm.resumes.isEmpty && warm.observing && !model.canApply)
        tick(returned)
        precondition(warm.resumes == [actualReceipt] && !warm.observing && !warm.closed)
        precondition(drivers.count == sessions && model.running && model.recovery == nil)
        precondition(warm.lastRequest == .stock && !model.status.holding, "恢复指令不携带旧档位")
        tick(returned)
        precondition(warm.lastRequest == .stock, "恢复后必须重新采样")
        tick { returned(&$0); $0.gpuPeak = 106 }
        precondition(warm.closed, "上限次数到达时直接结束观察")
        warm.finish()
        precondition(!model.running && model.recovery == nil)

        let autonomous = observedDriver()
        autonomous.receipt = receipt(46)
        tick(returned)
        precondition(autonomous.observing && model.recovery?.receipt?.reason == .cpuHot)
        model.stop()
        precondition(autonomous.closed && model.stopping && model.recovery == nil)
        autonomous.finish()
        precondition(!model.running && autonomous.resumes.isEmpty)

        let conflict = observedDriver()
        conflict.receipt = receipt(47)
        tick { returned(&$0); $0.gpuTarget = 17000 }
        precondition(conflict.closed && conflict.resumes.isEmpty)
        conflict.finish()
        precondition(!model.running && model.recovery == nil)

        let unsolicited = observedDriver()
        unsolicited.receipt = receipt()
        tick(returned)
        precondition(unsolicited.closed && unsolicited.resumes.isEmpty)
        unsolicited.finish()
        let noReceipt = observedDriver()
        tick { returned(&$0); $0.cpuPeak = 114 }
        for _ in 0...4*config[.maxGap] { tick(returned) }
        precondition(noReceipt.closed && noReceipt.resumes.isEmpty)
        noReceipt.finish()
        precondition(!model.running && model.recovery == nil)
        let lost = observedDriver()
        lost.receipt = receipt(47)
        tick(returned)
        precondition(lost.observing)
        lost.close()
        lost.finish(ok: false)
        precondition(!model.running && model.recovery == nil && lost.resumes.isEmpty)
        model.acknowledgeYield()
        model.clearMessage()
        print("PASS  同一会话已核对归还、持续冷却、重试上限、回执超时、外部冲突和异常断连")
        // 当前机器可能在拔电后切到原厂低电量。待命不打开通道，恢复使用已应用的快照。
        model.config = config
        func onBatteryLow(_ s: inout Sample) {
            returned(&s)
            s.source = "battery"
            s.adapter = nil
            s.lowPower = true
            s.gpuPPM = 3900
        }
        tick(returned)
        model.applyDraft()
        let beforeLow = drivers.count
        tick(onBatteryLow)
        precondition(drivers.last!.closed && model.stopping)
        drivers.last!.finish()
        precondition(model.running && model.recovery?.powerStandby == true)
        for _ in 0...4 { tick(onBatteryLow) }
        precondition(drivers.count == beforeLow && model.status.indicator == .yielded)
        try draw("system-low-power")
        tick(returned)
        precondition(model.running && model.recovery == nil && drivers.count == beforeLow + 1)
        model.stop()
        drivers.last!.finish()
        model.clearMessage()
        tick(onBatteryLow)
        precondition(model.canApply)
        let beforeWaiting = drivers.count
        model.applyDraft()
        precondition(model.running && model.recovery?.powerStandby == true && drivers.count == beforeWaiting)
        model.stop()
        tick(returned)
        precondition(drivers.count == beforeWaiting && !model.running)
        model.acknowledgeYield()
        model.clearMessage()
        // 只有原厂限制、没有低电量证据时不能重新套用设置。
        model.applyDraft()
        let factory = drivers.last!
        factory.complete(Outcome(actuator: .domains, status: 16,
            trace: "domain_end 16 1 1\\ndomain_status 16", before: nil, after: nil))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        tick(returned)
        precondition(!model.running && model.recovery == nil)
        model.acknowledgeYield()
        model.clearMessage()
        print("PASS  真实低电量信号待命、系统恢复后复核、取消待命、其他原厂限制不重启")
        var pressure = end
        pressure.thermal = 1
        pressure.time = clock
        model.receive(pressure)
        model.applyDraft()
        precondition(model.page == .home && model.startProblem != nil && !model.running)
        try draw("thermal")
        model.receive(
            Sample(
                ["thermal": 2, "source": "battery", "lowPower": true], supported: false, time: clock + 1)
        )
        precondition(model.measuredText == "P — · E — · GPU —")
        print("PASS  系统、手动、自动及保护归还均展示实测，缺样保留占位")
        try draw("unavailable", dark: true)
        print("PASS  界面离线回放与预览隔离")
    }
}

private final class PanelDriver: ObservingSession {
    var supportsObservation = false
    var receipt: StockReceipt?
    var resumes = [StockReceipt]()
    var observing = false
    var stockFrames = 0
    func receiveStock() throws -> StockReceipt? {
        defer { receipt = nil }
        return receipt
    }
    func observeStock(_ sample: Sample, resume: StockReceipt?) throws {
        precondition(supportsObservation && !closed)
        if let resume { resumes.append(resume) }
        observing = resume == nil
        stockFrames += 1
        lastRequest = .stock
        lastStep = GPUCap.stock.index
    }
    let config: Settings
    let before: PowerModes? = nil
    let complete: (Outcome) -> Void
    var waitingForAuthorization = false
    var lastRequest: DomainRequest?
    var lastStep: Int?
    var closed = false
    init(_ settings: Settings, _ complete: @escaping (Outcome) -> Void) {
        self.config = settings
        self.complete = complete
    }
    func send(_ advice: Advice, sample: Sample) throws {
        precondition(!closed && !advice.stop && !observing)
        lastRequest = advice.request
        lastStep = advice.step
    }
    func close() { closed = true }
    @MainActor func finish(ok: Bool = true) {
        precondition(closed)
        let trace = config.actuator == .gpu ? "verified target=112899" : "domain_end 0 1 1\ndomain_status 0"
        complete(
            Outcome(actuator: config.actuator, status: ok ? 0 : 1, trace: ok ? trace : "", before: nil, after: nil))
        // Monitor 在主队列异步处理终态。等待它后面的队列标记，避免固定等待误读旧状态。
        var delivered = false
        DispatchQueue.main.async { delivered = true }
        let deadline = Date().addingTimeInterval(3)
        while !delivered && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
        precondition(delivered, "主队列未处理模拟归还")
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    }
}
