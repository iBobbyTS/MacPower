import ServiceManagement
import AppKit
import SwiftUI

@MainActor
struct SettingsPage: View {
    @ObservedObject var model: Monitor
    @State private var reset = false
    @State private var helperMessage: String?
    @State private var helperBusy = false
    var body: some View {
        HStack {
            Text("菜单栏显示")
            Spacer()
            Picker("菜单栏显示", selection: $model.config.menu) {
                ForEach(MenuMetric.allCases, id: \.self) { Text($0.name).tag($0) }
            }.labelsHidden().pickerStyle(.menu).disabled(model.locked).frame(width: 135)
        }
        HStack {
            Text("功率目标")
            Spacer()
            Picker("功率目标", selection: $model.config.powerScope) {
                ForEach(PowerScope.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).frame(width: 180).disabled(model.locked)
        }
        Divider()
        VStack(spacing: 2) {
            MenuRow(title: Page.goals.rawValue, value: model.config.automaticActuator.title) { model.show(.goals) }
            MenuRow(
                title: Page.domains.rawValue, value: model.config.link ? "\(model.config.level)%" : ""
            ) { model.show(.domains) }
            MenuRow(title: Page.response.rawValue) { model.show(.response) }
            MenuRow(title: Page.protection.rawValue) { model.show(.protection) }
            MenuRow(title: Page.diagnostics.rawValue) { model.show(.diagnostics) }
        }
        Divider()
        HStack {
            if reset {
                Text("恢复所有默认设置？")
                Spacer()
                Button("取消") { reset = false }
                Button("恢复") {
                    model.reload(reset: true)
                    reset = false
                }
            } else {
                Button("配置文件") { model.reveal() }
                Button("重新加载") { model.reload(reset: false) }.disabled(model.running)
                Spacer()
                Button("恢复默认…") { reset = true }.disabled(model.running)
            }
        }.controlSize(.small)
        HStack {
            Text("后台服务")
            Text(HelperService.state).foregroundStyle(.secondary)
            Spacer()
            Button(HelperService.service.status == .enabled ? "检查连接" : "启用…") {
                do {
                    try HelperService.requireEnabled()
                    helperBusy = true
                    if !MPRequest("check", "", [], { code, _ in
                        DispatchQueue.main.async {
                            helperBusy = false
                            helperMessage = code == 0 ? "后台服务连接正常" : "连接失败，请停用后重新启用"
                        }
                    }) {
                        helperBusy = false
                        helperMessage = "无法校验签名"
                    }
                } catch { helperMessage = error.localizedDescription }
            }
            if HelperService.service.status == .enabled || HelperService.service.status == .requiresApproval {
                Button("停用") {
                    helperBusy = true
                    Task { @MainActor in
                        do {
                            try await HelperService.service.unregister()
                            helperMessage = "后台服务已注销"
                        } catch { helperMessage = error.localizedDescription }
                        helperBusy = false
                    }
                }
            }
        }.controlSize(.small).disabled(model.running || model.pending || helperBusy)
        if let helperMessage { Text(helperMessage).captionText() }
        if let reason = model.configIssue ?? model.notice {
            Text(reason).captionText()
        } else if model.running {
            Text("首页可随时调整。修改高级设置前请先停止。").captionText()
        }
        HStack {
            Text(
                "MacPower "
                    + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            )
            .font(Style.fine).foregroundStyle(.secondary)
            Spacer()
            Button("退出 MacPower") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }.padding(.top, 6)
    }
}

@MainActor
struct DiagnosticsPage: View {
    @ObservedObject var model: Monitor
    @State private var accept = false
    private var s: Sample? { model.stale ? nil : model.sample }
    var body: some View {
        if model.pending {
            SectionTitle("上次调节未确认恢复")
            if let record = try? model.store.pendingRecord() {
                let original =
                    record.actuator == .domains
                    ? "P0 / P1 / E 自动，GPU 原厂"
                    : record.actuator == .gpu
                        ? mwText(record.originalGPU)
                        : "接电 \(record.originalAC ?? -1) / 电池 \(record.originalBattery ?? -1)"
                InfoRow("原设置", original)
            }
            Text("复核只读当前值。保留现值会清除记录，无法恢复设置。").captionText()
            HStack {
                Button("复核当前值") { model.verifyPending() }
                Spacer()
                if accept {
                    Button("取消") { accept = false }
                    Button("确认清除记录") {
                        model.verifyPending(acknowledge: true)
                        accept = false
                    }
                } else {
                    Button("保留现值…") { accept = true }
                }
            }.controlSize(.small)
            if let issue = model.issue { Text(issue).captionText() }
            Divider()
        }
        if let notice = model.notice { Text(notice).captionText() }
        SectionTitle(s?.supported == true ? "M4 Max · Mac16,5" : "私有读数未连接")
        InfoRow("接电 / 电池模式", model.stale ? "—" : model.modes.map { "\($0.ac) / \($0.battery)" } ?? "—")
        InfoRow("保持核心簇在线", s?.clusterHold.map { $0 == 1 ? "开启" : "关闭" } ?? "—")
        InfoRow("固定请求 P0 / P1 / E", pair(s?.p0Fixed, s?.p1Fixed) + " / " + (s?.eFixed.map(String.init) ?? "—"))
        InfoRow("AGX 绝对目标", mwText(s?.gpuTarget))
        if let feedback = s?.feedback {
            InfoRow("GPU 跟随", feedback.cap.name + " · " + feedback.phase.name)
        }
        InfoRow("原厂 PPM 上限", mwText(s?.gpuPPM))
        InfoRow("CLTM / PPM 性能", pair(s?.gpuCLTMPerf, s?.gpuPPMPerf))
        InfoRow(
            "有效探头",
            "CPU " + (s?.validCPU.map(String.init) ?? "—") + "/112  GPU "
                + (s?.validGPU.map(String.init) ?? "—") + "/44")
        if let s, s.cpuMean == nil {
            InfoRow("可见 CPU 最高温", metric(s.visiblePeak) + " °C")
            if s.waitingForTemperature {
                InfoRow("CPU 参考均温", "≈" + metric(s.referenceCPU) + " °C")
                InfoRow("完整分组内的探头", "\(s.trustedCount ?? 0) / 112")
            }
            InfoRow("Tp 异常或缺失", s.unavailableTp.map(String.init) ?? "—")
        }
        InfoRow("电池通道温差", metric(s?.batterySpread, digits: 2) + " °C")
        InfoRow("单次采集", metric(s?.readMS) + " ms")
        if let advice = model.advice {
            Divider()
            InfoRow(
                model.running ? "当前请求" : "策略预览", advice.tag + " · " + advice.title(model.liveConfig))
            Text(advice.reason).captionText()
        }
        Divider()
        HStack {
            Text("运行记录").font(Style.heading)
            Spacer()
            Button("打开日志") { NSWorkspace.shared.open(DiagnosticLog.folder) }.buttonStyle(.link)
            Button("复制记录") { model.copyEvents() }.buttonStyle(.link)
        }
        ForEach(model.events) { entry in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.timestamp).font(Style.fine.monospacedDigit()).foregroundStyle(.secondary)
                Text(entry.message).font(Style.fine).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private func pair(_ a: Int?, _ b: Int?) -> String {
        (a.map(String.init) ?? "—") + " / " + (b.map(String.init) ?? "—")
    }
}
