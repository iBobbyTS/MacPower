import SwiftUI

extension Monitor {
    var controlHint: String? {
        if running {
            if canApply && config.returnsToSystem { return "应用后将交还系统控制。" }
            if sample?.feedback?.phase == .readOnly { return "GPU 目标来源待核对，仅观察 GPU。" }
            if sample?.feedback?.phase == .factory { return "GPU 沿用较低的原厂目标。" }
            if let advice, advice.state == .floor || advice.state == .limited { return advice.reason }
            if advice?.awaitingCoverage == true { return "等待 GPU 测温刷新。" }
            return nil
        }
        guard !config.returnsToSystem else { return nil }
        if let startProblem { return startProblem }
        if sample?.waitingForTemperature != true && sample?.canOnlyLower(config) == true { return "CPU 温度不完整，只允许降档" }
        return nil
    }

    var hasFeedback: Bool {
        pending || configIssue != nil || status.systemReason != nil || issue != nil || notice != nil
            || controlHint != nil
    }
}

@MainActor
struct Overview: View {
    @ObservedObject var model: Monitor
    @State private var hover = false
    private var s: Sample? { model.stale ? nil : model.sample }
    private var c: Settings { model.config }

    var body: some View {
        Button {
            model.show(.readings)
        } label: {
            HStack(spacing: 0) {
                metricView(c.powerScope.label, c.powerScope.watts(s), "W")
                metricView("较高均温", s?.displayTemperature, "°C", approximate: s?.waitingForTemperature == true)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }.padding(.horizontal, 7).frame(height: 58).menuHover(hover)
        }.buttonStyle(.plain).onHover { hover = $0 }.padding(.horizontal, -7)
            .help("查看功率、频率、温度和风扇").accessibilityHint("查看实时数据")
        Divider()
        Picker("调节模式", selection: $model.config.mode) {
            ForEach(ControlMode.allCases, id: \.self) { mode in
                Text(mode.title).tag(mode)
            }
        }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
            .frame(maxWidth: .infinity).disabled(model.editingLocked)
        if c.mode == .manual {
            ManualControls(model: model).disabled(model.editingLocked)
        } else {
            AutomaticControls(model: model).disabled(model.editingLocked)
            Text(
                c.hasBatteryTarget
                    ? (s.map { ActivePolicy(c, $0).usesBatteryTarget } == true
                        ? "离电功率替代通用功率和充电器预留。" : "接电时不计入离电功率。")
                    : "所有勾选的同时生效。"
            ).font(Style.fine).foregroundStyle(.secondary)
        }
        feedback
    }

    private func metricView(_ title: String, _ value: Double?, _ unit: String, approximate: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(Style.fine).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text((approximate ? "≈" : "") + metric(value)).font(.system(size: 27, weight: .medium)).monospacedDigit()
                Text(unit).font(.system(size: 14)).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var feedback: some View {
        HStack(spacing: 4) {
            if model.pending || model.configIssue != nil {
                Button(model.pending ? "核对上次调节的设置…" : "修复配置文件…") {
                    model.show(model.pending ? .diagnostics : .settings)
                }.buttonStyle(.link)
            } else if let reason = model.yieldReason {
                Text(reason).foregroundStyle(.red)
                Spacer()
                if !model.running { Button("知道了") { model.acknowledgeYield() }.buttonStyle(.link) }
            } else if let message = model.issue ?? model.notice {
                Text(message).foregroundStyle(model.issue == nil ? Color.secondary : Color.primary)
                Spacer(minLength: 0)
                Button {
                    model.clearMessage()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("关闭提示")
            } else if let hint = model.controlHint {
                Text(hint).foregroundStyle(.secondary)
            }
        }.font(Style.fine).fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
struct Readings: View {
    @ObservedObject var model: Monitor
    private var s: Sample? { model.stale ? nil : model.sample }
    private var c: Settings { model.liveConfig }
    var body: some View {
        HStack(spacing: 20) {
            graph(.machine, c.powerScope.label)
            graph(.temperature, "较高均温")
        }
        HStack {
            Text("最近 60 秒")
            Spacer()
            Text("热状态 " + (s?.thermalName ?? "未知"))
        }.font(Style.fine).foregroundStyle(.secondary)
        Divider()
        InfoRow("CPU / GPU 功率", "\(metric(s?.cpu)) / \(metric(s?.gpu)) W")
        InfoRow("整机 / CPU + GPU", "\(metric(s?.system)) / \(metric(s?.processorWatts)) W")
        if s != nil {
            let budget = model.advice?.budget
            if model.running, let goal = budget?.target {
                InfoRow("CPU + GPU 预算", "\(metric(goal)) W")
            }
            if model.running, let outside = budget?.outside {
                InfoRow("其他负载估算", "\(metric(outside)) W")
            }
            let meters = budget?.readOnly ?? ReadOnlyPower(model.history.rows)
            InfoRow("ANE / 内存", "\(metric(meters.ane)) / \(metric(meters.dram)) W")
        }
        InfoRow("CPU / GPU 均温", "\(metric(s?.cpuMean)) / \(metric(s?.gpuMean)) °C")
        InfoRow("CPU / GPU 热点", "\(metric(s?.cpuPeak)) / \(metric(s?.gpuPeak)) °C")
        InfoRow("风扇转速", "\(metric(s?.fan0, digits: 0)) / \(metric(s?.fan1, digits: 0)) RPM")
        Divider()
        Grid(horizontalSpacing: 14, verticalSpacing: 7) {
            GridRow {
                Text("处理器").gridColumnAlignment(.leading)
                Text("活跃频率").gridColumnAlignment(.trailing)
                Text("活跃率").gridColumnAlignment(.trailing)
            }.foregroundStyle(.secondary)
            cluster("P0", s?.p0.mhz, s?.p0.active)
            cluster("P1", s?.p1.mhz, s?.p1.active)
            cluster("E", s?.e.mhz, s?.e.active)
            cluster("GPU", s?.gpuMHz, s?.gpuActive)
        }.font(Style.number)
        if c.actuator == .system {
            let p = metric(s?.measurement(.pAbove, c), digits: 0)
            let e = metric(s?.measurement(.eAbove, c), digits: 0)
            InfoRow("P 核 / E 核超参考档占比", "\(p)% / \(e)%")
        } else {
            InfoRow("GPU 功率目标", s?.gpuTarget == GPUCap.stock.mW ? "原厂" : mwText(s?.gpuTarget))
        }
        Divider()
        InfoRow("电源", source)
        InfoRow(
            "电池",
            "\(metric(s?.batteryPercent,digits:0))%  ·  \(metric(s?.batteryMax)) °C  ·  \(metric(s?.batteryCurrent,digits:0)) mA"
        )
        MenuRow(title: "诊断与记录") { model.show(.diagnostics) }
    }
    private var source: String {
        guard let s else { return "—" }
        let name = s.sourceName + (s.adapter.map { " \($0) W" } ?? "")
        if s.lowPower == true { return name + " · 低电量" }
        if s.source == "AC", let modes = model.modes, modes.ac != 1 { return name + " · " + modes.name }
        return name
    }
    private func cluster(_ label: String, _ frequency: Double?, _ active: Double?) -> some View {
        GridRow {
            Text(label).frame(maxWidth: .infinity, alignment: .leading)
            Text(frequency == nil && active == 0 ? "空闲" : metric(frequency, digits: 0) + " MHz")
                .frame(width: 94, alignment: .trailing)
            Text(metric(active.map { $0 * 100 }, digits: 0) + "%").frame(width: 70, alignment: .trailing)
        }
    }
    private func graph(_ rule: Rule, _ label: String) -> some View {
        let goal = s.flatMap { sample in
            rule == .machine
                ? (c.powerScope == .cpuGPU && model.running
                    ? model.advice?.budget?.target ?? ActivePolicy(c, sample).displayTarget : ActivePolicy(c, sample).displayTarget)
                : (ActivePolicy(c, sample).targets.contains(rule) ? c[rule].amount : nil)
        }
        return VStack(alignment: .leading, spacing: 5) {
            Text(label).font(Style.fine).foregroundStyle(.secondary)
            Text(metric(s?.measurement(rule, c)) + " " + rule.field.unit).font(.title3.monospacedDigit())
            StripChart(
                rows: model.history.rows, value: { $0.measurement(rule, c) }, reference: goal,
                tint: .accentColor
            )
            .frame(height: 32)
            Text("\(c[.window]) 秒均值 " + metric(model.history.mean(rule, c))).font(
                Style.fine.monospacedDigit()
            ).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct StripChart: View {
    let rows: [Sample]
    let value: (Sample) -> Double?
    let reference: Double?
    let tint: Color
    var body: some View {
        Canvas { context, size in
            guard let end = rows.last?.time else { return }
            let readings = rows.compactMap(value)
            let upper = max(1, max(readings.max() ?? 0, reference ?? 0))
            let lower = min(readings.min() ?? 0, reference ?? upper)
            let range = max(upper - lower, 10)
            let bottom = max(0, lower - range * 0.25)
            let top = max(upper + range * 0.16, bottom + 10)
            func y(_ v: Double) -> CGFloat { size.height * (1 - (v - bottom) / (top - bottom)) }
            if let reference {
                var rule = Path()
                rule.move(to: CGPoint(x: 0, y: y(reference)))
                rule.addLine(to: CGPoint(x: size.width, y: y(reference)))
                context.stroke(
                    rule, with: .color(tint.opacity(0.45)), style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
            }
            var series: [CGPoint] = []
            func render(_ points: [CGPoint], showHead: Bool) {
                guard let first = points.first, let last = points.last else { return }
                var line = Path()
                line.move(to: first)
                for p in points.dropFirst() { line.addLine(to: p) }
                var fill = line
                fill.addLine(to: CGPoint(x: last.x, y: size.height))
                fill.addLine(to: CGPoint(x: first.x, y: size.height))
                fill.closeSubpath()
                context.fill(
                    fill,
                    with: .linearGradient(
                        Gradient(colors: [tint.opacity(0.32), tint.opacity(0.01)]),
                        startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                context.stroke(
                    line, with: .color(tint),
                    style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                if showHead {
                    context.fill(
                        Path(ellipseIn: CGRect(x: last.x - 2.6, y: last.y - 2.6, width: 5.2, height: 5.2)),
                        with: .color(tint))
                }
            }
            for row in rows where end - row.time <= 60 {
                guard let v = value(row) else {
                    render(series, showHead: false)
                    series.removeAll(keepingCapacity: true)
                    continue
                }
                let x = (size.width - 4) * (1 - (end - row.time) / 60)
                series.append(CGPoint(x: x, y: y(v)))
            }
            render(series, showHead: true)
        }.accessibilityHidden(true)
    }
}
