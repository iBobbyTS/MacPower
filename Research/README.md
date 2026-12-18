# 研究工具与数据

[研究总结](../docs/research/README.md)对比各条技术路线的实测结果和限制。[Targets.mk](Targets.mk) 由根 Makefile 引入。下列命令均在仓库根目录使用。

| 位置 | 用途 | 边界 |
| --- | --- | --- |
| [PowerSurvey](PowerSurvey) | `make public extended domains cluster-observer` | 公开观测、机型限定的扩展观测、分域采样、上下线观测。共享读取层仍在 [Sources/PowerSurvey](../Sources/PowerSurvey)。 |
| [CapModel](CapModel) | `make test replay-ceilings` | 只计算独立限制输入存在时的预期结果。不能据此推断驱动已支持。 |
| [Kernel](Kernel) | `make kernel-object` 仅编译模型。用 `python3 -B Research/Kernel/build_samples.py outputs/dependency-samples` 另生成引用样本 | 供 kmutil 离线检查，不安装或加载。样本启动入口返回失败。 |
| [GPU](GPU) | `make gpu-window` 仅编译短测工具 | `view` 只读。其他受支持的功率参数会全局写 AGX，异常中止可能残留。避免用历史工具代替应用。 |
| [scenarios.csv](scenarios.csv) | 笔记本与台式机的 44 个使用场景 | 设计分析，包含未实现的设想，不代表已经实机覆盖。 |

### 只读采样示例

```sh
make public extended domains
./outputs/build/macpower-public --samples 5
./outputs/build/macpower-observe --local --samples 10 --jsonl
./outputs/build/macpower-domains --samples 5
```

公开版目标为 macOS 13 及以上，仅在本机构建验证。扩展观测限本机型和构建。`--interval-ms` 支持 250–5000 毫秒，`--samples` 支持 1–3600。扩展版的 `--cpu-notice-c` 和 `--battery-notice-c` 仅供提示。分域读数中 E 能量会分批发布，单次增量不能代表即时功率。

## 离线复核

```sh
make test domain-test replay-ceilings
python3 -B -m unittest discover -s Tests -v
python3 -B Research/pmgr_dvd.py Tests/Fixtures/pmgr-mac16-5-26A434.json
```

Python 分析器使用 Python 3.10 或更新版本。若保留本地完整实验包，还可以运行以下只读复算。每轮的时间原点独立。仅 `follow` 代表本轮双簇实际跟随。

```sh
r=outputs/research
f=Tests/Fixtures/pmgr-mac16-5-26A434.json
python3 -B Research/verify_measurements.py "$r/kext-protection/evidence"
python3 -B Research/analyze_domains.py "$r/domain-controls/evidence"
python3 -B -m Research.ceiling_evidence "$r/guarded-follow/baseline" "$f"
python3 -B -m Research.ceiling_deadline "$r/guarded-follow/baseline" "$f"
python3 -B -m Research.cluster_hold_evidence "$r/guarded-follow/hold" "$f"
python3 -B -m Research.guarded_follow_evidence "$r/guarded-follow/follow" "$f"
python3 -B -m Research.compare_follow "$r/guarded-follow/follow" "$f"
```

`cpms_snapshot.py` 只解析给定快照，目前只有合成测试。上下线回放 `cluster_transitions.py` 会生成派生文件，复算时使用输入副本。

## 数据出处

[证据清单](Evidence/manifest.csv)保存原文件与整理版各自的 SHA-256。仅统一 UTF-8、换行和行尾空白，未将不同轮数据拼接。来源 `original/` 对应 12 月 16 日独立工作区的 `cpu-5-10-w-cpu-5/outputs/`，`research/` 对应本项目 `outputs/research/`。完整实验包中的旧源码只描述当时的版本。

[测试样本](../Tests/Fixtures)与研究汇总表分开。CLPC 三份 CSV 来自 `kext-protection/evidence/original/`，与早期目录同名原件逐字节核对后去掉 BOM 并统一换行。界面样本从 `domain-controls/evidence/samples.jsonl.gz` 提取全部 factory-low 和 crossover 索引 32–39，保留原始行序，共 348 行。界面测试额外模拟供电与电池，不能推断真实插拔行为。
