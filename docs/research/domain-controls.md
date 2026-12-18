# M4 Max 的 E 簇、GPU 和封装控制路径

适用范围为 Mac16,5，M4 Max 10P + 4E、32 核 GPU，macOS 27.0.1（26A434）。本机 SIP 已经关闭。驱动结论来自该构建的内核缓存、设备树、活动服务与实测。其他机型、其他构建以及重新开启 SIP 后的行为都需要独立核对。

早期的固定请求实验与 [后来的动态跟随实验](follow-and-recovery.md) 分开记录。GPU 可核对[完整负载窗口](../../Research/Evidence/gpu-targets.csv)和[包括中断的尝试](../../Research/Evidence/gpu-attempts.csv)。

## 三条路径

|对象|能直接观测|能单独设置什么|仍缺的保证|
|---|---|---|---|
|E 簇|7 档活跃驻留、4 核活跃比例、EACC_CPU 批量能量、历史 CLPC 选档|管理员可独立固定 E 簇的活跃频点并解除|每次提交时只压低 E 簇请求，保留原厂更低档和 P 簇原状|
|GPU|AGX 绝对目标、PPM 最大功率、能量、滤波功率、硬件驻留和控制器状态|普通账户可设置多个功率目标，24、25、26 W 的差异可测|短时超调、原厂同字段更新和进程异常退出时的归还|
|SoC 封装|CLPC 封装能量、部分预算来源、组件分配后的控制结果|原厂低电量模式实测约 18 W，未验证可连续自选的总预算|新输入独立于原厂热预算，原厂仍掌管分配和撤销|

应区分可以读到的状态、写请求的返回值、真实功耗变化、控制优先级和异常恢复。后两项决定能否做成常驻控制器。

## E 簇

本机 CLPC 簇 0 的掩码为 15，对应四个 E 核。PMGR 设备树含 ECPU、PCPU、PCPU1 三个 CPU 性能域。E 簇的 `voltage-states1-sram` 按 kHz 解出 1020、1404、1788、2112、2352、2532、2592 MHz。原厂从高性能切入低电量时，历史记录中 E 的合并上限仍为 2592 MHz，P0 和 P1 从 4512 降至 2868 MHz。全核实测还会受封装控制而进一步降低。

- `#cpu-effic-groups-max-freq-e` 走线程组限制器，按频点转换控制量。它没有通过普通运行时更新条件，作用范围也不满足整簇用户上限。`#cpu-upo-frequency-min-e` 是下限候选。`#cpu-island-max-frequency-0` 交给偏好管理器，不能把编号 0 当成 E 簇证据。
- `#cpu-perf-fixed-cluster-0` 的处理函数把簇号 0 传给 `setFixedFrequency` 和 `requestFixedFrequency`。本机没有发布它，普通更新条件也不通过。PMGR 会依据性能域名称生成固定请求键。首次按名称读取 `ApplePMGRECPUFixedFreq` 没有返回值。经授权用管理员身份请求自动后，该键开始返回 0。后续独立写入与清零均有驱动读回和频点驻留佐证。解除后该键仍可读为 0。初始缺失本身不能当作已确认的自动状态。
- `ApplePMGR::_handleCPUPerfStateRequest` 在有固定请求时选择该固定值。这个分支没有按用户上限与原厂请求逐次取小。监护程序可以在检测到异常后解除请求，无法保证原厂每一次更低选档都优先。E 核短测全程两组 P 核固定请求均为 0。详见[本机分档验证](../../Research/Evidence/e-fixed.csv)。
- `DVFManager::getCurrentEffectiveLimit` 是读取已有合并限制的路径。选档还依赖当时的需求等输入。即使知道上限，也无法从中还原每次需求。原厂 2376 条 E 簇记录在同一 2592 MHz 上限下覆盖所有七档。

对全核浮点负载，E 簇能耗占比决定了单独限制 E 能带来的直接收益上界。只把该簇测得的能耗视为可消除部分已经极其乐观，实际降低频率仍会耗电，负载转移与延长运行时间还会改变整机能耗。轻任务与后台工作不能套用全核浮点结果。

## GPU

参考 [apple-gpu-dvfs 的 AGX 实现](https://github.com/maderix/apple-gpu-dvfs/blob/main/gpu_freq_ctl.m) 与 [m5gpu 的单机实验](https://github.com/beamivalice/m5gpu)。不同机器不能共用默认瓦数和清除值。这里没有运行这两个项目自带的设置或回退逻辑。

**读数。** 使用本机活动服务 `AGXAcceleratorG16X`。常规属性枚举里没有列出 `MaxGPUAbsolutePower` 或 `FilteredGPUPower`，按名称调用 `IORegistryEntryCreateCFProperty` 能直接返回数值。测试前的绝对目标、`GPUMaxPower` 和 `PPMGPUPowerMax` 恰好都是 112899 mW。这是该机当时的读回值，不能理解为 GPU 实际功耗或每台 M4 Max 的默认值。实际值用 `GPU Energy` 的 nJ 增量与 `FilteredGPUPower` 交叉检查。

**频率。** 本机 `pmgr/voltage-states9` 与 `sgx/perf-states` 四张表的频率逐档吻合。OFF 之后的 P1–P15 为 338、618、796、924、952、1056、1062、1182、1182、1312、1242、1380、1326、1470、1578 MHz。有重复和降序段，不能排序去重后再索引。GPU Performance States、GPU Software Performance States、GPU_CLTM 的编号不可互换。本机 `GPUPerfMap` 另报 11 个有效状态，不能据此声称所有表项都能以软件单独请求。表中加权均值也不等于向硬件提交一个精确 MHz 值。

**控制。** 这版 AGX 的属性分派识别 `SetMaxGPUAbsolutePower`，并把 `AbsoluteTarget` 交给 `AGXFirmware::updatePowerInterfaceTarget`。独立短测从普通用户进程仅提交一次较低目标。计数器、滤波功率、频率分布与吞吐同步变化。处理器、风扇、时钟、温控目标都没有被工具写入。GPU 目标作用于整机上的 GPU 工作，CPU 与其他域仍可受共享热环境和原厂分配间接影响。

**与原厂的关系。** `PackageLimiter` 有 1 秒和 100 毫秒两类 GPU 目标。核对各自 getter、采样主循环及 `setGPUTargetsAndLimits` 后可以区分以下路径。

1. 低电量实测里 `PPMGPUPowerMax` 会变化，AGX 绝对目标保持不变。固件控制器驻留显示 `PPMTARGE`。独立 GPU 限功率时大部分稳定窗由 `PWR_ZONE` 主导。交叉测试中，原厂低电量预算可以让 GPU 落在用户 20 W 以下。恢复高性能后，无需再次写入，20 W 约束随即重新起作用并逐步收敛。
2. CLPC 初始化中也有 `AbsoluteTarget`、`SetMaxGPUAbsolutePower` 和限制原因。传统分支会组装这些属性，统一预算分支则可通过 AGX 的平台函数进入同一绝对目标更新分支。另一路 PPM 控制目标交给 `setPPMControllerTarget`。这解释了两个目标既可同时观察到，又不能认定外部写入者拥有独立槽位。具体哪些触发条件会在运行中重写同一字段，尚未穷尽。
3. 没有发现可附带调用者身份、自动过期、仅撤回本人请求的 AGX 外部操作。读回再写之间也没有原子比较交换保证。当前工具会尊重已观察到的外部改值，但无法识别其他写入者恰好写了同一个值。不能用循环抢写保持目标。
4. `GPU_CLTM` 非 NO_CLTM 在本次样本中与 `PWR_ZONE` 是否有驻留逐窗一致，计数不要求逐 tick 相等。自定义目标也会触发它。原厂低电量的 `PPMTARGE` 则可以在 NO_CLTM 下出现。系统热状态始终为 nominal，未观察到能确认原厂过热保护的独立证据。它们均不足以单独判断是否过热。

## SoC 整体预算

**原厂路径。** `handleSetLowPowerMode` 选择机型预置的目标。`samplePowerAndThermals` 把有效目标交给 `PackageLimiter::run`，其中可追到动态分配、1 秒和 100 毫秒更新、功率过滤及 `PowerSplitter::split`。本机构建中设备树 `pkg-lpm-power-target` 为 301989888，属性转换使用 24 位小数，换算为 18 W。两类独立负载测得的封装均值与此一致。CPU、GPU 的分配值会变化，不适合把静态分配系数当成恒定比例。

**另一预置。** `pkg-lpgm-power-target` 为 335544320，处理函数的缩放常数为 2⁻²⁴，结果为 20 W。采样分支会同时检查低功耗状态、时间条件、游戏状态及目标值。游戏状态与 `handleSetGameMode` 更新的字段对应。这是静态线索，没有做游戏实测。它不能证明存在通用的 20 W 开关，也不能充当两个可自选的中间档。[Apple 对游戏模式的说明](https://support.apple.com/en-us/105118) 和 [游戏能效接口](https://developer.apple.com/videos/play/meet-with-apple/240/) 只作为产品背景。

**同名陷阱。** `clpc::soc::DVFManager::setInternalPowerLimit` 参与片上互连调频，PMP 的 SOC 域使用 VMIN、VNOM、VMAX、VOVD。两者缺少全封装瓦数的输入语义。这个构建的两个 `PowerPreSplitBudget` 设置函数直接返回 0，没有更新预算。上层处理分支将该结果映射为不支持。`~pkg-avg-max-power` 和 `~pkg-lowpeak-max-power` 采用 16 位小数，原始值 22478848 解码为 343，不能用作本机当前可写预算。其他芯片的 [Denryoku 方案](https://github.com/ZachLiu519/denryoku/blob/main/Sources/DenryokuKit/PowerController.swift) 所用旧目标在这版 T6041 上未找到。

**属性范围。** 本机构建 723 个 CLPC 属性中，42 个标记为发布。普通更新前置条件仅有 5 个诊断类属性通过。在 282 个 CPU、11 个 GPU、71 个 pkg、11 个 soc 和 10 个 fabric 属性中，没有一个通过。该核查覆盖指定属性表和普通更新分支，不能据此排除所有内部函数或未来系统实现。

## CPMS 与自编 kext

使用本机内核缓存及 `kmutil libraries`、`kmutil print-diagnostics`。八个 arm64e 样本只有符号引用和一个公共时钟对照，启动入口返回失败，不安装、不加载、不调用功耗函数。

- 公共时钟和 `ApplePPMCPMS` 的状态查询、预算申请、详细热预算三项依赖通过。四项直接依赖 `AppleT6041CLPC` 的样本因无法匹配兼容版本失败。全部样本均有所有者及签名诊断。工具的退出码不能替代逐项诊断。[Apple 的 kext 依赖检查说明](https://developer.apple.com/library/archive/documentation/DeviceDrivers/Conceptual/IOKitFundamentals/Families/Families.html)。
- `requestPowerBudget` 更新既有客户端的请求，再计算获批预算。它不能自动创建一个额外的封装上限。`setDetailedThermalBudgets` 则进入带原因的热预算处理器。客户端注册有预定义映射，按名称核对到 `package` 的编号为 2。重新注册同一实体的逻辑包含重置，不能将它当作无影响的追加。
- 详细热预算按客户端与明细标识匹配。相同明细更新原记录。每客户端这张表最多保存 8 条。已核对的两条汇总路径都识别同一张有 26 项的表，映射到 22 个时间尺度和原因组合。部分聚合确实取较小值，但仅限被识别的原因。把新名称写入记录并不能凭空增加一票。默认零明细只对应一个 1 秒慢热预算。使用该默认项会与原厂共享状态。
- 这使 **只读 CPMS 状态采集** 成为值得继续验证的 kext 用途。还需要匹配构建的 ABI、签名、实际加载和设备状态检验。暂未发现可代表第三方独立所有者、自动失效的封装预算输入。此次没有用 kext 覆盖已有原因或改变系统安全设置。

### 旧快照读法的修正

核对 [CPMSEntitledDirect 公开源码](https://gist.github.com/andrew-kramer-inno/f7e8449b521b7435e91c92ae6b3ae6d8/6f6734d388cbf7578f61c654a2cc30f8264118a2) 与本机 `ApplePPMUserClient`、`ApplePPMCPMS`、`ApplePPMPolicyCPMS` 的查询路径、`ClientEntity` 的热预算更新和 `copyDetailedThermalBudgetsResolved` 后，发现前次工具照用的数量与条目起点属于相邻两组。按这版结构，应分开配对。

|组别|记录开始|计数位置|每条长度|
|---|---:|---:|---:|
|热预算输入|312|440|16|
|解析后的热预算|448|576|16|

旧版把 440 处计数与 448 起点一起使用。两组数量相等时可能看似正常，不同则可能漏读或把旧数据当作有效记录。不能凭这一点断言作者使用的其他系统版本也有同样问题。

新解析器只接受已有的 1600 字节文件，按照两组自己的数量解析，保留 raw 值，不推断实际瓦数。该长度沿用实验格式，未证实为所有构建的 ABI。旧测试中普通用户和管理员都在打开服务时收到 `0xe00002c7`，没有取得快照。此次通过了合成数据校验，仍缺本机真实快照核验。没有借用其他进程的权限，也没有绕过服务的访问限制。
