# MacPowerLimiter

## MacPower 菜单栏应用

[打开 0.9.0 本机构建](outputs/MacPower-0.9.0/MacPower.app) · [使用说明、控制范围与保护边界](docs/menu-bar.md) · [短时验证记录](outputs/MacPower-Guide/verification.md)

首页可编辑手动或自动设置。点「应用」才会替换当前控制，两种方式互斥。分隔线下显示当前生效的设置。手动页可为双 P 簇设置共享上限，并独立设置 E 核频率上限，GPU 目标为 5–50 W，每档 1 W。滑杆最右为原厂。自动页可勾选较高均温、整机功率、充电器预留和离电整机功率。三域自动调节采用 70 个联合档位，沿同一条曲线逐档升降。点功率或温度查看详细读数，点「？」查看当前页说明，齿轮下可调保护条件。

MacPower 面向这台 26A434 的 14 核 Mac16,5。启动只读，菜单栏使用白色表示未控制、黄色表示已读回自有设置，红色表示检测到系统限制介入或已退让。启动调节后持续运行，手动停止或退出时尝试恢复原设置。自动调整默认使用三域联调，保留仅 GPU 和接电原厂模式。P 核和 E 核按簇动态跟随，原厂快速变档时可能短暂滞后，保护触发会结束会话并尝试归还。首次启用 CPU 或接电模式请批准后台服务，再点应用。

在有 Xcode 27 和 OpenSSL 3 的 Apple Silicon Mac 上从根目录构建。首次可运行以下命令生成专用自签名身份。它会在登录钥匙串保存不可导出私钥，不修改系统信任。再次构建请复用同一身份。只在自己发起构建时允许 codesign 使用该密钥，避免永久授权。其他开发者自行生成自己的身份。

```sh
SIGN_WORK=".agent-work/tmp/local-signing-$(date +%Y%m%d-%H%M)" bash Sources/Helper/create-identity.sh
```

构建时也可通过 make 的 SIGN_ID 指定已有签名身份。请在固定位置使用完整应用包，建议放入 /Applications 后再批准。移除应用前先在设置中停用后台服务。

```sh
make app app-test
open outputs/build/MacPower.app
```

- `Sources/MenuBar` 包含原生状态栏、配置、滚动统计、响应策略和会话控制。初始阈值在 `Resources/MenuBar/Defaults.json`。仅存在于测试进程的回放数据不会出现在发布程序里。
- `Sources/GPUControl` 与 Sources/DomainControl 提供受限的三域控制、全局 GPU 写入与独立会话检查。温度、供电、目标或接口变化可能导致归还未确认，详见使用说明。
- `make panel-test` 使用 `outputs/domain-controls/evidence/samples.jsonl.gz` 回放，检查原生界面交互与菜单颜色。需要图形会话。模拟写入、异常和恢复检查另见 `make domain-test test`。

## P 核自动降频研究

[双 P 簇上限核查](docs/p-ceilings.md)覆盖本机全部 20 档。运行 `make replay-ceilings` 可用保存的原厂选档记录验证两个簇分别取小，E 核保持原样。0.7.0 试用版集成了[双簇动态跟随](outputs/guarded-follow/README.md)。在线保持会增加功耗，经由私有接口动态改写频点仍有延迟和崩溃风险。默认记录本地日志。0.7.1 加入已知温度缺样待命和参考均温显示，受控 CPU 仍需完整测温。

[PMGR DVD 与 kext 启动顺序](docs/pmgr-dvd.md)记录了允许 E 核联动时的另一条路径，包含 59 份设备树对照和 20 档离线计算。本机的标准第三方 kext 赶不上 PMGR 首次读取配置。

## 分域实测

本机 Mac16,5 14 核 CPU、32 核 GPU 的[追加分档验证](outputs/domain-validation/README.md)确认了 E 簇固定请求和多个 AGX 功率目标。E 簇固定频点无法保证原厂每次更低选档优先。0.4.0 已接入实测的固定档和整数瓦 GPU 目标。原厂低电量时封装约 18 W，仍未验证第三方独立封装上限。参见[控制路径和边界](docs/domain-controls.md)、[首轮离线曲线](outputs/domain-controls/index.html)和[首轮实验说明](outputs/domain-controls/README.md)。

```sh
make domains domain-test
./outputs/build/macpower-domains --samples 5
python3 -B Research/analyze_domains.py outputs/domain-controls/evidence
```

以上只读观测与复算不会调用 AGX 写入。分域观测以 `--jsonl` 提供更多原始计数。E ΔmJ 是分批发布的能量增量，不能当作即时功率。离线快照工具 `Research/cpms_snapshot.py` 仅解析指定文件，不连接 CPMS 服务。

可选的 `make gpu-window` 仅编译短测程序。`gpu-window view` 只读，`20W` 或 `32W` 参数会全局改写私有 AGX 目标约 8.5 秒并尝试恢复。本机原始值和环境必须匹配。它没有独立的硬件租期，进程被强制结束或状态改变可能导致目标保留。仅用于有人值守的短测，不能作为原厂优先的常驻限功率工具。

## 使用与验证

在 Apple Silicon Mac、已安装 Xcode 的环境运行。默认目标仅使用公开接口。通用版面向 macOS 13 或更新版本，本次只在 26A434 编译实测。

```sh
make public test
./outputs/build/macpower-public --samples 5
```

本机扩展版需要 SDK 27，对私有读数限制在 Mac16,5 的 10P + 4E 版本和 26A434。它同样是用户态只读程序。

```sh
make extended
./outputs/build/macpower-observe --local --samples 10
./outputs/build/macpower-observe --local --samples 10 --jsonl
```

可在扩展模式附加 `--cpu-notice-c` 和 `--battery-notice-c`，各自后接用户希望提示的摄氏读数。未设置时不比较温度阈值。按 Ctrl+C 结束只读程序。采样间隔支持 250–5000 毫秒，样本数为 1–3600。报告的功耗取自多个测量窗口。单次值不可直接相减后归因于某个部件。

- `Sources/PowerSurvey` 读取电源与温度等信号并提示缺项。可选 SMC、IOReport 接口需要在实际机型上复核。
- `Sources/CapModel` 只包含离线规则。原厂优先、独立输入、两簇同时可用等条件由模拟输入指定。不能假设这些条件已在硬件上成立。`make kernel-object` 仅生成一个 arm64e 目标文件。
- `Tests` 覆盖频率组合、超时、请求失效、数据缺失、供电切换和告警逻辑。
- `Research` 包含使用场景资料及依赖样本。可用 `python3 Research/build_samples.py outputs/dependency-samples` 在新的输出子目录生成四份离线样本。脚本不会覆盖已有样本。仅用 `kmutil libraries --all-symbols -a arm64e -p 路径` 和 `kmutil print-diagnostics -a arm64e -p 路径` 检查。样本没有回调、驱动控制或安装功能，启动入口返回失败。

本机研究交付物位于 `outputs/kext-protection/`。其中的 `index.html` 支持离线筛选，`README.md` 记录实测和结论。确认目标控制方案前请保持原厂调频。
