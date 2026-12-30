# Mihomo 集成阶段 0 实测记录

[最终综合评审](#最终综合评审结论) · [批次 20](#批次-20-整体验收与清理) · [批次 19](#批次-19-mihomo-补丁逐项处置) · [批次 18](#批次-18-网络执行与-tun) · [批次 17](#批次-17-dns-原生能力对照) · [批次 16](#批次-16-预检与候选比较) · [批次 15](#批次-15-纯内联集合与策略组) · [批次 14](#批次-14-规则解析与校验) · [阶段 5C](#阶段-5c-复验与交接) · [阶段 5A 与 5B](#阶段-5a-与-5b-复验及交接) · [阶段 4 复验与交接](#阶段-4-复验与交接) · [阶段 3 复验与交接](#阶段-3-复验与交接) · [阶段 2 复验与交接](#阶段-2-复验与交接) · [阶段 1 复验与交接](#阶段-1-复验与交接) · [调整计划](../requirements/mihomo-integration-plan.md) · [回归矩阵](../requirements/mihomo-integration-plan.md#核心回归矩阵) · [旧断言取舍](#旧断言取舍) · [分阶段复验入口](#分阶段复验入口)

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

- 阶段 0 的 `PASS` 表示命中目标，`GAP` 表示精确命中已记录差异。当时默认允许后者。现行脚本的全部检查均须通过，见[批次 20](#批次-20-整体验收与清理)。原生对照变化、意外结果、必要用例遗漏或进程异常均失败。子场景共用编号，任一子场景仍有差异就保留该编号。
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
| 4 | 已删除来源分类断言。[原生 HTTP 对照](../../WaylineCore/provider_test.go)核对跨端口、请求头和 206，[编译测试](../../Packages/WaylineKit/Tests/WaylineKitTests/ProviderIntegrationTests.swift)保留来源目录与出口映射。 |
| 5 | [stagedProviderDependenciesAreIsolated](../../Packages/WaylineKit/Tests/WaylineKitTests/ProxyCompilationTests.swift) 和 [externalClassicalDeclarationKeepsLocationAndFallback](../../Packages/WaylineKit/Tests/WaylineKitTests/RuleLocationTests.swift) 已改验来源目录、声明和备用内容。保留文件隔离、符号链接边界与规则定位，用 T11～T16 核对真实加载。 |

## 分阶段复验入口

新对话可直接指定「按 `docs/requirements/mihomo-integration-plan.md` 执行阶段 N，先读 `AGENTS.md` 和 `docs/research/mihomo-baseline.md`，核对前置阶段与当前工作区，只实施本阶段并更新验证结果」。

先按[阶段依赖](../requirements/mihomo-integration-plan.md#阶段与依赖)核对前置工作。下表参数接在 `./Scripts/test-mihomo-baseline.sh --require` 后，用于阶段结束时复验。具体删除、保留、扩展场景与完整验收命令见对应章节。已完成阶段的结果和剩余问题记在项目文档中，保留本页基线供比较。

| 阶段 | 严格复验参数 | 还需关注 |
| --- | --- | --- |
| [1](../requirements/mihomo-integration-plan.md#阶段-1-节点字段与健康检查) | `T01 T02 T03 T04 T05 T17` | 普通构建与标签差异、无效参数、预览无周期调度 |
| [2](../requirements/mihomo-integration-plan.md#阶段-2-失效资源与手选) | `T09 T10 T18` | 父子组、切换和启动后核验 |
| [3](../requirements/mihomo-integration-plan.md#阶段-3-代理集合原生解析) | `T06 T07 T08 T09 T10 T18 T19` | 覆写顺序、重名和来源 DNS |
| [4](../requirements/mihomo-integration-plan.md#阶段-4-代理集合原生下载) | `HTTP T06 T07 T08 T09 T10 T18 T19` | 上述离线检查之外的真实请求和缓存 |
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

## 阶段 3 复验与交接

从干净的 `main` 提交 `89ce888` 开始，核对阶段 0～2 的记录和 Mihomo v1.19.36 模块源码。阶段 0 对照仍用未修改的模块。Wayline 保留原九份补丁，新增一个集合成员回调和两处分享链接默认指纹标记，输入摘要在 [source.py](../../WaylineCore/source.py)，依据和移除条件见[外部集合成员解析](../mihomo-native-integration.md#外部集合成员解析)。使用当前工作区复验，不能只检出起始提交。

| 场景 | 实测结果 |
| --- | --- |
| T06、T07 | 同一 SOCKS5 节点分别使用 URI 和整体 Base64。原生 `Update` 返回 A，Wayline 预览有可选身份，两侧回环收包均走 A。YAML 对照一致。 |
| T08 | 被排除的 B 分别带标记、未知协议或不存在的拨号引用，A 均可用。A 的失效拨号引用经覆写显式清空后实际走 A。另测分段排序、混合协议、原名重复、数字名称与前缀改名，两侧依次得到 N-A（SOCKS5）、N-B（HTTP），实际使用首个 A。 |
| 真实错误 | Hysteria 的上传速率从 0 覆写为 10 后两侧可解析，反向覆写时均失败。只测适配器创建，未连接 Hysteria 远端。集合筛空、损坏、保留未知协议或错误 WireGuard 密钥时原生更新失败，Wayline 预览报告失败且没有成员，必要出口启动返回 `provider_failed`。 |
| 刷新和备用 | [集合测试](../../WaylineCore/provider_test.go)覆盖 URI 改名后再次命中下一段、坏更新保留原成员与身份、修复后换成同身份的 HTTP 适配器，以及文件缺失时筛掉备用内容里的 SSH 文件引用。有效成员的文件资源检查仍生效。 |
| T09、T10、T18 | 失效备用手选不阻止 A，实际依赖的失效手选返回 `provider_selection`，同一身份恢复后走 B。保留混合来源、重名冲突、移除重选和真实回环验证。 |
| T19 与成员选项 | [来源 DNS](../../WaylineCore/dns_test.go)覆盖静态和文件节点真实回环解析。另测拨号优先级、内联和文件集合中同名 Relay 按所属来源映射、默认指纹与显式值、YAML 和 URI 凭据脱敏。下载内容中的任意名称不会被当成已编译的跨来源拨号授权。 |

### 阶段 3 专项复查

- [原生样例](../../Tests/Runtime/native.go)新增 `members`，用文件集合的原生 `Update` 返回最终名称与类型，错误返回空值。实际出口另由原生启动和回环探针确认。[矩阵](../../Tests/Runtime/mihomo_baseline.py)删除 T06～T08 的旧失败容许分支。保留 `SideUpdate` 和内外两层 Fetcher 的定时与文件监听分工，缓存仍保存原字节。外部响应不再经过 `checkedPayload`、YAML 重编码或全员预审。静态节点和独立测速共用已解码映射做资源检查。
- **偶发 unsupported_filter**　对 `compiledInlinePoolScopedFilteringAndRules` 重复执行 500 次，第 468 次出现同码失败。该样例使用简单的锚定名称。抽取原 [NameExpression](../../Packages/WaylineKit/Sources/WaylineDomain/GroupSettings.swift)，用同一表达式对命中和不命中名称各判断 20 万次，间歇暂停隔离测试进程约 30 毫秒。修改前有 109 次结果丢失。只在 ICU 报告搜索进度时检查超时后，同一对照为 0 次。两侧高回溯表达式均被中止。这个复现证明了调度延迟导致误判的路径，无法追溯阶段 2 单次失败时的调度。未改纯内联展开或组排序。
- **跨测试竞态**　一次 `--race` 在 `TestProviderMixedAndPartialFailure` 解析新配置时报告全局解析器写入与上一个 HTTP 定时器拨号并发。原生 Fetcher 在首次下载失败后也会启动刷新，关闭并不等待已开始的拨号。把 `TestProviderHTTPRefresh` 最后两次离线缓存隔离检查设为零间隔，正常周期刷新和失败更新的断言保留。两项连续配对运行 `-race -count=10` 通过。没有改生产下载和缓存逻辑。

### 阶段 3 验证

- `./Scripts/test-mihomo-baseline.sh --require T01 T02 T03 T04 T05 T06 T07 T08 T09 T10 T17 T18 T19 T20` 通过。20 项中仅 T11～T16 留有基线差异，另有 HTTP 离线补充项。
- `./Scripts/test-configuration.sh` 两组 Go 检查通过。Swift 报告 13 个套件共 755 项，跳过需要单独输入的 `serviceLibraryReleaseBundle` 和 `trafficDiskReplay`。覆盖文件凭据、合法内联证书、错误参数、纯内联筛空后仍保留健康任务、两种来源映射和搜索中断。用 SwiftPM 的 `swiftpm-testing-helper` 对已构建的测试包指定 `--filter compiledInlinePoolScopedFilteringAndRules --repetitions 500`，修复后 500 次均通过，逐项核对并确认退出码为零。
- `./Scripts/test-runtime.sh` 覆盖 `TestProviderCompareSelection`、`TestProviderCompareRoutes` 和健康检查对照。签名 Swift 会话核对 409 后重启时成员变化、拒绝错误切换和恢复旧选择，筛空但仍有健康任务的内联组分别保留 REJECT、DIRECT。另跑 `./Scripts/test-runtime.sh --race`，包含三轮 Provider 测试和回环运行。独立 `-race` 复验原生排序、健康隔离、文件刷新、混合组、资源归属与来源 DNS。复查补齐嵌套 YAML 含数字键时的文件凭据检查，沿用此前矩阵和签名会话结果，补跑配置集成、完整竞态和签名构建。
- 临时回环测试用签名应用内的 Core 预览 HTTP 集合，响应依次使用两条 SOCKS5 URI 和整体 Base64。各请求一次、缓存逐字节相同，停服后从缓存启动走 A，手选 B 后走 B，带该 ID 重启仍走 B。另用临时 Go 测试在回环端收取 Trojan 的 ClientHello，按剔除 GREASE 的密码套件序列与显式指纹对照。URI、Base64 省略指纹时分别验证自动设置沿用 Chrome、用户指定 Safari 生效，显式 Chrome 在 Safari 设置下仍为 Chrome。只验证握手开头，未连接远端。
- `./Scripts/build.sh` 完成本机 x86_64 开发版构建，`codesign --verify --deep --strict .build/Wayline.app` 通过。使用 Command Line Tools，未跑完整 Xcode Scheme、另一架构实机、界面或真实远端，未接管系统代理、DNS 或 TUN。阶段 2 通用菜单滚动断言未复验。

### 阶段 3 评审后复验

仍以 `89ce888` 为基线。复查 [Core 核验](../../WaylineCore/provider_groups.go)、[编译器](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProviders.swift)和未修改的 v1.19.36。以下使用隔离来源、文件集合与回环服务，A、B 为两台合成 SOCKS5 服务，AB 表示先经 A 再到 B，由目标收到的随机数据确认路径。

| 场景 | 修复前证据 | 回归结果 |
| --- | --- | --- |
| T10 动态成员经手选组拨号 | 成员的拨号代理 Relay 已失去原手选，实际解析为 REJECT。Core 启动和再次核验均返回成功，检查在动态 ID 处结束 | 规则使用该成员时启动报 `provider_selection`。显式 A 优先时启动成功，切入失效成员返回 400，原 ID 和实际 A 均不变。重新选择 Relay 的可用成员再切换，实际走 AB |
| T08 备用成员引用来源内的出口 | 原生构造备用成员时保留拨号引用。编译器只改写统一拨号名称，备用成员单独引用时 Core 返回 `invalid_configuration` | 文件损坏时原生和 Wayline 均走 AB。文件改为同名但未绑定的拨号引用后仍走备用 AB。[回归测试](../../WaylineCore/provider_test.go#L194)另用相同运行名称检查外部更新不能复用备用绑定 |
| T08 清空拨号别名 | 原生覆写 `dialer-proxy: ""` 后实际拨号引用为空，Wayline 因原行仍含 `dialer_proxy` 报 `provider_failed` | 两侧均保留 A 并实际走 A。有效的未绑定引用仍由原有来源边界处理 |
| T19 来源 DNS | 仅把 `server` 改为 `SERVER`，适配器地址不变，但来源拨号器未创建。[回环测试](../../WaylineCore/dns_test.go#L272)修复前在大写字段失败 | 两种字段都收到来源 DNS 查询，HTTP CONNECT 成功 |
| T19 默认指纹 | VLESS 的 `TLS: true` 和 `tls: 1` 均能启用 TLS，但修复前两次握手都没有使用用户设置的 Safari | [ClientHello 对照](../../WaylineCore/provider_test.go#L551)比较去除 GREASE 的密码套件序列。覆盖 Trojan、VLESS、Xray VMess 的自动值、用户默认、显式 Chrome 和 Safari、整体 Base64，以及传统 VMess JSON 省略指纹。只取握手开头，未验证远端协议 |

传统 VMess JSON 内设置 `fp` 时，独立转换实验确认原生映射不含 `client-fingerprint`。保留上游转换语义，未新增链接解析或补丁。以上动态成员、备用和覆写场景已加入[基线矩阵](../../Tests/Runtime/mihomo_baseline.py)。冷启动与切换样例分别使用独立的来源目录，避免重复登记同一份订阅。

**评审后验证**

- 重新执行 `./Scripts/test-mihomo-baseline.sh --require T01 T02 T03 T04 T05 T06 T07 T08 T09 T10 T17 T18 T19 T20` 通过，新增 T08、T10、T19 场景均命中。剩余差异仍为 T11～T16 和单列 HTTP 检查，本轮未调整下载或规则集行为。
- `./Scripts/test-configuration.sh` 两组 Go 检查通过，Swift Testing 报告 13 个套件共 755 项通过，`trafficDiskReplay`、`serviceLibraryReleaseBundle` 缺少独立输入按原条件跳过。跨来源同名 Relay 分别核对内联、文件集合统一覆写及备用成员单独引用。
- `./Scripts/test-runtime.sh` 通过。核对五项 Provider 原生对照、实际出口、签名进程及 Swift 会话，覆盖同名替换、失效手选、嵌套组重新选择、409 重启后目标消失与旧选择恢复、筛空内联组的 REJECT 和 DIRECT 回退。
- `./Scripts/test-runtime.sh --race` 通过。另在回环沙箱使用 `-race` 连续三轮核对 12 项 Go 测试，覆盖来源 DNS、ClientHello、备用筛选及绑定隔离、刷新、成员选项、资源归属、原生排序、健康隔离、日志脱敏、手动测速和 TUN DNS 探针。
- `./Scripts/build.sh` 与 `codesign --verify --deep --strict .build/Wayline.app` 通过。使用 x86_64 和 Command Line Tools，未运行完整 Xcode Scheme、另一架构实机、界面或真实远端测试，未接管系统代理、DNS 或 TUN。

### 阶段 4 交接

先读 [AGENTS.md](../../AGENTS.md)、[阶段 4 要求](../requirements/mihomo-integration-plan.md#阶段-4-代理集合原生下载)、[HTTP 原始对照](#代理集合下载补充检查)和[外部资源边界](../mihomo-native-integration.md#外部资源边界)，核对工作区及三份新增补丁。阶段 3 未改来源授权、HTTP 请求、缓存键、状态码或刷新策略。当前 `externalVehicle` 同时绑定成员回调，后续替换下载载体时须保留该回调在配置解析前的绑定，覆盖外部备用内容、首次响应、缓存和更新。

阶段 4 用 `./Scripts/test-mihomo-baseline.sh --require HTTP T06 T07 T08 T09 T10 T18 T19`，另核对实际下载出口、请求头、重定向、缓存重启和损坏更新。保留 409 重启、同名替换、筛空健康任务和上述竞态用例。规则集 T11～T16 仍归阶段 5。

## 阶段 4 复验与交接

起点为干净的 `main` 提交 `ec2c739`，本地领先跟踪分支两次提交。对照 Go 模块缓存中未经修改的 Mihomo v1.19.36 和本次工作区。保留阶段 3 的成员回调及两处指纹标记，另加一处[来源存储绑定](../../WaylineCore/mihomo-fetcher-vehicle.patch)。[补丁输入摘要](../../WaylineCore/source.py)和[对应源码说明](../../WaylineCore/SOURCE.txt)已同步。职责和移除条件见[外部资源边界](../mihomo-native-integration.md#外部资源边界)。

| 场景 | 观察和判定 |
| --- | --- |
| HTTP 离线检查 | [矩阵](../../Tests/Runtime/mihomo_baseline.py)删除全部旧失败容许分支。远程来源引用回环、单标签主机、跨端口 `.local`、Host 头、指定节点和内置出口均通过禁网检查。单标签和 `.local` 仅验证编译及离线检查。 |
| HTTP 出口 | 回环 HTTP 服务按对端端口关联 SOCKS 转发记录。普通规则拒绝下载端口时，原生、预览和运行分别按声明直连、经 A、经组内 B 下载。集合使用自身所在组时经备用 B 取得新成员，运行探针实际走 A。无指定代理时，原生和正式运行命中端口规则走 B，预览无运行规则，直连。指定不可用节点时观察到拒绝，失效手选组也没有投递，必要集合无内容时启动报 `provider_failed`。 |
| 请求和响应 | 同源相对跳转后由 IPv4 跳至 localhost，实际 Host 随目标变化，多值头及指定 User-Agent 保留。206 有效内容可用，204 无成员、无条件的 304 和超限前缀均未加载。另测跨端口 Referer、IPv6 禁用及启用和原生 localhost Hosts 映射。未修改系统 Hosts。 |
| 条件请求与恢复 | [签名及竞态进程](../../Tests/Runtime/run.py)从零间隔 URI 首次响应开始，未手动刷新时重启无请求。五次手动刷新均带原 ETag。依次返回 304、503、损坏内容、中断的有效前缀和有效 Base64，前四次保留 A，最后一次保持同一 ID 并走 B。破坏缓存后无条件下载，恢复 A。缓存原字节及 0600 权限符合预期。 |
| T06～T10、T18 | 文件 URI、Base64、过滤和覆写、备用绑定、嵌套拨号、失效手选拒绝与恢复均通过。同名成员不能冒用旧身份。保留 T09 的 503 实际到达检查，回环 SOCKS 样例只额外放行本次受控服务端口，使未声明下载代理的集合可按 MATCH 走 A。 |
| T19 | [来源 DNS](../../WaylineCore/dns_test.go)在 HTTP 备用、首次有效响应、缓存和更新后均收到实际查询并完成 CONNECT。[ClientHello](../../WaylineCore/provider_test.go)对照同四条路径，Trojan 省略指纹时使用 Safari，后续显式 Chrome 生效。保留文件及分享链接其他变体。只比较握手开头。 |

### 阶段 4 专项复查

- **下载与节点依赖**　原有组合把下载引用当成必经拨号边，无法表达集合通过自身备用或缓存启动。现在[目录](../../Packages/WaylineKit/Sources/WaylineApplication/ConfigurationCatalog.swift)单列下载目标，索引升至 v12。[组合器](../../Packages/WaylineKit/Sources/WaylineApplication/ConfigurationComposer.swift)独立收集其定义，保留成员拨号环检查。预览显式安装内部隧道和编译出口。下载开始前绑定手选，全部加载后核验必要路径。
- **写入失败提前发布**　[回归用例](../../WaylineCore/provider_test.go)把隔离缓存目录临时改为 0500。旧双层 Fetcher 返回更新错误时，内层已发布第二个成员。改为原生单个 Fetcher，写入失败后仍是原适配器，恢复 0700 后同一响应可再次更新成功。预览在创建 Fetcher 前关闭定时器，文件预览只调用 Update。未引入自研重试或 HTTP 客户端。
- **暂时不可用**　另用开发版应用内的签名 Core 运行回环样例。下载组初选拒绝连接的 SOCKS 节点，服务端无请求，业务走备用 A。运行中把下载组切到 B，下一次周期刷新经 B 取得新成员，再次经 B 收到 304，业务实际走 B。
- **容量和缓存**　沿用 10 MiB 与更小的正数上限，保留文件、目录和托管身份检查。原生 HTTPVehicle 在限长处结束读取，因此保留多读一字节的完整性检查。原生 ETag 元数据随缓存文件扩展属性保存，旧缓存或无扩展属性的文件系统可继续使用，可能需要完整刷新。响应文件按来源、地址、请求头和容量设置隔离。共享 URL 时的验证器归属见下文评审后复验。
- **旧断言**　[组合测试](../../Packages/WaylineKit/Tests/WaylineKitTests/ConfigurationComposerTests.swift)曾要求一律拦截组引用本组集合的下载。原生自举对照通过后，改为核对组保留 DIRECT 及集合下载引用，同时将同一配置改成成员 `dialer-proxy`，仍须报循环。
- **实际容量边界**　用签名 Core 预览相同 YAML 加尾部注释的两个响应。10 MiB 可用且缓存长度一致，多一个字节时组失败，无新增缓存文件。

### 阶段 4 验证

- `./Scripts/test-mihomo-baseline.sh --require HTTP T01 T02 T03 T04 T05 T06 T07 T08 T09 T10 T17 T18 T19 T20` 通过。未修改的模块与当前 Core 均由脚本构建。HTTP 达标，剩余差异为 T11～T16。
- `./Scripts/test-runtime.sh --stress` 通过，覆盖原生对照、30 次启动、100 次重载、1000 次请求与快照、签名进程、Swift 会话、409 重启回滚及筛空内联组。复用该轮压力结果，随后扩展的内置下载出口映射由 Swift 和严格矩阵补验。
- `./Scripts/test-runtime.sh --race` 通过，包括三轮 Provider 回归和跨进程 HTTP 验证。另在回环沙箱用 `go test -race -mod=vendor -c` 构建测试程序，连续三轮执行 `TestDNSSubscriptionNode`、`TestServiceProviderClientHello`、`TestProviderNativeHTTP`、`TestProviderHTTPRefresh`、`TestProviderHTTPCommit`、零间隔、备用绑定、成员选项与混合组用例，均通过。
- `./Scripts/build.sh` 和 `codesign --verify --deep --strict .build/Wayline.app` 通过。本机 x86_64、Command Line Tools、Go 1.27.5。使用合成来源及回环服务，未运行完整 Xcode Scheme、另一架构实机、真实托管提权、界面及远端服务，未接管系统代理、DNS 或 TUN。
- `./Scripts/test.sh` 与 `./Scripts/test-configuration.sh` 最终复跑通过，均报告 13 个套件共 756 项。配置集成的两组 Go 测试通过，Swift 仅按原条件跳过缺少独立输入的 `trafficDiskReplay` 和 `serviceLibraryReleaseBundle`。覆盖七种内置出口的名称保留、两份来源的同名下载代理与独立成员拨号设置。早先一轮因测试文件在编译期间修改而中断，随后一轮命中上述旧循环断言，修订后完整复跑。

### 阶段 4 评审后复验

- **同址来源的 ETag 串用**　基于 `ec2c739` 的阶段 4 工作区，在修复前用签名 Core 和[回环服务](../../Tests/Runtime/run.py)复现。两个来源以不同请求头分别缓存相同的 Seed 和各自的 A、B 验证器。服务端切换到 Alpha 配 B、Beta 配 A，仅在条件命中时返回 304。一次合并刷新中两份请求都携带 A，第二份误收 304，单独重启仍返回 Seed。内容摘要相同，无法据此判定验证器的来源。
- **修复边界**　[启动绑定](../../WaylineCore/provider_groups.go)在暂存前统计各 URL 的使用次数。多个集合共用 URL 时，[读取](../../WaylineCore/provider.go)不向 HTTPVehicle 提供旧摘要，Fetcher 仍以实际摘要比对内容。[持久化](../../WaylineCore/provider_cache.go)不在响应文件和共享记录之间传递验证器。单独使用时按缓存路径摘要定位扩展属性，忽略旧的无归属属性。原子写入后跟踪对应文件，未变化的响应只刷新该文件，避免覆盖另一进程替换后的属性和时间。没有改动上游补丁、调度、过期启动请求次数或成员解析回调。
- **实测**　相同和不同的旧内容、同一目录不同请求头均用并发屏障验证。合并刷新取得 Alpha、Beta，各自重启后继续命中正确成员，再次刷新分别以 B、A 得到合法 304。A 的新响应在目录改为 0500 时无法写入，重启后仍以 B 请求，恢复写入后发布 Third，下一次以 C 命中 304。[Go 回归](../../WaylineCore/provider_test.go)另测并行替换后的修改时间保持不变。签名 Core 补验旧的无归属属性和从其他目录复制的属性均被忽略，共享 URL 返回相同内容后单独刷新可重新建立条件请求。
- **验证范围**　复跑上列严格矩阵，HTTP 预览新增成员数量、名称和来源对应的 ID 断言。HTTP 和全部严格编号通过，仍仅 T11～T16 存在差异。复跑 `--race` 通过，另将上述九项回环竞态测试各执行三轮。签名进程和竞态进程均通过同址回归。`--stress` 完整复跑通过，覆盖 30 次启动、100 次重载、1000 次请求与快照，以及进程与 Swift 会话回归。配置集成的两组 Go 测试和 13 个 Swift 套件通过，报告 756 项，原两项仍按条件跳过。复用前一轮独立 `test.sh` 结果。本机构建与深度签名校验复跑通过，环境和未验证范围同上。

**独立复查**　签名 Core 和从工作区独立构建的 Core 均通过同址来源交叉验证器、独立重启和写入失败恢复测试，原 ETag 问题已关闭。四项 HTTP 专项竞态测试各执行三轮，均通过。

**并发写入边界**　用两个独立 Core 进程和回环服务控制同一缓存的响应顺序。迟到的 304 和内容未变的 200 均未改变新文件的内容、扩展属性或修改时间。若迟到的 200 与该进程原先的内容不同，仍可能以较旧的内容覆盖新缓存。重启会读到旧内容，后续刷新可恢复。阶段 3 提交 `ec2c739` 也能复现。原子替换保证单次写入完整，不能保证跨进程按服务端版本顺序发布。

### 阶段 5 交接

按[阶段 5 要求](../requirements/mihomo-integration-plan.md#阶段-5-规则集原生生命周期)核对工作区。阶段 4 的新增补丁与代码须一起使用。规则集仍由 [RuntimeProviders](../../Packages/WaylineKit/Sources/WaylinePersistence/RuntimeProviders.swift) 经原有地址回调、下载及内联快照路径处理，未迁移。T11～T16 仍精确命中[阶段 0 记录](#规则集下载备用和更新)。复验时保留 `HTTP T06 T07 T08 T09 T10 T18 T19`，按阶段 5 完成范围添加严格编号。若规则集也使用原生 URL 元数据，需一并核对与代理集合共用 URL 时的验证器归属。可参考原生载体绑定、私有目录暂存和原子发布，规则命中、备用内容和加载失败按规则集自身的契约独立验证。

## 阶段 5A 与 5B 复验及交接

从干净的本地 `main` 提交 `7aac7c3` 开始。对照本机模块缓存中未修改的 Mihomo v1.19.36，重点核对 `rules/provider/{parse,provider,classical_strategy}.go`、`component/resource/{fetcher,vehicle}.go` 和 `hub/executor/executor.go`。单删来源判断仍要在 Swift 模仿原生 YAML 逐行解析、指定出口和备用调度，因此合并 5B。依赖和移除条件见[外部规则集](../mihomo-native-integration.md#外部规则集)。

- [资源准备](../../Packages/WaylineKit/Sources/WaylinePersistence/RuntimeProviders.swift)仅提供所选来源目录。删除 Swift 的规则集请求、地址回调、解析、强制内联和内存有效期。保留顶层订阅下载与备份读取。下载引用按来源单独收集，目录索引 v13。HTTP 路径仅区分缓存，不与本地文件争用写入位置，删除相应冲突判断和过时中英文提示。
- [启动](../../WaylineCore/run.go)先接入运行规则、解析器与代理集合，再由[原生规则集](../../WaylineCore/provider_groups.go)初始化，避免执行器先下载一次或只记日志就开放监听。两批原生 HTTP 各有 20 秒超时，Swift 按需要预留启动时间，托管 Core 启动期限调整至 55 秒。关闭时一并关闭原生规则集。
- 复用阶段 4 的 Fetcher 绑定。新增[经典规则资源回调](../../WaylineCore/mihomo-rule-resource.patch)，同步 [source.py](../../WaylineCore/source.py) 和 [SOURCE.txt](../../WaylineCore/SOURCE.txt)。只给外部 classical 绑定，插入前核对地理库，原生解析后核对进程识别。完整行数检查仅用于内联规则集。编译摘要不跟随外部内容变化。

### 隔离结果

| 场景 | 观察 |
| --- | --- |
| T11～T15 | [临时 SubscriptionFiles 与回环矩阵](../../Tests/Runtime/mihomo_baseline.py)按本地与在线来源注册。每次离线检查零请求。两端运行均为一次请求、AB。覆盖本地、跨域、普通规则拒绝下载端口时显式 DIRECT、YAML `rules` 和 `payload`。跨域带备用时没有提前使用 BA。 |
| 503 对照 | 两端有备用时一次请求、BA。无备用时原生一次请求、BB，Core 一次请求并在开放监听前返回 `rule_provider:0:503`。[错误映射](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/RuleFailure.swift)按排序后的定义序号还原来源、版本和合并行，外部内容不套用备用条目的位置。 |
| T16 | 原生、Core 各两次请求，两个目标的实际出口均从 AB 换为 BA。保留允许两次以上的严格断言。只覆盖正常内容替换。 |
| 文件和格式 | [未打补丁的模块](../../Tests/Runtime/native.go)由文本生成 domain、ipcidr MRS。两种 MRS、两种行为的文本及 classical 文本和 YAML 在原生和 Core 均为 AB。覆盖 src、子规则内逻辑 RULE-SET。文件不存在时仍通过离线检查，换成指向相同内容的符号链接后启动失败。嵌套案例使用在线来源，保持本地子规则既有 UDP 出口保护。 |
| 依赖与归属 | [Swift 用例](../../Packages/WaylineKit/Tests/WaylineKitTests/RuleLocationTests.swift)实际导入本地文件、保存并重读，另一来源通过别名引用规则集，两份同名下载出口绑定到规则集所属来源。[禁网 Go 用例](../../WaylineCore/rule_diagnostics_test.go)验证外部 classical 跳过无效行后仍可命中、进程识别关闭、缺库及有效合成国家库命中。 |
| 同址下载 | 代理集合直连，规则集经刚加载的组成员 B 发出。不同头分别命中正确服务，刷新不携带共享 ETag。两份缓存为 0600，无共享验证器属性。将下载出口改为拒绝连接的节点，实际观察到失败尝试，只有代理集合直连请求到达，业务走备用 BA。 |
| 同址同内容补验 | 另以签名和竞态 Core 运行临时回环对照，两类资源请求头、URL、目录相同，响应同时包含代理成员和规则。仅规则集时首次无条件，随后带自身验证器收到 304。合并时两份缓存独立，连续三次请求均无条件。再次单独启动时先完整刷新，后续重建条件请求。 |

### 专项自查与复验

- 严格执行 `./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}`，HTTP 和 20 项全部达标。去掉 T11～T16 的旧差异容许分支。T06～T10、T18、T19 均保留。T16 达标不代表完整生命周期已验收。
- `./Scripts/test-runtime.sh --race` 通过。另以竞态 Core 跑规则集回环、文件格式与共享 URL，用禁网竞态程序运行 `TestExternalClassicalResources`。复用本轮验证后的生产代码，仅将新增补丁改为无上下文差异，重新生成 vendor 并按 SHA-256 核对补丁输出一致。
- 本机 macOS 15.7.7、x86_64、Swift 6.2.4、Go 1.27.5。执行 `./Scripts/build.sh` 和 `codesign --verify --deep --strict .build/Wayline.app` 通过。仅有 Command Line Tools，未运行完整 Xcode Scheme、另一架构实机、托管提权、界面或真实外部服务。未接管系统代理、DNS 或 TUN。
- 完整 `./Scripts/test.sh` 和 `./Scripts/test-configuration.sh` 复跑通过，均报告 13 个套件、757 项。配置集成两组 Go 测试通过，补跑独立 Swift 缺少 Core 的七项，仅 `trafficDiskReplay` 和 `serviceLibraryReleaseBundle` 按原条件跳过。首次配置集成把已在导入时拒绝的无效 NETWORK 条目用于测试内核定位，未到达内核。已改用编辑器接受而内核丢弃的正则，原 NETWORK、前缀和后缀样例在真实外部文件中核验。旧快照模拟下载断言已移除。
- 另用应用包内签名 Core 和临时 classical 文本，逻辑规则组合 TCP 与进程名。strict、always 的正反例分别走 A、B。off 时返回规则集加载失败。另用两种 MRS 互换行为声明并分别截断至 10 字节，四次均收到规则集加载失败。检查本地化目录中删除的四条文本均无 Swift 引用。
- `./Scripts/test-runtime.sh --stress` 通过。覆盖 30 次启动、100 次重载、1000 次请求与快照、签名进程和 Swift 会话。[缺失文件用例](../../Tests/RuntimeSessionTests.swift)确认冷启动报错还原到原来源的第二个规则集，消息不含路径，补回文件后同一候选可启动。保留 409 重启、回滚、失效手选和重新选择的断言。差异格式、链接和本地化目录检查均通过。

### 独立评审后的修复

[回环对照](../../Tests/Runtime/mihomo_baseline.py)新增 `classical_rows`。关闭进程识别，分别运行未修改的 v1.19.36 和经临时 SubscriptionFiles 编译的 Wayline 配置。每个案例 Wayline 离线零请求，运行两端各一次请求。AB、BA、BB 依次记录 `example.org` 和 `other.example.org` 两个目标实际收到令牌的出口。

| 评审反例 | 修复与观察 |
| --- | --- |
| 主资源混入无效行 | 删除补丁中逐行比较 Count 的分支。`DOMAIN,example.org` 与 `NETWORK,icmp` 混合时，无论有无备用均为 AB。无 YAML 头的单行响应触发原生格式错误，有备用为 BA，无备用原版 BB、Core 返回 `rule_provider:0:0`。 |
| 备用声明含无效正则 | [离线检查](../../WaylineCore/check.go)仅对内联规则集要求完整行数。备用域名与无效正则共存时，正常主响应 AB，503 时 BA。仅有无效正则且 503 时，原版 BB、Core 返回 `rule_provider:0:503`。保留内联丢行定位。 |
| 正则参数误判为依赖 | 主资源和备用均按 Mihomo 解析的类型核验。含 `geosite:foo` 或 `process-name,foo` 的两个正则分别在主响应与 503 备用中命中 AB。[禁网用例](../../WaylineCore/rule_diagnostics_test.go)同时检查 AND、OR、NOT 中的真实地理库和进程依赖。原生 GEOIP,LAN 不初始化数据库，合成国家库仍实际命中。 |

- 复跑 `./Scripts/test-configuration.sh`，两组 Go 和 13 个 Swift 套件通过。Swift 报告 757 项，仍仅上述两项缺独立输入跳过。该脚本调用完整 `test.sh`，本次没有单独重复无 Core 版本。最后补入的备用依赖与 LAN 用例随 `TestExternalClassicalResources` 在普通和竞态禁网测试中各复跑 13 个子项，全通过。
- `./Scripts/test-runtime.sh --race` 通过。竞态 Core 补跑规则集、格式、同址和 11 组新增对照，应用包签名 Core 另跑全部新增对照，结果一致。复跑 `./Scripts/build.sh` 和深度严格签名校验通过。复用本阶段同址同内容的跨进程验证、MRS 损坏和 strict、always 进程匹配专项记录，未覆盖环境同上。
- 严格矩阵 `./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}` 复跑通过，HTTP 和 20 项均无差异。T11～T15 各一次请求、AB，T16 两端各两次请求，AB 转为 BA。
- `./Scripts/test-runtime.sh --stress` 复跑通过，含 30 次启动、100 次重载、1000 次请求与快照、签名进程和 Swift 会话。冷启动文件缺失时，无备用和备用被全部忽略均定位到原来源、版本及第二个规则集，不显示条目序号、路径或正则内容。补回文件后原候选可运行。

### 首次复查后的进程依赖修复

首次复查通过原 11 组，但发现预查规则类型仍会把后来整行被忽略的进程条件记为依赖。v1.19.36 的 `classicalStrategy.Insert` 仅在 `payloadToRule` 成功时保留规则，逻辑构造函数会因任一子项解析失败而放弃整条规则。现在只在构造前检查可能初始化地理库的条件。进程依赖共用 [requireNoProcess](../../WaylineCore/provider_groups.go)，读取备用策略和发布前的新策略中实际保留的规则与逻辑子项，不重编正则、不按行数判定。见[补丁依据与移除条件](../mihomo-native-integration.md#外部规则集)。

[classical_rows](../../Tests/Runtime/mihomo_baseline.py)保留原 11 组，增加 5 个复查反例、1 个备用逻辑反例和 4 个真实依赖对照。每个案例独立注册临时来源，关闭进程识别。离线检查均无请求。

| 对照 | 未修改 v1.19.36 | Wayline |
| --- | --- | --- |
| 主资源同时有有效域名和 `PROCESS-NAME-REGEX,[bad`，分别无备用、有备用 | 各一次 AB | 各一次 AB |
| 备用域名与同一无效正则共存，主资源正常或 503 | 各一次，依次 AB、BA | 各一次，依次 AB、BA |
| 主资源混入 `AND,((NETWORK,icmp),(PROCESS-NAME,Example))` 并提供备用 | 一次 AB | 一次 AB |
| 503，备用含有效域名和逻辑规则，先是有效进程条件，后是无效域名正则 | 一次 BA | 一次 BA |
| 主资源保留有效进程正则或有效嵌套进程条件 | 各一次 AB | 各一次，均报 `rule_provider:0:0` |
| 备用声明保留同样两种真实进程依赖 | 各一次 AB | 均在请求前报 `process_lookup_failed` |

首次运行时，额外的备用逻辑样例含编辑器已拒绝的 `NETWORK,icmp`，未到达 Core。改用可导入的无效正则作为后一个子项，保持主资源的原始反例。新增逻辑子项回调（`33ec7ec:WaylineCore/mihomo-logic-children.patch`）只读已解析子项，未改上游插入、匹配或更新策略。

- 本机复跑 `./Scripts/test-configuration.sh`，两组 Go 及完整 Swift 包测试通过，13 个套件共 757 项。仍仅 `trafficDiskReplay`、`serviceLibraryReleaseBundle` 按条件跳过。复跑 `./Scripts/test-runtime.sh --race` 通过，另用禁网竞态构建运行 `TestExternalClassicalResources`，18 个子项通过，含进程条件先后两种顺序。
- 复跑本机构建和深度严格签名校验通过。签名 Core 与竞态 Core 分别通过最终 21 组对照。竞态 Core 补验六组文件格式，签名 Core 另用临时文件实测嵌套进程名，strict、always 的正反例分别走 A、B，off 返回 `rule_provider:0:0`。
- 修订备用样例后完整复跑 `./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}`，HTTP 和 20 项全部通过，新增与原有 classical 对照共 21 组。T11～T15 各一次 AB，T16 两端均两次请求，AB 转为 BA。`./Scripts/test-runtime.sh --stress` 通过，覆盖 30 次启动、100 次重载、1000 次请求与快照、签名进程、冷启动失败定位、同一候选修复重试及回滚。
- 本轮复用同址同内容跨进程缓存及损坏 MRS 专项记录。未另跑不注入 Core 的独立 Swift 包测试，未覆盖完整 Xcode Scheme、另一架构、提权托管、系统接管、界面或真实外部服务。

### 5A 与 5B 独立复查结论

独立构建未修改的 Mihomo v1.19.36 和当前 Core，隔离回环复跑 21 组，另补 6 组，全部通过。无效进程正则和整条被忽略的逻辑规则不再误拦主资源或备用。有效的嵌套进程依赖仍能识别，主资源因真实依赖失败时可用的备用内容实际生效。离线检查均为零请求。禁网复跑规则定位、原生 classical 内容及外部资源测试通过。原三项误拦和首次复查发现的进程依赖问题均已关闭。

### 交给 5C

[阶段 5C](../requirements/mihomo-integration-plan.md#5c-初始化错误更新与恢复)的后续验收结果见[阶段 5C 复验与交接](#阶段-5c-复验与交接)。以下为 5A 与 5B 结束时的交接要求。保留 HTTP 和 T01～T20 严格矩阵，继续区分新响应、缓存与备用的可观察状态。当前冷启动失败可定位到规则集，未给运行时下载内容编造行号。切换失败沿用旧会话恢复结果，尚未验证各类恢复后的内容状态。

- 补验实际超时、重定向、首次无缓存与缓存断网、运行中损坏和后续恢复。特别核对原生接受但未插入有效内容的响应与明确返回解析错误的差异。更新与恢复时继续核对新策略的实际进程依赖及失败后保留的旧内容。
- 核对正间隔更新、零间隔重用与刷新语义，以及重复应用、切换、关闭和重启时的更新任务、文件监听及在途请求。配置摘要只绑定声明和依赖，不能由其相等推断外部字节未变化。阶段 4 的跨进程迟到且内容不同的 200 覆盖较新缓存的边界仍在，本轮未增加写入排序。
- 复核下载依赖与独立 DNS、托管启动和恢复的组合。未扩展 Bundle、加密包、classical MRS 或阶段 6 的规则编译行为。
- [规则集表单](../../Wayline/Features/Subscriptions/RuleProviderForm.swift)既有提示“当前不会下载、更新或读取外部规则集”应后续核对编辑与运行语境，本轮未改界面。

## 阶段 5C 复验与交接

[5C](../requirements/mihomo-integration-plan.md#5c-初始化错误更新与恢复)已实施并完成本机验收，首轮独立评审提出的两项问题已修复并通过定向复查。沿用 5A、5B 的独立对照结论，本轮重跑严格矩阵和新增的生命周期用例。原生列使用未修改的 Mihomo v1.19.36，Core 列使用项目锁定的同版本和[集成适配](../mihomo-native-integration.md#外部规则集)。下列次数只统计对应观察窗口内的请求。

### 加载和分流

[严格矩阵](../../Tests/Runtime/mihomo_baseline.py)使用两个合成目标，每个字母依次表示该目标实际经过的回环出口。第一份内容命中第一个目标（AB），第二份命中第二个（BA），都未命中为 BB。检查分流同时检查服务端请求记录。

| 场景 | 实测结果 |
| --- | --- |
| T11～T15、文件格式和依赖 | 两端每例各一次请求，均为 AB。复跑 YAML 的 payload 与 rules、text、domain 和 ipcidr MRS、classical 主内容与备用对照。文件六组命中 AB，拒绝符号链接。离线只检查声明与备用依赖，无外部请求或更新任务。仅内联核验完整条数。跨来源映射、RULE-SET、嵌套子规则和逻辑规则沿用配置与运行回归。 |
| 代理与 DNS | 先绑定选择并加载代理集合，再经组 B 下载规则集。共享 URL 分别核对出口，指定出口拒绝时走备用。[独立 DNS 回环](../../Tests/Runtime/run.py)复现节点解析等待新图、而新图等待下载完成的问题。修复后冷启和替换各一次节点查询，经 B 取得 204，普通规则仍拒绝该目标。未提前授权代理 DNS 路由。 |
| 重定向与零间隔 | 两端相对重定向均经 B 发出两次 GET，分流 AB。零间隔旧缓存重启零请求，仍为 AB。损坏缓存后重定向再遇 503，两次请求后为 BA。手动更新订阅的集合刷新标记不用于规则集。 |
| 无缓存与备用 | 单次 503 有备用时 BA。无备用时原生记录错误后 BB，Core 在开放监听前报告规则集和 503。单次超时原生约 20.2 秒后 BB，Core 约 20.3 秒后报告超时。失败定位到来源、修订和规则集，不推测响应行号。 |
| 空内容 | 204 空响应有效，覆盖备用后 BB。修复原存储层丢弃零字节缓存的问题，重启零请求仍为 BB。原生跳过的行不计进程依赖，整份策略也可能为零条。 |
| T16 与连续更新 | 两端均两次请求，AB → BA。扩展用例初次 AB，第 2～4 次依次为解析错误、未开启识别的有效进程规则和缺库的 GEOIP，均保留 AB 和原缓存。第 5 次原生跳过无效 NETWORK 行后发布零条，BB。第 6 次恢复 BA。第 7 次条件请求在关闭时断开，缓存保持，随后 1.2 秒未见新请求。 |
| 正间隔与过期缓存 | 先使用 BA。强制刷新和已到期的定时更新共两次 503，继续 BA，第三次成功后为 AB。另用正间隔缓存关闭回环 HTTP 服务后重启，连续采样先见加载缓存，再见刷新失败，实际分流仍为 AB。沿用原生时序，不增加重试。相同内容或有效 304 不另报新策略。 |

### 会话、状态与边界

- [文件更新回归](../../WaylineCore/rule_diagnostics_test.go)在实际匹配中原子换文件。修改前竞态检测报告原生更新回调写策略与 Match 读取冲突，改为原子发布后通过。原生异步事件不能可靠还原每次发布时的条数。现在按实际发布记录文件、HTTP 响应、缓存及条数，另报备用和失败原因。日志受容量和级别限制，不证明远端内容最新。
- [会话回归](../../Tests/RuntimeSessionTests.swift)重复应用复用同一会话，只收到一次文件加载。换文件后切换到被占端口，恢复会话重新读取到不同条数，DNS 版本更新。移走文件再切换，恢复也失败，保留规则集定位并撤销会话与 DNS 授权。声明摘要相同不能推断外部字节相同。关闭由原生 Provider 释放监听和更新任务。启动中撤销会断开在途请求，未开放监听或写入缓存。
- 来源目录仍持有文件和缓存，声明路径只参与 HTTP 缓存身份。复验缓存归属和 0600 权限。另以两个绕过桌面会话锁的独立 Core 同时冷启、共享缓存，第二个先返回 BA，第一个迟到的不同 200 写回 AB，重启零请求读到 AB，共两次请求。阶段 4 边界仍在。桌面替换先停旧会话，代理预览不加载规则集，本轮未引入跨进程排序或推测服务端版本。
- 托管路径覆盖管道失败帧、超时诊断传递与锁释放，恢复由非提权签名会话验证。未启动提权服务、接管系统网络或实测真实 TUN。独立 DNS 只验证已配置的直连节点服务器，不推断依赖尚未授权代理图的上游能完成冷启。

### 复验范围与下一阶段

- `./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}` 通过，20 项无已知差异，HTTP 附加检查通过。另以竞态构建重跑规则集生命周期通过。
- `./Scripts/test-configuration.sh` 两组 Go 检查通过，完整 Swift 13 套件 757 项通过，按脚本跳过 trafficDiskReplay 和 serviceLibraryReleaseBundle。单独运行过 `./Scripts/test.sh`，最终 Swift 结果以配置集成中复跑为准。
- `./Scripts/test-runtime.sh --race` 和 `./Scripts/test-runtime.sh --stress` 通过，含签名回环、独立 DNS、会话恢复以及 30 次启停、100 次重载、1,000 次短请求与连接查询。
- macOS 15.7.7 x86_64 本机构建与深度签名校验通过。仅有 Command Line Tools，未跑 Xcode 共享 Scheme 或 arm64。隔离预览装载实际 SourceEditor，检查简中与英文、浅色与深色的 HTTP 详情、文件编辑和 HTTP 高级设置。运行错误经事件、诊断和会话断言核对，未在真实接管界面触发。
- 阶段 5 已验收。[阶段 6](../requirements/mihomo-integration-plan.md#阶段-6-配置编译与策略组)尚未实施。后续调整编译时保留来源映射、声明与有效内容的区别、有效依赖和原生跳过行为，以实际出口与恢复结果复验。

### 5C 首轮评审修复

- **地理依赖误拒**　原预检把普通子条件视为总能解析，导致扫描到原生不会构造的后续地理条件。修复前[文件测试](../../WaylineCore/rule_diagnostics_test.go)的无效 NETWORK 后接 GEOIP、无效正则后接 GEOSITE、嵌套失败后接 IP-ASN 均误报 geo。现由[原生子条件解析](../../WaylineCore/provider_groups.go)把实际错误交还逻辑父项，三例均保留有效域名。先到 GEOIP 后遇无效 NETWORK 仍要求数据库。备用声明和运行时内容共用此逻辑，未改 Mihomo 补丁。
- **真实出口与事件**　[对照脚本](../../Tests/Runtime/mihomo_baseline.py)新增六组冷启。两个无效前置条件分别带或不带备用，原生和 Core 都各一次 GET 后 AB。Core 报 HTTP 一条，零间隔重启报缓存一条，未增加 GET。可导入的备用中无效正则后接 GEOSITE，主响应正常时 AB，503 时 BA 并报告备用，两端各一次 GET。Core 离线检查零请求。正间隔依次返回第一份域名、第二份域名带无效 AND、第二份域名移除无效行。两端实际均为 AB → BA → BA，三次 DIRECT 请求。Core 每次发布一条，缓存字节与各次响应一致。另保留真实缺库、进程依赖及失败保留旧策略的反例。
- **恢复原因丢失**　[签名会话回归](../../Tests/RuntimeSessionTests.swift)保留声明，利用候选停止后、恢复前的有效性回调更换隔离文件。候选第 1 组解析失败，恢复第 2 组缺地理库。[会话](../../Packages/WaylineKit/Sources/WaylineRuntime/RuntimeSession.swift)依次显示新配置和恢复原因，定位指向候选第 1 组。候选端口占用而仅恢复有规则诊断时定位第 2 组。两者会话均停止，DNS 授权撤销。候选加载失败但恢复成功时，保留候选诊断、已恢复的运行会话及 DNS 授权。使用打包的双语资源和实际 WaylineNotice 在隔离窗口检查长消息换行，未在用户运行中的主窗口制造故障。
- **文件监听边界**　复用首轮评审两端对照并核对原生 Fetcher 和 fswatch 源码。使用备用时，父目录存在可监听后续补入的文件，父目录缺失时补齐后需重启。本轮未另加监听或重试。跨进程迟到响应限制沿用上文记录。
- **本轮复验**　重跑上述严格矩阵、配置集成（含完整 Swift）、运行竞态、生命周期竞态和压力套件，结果与上文一致。压力套件包含新增的双规则集签名会话回归。另用 `go test -mod=vendor -race -count=3 -run '^TestExternalClassicalResources$'` 复验依赖顺序。重新构建本机应用并校验签名，复用未变的表单验收。本轮未重复跨进程迟到响应实验、未提权或接管网络。

### 5C 独立复查结论

以 `c004a03` 为开发基线。独立复查通过 26 组 classical 回环对照和 22 个依赖竞态测试子项。两类连续更新均为三次请求，实际出口依次为 AB、BA、BA，发布事件和缓存字节一致。另用签名 Core 和真实会话核对双重失败、仅恢复有规则诊断、恢复成功三条路径，诊断顺序、定位、会话和 DNS 授权均符合预期。地理依赖误拒和恢复诊断丢失均已关闭。完整矩阵、全量 Swift、压力测试和双语窗口复用上文开发复验结果。

## 批次 14 规则解析与校验

[阶段 6.1](../requirements/mihomo-integration-plan.md#61-精简规则解析和校验)已通过独立评审和定向复查。起点为干净的 `main@b191eec90a687eb4d1230cbdc06c60568194c999`。先在临时目录保留该版 fixture、Core 和未打补丁的 v1.19.36，再用相同合成输入对照。原生侧由 [native.go](../../Tests/Runtime/native.go) 在 `-mod=readonly` 下构建，Core 使用正常 vendor。未改上游和补丁。下文 AB 表示两个不同域名的随机令牌分别经回环中继 A、B 到达目标。

### 原生与编译结果

[回环对照](../../Tests/Runtime/mihomo_baseline.py)的 routing_rules 在进程识别关闭时通过 SUB-RULE 进入子表，用 AND 组合待测条件和域名。control 使用 NETWORK,TCP。rule_ranges 另覆盖主规则与内联 classical。首轮五个误拦样例及对照在原生侧和改后均为 AB，改后禁网检查通过。

| 输入 | 改前 | 处理依据 |
| --- | --- | --- |
| DOMAIN-REGEX 中的 `geosite:foo` | offline_unsupported/sub-rules | 删除把地理关键字直接当成依赖的判断。保留候选筛选，按原生字段和逻辑构造顺序检查 |
| DOMAIN-REGEX 中的 `process-name,foo` | check 有效，启动 process_lookup_failed | 删除整棵 YAML 的进程正则扫描。用 RuleWrapper.Unwrap、已解析子表和 5C 已有的策略及子项遍历 |
| SRC-GEOIP,LaN | 编译 geodata_required | 原生 NewGEOIP 对 lan 直接返回。Swift 和 Core 都按实际条件判断，其他地理条件仍检查库 |
| IN-TYPE,HTTP / SOCKS | 合并被阻止 | NewInType 按项去空白。保留原文与编辑提示，菜单按同一选项判断勾选 |
| DST-PORT,[1-65535] | 内联声明被阻止 | NewUnsignedRanges 接受方括号。仅规则文本按原生端点处理，个人表单不变 |

- [Swift 回归](../../Packages/WaylineKit/Tests/WaylineKitTests/RuleLocationTests.swift)核对原文、改写、无效选项、超界、个人表单和本地来源。目录摘要版本更新到 v14，随校验语义重建。不可变内联快照不再重复核验三种入站条件。编辑和导入仍提供具体反馈。[禁网回归](../../WaylineCore/rule_diagnostics_test.go)检查真实依赖及主表、调用条件、子表和内联的同形正则。保留空端口段、倒序、DSCP 通配、参数拼写和适用范围的编辑诊断。原生会忽略空段、交换端点、将通配视为不限或忽略拼错的 no-resolve，无法等价发现错误。
- routing_errors 在第 2 条放无效正则。原生主表和子表拒绝，内联策略跳过该条。Core 改前后分别报 invalid_rule、invalid_rule、provider_content，index 均为 1，后两项 group 为 0。保留内联行数检查与丢行定位。来源定位继续用同候选的版本、修订、定义和行号，保护行指回原条件。外部实际内容保持 5C 原生跳行与发布策略。
- [MihomoRules](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoRules.swift)不改变生成顺序。普通订阅的 UDP 指向不支持 UDP 的 A 时，原生和生成规则均继续走 B。本地同文档有相邻保护，目标零收包。子表 MATCH,A 返回后由主匹配器跳过 A，原生和订阅走 B，本地报 subrule_udp。非内置最终 MATCH,A 在原生隐式直连，两种来源的生成规则都零收包。支持 UDP 的最终 B 三侧均走 B。没有把本地导入与订阅统一的产品依据，保留差异。个人规则保留指定出口和仅 UDP 的拒绝保护。
- routing_policy 中，关闭识别的 PROCESS-NAME 和无标记的 REMATCH-NAME 在原生继续走 B，Wayline 分别报 process_disabled、unsafe_rule。没有将内核未命中当成已执行用户条件。内部「跟随其他流量」的原生显式 rematch 和 Core 根据边界生成的 rematch 均跳过第二条个人规则，实际走 A。保留专用名称及表边界。两个入口共享末尾，删除第二次扫描，仍核对首个 MATCH、终止出口和从第二入口可达的 UDP 保护。

### 实际命中和性能口径

- 另在临时原生驱动中读取 `statistic.DefaultManager.Snapshot()`，与 Core 的 `/connections` 按发起端口对照。连接保持到目标回送令牌后再读。NETWORK、SRC-GEOIP、IN-TYPE、两种正则和方括号端口分别放在子表 AND 中。两端各 12 次均报告 SubRules，每对出口 AB。主表记录不能唯一证明子表内行号，未根据出口推断精确位置。
- macOS 15.7.7 x86_64，Swift 6.2.4、Go 1.27.5，Debug，改前和改后使用同一台机器、同一批合成配置。计时包含系统负载、签名进程启动及缓存影响，有其他验证并行，不能据一次观测推断提速或回退。以下为后续批次可重复的入口。
- [集合基准](../../Tests/RuntimeSessionTests.swift)用 N0 至 N499 的 HTTP 内联集合、两个 select、DOMAIN 和 MATCH。`./Scripts/test-runtime.sh --benchmark-providers` 各测一次解析合并、编译、启动和手选。[采样脚本](../../Tests/Runtime/provider_benchmark.py)记录子进程 CPU 与最大 RSS，每 20 ms 采样驱动及其子进程的 FD 和套接字。RSS 不是所有进程同时占用之和。
- 另按相同来源 ID 用 [fixture](../../Tests/RuntimeFixture.swift) 编译并读取 `/wayline/groups`。用仅端口不同的对照副本（8080 + 序号）反查运行名。两版均为 DIRECT、REJECT、N0 至 N499 共 502 个，另一组为 N0 至 N499 共 500 个，两组有序运行名逐项一致。该配置未声明自动检查，基准脚本不统计健康任务。另以改前源码的 Go overlay 和对应 fixture、改后压力脚本分跑 [TestProviderCompareHealth](../../WaylineCore/provider_native_health_test.go)。原始和生成图均保留两个各含 24 个成员的集合的交错顺序，手动触发一轮各 24 次 HEAD，峰值并发 20，完成后 0。中途关闭在 20 次停止，替换图无旧历史。
- `./Scripts/test-runtime.sh --benchmark` 用 DIRECT 和 REJECT 的 Pick 组及 MATCH，连续七轮启动、选择 REJECT、重载到直连、停止。只输出各段耗时，不独立统计编译、资源、检查任务、出口和诊断。另用 `./Scripts/test.sh --filter classicalRuleCompilationSample` 测 1,000 行内联 AND，预热后五次，逐次核对 YAML 相同。

| 样本 | 改前 | 改后 |
| --- | --- | --- |
| 500 节点，解析合并 / 编译 / 启动 / 手选（ms） | 216.24 / 359.04 / 2881.99 / 410.03 | 200.83 / 318.18 / 2364.67 / 355.83 |
| 编译字节 / CPU 秒 / 最大 RSS MiB / 采样峰值 FD / 套接字 | 111104 / 4.043 / 319.96 / 35 / 18 | 111104 / 3.406 / 320.35 / 23 / 12 |
| Pick 启动，中位数（范围），ms | 1336.74（1227.28–2379.13） | 1265.35（1219.66–1908.93） |
| Pick 手选，中位数（范围），ms | 5.07（4.33–6.61） | 4.94（4.04–5.31） |
| Pick 重载，中位数（范围），ms | 3.33（2.78–802.18） | 3.35（2.47–969.87） |
| Pick 停止，中位数（范围），ms | 15.32（13.36–20.36） | 13.16（12.64–18.41） |
| 1,000 行编译，中位数（范围），ms | 107.58（94.75–127.47） | 82.51（78.86–84.61） |

### 验证和交接

- `./Scripts/test-configuration.sh` 的回环和禁网两组 Go 测试均通过。复用其中完整的 `./Scripts/test.sh`，13 套件报告 759 项通过，脚本跳过 trafficDiskReplay 和 serviceLibraryReleaseBundle。新增 Swift 用例和签名检查定位均实际命中。
- `./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}` 最终脚本通过，20 项零已知差异，HTTP 附加检查通过。原生错误只比较位置前缀。另用竞态 Core 重跑规则分流及 rule_lifecycle，更新 AB → BA → BA，两侧各三次请求，拒绝更新后旧策略继续可用，过期缓存恢复、超时和撤销启动均通过。
- `./Scripts/test-runtime.sh --stress` 包含常规运行、编译器到目标的分流、签名进程和会话测试。严格与始终模式的进程匹配、失效重载、候选及恢复双重错误、文件修复后重试、DNS 撤销均通过。压力段 30 次启动、100 次重载、1,000 次短请求与快照。复用该脚本中的常规路径。另跑 `./Scripts/test-runtime.sh --race` 通过，规则相关 Go 测试另以 `-race -count=3` 通过。压力与首轮矩阵使用目录版本递增前的 Swift 快照，版本变化只影响持久化目录摘要，后续完整配置、最终矩阵及应用构建已含 v14。
- `./Scripts/build.sh` 与 `codesign --verify --deep --strict .build/Wayline.app` 通过。用本机 Debug 对象在隔离窗口装载实际 RuleForm，带空格的 HTTP 和 SOCKS 同时勾选，取消 HTTP 后得到 `IN-TYPE,SOCKS,DIRECT`。未改文案和布局，未复跑英文、完整应用导航和其他界面。只有 Command Line Tools，未跑 Xcode 共享 Scheme 或 arm64 应用。未做真实接管、外网请求或提权验证。
- 批次 15 沿用上述集合顺序、健康请求和实际出口对照，另核对同 URL 期望 204 与 403 的共享差异。批次 16 保留错误序号到来源版本的映射、选择变化和恢复验证，不能用小组切换耗时替代集合编译数据。两批均未实施，未进入阶段 7。

### 批次 14 首轮评审后的分段空白修复

- 独立评审未发现新增阻断，另复现既有端口和 DSCP 误拦。用收尾前的 Swift 模块确认，`DST-PORT,[1-2]/\t[3-65535]`、`DST-PORT,1-2/\t3-65535` 和 `DSCP,[0]/\t[1-63]` 在普通与 classical 编辑均报错。此处 `\t` 表示一个实际制表符。
- [范围检查](../../Packages/WaylineKit/Sources/WaylineDomain/MatchValidation.swift)仅对 Mihomo 文本按 v1.19.36 的 `common/utils/range.go` 先去除每段首尾空白。按连字符拆分后仍只清理端点两侧的方括号和普通空格。保持原文、个人表单、空段、倒序、段数和越界诊断。
- 重新构建 Swift fixture，复用未变的原生与 Core 二进制。[rule_ranges](../../Tests/Runtime/mihomo_baseline.py) 将以上三组和原有方括号对照各放入主规则与内联 classical。八组生成配置均通过禁网检查，两侧真实回环均为 AB。`DST-PORT,1-\t2`、`DSCP,[0]/[1-\t63]`、`IN-PORT,[\t1-2]` 三组端点内部制表符在原生主表被拒，Core 报 invalid_rule。另直接把这三条分别放在内联声明第 2 项，原生接受配置，Core 均定位到 provider_content、group 0、index 1。
- 本次重跑 `./Scripts/test.sh`，13 套件报告 760 项，9 项按条件跳过。另注入签名 Core 定向复跑 ruleLocationsFromIsolatedCore 和 nativeRangeWhitespaceIsLimitedToSegmentEdges 均通过，覆盖改写保真、端点内部空白、越界、空段、倒序和个人端口表单。重跑本机 x86_64 构建、深度签名及文档校验通过。
- 此次仅变更 Swift 文本校验和对照样例。其余 6 个依赖配置集成环境的 Swift 测试、Go 套件、HTTP 与 T01～T20、运行竞态、压力及性能对照复用上文结果，未重跑整套。trafficDiskReplay、serviceLibraryReleaseBundle、完整 Xcode 和 arm64 应用仍未验。
- 独立评审验证了 v13 摘要触发 v14 重建并重读四条已有规则。定向复查确认分段制表符在普通规则与 classical 编辑中均能保留，个人表单行为不变。八组回环对照均为 AB，五个无效端点或越界反例都定位到内联声明第 2 项。分段空白误拦和校验范围文档遗漏均已关闭。

## 批次 15 纯内联集合与策略组

[阶段 6.2](../requirements/mihomo-integration-plan.md#62-精简纯内联集合和策略组展开)起点为干净的 `main@12d05dc618b99b8493c31f30063a61f9733ec61d`。保留改前 Swift 模块、fixture、签名 Core 和集合对照结果，在同机使用同批合成输入。未改 Mihomo、补丁或依赖版本。以下手动健康轮次关闭统一延迟，不启动定时器。仅使用回环和临时目录。

### 精简与误拦

- [编译器](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProviders.swift)将适配器参数留在集合的 `override` 中，由 v1.19.36 的 `adapter/provider/override.go` 解码后逐行应用。删除 Swift 逐成员复制参数的循环。单独保留名称与拨号改写，前者要在原名丢失前绑定成员和默认值，后者参与来源 DNS、循环依赖与资源归属检查。原生、改前和改后的 SOCKS5 单项核对 UDP 关闭、TFO 开启和 routing-mark 25。[新增对照](../../WaylineCore/provider_compare_test.go)另核对 MPTCP、接口、反向覆盖 UDP 与原有标记。未实际通过指定网卡、MPTCP 或限速协议传输。
- `override.dialer-proxy` 为空且成员有旧 `dialer_proxy` 时，原生写入精确空键，改前 Swift 仅去掉精确键导致 Core 报 offline_unsupported/proxy-providers。[节点编译](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProxies.swift)在去除空键时一并去掉被遮蔽的别名，实际拨号代理为空，回环 CONNECT 到 A。未被清空的引用仍走原有依赖检查。纯内联产物直接夹带改名、拨号覆写仍被拒绝。
- v1.19.36 的 GroupBase 对兼容 Provider 跳过逐集合包含筛选，单段不全局去重。删除 Swift 为重复权重生成的完整单段清单和 [Core](../../WaylineCore/check.go) 强制要求该前缀的检查。旧版完整前缀仍可读，缺项前缀、外来成员、重复集合项仍报 group_content。更新[旧断言](../../Packages/WaylineKit/Tests/WaylineKitTests/ProviderIntegrationTests.swift)，直接核对重复位置与实际筛选。多段有重复时仍保留完整前缀，筛空也要保留第二个 Provider，否则全局去重失效。单段保留已有集合以免删掉最后一个 `use` 改变兼容成员使用的默认检查地址。
- 大组复现用显式 A、include-all-proxies、单段 `^(A|N)` 和含 N0 至 N5799 的内联集合，均为 direct，轮询。改前把 5,802 个位置再次列入正则，乘积超过 2²⁵，报 unsupported_filter。改后不生成筛选清单，原有预算不变，禁网检查通过。未改版模块直接解析原文和编译产物均为 5,802 项，前两个位置同一适配器，余下逐项匹配集合顺序。该大组只验解析与身份。小组 A 为 HTTP，B、C 为 direct，单段重复 A 在原文和编译后均为 A、A、B、C，六次 GET 路径为代理、代理、直连、直连、代理、代理，四次 CONNECT。多段重叠且集合筛空时只有 A、B，六次请求交替，三次 CONNECT。
- [健康筛选](../../WaylineCore/provider_native_health_test.go)使用带一个前导空格的 ` ^A`。同址时原生不注册额外任务，改前报 unsupported_filter。改后组仍筛空回退 REJECT，集合收到一次 HEAD。换成不同地址，原生额外任务修剪空白，两个地址各一次 HEAD，组仍筛空。此时单一运行名清单无法同时表达两套目标，保留原有诊断。

### 保留依据与回环对照

- 集合按原名及 YAML 类型筛选，改名后同一行可再次命中。组按改名后名称和适配器类型排除。多段全局先按名去重再排除，互换来源可改变实际出口。正则反向引用、Unicode 折叠与单词边界仍有不同，保留不确定诊断。显式成员和集合混用时，若原生分段会把集合移到显式前缀之前，仍报告无法确认，避免改变既有显式优先契约。不能将生成的身份当成原名筛选。
- 含外部集合的组继续以 [bindTitles](../../WaylineCore/provider_groups.go) 向原生组提供名称，保留运行 ID。原生 Selector 对重名取首项、失效回退首项，无法替代跨来源手选、更新后重新绑定及已选成员拨号路径检查。重复改名、筛掉的同名项和空组回退也无法仅凭组内名称区分。未调整手选重启与恢复、来源 DNS 或 Provider 生命周期。
- 同 URL 单成员返回 204，显式顺序注册 204、403 时共享一次 HEAD，两组均判活，隔离两次，仅前组判活。另用两个 HTTP 回环中继 A、B 分别对同一地址返回 204、403。两个 fallback 组由上层 select 依次切换。共享时每个中继各一次 HEAD，先注册的期望生效，两组共用各成员的一条历史。未修改模块本次先注册 403，两次 CONNECT 均走 B。组内副本使每个中继各收到两次 HEAD，每组每个成员的整体及对应 URL 历史各一条，分别只有 A、B 判活，切换出口 AB。保留隔离，待上游能分别保存期望、任务范围、周期和历史并通过同例后再合并。
- 两组各 24 个成员交错排序的原始与编译图，均手动发起两个集合各一轮，每个地址 24 次 HEAD，峰值并发 20，结束为零。中途关闭在 20 次停止，新图无旧历史。隐藏 DIRECT 和重复 A 的兼容列表为 DIRECT、A、A、B，实际四次 HEAD，历史条数 1、2、1，只有 A、B 可选。隐藏项仍不授予独立手测或 DNS 出口资格。
- 固定来源 ID，按批次 14 的 500 节点两组样例另读 `/wayline/groups`，用只改端口为 8080 加序号的副本反查运行 ID。改前后均为 DIRECT、REJECT、N0 至 N499 和 N0 至 N499，502、500 项逐一相同。把第二个生成组的默认项替换为不存在的名称，两版均报 invalid_selection/proxy-groups、index 1。把同一集合前两行运行名改成相同值，均报 provider_content/proxy-providers，仅定位到区段。编译器未生成的改名覆写均报 offline_unsupported/proxy-providers。

### 对照方法和验证范围

- macOS 15.7.7 x86_64，Swift 6.2.4，Go 1.27.5，Debug。以 `GOWORK=off GOPROXY=off` 运行。除常规 vendor 外，在临时目录分别用两版的 [成员与出口](../../WaylineCore/provider_compare_test.go)和[健康用例](../../WaylineCore/provider_native_health_test.go)构建 `go test -mod=readonly -c`。临时驱动的解析函数直接使用未修改的 v1.19.36 `config.Parse`，离线检查调用对应签名 Core 的 check，使用对应 Swift fixture 和运行套件的回环沙箱。两套均通过。另用未修改模块直接观察大组和覆写参数。同址两组的实际切换用例也用改前 fixture 单独跑过。
- `./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}` 通过，20 项零已知差异，HTTP 附加检查通过。T06～T10 覆盖 URI、Base64、筛选、备用引用、无关手选失效、必要路径拒绝及重选恢复。T17～T19 覆盖健康隔离、同名更替、实际出口、来源 DNS 和握手。混合组继续对照静态、内联与文件集合成员和身份。
- `./Scripts/test-runtime.sh --race` 通过，含三轮 Provider 和 DNS 冷启动健康用例。另用 `-race -tags wayline_compare -count=3` 定向复跑集合健康、隐藏成员、参数覆写、同址切换及 TestServiceProvider 系列，含新旧清单和不允许残留的覆写。应用 `./Scripts/build.sh` 及 `codesign --verify --deep --strict .build/Wayline.app` 通过。
- `./Scripts/test-runtime.sh --stress` 通过。复用其中的普通运行、Swift 到目标、签名进程和会话测试。压力段 30 次启动、100 次重载、1,000 次请求与快照。验证热替换拒绝、重启和撤销 A/B/A，旧手选失效、409 转重启后目标消失与回滚、备用组重选、空组 REJECT 和 DIRECT、DNS 撤销。
- `./Scripts/test-configuration.sh` 首轮两组 Go 通过，Swift 返回成功但只发现 0 项，未采纳该结果。最小 Swift Testing 用例也能复现。精简环境单跑发现旧断言仍要求成员行写入 UDP，且临时目录缺少合成国家库。将[断言](../../Packages/WaylineKit/Tests/WaylineKitTests/ProxyCompilationTests.swift)改为核对两个集合副本及成员行，实际 UDP 由 Go 对照确认。最终用下列命令重新生成合成库，回环与禁网两组 Go 通过。复用其中完整的 `./Scripts/test.sh`，13 套件报告 761 项通过，含新增用例及签名 Core 校验。trafficDiskReplay、serviceLibraryReleaseBundle 按条件跳过。未修改测试发现机制。

```sh
env -i PATH="$PATH" HOME="$HOME" TMPDIR="$TMPDIR" USER="$USER" GOPROXY=off SWT_USE_LEGACY_TEST_DISCOVERY=1 ./Scripts/test-configuration.sh
```

### 同机性能

沿用[批次 14 口径](#实际命中和性能口径)。`./Scripts/test-runtime.sh --benchmark-providers` 每版一次，`--benchmark` 每版七轮，表中多次计时列中位数和范围。前者统计驱动及子进程 CPU、最大 RSS 和每 20 ms 的描述符采样，后者为 DIRECT、REJECT 两项的 Pick。两者均不统计健康任务，独立检查次数见上。两版均有其他验证并行，改后 Pick 测量与 Swift 全量编译重叠。

| 样本 | 改前 | 改后 |
| --- | --- | --- |
| 500 节点，解析合并 / 编译 / 启动 / 手选（ms） | 202.34 / 331.77 / 2311.11 / 354.02 | 207.95 / 345.98 / 2430.95 / 374.40 |
| 编译字节 / CPU 秒 / 最大 RSS MiB / 采样峰值 FD / 套接字 | 111104 / 3.535 / 320.29 / 23 / 12 | 111104 / 3.707 / 319.42 / 23 / 12 |
| Pick 启动（ms） | 2165.37（1430.29–3205.53） | 2711.65（1868.75–4276.41） |
| Pick 手选（ms） | 6.27（5.24–8.39） | 7.85（7.47–10.51） |
| Pick 重载（ms） | 3.97（3.60–1150.99） | 5.19（4.70–1043.59） |
| Pick 停止（ms） | 19.67（14.36–21.35） | 22.34（17.85–45.86） |

标准样例没有参数覆写或重复成员。另用临时 [fixture](../../Tests/RuntimeFixture.swift) 驱动对照两版 Debug 模块，固定来源 ID，使用 500 节点两组并增加 TFO、MPTCP、routing-mark 25 和 skip-cert-verify。另测与 classicalRuleCompilationSample 相同的 1,000 条 AND。每组预热后编译五次，逐次核对与本版第一次的 YAML 一致。输入序列化与会话基准不同，字节数仅在同一行内比较。

| 补充编译样本 | 改前字节 / 中位数（范围）ms | 改后字节 / 中位数（范围）ms |
| --- | --- | --- |
| 500 节点四项覆写 | 217139 / 1070.67（981.57–1254.62） | 123355 / 623.73（604.65–721.97） |
| 1,000 条内联 classical | 54410 / 321.67（297.36–347.27） | 54410 / 304.44（291.08–353.31） |

为核对并行负载影响，在上述检查结束后从 [RuntimeSessionTests.swift](../../Tests/RuntimeSessionTests.swift) 单独取相同的端口分配、输入构造和两段基准代码，分别链接保存的改前后模块，使用各自的签名 Core。串行复测标准集合样例，沿用 [provider_benchmark.py](../../Tests/Runtime/provider_benchmark.py)，六次均为 111104 字节。

| 复测顺序 | 解析合并 / 编译 / 启动 / 手选（ms） | CPU 秒 / 最大 RSS MiB / 采样峰值 FD / 套接字 |
| --- | --- | --- |
| 改后 | 311.51 / 539.12 / 4167.44 / 615.84 | 5.547 / 319.83 / 23 / 12 |
| 改前 | 197.51 / 327.70 / 2398.70 / 391.26 | 3.733 / 319.57 / 24 / 12 |
| 改前 | 197.47 / 324.14 / 2366.97 / 363.16 | 3.554 / 319.72 / 27 / 14 |
| 改后 | 221.51 / 345.00 / 2445.96 / 393.49 | 3.751 / 319.17 / 23 / 12 |
| 改后 | 198.23 / 415.00 / 2715.44 / 465.75 | 4.075 / 319.74 / 35 / 18 |
| 改前 | 207.95 / 434.24 / 2642.59 / 369.01 | 3.946 / 320.23 / 23 / 12 |

- 串行 Pick 每版每次七轮。先改后再改前，启动、手选、重载、停止中位数依次为改后 1795.95 / 6.62 / 3.98 / 17.69 ms，改前 1348.17 / 4.96 / 3.11 / 15.86 ms。换序后改前 1314.41 / 4.97 / 3.99 / 14.27 ms，改后 1169.83 / 4.49 / 3.47 / 12.99 ms。
- 串行覆写编译中位数改前 410.74 ms、改后 290.03 ms，classical 分别为 90.04 和 82.18 ms。字节数与上表相同。带参数样例减少了 93,784 字节。无覆写大组的改后计时和 CPU 多次偏高，最高采样 35 个 FD、18 个套接字。首次复测连未改的解析合并也明显偏慢，Pick 换序后方向反转。样本少，系统负载、签名启动和缓存未固定，无法排除性能回退，也不能用单次峰值判断泄漏。

### 批次 15 独立评审

独立评审通过。复验未修改的 Mihomo v1.19.36、常规 vendor 的 20 项 Go 顶层测试和 41 项 Swift 定向测试，确认重复位置、拨号别名、实际出口及健康隔离符合预期。固定来源 ID 交错测量读取、组合和生成候选的进程 CPU，500 节点无覆写每版 10 次，中位数从 0.575 秒到 0.570 秒，产物逐字节相同。四项覆写每版 4 次，中位数从 0.740 秒到 0.655 秒。未发现稳定的编译性能回退，完整启动与手选仍需分开复测。

独立对照确认旧 Core 对含适配器覆写和省略重复前缀的新产物分别报 offline_unsupported 和 group_content。桌面使用随包 Core。托管启动前[比对签名哈希](../../Packages/WaylineKit/Sources/WaylineSystemProxy/ServiceFiles.swift)，[不匹配时跳过托管](../../Packages/WaylineKit/Sources/WaylineSystemProxy/HelperClient.swift)。启动路径依据源码核对，未实际执行升级或特权托管。

### 批次 16 交接

下一批复测普通组与大组时分开记录预检、编译比较和运行耗时，保留上述无覆写对照、旧清单、重名及来源身份、错误位置、健康历史、切换失败恢复样例。使用配套构建，保留旧 Core 拒绝新产物的对照。未提前调整预检、手选比较或阶段 7 的 DNS 与补丁。仅有 Command Line Tools，未跑完整 Xcode Scheme、arm64 应用或官方发布二进制。未提权、接管网络、访问真实订阅、验证公网或长时间运行。

## 批次 16 预检与候选比较

[阶段 6.3](../requirements/mihomo-integration-plan.md#63-精简重复预检和编译比较)代码已通过独立评审，性能验收见[阶段 8](../requirements/mihomo-integration-plan.md#81-自动化验证)。起点为干净的 `main@56a7ace3023e77e724735ab8c4a50461a43ab843`。A 为批次 15 前的 `12d05dc`，B 为本批改前，C 为本批工作区。A 从本地 Git 归档在临时目录构建，使用同一份 Yams 6.2.1 源码。分别保存 Debug 模块、fixture 与配套签名 Core。未改依赖、上游或补丁。

### 五项判断

- **预解析。** [Swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoCompiler.swift)从受版本约束的行读取节点，保留原名到运行身份的映射，改写集合、拨号及规则引用，按输出顺序保留来源位置。Yams 在改写前检查重复键和锚点，序列化后可能已丢失这些信息。组装后结构深度会变化，别名、克隆出口和隐藏健康成员还会引入依赖边。保留结构及依赖图审计。[Core](../../WaylineCore/check.go)用 YAML 树定位区段和序号，用 RawConfig 绑定资源、预览和手选，再按运行场景交给原生解析。禁网 check 无监听和实时集合，不能替代启动时加载及核验。兼容热替换仍走分项解析。
- **成员和数量。** 删除 Swift 依赖图审计中重新拆解运行名正则、构造可选集合、再判默认值的逻辑。[组编译](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProxies.swift)已从显式可选项和 groupPools 的可见项解析静态选择，包含跨来源、重名、失效和备用组处理。外部组在加载后核对。保留 Core 对真实适配器、旧清单前缀、重复位置、数量、顺序和拨号引用的核验。仅比较名称集合无法发现下面的反例。
- **单项手选。** 保留还原旧选择后重新序列化并逐字节比较，以及国家库摘要、写前基准摘要与写后实际成员核验。[新增对照](../../Packages/WaylineKit/Tests/WaylineKitTests/CompilationTests.swift)固定来源、库、监听和凭据引用，手选从 DIRECT 到 REJECT，仅改选择可复用，同时更换口令时必须完整校验。版本和手选差异不足以证明其他输入未变。真实会话还会先撤销旧认证监听。未增加缓存或另一套比较。
- **大小。** [启动帧](../local-runtime.md)和重载均以 16 MiB 为上限。Swift 编译、启动、重载复用 CoreProcess.configurationByteLimit，Go 离线读取复用 maxConfig，保留多读一字节。展开预算在按组复制节点和健康设置时生效，最终上限针对序列化字节。未发现需要提高限额的实际配置误拦。
- **候选版本。** 删除无消费者的格式常量和仅测试读取的目标副本。目标仍由 Bridge 在准备前校验，设置和偏好规则仍按目标编译，测试直接检查生成的 TUN 字段。内容摘要绑定 YAML 与国家库，用于离线成功结果复用和切换基准。来源版本、修订、覆写摘要与规则版本参与定位。模式、个人库、规则、服务库及集合声明参与状态发布或恢复。[恢复](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoBridge.swift)要求旧声明仍有效，同来源同版本也能改变 payload。外部内容在新进程重新加载。相同 YAML 仍须核对名称及 DNS 别名。

### 原生选择、资源与定位

- 同机 macOS 15.7.7 x86_64、Swift 6.2.4、Go 1.27.5。沿用批次 15 临时驱动，`GOWORK=off GOPROXY=off`，从 WaylineCore 用 `go test -mod=readonly -tags wayline_compare -c` 构建临时目录的[集合对照](../../WaylineCore/provider_compare_test.go)、[健康用例](../../WaylineCore/provider_native_health_test.go)和辅助文件。辅助文件导入 hub/executor，parseOffline 直接调用未修改 v1.19.36 的 config.Parse，check 和 checkedConfig 将相同字节交给配套签名 Core。使用运行套件的回环沙箱，B、C 各跑全部九个顶层用例，A 跑 CompiledSelector 和 StatusExits。
- 新增 TestProviderCompareCompiledSelector。两个回环 HTTP 中继分别标作 A、B，按 A、B 顺序声明。下表每行真实拨号一次，核对 Selector.Now、列表与 CONNECT 计数。三版结果一致。后面三行模拟损坏的**编译产物**，来源默认值失效仍按原约定处理。

| 输入 | 原生成员 / 出口 | Core 结果 |
| --- | --- | --- |
| 选 B | A、B / B | 通过 |
| 选不存在的名称 | A、B / A | invalid_selection，proxy-groups 第 1 组 |
| 第二行也叫 A，选 A | 仅 A / A | provider_content，仅 proxy-providers 区段 |
| 单段清单先 B 后 A，选 B | A、B / B | group_content，proxy-groups 第 1 组 |

- [500 节点样例](../../Tests/RuntimeSessionTests.swift)另用固定来源 ID 的 fixture 和空闲回环端口编译。三版均 111104 字节，逐字节相同。用端口改为 8080 加序号的副本反查 1000 个独立运行 ID，读取各版 `/wayline/groups`。First 为 DIRECT、REJECT、N0 至 N499，Second 为 N0 至 N499，分别 502、500 项，顺序逐项相同，当前项分别为 DIRECT、N0。第二个生成组改为不存在的默认值，三版均报 invalid_selection、index 1。集合前两行改为同名均报 provider_content，无虚构行号。第一次直接用默认端口遇到占用，改用隔离样例端口，未操作已有监听。
- 显式 A、include-all-proxies、节点 A/B 和内联 C，轮询单段筛选。A 产物含四项旧清单，三版 Core 都接受。B、C 省去清单，两版互通，A 拒绝并报 group_content、index 0。500 节点增加 TFO 覆写，三版配套校验通过，A 对 B、C 产物报 offline_unsupported/proxy-providers。继续使用配套内核。
- 同一 URL 两个中继分别返回 204、403。三版未修改模块的原文共享集合，每个中继一次 HEAD，本次均由 403 先注册，两组切换后 CONNECT 为 BB。期望的注册顺序可能变化。编译后每个中继两次 HEAD，每组每个成员的整体历史和该 URL 历史各一条，只有符合各自期望的成员判活，实际出口 AB。B、C 另核对各 24 项的两组交错顺序、每个地址 24 次 HEAD、峰值并发 20 和停止后无遗留任务，覆盖重复权重及仅供健康检查的隐藏成员。均手动触发，关闭统一延迟。
- 大小对照在禁网沙箱用 `/usr/bin/time -l` 测签名 Core check，单个内联 HTTP 节点以合成扩展字符串填充。1 MiB 和 16 MiB 均通过，最大 RSS 分别为 B 34.48、179.71 MiB，C 33.78、179.77 MiB。16 MiB 加一字节均报 invalid_input。大标量已产生明显额外内存开销，不能据此推断最佳上限或多节点峰值。

### 已取得的计时和资源检查

按最新验证约定，**性能验收延后到阶段 8**。以下只留存调整前已启动的测量，运行中的命令自然结束。未启动三版串行交错复测。标准入口和采样定义见[批次 14](#实际命中和性能口径)。两版各一次 `./Scripts/test-runtime.sh --benchmark-providers`，各一组七轮 `./Scripts/test-runtime.sh --benchmark`。标准脚本分配临时来源 ID 和端口，C 与其他验证有重叠，不能据单次差异判断退化。

| 观测 | B | C |
| --- | --- | --- |
| 500 节点解析合并 / 编译 / 完整启动 / 手选，ms | 191.02 / 310.03 / 2298.83 / 390.91 | 218.82 / 350.80 / 2866.67 / 397.97 |
| 字节 / CPU 秒 / 最大 RSS MiB / 采样峰值 FD / 套接字 | 111104 / 3.514 / 320.74 / 35 / 18 | 111104 / 4.095 / 319.36 / 23 / 12 |
| Pick 启动中位数（范围），ms | 1182.03（1119.96–1954.90） | 1237.12（1212.85–2006.71） |
| Pick 手选中位数（范围），ms | 4.53（4.26–5.78） | 4.75（4.44–5.80） |
| Pick 重载 / 停止中位数，ms | 3.13 / 11.70 | 3.25 / 13.79 |

- A 仅有一次计时探针试跑。临时副本取会话基准相同的 500 节点两组，固定来源、版本和回环端口，在编译器、Bridge 内记录分段。解析合并 211.13 ms，独立编译 367.40 ms（含结构及依赖图审计 55.64 ms），完整启动 3768.80 ms（含 checker.check 966.64 ms），手选 468.37 ms（含还原旧选择、序列化和字节比较 46.67 ms）。CPU 4.616 秒，最大 RSS 319.95 MiB。20 ms 采样在手选结束附近记录驱动 7 FD、1 套接字和 Core 20 FD、13 套接字，随即仅余驱动 3 FD、零套接字。未捕获 B 的 35 FD 峰值明细。并发控制请求会临时占用套接字，峰值原因未定。
- 另作释放检查，不计时。C 只启动一个 500 节点 Core，First 在 REJECT、DIRECT 间交替 100 次，每次读回所有手选 ID，另一组保持原身份。再选缺失项，返回 400，旧状态完整。启动、10、50、100 次及拒绝后各静置 300 ms，通过 libproc 和 /wayline/stats 读取，均为 19 FD、12 套接字、19 个 goroutine，关闭输入后正常退出。未观察到持续增长。该项仅测 Core，不能外推应用长期资源使用。
- 阶段 8 按低负载、同环境、固定输入、配套 Core 串行比较改前与最终集成版，必要时用阶段 5 基线定位变化。保留大组和 Pick 两种输入，区分生成、离线预检、单项比较、启动与切换。批次 15 的波动和本次非串行观察均不作为性能验收结论。

### 验证范围与交接

- 按批次 15 的精简环境运行 `./Scripts/test-configuration.sh`，回环和禁网 Go 两组通过。复用其中完整的 `./Scripts/test.sh`，实际报告 13 套件、762 项通过，trafficDiskReplay 和 serviceLibraryReleaseBundle 按条件跳过。核实新增凭据与手选、目标字段、四种跨来源依赖、来源更新与固定身份、签名 Core 节点及规则定位、集合预览和手选均命中。
- `./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}` 通过，20 项零已知差异，HTTP 附加检查通过。T09 备用路径失效仍走 A，T10 必需路径报 provider_selection，拨号依赖失效拒绝切换、修复后可重选。T11～T15 均为 AB，一次请求。T16 从 AB 更新为 BA。另验三次拒绝更新、空内容 BB、恢复 BA、超时和撤销在途请求。主表与子表无效正则报 invalid_rule，内联 classical 原生接受、Core 报 provider_content，均 index 1，后两者 group 0。T17～T20 覆盖健康隔离、更新同名身份、来源 DNS、取消和短连接。
- 额外运行 `go test -race -mod=vendor -tags wayline_compare -count=3`，使用 C 的 fixture，定向命中 14 个顶层测试各三次。覆盖 TestProviderCompareCompiledSelector、StatusExits、Health 系列、TestServiceProvider 系列和 TestRuleLocations。
- `./Scripts/test-runtime.sh --race` 通过，含三轮 Provider 和 DNS 冷启动健康用例，以及竞态 Core 的运行路径。`./Scripts/test-runtime.sh --stress` 的集合对照、常规回环运行、Swift 到实际目标、压力段均通过。30 次启动、100 次重载、1000 次请求与快照，压力段四次采样均为 22 FD、22 个 goroutine。按严格与始终模式验证进程规则，覆盖 A/B/A、握手、认证、重载失败和 TCP 保留。
- **首轮脚本中断及补验。** 压力段之后，Tests/Process 单独编译桥接文件，未包含定义 YAML 的编译器文件，因新增引用报找不到 YAML。将相同的 16 MiB 常量移到 CoreProcess，编译器、启动和控制器共用，未更改数值、传输格式或判断。用修正后的模块单独补跑 `Tests/Process/test.sh`，签名实例、256 个初始描述符、128 个挂起请求和 DNS 子进程回收通过。复用移动前已通过的配置集成、Swift 全量、严格矩阵、未变的 Go 与压力段，未重复运行整条压力脚本。修正后执行 `./Scripts/build.sh` 和 `codesign --verify --deep --strict .build/Wayline.app`，x86_64 应用通过。
- 用修正后的模块重新编译 [RuntimeSessionTests](../../Tests/RuntimeSessionTests.swift)，普通会话整段通过。覆盖同字节别名取消与接纳、离线子规则失败保留选择与 DNS 版本、同版本声明变化拒绝旧恢复、候选和恢复双重失败、文件修复后重试、失效备用子组重选、409 转重启后成员消失恢复旧组，以及空组 REJECT 和 DIRECT。重新链接 fixture 复验 500 节点，产物与移动前逐字节相同，顺序、选择及错误定位一致。两次签名 Core 整包字节不同，本机 x86_64 切片签名区之前的字节、Go build ID 和 CDHash 一致，均通过严格签名校验。
- 仅有 Command Line Tools，未验证完整 Xcode Scheme、arm64 应用、正式发布二进制、提权托管、真实接管、用户订阅、公网或长期运行。仅使用隔离样例。临时驱动与产物不入库。
- 独立评审核对原生驱动与源码、测试日志和最终模块中的共享常量，确认常量移动后的补验覆盖受影响的路径。四份 500 节点产物摘要一致，未发现新增缺陷。上述代理组序号来自 Core 诊断，[应用](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/RuleFailure.swift)仍对代理组与代理集合显示通用提示。
- 阶段 7 独立对照 DNS、网络执行及补丁，沿用来源隔离、别名换代、实际出口、取消、恢复和释放样例，性能验收由阶段 8 汇总。

## 批次 17 DNS 原生能力对照

[阶段 7.1](../requirements/mihomo-integration-plan.md#71-dns)已通过独立评审和两轮定向复查。起点为干净的 `main@3a37bb2a6384460bda5a26ef2f04a35333a59298`。macOS 15.7.7、x86_64、Swift 6.2.4、Go 1.27.5。改动涉及 [DNSSettings.validate](../../Packages/WaylineKit/Sources/WaylineDomain/DNS.swift)、编辑与启用、设置读写与备份恢复、测试和文档，未变更 Go 生产代码、补丁、依赖、配置格式或默认值。

### 设置校验

[保存与读取](../../Packages/WaylineKit/Sources/WaylinePersistence/DNSFiles.swift)与应用更新共用校验逻辑，存量读取的地址兼容范围见本批末尾。[新增回归](../../Packages/WaylineKit/Tests/WaylineKitTests/DNSTests.swift)在改前分别用 `./Scripts/test.sh --filter domesticServersAreRequiredOnlyForSmartDNS` 和 `./Scripts/test.sh --filter dnsBootstrapIsOptionalForFixedUpstreamAddresses` 复现以下两处误拦。

- 在[策略编辑器](../../Wayline/Features/DNS/DNSAdvanced.swift)清空国内列表后切到自定义或全部加密，该列表隐藏，[plan](../../WaylineCore/dns_policy.go)也跳过它，原校验仍报服务器被引用。现核对已有引用，必选项统一由可用性判断。两种策略均可保存并读回，默认或节点为空仍失败。切回智能分流必须重新选择可用的国内 DNS，补齐后可保存。
- [serverIPs](../../WaylineCore/dns_upstream.go)遇到数字地址或服务器自己的引导 IP 直接返回，原校验仍要求全局引导 IP。现仅在有已启用、未固定地址的域名上游时要求非空。禁用该服务器不阻塞，已填非法 IP 仍拒绝。未固定的普通主机无引导就无法解析，补齐有效 IP 可恢复。[回环反例](../../WaylineCore/dns_policy_test.go)先用 IP、再用域名和固定 IP，各收到一包，移除固定 IP 后返回 bootstrap 失败，计数仍为二。保存时无法依赖运行时才知道的专用分域，仍按已启用的服务器检查。
- 保留节点直连、全部加密、授权出口、规则和 Hosts 引用及地址格式。跨进程通道只转发 TCP，未扩大 UDP/DoQ 出口或订阅上游参数范围。缓存容量、TTL、记录保留时间沿用设置项与存量数据范围。128 台服务器和 512 KiB 设置大小属于应用限制，连接池容量、2 MiB 子进程输入帧都不能直接证明这些精确阈值。未取得边界配置在保存、备份、会话下发和探测中等价的证据，本次不改。并行主池超过 8 个时现有实现改走顺序，未把它当作原生限制或新增拒绝。

### 相同查询与实际发包

在 WaylineCore 下用 `GOWORK=off GOPROXY=off`，未修改模块用 `go test -c -race -mod=readonly -o "$d/ref" "$d/lab_test.go"` 构建临时驱动，`go version -m "$d/ref"` 确认 v1.19.36。用 `diff -qr "$(go env GOMODCACHE)/github.com/metacubex/mihomo@v1.19.36/dns" vendor/github.com/metacubex/mihomo/dns` 核对目录无差异。配套构建通过 Go 的 `-overlay` 加载相同驱动及调用 Wayline 的测试入口，分别跑原生和现有路径。临时文件不入库。运行均采用 [run.py 的 SANDBOX](../../Tests/Runtime/run.py)，仅回环和 Unix Socket。

两个随机回环端口分别回答 `192.0.2.12` 和 `192.0.2.13`，AAAA 返回 `2001:db8::1`，TTL 60。每个场景新设上游，以 `probe.example.org.` 调用原生 NewResolver 的 ExchangeContext 和 dnsEngine.answerContext 的 rule 路径。均启用 IPv6 与缓存，主服务器 UDP，同端口监听 TCP，指定备用时开启原生懒备用。按服务端收到的 DNS 请求计数，不含传输层握手。未改模块和配套版原生计数一致。

| 输入 | 原生 Resolver | Wayline |
| --- | --- | --- |
| A、A、AAAA、AAAA | 累计 1、1、2、2，暖答 TTL 59 | 同样 2 包，暖答 TTL 60，按已过整秒扣减 |
| 主 NXDOMAIN，有备用 | 主 1 备 1，返回备用地址 | 主 1 备 0，保留 NXDOMAIN |
| 主 SERVFAIL，有备用 | 主 1 备 1，返回备用地址 | 同左 |
| 主 SERVFAIL，无备用 | 主 2，含后台重查 | 主 1，返回失败 |
| 收到 UDP 后取消，调用返回后等待 60 ms 再回复 TC | UDP 1、TCP 1 | UDP 1、TCP 0 |
| 首包挂起，取消后换至第二端口，再放行旧响应 | 新建 Resolver，两个端口各 1 包，新查与暖查均为第二地址 | 原引擎 install 换代，两个端口各 1 包，新查与暖查均为第二地址 |

**取消观测。** 以取消调用为零点。未改模块调用方约 33 µs 返回，最后一次收包在 +63.74 ms，+64.85 ms 已看不到相关任务。配套版原生分别为 61 µs、+63.60 ms、+65.42 ms。Wayline 分别为 42 µs、−6 µs、+61.10 ms。任务按放行后每毫秒检查 runtime.Stack 中的 exchangeWithoutCache、client.ExchangeContext、dnsEngine.lookupLocked 栈判定，记录首次未见的上界，不能推断 Wayline 等了 61 ms 才退出。再观察 100 ms 未增加发包。[直接取消](../../WaylineCore/dns_switch_test.go)中 UDP、TCP 均在一包后取消，exchange 各在 75 µs 内退出。以上为单次事件顺序，不能用作性能比较。

**双栈与合并。** 同一回环上游同时接收两个调用方的 LookupIP，A 正常，收到 AAAA 后等 120 ms 才放行。未改模块和配套版原生 IPv6Timeout 均设 40 ms，两名调用方在放行前都拿到单个 IPv4，后台补齐后暖查返回双栈。linkedResolver 经 rule 私有通道先 A 后 AAAA，放行前零人返回，放行后两人均获双栈。三组各仅 1 A、1 AAAA，暖查均无新包。临时 dual_test.go 用相同的 readonly 编译命令，配套版 overlay 加入 dualway_test.go，运行 `-test.run '^TestDual.*17$'`。另见[原生慢 A 与慢 AAAA](../../WaylineCore/dns_protocol_roles_test.go)及[私有通道单栈和 IPv6 关闭](../../WaylineCore/dns_policy_test.go)。可合并普通问题仍不足以替换等待、取消和分用途行为。

### 分项判断与移除条件

| 路径 | 现有证据与取舍 |
| --- | --- |
| 上游传输 | [五协议测试](../../WaylineCore/dns_protocol_test.go)直接调用配套原生 Resolver 和现有 exchange。UDP 截断转 TCP、TCP、DoT、DoQ 可得到同一地址。原生普通查询后再加 DO/CD，共访问一次。现有直接 exchange 带 DO/CD 调用两次，访问两次。截断场景共 3 UDP、3 TCP。原生 DoH GET 在只接受 POST 的服务失败，现有 POST 成功。错误证书、连接复用及握手中撤销另测。v1.19.36 的 client、DoT 和 DoQ 构造器未导出。待可单独使用传输并传入原主机名、固定拨号地址、绑定接口或获准代理、取消及发送前版本核验，再按协议撤掉对应实现。 |
| 合并与缓存 | [dns_pending.go](../../WaylineCore/dns_pending.go)按批次、用途、域名、类型共享。两人共享时取消一人，另一人仍得到唯一一次上游的回答，只有一条记录。最后一人退出或清缓存会取消任务。四种用途各查两次，共 4 包、4 命中，DO/CD 另发 2 包。原生按 Question 合并，容量零仍设为 4096，默认 LRU 可先回过期值，NewResolverFromClient 也另建缓存。待可关闭缓存、控制过期与 TTL、隔离用途、保留命中来源、随最后调用方或换代停止再替换。 |
| 重试与备用 | 原生 batchExchange 并发请求，ipExchange 命中 Policy 单独返回。即使懒备用也会在 NOERROR 空回答或 NXDOMAIN 时查询备用。当前按首条规则、用户并行选项和地址顺序执行，SERVFAIL、REFUSED 可切备用。单地址 5 秒，整次 12 秒，预算耗尽无新增备用包。待可保留正常否定回答、逐条备用、总预算及取消后的发包边界再替换。 |
| 用途与切换 | [私有通道](../../WaylineCore/dns_link.go)或会话策略承接规则、节点、直连，独立监听处理系统请求。[版本](../../WaylineCore/dns_version.go)和 [DoH 池](../../WaylineCore/dns_upstream.go)绑定获准出口。[回环切换](../../WaylineCore/dns_switch_test.go)自动组内部变化仍可沿用已有连接，显式换代和实例替换拒绝旧拨号及旧缓存，重新安装后三个端点 POST 为 3/1/1，共拨号 3 次。[握手与重发](../../WaylineCore/dns_send_test.go)验证换代后截断 UDP 1、TCP 0。新建原生 Resolver 可分开两个缓存，不能撤销旧发包或代替 macOS 租约及恢复。 |
| 来源 DNS | [编译器](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProxies.swift)按来源匹配入口，[subscriptionNodeDialer](../../WaylineCore/dns_link.go)已使用原生 ParseNameServer、NewResolver 和 WithResolver。指定前置拨号优先。[T19](../../WaylineCore/dns_test.go)同域名使用有效、空、有效的独立 TCP DNS，实际服务成功两次，用户节点 DNS 生效时覆盖来源暖缓存，撤销后恢复。静态、文件、HTTP 备用及更新均核对。Shadowsocks UDP 创建 PacketConn 时确认来源查询增加，不推断远端 UDP 转发。待上游能按来源在 TCP 和 UDP 入口分别注入并服从用户 DNS，再复验移除。 |

### 验证命令和交接

在仓库根目录可用以下命令复验常驻用例，临时驱动的额外场景、输入和观察口径见上文。此次配套版编译另传 `-overlay "$d/overlay.json"`，筛选并入 TestReference17 与 TestWayline17，64 个仓库顶层用例和两组临时对照均通过，未见竞态报告。

```sh
export GOWORK=off GOPROXY=off
d=$(mktemp -d /private/tmp/wayline-dns.XXXXXXXX)
(cd Tests/Runtime && python3 -B -c 'import run; print(run.SANDBOX)') > "$d/policy"
(cd WaylineCore && python3 -IB source.py --vendor && go test -c -race -mod=vendor -o "$d/tests" .)
sandbox-exec -f "$d/policy" "$d/tests" -test.v -test.skip '^TestDNSLoopbackLatency$' \
  -test.run '^(TestDNS|TestInstalledDNS|TestDailyTUNDNS|TestTUNDNS|TestTUNPolicyRevokedDuringUpstream|TestServiceSelectionCancelRuleDNS)'
```

- `./Scripts/test.sh` 全量 13 套 764 项通过，含上述新用例、代理切换时的 DNS 租约条件和系统设置恢复测试。复用该次全量结果，未再单跑 Swift 筛选。未运行配置集成套件，未改配置编译和订阅导入。
- `./Scripts/test-mihomo-baseline.sh --require HTTP T17 T18 T19 T20` 完整矩阵 20 项零已知差异，HTTP 通过。T17～T20 含健康隔离、同名成员、来源 DNS、握手、取消与短连接统计。
- `./Scripts/build.sh` 本机 x86_64 Debug 和 `codesign --verify --deep --strict .build/Wayline.app` 通过。取 `core=.build/Wayline.app/Contents/Helpers/WaylineCore`，`sandbox-exec -f "$d/policy" python3 -I Tests/Process/dns.py "$core"` 验证签名兄弟进程。授权出口一次成功，拒绝、缺失与停止后均无额外查询。
- `python3 -B Tests/Runtime/run.py "$core" --stress` 通过。真实回环代理、临时与主实例、独立 DNS 冷启动、并发重载、保护域、实际 A/B 出口、旧版本拒绝与恢复均通过。压力段 30 次启动、100 次重载、1000 次请求与快照，四次采样均为 22 FD、22 个 goroutine。覆盖本轮资源释放，不推断长期运行。
- 额外用临时 Swift 驱动链接本次 WaylineStandalone，在隔离目录经 DNSFiles 保存再读回，DNSRequest 编码 start、update 两帧。均用 core 范围、custom、空 domestic、空 bootstrap、单个直连 TCP 上游、开启明文和缓存。首次用回环 IP，更新为域名加固定回环 IP。通过同一沙箱交给签名 Core 的 dns 子进程，沿用 Tests/Process/dns.py 的合成上游。每版查询两次 www.example.org，四次均返回 192.0.2.8，上游累计 1、2 包，关闭输入后正常退出。

**风险与交接。** 旧配置沿用原字段与默认值。降回旧版前应补齐国内列表和全局引导 IP，旧校验不接受新允许的空值。7.2 沿用回环出口、代次撤销、私有通道断开、迟到应答及资源释放对照，保留独立保护和 macOS 恢复责任。7.3 复核 P4～P6 时同时对照指定拨号、用户 DNS 优先、同域名不同来源和 Shadowsocks UDP 的入口查询。本批未做补丁拆除或网络执行调整。未测真实系统接管、VPN、外网、提权、手工输入、arm64、发布构建及完整 Xcode Scheme（本机仅 Command Line Tools）。未启动性能基准，阶段 6 与最终集成版的性能验收留至阶段 8。

### 首轮评审后修正 P2

首轮独立评审发现地址判断与 Core 不一致，常规保存与回环对照经定向复查通过。Darwin 的 inet_pton 接受 IPv4 前导零和超长 IPv6 分组，URLComponents.host 会解码主机中的百分号转义。[Go 上游](../../WaylineCore/dns_upstream.go)按原字符串解析 URL，serverIPs 使用 netip.ParseAddr，拨号前使用 net.ParseIP。不能用解码后看似有效的地址判定无需引导。

- **复现。** 在上一节的签名 Core 样例中，保持空国内列表和单个直连 TCP 上游，改用 `127.000.0.1:端口`、`%31%32%37.0.0.1:端口`、域名加 `127.000.0.1` 固定引导、域名加同一全局引导。绕过 Swift 直接提交合成帧，probe 分别得到 bootstrap、route、route、bootstrap。每次 update 后实际查询均为 SERVFAIL，四组未增加上游收包。改回域名加标准固定 IP 后恢复，冷暖查询共一包。
- **修正。** 仅在上游主机和两类引导 IP 校验中核对 Go 可用的字面量写法，含混合 IPv6 中的点分十进制。主机要求原始编码与解码值一致，DoH 路径可保留转义。未改通用 DNSName.ip、Hosts、VPN、订阅解析或 Core。自定义和全部加密仍可留空国内列表。标准 IPv4、裸 IPv6、方括号 IPv6 加端口、合法 IPv4 映射地址、有效域名和正常引导均验证保存读回或通过校验。
- **存量。** 旧版要求全局引导非空。[设置读取](../../Packages/WaylineKit/Sources/WaylinePersistence/DNSFiles.swift)和[备份解码](../../Packages/WaylineKit/Sources/WaylinePersistence/SettingsArchive.swift)对全局引导非空的存量数据沿用旧地址判断，保留原值供修正。没有写回、替换目标或弥补旧地址的解析失败。应用新策略或校验探测配置时必须修正不兼容项。本机分步修正和导入边界见下节。全局引导为空的文件不在旧版兼容范围，读取也采用新判断。
- **本轮实测。** 修改前 `./Scripts/test.sh --filter 'dnsUpstreamLiteralsMatchCoreAddressSyntax|legacyDNSAddressesStayEditable'` 两项均失败，错误输入覆盖上次保存值。修正后 `./Scripts/test.sh --filter 'DNSTests|migrateCompleteDataBackup'` 17 项及 `./Scripts/test.sh` 全量 13 套 766 项通过。验证无效更新不写盘、旧文件与备份原值读回、修正后可重新保存。`./Scripts/build.sh` 与严格签名校验通过。用修正后的 Swift 模块重建临时驱动，四种无效保存均被拒绝，读回仍是原策略。用上述同一签名 Core 和回环沙箱分别以 `127.0.0.1:端口`、`[::1]:端口` 启动，更新为域名加各自的固定 IP。每版连续查询两次，每个地址族的上游累计收包均为 1、2。另复验直接提交四种错误帧和修正后的恢复。裸 IPv6 只测保存读回，未占用标准 53 端口。
- **复用。** 修正前后应用内 WaylineCore 的 SHA-256 一致，复用首轮原生对照、Go 竞态、T01～T20 与 HTTP、实际出口、压力和释放结果。未改桥接协议和配置编译器，未重跑配置集成。未覆盖及延后项同上。

### 定向复查后修正分步编辑与恢复写入

复查发现，服务器和全局引导同时有旧值时，两个编辑器分别保存都会被另一处阻塞。备份解码容许旧值，恢复时却未再校验。修正前 `./Scripts/test.sh --filter 'legacyDNSAddressesStayEditable|dnsRestoreValidatesBeforeReplacingSettings'` 命中两种编辑顺序失败，合并与覆盖都改变了目标文件。

- [编辑器](../../Wayline/Features/DNS/DNSEditor.swift)只组装草稿，保存和探测在各自入口校验。[DNSFiles](../../Packages/WaylineKit/Sources/WaylinePersistence/DNSFiles.swift)允许分步保存的依据是当前磁盘文件。若仍有不兼容地址，按服务器 ID、协议和地址原值、各服务器的固定引导原值、全局引导原值核对。每次必须减少至少一项，不能新加或替换成其他不兼容值。未修完不能清空全局引导。其他设置校验不变。
- [DNSModel](../../Wayline/Features/DNS/DNSModel.swift)只允许停用期间分步保存。手动或自动启动独立保护、运行中更新、TUN 快照及热更新、测速和诊断均使用完整校验。未引入临时解析出口，也不把未修正的地址重新解释为其他 IP。
- 读取兼容只用于保留地址供检查或修正。全局引导非空无法证明来源。[恢复入口](../../Packages/WaylineKit/Sources/WaylinePersistence/MaintenanceFiles.swift)对包内 DNS 先严格校验，不适用分步保存规则。校验失败在任何资源移动、设置或状态写入前退出。
- `./Scripts/test.sh --filter 'DNSTests|migrateCompleteDataBackup'` 18 项通过，`./Scripts/test.sh` 全量 13 套 767 项通过。[回归](../../Packages/WaylineKit/Tests/WaylineKitTests/DNSTests.swift)实测先改全局或先改服务器、两台服务器和同一服务器分次改地址与固定引导、非法替换和清空均不覆盖、修正后可清空。经 dataBackup → backup → readBackup → restore → DNSFiles.read，智能分流旧值及自定义空国内列表加非空引导的错误备份，在 merge、replace 下都保留目标原始字节与设置。合法旧格式字段组合在两种模式下均恢复成功。
- 本次修正后 `GOWORK=off GOPROXY=off ./Scripts/build.sh` 本机 x86_64 构建、`codesign --verify --deep --strict .build/Wayline.app` 通过，内嵌 WaylineCore 的 SHA-256 与修正前一致。复用前述签名 Core 回环、原生对照、竞态和压力结果，未重跑整套矩阵及性能基准。
- 界面回归入口为 [`./Scripts/test-menu-session.sh --dns-handoff`](../../Scripts/test-menu-session.sh)。本轮用脚本临时副本，固定工程路径、保留测试产物，在 swiftc 加 `-whole-module-optimization -Onone`。用同一产物再次执行 `sandbox-exec -p '(version 1)(allow default)(deny network*)' "$work/UpdateTest.app/Contents/MacOS/Wayline" --dns-handoff -AppleLanguages "($language)"`，en 和 zh-Hans 均通过。[窗口验收](../../Tests/DNSHandoffTests.swift)使用隔离文件和模拟服务，预填服务器、策略草稿，依次在 NSHostingView 触发 ⌘S 并读回。首次保存后尝试启动没有服务事件，全部修正后仅一次启动和停止。还通过冷启动、断网恢复、冲突、取消、TUN 优先、交接、释放失败、回滚、重试和退出。未测手工逐字输入或真实系统接管。
- **独立复查。** 过期草稿重新引入已修正字段、更换服务器身份或改成另一错误地址均被拒绝，原文件字节不变。即使备份只含目标文件中部分未修正的地址，合并与覆盖也均在写入前拒绝。复查核实了模拟窗口的编译和保存路径，复用中英文窗口实测结果。地址校验、分步编辑与备份恢复三项均已关闭。

## 批次 18 网络执行与 TUN

[阶段 7.2](../requirements/mihomo-integration-plan.md#72-网络执行与-tun)，起点 main@bca44de，已通过独立评审和定向复查。只使用合成配置、禁网或回环，未启动真实接管。未修改 vendor、补丁、接管配置或授权协议。

### 外部 FD 与托管入口

[CoreProcess](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/CoreProcess.swift) 明确拒绝用外部 FD 启动 dailyTUN。[Daemon](../../Packages/WaylineKit/Sources/WaylineHelper/Daemon.swift) 仅在 Debug 调用 C 启动实验。[Core 构建](../../WaylineCore/build.sh)只对开发版使用 wayline_debug。按仓库内命令、枚举、握手和测试调用核对如下。

| 路径 | 证据及处理 |
| --- | --- |
| WLT3、WLT6 | 单目标、双目标仍由 Debug 的 singleTarget、dualTarget 发起。保留交付、出口核验和双目标心跳。 |
| WLT7、WLT9、WLT8 | defaultIPv4、scopedIPv4、checkDefault 仍有 [实验驱动](../../Experiments/TUN/profile.py)。预检在开设备前返回。保留范围不匹配、C 内部路由诊断和事务恢复回归。 |
| WLTA | 两端均无当前发起方。旧命令的正向断言和旧工作进程双心跳样例只验证已退出的协议。[Core](../../WaylineCore/main.go) 移除 run-daily-ipv4-v1 和专用 DNS 劫持及映射分支，改测拒绝。[C 入口](../../Packages/WaylineKit/Sources/CWaylineTUN/Session.c) 移除旧交付、独立控制管道续租及无调用的 wayline_tun_available，FD 启动只编入 Debug。实验仍有 3 秒心跳和不可续的 30 秒上限。 |
| 当前日常路径 | [TUNSupervisor](../../Packages/WaylineKit/Sources/WaylineHelper/TUNSupervisor.swift) 授予托管 Core 会话，[Controller](../../WaylineCore/controller.go) 调用 mountDaily。保留签名、进程和 UUID、grant 与 mounted 核对、租约撤销、启动失败关闭、锁归属、设备名与索引释放核验。旧记录仍在各自目录按版本 4、6、持有者及租约恢复。不以删除启动入口推断旧机器已无记录。 |

### 路由、选卡与会话 DNS

- [日常参数](../../WaylineCore/tun_session_darwin.go)沿用自动设备、AutoRoute、AutoDetectInterface、默认栈与原生 DNS 登记。仅外部 FD 的 attach 调用 [guardTUNExit](../../WaylineCore/tun_network_darwin.go) 锁定地址和网关。日常保留同文件的跨版本互斥锁、异常会话确认和设备释放检查。独立 DNS、专用域及 macOS 恢复仍由原有策略和服务处理。
- **MTU。** v1.19.36 的 listener/sing_tun/server.go 将零值换成 9000。sing-tun v0.4.30 的 tun_darwin.go 按该值设置设备 MTU 和缓冲区。移除 1500 会改变产品行为。本次核对参数与初始化，未测实际路径 MTU、分片或吞吐。
- **隔离对照。** 使用 WaylineCore 的 go.mod、go.sum 和本机模块缓存原版 listener/sing_tun 包源码，在临时副本同包增加 TestExit18，以 go test -c -mod=readonly 编译。给 cDialerInterfaceFinder 注入固定 DefaultInterface 和 ByAddr，调用 FindInterfaceName(IPv4Unspecified)。截取 dailyAttachment.open 的接口查找和标志判断，仅用样例表替代 net.InterfaceByName。以下是接口选择与准入结果，未创建 utun。

| 合成输入 | 原生结果 | 日常挂载的出口检查 |
| --- | --- | --- |
| 普通广播口、桥接口 | 各自接口 | 通过。未验证物理介质或可达性 |
| 点对点 VPN、PPP | 各自接口 | defaultExit，挂载失败。也可能排除可用的特殊出口，不能据此识别所有 VPN |
| 回环、仅自身、无接口 | 强制注入的回环名、后两者为无效名 | 均为 defaultExit |
| 无默认接口，仅 ByAddr(::) 返回普通接口 | IPv6 候选名 | 通过接口检查，不能证明 IPv4 DNS 可用 |

Darwin 非 Network Extension 的 monitor_darwin.go 查找 UP、GATEWAY、非回环的 IPv4 默认路由。没有该路由时，monitor_shared.go 清空默认接口。Mihomo 还会用本机地址与最长前缀查找。若两者均无匹配则没有可用出口。最后一行是强制注入的候选，不能推断只有 IPv6 默认路由就能选中。[直连 DNS](../../WaylineCore/dns_egress_darwin.go)要求 IPv4 对端，AAAA 查询可以经 IPv4 发送。现有授权限于物理出口，缺少放宽点对点出口及替换直连绑定的等价依据，未新增介质检查。

**显式绑定。** 原版 component/dialer 先看显式参数和全局接口。回环 TCP DialContext 和 UDP ListenPacket 指定 lo0 时查找器合计调用 0 次，省略时共 2 次。回环 UDP 会清除绑定，Darwin 对非全局单播也可能跳过设置，调用计数只证明选择优先级。自动查找器避开自身的逻辑无法替代显式绑定核对。保留挂载和候选替换时对本次 Listener 返回设备名的比较，未按 utun 前缀一概拒绝。该检查覆盖当时已加载的代理，不能推断后续集合刷新也重新执行挂载检查。

### UDP 与端口

- **按目标执行规则。** 原版 constant.NewPacketAdapter 取 LocalAddr().String()，tunnel.handleUDPConn 用它取得 NAT 发送器，只有新建时才选路。[宿主](../../WaylineCore/run.go)仅改交给 NAT 的地址字符串，保留原始来源元数据，入口端口来自 SOCKS packet.InAddr。目标 IP、域名和端口对应不同的分流条件。同一目标同一入口仍复用原生会话，不为每个包重新执行路由。
- **按代次撤销。** replace 和 [selectMember](../../WaylineCore/controller.go) 成功更新后分别递增 generation。旧 UDP 写回检查就绪状态和代次。[TUN 入站](../../WaylineCore/tun_health_darwin.go)还隔离授权 UUID，旧图退休后拒绝迟到写回。新会话不应继承前一授权，即使配置代次相同。无效手选不能撤销旧图。已发包无法收回，原生 NAT 仍负责到期释放。待原生同时支持按入口及目标选路、切换失效与旧应答隔离，再按相同发包顺序逐项撤掉对应字段。
- **认证。** [本地契约](../local-runtime.md)启用认证时只转发 TCP。v1.19.36 的 listener/socks/tcp.go 对 ASSOCIATE 完成握手后维持控制连接，udp.go 按数据报独立解码。保留无认证时使用 socks.NewUDP、有认证时只占用 UDP 端口的现状。未修改认证或上游。
- **端口。** [SettingsStore](../../Packages/WaylineKit/Sources/WaylineApplication/SettingsStore.swift) 真实冷启动已交给 Core，同监听热接管可复用。重启前检查能在停止当前会话前提示冲突，模拟启动、设置建议和诊断也独立使用 TCP 检查。[Helper](../../Packages/WaylineKit/Sources/WaylineProxyService/LocalProxyConflict.swift)另查已发布的其他端点与恢复归属。Core 的范围、重复值和空监听属于输入契约，重复端口还会令按端口选择协议的 switch 无法区分入口。绑定后的 probe 验证 HTTP 响应和 SOCKS 认证方法。以上均未找到可由同一次 bind 等价替代的判断。

### 回环对照与复验入口

**两目标。** 从 WaylineCore 用 `go build -mod=readonly -buildvcs=false -o "$d/native" ../Tests/Runtime/native.go` 编译未改版。临时 Python 驱动复用 [run.py](../../Tests/Runtime/run.py) 的 Lab、routed、handshake 和回环沙箱。给 lab.target 和 lab.other 分别配置 DST-PORT 到 A、B，两端使用同一份 log-level 为 silent 的配置。每轮新建进程和 Mixed ASSOCIATE，一个 UDP socket 依次向两目标发送独立随机载荷，核对回包和 lab.receipts。正序原版 A/A，签名 Core A/B。倒序原版 B/B，Core B/A。首轮临时驱动未设 silent，未读到预期的首行 ready，按矩阵驱动统一日志级别后取得以上结果。

**入口与撤销。** 同一来源和目标，IN-PORT 分别指定 Mixed 走 A、SOCKS 走 B，交替三次实收 A/B/A。重载前暂存直连回复，改为拒绝后释放，旧包未回写，新包未送达。手选 A 改 B 后释放 A 的延迟回复，旧包未回写，新包走 B。认证下两个入口在握手前后均不转发，HTTP、SOCKS、Mixed 另验正确、错误及缺失凭据。

**真实绑定。** 临时 Swift 驱动将 [MacPortAvailabilityChecker](../../Wayline/Platform/MacPortAvailabilityChecker.swift) 和本机构建模块链接，调用 checkTCP，allowLan 为 false。分别只占用同一 Mixed 端口的 TCP 或 UDP，结果为 occupied、available。两种占用下，认证开关各一次启动均由 Core 返回对应端口的 port_occupied，解除后复检可用并成功启动。常驻 lifecycle 另测 HTTP TCP、SOCKS 和 Mixed TCP/UDP 的部分启动与释放，新增认证时的两处 UDP 冲突。

以下命令在项目根目录执行，重负载串行。原版选择器与端口对照为上述临时驱动，未加入生产开关。

```sh
export GOWORK=off GOPROXY=off
d=$(mktemp -d /private/tmp/wayline18.XXXXXXXX)
(cd Tests/Runtime && python3 -B -c 'import run; print(run.SANDBOX)') > "$d/policy"
./Scripts/test-mihomo-baseline.sh --require HTTP T17 T18 T19 T20
./Scripts/test.sh
./Scripts/build.sh
codesign --verify --deep --strict .build/Wayline.app
core=.build/Wayline.app/Contents/Helpers/WaylineCore
python3 -B Tests/Runtime/run.py "$core" --stress
python3 -B Tests/Runtime/run.py "$core" --udp-expiry
python3 -B Tests/Runtime/managed.py
./Scripts/test-managed-helper.sh --runtime
sandbox-exec -f "$d/policy" python3 -I Tests/Process/dns.py "$core"
(cd WaylineCore && go test -c -mod=vendor -race -tags wayline_debug -o "$d/test" .)
(cd "$d" && sandbox-exec -f policy "$d/test" -test.v -test.skip '^TestDNSLoopbackLatency$' \
  -test.run '^Test(DNS|InstalledDNS|DailyTUN|NativeTUN|TUN|DynamicTUN|SingleTarget|ManagedGrant|UDP|RuntimePolicy|ServiceSelectionCancelRuleDNS|OrdinarySource)')
(cd WaylineCore && go build -mod=vendor -race -o "$d/runtime" .)
python3 -B Tests/Runtime/run.py "$d/runtime" --race
```

### 验证结果与交接

- **构建与协议。** 本机 x86_64，Command Line Tools，Go 1.27.5。完整 Swift 13 套 767 项通过，含真实冷启动让 Core 绑定、冲突重试、同监听复用、重启预检保留旧会话和恢复事务。Debug 构建与严格签名通过。回环沙箱向签名 Core 传 run-daily-ipv4-v1，返回 invalid_command 并退出。对 CWaylineTUN/Session.c 用 `xcrun clang -Iinclude -DDEBUG=0 -c Session.c` 和 DEBUG=1 分别输出到临时目录，nm -g 检查 wayline_tun 符号。两版都有 recover_daily，仅 Debug 有 start、recover。
- **C 隔离回归。** 在 Experiments/TUN 按 [build-recovery.sh](../../Experiments/TUN/build-recovery.sh) 的 test-split 编译行，用 `xcrun clang -mmacosx-version-min=15.0 -I../Network/Sources/CRoutes/include -Wall -Wextra -Werror -DLAB_ADDRESS -DBATCH_FIXTURE test_split.c recovery.c -o "$d/split"`，在空临时目录禁网执行。6 组通过，含心跳静默到期、持续心跳不延长总期限、接口作用域、路由写入前失败、事务中断与恢复。未运行需授权的恢复工具。
- **矩阵与资源。** 首轮实际运行 T01～T20，报告零已知差异，附加 HTTP 通过。`--require` 仅指定 HTTP 和 T17～T20 为差异时必须失败的项目。签名 Core 完成并发切换、独立 DNS、临时与主实例出口及撤销。压力段 30 次启动、100 次重载、1000 次请求与快照，四次均为 22 FD、22 goroutine。单独 UDP 空闲回收的连接、FD、goroutine 依次为 (1,23,40)、(32,54,102)、(0,22,38)。未见持续增长，不能推断长期运行。
- **竞态与切换。** 首轮使用 wayline_debug 的 -race 测试共命中 92 个顶层用例。首次相对路径启动通过 91 项，TestDNSColdHealth 的子进程切换临时目录后找不到 ./test。用同一测试二进制的绝对路径单独补跑该项通过。含显式接口的全局、单节点和已初始化内联集合各三种名称，只有本次设备名冲突。另含双栈内存包、DIRECT UDP 绑定、原生栈失败再开、TCP 保持、真实 NAT、并发手选、失效应答、DNS 通道断开和握手中撤销。TestDNSRelaySwitch 为 3 次拨号、3/1/1 次 POST。普通标签 -race 进程回归通过，未见竞态报告。该二进制另以空输入实测五种 Debug 命令和旧 WLTA 命令均为 invalid_command。
- **签名与恢复。** [Helper 沙箱](../../Scripts/test-managed-helper.sh)通过无效快照、旧会话、切换、重启、子进程异常、独立租约和清理。使用普通用户替身、套接字对和内存代理后端。签名兄弟进程 DNS 通过授权出口、拒绝、缺失与停止。
- **托管进程。** [managed.py](../../Tests/Runtime/managed.py) 首轮在 Lab 创建回环样例时，TCP 分到的临时端口绑定同号 UDP 遇到 EADDRINUSE，未进入该轮 Core 启动。其他验证结束后原命令单独重跑通过，覆盖控制对端、嵌套手选、TCP 连续、撤销、进程内 DNS 与父进程失联。样例端口分配仍可能偶发冲突。

**复用与未验。** 复用本批构建的签名 Core、同一竞态二进制和完整 Swift 结果。批次 17 仅沿用对照口径与既有结论，未将当时的实测计入本批。未改配置编译和订阅导入，未另跑配置集成。未验证真实 TUN、VPN 和网卡变动、仅 IPv6 实机、系统代理或 DNS 变更及恢复、旧持有者跨版本恢复、跨权限、外网、arm64、完整发布包或 Xcode Scheme。未启动性能基准。阶段 6 性能验收留至阶段 8，低负载串行比较同环境同输入的改前和最终集成版本，必要时用阶段 5 结果定位。

### 首轮评审后修正旧路由回复解析

[Helper 的 activate](../../Packages/WaylineKit/Sources/CWaylineTUN/Session.c) 只在事务通过后回复单字节 R，失败关闭通道。WLT8 在开设备前返回，其余四种 Debug 实验共用这次确认。SplitDiagnostic 继续用于 C 内部事务与离线断言。[attach](../../WaylineCore/tun_darwin.go) 的具体错误文本没有传给调用方，[serveCore](../../WaylineCore/run.go) 仅报告 tun_failed。Swift 私有 Controller 的 HTTP 503 诊断走另一条通道。

移除旧 WLTA 扩展帧读取和单字节错误映射。旧 Helper 发来的 !、? 或其他非 R 首字节均直接失败，断开同样失败。仍在建立存活通道之前退出，沿用 attach 的 defer 释放本次资源。未改变五种实验命令、租约、恢复记录或 C 事务。

**定向复验。** [套接字测试](../../WaylineCore/run_test.go)首次用带子测试名的临时路径，超过 Darwin Unix 套接字路径上限，改用匿名 AF_UNIX 流式套接字对。按上方 wayline_debug 与 -race 命令重建后，使用 `-test.run '^Test(SingleTarget|TUNCommandScope|ManagedGrantOwnership|TUNExitGuardRetires|TUNHealth)'` 实跑 9 个顶层用例通过，无竞态报告。确认发送 M，R 成功，!R、?R 在首字节即失败且后续 R 未被读取，异常字节 h 和无回复断开均失败。调用 close 后对端读到 EOF。真实设备和租约释放只核对清理路径，未执行实机接管。

**计数与复用。** 按上方完整筛选式用 -test.list 核对并排除 TestDNSLoopbackLatency，首轮 92 项移除 3 项旧诊断测试，新增 1 项确认测试，最终匹配 90 项。对照首轮日志和本次定向结果，9 项本次实跑，另 81 项复用。修正后重新执行 `./Scripts/build.sh` 和 `codesign --verify --deep --strict .build/Wayline.app`，本机 x86_64 Debug 构建及签名通过。首轮矩阵、Swift、C 事务、普通标签进程竞态、托管、压力和空闲释放结果沿用，未重跑这些未受影响的路径。

**独立评审与复查。** 首轮在临时副本分别链接 x86_64 Debug 和 Release Helper，核实符号范围，复验 C 事务六组、签名 Core 拒绝旧命令、回环 UDP 出口、迟到应答、认证和端口释放。复查确认旧诊断解析已移除，只有 R 能完成路由确认，失败清理、C 内部诊断和版本 4、6 的旧记录恢复路径仍在。原 P3 已关闭。复查独立核验严格签名和筛选范围，复用上述定向执行结果。旧记录恢复与真实设备释放仅核对代码路径。

**批次 19。** 按[阶段 7.3](../requirements/mihomo-integration-plan.md#73-九份-mihomo-补丁)核对补丁。沿用 T17～T20、来源 DNS 与指定拨号优先级、手选同名身份与代次、会话撤销和短连接回归。UDP 会话键与节点 UDP 入口解析分别验证，勿把前者的 A/B 结果当作后者的证据。本批未处置任何补丁。下批以 WaylineCore/source.py 的实际清单为准，另核对阶段 0 之后新增的适配。

## 批次 19 Mihomo 补丁逐项处置

**阶段 7.3，已通过独立评审。** 起点为干净的 main@443852de8427b5948b9801c7e2c4dc7fd3ee7677。macOS x86_64、Go 1.27.5、Mihomo v1.19.36。对照本机只读模块、重新应用补丁的临时树和宿主调用。保留现有 15 份补丁。原生可承担的部分已经由内核执行，未找到同时满足产品契约并通过等价回归的可删差异。仅补齐[源码包说明](../../WaylineCore/SOURCE.txt)遗漏的四个文件和[集成说明](../mihomo-native-integration.md#升级对照与移除条件)。未调整计划或生产代码。

### 构建输入与顺序

[清单](../../WaylineCore/source.py)按下表顺序作用于 14 个文件。每步校验输入 SHA-256。前 13 步和 P1 使用原版文件，P1 的 tunnel/tunnel.go 输入以 `9248f1e12b2d` 开头，P8 使用 P1 输出 `5ea1fd532074` 开头的文件。变更 P1 后必须重核 P8。v-fingerprint 引用的 DefaultFingerprint 由下一步定义。P5、P6 先于 P4 应用，全部完成后才编译。

[开发构建](../../WaylineCore/build.sh)以 Go 版本、go.mod、go.sum、补丁、source.py 和顶层 Go 文件为缓存输入。[单架构发布](../../Scripts/embed-core.sh)通过同一 vendor 函数准备源码包并用 [compile.sh](../../WaylineCore/compile.sh) 离线编译。main.go、controller.go、run.go 分别引用 WaylineHealthQueueRevision（1）、WaylineSelectorRevision（2）和 WaylineTCPDialTimeout（10 秒）。空白标识符只要求符号存在，不能验证值、P3 同步或 P8 的结构接口是否仍生效。实测 go mod verify 和所有输入校验通过，临时树与开发 vendor 的 Mihomo 目录递归比较一致。另执行 source.py 打包，逐项读取归档，14 个文件与开发树逐字节相同，SOURCE.txt 与工作区一致并列全路径。

### 原版差异、调用和移除条件

表内省略文件名前缀 mihomo- 和后缀 .patch。前六份为阶段 0 后新增。P1～P9 沿用历史编号。

| 顺序与补丁 | v1.19.36 与宿主需要保留的差异 | 可移除条件与对应回归 |
| --- | --- | --- |
| 1 logic-children | Logic.rules 私有，Payload 只返回表达式。[requireNoProcess](../../WaylineCore/provider_groups.go) 通过 WaylineValidateChildren 递归检查实际保留的逻辑子项 | 上游可遍历已解析子项后复验嵌套进程条件、整行被跳过和备用内容 |
| 2 rule-resource | 原版在解析时直接 Insert，classical 条目私有，更新直接赋值并异步通知。[check.go](../../WaylineCore/check.go) 和 startRuleProviders 分别检查备用、构造前地理依赖、发布前进程依赖。原子替换策略，同步记来源和条数 | 逐项等到可在对应时点检查、更新与匹配同步、能按次取得发布证据。复验 T11～T16、无效整行、空策略、文件并发和失败恢复 |
| 3 fetcher-vehicle | 已构造的 Fetcher 只有 Vehicle 读取入口，parser 私有。[bindVehicle](../../WaylineCore/provider.go) 在 Initial 前绑定来源存储和错误脱敏，复用一个原生下载、监听和发布流程 | 原生允许等价绑定后复验代理与规则共用 URL、写失败不发布、恢复和跨进程缓存。双层 SideUpdate 的反例见[阶段 4](#阶段-4-复验与交接) |
| 4 v-fingerprint | VLESS 和 Xray VMess 转换会把缺失 fp 填为 chrome。标记自动值供 prepareMember 判别，传统 VMess JSON 仍按原版 | 转换保留缺省状态或能传默认值后分别复验 URI、Base64、自动与显式值的 ClientHello |
| 5 converter-fingerprint | Trojan 另一分支也补 chrome。本文件同时定义两处共用的标记类型 | 同样核对 Trojan 的 ClientHello，移除类型前确认另一分支不再引用 |
| 6 provider-member | 原生 override.Apply 后直接 ParseProxy。[prepareMember](../../WaylineCore/provider.go) 在两者之间按来源处理入选成员的脱敏、资源、拨号引用、节点 DNS 与默认指纹 | 原生提供同一时点的按集合回调后复验 T06～T10、T18、T19、分段再命中、备用专用引用和更新失败 |
| 7 P9 traffic | 原生 TCP/UDP Tracker.Close 调用 Manager.Leave 删除后再关闭底层连接。活跃快照不含已删除项。[traffic.go](../../WaylineCore/traffic.go) 按窗口观察首次成功移除，复制计数和归属，排除 INNER | 有等价关闭事件后复验 T20、重复关闭、窗口切换、游标重读、强关晚写及实际短连接 |
| 8 P5 udp-resolver | resolveUDPAddr 默认只取全局节点解析器。传入实现 NodeResolver 的拨号器才改用其选择结果，其余仍走原生路径 | 入口解析能接受来源解析器后与 P6 合验有效、空回答和用户优先 |
| 9 P6 ss-dns | Shadowsocks 普通 UDP 先解析服务器再 ListenPacket，仅在拨号器上设置解析器无法影响此前步骤。此处传 ss.dialer | 该入口原生遵循来源后，以 T19 和下述 UDP 实收对照移除。未推广到其他协议 |
| 10 P4 node-dns | 原生 BasicOption.NewDialer 先取 API 拨号器，再取指定前置，否则使用默认选项。WithDialerForAPI 优先级过高，配置与集合也没有逐来源注入点。[subscriptionNodeDialer](../../WaylineCore/dns_link.go) 只接在前两项之后，沿用 ParseNameServer、NewResolver 和 WithResolver | 原生能在该顺序保留选项、按入口名和来源注入且服从用户节点 DNS，再验静态、文件、HTTP、更新和前置拨号 |
| 11 P2 health-queue | 原生 Last、Pop 在锁外判空。URLTest 写历史与健康任务读历史并发。补丁将判空移入已有锁 | 属上游同步问题，等原版冷启动及并发队列竞态回归通过 |
| 12 P3 health-snapshot | 原生 setProxies 与 check、execute 共享可变切片字段。每轮在锁内取一致快照，默认与额外 URL 共用，发请求不持锁 | 属上游同步问题，等原版并发刷新与健康任务回归通过 |
| 13 P7 selector | 原生读写普通字符串，按名称取首个匹配，缺失回退首项，拨号 Touch。同步发布选择、[显式身份](../../WaylineCore/provider_groups.go)和[比较标记](../../WaylineCore/service_selection.go)分别解决三个问题，默认选择仍按原生处理 | 同步、来源与当代成员身份、比较时不唤醒惰性检查三项分别替换，分别验并发、T18、T20 |
| 14 P1 tcp-timeout | dialer.DefaultTCPTimeout 为 5 秒。转发 TCP 选路后创建一次上下文，原生 retry 最多十次。只将该处预算改为[约定的 10 秒](../local-runtime.md#运行范围) | 原生支持相同总预算或产品另定后，复验多跳和重试共享截止时间。未改变 UDP 与健康检查 |
| 15 P8 service | SpecialProxy 查全局表，规则解析与拨号各自从后台上下文开始，取消无法直接解除延迟首写。[serviceDial](../../WaylineCore/service.go) 仅为 INNER TCP 比较携带请求上下文和可选私有出口。[compare](../../WaylineCore/service_selection.go) 停止接纳并等待隧道退出 | 原生能隔离私有路径、传递取消至规则 DNS 和重试、打断握手首写而不关闭成功转发时，分别复验 T20 与压力用例 |

### 原生对照与实际路径

- **P2、P3 分开回退。** 各从完整补丁树另复制一份，只用模块缓存原件覆盖对应文件。P2 首次编译如期缺失版本符号，仅在其副本删除 main.go 的 queue 导入和空白引用。前 43 次独立冷启动未报错，固定 GOMAXPROCS=8 再跑 100 次，98 次通过，2 次报告 queue.go:39 Last 与 :20 Put 竞态。另跑 TestHealthHistoryConcurrentAccess，Pop 和 Last 的锁外判空均报竞态。P3 首次在 healthcheck.go:65 setProxies 与 :124 check 之间报竞态。保留补丁时三项通过，冷启动同条件另跑 100/100 通过，子进程要求 5 次 HEAD、节点查询 3 次、系统查询 0 次。刷新要求预览不发请求，文件 A→B→C→D，运行期健康请求至少 2 次。竞态复现次数受调度影响。
- **P1、P4 前置拨号。** 临时 TestBudget19 通过 parsePath 创建 SSH 前置和 HTTP 出口，出口同时带空回答的来源 DNS。前置观察器要求收到入口域名，再将它映射到 SSH 样例允许的回环地址。比较请求设 30 秒，首个 CONNECT 回 502，重试回 204。SSH 两个通道、两次 CONNECT、来源查询 0 次。两个适配器各两次 DialContext 的 Deadline 完全相同，距发起约 10 秒。原生 retry 对同一上下文调用拨号和退避，未逐跳重置。另验双 SSH 重定向、普通服务重试和延迟写阻塞。未测所有协议内部计时。
- **T17。** [手测](../../WaylineCore/delay_health_test.go) 在主实例和临时实例各跑三组。A 回 403，B 回 204。自动检测后手测 A 两次，HEAD 为 3/1，整体和 URL 历史各保留原来一条。要求 204、接受任意状态、要求 204 但手测换 URL 时，后续实际出口依次 B、A、B。[共享与独立集合](../../WaylineCore/provider_native_test.go)分别发 1、2 次 HEAD。另验同时自动检测、取消第二次采样和替换旧图。
- **T18。** 原版 Selector.Set 交替写 B、A 各 1000 次，另一协程 Now 读 2000 次，原版 selector.go:86、106 报竞态，配套版通过。TestDynamicTUNLiveSelector 另验无效选择保留原图和有效切换撤销旧代次。[回环集合](../../Tests/Runtime/run.py)默认 A，手选 B，离线重启仍 B。嵌套组中另一集合更早出现同名 B 时仍实走原 B，原成员移除后无交付，显式重选后实走 A。临时 TestGen19 用 loadPool 的文件预览和显式 WaylineSelect，保留原成员切片，原池同名换端口后调用 Update。身份相同，适配器不同，旧切片解析为 REJECT，新切片取新适配器，切换前后两个回环入口各收一次 CONNECT。TestProviderFileRefresh 的普通 Set 仍可回退首项，不能单独证明显式手选。
- **T19。** [来源 DNS](../../WaylineCore/dns_test.go)覆盖静态、文件、HTTP 备用、缓存、更新和用户 DNS 覆盖暖缓存。比较同域名节点按有效、空、有效顺序，目标实收两次。临时 TestPeer19 两端直接 ParseProxy，普通 Shadowsocks UDP、IPv4、同一入口名。系统解析器换成单独的回环 TCP DNS 空回答，来源依次返回回环、空、回环，第四次来源有效但用户节点 DNS 为空回答。原版四次均未创建 PacketConn，前三次走系统替身，第四次走用户。配套版来源查询 3 次、用户 1 次、系统 0 次。成功时 WriteTo 六字节，第一和第三次在指定入口各实收 45 字节，另两次解析失败。未解密或验证远端转发。该对照独立于批次 18 的 NAT 会话键。[ClientHello](../../WaylineCore/provider_test.go)另验三种链接的自动、显式与用户默认指纹，未完成 TLS 会话。
- **T20 选线。** [选线测试](../../WaylineCore/service_selection_test.go)同名运行出口与两个私有出口各实收 15 次，直连 0 次。按当前规则重定向从 DIRECT 到指定出口。普通流量在比较前及期间走 A，显式切换后走 B，旧代次拒绝。按规则和按组比较各一次，Touch 共 0 次，普通请求后为 1 次。连接、TLS、等待响应、换代、超时、规则 DNS、第五次失败后的退避均验取消。延迟首写取消时入口一次、目标零次，未取消的阻塞首写受 10 秒预算约束。48 次取消前后 FD 45→45、goroutine 5→5，连接、Tracker、测量租约和服务占用归零。20 次 SSH 取消后原会话仍可复用。128 个名额占满时额外请求返回 503，取消后 100 毫秒检查为 0/128，后续请求成功。
- **T20 补采。** [Tracker 测试](../../WaylineCore/traffic_test.go)TCP 并发关闭 20 次、UDP 关闭两次共两条，上传/下载分别为 80/100 和 31/42 字节。核对连接 ID、域名、网络类型、去除入站用户与来源端口、重读、溢出及旧窗口回调。强关时快照上传 0，迟到写入后原计数为 4，未多记或追补。

**签名 Core 短连接。** 复用批次 18 最终 x86_64 Debug Core，与本地 debug 切片 cmp 一致，重新通过 codesign --verify --strict。用 [modules.sh](../../Scripts/modules.sh) 的 build_modules、flags 和 objects 链接 [RuntimeSessionTests.swift](../../Tests/RuntimeSessionTests.swift)，仅运行 `session "$core" --traffic`。首次给整个测试套回环沙箱，CoreChecker 再开禁网沙箱时报 check_failed，单独复现嵌套 sandbox_apply 被系统拒绝。将启动脚本当作 Core 又被签名检查拒绝。最终在临时副本单编 CoreProcess.swift，链接时在静态库前放该对象，仅在 Child.launch 设置 currentDirectoryURL 前把运行命令改为 `/usr/bin/sandbox-exec -f "$d/policy" "$core" run`，保留校验进程自身的禁网沙箱、原签名和摘要检查。实收 hello，活跃快照已无该连接，补采一条 5 字节 DIRECT，目标端口相同、无推测 PID。下次采样无重复，停用后无记录，SQLite 重放两次再打开仍一条。未用原样启动器完成此次端到端测试。

### 复验与交接

在仓库根目录执行。以下为常驻用例和隔离回退复验方法，回退版预期可报竞态。实际使用绝对路径启动，P2 首轮另跑的 43 次不计入固定并发的 100 次。临时 TestBudget19、TestPeer19、TestRace19、TestGen19 的输入及断言见上文，未加入仓库。UDP 和 Selector 的原版对照用 `go test -c -race -mod=readonly` 单编独立测试文件，配套版使用 `-overlay` 加载临时测试，未替换生产文件。

```sh
export GOWORK=off GOPROXY=off
d=$(mktemp -d /private/tmp/wayline19.XXXXXXXX)
(cd Tests/Runtime && python3 -B -c 'import run; print(run.SANDBOX)') > "$d/policy"
./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}
mkdir "$d/package"
(cd WaylineCore && python3 -IB source.py "$d/package")
v=vendor/github.com/metacubex/mihomo
u=$(go env GOMODCACHE)/github.com/metacubex/mihomo@v1.19.36
for i in 2 3; do
  cp -R "$d/package/WaylineCore" "$d/p$i"
  if [ "$i" = 2 ]; then
    f=common/queue/queue.go
    sed -i '' '/mihomo\/common\/queue/d; /const _ = queue.WaylineHealthQueueRevision/d' "$d/p2/main.go"
  else
    f=adapter/provider/healthcheck.go
  fi
  cp "$u/$f" "$d/p$i/$v/$f"
  (cd "$d/p$i" && go test -c -race -mod=vendor -o "$d/test$i" .)
done
(cd WaylineCore && go test -c -race -mod=vendor -o "$d/current" .)
cd "$d"
export GORACE=atexit_sleep_ms=0
GOMAXPROCS=8 sandbox-exec -f policy "$d/test2" -test.v -test.run '^TestDNSColdHealth$' -test.count=100
sandbox-exec -f policy "$d/test2" -test.v -test.run '^TestHealthHistoryConcurrentAccess$'
sandbox-exec -f policy "$d/test3" -test.v -test.run '^TestProviderHealthDuringRefresh$'
GOMAXPROCS=8 sandbox-exec -f policy "$d/current" -test.v -test.run '^TestDNSColdHealth$' -test.count=100
sandbox-exec -f policy "$d/current" -test.v -test.run '^Test(DNSColdHealth|ProviderHealthDuringRefresh|HealthHistoryConcurrentAccess)$'
sandbox-exec -f policy "$d/current" -test.v -test.run '^Test(ServiceSelection(CancelStress|SSHCancel|WriteStall|Available|CancelRuleDNS|WriteBudget|Chain|Generation|Deferred|Isolation|NoPath|Native|DynamicGuard|References)|ServiceNativeRetry|DelayUses(CurrentRequestOnly|LoadedDialer|OnlyInstalledGeneration|PrivatePath)|Provider(MemberOptions|HTTPCommit|RuleFileUpdate|FallbackDialerScope|NativeHTTP|ZeroIntervalRefresh)|ParsedRuleDependencies|ExternalClassicalResources)$'
sandbox-exec -f policy "$d/current" -test.v -test.run '^Test(DynamicTUNLiveSelector|ProviderNativeRefresh|ProviderPayloadBoundary)$'
```

**实际命中。** [矩阵](../../Tests/Runtime/mihomo_baseline.py)严格要求 HTTP 和全部 T01～T20，20 项零已知差异，HTTP 通过。T01～T03 静态解析有效，T03 动态和 T05～T08 实走 A。T09 无关失效仍走 A，T10 必需项拒绝并验证修复。HTTP 直连、节点、组、规则、自引用依次 DIRECT/A/B/B/B，失效及移除无交付。T11～T15 各一次请求、分流 AB，503 有备用 BA，无可用备用报错。T16 两端均两次请求，AB→BA。零差异仅指矩阵判定，额外反例仍区分原生继续运行和宿主报告资源错误。T17～T20 分别命中 2、3、2、5 个普通标签 -race 顶层用例，逐项要求 PASS 且无跳过。配套版另跑上述 3+27+3 个常驻顶层用例和 4 个临时用例，均通过，未见竞态。早前集合双层发布、规则发布竞态和 DNS、UDP 会话基线仅作历史依据，不计入本批实跑。

**独立评审。** 从 v1.19.36 逐步重放全部 15 份补丁，14 个目标文件与开发树及源码归档一致。复用批次二进制，在独立临时目录复跑原版 UDP 对照、四项临时用例、六项常驻用例和上述调整沙箱位置的短连接测试，均通过。另核对严格矩阵判定与日志、分别回退的竞态堆栈、配套版冷启动及取消释放记录。确认现有保留依据成立。普通 Shadowsocks UDP 入口实收结果未覆盖 kcptun 组合。

**未覆盖与交接。** 未逐份撤掉全部补丁。未单独撤 P5 或 P6，未单测比较标记经 UDP 前置传递，未重新构造无 P8 的完整宿主或无 P9 的历史采样器。保留这些差异的依据限于上述原版接口、历史反例与当前回归。未改运行逻辑，未重跑完整 Swift、配置集成、应用构建、完整 Xcode Scheme、双架构和发布包。未进行真实接管、系统变更与恢复、提权、外网或长期驻留验证。未启动性能基准。阶段 6 性能验收延至阶段 8，低负载串行、同环境同输入比较改前与最终集成版本，必要时用阶段 5 基线定位退化。阶段 8 使用各版本配套的内核，保留原样启动器与临时启动器的验证区别。

## 批次 20 整体验收与清理

[阶段 8](../requirements/mihomo-integration-plan.md#阶段-8-整体验收与清理)开发验收。起点为干净的 `main@668ac0666583ed993d05d32c6edfcf47ed18e492`，以下集成版包含本批工作区修改，独立评审发现的两项问题均已修正并通过[定向复查](#批次-20-首轮独立评审后修正)。macOS 15.7.7、x86_64、Command Line Tools、Swift 6.2.4、WaylineCore 模块内 Go 1.27.5、Mihomo v1.19.36、Yams 6.2.1。使用本地依赖，`GOPROXY=off GOWORK=off GIT_ALLOW_PROTOCOL=file`。仅使用临时来源、合成内容、禁网或回环样例。保留开发签名。

### 清理依据

- [代理集合编辑器](../../Wayline/Features/Subscriptions/ProxyProviderForm.swift)仍按同址且未填路径提示另设缓存路径。[编译器](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProviders.swift)仅为 HTTP 规则集传递该字段。[缓存键](../../WaylineCore/provider_cache.go)按来源目录、地址、请求头和大小限制隔离代理集合响应。移除这次重复扫描与错误建议，保留配置字段和草稿。文件集合复用规则集的来源相对路径说明，修正[路径诊断](../../Packages/WaylineKit/Sources/WaylinePersistence/ProviderPathDiagnostics.swift)和双语目录。未改变校验、存储或下载行为。
- [矩阵](../../Tests/Runtime/mihomo_baseline.py)七处 record 调用均只传目标结果，移除不可达的 GAP 容许分支。保留全覆盖断言及 `--require` 参数，单列指定项缺失。临时反例把 T09 的出口 A 改为旧错误 provider_selection，断言拒绝。旧标签只保留普通构建和历史标签的接受结果对照。没有生产放行。
- 追查来源授权字段、地址分类、checkedPayload、Swift 规则集下载和有效期缓存，未发现旧执行路径。顶层订阅仍需获取和保存，原始 YAML 用于编辑与定位，运行配置保留来源映射、引用改写、手选身份和候选一致性核验，见[批次 16](#五项判断)。沿用[批次 19](#批次-19-mihomo-补丁逐项处置)的补丁回退证据，未重做拆除对照。本批未改 Go、补丁、构建标记或协议。

### 自动化与用户路径

- 最终 `./Scripts/test-configuration.sh` 两组 Go 检查通过，复用内含的完整 Swift 测试，13 套件报告 767 项通过，包含 proxyProviderPathSafetyAndCache 和签名离线样例。两项条件跳过见下文。路径说明修改前的首轮同样通过，以修改后的结果为准。英文截断修正只涉及应用资源，随后重跑本机构建、严格签名并核对包内英文目录与复验窗口目录逐字节相同。
- `./Scripts/test-runtime.sh` 首次在 Swift 构建中因本批修改 ProviderPathDiagnostics.swift 中止。最终版 `./Scripts/test-runtime.sh --stress` 通过，复用其中相同的全部常规路径。九个 TestProviderCompare 顶层用例通过。30 次启停、100 次重载、1,000 次请求与快照，四次采样均 22 FD、22 goroutine，RSS 从 24,512 到 32,184 KiB。父进程丢失后工作目录、监听和套接字释放。短时结果不能外推长期驻留。
- `./Scripts/test-runtime.sh --race` 通过，普通标签下 TestDNSColdHealth 与 TestProvider 前缀各三轮，竞态宿主覆盖并发替换、认证、TCP、UDP、缓存及独立 DNS。两套图切换未观察到 DIRECT 误投。DNS 覆盖规则集下载前的节点解析、手选、PUT、重载、受控重启、冷暖缓存、在途与迟到结果、授权撤销及 no-resolve。进程并发覆盖 128 个在途请求、独立控制及 64 条 DNS 问题的取消和崩溃回收。
- `./Scripts/build.sh` 和 `codesign --verify --deep --strict .build/Wayline.app` 通过。`./Scripts/test-managed-helper.sh --runtime` 和 `python3 -B Tests/Runtime/managed.py` 通过。普通用户临时目录、模拟网络后端、套接字对和回环服务覆盖旧会话、无效快照、嵌套手选、TCP 连续性、DNS 版本、撤销、独立租约、父子进程异常和回收。
- `./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}` 命中 20 项及 HTTP，全部通过。T01～T08 覆盖节点字段、回环健康地址、关闭检查、链接、Base64、筛选与覆写。HTTP 下载实收 DIRECT、节点 A、组 B、跟随规则 B，指定出口不可用时未送达。T09、T10、T18 区分无关失效、必要选择、同名替换和原身份恢复。签名会话另测 409 后重启、回滚和重新选择。
- T11～T15 各请求一次且出口 AB。T16 原生与集成版各请求两次，AB → BA。另测 text、YAML、domain/ipcidr MRS、文件链接拒绝、重定向、零间隔重启、缓存损坏与备用。在线更新三次拒绝后接受空内容 BB，再恢复 BA。过期缓存 BA 经两次失败后第三次恢复 AB。无备用的 503 定位到规则集，约 20 秒超时原生得到 BB，集成版报告启动失败。撤销启动关闭在途请求。签名会话核对候选和恢复分别失败，修复文件后重试。
- 三种模式下 HTTP、SOCKS、Mixed 实收个人规则 A，其他请求按规则、全局、直连分别走 B、B、直连。跨来源同名、双跳、进程条件、错误重载和 TCP 保持另测。T17～T20 指定的 12 个 Go 用例均实际执行。自动 fallback、url-test 选中 B 且实收 B。手动测速历史与自动健康隔离，同域名不同来源节点解析隔离。选线并发覆盖已加载、临时、双跳和普通请求。取消后 128 个 CONNECT 断开，约 0.75 秒内复用名额。
- 常规会话中的 [verifyShortFlow](../../Tests/RuntimeSessionTests.swift) 使用原样 CoreProcess、配套签名 Core 与回环目标，未用批次 19 的临时启动器。实收 hello，采样时活跃列表已无该项，补采一条 5 字节 DIRECT，端口一致，无推测 PID。下次无重复，关闭记录后无数据，同批写两次并重开 SQLite 仍一条。`./Scripts/test-analysis.sh` 通过对账、缺口、服务归属、IP 范围和隐私检查。
- `python3 -IB Scripts/test-traffic-replay.py` 补验默认跳过的 trafficDiskReplay，合成种子 140、100,000 项输入，24 行齐全。没有提供受信发布包，serviceLibraryReleaseBundle 仍跳过。
- 临时驱动链接本批 Debug 模块，使用 [SubscriptionStore](../../Packages/WaylineKit/Sources/WaylineApplication/SubscriptionStore.swift) 的 addSource、refresh 和 importFiles，重开临时 SubscriptionFiles 后读取目录和文档，核对在线版本已变化。IPv4 顶层来源配 IPv6 资源，交换地址族再测，两个服务分属不同回环端口。顶层第二次仅改无关节点名，外部 HTTP 代理集合、domain 规则集各经 DIRECT 下载。使用文件和在线两份 YAML 分别组合、编译，签名应用内核加载，再用相同在线配置重启。每个方向顶层、集合、规则集各收到两次请求，重启未追加请求。三次各用随机令牌核对两个目标，均为 AB。此项分段执行，更新后重新装载，未模拟更新期间长连接。
- 首次临时样例以无末尾换行的单行 `payload: [app.invalid]` 响应，得到 `rule_provider:0:content`。锁定模块 rules/provider/provider.go 的 rulesParse 此时返回 ErrNoPayload。保持顶层 JSON 输入只把响应换成分行 YAML 即通过，顶层改用分行 YAML 也通过。未修改解析器。

### 隔离窗口与操作

- 按 [test-menu-session.sh](../../Scripts/test-menu-session.sh) 在临时目录以 `--dns-handoff` 方式替换系统交互，使用 `-whole-module-optimization -Onone`，在 DNS 测试后调用已有 selectionChecks。复制 Debug 应用资源和 Core，按脚本的 local-runtime 分支生成临时签名服务样例并重签测试应用，严格验签通过。禁网运行 en 和 zh-Hans，均通过 DNS 编辑器预填草稿、⌘S 分步保存、未修复前禁止激活、修复后启动、离线恢复、冲突、取消、TUN 优先、交接、释放失败、回滚与退出。选线覆盖队列、取消、复测、过期拒绝、独立草稿和同名替换。此处使用模拟 DNS 后端和选线样例。
- `python3 -I Tests/LocalApp.py <临时应用可执行文件>` 通过。真实签名内核、隔离 AppSession 和窗口。TCP/UDP 占用与同端口再开，概览并发 2、6，双跳和临时选线，菜单启动、应用规则、重启、端口改变、停止。真实回环连接核对规则保存后新请求被拒绝。简中和英文各验原始第 2 条错误、浅色 1100 与深色 900 点窗口和键盘焦点。代理页失效手选无默认替换，执行菜单项修复后启动，运行中重选备用组，切到错误来源仍保留已核验 DNS 主出口。1,000 次选择和配置、规则连改得到 2 次组合、2 次准备、1 次已核验安装。服务候选为本地一次性签名样例。
- 首次临时表单构建脚本和日志重名，未生成程序。分开两者后用本机 Debug 对象链接隔离窗口，禁网加载实际 ProxyProviderForm、RuleProviderForm、RuleForm。简中、英文各跑浅色与深色。620 点宽下展开 HTTP 更多下载设置，查看本地文件、规则集和缓存说明。英文路径说明初次在两种文件表单截断，缩短后重编目录，复测完整。实际打开 IN-TYPE 菜单，带空格的 HTTP 和 SOCKS 同时勾选，取消 HTTP 后四种组合均为 `IN-TYPE,SOCKS,DIRECT`。表单采用预填绑定，未手工逐字录入，未遍历完整导航、所有尺寸和所有运行错误弹窗。失效及恢复以窗口、菜单和状态断言为准。
- 退出重开另用两个禁网 Swift 进程，第一次导入本地 YAML，将当前来源与第二个成员 B 的身份写入临时 SettingsFiles，第二次从同一目录重新读取配置、来源和手选。两次各用新回环端口、独立签名 Core，按目标令牌确认走 B。此项没有重开日常桌面实例。切换来源时个人规则和选择的一致性由 [ConfigurationBurstTests](../../Tests/ConfigurationBurstTests.swift) 的生效版本和两组选择断言覆盖。

### 两版性能和资源

A 为本地 `git archive 278c17c916316363ae48d0bd1b1143c808c1c1f1`，C 为本批集成版。使用各自的 Debug 模块和对应签名 Core，未交叉链接。标准命令各跑一次，保留脚本的随机来源和临时端口，编译和打包本身不计入驱动耗时。数值单位为 ms，Pick 为七轮中位数。

| 标准入口 | A | C |
| --- | --- | --- |
| `./Scripts/test-runtime.sh --benchmark-providers` 解析合并 / 编译 / 启动 / 手选 | 190.57 / 305.50 / 2356.32 / 349.37 | 185.27 / 296.85 / 2219.82 / 335.25 |
| 字节 / CPU 秒 / 最大 RSS MiB / 峰值 FD / 套接字 | 111104 / 3.277 / 320.30 / 23 / 12 | 111104 / 3.244 / 320.59 / 35 / 18 |
| `./Scripts/test-runtime.sh --benchmark` 启动 / 手选 / 重载 / 停止 | 1166.09 / 4.20 / 3.39 / 9.90 | 1247.78 / 4.06 / 2.50 / 9.52 |

**固定输入复测。** 在独立副本取 [SessionTests](../../Tests/RuntimeSessionTests.swift) 原有两个样例，固定来源和版本 UUID（分别全 1、全 2），端口 49123。无覆写大组为 500 个回环 HTTP 节点和两组，Pick 为 DIRECT、REJECT 和 MATCH。按 ACCA、ACCA 串行跑大组，首个 ACCA 每次大组后跑一次七轮 Pick。每次驱动前 iostat 两个 1 秒样本，CPU 空闲 81%～95%。两版在 checker.check 调用和编译器还原旧选择、序列化比较处用 ContinuousClock 计时。离线检查包含进程开销，比较已包含在手选中，完整启动包含编译和实际发生的预检。沿用[采样脚本](../../Tests/Runtime/provider_benchmark.py)，每 20 ms 记录驱动与子进程 FD、套接字，同时保留分进程值。CPU 为子进程累计，最大 RSS 不相加。

| 固定样例，中位数（范围） | A | C |
| --- | --- | --- |
| 大组解析合并 | 186.70（186.02～186.95） | 186.84（183.70～188.66） |
| 大组编译 | 307.48（305.49～311.17） | 301.01（293.84～302.64） |
| 大组离线预检 | 760.46（751.25～772.60） | 750.87（747.64～760.76） |
| 大组完整启动 | 2224.31（2221.88～2235.10） | 2208.73（2187.20～2217.99） |
| 大组手选前比较 | 36.52（36.26～37.03） | 36.52（35.73～36.82） |
| 大组完整手选 | 345.72（341.99～347.93） | 337.96（333.49～340.37） |
| 大组 CPU 秒 / 最大 RSS MiB / 各轮峰值 FD、套接字范围 | 3.268 / 320.21 / 23～27、12～14 | 3.243 / 320.80 / 23～24、12 |
| Pick 首次编译（两次，626 字节） | 3.04、3.24 | 3.35、3.61 |
| Pick 实际离线预检，每进程首次启动和首次重载 | 698.00（664.73～701.63） | 692.74（654.63～702.47） |
| Pick 启动 | 1184.36（1108.87～1809.22） | 1204.98（1083.20～1793.64） |
| Pick 比较 / 完整手选 | 0.447 / 4.39（4.02～5.30） | 0.452 / 3.99（3.81～4.31） |
| Pick 重载 / 停止 | 3.14（2.19～702.73） / 10.07 | 2.48（2.24～705.32） / 9.82 |
| Pick 每七轮 CPU 秒 / 最大 RSS MiB / 峰值 FD、套接字范围 | 8.957 / 324.67 / 36～37、19～20 | 8.962 / 325.97 / 31～36、13～19 |

- 无覆写大组 C 编译和完整手选中位数分别低约 2.1%、2.2%，比较相近。Pick 启动高约 1.7%，范围重叠。首次重载包含预检，不能用最大值估算常规切换。针对 Pick 两次首次编译偏高，用无计时探针的标准模块交错 ACCA，每进程预热一次后编译 51 次并核对本版字节一致。A、C 各 102 次，中位数分别 2.05、2.03。小样本、签名启动、系统缓存和采样时机仍有影响，未见持续退化，未追加阶段 5 定位。批次 14～16 的 classical、参数覆写和并行负载记录保留原口径。
- 另用配套 Fixture 固定来源，500 节点两版输出逐字节相同。按 8080 加序号的端口副本反查身份，First 为 DIRECT、REJECT、N0～N499，Second 为 N0～N499，当前项均为第一项。把第二组默认改为不存在的成员，两版报 invalid_selection、index 1。集合首两行改为同名，均报 provider_content，仅指明区段。大组和 Pick 各自真实回环验证 DIRECT → REJECT → DIRECT，按令牌核对送达与未送达。两种计时样例均未配置自动检查，未从耗时推断请求数。
- A 另跑 TestProviderCompareHealth 和 TestProviderCompareRoutes，C 复用压力套件。[TestProviderCompareHealth](../../WaylineCore/provider_native_health_test.go) 在原始图和编译图中分别主动调用两个集合的 `HealthCheck`，不启动定时器。每图两个地址，每地址单轮 24 次 HEAD，每图共 48 次，峰值并发 20，结束时活跃请求为 0。中途关闭的独立用例在 20 次停止。C 另验同 URL 分别期望 204、403 的独立判活和出口 AB。
- 周期调度另据首轮独立评审的签名 Core 回环实测。fallback 和 url-test 均设置 2 秒间隔，关闭 lazy 和统一延迟，各观察到三轮历史，实际出口均为 B，退出码均为 0。
- A 没有 /wayline/selections，首次释放探针返回 403。改用两版共有的 /wayline/groups，单进程交替切换 100 次，每次核对两组身份，缺失选择返回 400 且状态不变。启动、第 10、50、100 次及拒绝后各静置 300 ms，均为 19 FD、12 套接字，goroutine 分别恒为 A 18、C 19，关闭输入均正常退出。另把采样间隔缩为 1 ms 各观察一次，A 捕获 35 FD、18 套接字（驱动 13/3，Core 22/15），C 峰值 27/14，两版最后都只余驱动 3/0 后退出。峰值含两端短暂同时打开的描述符，不能由此定位标准 C 那一次的每个 FD。未观察到持续增长。

### 五项标准与交接

| [最终标准](../requirements/mihomo-integration-plan.md#最终验收标准) | 本批证据与限制 |
| --- | --- |
| 配置兼容性 | T01～T08、T11～T16 和双栈订阅样例达到目标。原生接受能力以锁定版本、实际构建和资源归属为界。未覆盖全部协议建连。 |
| 故障影响范围 | T09 的失效备用组与 503 未阻止 A。T10 必需手选失败，修复可启动。必要规则集没有可用内容时仍报告加载失败。 |
| 用户意图一致性 | 三模式、个人规则、下载出口、健康隔离、重名恢复、来源 DNS、选线取消与保存重开均有状态或实际收包证据。未授权的真实接管路径不作推断。 |
| 内核集成边界 | HTTP、解析、更新和路由沿用原生执行。保留独立 DNS、身份、授权、恢复与关闭观察，15 份补丁的证据和移除条件见[批次 19](#原版差异调用和移除条件)及[专题](../mihomo-native-integration.md#升级对照与移除条件)。 |
| 长期维护成本 | 旧来源分类、规则集下载和重复校验的移除保留回归覆盖。本批删除失效提示扫描和测试容许分支，未引入新状态或缓存。维护成本未做量化预测。 |

**兼容与降级。** 沿用[批次 16](#原生选择资源与定位)的混版反例。旧 Core 可能拒绝省略旧清单或带参数覆写的新产物。应用与 Core 使用配套版本，从原始配置重新编译。降回旧 DNS 校验前须补齐国内列表和全局引导 IP。零间隔有效缓存重启不会强制刷新，声明摘要相同不能证明远端内容相同。绕过桌面会话锁的两个独立写入者仍有[迟到的不同 200 覆盖新缓存](#会话状态与边界)的历史边界，本批未重做写入排序实验。

**未覆盖项。** 本机仅有 Command Line Tools，未验完整 Xcode Scheme、arm64 应用、正式分发、受信服务发布包、跨权限安装升级、真实订阅、公网、VPN、系统代理与 DNS 变更、真实 TUN 和实机恢复。未复跑阶段 2 已记录的通用菜单滚动失败，定向窗口结果不覆盖该项。批次 19 的 kcptun 等未验组合仍保留。未更改上游、权限、恢复方式或开发计划。

### 批次 20 首轮独立评审后修正

- **P2 退出状态。** [回环助手](../../Tests/Runtime/run.py)原先只在竞态模式核对收尾退出码。修正前用签名 Core 重现 T09/static，实收 A、正常退出后把测试观察的返回值置为 7，普通模式仍放行。现将退出码断言放在清理完成且测试主体正常返回之后，默认要求 0。仅上传中主动 KILL 的用例显式要求 −9。TERM 仍要求 0。预期启动失败仍核对 failed 事件、对应错误码及非零退出。正常运行后的非零退出引发普通断言，不能被捕获为 StartupFailure。保留竞态报告检查。
- **定向反例。** 临时驱动用既有 Fixture、签名 Core 和回环 Lab 复测 T09/static。正常退出通过，模拟返回 7 时普通和竞态检查均拒绝。主体同时抛错时保留原错误。曾尝试用 shell 包裹签名 Core 改变退出码，控制连接在 /version 处断开，未计为有效反例。另用回环沙箱内的独立进程输出 ready，模拟 /version，读至 EOF 后真实退出 7，两个模式均拒绝且保留主体异常。未改变生产进程或放宽控制对端检查。
- **本轮实测。** 串行执行 `./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}`，20 项和 HTTP 通过，含 T09/static 实收 A、T10 provider_selection、明确预期的下载和规则加载失败。`./Scripts/test-helper.sh` 通过签名监听归属、关闭后拒绝及租约计时。`./Scripts/test-runtime.sh --race` 通过，包含竞态宿主和并发替换。另用临时 Python 驱动导入 run，直接运行 lifecycle、provider_pins 和 stress，核对端口占用、EOF、TERM、KILL、重启、手选失败与恢复，30 次启停、100 次重载及 1,000 次请求和快照通过。
- **P3 计数。** 已按原始断言更正[健康请求数及周期调度口径](#两版性能和资源)。复用本批两版健康对照、性能计时及首轮独立评审的周期观察。其余配置、应用、签名、分析及窗口结果沿用本批记录，未重跑完整套件和性能基准。此次只改测试和记录，前述未验环境不变。
- **定向复查。** 两项均已关闭。独立复验 T09/static、真实退出 7 的测试进程、TERM 和 KILL、动态身份失效的 T10 两条失败路径及竞态报告反例，未发现直接回归。健康检查计数与 Go 断言一致。复查复用了修正后的严格矩阵、Helper、竞态与压力日志。

### 综合评审后修正 P1 空组回退的拨号依赖

- **复现。** 基于 `fac999d`，Mihomo v1.19.36。用 Swift Fixture 编译有效文件集合和回环 SOCKS 节点。Relay 的历史手选失效，仍可重选 A。Pick 在组内筛空，回退到通过 Relay 拨号的 B。旧签名 Core 错误接受直接使用 Pick 的冷启动和选择核验。Parent 从 A 切入 Pick 返回 204，代次 1→2。综合评审实测该路径请求 EOF。
- **定位与修正。** Swift 保留定义并把集合默认选择交给原生解析。[出口快照](../../WaylineCore/provider_groups.go)隐藏回退成员时曾同时丢失拨号依赖。现在仅在 Selector 实际选中隐藏回退时保留其内部拨号代理，沿用手选核验。空成员、空选择、显式身份、加载失败和必要出口检查不变。原生不接受直接回退到组。没有增加自动组选路、健康探测或负载均衡调用。Swift 编译检查依赖环，直接输入 Core 的回退节点和组也可能共同成环，按配置代理表规模限定遍历，重复路径返回 `provider_selection`。
- **持久回归。** [T10/empty-fallback](../../Tests/Runtime/mihomo_baseline.py)覆盖冷启动拒绝、未选分支隔离、切入 400、代次及选择不变、前后实收 A、重选 Relay 后切入实收 A→B，以及筛选保留 A 时忽略失效的回退链。[provider_pins](../../Tests/Runtime/run.py)直接构造 Pick→B→Pick。最初预期整图热替换返回 400，实测外部集合及拨号配置先命中既有重启边界 409，旧图仍实收 A。另起进程核实环本身触发 `provider_selection`。
- **串行实测。** `./Scripts/test-configuration.sh` 两组 Go 和完整 Swift 767 项通过。`./Scripts/test-runtime.sh --stress` 含常规运行、自动组健康对照、Swift 会话重选、重启与回滚、内联空组 DIRECT 和 REJECT、DNS 撤销与短连接，通过 30 次启动、100 次重载、1,000 次请求与快照，四次采样均为 22 FD、22 goroutine。`./Scripts/test-runtime.sh --race` 通过，含直接回退循环与并发替换。`./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}` 命中 20 项和 HTTP，含新增 T10、原有 T09、T10 和 T18 的刷新、歧义及选中出口。`./Scripts/build.sh` 本机 x86_64 和 `codesign --verify --deep --strict --all-architectures .build/Wayline.app` 通过。
- **应用内签名 Core。** 严格矩阵自行编译宿主。另取上述应用内 Core 验签，用同版 Swift Fixture 和回环 Lab 重跑新增 T10 和 provider_pins。临时驱动在同一进程原子更新有效文件，组只保留 A。初始实收 A，文件改为只有 B 后组筛空，连续 100 次 GET /wayline/selections 返回 400，恢复 A 后核验成功且实收 A。初始、第 1、10、50、100 次拒绝及恢复后各静置 400 ms，用 libproc 与 /wayline/stats 采样，六次均为 25 FD、21 goroutine。
- **复用与限制。** 相对 `fac999d` 仅修改 Core 内部路径核验、回归和文档。沿用批次 20 未变的窗口交互、分析与托管环境记录。保留[原性能对照](#两版性能和资源)，没有重跑两版计时，原数据不含本次遍历边界和回退链开销。本轮只用禁网和回环合成输入，未验真实系统接管、跨权限恢复、完整 Xcode Scheme 或 arm64 应用。
- **独立复查。** P1 已关闭。签名 Core 和同版 Swift Fixture 复验冷启动、父组切换、文件连续刷新、手选修复、必要出口及回退循环。经过 64 层手选组仍可实收 A→B，末端手选失效时正确拒绝。在负载均衡请求间插入 1、3、5、7 次核验，实收顺序与无额外核验时一致。复用本轮配置、压力、竞态、严格矩阵与构建结果。

### 综合评审后修正 P2 来源节点服务器键与 DNS

- **既有缺口。** 综合评审在 `278c17c` 和 `fac999d` 复现顶层节点大小写差异。本轮从 `aa8bdea` 出发，使用 Swift Fixture、应用内签名 Core、合成订阅及独立回环 TCP DNS。旧版顶层 SOCKS5 节点的 `server` 收到两次查询并实收 A，换成 `SERVER` 或 `SeRvEr` 后来源查询为零，请求 EOF。文件集合三种写法均收到两次并实收 A。旧版内联集合只有小写和精确键共存样例成功。用临时 Fixture 检查组合前的诊断，别名样例报首项缺少服务器，`mergeBlocked` 为真，进而抛出 `SourceIssue.stale`。
- **原因与修正。** v1.19.36 的适配器解码器先取精确键，再忽略大小写查找。[Swift 入口](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProxies.swift)原先仅用小写键匹配策略。[集合校验](../../Packages/WaylineKit/Sources/WaylinePersistence/ProxyProviderYAML.swift)也只识别小写服务器字段。两处现在优先取精确键，缺省时识别[唯一别名](../../Packages/WaylineKit/Sources/WaylineDomain/NodeSettings.swift)。没有精确键且多个别名并存时，沿用外部集合 `proxyOption` 不猜测入口的边界。校验只在有效节点副本上补键，保留原始配置和编译输出中的键名。未修改上游、Core、资源授权、拨号顺序或用户独立 DNS。
- **定向实测。** `./Scripts/test.sh --filter subscriptionDNSStaysWithOriginalNode` 命中 1 项，覆盖普通与测速编译、保留别名及精确键选用不同上游。[T19 回环对照](../../Tests/Runtime/mihomo_baseline.py)经 Swift 编译，另用签名 Core 实测顶层、内联、文件集合各四种输入（小写、大写、混合大小写、大写在前且小写指定不同入口）。12 组各收两次来源查询并实收 A。持久断言核对实际收包端口及出口，不固定请求次数。B 通过 A 拨号时来源查询为零，实收 A→B。[跨来源用例](../../Tests/Runtime/run.py)在同一进程使用两个订阅、同名节点、同一 `SERVER` 域名与两个独立回环端口。个人规则引用另一订阅实收 A，主配置实收 B，各自仅查询对应端口。
- **本轮串行实测。** `./Scripts/test-configuration.sh` 通过两组 Go 和 13 套 767 项 Swift 测试。`./Scripts/test-runtime.sh` 通过，含签名 Core 的 cross、crossDNS、独立 DNS、重选、恢复及 P1 回退循环。`./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}` 命中 HTTP 和全部 20 项，包括 T10/empty-fallback、新增 T19 四组、TestDNSSubscriptionNode 和 TestServiceProviderClientHello。原有 Go 用例复验用户 DNS 覆盖暖缓存和撤销后恢复、服务选线来源隔离、Shadowsocks UDP、HTTP 备用及更新。`./Scripts/build.sh` 本机 x86_64 和 `codesign --verify --deep --strict --all-architectures .build/Wayline.app` 通过。应用内 Core 与定向回环使用的签名文件逐字节相同。
- **复用与限制。** 沿用 P1 未变 Core 的竞态与压力结果及批次 20 未变窗口交互记录。新增 Swift 和回环断言由本轮配置、运行及矩阵覆盖。保留批次 20 的 `fac999d` 性能记录，未计入后续 P1、P2 修正，未重跑计时。仅禁网或回环合成输入，未测真实订阅、系统接管、跨权限恢复、完整 Xcode Scheme 或 arm64 应用。
- **独立复查。** P2 已关闭。用同版 Swift Fixture 与应用内签名 Core 独立复验 12 组输入、跨来源隔离和前置代理，查询端口及实际出口与上述结果一致。另测两个别名与精确键并存，顶层和内联均按精确键实收 A。移除精确键后，顶层不注入来源 DNS，内联仍因入口不明确而未通过校验。已逐字节核对 P1、P2 测试与应用内的 Core，复用同一 Core 的压力与竞态结果。

### 最终综合评审结论

独立综合评审先核对 `278c17c..fac999d` 的 14 个提交、107 个文件，再分别复查空组回退拨号依赖（`aa8bdea`）和来源节点服务器键（本次修正）。两项均已关闭，未发现其他确认的交付阻断项。阶段 0～8 在约定的隔离环境和测试范围内通过[五项验收标准](../requirements/mihomo-integration-plan.md#最终验收标准)。

- **配置兼容性。** 原生解析与唯一大小写别名对照通过。多个别名冲突时仍受上述边界限制。
- **故障影响范围。** 未选分支失效不阻断可用出口。实际使用的回退链失效时拒绝切入，修复后可重选。
- **用户意图一致性。** 切换失败时保留原代次、选择和出口。跨来源 DNS 隔离和前置代理优先级有实际收包证据。
- **内核集成边界。** 网络执行沿用 Mihomo。保留的 15 份补丁均有用途和移除条件，两项修正未新增上游补丁。
- **长期维护成本。** 移除重复解析和预检后保留回归用例。两个 Swift 入口共用别名识别逻辑，未新增解析器、缓存或请求流程。

[性能对照](#两版性能和资源)截至 `fac999d`，不含两项修正。兼容、降级、既有问题与未验环境见[批次 20 交接](#五项标准与交接)。本结论仅覆盖集成交付，未验真实网络接管和正式分发。
