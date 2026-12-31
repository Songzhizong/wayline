# Wayline 与 Mihomo 集成代码调整计划

**范围与基线**　审查始于 `main` 的 `5c5af19` 及当时的工作区改动。阶段 0 以 `278c17c` 和 [Mihomo v1.19.36](../../WaylineCore/go.mod) 固定生产基线，已包含代理集合下载、重定向和 IPv6 预览等修改。后续阶段在当前工作区执行，先核对差异，保留已有有效改动和无关编辑。

**目标**　使用户能直接使用 Mihomo 支持的配置，减少局部资源失效对代理启动的影响，消除重复的网络执行和配置审核逻辑。保留跨来源身份、显式手选、来源级节点 DNS、服务选线、短连接统计和 macOS 系统恢复能力。

本文保留第一轮调整和验收条件。进程、地理资源、空文件、手选和指纹的后续变化见[第二轮取舍](archive/0.4.0/mihomo-integration-simplification-plan.md#已确定的取舍)。第一轮实施与验收见[分批验证记录](../research/mihomo-baseline.md)，当前行为见[本地运行](../local-runtime.md)和[内核集成与适配依据](../mihomo-native-integration.md)。实施遵循[工程约定](../../AGENTS.md#工程约定)与[内核集成边界](../architecture.md#内核集成边界)。

[阶段与依赖](#阶段与依赖) · [回归矩阵](#核心回归矩阵) · [实施批次](#建议的实施批次) · [范围限制](#本轮不纳入的内容) · [最终验收标准](#最终验收标准)

## 阶段与依赖

P0、P1、P2 仅表示本专项内的问题优先级。阶段 0～5 为核心调整，阶段 6 精简配置编译，阶段 7 按独立证据决定是否修改。阶段 8 验收实际合入的全部调整。

| 阶段 | 优先级 | 主要收益 | 依赖与可并行工作 | 风险 |
| --- | --- | --- | --- | --- |
| [0　行为基线与回归样例](#阶段-0-行为基线与回归样例) | P0 | 确定删除依据和必须保持的行为 | 先核对版本、环境和现有断言 | 低 |
| [1　节点字段与健康检查](#阶段-1-节点字段与健康检查) | P0 | 恢复合法配置和预览 | 依赖 0，可与 2 独立进行 | 中 |
| [2　失效资源与手选](#阶段-2-失效资源与手选) | P0 | 无关资源失效时仍能启动 | 依赖 0，与 3～5 合并验证 | 高 |
| [3　代理集合原生解析](#阶段-3-代理集合原生解析) | P0 | 恢复原生格式、筛选和覆写顺序 | 依赖 1 | 高 |
| [4　代理集合原生下载](#阶段-4-代理集合原生下载) | P1 | 减少来源分类和重复 HTTP 行为 | 依赖 3，地址分类可独立清理 | 高 |
| [5　规则集原生生命周期](#阶段-5-规则集原生生命周期) | P0 | 解决加载失败、错误备用及更新问题 | 5A 和原生对照可提前，5B、5C 依赖相关下载与资源机制 | 很高 |
| [6　配置编译与策略组](#阶段-6-配置编译与策略组) | P1 | 减少重复解析及行为偏差 | 按模块整合 2～5 | 高 |
| [7　DNS、网络执行与内核补丁](#阶段-7-dns网络执行与内核补丁) | P2 | 缩小长期自研维护范围 | 独立对照，结合阶段 6 后的实现判断 | 很高 |
| [8　整体验收与清理](#阶段-8-整体验收与清理) | 必须 | 确认用户路径、恢复和维护边界 | 汇总实际调整，补验交叉影响 | 高 |

主要依赖为 0 → 1 → 3 → 4 → 5。阶段 2 从 0 独立开展。规则集的重要性高于部分前置工作，已确认的误拦可先处理，原生迁移再复用代理集合阶段验证过的资源管理方式。

## 阶段 0 行为基线与回归样例

**已完成**　[阶段 0 实测记录](../research/mihomo-baseline.md)包含 T01～T20 的输入、预期、实际结果和旧断言处理依据。新对话从[分阶段复验入口](../research/mihomo-baseline.md#分阶段复验入口)及本文对应阶段开始。基线记录的差异由后续阶段处理。

本阶段不改变生产行为。使用合成订阅、临时目录、模拟响应和回环服务，保持输入、构建选项及网络条件可对照。

| 环境 | 用途 |
| --- | --- |
| 未修改的 Mihomo v1.19.36 | 确认原生解析、筛选、更新及实际执行结果 |
| 审查基线的 WaylineCore | 记录现有产品能力和已确认的失败条件 |
| 各阶段调整后的 WaylineCore | 对照目标行为并检查直接回归 |

### 核心回归矩阵

每个正常场景都配对真实失败场景。按路径记录解析结果、可见成员、真实请求、实际出口或规则命中，避免只检查配置能否通过。

| 编号 | 场景 | 最终预期 |
| --- | --- | --- |
| T01 | WireGuard 显式关闭远程 DNS | 原生解析成功时正常接受 |
| T02 | WireGuard 使用协议自身 DNS | 沿用原生行为 |
| T03 | 节点含 `routing-mark` | 交由原生处理 |
| T04 | 本地健康检查地址 | 接受原生支持的地址 |
| T05 | 关闭健康检查但保留 URL | 地址分类不阻止应用和预览 |
| T06 | 集合为节点 URI | 原生支持时正常加载 |
| T07 | 集合为 Base64 内容 | 原生支持时正常加载 |
| T08 | 被过滤成员包含额外字段 | 有效成员仍按原生结果加载 |
| T09 | 无关策略组的手选失效 | 其他有效路径正常运行 |
| T10 | 实际使用的手选出口失效 | 明确提示，不静默替换出口 |
| T11 | 本地配置引用 HTTP 规则集 | 不依赖在线订阅地址，正常加载 |
| T12 | 在线订阅引用跨域规则集 | 正常加载 |
| T13 | 规则集显式指定 DIRECT | 正常加载且实际使用指定出口 |
| T14 | YAML 规则集使用 `rules` | 原生支持时正常加载 |
| T15 | HTTP 规则集声明备用内容 | 先执行原生加载流程，能区分实际生效内容 |
| T16 | 运行期间规则集到期 | 按原生生命周期更新，验证命中结果 |
| T17 | 手动测速与自动健康检查共存 | 手动测速不改变自动组状态 |
| T18 | 动态集合更新后出现同名成员 | 保持显式手选身份 |
| T19 | 不同订阅含同域名节点 | 来源级节点 DNS 保持隔离 |
| T20 | 服务选线取消和短连接统计 | 取消能释放检测名额，采样间隔内结束的连接得到补采 |

### 旧断言的处理

核对 [Go 离线检查](../../WaylineCore/check_test.go)、[集合测试](../../WaylineCore/provider_test.go)、[Swift 集合集成](../../Packages/WaylineKit/Tests/WaylineKitTests/ProviderIntegrationTests.swift)、[代理编译](../../Packages/WaylineKit/Tests/WaylineKitTests/ProxyCompilationTests.swift)、[规则定位](../../Packages/WaylineKit/Tests/WaylineKitTests/RuleLocationTests.swift)和[运行回环测试](../../Tests/Runtime/run.py)。

- 保留验证明确产品契约的断言，补齐已复现缺陷的反例。
- 仅证明旧限制存在的断言随相应限制一起修改。依赖内部实现的断言改为检查最终成员、出口、规则内容和实际执行结果。
- 对比普通构建与特殊编译标签的行为。测试不为生产接口增加放行分支。

**完成条件**　每个已确认问题有复现方式，保留能力有回归样例，能够区分原生行为差异、明确的产品取舍和真实缺陷。

## 阶段 1 节点字段与健康检查

**已完成**　[阶段 1 复验与交接](../research/mihomo-baseline.md#阶段-1-复验与交接)记录本阶段结果和未处理差异。

### 1.1 精简节点字段审核

入口为 [check.go](../../WaylineCore/check.go) 的 `invalidProxyResource`、`proxyResources` 和 [MihomoProxies.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProxies.swift#L172)。

**删除**　取消对 `remote-dns-resolve`、协议自身的 `dns` 和 `routing-mark` 的统一拒绝。移除仅凭字段名递归拒绝嵌套选项的判断，清理与适配器重复的协议参数检查和缺少独立产品依据的协议黑名单。

**调整**　由 Mihomo 的 `adapter.ParseProxy` 判断协议参数。逐项核对 SSH、WireGuard、证书、文件型参数与当前构建能力。涉及真实文件读取的字段按 Wayline 的资源归属和授权范围处理。区分解析成功、构建包含该能力和实际建连成功。

**保留**　Wayline 私有编译字段的归属、资源身份、引用改写、个人节点编辑契约、必要的本地文件访问边界及错误来源定位。

### 1.2 删除自动健康检查地址分类

原 `health_url.go` 和 `health_url_loopback.go` 已删除。现有入口为 [check.go](../../WaylineCore/check.go) 和[集合预览](../../WaylineCore/provider_groups.go)。

**删除**　清理对回环地址、私有 IP 字面量、`.local` 和单标签主机名的额外拒绝，移除已关闭健康检查仍执行地址分类的流程及失去用途的辅助函数。

**调整**　分别核对订阅策略组 URL、代理集合健康检查 URL、组继承的集合地址、个人组跟随的全局测速地址和手动测速地址。将测试网络隔离放在合成配置、回环服务与外部沙箱中。

**保留**　用户设置与输入反馈、地址继承、原生调度、手动测速独立历史和测试网络隔离。

### 验收

运行 `./Scripts/test-configuration.sh` 和 `./Scripts/test-runtime.sh`。覆盖 T01～T05、T17，并核对以下行为。

- 无效 WireGuard 参数和当前构建不支持的协议仍能返回真实错误。
- 普通节点、内联集合和动态集合均采用原生参数判断。
- 关闭健康检查后，残留 URL 不阻止集合预览。一次性预览不会启动周期健康检查。
- 普通构建与测试构建对相同业务配置的接受结果一致。单独核对 `TestServiceSelectionLazySelector`，区分回环测试标签与产品行为。

**完成条件**　各类节点和策略组不再因额外的字段或地址分类而失败，真实错误仍能定位。

## 阶段 2 失效资源与手选

**已完成**　[阶段 2 复验与交接](../research/mihomo-baseline.md#阶段-2-复验与交接)记录静态与动态手选、嵌套切换和恢复。以下保留原验收范围。

### 2.1 区分完整资源定义与当前运行依赖

核对 [ConfigurationComposer.swift](../../Packages/WaylineKit/Sources/WaylineApplication/ConfigurationComposer.swift#L347)、[ProxySelection.swift](../../Packages/WaylineKit/Sources/WaylineApplication/ProxySelection.swift) 和 [MihomoProxies.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProxies.swift#L313)。原有 `required` 同时承担保留可切换定义和判断启动依赖的职责。

| 资源范围 | 处理方式 |
| --- | --- |
| 供展示和后续切换的资源 | 保留定义，局部失效不阻止无关路径 |
| 当前规则引用的出口、全局出口、已启用个人规则出口 | 检查本次所需的依赖与选择 |
| 嵌套手选组 | 沿实际选择路径核对 |
| 未选中的备用分支 | 历史选择失效仅影响相关分支 |
| 测速、检测临时目标 | 局部失败仅影响对应任务 |

**删除**　去掉所有历史手选统一作为启动必要条件的判断，包括无关组的 `lostPin` 导致整个组合失败，以及 Go 遍历全部保存选择时统一中止启动的行为。

**调整**　优先复用规则依赖、个人出口、成员映射和 `checkExits`。区分用户希望使用的成员和当前实际可用的成员。保留失效意图，允许重新选择。分析依赖时不额外选组、不推进负载均衡、不改变健康状态。

### 2.2 统一编译、启动、切换和核验

| 环节 | 入口与调整 |
| --- | --- |
| Swift 编译 | 在 [MihomoCompiler.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoCompiler.swift#L194) 区分需核验的手选和保留以供切换的定义 |
| Go 启动 | [provider_groups.go](../../WaylineCore/provider_groups.go#L69) 处理 `cfg.choices` 时区分必要选择和暂时失效的选择 |
| 运行期间切换 | [controller.go](../../WaylineCore/controller.go#L265) 检查新选择与依赖它的父组，避免误伤未受影响的路径 |
| Swift 启动后核验 | [MihomoBridge.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoBridge.swift#L437) 核验 `candidate.pins` 时与启动范围一致，覆盖配置替换与失败恢复 |

**保留**　显式手选身份、跨集合重名与覆写后歧义检查、必要出口有效性及重新选择入口。不能通过清空选择、自动采用首项、替换成同名成员、回退 DIRECT 或删除全部未使用策略组来消除错误。

### 验收

运行 `./Scripts/test.sh`、`./Scripts/test-runtime.sh`、`./Scripts/test-runtime.sh --race` 和 `./Scripts/build.sh`。重点覆盖 T09、T10、T18。

| 场景 | 预期 |
| --- | --- |
| 无关组手选失效或集合下载失败 | 其他有效路径仍可启动并正常使用 |
| 实际使用的手选或父组已选子组失效 | 明确提示对应出口失效，不静默切换 |
| 父组已选分支正常，未选子组失效 | 已选路径正常运行 |
| 集合更新移除当前成员，其他集合出现同名成员 | 不误选其他成员 |
| 手动重新选择有效成员 | 恢复正常运行 |
| 重启、重新应用、热切换和失败恢复 | 用户选择与实际出口保持一致 |

使用隔离应用检查失效状态、重新选择、启动失败与恢复，核对代理页和菜单栏的显示。

**完成条件**　无关失效资源不再阻断正常配置，实际使用的显式手选保持一致。

## 阶段 3 代理集合原生解析

**已完成**　[阶段 3 复验与交接](../research/mihomo-baseline.md#阶段-3-复验与交接)记录原生解析对照、适配入口和阶段 4 的验证边界。

先处理响应内容，再改网络下载，便于分别定位格式兼容和下载行为问题。入口为 [provider.go](../../WaylineCore/provider.go#L301)、[provider_groups.go](../../WaylineCore/provider_groups.go) 和 [Mihomo 原生集合解析器](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/adapter/provider/provider.go#L375-L455)。

### 3.1 删除自研全量解析

**删除**　移除 `checkedPayload` 强制要求 YAML、所有候选节点先通过字段审核、原生筛选前判断全部成员协议合法性的流程。清理多余的 YAML 解码、重新编码和重复遍历，以及与原生重复的格式识别、筛选及覆写检查。

**调整**　Wayline 提供资源和必要的来源信息。Mihomo 识别集合格式，执行筛选、去重和覆写，随后解析适配器。Wayline 从实际结果取得成员、身份和运行状态。

| 需要保留的职责 | 调整方式 |
| --- | --- |
| 来源级节点 DNS | 核对原生解析过程中适合注入的位置，保留最小差异 |
| 用户默认客户端指纹 | 仅在节点未明确配置时生效 |
| `dialer-proxy` 引用 | 保留跨来源名称映射，按覆写后实际依赖处理 |
| 诊断脱敏 | 保持脱敏能力，减少对完整 YAML 预解析的依赖 |

先核对原生公开接口能否承载这些职责。避免为去掉 `checkedPayload` 而复制完整的 Provider 解析器。

### 3.2 保持原生错误语义

对照过滤后无成员、实际格式损坏、错误节点分别被过滤和保留、覆写消除或引入错误、重复名称、分段筛选以及更新失败时已有可用集合的状态。

### 验收

覆盖 T06～T08、T18、T19。使用 [Provider 测试](../../WaylineCore/provider_test.go)、[原生行为测试](../../WaylineCore/provider_native_test.go)与[编译对照](../../WaylineCore/provider_compare_test.go)，通过 `./Scripts/test-configuration.sh`、`./Scripts/test-runtime.sh` 验证。

- 核对 `TestProviderPayloadBoundary`、`TestProviderMemberOptions`、`TestProviderMixedAndPartialFailure`、`TestProviderFileRefresh`。
- 核对 `TestServiceProviderNativeOrdering`、`TestServiceProviderHealthIsolation`、`TestProviderCompareSelection` 和 `TestProviderCompareRoutes`。
- 用 YAML、URI、Base64、混合协议和带覆写的集合比较最终成员、名称、顺序、节点参数及实际出口。用损坏内容核对原生错误和已有运行状态。

**完成条件**　在 Wayline 支持的业务语义范围内，成员、顺序、筛选和覆写结果与原生一致。通过实际请求确认使用的出口。

## 阶段 4 代理集合原生下载

**已完成**　[阶段 4 复验与交接](../research/mihomo-baseline.md#阶段-4-复验与交接)记录下载出口、条件请求、单个 Fetcher 的接入依据和阶段 5 的验证边界。

保留审查基线中已恢复的原生重定向、回环跨端口访问、IPv6 和 Hosts 预览行为。

### 4.1 删除来源地址分类

核对 [RuntimeProviders.swift](../../Packages/WaylineKit/Sources/WaylinePersistence/RuntimeProviders.swift#L18)、[SourceDocument.swift](../../Packages/WaylineKit/Sources/WaylineDomain/SourceDocument.swift)、[MihomoProviders.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProviders.swift#L52) 和 [provider.go](../../WaylineCore/provider.go#L52)。

**删除**　确认没有其他实际职责后，删除以下字段、函数及其 Swift 到 Go 的传递、字段白名单、来源授权分类断言、错误文案和失效说明。

- `providerOrigin`、`wayline-origin`、`wayline-user-provider`。
- `providerAddress`、`providerURL`、`loopbackHost`、`localProviderOrigin`、`providerPort`、`sameProviderOrigin`。

**保留**　订阅身份，用户新增、原始和覆写资源的区别，以及本地文件和缓存的归属。

### 4.2 恢复原生 HTTP 请求语义

对照 [Mihomo HTTP Vehicle](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/component/resource/vehicle.go#L124-L171) 与 [HttpRequest](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/component/http/http.go#L69-L93)。

**删除或替换**　去掉强制使用 `WithDialer(dialer.NewDialer())` 的逻辑、重复的请求头处理、只接受 HTTP 200 的独立判断，以及可由原生承担的响应摘要、更新和退避机制。解除对非 DIRECT 下载代理的统一拒绝时，一并恢复对指定出口的实际支持。

**调整**　优先复用原生 `HTTPVehicle`、`Fetcher` 和下载代理能力。逐项核对以下差异。

1. 将用户声明的下载代理映射为编译后的名称，区分集合下载代理和节点的 `dialer-proxy`。
2. 核对冷启动时代理是否就绪，下载代理自身依赖集合时遵循原生初始化顺序。
3. 区分无网络的离线检查、一次性预览和正式运行。预览没有完整运行隧道时，核对实际可用的下载路径。
4. 将原生缓存、ETag 和更新间隔与 Wayline 来源目录配合。指定下载代理无法使用时返回真实错误，不静默改走直连。

### 4.3 收敛缓存和文件适配

在 [provider_cache.go](../../WaylineCore/provider_cache.go) 保留来源隔离、应用与托管内核之间的文件权限、路径及目录归属、写入完整性和更新失败后对已有有效内容的处理。

分别核对 10 MiB 上限、缓存复用和零间隔手动更新的产品契约与原生表现。没有实际依据时不同时改变容量策略。

### 验收

执行 `./Scripts/test-configuration.sh`、`./Scripts/test-runtime.sh --stress` 和 `./Scripts/test-runtime.sh --race`。以下场景使用回环服务验证。

| 场景 | 验证重点 |
| --- | --- |
| 本机跨端口、IPv4、IPv6、localhost、Hosts | 实际取得资源，遵守内核地址族及主机映射设置 |
| 同源和跨域跳转、自定义请求头、不同 HTTP 状态码 | 对照原生实际请求与响应处理 |
| ETag、条件请求和零间隔手动更新 | 避免重复下载，刷新时机正确 |
| DIRECT、指定代理和代理暂时不可用 | 观察实际下载出口，无静默替换 |
| 缓存损坏、更新中断与重复刷新 | 能从真实错误恢复，无错误替换和多余任务 |
| 预览与正式运行 | 区分一次性读取和周期刷新 |

**完成条件**　Mihomo 主导 HTTP 执行。Wayline 不再按来源和主机类别决定正常地址的可用性，仍能正确管理自身资源。

## 阶段 5 规则集原生生命周期

此阶段优先级为 P0，分三个可分别验收的部分。5A 可以提前消除现有阻断，5B 和 5C 共同完成外部规则集迁移。

**进度**　5A 与 5B 合并实施并通过独立复查。见[5A 与 5B 验证记录](../research/mihomo-baseline.md#阶段-5a-与-5b-复验及交接)。[5C 已完成本机验收和独立复查](../research/mihomo-baseline.md#阶段-5c-复验与交接)。

### 5A 消除已确认的加载误拦

核对 [RuntimeProviders.swift](../../Packages/WaylineKit/Sources/WaylinePersistence/RuntimeProviders.swift#L44)、[SubscriptionFiles.swift](../../Packages/WaylineKit/Sources/WaylinePersistence/SubscriptionFiles.swift#L37) 和 [SubscriptionHTTP.swift](../../Packages/WaylineKit/Sources/WaylinePersistence/SubscriptionHTTP.swift#L111)。

**删除**　去掉 HTTP 规则集必须取得在线订阅地址、必须与订阅同源、拒绝显式 `proxy: DIRECT` 和仅识别 YAML `payload` 的限制。消除在发起下载前因 Wayline 额外限制而直接采用备用内容的路径。

**调整**　优先随原生迁移解决。若生命周期迁移暂时受阻，可先独立交付能够直接去掉误拦的小范围修复。格式解析、备用调度和代理网络执行交由原生承担，避免继续扩充待删除的 Swift 下载器。

**验证**　覆盖 T11～T15。通过真实的隔离 `SubscriptionFiles` 存储路径分别验证本地与在线来源。让新内容和备用内容命中不同结果，结合请求计数区分下载成功、下载失败及根本没有发出请求。

### 5B 将外部规则集交给 Mihomo

主要入口为 [MihomoProviders.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProviders.swift#L16)、[MihomoCompiler.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoCompiler.swift)、[check.go](../../WaylineCore/check.go) 与 [run.go](../../WaylineCore/run.go#L554)。对照原生的[规则集解析入口](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/rules/provider/parse.go#L28-L69)和[初始化与更新](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/rules/provider/provider.go#L125-L151)。

**调整**　编译器保留原生支持且所需的 `type`、`behavior`、`format`、`url`、`path`、`proxy`、`header`、`interval`、`size-limit`、`payload`，处理来源身份、名称和引用映射。

| 类型 | 执行方式 |
| --- | --- |
| inline | 继续按内联资源处理 |
| file | Wayline 提供合法的来源文件范围，Mihomo 解析内容 |
| http | Wayline 编译声明和引用，Mihomo 下载、解析和更新 |

分别验证 MRS 的 domain、ipcidr 组合。加密包、bundle 和特殊组合只在确认锁定版本及集成路径实际支持后纳入，不默认扩展产品功能。

**删除**　原生接入并回归通过后，移除 Swift 专用规则集下载、内存缓存、更新有效期、外部规则集强制内联、重复的 YAML 与文本解析及规则拼装。清理 `SubscriptionHTTP` 中仅为规则集下载服务的参数和分支。

**保留**　顶层订阅文件自身的下载、更新和存储，以及本地资源归属、配置版本和来源定位。

### 5C 初始化、错误、更新与恢复

[原生 ApplyConfig](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/hub/executor/executor.go#L112-L120) 会加载 Rule Provider，[loadProvider](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/hub/executor/executor.go#L319-L339) 对初始化错误主要记录日志。Wayline 在部分场景会延后 Proxy Provider 初始化。迁移时要核对以下行为。

| 问题 | 调整要求 |
| --- | --- |
| 规则集依赖尚未初始化的代理 | 核对真实启动顺序及原生可用路径，验证指定下载出口 |
| 初始化失败仅有日志 | 取得可确认的加载状态，准确展示失败 |
| 声明了备用内容 | 区分实际采用的新内容、缓存及原生备用结果 |
| 运行期间更新 | 使用原生更新机制，通过实际分流确认新内容生效 |
| 离线检查 | 不访问外部资源，不启动运行任务 |
| 行数核验 | 区分内联确定内容与运行时加载的外部内容 |
| 经典规则依赖 | 正确处理进程识别、地理数据库及错误定位 |
| 配置摘要 | 区分外部资源声明和运行期间内容变化 |
| 关闭与替换 | 核对 [closeProviders](../../WaylineCore/run.go#L126) 的关闭责任，确认旧更新任务和文件资源结束 |
| 状态展示 | 在[运行输入与错误处理](../../Wayline/App/LocalProxy.swift#L583)中保留可确认的失败原因和内容状态 |

优先通过原生公开接口和现有运行状态处理。无法确认时不显示为已取得最新内容，不另建下载、重试或模拟执行机制。

### 验收

覆盖 T11～T16，组合以下场景，通过配置测试、运行回环和竞态检测验收。

- YAML 的 `rules` 与 `payload`、text、domain、ipcidr、classical 和原生支持的 MRS 类型。
- HTTP 正常、超时、重定向、指定代理、缓存命中、首次启动无缓存、已有缓存时断网和备用内容生效。
- 运行中更新、更新内容损坏与后续恢复。用两份内容不同的合成规则集确认同一目标更新前后实际命中预期出口。
- `RULE-SET`、嵌套子规则、逻辑规则与跨来源名称映射。
- 启动、再次应用、退出、重启和离线检查无网络行为。

**完成条件**　本地配置和跨域规则集正常工作，原生接管下载、解析与运行时更新。能区分正常内容、备用内容和真实失败。同一资源没有新旧两套下载或更新流程同时运行。

## 阶段 6 配置编译与策略组

### 6.1 精简规则解析和校验

核对 [RuleParser.swift](../../Packages/WaylineKit/Sources/WaylineDomain/RuleParser.swift)、[MihomoRules.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoRules.swift) 和 [check.go](../../WaylineCore/check.go)。

**删除**　移除不参与编辑、引用改写或错误定位的重复语法判断，避免因 Swift 无法完整理解原生语法而拒绝配置。删除已证实无法增加有效诊断信息的重复检查。

**调整**　逐项核对进程识别关闭时的进程规则、个人规则与普通订阅规则的区别、本地导入配置被整体视为自定义来源的影响、最终出口额外生成的 UDP 规则，以及 `SUB-RULE`、逻辑规则和 `rematch` 语义。比较原生规则与 Wayline 生成规则的定位关系。改变分流行为前，用明确产品契约和真实请求对照确认。

**保留**　来源名称映射、用户规则和跨订阅引用、主规则与子规则依赖、缺失资源与地理数据库错误、个人规则明确选择的出口语义及错误定位。

### 6.2 精简纯内联集合和策略组展开

核对 [MihomoProviders.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProviders.swift)、[MihomoProxies.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProxies.swift) 和 [provider_groups.go](../../WaylineCore/provider_groups.go)。

**调整与删除**　逐项对照正则和分段筛选、`exclude-filter`、`exclude-type`、名称覆写、默认选择、重复成员、成员顺序、隐藏成员与健康检查目标，以及静态节点和动态集合混用的行为。原生等价覆盖后删除相应 Swift 模拟逻辑和 Go 重复核验。

**保留**　必要的健康检查隔离、不同组的独立状态、同名成员归属、用户手选身份以及有明确用途的顺序和重复权重。[集合对照记录](../research/mihomo-round-two.md)显示，同一集合被不同期望状态码的组共享时可能改变判活结果。合并实例前复验同一 URL 分别期望 204 和 403 的场景。

### 6.3 精简重复预检和编译比较

| 机制 | 判断依据 |
| --- | --- |
| Swift 预解析与 Go 完整解析 | 前者是否承担必要的名称改写和用户定位 |
| 策略组成员及数量复核 | 能否发现原生接受但导致用户选择错误的情况 |
| 手选切换前完整配置比较 | 能否以更小成本证明仅选择发生变化 |
| 配置大小上限 | 是否存在真实配置误拦 |
| 运行候选摘要及版本 | 是否直接保证结果应用一致性 |

无法证明删除后行为一致时，记录具体差异，保留有依据的实现，不额外增加复杂的缓存或比较机制。

### 验收

执行完整配置和运行测试，核对成员数量与顺序、实际健康检查任务数、实际出口、错误定位、失败恢复与资源释放。保留[已有测量](../research/mihomo-baseline.md#批次-16-预检与候选比较)，性能验收统一放在[阶段 8](#81-自动化验证)。

**完成条件**　移除原生已等价覆盖的解析与策略组执行逻辑，保留部分均能对应具体需求和原生行为差异。

## 阶段 7 DNS、网络执行与内核补丁

按独立功能对照，避免同时改变多个网络执行模块。每项记录替代能力、实际差异和移除条件。

### 7.1 DNS

核对 [dns_policy.go](../../WaylineCore/dns_policy.go)、[dns_upstream.go](../../WaylineCore/dns_upstream.go)、[dns_link.go](../../WaylineCore/dns_link.go) 和 [DNS.swift](../../Packages/WaylineKit/Sources/WaylineDomain/DNS.swift)。

**评估删除**　与原生重复的上游解析、请求合并、缓存、重试及备用查询，以及没有用户需求支撑的 DNS 参数限制。只删除已有实际等价证据的部分。

**保留**　用户独立 DNS、macOS DNS 接管与恢复、用途和出口策略、用户 DNS 高于订阅节点 DNS 的优先级、来源级节点入口 DNS、配置代次、任务取消和过期结果丢弃。

**验证**　以相同输入比较原生 Resolver 与现有实现。覆盖冷暖缓存、A 与 AAAA、双栈、不同上游协议、主查询与备用查询、实际发包次数、取消后的最后一次发包及任务退出、配置切换后的缓存和出口归属。复验 T19、同域名不同来源及 Shadowsocks UDP 入口解析。

### 7.2 网络执行与 TUN

核对 [run.go](../../WaylineCore/run.go)、[tun_session_darwin.go](../../WaylineCore/tun_session_darwin.go) 和 [tun_network_darwin.go](../../WaylineCore/tun_network_darwin.go)。

| 对象 | 调整及验证方向 |
| --- | --- |
| 历史实验 TUN 路径 | 核对构建和测试入口，确认已无需求后删除 |
| 日常 TUN 路由与选卡 | 继续由原生管理 |
| 物理出口资格判断 | 验证 VPN、特殊出口和仅 IPv6 环境的真实影响 |
| MTU 1500 | 作为当前产品参数保留，单独评估 |
| 显式网卡绑定 | 核对实际设备归属与原生行为 |
| UDP 会话键改写 | 区分配置切换和手选代次需求与额外改变原生会话执行的逻辑 |
| 认证时的 UDP 行为 | 独立核对既有产品契约，普通精简不改变认证语义 |
| 端口预检 | 减少与真实绑定结果重复的判断 |
| Helper、租约与恢复 | 保留身份、资源归属、授权和恢复责任 |

隔离验证可独立完成。真实 TUN 接管、VPN 切换、系统代理与 DNS 恢复的实机验证需有对应授权。未覆盖环境单独列出。

### 7.3 九份 Mihomo 补丁

以下 P1～P9 为阶段 0 的补丁编号，与阶段优先级分开。阶段 3 另有三处[集合成员与分享链接指纹适配](../mihomo-native-integration.md#外部集合成员解析)，阶段 4 增加[来源存储绑定](../mihomo-native-integration.md#外部资源边界)，移除条件单列。核对[补丁清单及输入摘要](../../WaylineCore/source.py#L15)和[升级对照与移除条件](../mihomo-native-integration.md#升级对照与移除条件)。

| 编号与补丁 | 本轮处置 | 移除条件与回归 |
| --- | --- | --- |
| P1 [TCP 拨号超时](../../WaylineCore/mihomo-tcp-timeout.patch) | 保留 10 秒预算 | 产品采用原生预算或原生配置能等价表达，核对多跳与重试共享时限 |
| P2 [健康检查队列](../../WaylineCore/mihomo-health-queue.patch) | 归入上游维护范围，单独记录回退结果 | 对应上游实现通过冷启动竞态对照 |
| P3 [健康检查成员快照](../../WaylineCore/mihomo-health-snapshot.patch) | 归入上游维护范围，单独记录回退结果 | 动态集合更新与并发健康检查对照通过 |
| P4 [节点 DNS](../../WaylineCore/mihomo-node-dns.patch) | 保留最小来源注入 | 原生能够按来源表达等价解析并保持拨号代理优先级 |
| P5 [UDP Resolver](../../WaylineCore/mihomo-udp-resolver.patch) | 与 P4 一起验证 | 原生 UDP 入口解析具备等价能力 |
| P6 [Shadowsocks DNS](../../WaylineCore/mihomo-ss-dns.patch) | 与 P4、P5 一起验证 | Shadowsocks UDP 实际入口解析结果一致 |
| P7 [Selector](../../WaylineCore/mihomo-selector.patch) | 分开评审内部并发、显式手选身份和比较请求隔离 | 原生稳定选择身份且比较请求不唤醒惰性健康检查 |
| P8 [服务选线](../../WaylineCore/mihomo-service.patch) | 保留最小请求上下文与私有出口传递 | 原生具备等价的临时路径、取消重试与解除延迟握手阻塞能力 |
| P9 [短连接统计](../../WaylineCore/mihomo-traffic.patch) | 保留连接关闭观察 | 原生能提供完整关闭记录和归属，重复关闭不重复计数 |

在 v1.19.36 上分别恢复 P2、P3 对应原始文件的对照已出现竞态。复验 [TestDNSColdHealth](../../WaylineCore/dns_startup_test.go) 和 [TestProviderHealthDuringRefresh](../../WaylineCore/provider_test.go#L339) 时分别替换对应文件，不能把直接撤销记为等价清理。上游自身问题不在 Wayline 增设补丁、限制或其他补偿逻辑。

调整任一补丁时同步核对应用顺序、输入摘要、编译期版本标记、WaylineCore 调用点、原生对照测试、构建脚本和工程文档。P1 与 P8 均修改 `tunnel/tunnel.go`，变更前一份后要核对后一份的输入。

**完成条件**　分别记录已等价替代、具有独立产品需求和仍缺实测依据的部分。用 T17～T20 验证健康隔离、手选身份、节点 DNS、选线取消和短连接统计。

## 阶段 8 整体验收与清理

### 8.1 自动化验证

按[分级验证](../../AGENTS.md#分级验证)合并检查，确认命中预期用例，记录实测、复用、失败与未覆盖项。按[分阶段复验入口](../research/mihomo-baseline.md#分阶段复验入口)对已实施项启用严格检查，逐项核对剩余差异。以下命令为实施后的验收入口。

```bash
./Scripts/test.sh
./Scripts/test-configuration.sh
./Scripts/test-runtime.sh
./Scripts/test-runtime.sh --stress
./Scripts/test-runtime.sh --race
./Scripts/build.sh
```

[配置测试脚本](../../Scripts/test-configuration.sh)已调用完整 Swift 包测试。相同代码、依赖、配置和环境下可复用覆盖目标版本的结果。涉及流量统计时补跑 `./Scripts/test-analysis.sh`。直接影响双架构构建产物或另有明确要求时运行 `./Scripts/build.sh --universal`。有完整 Xcode 时验证相关共享 Scheme。

阶段 8 统一执行性能验收。在低负载下使用相同环境、同批合成配置和各版本配套的 Core，串行比较改造前与最终集成版本。必要时用阶段 5 完成时的版本定位退化。

```bash
./Scripts/test-runtime.sh --benchmark-providers
./Scripts/test-runtime.sh --benchmark
```

覆盖 500 节点大组和 Pick，区分编译、离线预检、手选前比较、启动与切换耗时，记录 CPU、内存和文件描述符。结合成员顺序、健康请求次数、实际出口及错误定位核对行为是否一致。

### 8.2 用户路径验收

| 操作 | 验收重点 |
| --- | --- |
| 新增在线订阅 | 正常取得、解析和使用 |
| 导入本地 YAML | 包含外部代理集合和规则集时正常应用 |
| 使用本机订阅管理服务 | 不同回环端口、IPv4 和 IPv6 均按配置工作 |
| 更新订阅 | 无关变化不会导致代理整体不可用 |
| 切换订阅 | 个人资源和当前选择保持一致 |
| 切换规则、全局和直连模式 | 实际请求出口符合当前模式及已启用的个人规则 |
| 策略组成员更新 | 保持手选身份，区分失效和可用成员 |
| 自动组健康检查 | 调度次数和成员判活正确 |
| 手动节点测速 | 不改变自动组健康状态 |
| 服务检测及选线 | 候选隔离、取消和采用结果正常 |
| 规则集在线更新 | 内容改变后验证实际规则命中 |
| 网络暂时不可用 | 展示真实加载状态与有效缓存 |
| 退出与重启 | 已保存选择和配置正常恢复 |
| DNS 与短连接统计 | 保持来源隔离、查询策略和统计口径 |

错误提示、失效状态或交互发生变化时，按[原生界面验收](../../.agents/skills/wayline-ui/SKILL.md#在实际界面验收)使用隔离数据，覆盖受影响的中英文、深浅外观及操作路径。

### 8.3 清理与文档同步

检查失去引用的 URL 分类函数、来源授权字段、旧规则集下载器和缓存、重复 YAML 解析及中间模型、测试专用业务放行、旧错误码和中英文本地化条目。清理失效补丁标记、过时样例和断言。

按实际交付范围更新[整体架构](../architecture.md)、[内核集成](../mihomo-native-integration.md)、[本地运行](../local-runtime.md)、[配置与代理](../configuration-and-proxies.md)和 [DNS 管理](../dns.md)。当前行为由各专题维护，避免在计划中重复记录实现现状。

## 建议的实施批次

以下为便于开发、评审和回归定位的变更边界。相互依赖且无法独立运行的修改合并验证，无须固定拆成 20 次提交。

| 批次 | 阶段 | 内容 | 依赖或验收方式 |
| --- | --- | --- | --- |
| 01 | 0 | 建立原生对照和关键回归样例 | [已完成](../research/mihomo-baseline.md) |
| 02 | 1 | 删除健康检查地址分类 | [已完成](../research/mihomo-baseline.md#阶段-1-复验与交接) |
| 03 | 1 | 精简节点字段与协议预检 | [已完成](../research/mihomo-baseline.md#阶段-1-复验与交接) |
| 04 | 2 | 缩小静态配置的失效手选阻断范围 | [已完成](../research/mihomo-baseline.md#阶段-2-复验与交接) |
| 05 | 2 | 统一动态集合启动、切换和核验范围 | [已完成](../research/mihomo-baseline.md#阶段-2-复验与交接) |
| 06 | 3 | 恢复原生集合格式及筛选顺序 | [已完成](../research/mihomo-baseline.md#阶段-3-复验与交接) |
| 07 | 3 | 收敛 DNS、指纹及成员附加处理 | [已完成](../research/mihomo-baseline.md#阶段-3-复验与交接) |
| 08 | 4 | 删除来源地址分类和附加字段 | [已完成](../research/mihomo-baseline.md#阶段-4-复验与交接) |
| 09 | 4 | 恢复原生 HTTP Vehicle 和下载出口 | [已完成](../research/mihomo-baseline.md#阶段-4-复验与交接) |
| 10 | 4 | 收敛缓存、刷新和更新适配 | [已完成](../research/mihomo-baseline.md#阶段-4-复验与交接) |
| 11 | 5 | 消除本地、跨域、DIRECT 规则集误拦 | [已完成](../research/mihomo-baseline.md#阶段-5a-与-5b-复验及交接) |
| 12 | 5 | 外部 Rule Provider 原生接入 | [已完成](../research/mihomo-baseline.md#阶段-5a-与-5b-复验及交接) |
| 13 | 5 | 规则集生命周期、状态与失败恢复 | [已完成](../research/mihomo-baseline.md#阶段-5c-复验与交接) |
| 14 | 6 | 精简规则语法及重复审核 | [已完成](../research/mihomo-baseline.md#批次-14-规则解析与校验) |
| 15 | 6 | 收敛内联集合和策略组展开 | [已完成](../research/mihomo-baseline.md#批次-15-纯内联集合与策略组) |
| 16 | 6 | 预检、摘要及性能调整 | [已完成](../research/mihomo-baseline.md#批次-16-预检与候选比较)，[阶段 8 性能对照](../research/mihomo-baseline.md#两版性能和资源) |
| 17 | 7 | DNS 原生能力对照与等价精简 | [已完成](../research/mihomo-baseline.md#批次-17-dns-原生能力对照) |
| 18 | 7 | TUN、UDP 和网络执行职责审查 | [已完成](../research/mihomo-baseline.md#批次-18-网络执行与-tun) |
| 19 | 7 | 原九份内核补丁及后增六份适配逐项处置 | [已完成](../research/mihomo-baseline.md#批次-19-mihomo-补丁逐项处置) |
| 20 | 8 | 整体回归、应用验收和文档清理 | [已完成阶段验收](../research/mihomo-baseline.md#批次-20-整体验收与清理) |

## 本轮不纳入的内容

- 升级 Mihomo、新增订阅管理功能、实现尚在讨论的节点整理与跨订阅组合，或自动共享不同订阅的 DNS 策略。
- 全面重写 DNS 服务或 TUN 管理，改变本地代理认证语义、TCP 10 秒预算、现有系统权限或恢复机制。
- 在没有明确需求时扩大协议和资源格式范围，按代码量或补丁数量设定强制删除目标。
- 因 Mihomo 自身问题新增本地补丁、限制或替代机制。

## 最终验收标准

1. **配置兼容性**　Mihomo 支持且不涉及 Wayline 自身资源或明确产品约束的配置，不再被额外拒绝。
2. **故障影响范围**　局部资源失败只影响实际依赖它的操作，用户无需先修复无关资源才能启动代理。
3. **用户意图一致性**　明确指定的节点、策略组、下载代理、分流规则与 DNS 策略得到执行，不发生未声明的替换、回退或出口变化。
4. **内核集成边界**　网络执行沿用 Mihomo 原生实现。保留的自研补充有明确需求、实际行为证据和可说明的移除条件。
5. **长期维护成本**　减少重复解析器、预检、状态、缓存、请求流程和协议特殊判断。后续升级时能定位仍有用途和可移除的适配。
