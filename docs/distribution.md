# Wayline 自签名分发

## 安装

适用于 macOS 15 及更高版本。下载对应芯片的 Apple-Silicon 或 Intel DMG，核对 SHA-256 后打开镜像，将 Wayline 拖入「应用程序」。安装无需开发工具、构建证书或私钥。请通过独立可信渠道核对 SHA-256。安装说明在 DMG 和同版本的外置文本中，内容由[安装模板](../Configuration/DiskImage/Install.txt)生成。

Wayline 使用自签名，未获 Apple Developer ID 签名或公证。系统可能拦截从网上下载的应用或后台服务。确认来源、文件完整性及警告原因后，按 [Apple 的单应用放行说明](https://support.apple.com/zh-cn/102445)操作。请勿关闭 Gatekeeper、移除隔离属性或安装信任根。若明确报告损坏、恶意软件、签名不匹配或管理策略禁止，请停止安装。主应用放行不代表后台服务获准运行。详见[授权与恢复](system-proxy.md#首次安装正式版)。

如果首次拦截发生在打开 DMG 时，先点「完成」，用镜像旁的校验文件核对下载，然后查看「隐私与安全性」是否为这个镜像提供「仍要打开」。复制到「应用程序」后，系统还可能单独评估应用。缺少例外选项时联系发布者或设备管理员。自签名分发无法保证免提示打开。

## 本地自用 DMG

维护者可在可信工作区用当前源码（含未提交的修改）打包。新增的 WaylineCore Go 文件需先列入 Git 清单，详见[源码验证](#源码验证)。先将官方正式版安装到 `/Applications/Wayline.app`，用普通用户运行以下任一命令。首次缺少证书时会引导[迁移正式签名证书](#迁移正式签名证书)，无需修改 GitHub 配置。

```sh
./Scripts/local-dmg.sh            # 只构建本机架构的 DMG 和 .sha256
./Scripts/local-dmg.sh --install  # 构建、验签、备份、覆盖安装并启动
```

首次输入默认 P12 的密码后，在「是否将密码记入本机登录钥匙串？」处按回车或输入 `y`，打包成功后脚本会保存密码。输入 `n` 仅本次使用。两条命令共用本机当前用户的「Wayline Release P12」条目。以后自动读取，若钥匙串无法访问或密码失效，会提示重新输入。macOS 可能要求授权访问钥匙串。

执行 `./Scripts/local-dmg.sh --forget-password` 只清除该密码，保留加密 P12，不打包或安装。请在密码管理器中另存备份。

产物在 `dist/local/`，仅供自用。两条命令都不创建标签或发布版本。本地包沿用已安装应用的签名身份。更新基准取本地 Git 中当前提交可达的最高正式版标签（`v主.次.修订`），构建号取该标签的 `Configuration/CommandLineInfo.plist`。未找到标签时提示并沿用已安装版本。文件名和「关于」单独标注本地构建时间。例如当前提交包含 `v0.3.0`，即使已安装版仍为 0.2.1、工作区已提前升至 0.4.0，本地包也会从 0.3.0 检查官方更新。换证和服务变更仍按原升级规则处理。

覆盖安装会请求正常退出旧应用，可能中断代理。请先保存编辑，无需提前移除服务。Helper 输入与已安装版本对应的本地标签一致时可复用已验证的正式 Helper。安装器只继承原应用已完成的首次设置。系统模式还须确认原服务可复用，启动时复核服务安装标识。新版按[代理启动策略](settings-center.md#代理启动策略)启动。仅 WaylineCore 变化且签名兼容时，由已授权的 Helper [同步内核](system-proxy.md#更新与卸载)，无需重新授权。首次迁移到支持独立更新的 Helper 或 Helper、任务清单不兼容时，安装会停止，请在原应用中选择「设置 → 高级 → 系统服务 → 更多（…）→ 为手动升级移除服务…」。待应用退出后，安装已生成的本地 DMG。新版在重新授权并核验服务后执行所选启动策略。

本地包直接使用正式数据。安装前在 `~/Library/Application Support/WaylineBuild/LocalBackup/` 保留最近一次旧应用和已有的 Wayline 数据目录备份（`Previous-Wayline.zip`、`Previous-Data.zip`）。备份包含敏感信息，请勿分享。若启动失败且新版进程已退出，脚本会尝试换回旧应用并恢复迁移前的首次设置记录。其他数据不会自动回滚。测试不兼容的数据迁移时请使用隔离开发版。

维护脚本时可执行 `./Scripts/test-local-dmg.sh /Applications/Wayline.app`。测试在临时目录中为副本重新签名，使用样例数据和模拟启动回调验证替换、首次设置迁移、回滚和更新判断。在线更新的替换与回滚可用 `./Scripts/test-menu-session.sh --software-update` 隔离验证。

### 迁移正式签名证书

只有需要在新 Mac 上使用正式签名构建本地包的维护者需要迁移。普通开发使用 `./Scripts/build.sh` 自动准备本机开发签名。推送标签触发 GitHub Actions 发布也无需在本机保存正式私钥。

1. 在旧 Mac 的 Finder 按 ⇧⌘G，前往 `~/Library/Application Support/WaylineBuild/official/`。通过可信方式将 `Wayline-Release.p12` 复制到新 Mac 的仓库外目录，也可使用离线备份。密码从单独保管的密码管理器中取用。保留原备份，不要把文件、Base64 内容或密码提交到 Git。
2. 在新 Mac 上完成[开发环境初始化](development.md#新-mac-初始化)，安装与备份证书匹配的官方 Wayline。无需双击 P12 或导入登录钥匙串。
3. 在可信仓库根目录执行 `./Scripts/local-dmg.sh`，需要同时覆盖安装时加 `--install`。首次出现菜单时按回车或输入 `1`，在系统文件选择窗口中选中备份。输入 `2` 查看迁移提示，输入 `3` 退出。
4. 在终端输入原 P12 密码，输入过程不回显，可选择记住密码。脚本通过临时钥匙串核对签名指纹和有效期，并用私钥试签和验签。通过后将加密包保存到新 Mac 的同一默认路径，权限为 `0600`，随后直接继续构建。临时钥匙串随签名流程结束清理，正式签名私钥不会导入登录钥匙串。

取消选择、密码错误、缺少私钥或签名不匹配时，脚本会停止，修正后重新运行即可。已有文件不会被覆盖。若原备份或密码丢失，请先找回原件，勿用 `create-release-identity.sh` 重新生成身份代替迁移。

若希望直接使用外部备份或无法打开文件窗口，可仅为本次命令指定路径。脚本跳过导入菜单，不向默认路径复制文件，也不读取或保存登录钥匙串中的密码。

```sh
WAYLINE_LOCAL_P12="/Volumes/Backup/Wayline-Release.p12" ./Scripts/local-dmg.sh
```

可运行 `./Scripts/test-local-import.sh`，使用一次性证书、隔离钥匙串和模拟文件选择器验证迁移、密码复用、更新和清除。

## 生成和分享

在仓库根目录执行 `./Scripts/dmg.sh`。仅重打包同一批已签名的正式应用时用 `./Scripts/dmg.sh --package-only`，保留各自 `.build/release/<架构>/` 下配套的 `Wayline.app` 和 `WaylineCore-source.tar.gz`。重打包沿用应用内的服务库。两种架构的版本、内核源码、许可、服务库、公钥和预置组必须一致。镜像只读回挂，验证应用、内核和 Helper 的签名、标识、架构，校验内核摘要、许可证、安装说明、数据库与服务库。两份镜像均通过后再写入 `dist/`。

为兼容旧版应用内更新，正式版 DMG 及其校验文件保留构建号，例如 `Wayline-0.4.0-22-Intel.dmg` 和同名的 `.dmg.sha256`。内核源码包及其校验文件、许可证、安装说明和总校验清单统一以 `Wayline-<版本号>-` 开头，省略构建号，例如 `Wayline-0.4.0-Install.txt`。应用的「关于」及复制的版本信息省略构建号。

分享对应架构的 DMG、各自的 .sha256 及安装说明。GitHub Actions 在每份发布草稿中自动列出两种芯片对应的校验命令、首次打开受阻时的处理步骤和本标签的安装指南。手动编辑草稿时请保留这些内容。不要分享工程开发版、签名密钥、Local 或用户数据。整个发布目录的内容校验示例为

```sh
cd dist
shasum -a 256 -c Wayline-0.4.0-SHA256SUMS
```

Wayline 原创内容按 [GPL-3.0-only](../LICENSE) 分发。发布 DMG 时，在同一下载页免费提供与该二进制对应的完整源码，或给出可直接获取该源码的链接。提供对应构建的工程快照（含 Swift 主程序、WaylineKit、Helper、工程配置和构建脚本）、WaylineCore 源码包及所需的依赖源码，保留各组件许可与署名。正式版和本地版 DMG 均不内置源码归档。发布页的 `Wayline-<版本号>-WaylineCore-source.tar.gz` 只覆盖内核及其依赖。分享 DMG 时请一并提供该版本的完整源码入口。见 [GPLv3 第 5、6 节](https://www.gnu.org/licenses/gpl-3.0.html#section6)。

### 正式版内置服务库

[应用发布工作流](../.github/workflows/release.yml)在导入应用签名证书前读取 [service-data](https://github.com/Songzhizong/wayline/tree/service-data) 分支。每次构建锁定一次分支提交，按该提交的 `manifest.json` 选择当前生效的完整包。即使新包已经上传，清单切换前仍使用上个版本。重跑构建会重新取最新提交。可在 **Fetch and verify the service library for both architectures** 步骤查看提交号、修订和 SHA-256。

[服务库脚本](../Scripts/service_library.py)用应用源码中的 [Ed25519 公钥](../Wayline/Resources/Routing/Routing-Keys.txt)验签，再核对格式、文件名、长度、摘要、修订和发布时间。客户端测试读取同一份数据，验证离线初始化和在线同版检查。[构建脚本](../Scripts/build.sh)对每个架构用构建副本中的公钥复验，把原始包写入临时副本的 `Routing/services.json` 后再打包签名。应用发版不需要服务库私钥，也不写回源码或数据分支。

本机运行 `./Scripts/dmg.sh` 或 `./Scripts/build.sh --release` 同样自动获取服务库，需要可访问 GitHub 的 Git 和支持 Ed25519 的 OpenSSL。获取、验签或完整性检查失败，包比源码快照更旧，或缺少预置组引用的服务时，构建停止。先核对网络、清单、应用公钥和预置组，再重新构建。不要用旧包替代。复测见[服务库验收](acceptance.md#服务库验收)。

## Helper 升级核对

`Scripts/dmg.sh` 从 GitHub 最新公开正式版下载两份基准 DMG，兼容带和不带构建号的命名。在候选镜像只读回挂期间，按架构核对发布证书、Helper 与 WaylineCore 各自的标识和签名代码摘要（CDHash）和 launchd 配置。仅重签名可保留相同 CDHash。签名或架构校验失败会中止。仅 Core 的签名代码变化时报告差异，允许独立更新。Helper 签名代码或 launchd 配置变化时继续打包，并在构建日志及 Actions 任务摘要中按架构记录重新授权要求。配置缺失或不可读时中止打包。

要复用本地基准，将上一正式版同一版本、同一构建号的两个 DMG 放入独立目录，用 `WAYLINE_BASELINE_DIR=/path/to/previous ./Scripts/dmg.sh`。此设置只省去基准镜像下载，正式构建仍需获取服务库。

Helper 的正式构建在链接阶段去除调试映射，避免工作目录和对象文件时间影响 Mach-O UUID；开发构建保留调试信息。在不同目录分别构建原始代码和修改订阅代码后的副本，Intel 与 Apple Silicon 的同架构 Helper 均得到相同 CDHash。打包检查已验证只改 launchd 配置也会拦截。

## 身份连续性

本机直接运行 `dmg.sh` 时，[签名脚本](../Scripts/signing.py)首次打包会在当前用户的 `~/Library/Application Support/WaylineBuild/release-identity` 记录发布证书公开指纹。切换开发身份不改变此记录。打包时如有冲突，先核对历史安装包和原证书，再用 `python3 -I Scripts/signing.py --select 原指纹` 恢复。本机自动生成的开发私钥不可导出。不同用户或电脑各有记录，公开指纹无法恢复私钥。云端发布独立使用加密 P12 和指定的公开指纹，临时钥匙串不会读写上述本机身份记录。

确需更换身份时，保留原版并通知接收者先通过旧版恢复网络、移除服务。核对新旧证书指纹，保留旧签名环境和旧版 DMG，按下方首次迁移步骤操作。新证书即便同名也无法继承旧版 Helper 的信任。

若不同签名的新版已经覆盖安装，先按[旧服务移除条件](system-proxy.md#更新与卸载)操作。原安装包的内外安装说明均含旧证书指纹。本机自行构建旧 DMG 时，也可向原构建者核实当时的发布记录 `~/Library/Application Support/WaylineBuild/release-identity`。

没有旧 DMG 时，在装有旧服务的 Mac 上运行 `bash Scripts/retired-service.sh`。工具验证签名及正式服务标识，显示签名叶证书的 40 位指纹，并比对当前用户的历史构建记录。若来自其他机器，向当时的构建者核对。签名中提取的指纹用于识别设备上的二进制，发布者身份需要独立来源佐证。

停止接管、确认网络恢复并停用旧 WaylineHelper 后，可把核实的指纹填入 Build 17 的「移除服务」。也可使用同一工具在终端移除已停止的服务。匹配本机构建记录时运行 `bash Scripts/retired-service.sh --remove`，其他情况下运行 `sudo /bin/bash Scripts/retired-service.sh --remove 已核实的旧证书指纹`。终端移除只清理固定的正式服务文件，保留 GUI、登录项与个人数据。恢复记录仍在时参见[独立应急恢复](system-proxy.md#独立应急恢复)。

## 源码验证

正式构建为每种架构生成独立源码包，将其 SHA-256 写入签名应用的 `Contents/Resources/WaylineCore-source.sha256`。打包时比较两份归档和应用内的摘要，并核对归档中的许可证、编译说明和 GeoIP 数据库。仅发布一份匹配的归档及其 `.sha256`。本地自用包不复制或发布源码归档。两类应用都保留 GPL 正文、内核编译说明、Go 和第三方依赖的许可及署名。

正式版「关于 → 开源许可」可下载本版内核源码。开发版与本地版提供项目仓库入口，仓库内容可能与本地修改不同。下载对应版本的源码包及其校验文件后，在下载目录执行 `shasum -a 256 -c Wayline-<版本号>-WaylineCore-source.tar.gz.sha256`，用实际版本号替换占位符。可将摘要与应用内的 `WaylineCore-source.sha256` 比对。

正式版使用 [source.py](../WaylineCore/source.py) 准备干净目录，复制 Git 清单中的当前 Go 源码，校验 Go 依赖并导出 vendor。脚本按 `PATCHES` 顺序逐项核对源码摘要并应用补丁，加入许可证和 GeoIP 测试数据，再用其中的 [compile.sh](../WaylineCore/compile.sh) 构建。Go 运行时许可随仓库的 [Go-LICENSE](../WaylineCore/Go-LICENSE) 一起维护，升级 Go 时核对上游许可。私钥不参与源码生成。解压源码包后，在 WaylineCore-source/WaylineCore 目录按 SOURCE.txt 构建。预装 Go 1.27.5 与 Apple Command Line Tools 后可禁用依赖下载。

```sh
export GOWORK=off GOPROXY=off
go test -count=1 -mod=vendor .
./compile.sh arm64
./compile.sh x86_64
```

日常 TUN 由签名服务启动受保护的内核，经托管入口启用原生监听。正式版不开放开发实验命令。开发版构建脚本使用 `wayline_debug` 标签启用实验入口，并改为只校验开发服务。可用 `go test -mod=vendor -tags wayline_debug .` 离线检查开发版命令范围。

两次编译输出同名文件。首个二进制需单独保留时，在第二次编译前改名。发布者的签名、时间和机器环境会影响文件字节，校验分发文件以发布时的 SHA-256 为准。

### 源码独立分发体积对比

在 Apple Silicon Mac 上用临时签名和相同的 UDZO 压缩参数对照打包。正式版每个架构使用同一批编译的二进制，本地版使用同一份 0.3.0 自用应用副本。对照组内置源码归档，新包改为保留许可和署名。下表为 DMG 文件大小，1 MB 为 1,000,000 字节，降幅按原始字节数计算。

| 镜像 | 内置源码 | 独立分发 | 降幅 |
| --- | ---: | ---: | ---: |
| 正式版 Apple Silicon | 70.15 MB | 47.46 MB | 32.3% |
| 正式版 Intel | 74.28 MB | 51.61 MB | 30.5% |
| 本地版 Apple Silicon | 70.15 MB | 47.46 MB | 32.3% |

两种架构的独立归档逐字节一致。禁用依赖下载后，从归档复编的两份内核与各自签名内核的 Go Build ID 一致。将两份归档同时换成不匹配的内容时，重打包因摘要不符停止。此对比未执行云端发布。

## 第二台 Mac 验收

在未导入发布证书、未安装 Wayline 的机器上通过实际下载渠道获取镜像，保留隔离属性。记录 macOS 版本、芯片、版本号、下载渠道、每一步结果与脱敏错误。下表是验收条件，不代表已通过。

| 场景 | 验收条件 |
| --- | --- |
| 下载和复制 | SHA-256 正确。按说明拖入「应用程序」并推出 DMG。可在核实后使用系统提供的单应用例外。记录实际警告及步骤 |
| 无服务启动 | 跳过服务后导入合成测试配置，可使用本地代理。确认系统代理未改变 |
| 首次授权 | 管理员确认安装后，系统服务显示已连接。受限时记录后台权限状态，不反复授权 |
| 接管和恢复 | 在无其他代理冲突的独立测试环境记录原设置。启用系统代理并验证 HTTP、HTTPS 实际命中和出口，停止及退出后核对原设置已恢复 |
| 同签名升级 | 仅重新签名 Helper 时，正常退出并覆盖安装，确认服务连接、安装 UUID 保留且未请求管理员授权。仅 Core 代码变化时用本地安装和在线升级分别核对服务 UUID 不变、新内核生效与失败回滚。Helper 不兼容时，手动升级前先在原版选择「为手动升级移除服务…」，覆盖安装后重新授权 |
| 卸载 | 应用内卸载后核对系统任务、进程、恢复状态和保留数据。可用 [check-uninstall.sh](../Scripts/check-uninstall.sh) 只读检查 |

维护者还可在可信的脚本副本所在目录运行以下只读核验，不依赖发布机的钥匙串。用独立核实的 40 位证书指纹替换占位符，Intel 目标改为 x86_64。通过此检查不能替代 Gatekeeper 和服务授权实测。

```sh
./Scripts/verify-release.sh /Applications/Wayline.app 证书指纹 arm64
```

## Build 12 本机记录

在 Intel Mac、macOS 15.7.7、Swift 6.2.4 和 Go 1.27.5 上完成两种架构的正式构建和 DMG 只读回挂检查。解压后禁用 Go 模块下载，两种架构均编译成功，Go 测试通过。两份应用内的源码归档与测试归档逐字节一致。正式 Intel 内核通过合成规则离线 check。工程开发版已重启并核对版本、开源许可内容和 Esc 关闭。未在另一台 Mac 上测试下载隔离、首次放行、安装授权、系统代理接管恢复、升级或卸载，未运行 Apple Silicon 版。

## GitHub Release 与在线升级

本节仅适用于 Wayline 应用。[服务库](requirements/service-library.md#数据维护与上线)使用独立的 `Service library` 工作流和 Ed25519 签名，更新 `service-data` 分支，不创建应用标签、DMG 或 GitHub Release。

### 一次性配置

[发布工作流](../.github/workflows/release.yml)由新版本标签自动触发，也可手动启动，使用 GitHub 标准 macOS 托管机打包，在独立 Ubuntu 任务中创建草稿。公开仓库的[标准托管机运行时间免费](https://docs.github.com/en/billing/concepts/product-billing/github-actions)。无需自托管 Runner 或 Apple 开发者会员。仅发布维护者需要以下配置。贡献者照常执行 `./Scripts/build.sh`。

1. 在可信 Mac 的仓库根目录运行 `./Scripts/create-release-identity.sh` **一次**。在密码管理器中生成并保存至少 24 位的随机英文字母和数字组合，在终端输入两次。脚本在仓库外生成十年期自签名证书与加密私钥包，拒绝覆盖已有文件。把 P12 另做离线备份，与密码分开保管。记录输出中等号后的 40 位大写指纹。
2. 在仓库 Settings → Actions → General 启用 Actions，允许 GitHub 官方 Actions。默认令牌保留只读，工作流仅在创建草稿的任务申请 `contents: write`。先保护默认分支，再到 Settings → Rules → Rulesets → New tag ruleset，目标标签模式填 `v*`，启用 Restrict creations、Restrict updates 和 Restrict deletions。Bypass list 仅允许可信发布维护者（单人仓库可选 Repository admin），Enforcement status 设为 Active。审查所有将运行的构建脚本、依赖和工作流。
3. 在 Settings → Environments 新建或修改 `release-signing`。在 Deployment branches and tags 选择 Selected branches and tags，保留 Branch 规则 `main`，另外通过 Add deployment branch or tag rule 添加 **Tag** 规则 `v*`。确认显示一条分支规则和一条标签规则。不要放行 PR。启用 Required reviewers，选择发布维护者。单人维护且自己审批时保留允许自审。多人维护时建议独立审批。不要把发布密钥放在普通仓库变量或 PR 工作流里。参见 [GitHub 环境保护](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments)。
4. 在该环境配置下表四项。旧指纹仅首次换证使用。核对本机记录与已发布安装说明一致。已有旧环境时先确认新工作流已在受保护的默认分支生效，再放入秘密。

| 类型 | 名称 | 内容 |
| --- | --- | --- |
| Environment secret | `WAYLINE_SIGNING_P12` | 加密 P12 的单行 Base64 |
| Environment secret | `WAYLINE_SIGNING_PASSWORD` | 创建 P12 时输入的密码 |
| Environment variable | `WAYLINE_RELEASE_FINGERPRINT` | 新证书公开指纹 |
| Environment variable | `WAYLINE_PREVIOUS_FINGERPRINT` | 上一公开正式版的旧证书指纹 |

在原发布 Mac 上可用以下命令分别复制旧指纹和加密包。先粘贴旧指纹，再执行括号内的整段命令复制加密包。使用可信设备，避免同步剪贴板或记录剪贴板历史。最后一行清空剪贴板。不要把密码或 Base64 写入命令、日志或聊天。

```bash
dir="$HOME/Library/Application Support/WaylineBuild"
tr -d '[:space:]' < "$dir/release-identity" | pbcopy
(
  set -eo pipefail
  encoded="$(/usr/bin/base64 < "$HOME/Library/Application Support/WaylineBuild/official/Wayline-Release.p12" | tr -d '[:space:]')"
  test -n "$encoded"
  printf '%s' "$encoded" | pbcopy
)
pbcopy < /dev/null
```

使用已登录且确认目标仓库的 GitHub CLI 时，也可用 `/usr/bin/base64 < "$dir/official/Wayline-Release.p12" | gh secret set WAYLINE_SIGNING_P12 --env release-signing` 直接传入加密包。密码用 `gh secret set WAYLINE_SIGNING_PASSWORD --env release-signing` 交互输入。

### 运行发布

使用 [Wayline 发布 Skill](../.agents/skills/wayline-release/SKILL.md) 或手动发布时，均按[需求核对与归档](../.agents/skills/wayline-release/SKILL.md#需求核对与归档)检查目标版本，正式公开后再归档。打标签前把面向用户的变更写入 `docs/releases/<版本号>.md`（如 `docs/releases/0.1.7.md`），随发布提交交付。流水线读取标签对应的正文，保留升级提示和安装说明。缺少正文时回退到 GitHub 自动生成的说明。已创建的草稿需单独编辑，修改文稿无需移动旧标签。

1. 仅在准备正式发布时运行 `python3 -I Scripts/release-baseline.py --prepare 0.4.0`（将示例替换为目标版本）。脚本查询 GitHub 最新公开稳定版，直接读取该标签下 `Configuration/CommandLineInfo.plist` 的 `CFBundleVersion`，加一后与目标版本同步写入 `Configuration/Base.xcconfig` 和 `Configuration/CommandLineInfo.plist`。同一发布基准下重复执行结果相同。将两份配置随发布准备一起提交。开发、本地 DMG、双架构打包和流水线重试均不递增。签名流水线从同一来源复查目标版本高于上一正式版且构建号恰好加一。准备和复查均不从 DMG 文件名推算构建号。先把发布代码合入默认分支，然后在对应提交上创建并单独推送标签，例如 `git tag v0.1.6` 和 `git push origin refs/tags/v0.1.6`。新建三段数字版本标签自动触发。分支推送、预发布标签、删除或强制移动标签不会启动签名。预检核对版本、标签指向和默认分支历史，审批前在摘要显示提交及换证状态。
2. **仅 v0.1.6 自动换证**。要求上一正式版为 0.1.5 Build 17。旧 DMG 和旧 Helper 必须符合旧指纹，新包必须符合不同的新指纹。后续版本忽略旧指纹。标签触发和手动运行使用相同的服务检查，无需预判 Helper 是否变化。失败时可直接重跑原工作流，无需重推标签。
3. 核对提交、标签和工作流后批准环境部署。工作流从 go.mod 选择 Go，获取并验签[正式版内置服务库](#正式版内置服务库)，运行测试，把证书导入临时钥匙串，构建并回挂两个镜像、校验更新包，退出时删除临时钥匙串。只有选定的安装包、校验文件、说明、内核源码包及许可进入发布任务。任务再次检查标签、总清单和内核源码包摘要，创建附有本版工程与内核源码链接的草稿，不覆盖已有版本。常规发布根据两种架构的实际检查结果自动添加系统服务重新授权提示，只有一种架构受影响时会注明机型。两种架构均可沿用授权时不添加提示。
4. 检查 Release 草稿及源码入口后手动发布为最新正式版。换证版需明确提示使用旧证书的用户先在旧版恢复网络、移除服务，再手动安装并重新授权。旧客户端不能跨证书自动更新，后续直接跳过迁移版本的用户也需手动安装。确认新版本已成为最新正式版后，删除环境变量 `WAYLINE_PREVIOUS_FINGERPRINT`，保留原始备份。此后换电脑只需有相应 GitHub 权限。

本地可运行 `./Scripts/test-release-signing.sh` 以一次性证书测试导入、错误指纹拦截、实际签名及清理。此测试不使用正式秘密。云端配置和真实跨版本安装需另行验证。

### 在线升级

从「设置 → 关于 → 检查更新」查询最新公开正式版。安装在 /Applications 的正式版可下载与芯片匹配的 DMG，核对发布签名、版本和架构。客户端同时识别 `Wayline-<版本>-<构建号>-<芯片>.dmg` 和 `Wayline-<版本>-<芯片>.dmg`。文件名含构建号时还须与包内构建号一致。同一架构匹配多个镜像时只提示新版本，不自动选包。默认手动检查并确认下载，可独立开启每日自动检查，沿用旧版自动更新开关的设置。后台发现更新只在侧栏和菜单栏提示，点击更新或重试时重新查询最新正式版，下载适用的安装包并共享进度。[侧栏设置行右侧](design/sidebar-update.jpg)的下载按钮会变为进度圆环，悬停可取消下载。验证完成后点击实心圆形按钮确认重启安装。已验证的安装包缓存在本机，重新打开应用可继续安装。等待安装期间仍按设置检查。点击重启更新时再次查询，有新包则提示下载，查询失败时可确认使用缓存包。仅在用户选择「重启并更新」并确认后复验安装包、备份当前应用、恢复网络、原子替换并重启。从 0.1.2 发起在线升级时，若已安装的 Helper 与新版各架构签名代码及任务配置一致，会保留原服务和授权。当前版本在停止内核前记录运行类型，重启后遵循[代理启动策略](settings-center.md#代理启动策略)。只有「恢复上次状态」使用升级前的运行类型。服务标识仅用于核验，不会强制开启系统代理。旧版发起更新时只能使用旧版实际保存的退出记录。当前版本可通过兼容的 Helper 独立更新已验签的 WaylineCore。Helper 或任务配置不兼容时注销旧服务并标记需要重新授权。新版在授权和服务核验通过后执行同一启动策略，无需再重启。0.1.1 发起的升级沿用该旧版的注销流程。应用目录需允许当前用户替换文件，否则从发布页下载并使用 Finder 安装。首次从尚无在线安装功能的旧版升级时也需要手动安装。工程开发版只查询版本。更新链路尚待真实 GitHub Release 和两台目标架构的 Mac 联测。

## Build 13 本机记录

0.1.1 的两份 DMG 已在 Intel Mac 上构建、回挂并核对 SHA-256。应用的镜像提取逻辑已用两种架构的签名包验证，并拒绝错误的镜像身份、应用身份及版本标签。隔离应用已验证备份、原子替换与旧进程退出后重新启动。在中英文隔离窗口中，从检查更新进入安装确认。尚未发布线上版本，未对真实安装执行服务注销和跨版本覆盖升级。

## Build 14 本机记录

0.1.2 的两种架构 DMG 已在 Intel Mac 上回挂、验签并通过更新镜像测试。用本机受保护的服务和隔离的候选副本只读验证了 Helper 一致时识别原安装、启动配置变化时拒绝复用。隔离应用验证了替换后的首次设置记录和带服务 UUID 的重启交接。启动策略测试覆盖正常退出且先前接管、先前已停止和上次异常退出。未在这台 Mac 的实际接管会话中覆盖安装。

## Build 15 本机记录

0.1.3 的 Intel 和 Apple Silicon 镜像已在 Intel Mac 上构建、回挂验签并通过更新镜像测试。两种架构的 Helper 签名代码均与 0.1.2 同架构正式包不同，launchd 配置相同。从 0.1.2 在线升级且使用系统代理时，需要重新授权服务。
