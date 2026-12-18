# M4 Max 的 PMGR DVD 初始化与第三方 kext 的启动顺序

Mac16,5 · 10P + 4E · macOS 27.0.1 · 26A434 · 2026-12-17

**在本机当前的标准 macOS 启动流程中，第三方 kext 赶不上 PMGR 第一次读取配置。** 即使接受 E 核联动、每个 P 簇连续超过上限最多 1 秒，这个启动顺序也没有改变。应用采用[用户态动态跟随](follow-and-recovery.md)。本次没有安装扩展、重启、改设备树、切换电量模式或写入频率。

有价值的发现是，通用 ApplePMGR 里保留了按上限取小的代码。假定 DVD 已经完整初始化，使用其他机型的原厂时间参数和本机实际频表，离线可以为两个 P 簇选出全部 20 个原生上限，允许两个簇分别向下选档。**尚无本机启用 DVD 后的硬件证据，包括 1 秒要求。**

## 第三方扩展错过配置读取时机

1. `kmutil` 在引导内核集合 BootKC 中查到了 AppleT6041PMGR。该驱动匹配名为 `pmgr1,t6041` 的 AppleARMIODevice。ApplePMGR 启动时先尝试读取提供者上的配置，只有读取成功才标记参数有效、解析该项启动参数并建立运行时属性。提供同名启动参数不能补齐缺失的设备树项。
2. 参数检查和应用完成后，PMGR 才发布供 CLPC 匹配的子设备。本次启动中，PMGR、CLPC 子设备、CLPC 驱动、根文件系统 APFS 快照的注册表 ID 依次为 `0x10000062b`、`0x100000643`、`0x100000698`、`0x100000c1f`。后者按本机根卷的 BSD 名称匹配。[本机记录](../../Research/Evidence/pmgr-dvd/boot.json)和 [XNU 的 ID 分配实现](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/iokit/Kernel/IORegistryEntry.cpp#L2078-L2096)支持这一先后推断。ID 不表示时间戳。开机日志里未找到这些事件的成对时间，无法计算相差多少毫秒。
3. 苹果把常规第三方扩展放进辅助集合 AuxKC。即使引导器已把它载入内存，XNU 仍会推迟登记其中的扩展，等用户态服务发起请求后再把匹配信息发给 IOKit。这时根文件系统已可用。提高探测分数只能影响已有候选。无代码扩展也随用户态请求处理。参见[苹果的扩展机制说明](https://support.apple.com/en-ie/guide/security-pdf/sec8e454101b/web)、[启动阶段](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/libsa/bootstrap.cpp#L268-L289)和[延迟登记与无代码驱动](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/libkern/c%2B%2B/OSKext.cpp#L13293-L13435)。
4. `IOMatchedAtBoot` 本身只能辅助判断匹配来源。[IOCatalogue](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/iokit/Kernel/IOCatalogue.cpp#L579-L607)按集合类型给匹配项分类。已启动的 PMGR 没有发布 [IOService 自动替换检查](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/iokit/Kernel/IOService.cpp#L5452-L5477)要求的 `IOPrimaryDriverTerminateOptions`。系统唤醒路径使用已有有效参数，未发现重新绑定这 7 项属性的操作。

本机 SIP 已停用。SIP 状态无法令 AuxKC 提前参与匹配。自定义引导内核集合属于另一种开发环境，本机未找到匹配的 KDK。没有验证过这种环境下的启动时序，也不能据此承诺能在当前系统交付一个可安装的 kext。

## 原厂对照

核对同一版本恢复包内 59 份实体 Mac 设备树。每份都按 BuildManifest 的 SHA-384 复核。此处描述的是固件模板，实际启动仍需读回确认。

| 范围 | 结果 |
|---|---|
| [59 份设备树](../../Research/Evidence/pmgr-dvd/all-boards.csv) | 36 份具有全部三项，23 份全部缺失。具备三项的模板均为周期 8000 µs、阈值 1000 µs、默认系数 65536。 |
| 匹配 `pmgr1,t6041` 的 6 份 | 6 份均缺失。该组包含 M4 Pro 和 M4 Max 机型。 |
| [本机 J616c 的四个版本](../../Research/Evidence/pmgr-dvd/j616c.csv) | 15.1、26.6.2、27.0.1、27.3 均缺失。其他版本仅查设备树，没有安装。 |
| [同构建的驱动比较](../../Research/Evidence/pmgr-dvd/common-pmgr.csv) | 有配置的 mac15j 对照镜像与本机 mac16j 的通用 ApplePMGR UUID 相同。25 个方法的指令文本经函数名归一后，766 处差异均可对应到同节同偏移的取址。外部调用没有逐个证明等价。芯片专用 PMGR 驱动 UUID 不同。 |

本机的 `dvd-period-us`、`dvd-threshold-us`、`dvd-factor` 缺失，后者供 5 项因子初始化。运行时对应的 [7 个属性](../../Research/Evidence/p-ceilings/pmgr.csv)和 DVD 状态报告组也没有出现。除属性外，驱动还会根据因子有效性决定是否建立簇级统计及是否提供定时器唤起入口。事后增加同名属性无法补做这些初始化。

## 完成初始化后的双簇降频模型

以本机核对过的单调频表为例。5 个因子中较小的值生效。记最终系数为 q，范围为 0 至 65536。各簇在自己的最高与最低频点之间做整数插值。

```text
插值目标 = 最低档 + floor((最高档 − 最低档) × q / 65536)
```

驱动选择包围目标的两个相邻档位，按照定点比例分配高低档时间额度。两项额度都达到阈值才启用交替计时。提交时将当前请求和当前限制取较小者。表中假设没有其他固定请求，没有其他更严格的因子。它只预测上限，无法预测工作负载下的实际均频、功耗或温度。

| P0、P1 共同上限 | 最小精确系数 q | E 插值目标 | E 可能采用的上限 |
|---:|---:|---:|---:|
| 1260 MHz | 0 | 1020 MHz | 1020 MHz |
| 2868 MHz | 32406 | 1797 MHz | 1788 MHz |
| 3096 MHz | 37001 | 1907 MHz | 1788 或 2112 MHz |
| 3756 MHz | 50301 | 2226 MHz | 2112 或 2352 MHz |
| 4512 MHz | 65536 | 2592 MHz | 2592 MHz |

例如 q 为 37001，若原厂请求分别为 1260、4512 MHz，预期提交为 1260、3096 MHz。两个簇保留独立低档，E 核也受同一因子约束。最低档以下仍允许空闲。默认系数 65536 本身不降档。未确认有可保留给第三方的独立因子或安全撤销协议。

## 一秒容差的验证边界

- **原生档位。** 在[全部 20 档的计算结果](../../Research/Evidence/pmgr-dvd/prediction.csv)里，P 簇命中原生档时高低两份额度总有一份为零，稳定限制无需借用更高频点。E 核可能采用两个候选上限。控制器仍需把新设置传到两个簇，且两簇顺序更新。
- **表外目标。** 3000 MHz 对应的一种插值结果会给 3096 MHz 分配约 4.631 ms，给 2868 MHz 分配约 3.369 ms。8 ms 只描述内部预算周期。若要避免计划内超限，可以直接选择 2868 MHz。
- **执行延迟。** 参数变更路径会触发簇级重算。启用交替时还会按实际状态扣减额度，定时器到期可再计算。XNU 的[主动唤起](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/arm/cpu_common.c#L191-L211)及[计时器中断](https://github.com/apple-oss-distributions/xnu/blob/f6217f891ac0bb64f3d375211650a4c1ff8ca1ea/osfmk/arm/arm_timer.c#L76-L92)支持这一解释。不能从额度推断最坏执行延迟。控制更新中断、处理器离线或刚唤醒时也不能用平均频率证明单次连续超限未超过 1 秒。

若以后获得启动时已启用 DVD 的测试机，应记录每次上限改变、每簇频点切换、时间戳与丢失事件，分别计算最长连续超限时间。验证降档时还要覆盖原厂主动选低、持续满载无新请求、供电切换、睡眠唤醒和撤销。缺失的时间区间应标为未知。

## 可复核材料

[构建与来源摘要](../../Research/Evidence/pmgr-dvd/sources.json) · [实际频表](../../Tests/Fixtures/pmgr-mac16-5-26A434.json) · [离线模型](../../Research/pmgr_dvd.py) · [测试](../../Tests/test_pmgr_dvd.py)

从仓库根目录复算，不需要管理员权限。遍历每簇 65,537 个系数，逐项校验插值、时间额度、边界和更低请求。公开 XNU 源码用于对照机制，本机结论结合实际驱动与运行时证据。

```sh
python3 -B Research/pmgr_dvd.py Tests/Fixtures/pmgr-mac16-5-26A434.json
python3 -B -m unittest discover -s Tests -p 'test_pmgr_dvd.py' -v
```
