import AppKit
import SwiftUI

enum Page: String {
    case home = "MacPower"
    case readings = "实时数据"
    case goals = "自动调整设置"
    case settings = "设置"
    case domains = "档位联动"
    case response = "调节速度"
    case protection = "保护条件"
    case diagnostics = "诊断与记录"
    case help = "帮助"

    var height: CGFloat {
        switch self {
        case .home: 418
        case .goals: 310
        case .settings: 460
        case .domains: 278
        case .response: 594
        case .help: 412
        case .readings: 656
        case .protection: 650
        case .diagnostics: 522
        }
    }
}

enum Style {
    static let fine = Font.system(size: 12)
    static let body = Font.system(size: 13)
    static let number = Font.system(size: 13, weight: .regular).monospacedDigit()
    static let heading = Font.system(size: 13, weight: .semibold)
}

extension View {
    func captionText() -> some View {
        font(Style.fine).foregroundStyle(.secondary).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
    func menuHover(_ hover: Bool) -> some View {
        background(.primary.opacity(hover ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
    }
}

struct IconAction: View {
    let symbol: String
    let hint: String
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .regular))
                .foregroundStyle(hover ? .primary : .secondary)
                .frame(width: 28, height: 28).menuHover(hover)
        }.buttonStyle(.plain).onHover { hover = $0 }.help(hint).accessibilityLabel(hint)
    }
}

struct MenuRow: View {
    let title: String
    var value: String = ""
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                Spacer(minLength: 0)
                if !value.isEmpty {
                    Text(value).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                }
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }.padding(.horizontal, 7).frame(minHeight: 32).menuHover(hover)
        }.buttonStyle(.plain).onHover { hover = $0 }.padding(.horizontal, -7)
    }
}

struct InfoRow: View {
    let label: String
    let value: String
    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 4)
            Text(value).font(Style.number).multilineTextAlignment(.trailing).fixedSize(
                horizontal: false, vertical: true)
        }
    }
}

struct SectionTitle: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(Style.heading).frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
struct Panel: View {
    @ObservedObject var model: Monitor
    let maximumHeight: CGFloat
    var resize: (CGSize) -> Void = { _ in }
    // 换行时保留完整的条件与单位，便于在窄弹窗中核对。
    private var summaryLines: [String] {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        let parts = model.effectiveText.components(separatedBy: ", ")
        var lines: [String] = []
        var line = ""
        for (index, part) in parts.enumerated() {
            let suffix = index + 1 < parts.count ? "," : ""
            let candidate = line.isEmpty ? part : line + ", " + part
            if !line.isEmpty && ((candidate + suffix) as NSString).size(withAttributes: [.font: font]).width > 238 {
                lines.append(line + ",")
                line = part
            } else {
                line = candidate
            }
        }
        return lines + [line]
    }

    var size: CGSize {
        var extra: CGFloat = model.running && model.page != .home ? 52 : 0
        if model.page == .goals && model.config.automaticActuator == .system { extra += 104 }
        if model.page == .home {
            extra += CGFloat(summaryLines.count - 1) * 18
            if model.config.mode == .automatic { extra += 36 }
            if model.config.mode == .automatic && model.hasFeedback { extra += 26 }
        }
        return CGSize(width: 344, height: min(maximumHeight, model.page.height + extra))
    }
    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 12).frame(height: 46)
            ScrollView {
                VStack(
                    alignment: .leading,
                    spacing: model.page == .readings || model.page == .protection ? 9 : 12
                ) {
                    switch model.page {
                    case .home: Overview(model: model)
                    case .readings: Readings(model: model)
                    case .settings: SettingsPage(model: model)
                    case .domains: DomainPage(model: model).disabled(model.locked)
                    case .goals: GoalsPage(model: model).disabled(model.locked)
                    case .response: ResponsePage(model: model).disabled(model.locked)
                    case .protection: ProtectionPage(model: model).disabled(model.locked)
                    case .diagnostics: DiagnosticsPage(model: model)
                    case .help: HelpPage(model: model, topic: model.path.dropLast().last ?? .home)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.top, 5).padding(.bottom, 8)
            }.scrollBounceBehavior(.basedOnSize).id(model.page)
            if model.running || model.page == .home {
                Divider().padding(.horizontal, 18)
                footer.padding(.horizontal, 18).padding(.vertical, 12)
            }
        }.frame(width: size.width, height: size.height, alignment: .top)
            .background(.regularMaterial).font(Style.body)
            .onChange(of: size) { _, value in resize(value) }
    }

    private var header: some View {
        HStack(spacing: 2) {
            if model.page == .home {
                Text("MacPower").font(.system(size: 14, weight: .semibold)).padding(.leading, 6)
                Text(state).font(Style.fine).padding(.leading, 6)
                    .foregroundStyle(model.status.indicator == .yielded ? Color.red : Color.secondary)
            } else {
                IconAction(symbol: "chevron.left", hint: "返回") { model.back() }
                    .keyboardShortcut(.cancelAction)
                Text(model.page.rawValue).font(
                    .system(size: 14, weight: .semibold))
            }
            Spacer()
            if model.page != .help {
                IconAction(symbol: "questionmark.circle", hint: "帮助") { model.show(.help) }
            }
            if model.page == .home {
                IconAction(symbol: "gearshape", hint: "设置") { model.show(.settings) }
            }
        }
    }

    private var state: String {
        if model.replacing { return "正在切换…" }
        if model.stopping { return "正在恢复…" }
        if model.recovery != nil || model.status.indicator == .yielded { return "系统接管" }
        if model.running && model.status.waitingCPU { return "CPU 预检中" }
        if model.running { return model.liveConfig.mode.title }
        switch model.status.indicator {
        case .idle: return "仅监测"
        case .applied: return "调节中"
        case .yielded: return "系统接管"
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.page == .home {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text("当前生效：").foregroundStyle(.secondary).fixedSize()
                    Text(summaryLines.joined(separator: "\n")).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text("实测：").foregroundStyle(.secondary).fixedSize()
                    Text(model.measuredText).font(Style.number).lineLimit(1).minimumScaleFactor(0.87)
                }.padding(.top, -6)
                    .accessibilityElement(children: .combine)
                    .help("最近一次采样的 P 核与 E 核活跃均频、GPU 实际功耗")
            }
            HStack(spacing: 10) {
                if model.running {
                    Button {
                        model.stop()
                    } label: {
                        Text(model.recovery?.powerStandby == true ? "取消待命" :
                             model.recovery != nil ? "取消自动恢复" :
                             model.replacing ? "取消切换" : model.stopping ? "正在核对…" : "恢复系统控制")
                            .frame(maxWidth: .infinity)
                    }.disabled(model.stopping && !model.replacing)
                }
                if model.page == .home {
                    Button {
                        // 停止后「应用」会占满整行，避免双击停止时又启动控制。
                        if let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseUp].contains(event.type),
                            event.clickCount > 1
                        {
                            return
                        }
                        NSApp.keyWindow?.makeFirstResponder(nil)
                        model.applyDraft()
                    } label: {
                        Text("应用").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                        .disabled(!model.canApply)
                        .help(model.config.returnsToSystem ? "交还系统控制" : model.config.controlSummary)
                }
            }.controlSize(.large)
        }
    }
}
