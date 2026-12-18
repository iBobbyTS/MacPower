# 双 P 簇频率上限核查

2026-12-17 · Mac16,5 · M4 Max 10P + 4E · macOS 27.0.1（26A434）

这份核查讨论能与原厂同步合并的硬件上限。20 档都通过离线裁剪检查。0.6.1 及更早的固定请求可能覆盖更低的原厂选择。0.7.0 起改用[用户态动态跟随](follow-and-recovery.md)，仍存在响应延迟与内核崩溃风险。[当前操作和保护边界](../menu-bar.md)另列。

## 双簇独立降频的判定条件

两个 P 簇共用一个上限，但每个簇保留自己的低档。举例选 3096 MHz 时，若原厂分别选 1260 和 4512，预期为 1260 和 3096。原厂再选 1260 和 2868，两个簇都保持原值。E 核、空闲状态和可用核心掩码不变。

后续的 [PMGR DVD 核查](pmgr-dvd.md)另行评估允许 E 核联动、每次连续超过上限不超过 1 秒的条件。这里的独立 P 簇模型仍保留原始约束。

两簇的 [20 个离散频点](../../Sources/ClusterFrequencies.h) 已分别与本机 PMGR 的 PCPU、PCPU1 频表核对。最低 1260 MHz 以下没有更低的活跃档，空闲和停核仍需保留。若要求不超过 3000 MHz，满足条件的最高档为 2868 MHz。离线模型会拒绝表外值。原厂低电量模式在本机[曾将两个 P 簇上限设为 2868 MHz](../../Research/Evidence/factory-mode-limits.csv)，同时改变整机策略。

## 各控制入口的能力与限制

以下判断来自核对本机已安装驱动的静态分支、服务发布信息和设备树，以及此前的原厂运行记录。没有加载 kext 或改写驱动。

| 入口 | 本机核对结果 |
|---|---|
| PMGR | `ApplePMGRUserClient` 的外部方法表只有读取启动进度一项。现有 [CPU 助手](../../Sources/DomainControl/DomainSession.m) 使用独立的属性设置路径。固定请求有效时，PMGR 可以用该档替换原厂更低的选档。 |
| PMGR 的 DVD 限制 | 28 项参数模板中，涉及 DVD 的 7 项依赖 3 个设备树配置。启动分支只有在读取配置成功后才注册运行时属性。未注册的项在写入分支直接跳过。本机缺少这 3 个配置，7 个属性均未发布。即便存在，这组因子也会遍历多个簇，按高低档和时间额度处理。[本机参数核对](../../Research/Evidence/p-ceilings/pmgr.csv) |
| CLPC | 核对 11 个系统策略分支。低电量通过开关选预设值。持续性能模式区分预设状态。设备热模式在查到的封装预算分支中用于选择目标。没有发现直接接受两个 P 簇 MHz 上限的策略。三个把频率换算成每簇限制的配置项均未通过运行时更新条件。723 个属性中 282 个为 CPU 属性，能通过普通更新检查的 CPU 属性为 0。[策略与属性核查](../../Research/Evidence/p-ceilings/clpc.txt) |
| PMP 与投票 | 设备性能域确有 PCPU、PCPU1。另查 PMGR 投票表，四项是 DCS、SOC、DISP_INT、DISP_EXT。PMP 通用调频配置另列 AFR，也没有 PCPU、PCPU1。[本机表项](../../Research/Evidence/p-ceilings/domains.txt) |
| 系统与扩展 | XNU 中 [hw.cpufrequency_max 为只读](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/kern_mib.c)，[CPU_Speed_Limit 表示百分比](https://github.com/apple-oss-distributions/xnu/blob/main/iokit/IOKit/pwr_mgt/IOPM.h)。[IOPerfControl 注册函数](https://github.com/apple-oss-distributions/xnu/blob/main/iokit/Kernel/IOPerfControl.cpp)仅在尚无控制器时接受注册。见[此前的 kext 依赖核查](../../Research/Evidence/dependency-check.csv)。 |

判断限于本机已核对的入口。管理员权限无法给缺少注册的驱动参数补充语义。即使获得某个上限的读取权限，原厂也可以在上限以内继续选低档。事后轮询、按负载解除再固定都无法在同一次决策中完成裁剪。

## 验证结果

- [本轮只读采样](../../Research/Evidence/p-ceilings/observed.csv) 有 24 个窗口，驻留窗口共约 8.78 秒。P0、P1、E 固定请求均读回 0。P0 出现 15 档、P1 出现 20 档、E 出现 7 档。每行保留双风扇转速及原始驻留计数。这是原厂状态的观测。
- [全档回放结果](../../Research/Evidence/p-ceilings/replay.csv) 使用 3 份历史记录，包含 8,610 条 P0、61 条 P1 和 2,376 条 E 选档。每条分别试算 20 个上限，共 220,940 次。各记录只代表当次事件所属的簇，其他簇用空闲值占位。双方同时活跃时的组合另做穷举。事件次数不代表驻留时间或功耗变化。
- 以 3096 MHz 为例，8,671 条 P 核选档中，5,499 条更低，37 条相等，3,135 条会被裁剪。其中 2,543 条原厂选档低于 3096，原厂上限却仍大于或等于 3096。这部分只看上限就会漏掉。所有 E 核记录原样保留。
- [策略测试](../../Tests/CapPolicyTests.c) 逐一检查 20 个上限、20 × 20 种双簇选档和 7 个 E 核频点，并覆盖降档、回升、空闲、撤销、失效和无独立输入等情形。回放假设已有同步的独立上限输入。这一条件在实机上尚未满足。

在工作区根目录执行以下命令可复核。只编译离线代码并读取保存的选档记录，不申请硬件控制权。

```sh
make test replay-ceilings
```
