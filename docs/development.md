# 本地开发与验证

## 新 Mac 初始化

仓库包含[实验源码](../Experiments/README.md)和[研究记录](research/README.md)，不依赖同级目录、原对话或之前设备的产物。使用普通用户，在非同步、本机可写的目录克隆。正式应用所用的用户订阅、代理密码和服务批准均不会随 Git 迁移。

1. 在 macOS 15+ 安装 Command Line Tools 或完整 Xcode。用 `xcode-select -p`、`xcrun --sdk macosx --show-sdk-version`、`swift --version` 和 `uname -m` 记录环境。Swift 6 即可开始[只读网络实验](../Experiments/Network/README.md)。
2. 首次运行 `./Scripts/build.sh` 会自动准备[本地代码签名](#本地代码签名)。不要从仓库导入私钥。重新构建后验证双向签名，旧机器的系统批准不可复用。需要在新 Mac 上构建正式签名的本地 DMG 时，按[证书迁移引导](distribution.md#迁移正式签名证书)操作。
3. 构建正式内核需要 Go。DNS 和出站实验还需要 Python 3、clang、sandbox-exec，实验精确锁定 Go 1.27.5 和 mihomo v1.19.36。用 `go version`、`python3 --version` 核对。仅需 Swift 观察或 XPC 时可跳过 Go 实验。
4. 在仓库根目录按需运行下列命令。首次准备依赖可能联网，受限环境请在实验前准备可信模块缓存。依赖校验失败时先排查缓存和工具版本，不放宽回环沙箱。

```sh
(cd Experiments/Network/GoProbe && export GOWORK=off GOTOOLCHAIN=local && go mod download && go mod verify)
./Experiments/Network/Phase3/verify.sh
(cd Experiments/Network/GoProbe && ./build.sh && python3 -I suite.py quick)
./Experiments/Helper/Scripts/test-local.sh
```

正常结果包括 TCP 回环对照通过、DNS 短测 56/56 和 PASS stage B。长测、真实 VPN 切换及[特权登记](../Experiments/Helper/StageC/README.md)是独立步骤。上述命令不会注册系统服务，不要求填写真实目标。若系统缺少 sandbox-exec，停止依赖该隔离的实验。

## 规则校验

修改 [AI 约定](../AGENTS.md#规则维护)、项目 Skill 或相关文档路径和标题后，在仓库根目录运行 `python3 Scripts/check-ai-rules.py`。使用 Python 3.9+ 和 PyYAML。缺少依赖时可在仓库外的 Python 虚拟环境中运行 `python3 -m pip install PyYAML`。应用构建和包测试不依赖这一步。

[校验脚本](../Scripts/check-ai-rules.py)只读检查 Skill 入口、名称、描述和界面配置，扫描 AGENTS.md、项目 Skill 与 docs 下 Markdown 的本地行内链接和常用标题锚点。发现问题时返回非零状态。脚本不访问外部网址，也不判断规则语义。

调整触发条件时用正反例走读。例如“复查修复是否引入回归”进入代码评审，“修改设置默认值”只走对应开发验证，“写提交消息”仅拟稿。检查授权边界、读取范围和停止条件，避免附带其他任务。

## 命令行

[自签名分发与验收](distribution.md)使用 `./Scripts/dmg.sh`，分别输出 Apple Silicon 和 Intel 拖拽安装镜像。首次打包通过 python3 和 pip 将 Finder 布局依赖 ds_store 和 mac_alias 安装到工程 .build/dmg-tools。打包仅挂载临时磁盘，不操作 Finder 或安装应用。只构建正式应用可用 `./Scripts/build.sh --release`，可追加 `arm64` 或 `x86_64` 单独构建。调试版执行 `open -n .build/Wayline.app --args -SetupPreview` 可在隔离环境体验设置向导。见[首次安装正式版](system-proxy.md#首次安装正式版)。常规开发构建仍使用工程内的 Local 数据。

正式版构建自动获取并验签[最新生效的服务库](distribution.md#正式版内置服务库)。本机若默认使用 LibreSSL，可在安装 Homebrew 的 `openssl@3` 后用 `PATH="$(brew --prefix openssl@3)/bin:$PATH" ./Scripts/build.sh --release`。开发构建、Xcode 和本地自用 DMG 使用[仓库快照](../Wayline/Resources/Routing/services.json)，无需联网获取服务库。

[系统代理与 WaylineHelper](system-proxy.md)包含独立恢复、安装、更新、卸载和实机验收说明。普通构建与回归不注册服务或写入系统代理。`./Scripts/test-approval.sh` 静态检查后台检测边界和服务清单，`./Scripts/test-uninstall.sh` 在临时目录检查卸载保护。两者均不代替实机授权、退出和立即重装。构建后运行 `./Scripts/test-update-archive.sh` 可在临时目录验证更新备份和失败保护。

使用 Swift 6 工具链和 macOS SDK。在根目录执行 `./Scripts/test.sh` 测试本地包。独立命令行工具需要显式指定 Testing 框架路径，脚本会自动处理。执行 `./Scripts/build.sh` 按本机架构构建主程序、Helper 和 WaylineCore。需要验证两种架构时，执行 `./Scripts/build.sh --universal` 生成 Universal 2 开发版。两种命令均验证本地签名并输出到 `.build/Wayline.app`。运行 `open .build/Wayline.app`。首次运行需要等待系统模块缓存生成。

开发构建使用 SwiftPM 增量编译主应用，在 `.build/debug-app/` 中保留源码快照和各架构的编译产物。默认构建与 `--universal` 共用相同架构的缓存。首次按架构编译后，修改 Swift 文件会重编该文件及受影响的依赖方，再链接、打包并签名。开发打包在 `.build/debug-packaging/` 中按架构缓存已签名的 WaylineCore（含 GeoIP 和摘要）及 Helper，各架构共用静态资源。开发内核关闭 Go 的 Git 版本戳，主应用的修改不会触发内核重建。Helper 缓存保守地覆盖 WaylineKit 的整个 Sources 目录和包清单。脚本核对输入内容、构建环境和缓存产物，签名身份也参与内核与 Helper 的缓存判断。缺失、损坏或输入变化时重新生成对应部分。外层应用每次重新签名、校验并原子替换。正式构建使用 SwiftPM 构建 WaylineStandalone 静态库，再用 swiftc 编译并链接应用。首次构建或测试需要获取锁定版本的 Yams。构建脚本覆盖当前 Swift 源码和应用元数据。它不处理 Xcode Preview、资源目录编译和发行签名。新增图片、第三方依赖或服务时需复核构建路径。

### 本地代码签名

维护者使用正式签名覆盖安装时，见[本地自用 DMG](distribution.md#本地自用-dmg)。

运行 `./Scripts/build.sh` 时，[签名脚本](../Scripts/signing.py)优先复用本机的 `Wayline Local Code Signing`。没有同名证书、身份或历史指纹时，自动用系统 LibreSSL 创建十年期自签名代码签名证书，导入登录钥匙串。允许 codesign 使用私钥，无需设置系统根信任。首次使用时 macOS 可能要求授权。仅公开指纹保存在 `~/Library/Application Support/WaylineBuild/identity`，不同工作副本共用。应用、内核和 Helper 按指纹签名并校验。构建在临时目录完成，校验通过后才替换目标应用。建议用 `./Scripts/build.sh && open .build/Wayline.app` 避免失败后启动旧版。

- 多个同名身份且未记录指纹时，按提示运行 `python3 -I Scripts/signing.py --select 指纹`，再重新构建。已记录的身份缺失、失效或缺少私钥时会停止。先确认登录钥匙串已解锁、系统时间正确，必要时在「钥匙串访问」中恢复身份或创建同名自签名代码签名证书并显式选择。更换身份后，原 Helper 可能需要移除并重新安装。
- 开发版应用和内核标识分别为 `local.wayline.app.dev` 和 `local.wayline.core.dev`，正式版去掉 `.dev`。用 `codesign -d -r- .build/Wayline.app` 检查应用标识和证书指纹。Xcode 主目标仍按名称找证书，首次使用前先运行命令行构建，多身份时为 Xcode 显式指定相同的 CODE_SIGN_IDENTITY 指纹。
- 用 `python3 -IB Tests/test_signing.py` 做隔离测试，不访问钥匙串。

### 独立 Command Line Tools 兼容性

- macOS 27.3 SDK 声明了 `State` 宏，本机独立工具链缺少对应的 SwiftUIMacros 插件。视图使用 [@ViewState](../Wayline/DesignSystem/ViewState.swift) 显式选择 SwiftUI.State 属性包装器，可直接运行默认构建脚本。
- Swift 6.4.4 的默认 Swift Build 在本机初始化时报告属性列表解析错误。测试和构建脚本仅在独立 Swift 6.4.x 工具链下选择已弃用的 native 构建引擎。完整 Xcode 和其他版本沿用默认引擎。

## 界面本地化

- **交付范围。** 新增或修改页面、弹窗和菜单时，同步维护简体中文和英文，覆盖按钮、占位文字、空状态、错误提示、工具提示和辅助功能标签。用户命名的节点、配置名称等按原样显示。应用默认跟随 macOS 语言偏好。
- **选表与 key。** 在[资源目录](../Wayline/Resources/)按功能维护 String Catalog，每张表包含两种语言。通用文案放在 [Localizable.xcstrings](../Wayline/Resources/Localizable.xcstrings)，功能专属文案在调用点指定表名，如 `Text("DNS 诊断", tableName: "DNS")`。简单文案用原文作 key，同词异义或措辞易变的文案使用稳定的语义 key，并给出英文默认值和翻译备注。包含变量的句子整体翻译，核对两种语言的占位符类型和数量。
- **更新与清理。** 调整语义 key 对应的措辞时，沿用该 key 并复核两种译文。替换原文 key、移表或删除功能时，检查主应用、WaylineKit 和测试中的旧表名与 key，也检查枚举原值、设置搜索、日志事件及历史记录回读等动态入口。Xcode 的 Stale 标记可作为排查线索。确认最后一个使用者已移除后，在同一次变更删除旧表中的整个条目及其译文。仍用于运行时查找的动态 key 在 Catalog 中标记为手动管理。
- **验收。** 修改 Catalog 后运行 `./Scripts/test.sh --filter interfaceTranslationsShareKeysAndFormatArguments` 核对双语条目和格式参数。按[分级验证](../AGENTS.md#分级验证)选择界面检查范围。新界面或可能影响翻译查找、换行、截断的改动，用隔离预览分别传入 `-AppleLanguages '(en)'` 和 `-AppleLanguages '(zh-Hans)'`，检查相关路径、窄窗口显示和原始 key 泄漏。

完整 Xcode 使用原生 Catalog 编译器。仅安装 Command Line Tools 时，构建脚本将普通字符串编译为各语言的资源表。引入复数变体或 substitutions 时，同步扩展命令行编译和校验。

## 真实本地代理

见[运行边界与独立验收](local-runtime.md)。`./Scripts/test-runtime.sh --stress` 与包测试分开，使用合成回环流量。配置集成已含完整 Swift 包测试，压力已含普通运行。竞态和原生全矩阵单独执行，见[回环入口及宿主差异](../Tests/Runtime/README.md)。旧模拟交互验收使用隔离预览。

## 运行配置离线校验

在仓库根目录执行 `./Scripts/test-configuration.sh`。需要上述本地签名身份及 [go.mod](../WaylineCore/go.mod) 对应的 Go 工具链。首次准备依赖时需要下载模块，缓存齐全后可加 `GOPROXY=off`。脚本构建独立的 Universal 2 [WaylineCore](../WaylineCore/build.sh)，运行禁网 Go 测试和 Swift 测试，使用虚构输入检查三种模式。普通 `./Scripts/test.sh` 不要求安装 Go，跳过依赖已签名内核的用例。

可附加一个参数，即解压后的同版官方 macOS 二进制路径。脚本核对受支持的发布文件摘要，用 `-t -f -` 对照三份生成配置和独立正负样例。不要使用真实订阅。官方程序只在开发回归中使用，应用只嵌入 WaylineCore。

Swift 6.2 及以上使用 Swift Testing 独立进程验证子进程启动期间的文件锁释放，避免阻塞其他并行用例。完成本机构建后，可单独运行 `WAYLINE_CHECK_BUILD="$PWD/.build/Wayline.app/Contents/Helpers" ./Scripts/test.sh --filter DuringSpawn`，覆盖存储、迁移、目录锁和已签名内核退出后立即重启。

- [MihomoCompiler](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoCompiler.swift) 接收组合结果、对应来源文档、个人库、已保存设置、本次目标和按需提供的认证信息（与当前 credentialID 配对）。候选 YAML 含敏感值，仅保留在内存。通过 `rules` 和 `subrules` 反查来源，配置行索引再查 `sourcePositions` 获取覆写区块及原始偏移。映射只适用于同一候选版本。
- 集合与规则集按[配置兼容性](local-runtime.md#配置兼容性)准备，离线检查不下载或读取外部内容。域名和 IP 范围规则集支持原生 MRS。缺库条件交给原生解析，外部规则集可能只加载部分条目或发布零条。无法解析的筛选及显式 DNS 劫持仍受限。TUN 自动 DNS 目前显式清空劫持列表。系统代理例外留给系统层。
- 个人代理规则、本地和覆写规则指定的代理、显式跨来源绑定及代理兜底生成防止 UDP 跳过指定出口的拒绝保护。保留普通订阅自身的匹配语义。无法保证指定出口保护的子规则会阻止编译。集合展开后默认成员重名时要求按身份手选。真实流量、DNS 及接口行为仍需单独实测。
- [CoreChecker](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/CoreChecker.swift) 校验主内核候选、查询地区或验证国家数据库时，优先使用已安装的受保护程序。每次核对固定路径、属主、权限和应用内置的 SHA-256 摘要。未安装或不匹配时，在私有目录创建随包程序的副本并核对摘要。两条路径都以普通用户身份使用独立工作目录，通过系统 `sandbox-exec` 禁网、禁止读取用户主目录并限制文件写入，随后运行一次 `WaylineCore check` 或 `WaylineCore countries`。缺少隔离能力时检查失败。标准输入分别接收候选 YAML 或地址列表，标准输出为版本化 JSON。单独手动执行 Go 命令不包含外层系统沙箱，验收请使用上述脚本。Go 侧要求主规则唯一末尾 MATCH、代理兜底前配套的 UDP 目标与拒绝规则，以及组的显式安全空组回退。校验结果不代表已经运行或出口可用。

## Xcode

使用支持当前 SDK 和 Swift 6 的完整 Xcode 打开 Wayline.xcodeproj。Debug 构建当前架构，Release 构建双架构。共享 Scheme 运行应用。包测试可独立通过 Scripts/test.sh 执行。

```sh
xcodebuild -project Wayline.xcodeproj -scheme Wayline -configuration Debug -destination 'platform=macOS' build
```

## 业务数据与迁移

- 命令行与 Xcode Debug 使用工程内已忽略的 `Local/`，Release 使用 `~/Library/Application Support/Wayline/`。旧 Demo 收藏不自动迁移。
- 开发版与正式版均使用本地明文文件。目录权限为 `0700`，业务文件为 `0600`。同一账户下有读取权限的程序可看到订阅链接及凭据，请勿上传数据目录。迁移设备建议全选并启用密码加密。第 3 版数据备份支持 ZIP 和加密包，兼容读取第 1、2 版加密备份。
- `Data/subscriptions.json` 保存来源清单，`Data/favorites.json` 保存节点收藏，`Data/personal.json` 保存个人服务器、链接、代理链和策略组，`Data/personal-rules.json` 保存有序分流规则（见[迁移与一致性](configuration-and-proxies.md#分流规则与默认分流)），`Credentials/<UUID>.json` 保存代理认证。每个 `Subscriptions/<来源 UUID>/` 下的 `source.json` 保存地址，远程原文为 `<版本 UUID>.yaml`，本地副本为含 YAML 字符串及资源关联的 `<版本 UUID>.json`，覆写为 `overrides.json`。更新失败保留上次成功版本。
- 首次启动由签名主应用在加载会话前执行[迁移](../Packages/WaylineKit/Sources/WaylinePersistence/StorageMigration.swift)。旧版链接、来源密钥、个人库密钥和当前代理认证按需逐项读取，系统可能要求授权。旧索引可重建。迁移验证原文、覆写和认证，回读新文件，最后写入 `Data/storage-v2`。保留此标记，后续启动跳过旧版读取。遇到数据冲突或读取失败会停止启动并允许重试。
- 原钥匙串条目保持不变。迁移时在 `Recovery/BeforeFileStorage/` 保留当时的清单、设置、状态及原始加密数据。此副本仍依赖原钥匙串，删除来源不会清理该历史副本。需要回退时退出应用，另存当前数据，再用该副本在独立目录恢复旧版。勿让新旧应用同时写入同一目录。

## 验收入口

- [应用验收清单](acceptance.md)覆盖界面、配置来源、个人代理与规则、连接、菜单栏和日志。其中[真实订阅验收](acceptance.md#真实订阅验收)与隔离预览分开执行。
- [本地代理](local-runtime.md#开发验收)验证内核转发与恢复。[系统代理](system-proxy.md#验收入口)另行验证服务与系统网络变更。
- [研究记录](research/README.md)保留不同版本的实测结果与验证限制。
