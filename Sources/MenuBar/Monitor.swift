import AppKit
import Combine

struct Event: Identifiable {
    let id = UUID()
    let date = Date()
    let message: String
    var timestamp: String {
        date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second())
    }
}

@MainActor
final class Monitor: ObservableObject {
    let store: PreferencesStore
    let preview: Bool
    @Published var config: Settings {
        didSet {
            guard oldValue != config else { return }
            dryRun = nil
            if !running { advice = nil }
            if !preview && configIssue == nil { scheduleSave() }
        }
    }
    @Published private(set) var path: [Page] = []
    var page: Page { path.last ?? .home }

    func show(_ next: Page) {
        guard next != .home, page != next else { return }
        path.append(next)
    }

    func back() {
        if !path.isEmpty { path.removeLast() }
    }

    func home() { path.removeAll() }
    @Published private(set) var sample: Sample?
    @Published private(set) var events: [Event] = []
    @Published private(set) var advice: Advice?
    @Published private(set) var issue: String?
    @Published private(set) var configIssue: String?
    @Published private(set) var notice: String?
    @Published private(set) var pending = false
    @Published private(set) var status = ControlStatus()
    @Published private(set) var running = false
    @Published private(set) var stopping = false
    @Published private(set) var stale = false
    @Published private(set) var modes: PowerModes?
    private(set) var history = RollingWindow()
    // config 是可持久化的草稿。运行中只读取已应用的快照，原地更新只替换目标。
    private(set) var session: SessionDriver?
    @Published private(set) var recovery: AutomaticRecovery?
    private var localReturn: Advice.Recovery?
    // Only an explicit application arms this intent. Never resume from the editable draft.
    private var automaticIntent: Settings?
    @Published private var waitingForStock: Double?
    private var cadence = RecoveryCadence()
    var liveConfig: Settings { session?.config ?? recovery?.config ?? replacement ?? config }
    @Published private var replacement: Settings?
    private var returnedAt: Double?
    var replacing: Bool { replacement != nil }
    var editingLocked: Bool { stopping || configIssue != nil || replacing || recovery != nil || waitingForStock != nil }
    var yieldReason: String? { recovery?.obstacle ?? status.systemReason }
    var effectiveText: String {
        if pending { return "归还待核对" }
        if waitingForStock != nil { return "正在核对归还…" }
        if let recovery {
            if recovery.powerStandby { return "系统低电量 · 待命" }
            if recovery.waitingForFactory { return "系统控制 · 等待原厂解除限制" }
            if recovery.waitingForReadings { return "系统控制 · 等待完整读数" }
            if recovery.rateLimited { return "系统控制 · 等待重试间隔" }
            return "系统控制 · 等待安全恢复"
        }
        if stopping { return session == nil ? "等待新读数…" : "正在归还…" }
        guard let session else { return "系统控制" }
        if session.waitingForAuthorization { return "等待后台服务…" }
        // Keep the applied power target stable across idle/wake transitions.
        if session.config.mode == .manual && sample?.waitingForTemperature == true && session.lastRequest == .stock {
            return "已应用 · 等待完整测温"
        }
        if let request = session.lastRequest, request.gpu != .stock, let sample,
           let reply = sample.feedback, reply.cap == request.gpu, request.p == 0, request.e == 0 {
            if reply.phase == .readOnly { return "GPU 由系统控制 · 仅观察" }
            if reply.phase == .factory { return "GPU 原厂目标更低或相同" }
            if !sample.holdsGPU(request.gpu) { return "正在跟随 GPU 预算…" }
        }
        if session.config.actuator == .domains, let request = session.lastRequest,
           (request.p != 0 || request.e != 0), sample?.matches(request) != true {
            if let sample, sample.cpuPending(request) {
                return sample.holdsGPU(request.gpu) ? "仅 GPU " + request.gpu.name + " · CPU 尚未接管" : "CPU 尚未接管"
            }
            return "正在核对 CPU 状态…"
        }
        if session.lastStep == nil || (session.config.mode == .manual && !status.holding) {
            return "等待读回…"
        }
        if session.config.mode == .automatic, let sample {
            return ActivePolicy(session.config, sample).powerLabel
        }
        return session.config.controlSummary
    }
    var measuredText: String {
        let reading = stale ? nil : sample
        func mhz(_ value: Double?) -> String {
            guard let value, value.isFinite, value > 0 else { return "—" }
            return metric(value, digits: 0) + " MHz"
        }
        let p = mhz(reading?.performanceMHz)
        let e = mhz((reading?.e.active ?? 0) > 0 ? reading?.e.mhz : nil)
        let gpu = reading?.gpu.flatMap { $0.isFinite && $0 >= 0 ? metric($0) + " W" : nil } ?? "—"
        return "P \(p) · E \(e) · GPU \(gpu)"
    }
    var canEditBatteryTarget: Bool {
        !stale && sample?.source == "battery" && config.automaticActuator != .system
    }
    @Published var invalidTarget: Rule?
    var canApply: Bool {
        if let invalidTarget, config.activeTargets.contains(invalidTarget) { return false }
        guard !editingLocked, !pending, awake else { return false }
        if let session {
            return !config.sameControl(as: session.config)
        }
        return !config.returnsToSystem && startProblem == nil
    }
    typealias PreviewDriver = (Settings, @escaping (Outcome) -> Void) -> SessionDriver
    private let previewDriver: PreviewDriver?
    private var controller: Governor?
    private var dryRun: Governor?
    private var saveItem: DispatchWorkItem?
    private var timer: DispatchSourceTimer?
    private var watchdog: Timer?
    enum Suspension: String { case sleep = "休眠", inactive = "用户会话切换", shutdown = "关机" }
    private var suspensions = Set<Suspension>()
    private var awake: Bool { suspensions.isEmpty }
    private var generation = 0
    private var termination: (() -> Void)?
    private var activity: NSObjectProtocol?
    private var lastLog: String?
    private var lastSource: String?
    private var lastLow: Bool?
    private var lastGPU: Int?
    private var lastState: Int?
    private let io = DispatchQueue(label: "local.macpower.sensors", qos: .default)
    private let meter = Meter()
    var menuChanged: (() -> Void)?
    var locked: Bool { running || stopping || configIssue != nil }

    init(store: PreferencesStore, preview: Bool = false, previewDriver: PreviewDriver? = nil) {
        self.previewDriver = previewDriver
        self.store = store
        self.preview = preview
        config = store.defaults
        do { config = try store.read() } catch { configIssue = "配置未加载。请修正 JSON 或恢复默认值。" }
        pending = store.pending
        if pending { issue = "请核对上次调节是否已恢复" }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "preview"
        log("MacPower build \(build) · 只读启动。没有自动恢复调节会话。")
    }

    private lazy var diskLog = DiagnosticLog { [weak self] in
        DispatchQueue.main.async { self?.issue = "无法写入本地诊断日志" }
    }

    func log(_ text: String) {
        if !preview { diskLog.write(text) }
        events.insert(Event(message: text), at: 0)
        if events.count > 120 { events.removeLast() }
    }

    func startReading() {
        guard !preview, timer == nil else { return }
        let sensor = meter
        let id = generation
        let clock = DispatchSource.makeTimerSource(queue: io)
        clock.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(60))
        clock.setEventHandler { [weak self] in
            let value = autoreleasepool { sensor.sample() }
            DispatchQueue.main.async {
                guard let self, id == self.generation, self.awake else { return }
                self.receive(value)
            }
        }
        io.async {
            sensor.reset()
            sensor.prepare()
        }
        timer = clock
        clock.resume()
        let check = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkTime() }
        }
        RunLoop.main.add(check, forMode: .common)
        watchdog = check
        refreshModes()
    }

    func refreshModes() {
        guard !preview else { return }
        io.async { [weak self] in
            let value = PowerModes.read()
            DispatchQueue.main.async { self?.modes = value }
        }
    }

    func suspend(_ cause: Suspension) {
        generation += 1
        suspensions.insert(cause)
        timer?.cancel()
        timer = nil
        watchdog?.invalidate()
        watchdog = nil
        status.release()
        // Only keep a dormant intent. No live connection or cooling receipt survives sleep.
        if cause != .shutdown, running, (recovery?.powerStandby == true || automaticIntent != nil),
           !replacing, issue == nil, configIssue == nil {
            if session != nil {
                interruptControl(cause.rawValue)
            } else {
                recovery?.interrupted()
                log(cause.rawValue + "，保留待命设置")
            }
        } else {
            stop(cause.rawValue)
        }
        history = RollingWindow()
        sample = nil
        dryRun = nil
        advice = nil
        home()
        menuChanged?()
    }

    func resume(_ cause: Suspension, at time: Double = continuousTime()) {
        guard cause != .shutdown, suspensions.remove(cause) != nil, awake else { return }
        if let gate = recovery, session == nil {
            recovery = AutomaticRecovery(config: gate.config, returnedAt: time, powerStandby: gate.powerStandby, cadence: cadence)
            log("重新订阅传感器，等待复核")
        } else {
            log("重新订阅传感器，旧会话不会重启。")
        }
        startReading()
    }

    func checkTime() {
        let now = continuousTime()
        if let s = sample, now - s.time > Double(liveConfig[.maxGap]) {
            if !stale {
                stale = true
                history = RollingWindow()
                dryRun = nil
                advice = nil
                log("传感器采样超时，历史已清空。")
                interruptControl("采样超时")
                menuChanged?()
            }
        }
    }

    func receive(_ reading: Sample) {
        guard awake else { return }
        var s = reading
        if !preview && !s.isFresh(at: continuousTime(), liveConfig) {
            interruptControl("样本送达时已过期")
            return
        }
        if let session, !stopping {
            do {
                s.feedback = try session.feedback(at: preview ? s.time : continuousTime())
                s.expectsFeedback = session.requiresFeedback
            } catch let interruption as SessionInterruption {
                interruptControl(interruption.localizedDescription)
                return
            } catch is DomainPeerEnded {
                peerEnded()
                return
            } catch {
                systemYield(error.localizedDescription)
                return
            }
        }
        if lastSource != s.source || lastLow != s.lowPower {
            if lastSource != nil { refreshModes() }
            log("\(s.sourceName) · 低电量\(s.lowPower == true ? "开启" : "关闭")")
        }
        if lastGPU != s.gpuTarget { log("AGX 读回 \(mwText(s.gpuTarget))") }
        if lastState != s.thermal { log("系统热状态 \(s.thermalName)") }
        if let previous = sample, previous.adapter != s.adapter {
            log("充电器额定功率 " + (s.adapter.map { String($0) + " W" } ?? "未报告"))
        }
        if !preview {
            let gpuPeak = s.gpuVisiblePeak.map { String(format: "%.2f", $0) } ?? "-"
            let upper = s.gpuMeanUpper.map { String(format: "%.4f", $0) } ?? "-"
            let stage = recovery != nil ? "observing" : (stopping ? "returning" : (running ? "active" : "off"))
            diskLog.write(s.diagnosticLine + " status=" + status.label + " recovery=" + stage
                + " gpuGap=\(s.waitingForGPU) gpuVisiblePeak=\(gpuPeak) gpuMeanUpper=\(upper)")
        }
        lastGPU = s.gpuTarget
        lastSource = s.source
        lastLow = s.lowPower
        lastState = s.thermal
        sample = s
        stale = false
        history.add(s, maxGap: liveConfig[.maxGap])
        defer { menuChanged?() }
        if let live = session as? ObservingSession, live.supportsObservation, !stopping,
           !pollReturn(live, sample: s) { return }
        if !stopping, var gate = recovery {
            let action = gate.update(s, at: preview ? s.time : continuousTime(),
                                     helperGPU: gate.config.actuator == .gpu && !preview && HelperService.canFollowGPU)
            switch action {
            case .wait:
                if gate.obstacle != recovery?.obstacle, let reason = gate.obstacle { log("暂停恢复 · " + reason) }
                recovery = gate
                if gate.receipt != nil { sendObservation(s) }
            case .disconnect(let reason): interruptControl(reason)
            case .cancel(let reason):
                status.acknowledge()
                systemYield(reason)
            case .resume:
                recovery = nil
                if gate.powerStandby {
                    log("系统低电量模式结束，已复核原值，继续原设置")
                } else {
                    if gate.receipt == nil { cadence.resumed(at: s.time, config: gate.config) }
                    log(gate.reducingHeat ? "均温持续高于目标，已核对归还及硬保护，重新预检降温" : "已持续冷却并核对原值，恢复自动调节")
                }
                if var receipt = gate.receipt {
                    receipt.cooling = gate.reducingHeat
                    // This frame only acknowledges the handback. Subsequent samples
                    // start a new window, then the worker repeats its full preflight.
                    guard sendObservation(s, resume: receipt) else { return }
                    status = ControlStatus()
                    advice = nil
                    controller = Governor(gate.config, initial: s, waitForCPU: gate.cpuPending,
                                          confirmedHot: gate.reducingHeat)
                } else {
                    running = false
                    begin(gate.config, waitForCPU: gate.cpuPending, restarting: gate)
                }
                if gate.cpuPending { log("GPU 已允许调节，CPU 仍需完整测温并重新预检") }
            }
            return
        }
        if let replacement {
            // 归还还未完成时也不能遗漏保护。旧采样绝不能用于启动新会话。
            guard let decision = controller?.update(s) else {
                stop("切换时缺少保护状态")
                return
            }
            if decision.stop {
                systemYield(decision.reason)
                return
            }
            if let returnedAt, s.time > returnedAt {
                let previous = controller
                self.replacement = nil
                self.returnedAt = nil
                stopping = false
                running = false
                controller = nil
                begin(replacement, continuing: previous)
            }
            return
        }
        if let session, let step = session.lastStep, !stopping {
            let before = status.label
            if session.config.actuator == .domains, let request = session.lastRequest {
                status.observe(s, domains: request)
            } else {
                status.observe(s, actuator: session.config.actuator, requested: step)
            }
            if before != status.label { log(status.systemReason ?? status.label) }
        }
        if let session, !stopping {
            if session.waitingForAuthorization {
                // The final preflight uses a fresh sample. Do not accumulate
                // automatic steps or issue old targets during authentication.
                controller = Governor(session.config, initial: s, continuing: controller)
            }
            guard let next = controller?.update(s) else {
                stop("无控制状态")
                return
            }
            apply(next, sample: s, to: session)
        } else if !stopping {
            if dryRun == nil || advice?.stop == true { dryRun = Governor(config, initial: s) }
            advice = dryRun?.update(s)
        }
    }

    var startProblem: String? { problem(for: config) }

    private func problem(for candidate: Settings) -> String? {
        if let configIssue { return configIssue }
        if pending { return "请核对上次调节是否已恢复" }
        if stale || !awake { return "采样已超时" }
        guard let sample else { return "等待读数" }
        if candidate.actuator == .system && modes == nil { return "系统电源模式读数不可用" }
        return Protection(candidate, sample, helperGPU: candidate.actuator == .gpu && !preview && HelperService.canFollowGPU).startProblem(
            now: preview ? sample.time : continuousTime(), allowStandby: true)
    }

    func applyDraft() {
        guard page == .home, canApply else { return }
        if let session, var current = controller, current.retarget(config) {
            controller = current
            session.updateGoals(from: current)
            if automaticIntent != nil { automaticIntent = current.config }
            // Do not send a second frame with the same sample timestamp.
            // The next heartbeat evaluates the new goals without releasing hardware.
            lastLog = nil
            notice = nil
            logSettings(current.config)
            log("原地更新自动目标 · " + current.config.controlSummary)
            menuChanged?()
            return
        }
        cadence = RecoveryCadence()
        if session != nil {
            if config.returnsToSystem {
                stop()
            } else {
                automaticIntent = nil
                replacement = config
                closeSession("替换当前设置")
            }
        } else {
            begin(config)
        }
    }

    private func begin(_ config: Settings, continuing previous: Governor? = nil, waitForCPU: Bool = false, restarting: AutomaticRecovery? = nil) {
        guard !running, !stopping, let sample else { return }
        if let reason = problem(for: config) {
            if automaticIntent != nil, !pending, configIssue == nil, awake, let gate = restarting {
                var waiting = gate
                waiting.interrupted(reason)
                recovery = waiting
                running = true
                log("重新预检未通过 · " + reason)
                return
            }
            issue = reason
            notice = nil
            if previous != nil { status.markYield(reason, confirmed: true) }
            log("未应用 · " + reason)
            return
        }
        if case .lowPower? = Protection(config, sample, helperGPU: config.actuator == .gpu && !preview && HelperService.canFollowGPU).event(starting: true) {
            status = ControlStatus()
            status.markYield("系统低电量模式，保留设置待命", confirmed: true)
            running = true
            automaticIntent = config.automaticReentry ? config : nil
            recovery = AutomaticRecovery(config: config, returnedAt: sample.time, powerStandby: true)
            issue = nil
            notice = nil
            log("系统低电量模式下待命，未发出硬件请求")
            menuChanged?()
            return
        }
        let complete: (Outcome) -> Void = { [weak self] result in
            DispatchQueue.main.async { self?.finish(result) }
        }
        if preview {
            if let previewDriver {
                activate(previewDriver(config, complete), sample: sample, original: nil, continuing: previous, waitForCPU: waitForCPU, confirmedHot: restarting?.reducingHeat == true)
            }
            return
        }
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/gpu-session")
        let folder = FileManager.default.temporaryDirectory
        var marked = false
        do {
            let current = config.actuator == .system ? PowerModes.read() : nil
            if config.actuator == .system && (current == nil || current?.ac == 1) {
                throw ControlError.failure("接电模式已变化，请重新核对")
            }
            if config.actuator != .gpu { try HelperService.requireEnabled() }
            let record = Pending(
                actuator: config.actuator, originalAC: current?.ac, originalBattery: current?.battery,
                originalGPU: sample.gpuTarget ?? -1, started: Date(), initiallyUnpublishedE: sample.eFixed == nil)
            try store.mark(record)
            marked = true
            let control = try ControlSession(
                settings: config, sample: sample, gpuExecutable: executable, parent: folder, completion: complete)
            activate(control, sample: sample, original: current, continuing: previous, waitForCPU: waitForCPU, confirmedHot: restarting?.reducingHeat == true)
        } catch {
            if marked { try? store.clear() }
            pending = store.pending
            if error is SessionInterruption, !pending, automaticIntent != nil, var waiting = restarting {
                waiting.interrupted(error.localizedDescription)
                recovery = waiting
                running = true
                log("重新预检中断 · " + error.localizedDescription)
                return
            }
            automaticIntent = nil
            status.acknowledge()
            issue = error.localizedDescription
            log("未启动 · " + error.localizedDescription)
        }
        menuChanged?()
    }

    private func activate(
        _ control: SessionDriver, sample: Sample, original: PowerModes?, continuing previous: Governor?, waitForCPU: Bool, confirmedHot: Bool
    ) {
        status = ControlStatus()
        session = control
        automaticIntent = control.config.automaticReentry ? control.config : nil
        if !preview {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "维持用户发起的调节与归还检查")
        }
        running = true
        dryRun = nil
        notice = nil
        issue = nil
        lastLog = nil
        if original != control.before {
            stop("授权前电源模式发生变化")
            return
        }
        controller = Governor(control.config, initial: sample, continuing: previous, waitForCPU: waitForCPU, confirmedHot: confirmedHot)
        logSettings(control.config)
        log("应用 \(control.config.mode.title) · \(control.config.controlSummary)")
        if let next = controller?.update(sample) { apply(next, sample: sample, to: control) }
    }

    private func logSettings(_ applied: Settings) {
        if !preview, let data = try? JSONEncoder().encode(applied) {
            diskLog.write("settings " + String(decoding: data, as: UTF8.self))
        }
    }

    // A root-side CPU protection may arrive before the next application sample.
    // Do not consume the retry until the cooling window has actually succeeded.
    private func pollReturn(_ live: ObservingSession, sample s: Sample) -> Bool {
        let now = preview ? s.time : continuousTime()
        do {
            if let receipt = try live.receiveStock() {
                let requested = waitingForStock.map { receipt.time >= $0 } ?? false
                guard recovery == nil, live.config.automaticReentry, !replacing,
                      receipt.time <= now, now - receipt.time <= Double(live.config[.maxGap]),
                      receipt.reason != .requested || requested else {
                    systemYield("归还回执不匹配")
                    return false
                }
                waitingForStock = nil
                controller = nil
                advice = nil
                let reason: String
                switch receipt.reason {
                case .cpuCoverage: reason = "CPU 测温暂时停报"
                case .factoryLimit: reason = "原厂限制介入，已归还三域"
                case .cpuHot: reason = "CPU 达到跟随保护温度"
                case .requested: reason = "执行端已归还三域"
                }
                status.markYield(reason, confirmed: true)
                recovery = AutomaticRecovery(config: live.config, returnedAt: receipt.time, receipt: receipt, cadence: cadence)
                log("归还核对通过，保留被动跟踪，等待安全恢复条件")
            } else if let since = waitingForStock {
                guard now - since < Double(live.config[.maxGap]) else {
                    interruptControl("未及时收到执行端归还回执")
                    return false
                }
                sendObservation(s)
                return false
            }
            return true
        } catch {
            systemYield(error.localizedDescription)
            return false
        }
    }

    @discardableResult
    private func sendObservation(_ s: Sample, resume: StockReceipt? = nil) -> Bool {
        guard let live = session as? ObservingSession, live.supportsObservation else {
            systemYield("被动跟踪会话已结束")
            return false
        }
        do {
            try live.observeStock(s, resume: resume)
            if !preview {
                let label = resume == nil ? "原厂观察" : "重新预检"
                diskLog.write("feedback t=\(s.time) scope=\(live.config.powerScope.rawValue) sent=0,0,\(GPUCap.stock.mW) budgetW=- waitingGPU=false missing=false state=\(label)")
            }
            return true
        } catch is DomainPeerEnded {
            peerEnded()
            return false
        } catch {
            systemYield(error.localizedDescription)
            return false
        }
    }

    private func peerEnded() {
        // A worker may close first, including on a verified timeout (48 or 80).
        // A close is neither permission to restart nor a user cancellation.
        closeSession("执行端连接结束")
    }

    private func apply(_ next: Advice, sample s: Sample, to control: SessionDriver) {
        advice = next
        if next.stop {
            if let cause = next.recovery, cause != .lowPower, cause != .pressure, cause != .restart, control.config.automaticReentry,
               let live = control as? ObservingSession, live.supportsObservation {
                waitingForStock = s.time
                controller = nil
                status.markYield(next.reason, confirmed: true)
                log(next.reason + "，正在核对归还")
                sendObservation(s)
                return
            }
            if next.recovery == .restart {
                interruptControl(next.reason)
                return
            }
            if next.recovery != nil {
                localReturn = next.recovery
                status.markYield(next.reason, confirmed: true)
                closeSession(next.reason)
                return
            }
            systemYield(next.reason)
            return
        }
        do {
            try control.send(next, sample: s)
            if !preview && !control.waitingForAuthorization && control.config.mode == .automatic {
                let request = next.request
                let feedback = next.budget?.diagnostic ?? "budgetW=-"
                diskLog.write("feedback t=\(s.time) scope=\(control.config.powerScope.rawValue) "
                    + "sent=\(request.p),\(request.e),\(request.gpu.mW) \(feedback)"
                    + " waitingGPU=\(next.awaitingCoverage) missing=\(next.missing) state=\(next.tag)")
            }
            let text =
                control.waitingForAuthorization ? "等待后台服务" : "请求 \(next.title(control.config)) · " + next.reason
            if lastLog != text {
                log(text)
                lastLog = text
            }
        } catch is DomainPeerEnded {
            peerEnded()
        } catch let interruption as SessionInterruption {
            interruptControl(interruption.localizedDescription)
        } catch {
            issue = error.localizedDescription
            stop(error.localizedDescription)
        }
    }

    func platformEvent(_ event: Protection.Event) {
        guard running else { return }
        let reason = event.description(liveConfig)
        if case .pressure = event, liveConfig.automaticReentry {
            if recovery != nil {
                recovery?.interrupted()
                return
            }
            guard !stopping && !replacing && waitingForStock == nil else { return }
            localReturn = .pressure
            status.markYield(reason, confirmed: true)
            closeSession(reason)
            return
        }
        if case .lowPower = event {
            if recovery != nil || stopping { return }
            localReturn = .lowPower
            status.markYield(reason, confirmed: true)
            closeSession(reason)
        } else { systemYield(reason) }
    }

    // Keep only the applied policy. A stale observation cannot authorize a new session.
    private func interruptControl(_ reason: String) {
        guard running else { return }
        guard automaticIntent != nil || recovery?.powerStandby == true else {
            systemYield(reason)
            return
        }
        if session == nil {
            recovery?.interrupted(reason)
            return
        }
        guard !stopping else { return }
        recovery = nil
        waitingForStock = nil
        localReturn = .restart
        status.markYield(reason, confirmed: true)
        closeSession(reason)
    }

    func systemYield(_ reason: String) {
        guard running else { return }
        issue = reason
        status.markYield(reason, confirmed: true)
        stop(reason)
        menuChanged?()
    }

    func acknowledgeYield() {
        status.acknowledge()
        if !pending { issue = nil }
        menuChanged?()
    }

    func stop(_ reason: String = "手动停止") {
        automaticIntent = nil
        replacement = nil
        returnedAt = nil
        localReturn = nil
        if recovery != nil || waitingForStock != nil {
            recovery = nil
            waitingForStock = nil
            controller = nil
            log(reason + "，已取消自动恢复")
            if session != nil { closeSession(reason) }
            else { running = false }
            menuChanged?()
            return
        }
        if session == nil && stopping {
            controller = nil
            stopping = false
            running = false
            log(reason)
            menuChanged?()
            return
        }
        closeSession(reason)
    }

    private func closeSession(_ reason: String) {
        guard let session, !stopping else { return }
        stopping = true
        log(reason + "，正在核对归还")
        session.close()
        menuChanged?()
    }

    private func finish(_ result: Outcome) {
        let endedConfig = session?.config
        waitingForStock = nil
        recovery = nil
        let mayContinue = !replacing && termination == nil && configIssue == nil && issue == nil
        // Helper 可能比菜单先观察到电量切换。只有明确的低电量证据和已核对的归还才允许待命。
        let observedLow = localReturn == .lowPower || sample?.lowPower == true
            || (!preview && ProcessInfo.processInfo.isLowPowerModeEnabled)
        let factoryExit = (result.actuator == .domains && result.domainResult?.first == 16 && result.status == 16)
            || (result.actuator == .gpu && result.status == 16 && result.trace.contains("system_yield "))
        let waitForPower = mayContinue && (automaticIntent != nil || (!stopping || localReturn == .lowPower) && awake && !stale) && observedLow && result.returned
            && ((localReturn == .lowPower && result.verified) || (factoryExit && (localReturn == nil || localReturn == .lowPower)))
        // A watchdog return destroys the old subscription. A verified final
        // receipt may start a fresh cooldown, never reuse old observation time.
        let mayRetry = mayContinue && automaticIntent != nil
            && AutomaticRecovery.eligible(result, localEvent: localReturn != nil)
        localReturn = nil
        session?.close()
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        if !preview, let end = result.domainResult { diskLog.write("domain_end " + String(describing: end)) }
        if let end = result.domainResult, end[0] != 0, end[1] == 1 {
            status.markYield(result.explanation, confirmed: true)
        } else if result.actuator == .domains && !result.returned {
            status.markYield("归还待核对", confirmed: true)
        }
        if result.actuator == .gpu && result.trace.contains("system_yield ") {
            status.markYield("原厂热状态、模式或 GPU 约束变化", confirmed: true)
        }
        status.release()
        session = nil
        advice = nil
        dryRun = nil
        if let modes = result.after { self.modes = modes }
        if result.returned && !preview {
            do { try store.clear() } catch { issue = "归还已核对，但会话记录未清除" }
        }
        if result.verified {
            if let reason = issue {
                issue = reason + "，已核对归还"
            } else {
                notice = result.explanation
            }
        } else {
            issue = result.explanation + (result.returned ? "，原值已核对" : "")
        }
        pending = store.pending
        if !pending, let endedConfig = automaticIntent ?? endedConfig, waitForPower || mayRetry {
            controller = nil
            stopping = false
            issue = nil
            notice = nil
            if waitForPower { status.acknowledge() }
            status.markYield(waitForPower ? "系统低电量模式，保留设置待命" : result.explanation, confirmed: true)
            recovery = AutomaticRecovery(config: endedConfig,
                                         returnedAt: preview ? (sample?.time ?? 0) : continuousTime(),
                                         powerStandby: waitForPower, cadence: cadence)
            log(waitForPower ? "低电量待命，已核对归还" : "归还核对通过，仅监测，等待安全恢复条件")
        } else if replacing && result.verified && !pending && issue == nil && status.systemReason == nil && awake && !stale
            && termination == nil
        {
            returnedAt = preview ? sample?.time : continuousTime()
            notice = nil
        } else {
            if automaticIntent != nil, let reason = issue {
                log("自动恢复已停止 · " + reason)
                status.acknowledge()
                status.markYield(reason, confirmed: true)
            }
            automaticIntent = nil
            replacement = nil
            returnedAt = nil
            controller = nil
            running = false
            stopping = false
        }
        log("\(result.explanation) · 退出码 \(result.status)")
        menuChanged?()
        if termination != nil && !preview { diskLog.flush() }
        termination?()
        termination = nil
    }

    func verifyPending(acknowledge: Bool = false) {
        guard !preview, !running, pending else { return }
        do {
            if !acknowledge {
                let previous = try store.pendingRecord()
                guard !stale,
                    previous.matches(sample, modes: previous.actuator == .system ? PowerModes.read() : nil)
                else { throw ControlError.failure("当前值与原记录不符或缺失，不自动覆盖") }
            }
            try store.clear()
            pending = false
            issue = nil
            notice = acknowledge ? "已保留现值，未执行恢复" : "原始设置核对通过"
            log(notice!)
            menuChanged?()
        } catch {
            issue = error.localizedDescription
            log(error.localizedDescription)
        }
    }

    func quit(_ completion: @escaping () -> Void) {
        flushSave()
        if session != nil {
            termination = completion
            stop("退出应用")
        } else {
            stop("退出应用")
            if !preview { diskLog.flush() }
            completion()
        }
    }

    func clearMessage() {
        if !pending { issue = nil }
        notice = nil
    }

    private func scheduleSave() {
        saveItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flushSave() }
        saveItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        menuChanged?()
    }

    func flushSave() {
        guard !preview, configIssue == nil, saveItem != nil else { return }
        saveItem?.cancel()
        saveItem = nil
        do { try config.save(store.file) } catch {
            configIssue = "无法保存设置，请检查配置目录"
            log(error.localizedDescription)
        }
    }

    func reload(reset: Bool) {
        guard !running, !preview else { return }
        saveItem?.cancel()
        saveItem = nil
        do {
            let new = try reset ? store.defaults : store.read()
            if reset { try new.save(store.file) }
            config = new
            configIssue = nil
            notice = reset ? "已恢复默认设置" : "已重载设置"
            log(notice!)
        } catch {
            configIssue = "配置未加载。请修正 JSON 或恢复默认值。"
            log(error.localizedDescription)
        }
    }

    func reveal() {
        guard !preview else { return }
        do {
            if !store.exists { try config.save(store.file) }
            NSWorkspace.shared.activateFileViewerSelecting([store.file])
        } catch { issue = error.localizedDescription }
    }

    func copyEvents() {
        let summary = events.map { $0.timestamp + "  " + $0.message }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
        notice = "已复制事件记录"
    }
}

func metric(_ value: Double?, digits: Int = 1) -> String {
    guard let value, value.isFinite else { return "—" }
    return String(format: "%.*f", digits, value)
}
func mwText(_ value: Int?) -> String {
    guard let value else { return "—" }
    return metric(Double(value) / 1000, digits: value % 1000 == 0 ? 0 : 3) + " W"
}
