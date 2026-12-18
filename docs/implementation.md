# MacPower 0.9.0 的软件结构与诊断

[使用说明](menu-bar.md)列出当前阈值、开关、界面和安全边界。这里按一次请求的生命周期定位代码和日志。研究时的事件语义只在 [Mac16,5 的 26A434 实验](research/README.md) 上核对过。

## 从读数到请求

| 层 | 入口 | 数据与责任 |
| --- | --- | --- |
| 采样 | [PowerSurvey](../Sources/PowerSurvey)、[Sample](../Sources/MenuBar/Sample.swift) | 电源和热状态、温度分组、能量差分、活跃驻留、请求读回。P 均频按两簇活跃驻留加权。无活跃数据时保留缺值。 |
| 配置 | [Settings](../Sources/MenuBar/Settings.swift)、[PreferencesStore](../Sources/MenuBar/PreferencesStore.swift)、[初始值](../Resources/MenuBar/Defaults.json) | 区分编辑草稿、应用中的快照和待复核状态。改配置格式要检验旧版本迁移，迁移后按字段核对。 |
| 会话 | [Monitor](../Sources/MenuBar/Monitor.swift)、[ControlStatus](../Sources/MenuBar/ControlStatus.swift) | 「应用」才切换。旧会话先归还，再用新样本启动。保护与模式无关。读回前不能仅因按钮点击就标黄。 |
| 策略 | [Policy](../Sources/MenuBar/Policy.swift)、[JointLevels](../Sources/MenuBar/JointLevels.swift) | 每轮依据当前供电筛选目标，滚动平均、持续时间、回差、换档间隔和有效变化共同决定下一组上限。 |
| 执行 | [Session](../Sources/MenuBar/Session.swift)、[DomainChannel](../Sources/MenuBar/DomainChannel.swift) | 单独 GPU 用普通用户执行端。接电原厂模式与 CPU 联调通过特权服务。切换时等待归还，失败保留现场。 |

### 为什么有两种调节速度

外层决定用户上限。三个域共用一个连续位置，每张表独立量化。合并相邻档位中点对应的分界，在每个非空区间内取样，再去掉重复组合。GPU 截顶或某个 CPU 簇暂不可参与后还要重新排除重复。CPU 只有首次加入时才用实测值作为降档基准，已加入的簇比较前后请求。

例如 GPU 只用 5 W，预算从 20 W 降到 18 W，CPU 未变。该候选不会约束当前 GPU 负载，同轮继续找。候选只降 GPU 时要求新预算严格低于实测值。升档也有利用门槛。它只能筛掉明显无效的请求。验证应同时给出温度、当前档、实测频率、GPU 功率和时间序列，见 [策略回归](../Tests/MenuBarTests.swift) 与 [界面回放](../Tests/PanelSnapshots.swift)。

内层跟随当前 CLPC 选档，独立于外层的温度回差和换档间隔。只给指定 CPU 簇提交 `min(该簇最新选档, 上限)`。0 表示归还。高性能最大档仍参与跟随。真正的系统限制收紧会让会话退让。

## 调用和权限

[服务注册](../Sources/MenuBar/HelperService.swift)使用包内 [LaunchDaemon 清单](../Resources/MenuBar/local.macpower.limiter.helper.plist)。[Service.m](../Sources/Helper/Service.m) 分两次编译为应用侧桥接和后台服务。双方从各自运行映像获得叶证书，以证书摘要和对端标识约束 XPC。服务还检查控制台用户、协议、操作名、参数和并发状态。签名密钥泄露或可被其他程序随意使用会破坏这一前提。

- `check` 验证连接。已安装版可运行 `/Applications/MacPower.app/Contents/MacOS/MacPower --helper-check`，按需唤起服务，不发调频请求。负对照见 [HelperIdentityTests](../Tests/HelperIdentityTests.m)，需另行签名和已批准的服务，常规离线测试不运行它。
- `domains` 使用封装于 Helper 签名映像内的执行端。应用通过一次性本地连接发送单调时戳、P MHz、E MHz 和 GPU mW。执行端监护与代理的空闲退出计时相互独立。
- `ac` 运行内嵌 [ACMode.sh](../Sources/Helper/ACMode.sh)，核对原值、心跳和接电配置。仅 GPU 路径走 [GPUControl](../Sources/GPUControl)，不经 root 服务。

## 一次跟随会话怎样排查

查看「设置 → 诊断与记录」或 `~/Library/Logs/MacPower/`。先在 `MacPower.log` 找会话开始与设置，结合轮转文件和同轮两份 `follow-*.log` 的时间顺序。跨休眠不要混用应用单调时间、内核 ticks 和日历时间。

1. **没有接管**。先看供电、原厂限制、探头质量、后台服务批准和待复核记录。已知缺样可在接管前待命。进入预检后还要求跟踪可用、全核在线、活动与温度连续达标、选档足够新。没有 `armed` 就不能算作 CPU 受控时间。
2. **升降档与实测不一致**。[FactoryTrace.h](../Sources/DomainControl/FactoryTrace.h) 将 CLPC 的 E、P0、P1 映射到内部 2、0、1。选档事件更新目标，限制事件只参与退让。PMGR 域 1、3、8 分别是 E、P0、P1。先比对 `control` 的 native、cap、fixed 与 PMGR，再看 `plan`、过时跳过和 `ack`。应用日志只有部分轨迹，无法从每秒采样复原瞬时超限。
3. **保护或断连**。[DomainSession.m](../Sources/DomainControl/DomainSession.m) 在变更前记录意图，写前复查，返回后读回。子进程失联由父进程尝试恢复。遇到第三方新值保留现场，先核对 CPU 清零再释放在线保持。检查 `stop`、`clear_ack`、`release_hold`、`restored` 和 `end`，并独立核对当前值。状态码按对应版本的 [Session.swift](../Sources/MenuBar/Session.swift) 解读。
4. **归还未确认**。保留 `Pending.json` 与日志。请求为零、字段未发布、实际频率恢复是三种状态。先按[恢复说明](menu-bar.md)复核。切勿通过删记录或盲写默认值消除告警。
