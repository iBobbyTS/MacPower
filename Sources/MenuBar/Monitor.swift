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
    // config 是可持久化的草稿。运行中的策略、读回与保护只使用执行端的不可变快照。
    private(set) var session: SessionDriver?
    @Published private(set) var recovery: AutomaticRecovery?
    private var localReturn: Advice.Recovery?
    @Published private var waitingForStock: Double?
    private var retries = 0
    var liveConfig: Settings { session?.config ?? recovery?.config ?? replacement ?? config }
    @Published private var replacement: Settings?
    private var returnedAt: Double?
    var replacing: Bool { replacement != nil }
    var editingLocked: Bool { stopping || configIssue != nil || replacing || recovery != nil || waitingForStock != nil }
    var effectiveText: String {
        if pending { return "归还待核对" }
        if waitingForStock != nil { return "正在核对归还…" }
        if let recovery { return recovery.powerStandby ? "系统低电量 · 待命" : "系统控制 · 等待安全恢复" }
        if stopping { return session == nil ? "等待新读数…" : "正在归还…" }
        guard let session else { return "系统控制" }
        if session.waitingForAuthorization { return "等待后台服务…" }
        // Keep the applied power target stable across idle/wake transitions.
        if session.config.mode == .manual && sample?.waitingForTemperature == true && session.lastRequest == .stock {
            return "已应用 · 等待完整测温"
        }
        if session.config.actuator == .domains, let request = session.lastRequest,
           (request.p != 0 || request.e != 0), sample?.matches(request) != true {
            if let sample, sample.cpuPending(request) {
                return request.gpu == .stock ? "CPU 尚未接管" : "仅 GPU " + request.gpu.name + " · CPU 尚未接管"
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
    private var awake = true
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

    func suspend(_ why: String) {
        generation += 1
        awake = false
        timer?.cancel()
        timer = nil
        watchdog?.invalidate()
        watchdog = nil
        status.release()
        stop(why)
        history = RollingWindow()
        sample = nil
        dryRun = nil
        advice = nil
        home()
        menuChanged?()
    }

    func resume() {
        guard !awake else { return }
        awake = true
        log("重新订阅传感器，旧会话不会重启。")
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
                systemYield("采样超时")
                menuChanged?()
            }
        }
    }

    func receive(_ s: Sample) {
        if !preview && !s.isFresh(at: continuousTime(), liveConfig) {
            systemYield("样本送达时已过期")
            return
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
            diskLog.write(s.diagnosticLine + " status=" + status.label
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
        if var gate = recovery {
            let action = gate.update(s, at: preview ? s.time : continuousTime())
            switch action {
            case .wait:
                recovery = gate
                if gate.receipt != nil { sendObservation(s) }
            case .cancel(let reason): systemYield(reason)
            case .resume:
                recovery = nil
                if gate.powerStandby {
                    log("系统低电量模式结束，已复核原值，继续原设置")
                } else {
                    retries += 1
                    log("已持续冷却并核对原值，恢复自动调节 \(retries)/\(gate.config[.retryLimit])")
                }
                if let receipt = gate.receipt {
                    // This frame only acknowledges the handback. Subsequent samples
                    // start a new window, then the worker repeats its full preflight.
                    guard sendObservation(s, resume: receipt) else { return }
                    status = ControlStatus()
                    advice = nil
                    controller = Governor(gate.config, initial: s)
                } else {
                    running = false
                    begin(gate.config)
                }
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
        return Protection(candidate, sample).startProblem(
            now: preview ? sample.time : continuousTime(), allowStandby: true)
    }

    func applyDraft() {
        guard page == .home, canApply else { return }
        retries = 0
        if session != nil {
            if config.returnsToSystem {
                stop()
            } else {
                replacement = config
                closeSession("替换当前设置")
            }
        } else {
            begin(config)
        }
    }

    private func begin(_ config: Settings, continuing previous: Governor? = nil) {
        guard !running, !stopping, let sample else { return }
        if let reason = problem(for: config) {
            issue = reason
            notice = nil
            if previous != nil { status.markYield(reason, confirmed: true) }
            log("未应用 · " + reason)
            return
        }
        if case .lowPower? = Protection(config, sample).event(starting: true) {
            status = ControlStatus()
            status.markYield("系统低电量模式，保留设置待命", confirmed: true)
            running = true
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
                activate(previewDriver(config, complete), sample: sample, original: nil, continuing: previous)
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
            activate(control, sample: sample, original: current, continuing: previous)
        } catch {
            if marked { try? store.clear() }
            pending = store.pending
            issue = error.localizedDescription
            log("未启动 · " + error.localizedDescription)
        }
        menuChanged?()
    }

    private func activate(
        _ control: SessionDriver, sample: Sample, original: PowerModes?, continuing previous: Governor?
    ) {
        status = ControlStatus()
        session = control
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
        controller = Governor(control.config, initial: sample, continuing: previous)
        if !preview, let data = try? JSONEncoder().encode(control.config) {
            diskLog.write("settings " + String(decoding: data, as: UTF8.self))
        }
        log("应用 \(control.config.mode.title) · \(control.config.controlSummary)")
        if let next = controller?.update(sample) { apply(next, sample: sample, to: control) }
    }

    private func canRetry(_ config: Settings) -> Bool {
        config.automaticReentry && retries < config[.retryLimit]
    }

    // A root-side CPU protection may arrive before the next application sample.
    // Do not consume the retry until the cooling window has actually succeeded.
    private func pollReturn(_ live: ObservingSession, sample s: Sample) -> Bool {
        let now = preview ? s.time : continuousTime()
        do {
            if let receipt = try live.receiveStock() {
                let requested = waitingForStock.map { receipt.time >= $0 } ?? false
                guard recovery == nil, canRetry(live.config), !replacing,
                      receipt.time <= now, now - receipt.time <= Double(live.config[.maxGap]),
                      receipt.reason != .requested || requested else {
                    systemYield("归还回执不匹配或重试次数已用完")
                    return false
                }
                waitingForStock = nil
                controller = nil
                advice = nil
                let reason = receipt.reason == .cpuCoverage ? "CPU 测温暂时停报" : "执行端已归还三域"
                status.markYield(reason, confirmed: true)
                recovery = AutomaticRecovery(config: live.config, returnedAt: receipt.time, receipt: receipt)
                log("归还核对通过，保留被动跟踪，等待完整读数与持续冷却")
            } else if let since = waitingForStock {
                guard now - since < Double(live.config[.maxGap]) else {
                    systemYield("未及时收到执行端归还回执")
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
        } catch {
            systemYield(error.localizedDescription)
            return false
        }
    }

    private func apply(_ next: Advice, sample s: Sample, to control: SessionDriver) {
        advice = next
        if next.stop {
            if let cause = next.recovery, cause != .lowPower, canRetry(control.config),
               let live = control as? ObservingSession, live.supportsObservation {
                waitingForStock = s.time
                controller = nil
                status.markYield(next.reason, confirmed: true)
                log(next.reason + "，正在核对归还")
                sendObservation(s)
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
        } catch {
            issue = error.localizedDescription
            stop(error.localizedDescription)
        }
    }

    func platformEvent(_ event: Protection.Event) {
        guard running else { return }
        let reason = event.description(liveConfig)
        if case .lowPower = event {
            if recovery != nil || stopping { return }
            localReturn = .lowPower
            status.markYield(reason, confirmed: true)
            closeSession(reason)
        } else { systemYield(reason) }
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
        let lostObservation = waitingForStock != nil || recovery?.receipt != nil
        waitingForStock = nil
        recovery = nil
        let mayContinue = (!stopping || localReturn != nil) && !replacing
            && termination == nil && awake && !stale && configIssue == nil && issue == nil
        // Helper 可能比菜单先观察到电量切换。只有明确的低电量证据和已核对的归还才允许待命。
        let observedLow = localReturn == .lowPower || sample?.lowPower == true
            || (!preview && ProcessInfo.processInfo.isLowPowerModeEnabled)
        let factoryExit = (result.actuator == .domains && result.domainResult?.first == 16 && result.status == 16)
            || (result.actuator == .gpu && result.status == 16 && result.trace.contains("system_yield "))
        let waitForPower = mayContinue && observedLow && result.returned
            && ((localReturn == .lowPower && result.verified) || (factoryExit && (localReturn == nil || localReturn == .lowPower)))
        let mayRetry = mayContinue && !lostObservation && localReturn != .lowPower
            && AutomaticRecovery.eligible(result, localEvent: localReturn != nil)
        localReturn = nil
        session?.close()
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        if !preview, let end = result.domainResult { diskLog.write("domain_end " + String(describing: end)) }
        if let result = result.domainResult, [16, 41, 42, 43, 46, 47, 80, 81].contains(result[0]), result[1] == 1 {
            status.markYield(result[0] == 16 ? "原厂限制介入" : "跟随保护已触发", confirmed: true)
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
        if !pending, let endedConfig, let sample,
           waitForPower || (mayRetry && canRetry(endedConfig)) {
            controller = nil
            stopping = false
            issue = nil
            notice = nil
            if waitForPower { status.acknowledge() }
            status.markYield(waitForPower ? "系统低电量模式，保留设置待命" : result.explanation, confirmed: true)
            recovery = AutomaticRecovery(config: endedConfig,
                                         returnedAt: preview ? sample.time : continuousTime(),
                                         powerStandby: waitForPower)
            log(waitForPower ? "低电量待命，已核对归还" : "归还核对通过，仅监测，等待完整读数与持续冷却")
        } else if replacing && result.verified && !pending && issue == nil && status.systemReason == nil && awake && !stale
            && termination == nil
        {
            returnedAt = preview ? sample?.time : continuousTime()
            notice = nil
        } else {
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
