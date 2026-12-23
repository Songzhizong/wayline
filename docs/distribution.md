# Wayline 自签名分发

## 安装

适用于 macOS 15 及更高版本。接收者选择和自己电脑匹配的 Apple-Silicon 或 Intel 镜像，无需开发工具、构建证书或私钥。请通过独立可信渠道核对 SHA-256。安装说明在 DMG 和同版本的外置文本中，内容由[安装模板](../Configuration/DiskImage/Install.txt)生成。

Wayline 使用本地自签名，未获 Apple Developer ID 签名或公证。系统可能拦截从网上下载的应用或后台服务。确认来源、文件完整性及警告原因后，按 [Apple 的单应用放行说明](https://support.apple.com/zh-cn/102445)操作。请勿关闭 Gatekeeper、移除隔离属性或安装信任根。若明确报告损坏、恶意软件、签名不匹配或管理策略禁止，请停止安装。主应用放行不代表后台服务获准运行。详见[授权与恢复](system-proxy.md#首次安装正式版)。

## 生成和分享

在仓库根目录执行 `./Scripts/dmg.sh`。仅重打包同一批已签名的正式应用时用 `./Scripts/dmg.sh --package-only`。两份应用的版本、内核源码和许可必须一致。镜像只读回挂，验证应用、内核和 Helper 的签名、标识、架构，校验内核摘要、许可证、安装说明与数据库。两份镜像均通过后再写入 `dist/`。

分享对应架构的 DMG、同名 .sha256 及安装说明。不要分享工程开发版、签名密钥、Local 或用户数据。整个发布目录的内容校验示例为

```sh
cd dist
shasum -a 256 -c Wayline-0.1.0-12-SHA256SUMS
```

Wayline 原创内容按 [GPL-3.0-only](../LICENSE) 分发。发布 DMG 时，在同一下载页免费提供与该二进制对应的完整源码，或给出可直接获取该源码的链接。提供对应构建的工程快照（含 Swift 主程序、WaylineKit、Helper、工程配置和构建脚本）、WaylineCore 源码包及所需的依赖源码，保留各组件许可与署名。应用内的 `WaylineCore-source.tar.gz` 只覆盖内核及其依赖。分享 DMG 时请一并提供该版本的完整源码入口。见 [GPLv3 第 5、6 节](https://www.gnu.org/licenses/gpl-3.0.html#section6)。

## 身份连续性

[签名脚本](../Scripts/signing.py)首次打包会在当前用户的 `~/Library/Application Support/WaylineBuild/release-identity` 记录发布证书公开指纹。切换开发身份不改变此记录。打包时如有冲突，先核对历史安装包和原证书，再用 `python3 -I Scripts/signing.py --select 原指纹` 恢复。公用发布渠道应始终在同一签名环境构建，另一个用户或电脑会建立自己的记录。新生成的私钥标记为不可导出，切勿把公开指纹当成签名备份。

确需更换身份时，保留原版并通知接收者先通过旧版恢复网络、移除服务。记录并核对新旧证书指纹，归档本机旧 release-identity，显式选择新身份后重新打包。新证书即便同名也无法继承旧版 Helper 的信任。

## 源码验证

正式版使用 [source.py](../WaylineCore/source.py) 准备干净目录，复制 Git 清单中的当前 Go 源码，校验 Go 依赖并导出 vendor，加入许可证和 GeoIP 测试数据，再用其中的 [compile.sh](../WaylineCore/compile.sh) 构建。Go 运行时许可随仓库的 [Go-LICENSE](../WaylineCore/Go-LICENSE) 一起维护，升级 Go 时核对上游许可。私钥不参与源码生成。解压源码包后，在 WaylineCore-source/WaylineCore 目录按 SOURCE.txt 构建。预装 Go 1.27.5 与 Apple Command Line Tools 后可禁用依赖下载。

```sh
export GOWORK=off GOPROXY=off
go test -count=1 -mod=vendor .
./compile.sh arm64
./compile.sh x86_64
```

两次编译输出同名文件。首个二进制需单独保留时，在第二次编译前改名。发布者的签名、时间和机器环境会影响文件字节，校验分发文件以发布时的 SHA-256 为准。

## 第二台 Mac 验收

在未导入发布证书、未安装 Wayline 的机器上通过实际下载渠道获取镜像，保留隔离属性。记录 macOS 版本、芯片、版本号、下载渠道、每一步结果与脱敏错误。下表是验收条件，不代表已通过。

| 场景 | 验收条件 |
| --- | --- |
| 下载和复制 | SHA-256 正确。按说明拖入「应用程序」并推出 DMG。可在核实后使用系统提供的单应用例外。记录实际警告及步骤 |
| 无服务启动 | 跳过服务后导入合成测试配置，可使用本地代理。确认系统代理未改变 |
| 首次授权 | 管理员确认安装后，系统服务显示已连接。受限时记录后台权限状态，不反复授权 |
| 接管和恢复 | 在无其他代理冲突的独立测试环境记录原设置。启用系统代理并验证 HTTP、HTTPS 实际命中和出口，停止及退出后核对原设置已恢复 |
| 同签名升级 | 仅重新签名 Helper 时，正常退出并覆盖安装，确认服务连接、安装 UUID 保留且未请求管理员授权。Helper 代码变化时先用原版「准备更新…」，覆盖安装后重新授权 |
| 卸载 | 应用内卸载后核对系统任务、进程、恢复状态和保留数据。可用 [check-uninstall.sh](../Scripts/check-uninstall.sh) 只读检查 |

维护者还可在可信的脚本副本所在目录运行以下只读核验，不依赖发布机的钥匙串。用独立核实的 40 位证书指纹替换占位符，Intel 目标改为 x86_64。通过此检查不能替代 Gatekeeper 和服务授权实测。

```sh
./Scripts/verify-release.sh /Applications/Wayline.app 证书指纹 arm64
```

## Build 12 本机记录

在 Intel Mac、macOS 15.7.7、Swift 6.2.4 和 Go 1.27.5 上完成两种架构的正式构建和 DMG 只读回挂检查。解压后禁用 Go 模块下载，两种架构均编译成功，Go 测试通过。两份应用内的源码归档与测试归档逐字节一致。正式 Intel 内核通过合成规则离线 check。工程开发版已重启并核对版本、开源许可内容和 Esc 关闭。未在另一台 Mac 上测试下载隔离、首次放行、安装授权、系统代理接管恢复、升级或卸载，未运行 Apple Silicon 版。
