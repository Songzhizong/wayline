# Wayline 项目上下文

Wayline 是面向个人使用的 macOS 原生代理与分流客户端，支持 macOS 15+、Apple Silicon 和 Intel。日常沿用订阅或本地配置的默认分流，特殊流量通过分流规则指定路径。开发时接着读[工程结构](project-structure.md)，专题入口见[文档导航](README.md)。

## 核心约定

- **最终用户体验、低实现与维护成本、低错误率是首要决策依据。** 优先让常用操作简单可靠、失败后容易恢复。方案效果相当时，选择自研逻辑更少、升级更容易的实现。具体取舍见[工程约定](../AGENTS.md#工程约定)。
- **Wayline 是 Mihomo 的控制面。** 应用表达用户意图、编译配置、管理内核和系统接入、调度检测并展示结果。分流、解析、选址、建连、代理握手、重试和测速优先交给内核。额外适配须有明确需求和行为证据，诊断只观察实际执行过程。见[内核集成边界](architecture.md#内核集成边界)。
- **一条特殊分流需求只需配置一次。** 先判断流量是否进入 Wayline。进入后，应用、目标地址和目标端口是可以组合的同级条件。按顺序检查分流规则，其余流量走规则、全局或直连模式。三种模式都保留分流规则。见[两层分流](architecture.md#两层分流)。
- **尊重已有网络环境。** 未接管的连接保留系统路径。系统代理可配合 Proxifier 处理不遵循系统设置的应用。连接诊断区分预期选择与实际出口，缺少证据时标为未知。见[典型场景](configuration-and-proxies.md#典型使用场景)。

## 已实现

[AppEnvironment](../Wayline/App/AppEnvironment.swift) 在正常运行时向 RuntimeSession 注入 MihomoBridge，优先由已授权且兼容的 Helper 托管一个 WaylineCore。无适用服务时可按普通用户身份启动本地代理。两者均使用 [go.mod](../WaylineCore/go.mod) 固定的 Mihomo。MockEngine 和 MockBridge 供隔离预览或测试使用。`-RuntimePreview` 使用内存数据和真实内核。

| 能力 | 当前范围 |
| --- | --- |
| [配置与个人资源](configuration-and-proxies.md) | [订阅](requirements/subscriptions.md)统一管理在线来源和本地文件，最多一份当前配置。本地导入逐份预览，删除前核对直接引用。浏览与启用分离，五类资源的只读详情支持关联跳转，原始引用与个人引用分开展示。旧配置和覆写单独管理。当前节点健康度与上次完整检测分开展示。在线订阅可单独设置用量与到期提醒。更新记录保留脱敏资源差异与更新时的个人影响，当前状态按最新引用复核。在线换址和本地替换先预览再确认。每份来源保留一个可恢复版本，换址成功后清除旧地址的恢复点。订阅覆写按原始资源键的 UTF-8 字节移除。支持覆写、跨来源成员、个人服务器、双跳链、个人组与有序分流规则。[SSH 代理](configuration-and-proxies.md#通过-ssh-访问服务)复用个人服务器、固定双跳链和 TCP 分流，每跳可用密码或私钥。独立规则和单层规则组共用优先级，组内共用出口。[分流规则 v3](requirements/routing-rules.md)独立存储和修订，旧内联库及 v1、v2 规则单向迁移。[服务库](requirements/service-library.md)内置 32 个服务，首次初始化预置四组，默认关闭，启用后跟随其他流量。服务数据独立修订并随备份按引用打包。[服务库首包](research/service-library-validation.md)已独立发布，定时发布已开启。支持该功能的客户端默认每 7 天检查一次，验签和预检通过后切换。失效的指定出口不能静默改成直连。集合改名或筛选的[单词语义](mihomo-native-integration.md)无法确认时，安装前拒绝候选。 |
| [本地代理](local-runtime.md) | HTTP、SOCKS5、Mixed 默认仅监听 IPv4 回环，可开启[局域网共享](settings-center.md#局域网代理地址)。启用局域网认证时仅其他设备限用 TCP，回环免认证并保留 UDP。兼容配置可重载，涉及自动组、集合、子规则等变化时按兼容性检查受控重启。 |
| [系统代理](system-proxy.md) | 管理员授权的独立 Helper 负责系统变更与恢复。本地代理可独立运行，停止接管默认保留本地服务。冷启动默认[恢复上次正常退出时的状态](settings-center.md#代理启动策略)，首次启动保持停止。服务已就绪和网络已接管分别判断。 |
| [基础 TUN](tun-plan.md) | 第一、二阶段暂视为开发完成，待用户实际使用后验收。对外仍为试用。Debug 和 Release 的手动开关已接入[服务托管与原生 Listener](architecture.md#tun-接管方向)。本地代理、系统代理、TUN 和会话 DNS 共用一个主内核，系统代理和 TUN 独立开关。默认通过 Mihomo 原生接管 IPv4 和 IPv6，会话 DNS 仍需物理 IPv4 出口。[双栈托管内核实测](research/tun-validation.md#双栈托管内核实测)已通过两轮真实 utun 收发与恢复。[正式版单机验证](research/tun-validation.md)覆盖接管切换、显式 TCP 连续性、UDP 往返和 53 端口劫持。Proxifier 共存时曾拒绝 TCP DNS，退出后该项通过。针对[系统解析绕过 TUN](research/tun-validation.md#系统解析绕过-tun)导致的 HTTPS 失败，已启用原生系统 DNS 登记，[隔离域名的系统查询](research/tun-validation.md#精简检查后与-proxifier-共存复验)通过，[首版验收](tun-plan.md#首版验收)仍需复验公网 DNS、实际出口、配置切换、恢复和升级。[第二阶段](tun-plan.md#第二阶段--达到主流-clash-客户端的日常体验)的长期稳定性和客户端对照待验证。 |
| [DNS 管理](dns.md) | 首次默认关闭，可从 DNS 页或菜单栏独立启停。开启后在重启和重连时按本机记录的范围恢复。开启 TUN 时自动暂停此前的独立保护，主动关闭 TUN 后按原范围恢复，真实切换空档待实测。可仅供 Wayline 使用，或通过匹配的系统服务保护整个系统。两种模式共用设置、分域、Hosts、测速、诊断和[会话统计与清理](dns.md#当前会话统计与清理)。TUN 运行时支持 DNS 配置热更新，记录开关立即保存，查询内容仅存于内存。独立 DNS 尚未接纳新出口版本时，内核拒绝依赖该结果的规则请求，跟随智能策略的直连域名也不能沿用离线默认解析，握手后发送查询前再次核验。 |
| [监测与诊断](configuration-and-proxies.md#连接诊断) | 概览、代理页和菜单栏共享选择。运行时提供连接快照、流量、日志、[服务可用性](local-runtime.md#服务可用性)、[节点测速](local-runtime.md#节点延迟测速)和[服务选线](local-runtime.md#服务选线)。选线可比较跨订阅固定出口，采用前不更改分流或手选成员。最近结束的连接仅保留在内存中，网络统计单独控制。 |
| [规则命中统计](configuration-and-proxies.md#规则命中统计) | 分流规则页按需读取当前内核规则表的匹配次数与最近时间，支持成员汇总和命中状态筛选。待[版本集成验收](requirements/routing-hits.md#验收场景)。 |
| [分流验证](configuration-and-proxies.md#分流验证) | 在规则页或连接页发起验证，核对原应用新连接命中的规则与实际出口。证据不足时保留未知状态。首版待[版本集成验收](requirements/routing-verification.md#版本集成验收)。 |
| [设置与数据](settings-center.md) | 界面语言默认跟随系统，可在通用设置选择简体中文或英文，重启应用生效。窗口状态、设置草稿和运行状态分别管理。[数据备份](settings-center.md)默认全选，支持 ZIP、可选密码、换机恢复及合并或覆盖。旧版设置 JSON 通过「从备份恢复」读取。开发版与正式版隔离数据，敏感业务文件明文保存并限制为当前用户读写。仅授权的一次性迁移可读取旧钥匙串条目。见[存储约定](development.md#业务数据与迁移)。 |
| [分发与更新](distribution.md) | 开发版默认构建本机架构，正式版按架构分发 DMG。维护者可[本地签名打包和覆盖安装](distribution.md#本地自用-dmg)，以当前提交可达的最高正式版标签为更新基准。支持手动和每日自动检查，点击更新后复查并下载。使用自签名，未经 Apple 公证。[托管发布](distribution.md#运行发布)支持推送版本标签触发和手动重试。0.1.6 已通过云端构建，优先载入版本说明的草稿流程待云端验证。原创内容采用 [GPL-3.0-only](../LICENSE)。 |

## 仍在讨论或待验证

- [TUN 第三阶段](tun-plan.md#第三阶段候选需求)暂缓开发。精细接管范围、高级解析与协议栈、第三方隧道共存仅保留为候选需求，根据实际使用情况逐项决定是否实现。自定义路由尚未开放，路由排除与入站后直连的区别见[接管范围与 DNS](settings-center.md#接管范围与-dns)。
- [旧外部 FD 方案](tun-plan.md#外部-fd-方案验证记录)的实验入口仅在 Debug 构建中开放。签名开发版已通过[单目标运行时验证](research/README.md#tun-应用运行时单目标验证)和[双目标事务验证](research/README.md#tun-双目标实机验证)。IPv4 默认接管已接入[现有方案短时验收入口](research/README.md#tun-现有方案运行时验证)，尚未在本机写入半区路由。
- 子规则 `sub-rules` 的独立管理范围见[需求 42](requirements/README.md#智能分流)。双跳链已验证本机回环转发，跨配置的真实远端路径仍需单独核对。
- [正式候选隔离验收](research/runtime-validation.md#build-17-冷启动竞态与正式候选)覆盖冷启动和双架构安装包。首次升级到支持独立更新内核的 Helper 需重新授权。仅内核变化时本地安装和在线升级可复用服务，真实授权环境中的跨版本升级、跨机安装与网络恢复待验。
- [Mihomo 三轮隔离验收](research/mihomo-round-three.md)覆盖测速、DNS、集合与规则。自动组拨号仍可能影响选路。该轮未验证真实系统接管和 VPN 切换。
- [系统代理实机记录](research/system-proxy-validation.md)区分旧版网络恢复、开发版热切换与 Build 11 服务生命周期。跨签名移除、跨机升级、异常恢复和长期稳定性不能从单机结果推断。
- [网络实验](research/macos-network.md)覆盖单机路由观察。[DNS 实测](research/dns-validation.md)验证了特定网络的系统解析与停用恢复。VPN 分域、真实出口和 TUN 共存仍需按环境核实。线上发布与真实接管中的跨版本更新尚未完整验证。

## 设计与协作偏好

使用中文交流，结合场景解释代理概念。原生界面遵循[界面规范](wayline-ui.md)和[组件约定](wayline-components.md)。复杂页面可先讨论高保真设计稿，再在原生应用中验证。[已采纳设计稿](README.md#设计稿索引)与实现状态分开维护。开发、评审和交付按 [AGENTS.md](../AGENTS.md) 选择适用规则。专题维护见[文档分工](README.md#维护分工)。
