# Wayline 自签名分发

## 安装

适用于 macOS 15 及更高版本。下载对应芯片的 Apple-Silicon 或 Intel DMG，核对 SHA-256 后打开镜像，将 Wayline 拖入「应用程序」。安装无需开发工具、构建证书或私钥。请通过独立可信渠道核对 SHA-256。安装说明在 DMG 和同版本的外置文本中，内容由[安装模板](../Configuration/DiskImage/Install.txt)生成。

Wayline 使用本地自签名，未获 Apple Developer ID 签名或公证。系统可能拦截从网上下载的应用或后台服务。确认来源、文件完整性及警告原因后，按 [Apple 的单应用放行说明](https://support.apple.com/zh-cn/102445)操作。请勿关闭 Gatekeeper、移除隔离属性或安装信任根。若明确报告损坏、恶意软件、签名不匹配或管理策略禁止，请停止安装。主应用放行不代表后台服务获准运行。详见[授权与恢复](system-proxy.md#首次安装正式版)。

如果首次拦截发生在打开 DMG 时，先点「完成」，用镜像旁的校验文件核对下载，然后查看「隐私与安全性」是否为这个镜像提供「仍要打开」。复制到「应用程序」后，系统还可能单独评估应用。缺少例外选项时联系发布者或设备管理员。自签名分发无法保证免提示打开。

## 生成和分享

在仓库根目录执行 `./Scripts/dmg.sh`。仅重打包同一批已签名的正式应用时用 `./Scripts/dmg.sh --package-only`。两份应用的版本、内核源码和许可必须一致。镜像只读回挂，验证应用、内核和 Helper 的签名、标识、架构，校验内核摘要、许可证、安装说明与数据库。两份镜像均通过后再写入 `dist/`。

分享对应架构的 DMG、各自的 .sha256 及安装说明。GitHub Actions 创建的发布草稿在正文开头链接本标签的安装指南。不要分享工程开发版、签名密钥、Local 或用户数据。整个发布目录的内容校验示例为

```sh
cd dist
shasum -a 256 -c Wayline-0.1.0-12-SHA256SUMS
```

Wayline 原创内容按 [GPL-3.0-only](../LICENSE) 分发。发布 DMG 时，在同一下载页免费提供与该二进制对应的完整源码，或给出可直接获取该源码的链接。提供对应构建的工程快照（含 Swift 主程序、WaylineKit、Helper、工程配置和构建脚本）、WaylineCore 源码包及所需的依赖源码，保留各组件许可与署名。应用内的 `WaylineCore-source.tar.gz` 只覆盖内核及其依赖。分享 DMG 时请一并提供该版本的完整源码入口。见 [GPLv3 第 5、6 节](https://www.gnu.org/licenses/gpl-3.0.html#section6)。

## Helper 升级核对

`Scripts/dmg.sh` 从 GitHub 最新公开正式版下载两份基准 DMG，在候选镜像只读回挂期间，按架构核对发布证书、Helper 标识、签名代码摘要（CDHash）和 launchd 配置。仅重签名可保留相同 CDHash。签名或架构校验失败会中止。已知签名且代码或任务配置发生变化时，默认中止打包，避免只修改订阅或界面却要求用户重新授权。结果写入构建日志及 Actions 任务摘要。

离线打包可将上一正式版同一版本、同一构建号的两个 DMG 放入独立目录，用 `WAYLINE_BASELINE_DIR=/path/to/previous ./Scripts/dmg.sh`。有意更新特权服务且已核实差异时，在本机设置 `WAYLINE_ALLOW_HELPER_CHANGE=true`，或在 Actions 手动运行时勾选 `allow_helper_change`，并在发布说明中告知系统代理用户需要重新授权。首次从 0.1.3 迁移至拆分后的 Helper 属于此情形。

Helper 的正式构建在链接阶段去除调试映射，避免工作目录和对象文件时间影响 Mach-O UUID；开发构建保留调试信息。在不同目录分别构建原始代码和修改订阅代码后的副本，Intel 与 Apple Silicon 的同架构 Helper 均得到相同 CDHash。打包检查已验证只改 launchd 配置也会拦截。

## 身份连续性

[签名脚本](../Scripts/signing.py)首次打包会在当前用户的 `~/Library/Application Support/WaylineBuild/release-identity` 记录发布证书公开指纹。切换开发身份不改变此记录。打包时如有冲突，先核对历史安装包和原证书，再用 `python3 -I Scripts/signing.py --select 原指纹` 恢复。公用发布渠道应始终在同一签名环境构建，另一个用户或电脑会建立自己的记录。新生成的私钥标记为不可导出，切勿把公开指纹当成签名备份。

确需更换身份时，保留原版并通知接收者先通过旧版恢复网络、移除服务。记录并核对新旧证书指纹，归档本机旧 release-identity，显式选择新身份后重新打包。新证书即便同名也无法继承旧版 Helper 的信任。

若不同签名的新版已经覆盖安装，先按[旧服务移除条件](system-proxy.md#更新与卸载)操作。原安装包的内外安装说明均含旧证书指纹。本机自行构建旧 DMG 时，也可向原构建者核实当时的发布记录 `~/Library/Application Support/WaylineBuild/release-identity`。

没有旧 DMG 时，在装有旧服务的 Mac 上运行 `bash Scripts/retired-service.sh`。工具验证签名及正式服务标识，显示签名叶证书的 40 位指纹，并比对当前用户的历史构建记录。若来自其他机器，向当时的构建者核对。签名中提取的指纹用于识别设备上的二进制，发布者身份需要独立来源佐证。

停止接管、确认网络恢复并停用旧 WaylineHelper 后，可把核实的指纹填入 Build 17 的「移除服务」。也可使用同一工具在终端移除已停止的服务。匹配本机构建记录时运行 `bash Scripts/retired-service.sh --remove`，其他情况下运行 `sudo /bin/bash Scripts/retired-service.sh --remove 已核实的旧证书指纹`。终端移除只清理固定的正式服务文件，保留 GUI、登录项与个人数据。恢复记录仍在时参见[独立应急恢复](system-proxy.md#独立应急恢复)。

## 源码验证

正式版使用 [source.py](../WaylineCore/source.py) 准备干净目录，复制 Git 清单中的当前 Go 源码，校验 Go 依赖并导出 vendor，核对 v1.19.35 队列源码摘要后应用[健康检查并发修复](../WaylineCore/mihomo-health-queue.patch)，加入许可证和 GeoIP 测试数据，再用其中的 [compile.sh](../WaylineCore/compile.sh) 构建。Go 运行时许可随仓库的 [Go-LICENSE](../WaylineCore/Go-LICENSE) 一起维护，升级 Go 时核对上游许可。私钥不参与源码生成。解压源码包后，在 WaylineCore-source/WaylineCore 目录按 SOURCE.txt 构建。预装 Go 1.27.5 与 Apple Command Line Tools 后可禁用依赖下载。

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

## GitHub Release 与在线升级

公开仓库可直接在签名 Mac 上从干净的发布标签构建，运行下方命令创建同样的发布草稿。以下 Bash 命令从版本配置读取当前版本和构建号，远程标签应已指向当前提交。

```bash
set -euo pipefail
./Scripts/dmg.sh
version="$(plutil -extract CFBundleShortVersionString raw Configuration/CommandLineInfo.plist)"
build="$(plutil -extract CFBundleVersion raw Configuration/CommandLineInfo.plist)"
base="dist/Wayline-$version-$build"
./Scripts/test-update-image.sh "$base"-{Apple-Silicon,Intel}.dmg
gh release create "v$version" --verify-tag --draft --generate-notes \
  "$base"-{Apple-Silicon,Intel}.dmg{,.sha256} "$base"-WaylineCore-source.tar.gz{,.sha256} \
  "$base"-{Install.txt,GPL-3.0.txt,SHA256SUMS}
```

采用 Actions 构建时，在隔离的正式签名 Mac 上以持有原证书的用户安装自托管 macOS Actions runner，添加标签 `wayline-signing`。运行环境需具备本地打包所用的 Swift、Go、Python 和可用的代码签名身份。为仓库配置 `release-signing` Environment，变量 `WAYLINE_RELEASE_FINGERPRINT` 填已有 DMG 对应的证书指纹。限制发布标签的创建者和环境的可部署标签，并确保签名 runner 仅接受可信工作流；runner 标签本身只负责调度。公开仓库的签名机隔离要求见 [GitHub Actions 安全说明](https://docs.github.com/en/actions/reference/security/secure-use#hardening-for-self-hosted-runners)。该私钥不可导出。

发布时同步更新 Configuration 下两份应用元数据的版本与构建号，每次正式发布递增三段版本号。推送对应的 `v主.次.修订` 标签后，通过 GitHub CLI 按标签启动工作流，例如 `gh workflow run release.yml --ref v0.1.3`。工作流需先存在于默认分支。签名机校验标签和指纹，测试、构建并回挂两份 DMG。GitHub 托管的发布任务复核校验和并生成草稿，含安装说明、校验文件、内核源码与许可，标签提供主工程源码。检查草稿后发布为最新正式版。已存在同名发布时工作流会失败，保留原附件。

从「设置 → 关于 → 检查更新」查询最新公开正式版。安装在 /Applications 的正式版可下载与芯片匹配的 DMG，核对发布签名、版本、构建号和架构。默认手动检查并确认下载，可独立开启每日后台检查和下载。侧栏与菜单栏共享进度；已验证的安装包缓存在本机，重新打开应用可继续安装。仅在用户选择「重启并更新」并确认后复验安装包、备份当前应用、恢复网络、原子替换并重启。从 0.1.2 发起在线升级时，若已安装的 Helper 与新版各架构签名代码及任务配置一致，会保留原服务和授权。升级前正在接管的系统代理会在重启后按端口、权限与运行时检查重新接管，日常启动偏好保持原值。服务变化时仍注销旧服务并按新版提示重新授权。0.1.1 发起的升级沿用该旧版的注销流程。应用目录需允许当前用户替换文件，否则从发布页下载并使用 Finder 安装。首次从尚无在线安装功能的旧版升级时也需要手动安装。工程开发版只查询版本。更新链路尚待真实 GitHub Release 和两台目标架构的 Mac 联测。

## Build 13 本机记录

0.1.1 的两份 DMG 已在 Intel Mac 上构建、回挂并核对 SHA-256。应用的镜像提取逻辑已用两种架构的签名包验证，并拒绝错误的镜像身份、应用身份及版本标签。隔离应用已验证备份、原子替换与旧进程退出后重新启动。在中英文隔离窗口中，从检查更新进入安装确认。尚未发布线上版本，未对真实安装执行服务注销和跨版本覆盖升级。

## Build 14 本机记录

0.1.2 的两种架构 DMG 已在 Intel Mac 上回挂、验签并通过更新镜像测试。用本机受保护的服务和隔离的候选副本只读验证了 Helper 一致时识别原安装、启动配置变化时拒绝复用。隔离应用验证了替换后的首次设置记录和带服务 UUID 的重启交接。启动策略测试覆盖正常退出且先前接管、先前已停止和上次异常退出。未在这台 Mac 的实际接管会话中覆盖安装。

## Build 15 本机记录

0.1.3 的 Intel 和 Apple Silicon 镜像已在 Intel Mac 上构建、回挂验签并通过更新镜像测试。两种架构的 Helper 签名代码均与 0.1.2 同架构正式包不同，launchd 配置相同。从 0.1.2 在线升级且使用系统代理时，需要重新授权服务。
