# Mihomo 集成阶段 0 实测记录

[阶段 2 复验与交接](#阶段-2-复验与交接) · [阶段 1 复验与交接](#阶段-1-复验与交接) · [调整计划](../requirements/mihomo-integration-plan.md) · [回归矩阵](../requirements/mihomo-integration-plan.md#核心回归矩阵) · [旧断言取舍](#旧断言取舍) · [分阶段复验入口](#分阶段复验入口)

生产基线为 `main` 的 `278c17c916316363ae48d0bd1b1143c808c1c1f1`。审查时尚未提交的集合下载、重定向和 IPv6 预览修改已包含在该版本。阶段 0 仅增加测试和文档，下面的结果保留为历史对照。

**20 项中有 15 项与目标存在差异**，涉及 T01～T09、T11～T16。T10、T17～T20 在本轮样例中满足保留要求。编号按场景计数，同一原因可以影响多个场景。阶段 4 另有一组 HTTP 离线检查，单独计数。

## 复现环境和判定

在仓库根目录用普通用户运行。实测环境为 macOS 15.7.7、x86_64、Swift 6.2.4、Go 1.27.5、Python 3.12。需要本机 Swift 工具链、SwiftPM 依赖、已缓存的 Go 模块和 `sandbox-exec`。脚本关闭 Go 工作区和模块代理，Python 需启用断言。

```sh
git status --short
git rev-parse HEAD
./Scripts/test-mihomo-baseline.sh
./Scripts/test-mihomo-baseline.sh --require T10 T17 T18 T19 T20
```

[脚本](../../Scripts/test-mihomo-baseline.sh)每次构建并执行完整矩阵。以当前工作区为准，输出中的提交号不包含未提交差异。基线脚本及样例是在上述生产提交之后添加的。需要重建历史对照时，在独立工作目录使用该生产版本，带上阶段 0 版本的脚本、[驱动](../../Tests/Runtime/mihomo_baseline.py)、[原生入口](../../Tests/Runtime/native.go)、[Swift 样例](../../Tests/RuntimeFixture.swift)和[回环工具](../../Tests/Runtime/run.py)。日常复验直接与下表比较。

- `PASS` 表示命中目标，`GAP` 表示精确命中已记录差异。默认允许后者。原生对照变化、意外结果、必要用例遗漏或进程异常均失败。子场景共用编号，任一子场景仍有差异就保留该编号。
- `--require` 要求列出的编号全部达标。修复后同步移除对应旧结果的容许分支，使普通运行也能拦住回归。若真实错误的报告环节因迁移改变，先核实可观察行为，再调整相应断言。
- 原生侧从 [go.mod](../../WaylineCore/go.mod) 锁定的 Mihomo v1.19.36 模块用 `-mod=readonly` 构建，直接调用 `config.Parse` 和需要时的 `executor.ApplyConfig`。不使用 Wayline 的 vendor 补丁，也未对照发行版 CLI。
- Wayline 侧走真实的配置组合、临时 `SubscriptionFiles` 注册和资源准备、`MihomoCompiler` 及普通 `-mod=vendor` Core。离线检查及文件预览禁网，运行对照限制在回环与 Unix Socket。原生侧与 Wayline 侧各用独立临时目录，使用相同合成数据和受控服务。测速标签构建的结果单列。
- 运行用例通过随机载荷和受控 SOCKS 服务收包识别实际出口 A、B。仅检查配置时不推断实际建连。未接管系统代理、DNS 或 TUN，未使用真实订阅。未验证应用界面、真实 WireGuard 隧道、另一架构和 Swift 启动后全部核验路径。

## 配置与代理集合

| 编号 | 最小变化及对照 | 基线实测 |
| --- | --- | --- |
| T01 | 合法 WireGuard 节点显式设置 `remote-dns-resolve: false` | 原生解析通过，普通 Core 返回 `offline_unsupported/proxies` |
| T02 | 同一节点改为 `true`，设置协议自身的 `dns` | 原生通过，Core 同 T01 |
| T03 | HTTP 节点加 `routing-mark: 25` | 原生通过，Core 同 T01 |
| T04 | `url-test` 地址分别使用回环、私有 IPv4、单标签主机和 `.local` | 原生四项均通过，普通 Core 均返回 `offline_unsupported/proxy-groups`。带 `wayline_loopback` 时只有指定回环 204 地址通过 |
| T05 | 文件集合保留回环 URL，设置 `health-check.enable: false` | 原生实际走 A，Core 预览返回 `offline_unsupported/proxy-providers` |
| T06 | 文件内容为单条 SOCKS5 URI | 原生走 A，Core 预览组失败且成员为空，必要出口启动报 `provider_failed` |
| T07 | 将 T06 的内容整体 Base64 编码 | 同 T06 |
| T08 | 用 `^A$` 仅保留 A，给排除的 B 分别加 `routing-mark` 或指向不存在出口的 `dialer-proxy` | 两个变体均同 T06，不能据此推断选中 B 时也应成功 |

对照组覆盖省略可选字段的 WireGuard、HTTP、常规域名测速和标准 YAML 集合。无效 WireGuard 密钥在两侧均解析失败，Core 定位到 `invalid_proxy/proxies`。损坏的集合内容在 Wayline 预览中为空组，必要出口启动失败。T06～T08 需同时检查预览成员和真实出口，顶层 `valid` 无法证明集合可用。

## 手选与保留能力

| 编号 | 复现方式 | 基线实测 |
| --- | --- | --- |
| T09 | 规则只走 A。备用静态组保存已删除成员，或备用动态组保存从预览取得的 B 身份，刷新后仅剩其他成员 | 静态路径在 `ConfigurationComposer` 报 `group`，动态路径在 Core 启动报 `provider_selection`。无手选时 A 可达 |
| T10 | 规则改为使用该动态组，仍保存失效 B，组内有可替换成员 | 明确报 `provider_selection`，未擅自替换。恢复 B 后保存的身份实际走 B |
| T17 | `TestDelayUsesIndependentHealth`、`TestServiceProviderHealthIsolation` | 手动检测不改写自动健康状态 |
| T18 | `TestProviderFileRefresh`、`TestProviderAmbiguousChoice`、`TestServiceProviderSelectedExit` 和 `external_provider` | 刷新后保持来源身份，移除及同名替换不会冒用原选择，重新选择可用 |
| T19 | `TestDNSSubscriptionNode` | 不同来源的同域名节点使用各自解析结果 |
| T20 | `TestServiceSelectionCancel`、`TestServiceSelectionBackoff`、`TestServiceSelectionLazySelector`、`TestTrafficTrackerDelivery`、`TestTrafficForcedClose` | 取消、退避、延迟选择、短连接关闭补采与重复关闭处理通过 |

T09～T10 检查 Wayline 保存的选择。阶段 0 未覆盖 [MihomoBridge.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoBridge.swift) 的 `verify`、嵌套依赖、切换、重载和恢复，补验见[阶段 2](#阶段-2-复验与交接)。T17～T20 的 11 个 Go 用例逐一用普通构建标签及 `-race` 执行，核对名称、通过状态和跳过记录。这些是产品能力的回归证据，不能单独证明某个自研实现或补丁必须保留。

## 规则集下载、备用和更新

同一个回环 HTTP 服务返回域名规则。规则命中走 A，默认走 B。依次探测 `app.invalid` 和 `route.example.org`，用两个字母记录出口。首次下载内容只匹配前者，得到 `AB`。备用内容或更新后的内容只匹配后者，得到 `BA`。两者都未命中为 `BB`。每个场景从空缓存开始。

| 编号 | 输入 | 原生请求和出口 | Wayline 请求和结果 |
| --- | --- | --- | --- |
| T11 | 本地注册，无在线订阅地址 | 1 次，AB | 0 次，准备资源时报 `credentials` |
| T12 | 在线来源与资源跨域 | 1 次，AB | 0 次，`invalid` |
| T13 | 声明 `proxy: DIRECT`，普通规则拒绝下载端口 | 1 次，AB | 0 次，`invalid` |
| T14 | 下载文件顶层键为 `rules` | 1 次，AB | 1 次，`invalid` |
| T15 | T12 加内联备用 `payload`，服务正常 | 1 次，AB | 0 次，BA，确认提前使用备用内容 |
| T16 | 同源，`interval: 1`，首次命中后变更响应 | 2 次，AB → BA | 1 次，5 秒内保持 AB |

同源常规响应两侧均为 1 次、AB。HTTP 503 且有备用内容时两侧均为 1 次、BA。503 且无备用时原生为 1 次、BB，Wayline 为 1 次并明确报 HTTP 503。后者保留为真实下载失败的对照，阶段 5 需另行判断必要资源失效时如何反馈。T16 验收允许多次刷新，必须观察到新请求和两个域名的出口互换。

## 代理集合下载补充检查

`HTTP` 仅检查配置能否走到下载之前。固定同一 HTTP 集合，来源为 localhost，资源为回环 IPv4 的另一端口，普通编译和检查通过。每次只替换表中条件，见驱动的 `download_checks`。

| 变化 | 首次失败位置 |
| --- | --- |
| 在线来源改为示例公网域名，资源仍在回环 | Core 返回 `provider_access/proxy-providers` |
| 来源和资源同为单标签主机，或同一 `.local` 主机的不同端口 | Core 返回同一错误 |
| 加自定义 `Host` 请求头 | Core 返回同一错误 |
| 声明已定义的节点 A 为下载代理 | Swift 编译返回 `invalid_provider` |

这些离线结果只定位限制。现有 `external_provider` 另测回环跨端口取数、预览、缓存重启、成员变化和出口。阶段 4 仍要对照原生请求、实际请求头、指定下载代理、HTTP 状态码和缓存更新。

## 旧断言取舍

| 阶段 | 相关用例与处理依据 |
| --- | --- |
| 1 | [TestOffline](../../WaylineCore/check_test.go) 的 `loopback health` 是不完整片段，改用完整可用组检验地址接受结果。`provider health` 使用文件 URL，需与本地 HTTP 分开核对。保留真实参数错误、资源归属和离线隔离。 |
| 1、7 | [TestProviderHealthDuringRefresh](../../WaylineCore/provider_test.go) 在普通构建会跳过，[TestDNSColdHealth](../../WaylineCore/dns_startup_test.go) 只在回环标签下编译。[TestServiceSelectionLazySelector](../../WaylineCore/service_selection_test.go) 使用无显式 URL 的组，需单独看普通构建。清理标签时继续隔离网络。 |
| 2 | [selectedGroupWithMissingChoiceCannotFallThrough](../../Packages/WaylineKit/Tests/WaylineKitTests/ConfigurationComposerTests.swift) 验证实际依赖的选择，保留。新增 T09 用来区分无关选择，T10 防止统一清空手选。 |
| 3 | [TestProviderPayloadBoundary、TestProviderMemberOptions](../../WaylineCore/provider_test.go) 直接检查预扫描和默认值处理。迁移到原生解析后看最终成员、覆写、身份和出口，保留敏感信息保护及真实失败。 |
| 4 | 移除来源分类时，同步调整 [TestProviderHTTPAccess、TestProviderLocalGrant、TestProviderOriginHTTP](../../WaylineCore/provider_test.go) 及 [providerIntegrationFullConfiguration、providerLocalPermissionBelongsToAddedRowOnly](../../Packages/WaylineKit/Tests/WaylineKitTests/ProviderIntegrationTests.swift) 中的分类断言。保留资源归属、跨端口重定向与请求头证据。对 HTTP 206 等结果先做原生对照。 |
| 5 | [stagedProviderDependenciesAreIsolated](../../Packages/WaylineKit/Tests/WaylineKitTests/ProxyCompilationTests.swift) 和 [ruleClassicalSnapshotDefersOnlyNativePayloads](../../Packages/WaylineKit/Tests/WaylineKitTests/RuleLocationTests.swift) 中依赖内联快照的部分随迁移调整。保留文件隔离、符号链接边界与规则定位，用 T11～T16 核对真实加载。 |

## 分阶段复验入口

新对话可直接指定「按 `docs/requirements/mihomo-integration-plan.md` 执行阶段 N，先读 `AGENTS.md` 和 `docs/research/mihomo-baseline.md`，核对前置阶段与当前工作区，只实施本阶段并更新验证结果」。

先按[阶段依赖](../requirements/mihomo-integration-plan.md#阶段与依赖)核对前置工作。下表参数接在 `./Scripts/test-mihomo-baseline.sh --require` 后，用于阶段结束时复验。具体删除、保留、扩展场景与完整验收命令见对应章节。已完成阶段的结果和剩余问题记在项目文档中，保留本页基线供比较。

| 阶段 | 严格复验参数 | 还需关注 |
| --- | --- | --- |
| [1](../requirements/mihomo-integration-plan.md#阶段-1-节点字段与健康检查) | `T01 T02 T03 T04 T05 T17` | 普通构建与标签差异、无效参数、预览无周期调度 |
| [2](../requirements/mihomo-integration-plan.md#阶段-2-失效资源与手选) | `T09 T10 T18` | 父子组、切换和启动后核验 |
| [3](../requirements/mihomo-integration-plan.md#阶段-3-代理集合原生解析) | `T06 T07 T08 T18 T19` | 覆写顺序、重名和来源 DNS |
| [4](../requirements/mihomo-integration-plan.md#阶段-4-代理集合原生下载) | `HTTP T18` | 上述离线检查之外的真实请求和缓存 |
| [5](../requirements/mihomo-integration-plan.md#阶段-5-规则集原生生命周期) | `T11 T12 T13 T14 T15 T16` | 分批执行时只要求已处理项，最终核对更新和失败恢复 |
| [6](../requirements/mihomo-integration-plan.md#阶段-6-配置编译与策略组) | `T17 T18` | 编译语义及集合性能对照 |
| [7](../requirements/mihomo-integration-plan.md#阶段-7-dns网络执行与内核补丁) | `T17 T18 T19 T20` | 逐项原生对照、竞态和取消。当前构建通过不能证明移除补丁后等价 |
| [8](../requirements/mihomo-integration-plan.md#阶段-8-整体验收与清理) | 全部已实施项 | 逐项对照基线，记录剩余差异和未覆盖范围 |

## 阶段 0 验证

- `./Scripts/test-configuration.sh` 通过两组 Go 测试和完整 Swift 包测试，13 个套件共 754 项。
- `./Scripts/test-runtime.sh` 通过，覆盖实际回环、进程和 Swift 会话。`./Scripts/test-runtime.sh --race` 通过，包含带回环标签的健康检查和集合测试。
- `./Scripts/test-mihomo-baseline.sh --require T10 T17 T18 T19 T20` 通过，差异见上表。指定 `--require T01 T05 HTTP` 时按预期返回非零并列出这三项。

## 阶段 1 复验与交接

从干净的 `main` 提交 `d9babd9` 开始，与 `278c17c` 比较仅增加阶段 0 测试和文档。以下记录针对阶段 1 工作区，仍使用 Mihomo v1.19.36 和原有九份补丁。历史基线和旧断言表保留原结果。当前行为见[配置兼容性](../local-runtime.md#配置兼容性)和[节点参数与资源归属](../mihomo-native-integration.md#节点参数与资源归属)。

| 用例 | 结果与证据 |
| --- | --- |
| T01、T02 | WireGuard 显式关闭远程解析、开启并指定协议 DNS 均通过原生与 Core 离线解析。无效密钥和当前构建禁用的 Tailscale 均由适配器拒绝，Core 返回 `invalid_proxy/proxies`。 |
| T03 | HTTP 节点带 `routing-mark` 解析通过，文件集合中的 SOCKS5 成员带该字段时预览成功且实际走 A。内联集合另测 WireGuard 成员和 `override.routing-mark`。这不证明 macOS 会按标记路由。 |
| T04 | 回环、私有 IPv4、单标签和 `.local` 组地址均通过。另测组继承集合地址、个人组选择跟随全局回环地址。编辑器仍测试拒绝 `file://`，手动测速保留独立的输入校验。 |
| T05 | 关闭健康检查并保留 URL 的文件集合可预览且实际走 A。另用已开启检查、非惰性、1 秒间隔的文件集合预览，1.2 秒内回环请求数为零，运行后至少两次。 |
| T17 | 独立手测历史和集合健康状态隔离通过。自动组与双跳链使用同一签名内核和回环 204 服务。 |

普通构建和旧 `wayline_loopback` 标签构建对节点与组配置、T05 预览结果一致。标签已无专用业务实现，矩阵保留对照。`TestDNSColdHealth` 和 `TestProviderHealthDuringRefresh` 均进入普通配置测试的回环沙箱。手测路径旧反例 `direct.ca-file` 由适配器忽略，改用 SSH 文件私钥验证拒绝，保留私有路径成功及历史隔离检查。

### 阶段 1 验证

- `./Scripts/test-configuration.sh` 两组 Go 测试与 13 个套件共 754 项 Swift 测试通过。覆盖内联 TLS 配对、SSH 文件拒绝、适配器参数错误回溯到节点、个人组地址和独立测速。旧 HTTP 节点的 `ca` 属于忽略字段，改用缺少主机公钥的 SSH 私钥节点验证独立测速跳过失败目标。
- `./Scripts/test-runtime.sh` 通过，覆盖集合健康任务对照、回环自动组、代理链、进程与 Swift 会话。竞态检测覆盖脚本内的集合对照、矩阵保留用例和下述专项测试，本阶段未另跑完整 `--race` 流程。
- `./Scripts/test-mihomo-baseline.sh --require T01 T02 T03 T04 T05 T17` 通过。另在旧标签下用 `-race` 和回环沙箱单独运行 `TestServiceSelectionLazySelector`、`TestDNSColdHealth`、`TestProviderHealthDuringRefresh`，三项均通过。普通构建的 T20 同样通过无显式 URL 的惰性选择测试。
- 额外禁网对照使用临时自签 CA 和合成 OpenVPN 节点，原生与 Core 均能解析。另将集合健康地址设为 `file:///test`，两侧直接解析均通过。这项只检查解析，编辑器的 HTTP(S) 输入要求与实际请求能力单独判断。损坏的文件集合与无效 WireGuard 成员均在预览中返回失败组，依赖该组的运行报 `provider_failed`。
- `./Scripts/build.sh` 完成本机 x86_64 开发版构建，应用签名复核通过。环境同阶段 0，仅有 Command Line Tools。未运行完整 Xcode Scheme、另一架构上的应用或真实远端隧道，未接管系统网络。

### 后续阶段入口

从[分阶段复验入口](#分阶段复验入口)选择严格参数，先检查当前工作区与上述版本的差异。T01～T05 和 T08 的标记变体已移除旧结果容许分支。20 项中剩余 10 项差异，另有 HTTP 补充检查。

- [阶段 2](../requirements/mihomo-integration-plan.md#阶段-2-失效资源与手选)的 T09 静态与动态手选已在[阶段 2 复验](#阶段-2-复验与交接)处理，保留 T10、T18 的失败与恢复验证。
- [阶段 3](../requirements/mihomo-integration-plan.md#阶段-3-代理集合原生解析)仍需处理 T06、T07 和 T08 的失效拨号引用。T08 的标记变体已实际走 A。动态集合仍经过 `checkedPayload` 的 YAML 预扫描，迁移时保留资源归属、来源 DNS 和身份。
- [阶段 4](../requirements/mihomo-integration-plan.md#阶段-4-代理集合原生下载)的 HTTP 检查和阶段 5 的 T11～T16 结果未变。健康检查 URL 的调整不影响集合下载授权。

## 阶段 2 复验与交接

从干净的 `main` 提交 `dcf440b` 开始，核对了阶段 0 的 `278c17c`、测试提交 `d9babd9` 和阶段 1 交接。沿用 Mihomo v1.19.36 和原有九份补丁。当前行为见[应用与恢复](../local-runtime.md#应用与恢复)和[最终成员与依赖](../mihomo-native-integration.md#最终成员与依赖)。

| 场景 | 实测与判定 |
| --- | --- |
| T09 | 备用静态组已删除手选、备用文件组缺少已保存的 B 时，均无当前成员，规则实际走 A。另测无缓存 HTTP 集合返回 503，确认收到请求、备用组报告失败且 A 可达。矩阵删除两处旧失败容许分支。 |
| T10 | 规则指向缺少 B 的组时返回 `provider_selection`。同一身份可用时实际走 B。父组未选失效子组时走 A，尝试切入失效分支返回 400，仍走 A。重新选择有效成员后切入成功，实际走 B。 |
| T18 | 保留跨集合重名、覆写后冲突、原成员移除与重新选择的检查。显式手选失效期间不采用同名成员。 |

### 阶段 2 验证

- `./Scripts/test-mihomo-baseline.sh --require T09 T10 T18` 通过。阶段 1 的 T01～T05、T17 及 T08 标记变体仍通过。T18 三个 Go 用例均命中，另有 `external_provider` 的回环请求和实际出口对照。
- `./Scripts/test.sh` 和 `./Scripts/test-configuration.sh` 均通过，Swift 报告 13 个套件共 755 项。后者含两组 Go 检查并启用隔离内核，覆盖纯内联手选移除、混合组身份和预览重选。后者仅跳过需要单独输入的 `trafficDiskReplay` 和 `serviceLibraryReleaseBundle`。
- `./Scripts/test-runtime.sh` 通过。签名内核与 Swift 会话覆盖必要文件缺失、全局与个人规则拒绝错误切换、备用子组手选失效时冷启动和重复应用。换到占用端口失败后，上一个候选重新启动并核验，失效子组仍无选中成员，可在同一会话重选。
- 隔离签名应用的 `--rule-diagnostic` 在简体中文和英文下通过。代理页显示「请重新选择」，菜单栏无勾选。当前组失效时启动失败，从菜单重选后启动成功，运行中可重选备用组。随后切到错误配置，保留原运行版本和 DNS 映射。使用原生窗口和菜单项执行动作，未操作日常实例。
- 单独运行签名应用的 `Tests/LocalApp.py` 全部通过。`./Scripts/test-menu-session.sh --local-runtime` 在通用菜单测试的「策略组测试内容未滚动」断言处中断。用阶段 1 提交 `dcf440b` 的应用和测试在同机复跑，也在 [ServerSessionTests.swift](../../Tests/ServerSessionTests.swift#L1301) 同一断言失败。本阶段未修改该滚动行为或断言。
- `./Scripts/test-runtime.sh --race` 通过。新增父子组切换和集合失败场景也在竞态模式运行。预期启动失败的用例同时断言错误码、非零退出和无竞态报告。首轮复验发现预览不应跳过加载失败检查，恢复后链接文件和超限响应仍拒绝加载。
- 另用签名开发版内核和回环沙箱检查组内显式含 REJECT、保存的 B 在冷启动时不存在的情形。备用组无当前成员，父组走 A。原集合重新发布 B 后恢复同一 ID，切入该组实际走 B。
- `./Scripts/build.sh` 完成本机 x86_64 开发版构建，`codesign --verify --deep --strict .build/Wayline.app` 通过。仅有 Command Line Tools，未运行完整 Xcode Scheme 或另一架构上的应用。使用合成配置及回环服务，未接管系统代理、DNS 或 TUN。

### 阶段 2 专项复查

- **筛空的内联组**　保留健康检查的纯内联集合筛空后，修复前 `/proxies` 分别读到 REJECT 和 DIRECT，`/wayline/selections` 均返回空 ID。编译器把回退写成默认手选，导致备用组也能阻止启动。去掉该组多余的 `default-selected`，保留 `empty-fallback` 和原有显式手选失效判断。[编译测试](../../Packages/WaylineKit/Tests/WaylineKitTests/ProviderIntegrationTests.swift)核对回退和健康任务，[签名会话](../../Tests/RuntimeSessionTests.swift)覆盖冷启动和重复应用。
- **切换转为重启**　临时禁止测试进程专用目录写入，使首次 PUT 在轮换 DNS 授权时返回 409，停止监听前恢复权限并更换集合。修复前新旧进程代次均为 1，新进程只剩 C、实际选择为空，切换到 A 仍报告成功。安装时改为明确传递本次切换组，要求读回 A。回归用例在重启前发布 C、B，确认切换失败并回滚，按原身份选回第二项 B。另测回滚时仅有 C，备用组仍为空，未改选 C。
- **修复后复验**　重新运行 T09、T10、T18 严格基线、Swift 全量、配置集成、运行时及竞态测试、本机构建与签名检查，均通过。更新了筛空后仍要求默认手选的旧断言，字节级重名用例同时核对未筛空时保留的成员 ID。一次并行执行中 `compiledInlinePoolScopedFilteringAndRules` 报 `unsupported_filter`，未改代码，配置集成和独立 Swift 全量复跑均通过，原因未确定。界面沿用上次验收，本轮未复跑通用菜单测试。

### 后续阶段交接

20 项中剩余 9 项差异，另有 HTTP 补充检查。[阶段 3](../requirements/mihomo-integration-plan.md#阶段-3-代理集合原生解析)从 T06、T07、T08 的失效拨号引用继续，复验 T18、T19 时保留 T09、T10，尤其检查过滤后成员、重名与失效重选。阶段 4 的下载行为和阶段 5 的 T11～T16 保持原状。后续迁移需继续区分未保存手选、原身份暂时不可用、集合加载失败三种状态。保留筛空后仍有健康任务的内联组及 409 重启时成员变化的回归用例。
