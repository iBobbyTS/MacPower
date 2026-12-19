import SwiftUI

struct ValueEditor: View {
    @Binding var value: Int
    let field: Field
    @State private var input: String
    let validity: ((Bool) -> Void)?
    init(value: Binding<Int>, field: Field, validity: ((Bool) -> Void)? = nil) {
        self.validity = validity
        _value = value
        self.field = field
        _input = State(initialValue: String(value.wrappedValue))
    }
    @FocusState private var editing: Bool
    var body: some View {
        HStack(spacing: 4) {
            TextField("", text: $input)
                .textFieldStyle(.plain).multilineTextAlignment(.trailing).font(Style.number)
                .focused($editing).frame(width: 40).padding(.horizontal, 4).padding(.vertical, 3)
                .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
                .onChange(of: value) { _, new in
                    if Int(input) != new { input = String(new) }
                }
                .onChange(of: input) { _, text in
                    guard editing, let validity else { return }
                    guard let n = Int(text), field.range.contains(n) else {
                        validity(false)
                        return
                    }
                    validity(true)
                    value = n
                }
                .onDisappear { if editing { commit() } }
                .overlay {
                    if editing && !field.range.contains(Int(input) ?? Int.min) {
                        RoundedRectangle(cornerRadius: 5).stroke(.red).allowsHitTesting(false)
                    }
                }
                .onSubmit {
                    commit()
                    editing = false
                }
                .onChange(of: editing) { _, focused in if !focused { commit() } }
                .help("输入范围 \(field.range.lowerBound)–\(field.range.upperBound)")
                .accessibilityLabel(field.name)
            Text(field.unit).font(Style.fine).foregroundStyle(.secondary).frame(
                width: 29, alignment: .leading)
            Stepper(field.name, value: $value, in: field.range).labelsHidden().controlSize(.small)
        }.fixedSize()
    }
    private func commit() {
        validity?(true)
        if let n = Int(input), field.range.contains(n) { value = n }
        input = String(value)
    }
}

private struct TemperatureEditor: View {
    @Binding var limit: Limit
    let field: Field

    var body: some View {
        let binding = Binding(
            get: { limit.amount },
            set: { value in
                guard value >= Double(field.range.lowerBound), value <= Double(field.range.upperBound) else { return }
                limit.amount = (value * 1e6).rounded() / 1e6
            })
        HStack(spacing: 4) {
            TextField(field.name, value: binding, format: .number.precision(.fractionLength(0...3)))
                .textFieldStyle(.plain).multilineTextAlignment(.trailing).font(Style.number)
                .frame(width: 60).padding(.horizontal, 4).padding(.vertical, 3)
                .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
                .help("当前保护值 \(limit.amount) °C，允许 \(field.range.lowerBound)–\(field.range.upperBound) °C")
            Text("°C").font(Style.fine).foregroundStyle(.secondary).frame(width: 29, alignment: .leading)
            Stepper(field.name, value: binding,
                    in: Double(field.range.lowerBound)...Double(field.range.upperBound), step: 1)
                .labelsHidden().controlSize(.small)
        }.fixedSize()
    }
}

@MainActor
struct Rules: View {
    @ObservedObject var model: Monitor
    let keys: [Rule]
    var body: some View {
        ForEach(keys, id: \.self) { rule in
            let limit = model.config[rule]
            let toggle = Binding(
                get: { model.config[rule].enabled }, set: { model.config[rule].enabled = $0 })
            let number = Binding(
                get: { model.config[rule].value }, set: { model.config[rule].value = $0 })
            let label = model.config.label(rule)
            let field = Field(label, rule.field.unit, rule.field.range)
            HStack(spacing: 8) {
                Toggle(isOn: toggle) {
                    Text(rule == .adapterMargin ? "自动识别充电器并预留" : label)
                }.toggleStyle(.checkbox)
                Spacer(minLength: 3)
                if rule.precise {
                    TemperatureEditor(
                        limit: Binding(get: { model.config[rule] }, set: { model.config[rule] = $0 }),
                        field: field
                    ).disabled(!limit.enabled)
                } else {
                    ValueEditor(
                    value: number, field: field,
                    validity: model.page == .home
                        ? { valid in
                            if !valid {
                                model.invalidTarget = rule
                            } else if model.invalidTarget == rule {
                                model.invalidTarget = nil
                            }
                        } : nil
                    ).disabled(!limit.enabled)
                }
            }.disabled(rule == .batteryMachine && !model.canEditBatteryTarget)
        }
    }
}

@MainActor
struct Timing: View {
    @ObservedObject var model: Monitor
    let keys: [Tuning]
    var body: some View {
        ForEach(keys, id: \.self) { t in
            HStack {
                Text(t.field.name)
                Spacer()
                ValueEditor(
                    value: Binding(get: { model.config[t] }, set: { model.config[t] = $0 }), field: t.field)
            }
        }
    }
}

struct LevelSlider<Option: Equatable>: View {
    let name: String
    let choices: [Option]
    @Binding var selection: Option
    let describe: (Option) -> String

    var body: some View {
        let index = Binding<Double>(
            get: { Double(choices.firstIndex(of: selection) ?? 0) },
            set: { selection = choices[min(choices.count - 1, max(0, Int($0.rounded())))] })
        HStack(spacing: 9) {
            HStack(spacing: 4) {
                Text(name)
            }.frame(width: 56, alignment: .leading)
            Slider(value: index, in: 0...Double(choices.count - 1), step: 1)
                .controlSize(.small)
                .accessibilityLabel(name + (name == "GPU" ? "功率目标" : "频率"))
                .accessibilityValue(describe(selection))
                .help(name == "GPU" ? "5–50 W，每档 1 W，最右为原厂" : name.contains("参考") ? "仅作整机超档判断" : name == "P 上限" ? "两簇分别跟随更低的原厂选档" : "四个 E 核共享上限，跟随更低的原厂选档")
            Text(describe(selection)).font(Style.number).frame(width: 74, alignment: .trailing)
        }.frame(height: 30)
    }
}

@MainActor
struct ManualControls: View {
    @ObservedObject var model: Monitor
    private func choice<T>(_ current: KeyPath<Settings, T>, _ field: WritableKeyPath<Settings, T>) -> Binding<T> {
        Binding(
            get: { model.config[keyPath: current] },
            set: { value in
                var c = model.config
                c.unlinkForEditing()
                c[keyPath: field] = value
                model.config = c
            })
    }
    var body: some View {
        VStack(spacing: 5) {
            LevelSlider(name: "P 上限", choices: Steps.manualP, selection: choice(\.p, \.pMHz)) {
                $0 == 0 ? "原厂" : "\(String($0)) MHz"
            }
            LevelSlider(name: "E 上限", choices: Steps.manualE, selection: choice(\.e, \.eMHz)) {
                $0 == 0 ? "原厂" : "\(String($0)) MHz"
            }
            LevelSlider(name: "GPU", choices: GPUCap.allCases, selection: choice(\.manualGPU, \.gpu)) { $0.name }
        }
    }
}

@MainActor
struct AutomaticControls: View {
    @ObservedObject var model: Monitor
    var body: some View {
        VStack(spacing: 13) {
            Rules(model: model, keys: [.temperature, .machine, .adapterMargin, .batteryMachine])
        }.frame(height: 136)
    }
}

@MainActor
struct GoalsPage: View {
    @ObservedObject var model: Monitor
    var body: some View {
        HStack {
            Text("调整方式")
            Spacer()
            Picker("调整方式", selection: $model.config.automaticActuator) {
                ForEach(Actuator.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden().pickerStyle(.menu)
        }
        if model.config.automaticActuator != .system {
            LevelSlider(name: "GPU", choices: GPUCap.allCases, selection: $model.config.automaticGPU) { $0.name }
            Text(
                model.config.automaticActuator == .domains
                    ? "超标时沿联合档位表降低，持续回落后逐档升高。GPU 滑杆设置功率上限。"
                    : "仅调整 GPU。最右为从原厂功率开始。"
            ).captionText()
        } else {
            Rules(model: model, keys: [.pAbove, .eAbove])
            LevelSlider(name: "P 参考", choices: Steps.p, selection: $model.config.referenceP) { "\(String($0)) MHz" }
            LevelSlider(name: "E 参考", choices: Steps.e, selection: $model.config.referenceE) { "\(String($0)) MHz" }
        }
        Divider()
        Button("使用 65 W 充电器预设") {
            model.config.powerScope = .machine
            model.config[.machine] = Limit(enabled: true, value: 60)
            model.config[.adapterMargin] = Limit(enabled: true, value: 5)
        }.help("启用整机 60 W 和充电器预留 5 W")
    }
}

@MainActor
struct DomainPage: View {
    @ObservedObject var model: Monitor
    private var c: Settings { model.config }
    var body: some View {
        Toggle("联动选择手动档位", isOn: $model.config.link).toggleStyle(.switch).controlSize(.small)
        HStack {
            Slider(
                value: Binding(get: { Double(c.level) }, set: { model.config.level = Int($0.rounded()) }),
                in: 0...100
            ).accessibilityLabel("联动百分比").disabled(!c.link)
            Text("\(c.level)%").font(Style.number).frame(width: 42, alignment: .trailing)
        }
        InfoRow("P 核 / E 核", "\(DomainRequest.frequency(c.p)) / \(DomainRequest.frequency(c.e))")
        InfoRow("GPU 上限", c.manualGPU.name)
        Text("单独拖动任一滑杆会解除联动，并保留另外两项的当前档位。").captionText()
    }
}

@MainActor
struct ResponsePage: View {
    @ObservedObject var model: Monitor
    var body: some View {
        SectionTitle("判断时间")
        Timing(model: model, keys: [.window, .attack, .release])
        Divider()
        SectionTitle("允许回升的条件")
        Timing(model: model, keys: [.tempGap, .wattGap, .activityGap, .gpuRaisePercent])
        Divider()
        Timing(model: model, keys: [.cpuDwell, .gpuDwell, .systemDwell])
        Divider()
        SectionTitle("功率与温度预测")
        Timing(model: model, keys: [.meterLagMS, .powerMargin, .leadMS])
    }
}

@MainActor
struct ProtectionPage: View {
    @ObservedObject var model: Monitor
    var body: some View {
        SectionTitle("触发即停止并归还")
        Rules(model: model, keys: Protection.temperatures + [.battery, .fanHot])
        Timing(model: model, keys: [.fanMin]).disabled(!model.config[.fanHot].enabled)
        Rules(model: model, keys: [.drain])
        Timing(model: model, keys: [.drainDelay]).disabled(!model.config[.drain].enabled)
        Divider()
        SectionTitle("状态与失联保护")
        Toggle("合盖或开盖状态未知", isOn: $model.config.lidGuard).toggleStyle(.checkbox)
        Rules(model: model, keys: [.batterySpread])
        Timing(model: model, keys: [.maxGap, .missingGrace, .heartbeat])
        Divider()
        SectionTitle("自动调整恢复")
        Timing(model: model, keys: [.retryLimit])
        Timing(model: model, keys: [.handbackGap, .recoveryDelay]).disabled(model.config[.retryLimit] == 0)
        Divider()
        Rules(model: model, keys: [.partialCPU])
        if model.config[.partialCPU].enabled {
            Text("部分温度缺失时仍允许降档，可能漏掉热点。").captionText()
        }
    }
}
