# 功耗基线、封装入口与热降频

2026-12-16，Mac16,5，macOS 27.0.1（26A434），风扇采用原厂策略。早期原件位置见[数据出处](../../Research/README.md)。这份记录解释为什么后续控制选择了分域执行。

## 最耗 CPU 和最耗整机的是不同负载

[逐样本](../../Research/Evidence/power-samples.csv)记录模式、相对秒、CPU、整机、直流输入、RAM、温度、活跃率和双风扇。[汇总](../../Research/Evidence/power-fans.csv)取负载后段约 5–10 秒，峰值另计。x265 为随机 1080p YUV420P、medium、CRF 23，软件编码后丢弃输出。下表为这一批的均值，单位 W。

| 负载 | 高性能 CPU / 整机 | 低电量 CPU / 整机 | 高性能双风扇均值 RPM |
| --- | ---: | ---: | ---: |
| 浮点 | 44.97 / 66.64 | 12.12 / 29.17 | 1529 / 1651 |
| 大规模内存 | 33.36 / 89.45 | 6.09 / 31.02 | 1349 / 1455 |
| 内存复测 | 34.28 / 91.55 | 未复测 | 1378 / 1489 |
| 整数、浮点、缓存混合 | 51.75 / 81.22 | 11.23 / 30.32 | 1700 / 1830 |
| FFmpeg x265 | 50.17 / 77.31 | 13.46 / 29.16 | 1938 / 2088 |

混合负载 CPU 峰值 60.12 W，内存复测整机峰值 91.88 W。这批 CPU 负载没有复现整机 100 W。另一次 GPU 负载下整机曾超过 100 W，见 [GPU 分档](../../Research/Evidence/gpu-targets.csv)。二者不应混用。整机 PSTR 读数有滞后，不能把同一行的差额全算成内存能耗。低电量的内存和混合轮活跃率仅 53% 和 70%，线程数相等也不能代表所有核心满载。

另一轮原厂模式对照（原件 `cpu-budget-check.md`、`cpu-ppm-modes.csv`）用 14 个 NEON 线程跑 6 秒，低电量、自动、高性能的 CPU 分别为 13.71、42.46、43.17 W。低电量 P 均频 2112 MHz，而[另一轮合并上限](../../Research/Evidence/factory-mode-limits.csv)是 2868 MHz。前者是运行结果，后者允许向下选档。

## SoC 自定义功率接口的验证结果

| 线索 | 实验停在哪一步 | 后续判断 |
| --- | --- | --- |
| CLPC 属性与开源工具 | [两次候选输入](../../Research/Evidence/clpc-comparison.csv)前后 P 仍为 4512 MHz，CPU 约 43–44 W。[跨镜像静态检查](../../Research/Evidence/driver-paths.csv)中 T6041 的 723 条记录仅 5 条通过普通更新初筛，所查 19 个候选中为 0。 | 外层调用成功不能证明内部采用了值。基础 M4、M5 驱动各有两个候选通过初筛，不能外推到 Max。镜像对比不等于安装实测。 |
| 系统电量模式 | `power-policy-notes.txt` 记录 powerexperienced 转发低电量布尔状态。日志里低电量切换与 CLPC 状态一致。`power-policy-evidence.txt` 多次出现 PowerTargetController 不支持本平台。 | 系统可以选预置模式，仍缺任意瓦数输入。 |
| PerformanceControlKit | 可以创建策略客户端。普通和管理员读三个策略状态均返回 `0xe00002c1`。报告客户端另报内部错误，见 `clpc-verification.txt`。 | 客户端存在不代表有权限。不能把带错误的 false 当成关闭状态。 |
| ApplePPM / CPMS | `package-budget-test.txt` 中两种身份均找到服务，打开 ApplePassthroughPPM 时返回 `0xe00002c7`，没有取得快照。 | 只能确定该次打开路径不支持。后续确认旧解析器还混用了相邻两组计数与起点。详见[快照与预算归属](domain-controls.md)。 |
| 逐线程 QoS | [相同 4+10 组合](../../Research/Evidence/qos-results.csv)下浮点约 23 W、混合约 38 W。浮点活跃率约 69%。 | 可影响调度，但不满足全核持续运行、按簇限制的目标。 |

[本机属性表](../../Research/Evidence/Mac16-5-live.tsv)中，AppleCLPC 的 `~pkg-power-zone-target-0` 为 `-65536`。用 `ioreg -r -c AppleCLPC -d 1 | grep 'pkg-power-zone-target-0'` 读取时，十进制原值 18446744073709486080 按有符号 64 位解释即为该值。符号转换只能解释显示差异，无法确定字段是否有效、采用什么单位或能否写入。

### 开源方案的适用范围

- **apple-gpu-dvfs**。单独提取 CLPC 访问逻辑，排除附带 GPU 负载。试写 `~pkg-avg-max-power` 和 `~pkg-lowpeak-max-power` 后，两个字段仍读回 22478848。早期沿用的 Q20 换算也不适用于这两个字段，本构建采用 16 位小数，详见[字段分析](domain-controls.md)。这轮只保留了结果摘要。[候选输入对照表](../../Research/Evidence/clpc-comparison.csv)来自另一次负载测试。
- **Denryoku**。本机不能读回该方案依赖的功率目标键，无法核对原值和恢复结果，因此只检查属性，没有执行写入。
- **Mac Dictator**。暂停与恢复线程会打断连续运行，按控制机制排除。没有据此评估其节能效果。
- **AGX**。独立验证了 GPU 目标可以调节。该接口的作用域限于 GPU，无法替代封装总预算。见[实测数据](../../Research/Evidence/gpu-targets.csv)。

## 两个中间档和全档扫描

[正反序两轮](../../Research/Evidence/p-fixed-pairs.csv)用相同 NEON 负载分别跑 4 秒和 6 秒。3096 MHz 的 CPU 等权均值 24.15 W，3756 MHz 为 37.01 W。双簇均命中请求，最低单核活跃率超过 99.98%。原件 `p-cores/RESULTS.md` 另记一次按热点切档，跨界窗口显示 3384 MHz，下一完整窗口才是 3096 MHz。中间均值并不对应新的硬件档位。

早期反序实验曾因后台任务继承信号屏蔽而等到超时。修正后另一次原定 12 秒的测试收到 SIGINT 后在总计 2.94 秒结束，退出码 130，两簇请求均清零。见原件 `p-cores/RESULTS.md`。可捕获信号的清理不能代替独立监护。

随后 [20 档 × 5 秒](../../Research/Evidence/p-sweep.csv)共[启动 23 次](../../Research/Evidence/p-attempts.csv)。第 12 档一次和第 14 档两次因实验助手温度条件中止。档间冷却方式和退出条件分批改变，最后五档没有实验助手的额外温度退出条件。完整样本每档仅一次，起温和风扇不同，不能拟合通用的功率曲线。例如 4104 MHz 的 CPU 均值略高于 4512 MHz。低档起始热点也可能来自上一轮余热。现版保留保护，旧实验条件不适合作为日常阈值。

## 原厂降频与热信号的时间对照

原件 `native-thermal/` 中，14 线程负载持续 53.255 秒，P 簇未固定。[首次出现低频驻留](../../Research/Evidence/native-drops.csv)在 18.398–18.441 秒。38.159 秒达到重复出现的观测判据。42.521 秒首次读到最高热点 114.34°C，同批均温 95.30°C。风扇峰值约 2729 / 2959 RPM。相关性不足以确认每次降频都是热保护。

1971 次快采样的两簇 Fast-Die CE 均为零，系统热状态正常。333 组慢采样中对照计数持续变化，CE 与 Delay 仍为零。警告接口报告无记录。**没有可配对的起点，无法计算热信号领先或滞后多少。** 采样调用之间约 6 ms 的间隔仅表示读取顺序。后续转向 [CLPC 选档与 PMGR 提交](follow-and-recovery.md)，保留热信号作为独立退让依据。
