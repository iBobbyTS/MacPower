# 从源码构建 MacPower

在 Apple Silicon 上使用 Xcode 27、Python 3.10 及以上版本。先确认[适用机型与风险](../README.md#下载与使用)。主应用和后台服务使用同一签名身份。首次创建专用身份需要 OpenSSL 3，已用发布包创建过身份可跳过这一步。

```sh
SIGN_WORK="$(mktemp -d ./signing.XXXXXXXX)"
SIGN_WORK="$SIGN_WORK" /bin/bash Sources/Helper/create-identity.sh
rmdir "$SIGN_WORK"
```

私钥保存在登录钥匙串，不修改系统信任。保留该身份用于升级。已有其他专用代码签名身份时可在构建命令中指定 `SIGN_ID`。

```sh
make app
make app-test domain-test test
make panel-test
python3 -B -m unittest discover -s Tests -v
```

- `make app` 生成 `outputs/build/MacPower.app`，不会安装或启动。裸 `make` 仅构建公开接口观测工具。
- `make app SIGN_ID=-` 可检查包结构。Ad Hoc 缺少服务互认需要的叶证书。发布 ZIP 中的 [sign-local.sh](../Sources/Helper/sign-local.sh) 和 [create-identity.sh](../Sources/Helper/create-identity.sh) 与应用放在同一目录，解压后使用本机身份重新签名。
- `panel-test` 需要图形会话，使用仓库内的回放样本和模拟执行端。截图在 `outputs/build/panels/`。单元测试和界面回放不能验证真实硬件归还。

## 代码入口

| 任务 | 位置 |
| --- | --- |
| 修改面板或自动控制 | [MenuBar](../Sources/MenuBar) 和 [默认参数](../Resources/MenuBar/Defaults.json) |
| 检查权限、跟随和恢复 | [Helper](../Sources/Helper)、[DomainControl](../Sources/DomainControl)、[GPUControl](../Sources/GPUControl) |
| 排查传感器与读数 | [PowerSurvey](../Sources/PowerSurvey) 和 [诊断说明](implementation.md) |
| 复现测试或核对历史结论 | [测试与样本](../Tests)、[实验工具](../Research/README.md) 和 [研究总结](research/README.md) |

应用构建只引用生产源码、资源、许可证和[试用说明](menu-bar.md)。研究工具通过独立的 [Targets.mk](../Research/Targets.mk) 定义。
