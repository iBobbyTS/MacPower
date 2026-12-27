import AppKit
import SwiftUI

@MainActor
struct HelpPage: View {
    @ObservedObject var model: Monitor
    let topic: Page
    var body: some View {
        switch topic {
        case .home, .help:
            if let reason = model.status.systemReason ?? model.issue
                ?? (model.running ? nil : model.startProblem)
            {
                answer("当前状态", reason)
                Button("查看诊断与记录") { model.show(.diagnostics) }.buttonStyle(.link)
            }
            answer("应用与恢复", "切换页面或修改参数只编辑草稿。点「应用」后，三域或仅 GPU 自动调节会保留当前档位，按新目标继续调节。两种模式互斥，保护触发时取消控制并核对归还。")
            answer("手动控制", "P 上限同时作用于两簇，各自跟随更低的原厂选档。E 核独立设上限，也跟随更低的原厂选档。GPU 为 5–50 W，步进 1 W。每条滑杆最右为原厂。CPU 调节临时保持全簇在线，约需 8 秒准备。可能增加耗电，跟随有延迟，仍有死机重启风险。")
            answer("自动调整", "按当前供电方式选择目标。任一项持续超标就会尝试降档，全部回落才允许回升。可按偏差跨档降低，余量持续充足后逐档升高。")
            answer("当前生效", "第一行是当前控制状态或已应用的目标。第二行始终显示 P 核、E 核的活跃均频和 GPU 实测功耗。P 核按两簇活跃时间加权。固定请求与 GPU 预算可在诊断中查看。")
            answer("充电器预留", "自动识别标称功率并扣除预留值。例如 65 W 预留 5 W 后目标为 60 W。按最新额定瓦数实时更新。预留始终以整机计算。与其他目标并用时，换算到 CPU + GPU 后取更低值。")
            answer("离电功率", "拔电后优先使用已勾选的离电功率，否则沿用通用目标。充电器预留只在接电且读到额定瓦数时生效。插拔保留原设置。系统切换到低电量时先让系统控制，退出低电量后复核并继续。")
            answer("如何查看温度、风扇和频率？", "点首页的功率或温度。较高均温取 CPU、GPU 两组均温中较高的一组。")
            HStack {
                ForEach(Indicator.allCases, id: \.self) { tone in
                    HStack(spacing: 3) {
                        Image(nsImage: tone.statusImage(""))
                        Text(tone.rawValue).font(Style.fine)
                    }.frame(maxWidth: .infinity)
                }
            }.padding(.vertical, 6).background(Color(white: 0.17), in: RoundedRectangle(cornerRadius: 6))
                .foregroundStyle(.white)
        case .readings:
            answer("图表怎么看？", "曲线显示最近一分钟的读数，虚线是已开启的目标。缺失的读数留空，不计为零。")
            answer("较高均温", "CPU 112 路和 GPU 44 路分别取平均，再取两组较高值。它不能代表整个芯片，局部热点可能更高。")
            answer("功率口径", "整机用 PSTR，和插座功率有差异。CPU + GPU 取两者的实测功率之和。整机读数可能滞后一至两秒，软件对齐后逐次更新预算。")
            answer("ANE 与内存", "显示完整计量周期的平均功率，缺样留空。这两项用于识别负载，软件只调 P 核、E 核和 GPU。")
            answer("活跃频率", "只统计处理器工作时的平均频率。活跃率表示采样期间有活动的时间占比。")
        case .goals:
            answer(
                "降档规则",
                "现在按 \(model.config[.window]) 秒均值判断，持续超标 \(model.config[.attack]) 秒才请求降档。可在设置中更改调节速度。")
            answer("适配器预留", "从适配器标称瓦数扣除预留值。与整机目标一起使用时，以更低者为准。65 W 预设会同时开启 60 W 整机目标和 5 W 预留。")
            answer("如何只设置 GPU？", "手动时把 P、E 拖到最右。自动时在调整方式选择「仅 GPU」。自动 GPU 上限与手动设置分开保存。")
            answer("CPU 超档时间", "仅「原厂整机模式」可用。高于参考频率的时间达到目标占比时，请求整机低电量。")
        case .domains:
            answer("联动会改哪些值？", "滑杆按比例选择最接近的 P 核上限、E 核上限和 GPU 目标。百分比代表档位位置，功率不随它等比例变化。关闭后恢复独立选择。")
            answer("能同时控制三个处理器吗？", "可以。手动时可单独选档或联动。自动时选三域联调，三个域从同一位置分别取最近档。软保护无法得知所有原厂选档。")
            answer("GPU 如何跟随？", "后台服务已批准时，原厂目标更低就沿用原厂值。无法核对目标来源时暂时只观察 GPU，三域模式下 CPU 仍能调节。系统可随时改写预算，瞬时功率可能超过目标。")
            answer("超档占比", "高于参考频率的时间占整个采样窗口的比例，包含空闲时间。P 核取两簇中较高的比例。")
        case .response:
            answer("功率和温度预测", "整机读数延迟用于对齐 PSTR 和 CPU、GPU 的功率读数。功率余量留给调档后的波动。温度预测根据升温速度提前降档。")
            answer("滚动平均", "窗口越长，短时波动的影响越小，调整也越慢。")
            answer("回差与回落", "所有目标都低于各自目标减去回差，并持续足够长的时间，才允许回升一档。满载也可以逐档回升。")
            answer(
                "只变更 GPU 时",
                "降档需让新预算低于 GPU 实测功耗。回升时，实测功耗须达到当前预算的 \(model.config[.gpuRaisePercent])%。三域联调会跳过不满足条件的档位，直到 CPU 也换档或 GPU 调整有效。"
            )
            answer("换档间隔", "CPU 和 GPU 各自限制普通换档速度。保护触发会立即停止并尝试归还。P 核跟随原厂降档不受此间隔限制。")
        case .protection:
            answer("哪些情况会停止并归还？", "热点、电池温度过高，高温下任一风扇转速过低，或接电仍持续放电。只在调节期间执行已勾选的条件。")
            answer("跟随保护", "CPU 均温和热点各有一项设置，后台在线监护使用相同的开关和阈值。保护默认值取自本机原厂压力测试的各项峰值减 3°C，不能代表硬件安全上限。")
            answer("何时重新调节？", "自动调节因超温、缺样或心跳超时归还后，会继续检查。核对归还且保护解除后，若完整均温仍持续超标，自动三域可提前重新预检降温。其他情况等待持续冷却。中途缺样会重新计时。同一执行端已核对归还时可直接恢复预检。重启执行端达到连续重试上限会延长等待，设为 0 关闭恢复。手动停止或设备故障后需重新应用。")
            answer("仅调 GPU 时", "CPU 原厂降频不撤销 GPU 目标。CPU 轻载成组停报时，GPU 可在完整测温、可见 CPU 热点有余量并持续冷却后先恢复。CPU 需另过完整冷却和在线预检。整机热压力、过温和 GPU 自身保护仍会归还。")
            answer("读数不完整怎么办？", "已知的成组缺样可先应用，CPU 待完整测温后自动准备。≈ 仅供参考，取完整分组均温与 GPU 均温中的较高值。已接管 CPU 后失去测温会立即归还。自动三域遇到一两路已知 GPU 无效值时，只有原请求已确认、上次完整读数仍新且温度有余量，才在缺项宽限内保持原档。自动恢复开启时，GPU 缺样可单独归还 GPU，保留测温完整且已核对的 CPU 上限。过热、监护异常或读回冲突仍可全部归还。")
            answer("能避免硬件过热吗？", "无法保证。通风受阻、局部异常、瞬时峰值或进程中断都可能来不及处理。固定请求可能覆盖更低的系统请求。出现归还警告时请检查诊断。")
        case .settings:
            answer("功率目标", "整机目标扣除 CPU 和 GPU 以外的功耗。例如整机目标 50 W，实测整机 46 W、CPU 28 W、GPU 8 W，其他负载约 10 W，CPU + GPU 可用 40 W。选 CPU + GPU 时直接用目标瓦数。")
            answer("调节范围", "充电器预留始终约束整机，离电功率跟随所选口径。短时峰值可能超出目标，外部或不可调负载过大时，即使最低档也可能超标。")
            answer("保存与恢复", "界面修改自动保存。编辑配置文件后点「重新加载」。恢复默认会重置所有选项。")
            answer("调节中的设置", "运行期间可编辑首页，点击「应用」后才生效。高级设置需先停止再修改。退出后需重新应用。低电量待命和启用自动恢复的策略会跨休眠保留，唤醒后重新检查。")
            answer("找不到风扇数据？", "返回主页，点顶部的功率或温度可以查看风扇、频率和电池。")
        case .diagnostics:
            answer("读数不可用", "此版本的硬件读数仅适配 Mac16,5 的 14 核 M4 Max 和 26A434。等待采样恢复后再试。")
            answer("电源模式", "0 表示自动，1 表示低电量，2 表示高性能。")
            answer("AGX 和 PPM", "AGX 是 GPU 全局功率目标，PPM 是原厂预算。两者都无法代表实时耗电。")
            answer("本地日志", "默认保存调节、传感器、双风扇、写入与归还记录。点「打开日志」查看，文件自动轮换。")
            answer("恢复未确认", "先确认没有其他控制程序，再复核当前值。保留现值只清除记录，无法恢复原设置。不要在状态不明时反复启动。")
        }
        Divider()
        Button("完整使用说明与保护范围") {
            if let url = Bundle.main.url(forResource: "menu-bar", withExtension: "md") {
                NSWorkspace.shared.open(url)
            }
        }.buttonStyle(.link)
    }

    private func answer(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionTitle(title)
            Text(text).captionText()
        }
    }
}
