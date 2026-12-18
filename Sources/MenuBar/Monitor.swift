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
    var liveConfig: Settings { session?.config ?? replacement ?? config }
    @Published private var replacement: Settings?
    private var returnedAt: Double?
    var replacing: Bool { replacement != nil }
    var editingLocked: Bool { stopping || configIssue != nil || replacing }
    var effectiveText: String {
        if pending { return "归还待核对" }
        if stopping { return session == nil ? "等待新读数…" : "正在归还…" }
        guard let session else { return "系统控制" }
        if session.waitingForAuthorization { return "等待后台服务…" }
        // Keep the applied power target stable across idle/wake transitions.
        if session.config.mode == .manual && sample?.waitingForTemperature == true && session.lastRequest == .stock {
            return "已应用 · 等待完整测温"
        }
        if session.config.actuator == .domains, let request = session.lastRequest,
           (request.p != 0 || request.e != 0), !status.holding {
            return "正在核对 CPU 状态…"
        }
        if session.lastStep == nil || (session.config.mode == .manual && !status.holding) {
            return "等待读回…"
        }
        if session.config.mode == .automatic, let sample {
            if let watts = session.config.machineBudget(sample) { return "功耗 " + String(Int(watts)) + " W" }
            if session.config.targets(for: sample).contains(.adapterMargin) { return "功耗待识别" }
            return "功耗未设限"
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
    private let io = DispatchQueue(label: "local.macpower.sensors", qos: .utility)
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
        log("只读启动。没有自动恢复调节会话。")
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
        if !preview && continuousTime() - s.time > Double(liveConfig[.maxGap]) {
            systemYield("样本送达时已过期")
            return
        }
        if lastSource != s.source || lastLow != s.lowPower {
            if lastSource != nil { refreshModes() }
            log("\(s.sourceName) · 低电量\(s.lowPower == true ? "开启" : "关闭")")
        }
        if lastGPU != s.gpuTarget { log("AGX 读回 \(mwText(s.gpuTarget))") }
        if lastState != s.thermal { log("系统热状态 \(s.thermalName)") }
        if let previous = sample, previous.adapter != s.adapter || previous.source != s.source {
            if running && (!stopping || replacing)
                && (replacing || !liveConfig.permitsTransition(from: previous, to: s))
            {
                systemYield("供电条件变化")
            }
            dryRun = nil
        }
        if !preview {
            diskLog.write(s.diagnosticLine + " status=" + status.indicator.rawValue)
        }
        lastGPU = s.gpuTarget
        lastSource = s.source
        lastLow = s.lowPower
        lastState = s.thermal
        sample = s
        stale = false
        history.add(s, maxGap: liveConfig[.maxGap])
        defer { menuChanged?() }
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
            let before = status.indicator
            if session.config.actuator == .domains, let request = session.lastRequest {
                status.observe(s, domains: request)
            } else {
                status.observe(s, actuator: session.config.actuator, requested: step)
            }
            if before != status.indicator { log(status.systemReason ?? status.indicator.rawValue) }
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
        return Governor.canStart(sample, candidate, now: preview ? sample.time : continuousTime())
    }

    func applyDraft() {
        guard page == .home, canApply else { return }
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

    private func apply(_ next: Advice, sample s: Sample, to control: SessionDriver) {
        advice = next
        if next.stop {
            systemYield(next.reason)
            return
        }
        do {
            try control.send(next, sample: s)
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
        session?.close()
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        if !preview, let end = result.domainResult { diskLog.write("domain_end " + String(describing: end)) }
        if let result = result.domainResult, [16, 41, 42, 43, 80, 81].contains(result[0]), result[1] == 1 {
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
        if replacing && result.verified && !pending && issue == nil && status.systemReason == nil && awake && !stale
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
