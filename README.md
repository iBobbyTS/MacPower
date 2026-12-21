# MacPower

**简体中文** · [English](README.en.md)

在 Mac 菜单栏查看整机功耗和温度，分别调节 P 核、E 核和 GPU，或让 MacPower 按温度和供电条件自动升降档。

[下载 MacPower 0.9.0 · Apple Silicon](https://github.com/iBobbyTS/MacPower/releases/download/v0.9.0/MacPower-0.9.0-arm64.zip) · [发布说明](https://github.com/iBobbyTS/MacPower/releases/tag/v0.9.0) · [使用手册](docs/menu-bar.md) · [开发指南](docs/development.md)

<p>
  <img src="docs/images/manual.png" width="46%" alt="手动控制，P 核上限 3096 MHz，E 核上限 1788 MHz，GPU 目标 25 W">
  <img src="docs/images/automatic.png" width="46%" alt="自动调整，均温目标 80°C，离电整机功率目标 37 W">
</p>

**开发版新增**　在「设置 → 功率目标」选择整机或 CPU + GPU。整机模式会实时估算其他负载，扣除后再调节 CPU 和 GPU。这项功能尚未包含在上面的 0.9.0 下载包中。

- **手动控制**　分别选择 P 核和 E 核的频率上限，GPU 功率目标可在 5–50 W 间按 1 W 调整。滑杆拉到最右侧，该项交回系统。
- **自动调整**　可同时设置较高均温、整机功率和充电器预留，拔电后可切换到单独的功率目标。例如接入 65 W 充电器并预留 5 W，软件会以 60 W 为整机目标，持续超标时降档，留有余量后逐档回升。

两张图来自应用面板回放。底部将生效设置与实测值分开显示。点击顶部读数可查看最近一分钟的变化、热点温度和双风扇转速。

## 下载与使用

**先核对型号。** 0.9.0 仅开放 Mac16,5（M4 Max，10P + 4E、32 核 GPU）搭配 macOS 27.0.1（26A434）的调节功能。可在终端运行 `sysctl -n hw.model` 和 `sw_vers -buildVersion` 查看。其他配置只能查看部分读数。测试机已关闭 SIP，开启 SIP 时的控制能力尚未验证。请保留系统的安全设置。

1. 下载上方 ZIP 和同一 [Release](https://github.com/iBobbyTS/MacPower/releases/tag/v0.9.0) 的 `.zip.sha256` 文件到「下载」。在终端运行以下命令，确认输出为 `OK` 后解压 ZIP。

   ```sh
   cd ~/Downloads
   shasum -a 256 -c MacPower-0.9.0-arm64.zip.sha256
   ```

2. **在自己的 Mac 上签名。** 首次需要 OpenSSL 3，装有 Homebrew 时可用 `brew install openssl@3`。解压后运行以下命令，无需 sudo。

   ```sh
   cd ~/Downloads/MacPower-0.9.0-arm64
   /bin/bash ./sign-local.sh
   ```

   发布包仅有 Ad Hoc 签名，未经过 Apple 公证。[脚本](Sources/Helper/sign-local.sh)使用同一张本机证书签名应用和后台服务，供双方核对身份。首次会在登录钥匙串创建专用身份，升级时复用。只在自己发起签名时允许钥匙串提示。若系统阻止打开，请先核对来源并阅读 [Apple 的安全提示](https://support.apple.com/zh-cn/102445)。

3. 签名验证通过后，把 `MacPower.app` 拖到「应用程序」再打开。**首次启动只监测**。选一种模式，调整参数，点「应用」。首次涉及 CPU 或接电电量模式时，按提示允许 MacPower 在后台运行，再点一次「应用」。单独调整 GPU 无需批准后台服务。

4. 点「恢复系统控制」结束调节。升级前先确认已归还并退出，再给新版签名并替换应用。移除前在设置中停用后台服务。

### 风险和保护

CPU 上限通过私有接口动态跟随系统选档。它有延迟，早期实验曾触发内核崩溃。**请先保存工作**，不要同时运行其他调频工具。整机目标依据机内读数，瞬时功率可能超标，也不能保证充电器输入或墙插功率。

接管 CPU 前会核对核心簇在线状态和测温质量。控制期间若检测到系统限制、过热或关键读数失效，应用会尝试归还控制。另有独立监护处理失联。系统卡死、崩溃或多个进程同时退出仍可能导致设置残留。菜单栏白色表示未确认接管，黄色表示正在控制，红色表示触发退让。归还未确认时请先查看[诊断与恢复](docs/menu-bar.md#调试与恢复)。

## 参与贡献

欢迎开发者在自己的 Mac 上测试 MacPower，尤其欢迎一起适配更多 Apple Silicon 芯片。即使机型尚未支持调节，也可以从[只读采样](Research/README.md#只读采样示例)开始，核对温度、功耗和频率读数。

欢迎在 [Issues](https://github.com/iBobbyTS/MacPower/issues) 分享芯片型号、机型标识、macOS 构建版本和测试结果，或提交 Pull Request，附上已验证的功能和已知限制。

## 开发者

[构建与测试](docs/development.md) · [控制流程与日志](docs/implementation.md) · [技术路线与实验结论](docs/research/README.md) · [研究工具与数据](Research/README.md) · [工程笔记](docs/engineering-notes/README.md)

MacPower 的原创代码与文档采用 [MITNC-1.0 许可](LICENSE)。部分遥测实现参考 [macmon](https://github.com/vladkens/macmon)，这些上游部分继续采用 [MIT 许可](Sources/PowerSurvey/macmon-LICENSE.txt)，详见[第三方声明](THIRD_PARTY_NOTICES.md)。
