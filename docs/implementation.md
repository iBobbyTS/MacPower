# MacPower 的软件结构与诊断

[使用说明](menu-bar.md)列出当前阈值、开关、界面和安全边界。这里按一次请求的生命周期定位代码和日志。研究时的事件语义只在 [Mac16,5 的 26A434 实验](research/README.md) 上核对过。

## 从读数到请求

| 层 | 入口 | 数据与责任 |
| --- | --- | --- |
| 采样 | [PowerSurvey](../Sources/PowerSurvey)、[Sample](../Sources/MenuBar/Sample.swift) | 电源和热状态、温度分组、能量差分、活跃驻留、请求读回。P 均频按两簇活跃驻留加权。无活跃数据时保留缺值。 |
| 配置 | [Settings](../Sources/MenuBar/Settings.swift)、[PreferencesStore](../Sources/MenuBar/PreferencesStore.swift)、[初始值](../Resources/MenuBar/Defaults.json) | 区分编辑草稿、应用中的快照和待复核状态。改配置格式要检验旧版本迁移，迁移后按字段核对。 |
| 会话 | [Monitor](../Sources/MenuBar/Monitor.swift)、[ControlStatus](../Sources/MenuBar/ControlStatus.swift) | 「应用」才切换。旧会话先归还，再用新样本启动。保护与模式无关。读回前不能仅因按钮点击就标黄。 |
| 策略 | [Policy](../Sources/MenuBar/Policy.swift)、[JointLevels](../Sources/MenuBar/JointLevels.swift) | 每轮依据当前供电筛选目标，滚动平均、持续时间、回差、换档间隔和有效变化共同决定下一组上限。 |
| 执行 | [Session](../Sources/MenuBar/Session.swift)、[DomainChannel](../Sources/MenuBar/DomainChannel.swift) | 单独 GPU 用普通用户执行端。接电原厂模式与 CPU 联调通过特权服务。切换时等待归还，失败保留现场。 |

### 谁决定生效和归还

| 责任 | 唯一的应用层入口 |
|---|---|
| 从已应用的设置与当前电源选择有效目标、待命原因及瓦数 | [ActivePolicy](../Sources/MenuBar/PowerBudget.swift) |
| 校验硬件条件、系统限制、启用的门禁和测温余量 | [Protection](../Sources/MenuBar/Protection.swift) |
| 维护滚动数据、缺项宽限和持续时间，选择 P、E 及 GPU 档位 | [Governor](../Sources/MenuBar/Policy.swift) 与 [Regulation](../Sources/MenuBar/Regulator.swift) |
| 真正结束会话、核对归还、管理重试次数及取消 | [Monitor](../Sources/MenuBar/Monitor.swift) 与 [AutomaticRecovery](../Sources/MenuBar/AutomaticRecovery.swift) |
| 显示已确认的持有状态与实际退出原因 | [ControlStatus](../Sources/MenuBar/ControlStatus.swift) |

额定瓦数、接电与电池变化不属于退出原因。离电目标是否开启只影响策略选择。执行端收到跨电源可用的参数，两个不同采样点恰好分处插拔前后也可通过。原厂整机方式在离电时只归还自己修改的接电模式。

底层仍独立监护原厂限制、客户端心跳、硬件归属、全簇在线、最新选档和完整 CPU 测温。CPU 温度门槛由应用下发同一份已启用值。读写前后二次核对用来处理状态变化，不能由菜单上更早的检查替代。

### 一个功率模型，两种用户目标

[PowerBudget.swift](../Sources/MenuBar/PowerBudget.swift) 在供电与勾选条件筛选后统一预算。仅启用 CPU + GPU 功率目标时，功率反馈只读两路能量差，不要求封装读数或整机读数。充电器预留始终是整机约束。转换时比较对齐的整机和两路处理器功率，其他负载估算与预算均以 0 W 为下限。全部约束取可用预算中的最小值。换电源、覆盖率异常和采样中断会使旧窗口失效。

```
实测合计 = CPU 实测 + GPU 实测
其他开销 = max(0, 对齐的整机读数 − 同期实测合计)
可用预算 = max(0, 整机目标 − 其他开销)
确认超额 = max(0, min(最新实测合计, 滚动实测合计) − 可用预算)
回升余量 = 可用预算 − max(最新实测合计, 滚动实测合计)
```

整机读数来自 PSTR，有时会滞后约两帧。直接用同一行相减，停止负载时会虚构外部需求。估算对每个 PSTR 快照匹配能量区间，再取最近 3 秒按时长加权的中位数。窗口边缘的旧样本只按重合时长计算权重，减少计时抖动的影响。将两种模式的预算转成相同瓦数，保持温度、频率和负载历史相同，稳态请求应相同。相关测试还单独改变封装功率，验证它不会改变控制决策。

[Regulator.swift](../Sources/MenuBar/Regulator.swift) 用共同预算、两路功率、当前频率、独立的温度信号和 [P 核实测](../Research/Evidence/p-sweep.csv) 估计降档跨度。超额占实测功率的比例越大，单次预计削减幅度越保守。首次预算突降也会降低响应增益。这样可以缓解存储器和供电损耗随负载下降造成的过调。预算本身逐次重算。已确认控制且启用超标持续时间时，若相邻两次都超标，按当前超额与两次平均超额中的较小值计算本次降幅，不推迟超标判定。温度需要的最小降幅仍独立生效。纯功率调节等硬件读回后的完整窗口。整机差额使用较早的能量区间，连续下调时再计入配置的电表延迟减去半个采样间隔，最低为零。温度降档与硬保护不受这段等待影响。长预检结束后只使用新窗口。读回已核对的档位后，新窗口与超标计时可以同步积累，最新能量区间不超预算或读回不匹配就不再延续这段计时，不能提前下发新的请求。升档前用同一张 P 核曲线和 GPU 的实际功率占比估算下一组合的成本。只变 E 核时按活跃核数近似分摊 CPU 功耗。预计增量加功率余量大于剩余预算时保持当前档位，下一次继续评估。预估不能替代新读数。

ANE 与 DRAM 的毫焦增量按更新批次发布。只在两次有效更新间积分，停报或过期时不给出瓦数。额外负载的影响已体现在整机差额里，无需重复扣减。增长信号可延后升档，内存密集型输入也用于修正预估降幅。只有 P、E 和 GPU 出现在下发帧里。

### 为什么有两种调节速度

外层决定用户上限。三个域共用一个连续位置，每张表独立量化。合并相邻档位中点对应的分界，在每个非空区间内取样，再去掉重复组合。GPU 截顶或某个 CPU 簇暂不可参与后还要重新排除重复。CPU 只有首次加入时才用实测值作为降档基准，已加入的簇比较前后请求。

例如 GPU 只用 5 W，预算从 20 W 降到 18 W，CPU 未变。该候选不会约束当前 GPU 负载，同轮继续找。候选只降 GPU 时要求新预算严格低于实测值。升档也有利用门槛。它只能筛掉明显无效的请求。验证应同时给出温度、当前档、实测频率、GPU 功率和时间序列，见 [策略回归](../Tests/MenuBarTests.swift) 与 [界面回放](../Tests/PanelSnapshots.swift)。

内层跟随当前 CLPC 选档，独立于外层的温度回差和换档间隔。只给指定 CPU 簇提交 `min(该簇最新选档, 上限)`。0 表示归还。高性能最大档仍参与跟随。真正的系统限制收紧会让会话退让。

### 退让与重新进入

[AutomaticRecovery.swift](../Sources/MenuBar/AutomaticRecovery.swift) 只在核对归还后累计冷却时间。持续负载时，macOS 不一定重新发布三簇上线事件。完全关闭跟踪再重建可能让 CPU 长时间留在待命。因此启用自动重试的三域会话在本地触发保护时可以保留原来的被动事件订阅。

1. [DomainSession.m](../Sources/DomainControl/DomainSession.m) 收到暂停请求，或独立发现 CPU 温度越界（46）、已知成组缺测（47）时，先撤销请求并释放在线保持。确认硬件恢复为原厂才发送回执。其余故障沿用终止与独立监护。系统热限制和外部冲突不会进入重试。
2. [ControlSocket.h](../Sources/DomainControl/ControlSocket.h) 将 GPU 字段为零的帧保留给暂停或确认恢复。它永远不会传给硬件。回执包含归还时刻与原因，使用当前私有连接和单调时钟。被动等待中收到的普通帧全部丢弃，不能延期执行。客户端失联、超时或取消都会关闭连接。如果用户在执行端归还过程中取消，连接可能在归还回执发出前关闭。只有硬件原值核对已经成功，才能按正常的对端关闭结束。未送达的回执记录在 `receipt_unsent`，不允许凭它恢复控制。
3. 应用复核原值、冷却与重试次数后，只能确认本次回执。确认帧没有目标档位。调节器重建，后续新样本才能形成目标。CPU 重走在线保持、完整性检查和新选档预检。持续跟踪只保留真实在线事件的连续性，不能替代这些检查。整个会话终止时仍由独立父进程二次核验原值，随后才清除会话记录。

温度或测量覆盖率触发归还后，恢复观察要求 CPU 和 GPU 温度都已刷新，连续满足独立的回差和观察时长，并且硬件原值复核通过。正常插拔电源和额定瓦数变化不会终止观察。重新接管时按当时的供电选择目标。低电量模式单独待命，解除并通过启动复核后继续，不消耗温控重试次数。控制器重建时清空旧的请求、升降计时和历史。重试次数不随重新进入重置。用户重新点「应用」可开始新的会话。单路 GPU 温度停报时保留独立有效的功率历史，未就绪的温度窗口不用于升档。若 GPU 已确认而 CPU 仍处于在线预检，只有 CPU 固定请求均为原厂状态时才视为等待。执行端在自动模式下独立检查 GPU 全部 44 路温度再允许首次接管 CPU。检测到指定无效码时，采集器同时提供真实可见峰值和均温保守上界。上界只用于核对短时维持条件。无法确认上界且需要相关保护时立即退让。短暂的 GPU 无效码只允许在经过核对且有余量时暂缓调档，详见[测温质量](engineering-notes/temperature-quality.md)。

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
