# Wayline 技术选型与整体架构

macOS 15+，x86_64 与 arm64，单用户，自用，本地运行。**内核选型已确定，[系统代理](system-proxy.md)已在本机验证 HTTP/HTTPS 接管和正常恢复，TUN 未实现。**

当前实现见[项目上下文](project-context.md)和[工程结构](project-structure.md)。[本机回环代理](local-runtime.md)和系统代理共用同一套[内核集成逻辑](mihomo-native-integration.md)。验证范围见[研究与实机记录](research/README.md)。

## 1. 产品边界

Wayline 将 Clash 的订阅、策略组和默认分流与 Proxifier 的精细分流结合起来。用户导入可用配置后即可选节点、开启代理，日常从菜单栏操作。只有需要特殊访问路径时才添加个人代理和规则，无需先理解 YAML 或多来源组合。

- **默认分流与例外。** [两层分流](#两层分流)适用于进入 Wayline 的流量。先匹配个人规则，未命中时进入默认分流。应用、目标地址（域名、IP 或网段）和目标端口同级，任一条件均可单独使用。
- **自动组合规则。** 生成运行配置时统一排列已启用且适用的个人规则与当前配置规则，保留各自的匹配条件和内部顺序。无需另建放行名单，不改写订阅原文，不为个人代理规则自动添加 DIRECT、系统代理绕过或 TUN 路由排除。已有绕过可能使规则无法命中时，应指出冲突及其来源，保留用户明确设置的外部网络路径。
- **指定访问路径。** 个人规则可指向独立 SOCKS5 或 HTTP 代理、指定订阅节点、策略组或带前置中转的代理链，也可选择直连或拒绝。明确指定的出口失效时，应提示原因，避免静默改走默认订阅出口或直连。用户明确设置的故障转移按其策略执行。
- **常驻与共存。** 尊重用户主动启动的 OpenVPN、其他 VPN 和本地代理。区分接管前的绕过与接管后的 DIRECT。只修改和恢复 Wayline 仍持有的网络设置，遇到路由、代理或 DNS 冲突时说明影响，避免反复抢占。具体共存范围需实机验证。
- **验证结果。** 从真实连接核对目标、可识别的进程、命中规则和实际出口。未接管或缺少证据时明确说明，不能用规则预览代替运行结果。

以上为产品目标，当前能力见[项目上下文](project-context.md)。关闭窗口持续工作，明确退出时停止接管。

同时最多使用一份默认配置，可引用多个来源的资源。无需订阅即可使用个人代理和个人规则。只做客户端，不维护远端服务。暂缓自动合并多份完整订阅中的全局设置、任意脚本、完整 Proxifier 配置导入。

### TUN 与 Proxifier 的分工

开启 TUN 时，目标是让 Wayline 统一处理应用、地址和端口分流。按[真实使用场景](configuration-and-proxies.md#典型使用场景)核对结果，遇到问题再针对性修复。若应用识别、协议支持或 VPN 共存等问题仍无法可靠解决，用户可关闭 TUN，切回系统代理并配合 Proxifier。完全替代 Proxifier 不作为验收前提。此选择不改变默认接管方式，也不允许在指定出口失效时自动改走其他路径。

组合使用时，Wayline 继续处理进入它的网站规则和默认分流。Proxifier 只需为不遵循系统代理的应用配置规则。应用直接连接且未经过 Wayline 时，Wayline 无需另配放行名单。若 Proxifier 将连接转交 Wayline 本地端口，该连接仍参与两层分流，不能假定内核能识别原始应用。按实际连接判断接管范围，同一应用的不同协议可能走不同路径。

## 2. 技术与工程

| 领域 | 决策 | 理由及成本 |
| --- | --- | --- |
| 平台 | macOS 15.0+，Swift 6，Xcode，SwiftPM | 命令行开发版默认使用本机架构，可选 Universal 2，发布版分 x86_64 与 arm64。较新 API 需提供 macOS 15 可用的实现 |
| 界面 | SwiftUI，AppKit 补足菜单栏、窗口行为和高频表格 | 共用一个状态源。先用原生 Table，测出瓶颈再换 NSTableView |
| 业务 | MainActor 管理视图状态，actor 串行协调会话，AsyncStream 传快照 | 异步等待期间仍可重入，所有操作携带会话代号并过滤过期结果 |
| 数据面 | 独立进程 `WaylineCore` 引用固定版本的官方 mihomo Go Module | 随应用打包，校验摘要和签名。增强按需启用，官方二进制仅用于回归对照 |
| 系统集成 | 管理员授权安装系统 LaunchDaemon，NSXPCConnection 提供窄接口 | 需要签名、系统批准和安装升级测试 |
| 数据 | Codable 版本化 JSON，Yams 解析与生成 YAML，本地文件保存凭据，Logger 记录脱敏事件 | 本地业务文件明文保存，权限 0600，导出备份使用密码加密。连接历史默认不落盘 |
| 通信 | URLSession 拉取订阅，普通用户 Bridge 通过 Unix 域套接字控制内核，特权请求单独走 XPC | 先用有界轮询，按需增加流式接口，避免自行解析 HTTP |

主应用、Swift Package 与 Go 内核的依赖见[工程结构](project-structure.md#模块依赖)。应用与内核运行在普通用户权限下。系统服务独立安装，不能从开发目录以 root 执行用户可写的程序。签名和包内组件校验见[分发说明](distribution.md)。

### 内核集成边界

**已实现离线校验和普通用户回环代理转发。** 正式应用只使用独立 Go 可执行文件 `WaylineCore`。即使所有增强均关闭，也由它运行固定版本的 mihomo Go Module。

Wayline 使用[本地代码签名](development.md#本地代码签名)，不依赖付费 Apple Developer Program，不采用 Network Extension。主应用负责用户意图、配置编译和网络环境观察，Helper 按需执行特权操作并负责恢复。界面中的「系统代理」是接管总开关，「TUN 模式」是可保留的增强偏好。仅在模拟预览中，双勾选表示使用 TUN 接管，底层仍只启用一种接管方式，本地监听独立。所有进入 Wayline 的业务流量由同一个 mihomo 实例执行[两层分流](#两层分流)。

**Swift 内核边界。** AppEnvironment 将 MihomoBridge 注入 RuntimeSession。应用通过 [RuntimeService](../Packages/WaylineKit/Sources/WaylineRuntimeAPI/RuntimeService.swift) 提交 RuntimeConfiguration，沿用版本绑定的组合结果和原始来源文档。订阅编辑保留 Clash/Mihomo 格式语义。个人规则在领域层校验条件，由 [内核适配器](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/PersonalRuleCompiler.swift) 统一生成预览和运行表达式。运行时通过 [CoreBridge](../Packages/WaylineKit/Sources/WaylineCoreSPI/CoreBridge.swift) 操作候选和已验证状态，仅具体实现解释编译产物、控制句柄及事件码。RuntimeSession 只在首次观察连接时解析归属，同一会话的后续采样更新流量计数和速率。应用只接收固定运行错误、编译诊断和取消信号。RuntimeSession 串行应用变更，认证变化时先撤销旧监听。只有确认旧状态完整才能报告拒绝，写入结果不明时停止实例，再由会话决定是否恢复上次有效配置。

**上游与增强边界。** 代理协议、分流、策略组与连接统计交给 Mihomo。上游类型与 Go 接口集中在 WaylineCore，不修改上游源码，不依赖未导出的符号或内部数据布局。对需要额外适配的场景，[原生能力集成](mihomo-native-integration.md)说明行为差异、保留理由与回归方法。

- [独立 DNS](dns.md)处理系统分域、上游策略和出口失效，代理拨号交给内核。不能从 Mihomo 支持 Fake-IP 推断 Wayline 已启用 TUN。
- [连接诊断](configuration-and-proxies.md#连接诊断)保留实际进程和内核提供的路径。进程身份、解析来源或实际出口缺少证据时标为未知。
- TUN 描述符交付、VPN 共存与按目标选择出站接口仍需要实机证据。

**重载与升级。** 上游应用配置时可能重建规则、代理、解析器和 TUN。验证已启用的增强在启动、重载、并发连接和版本升级后仍有效，尤其要核对出口保护和实际拨号接口。升级时核对 Go 工具链、模块版本与校验和、依赖替换、构建标签及 CGO 设置，检查适配层使用的接口和行为变化。

**官方二进制仅作回归基准。** 官方二进制不随应用发布，不提供运行时切换或故障回退。独立验证时使用同版本官方二进制，在相同配置、流量和受控出口下对照 WaylineCore。关闭增强时核对上游行为，启用后核对预期差异与实际收包。编译通过或配置校验成功不能代替分流验证。

### 平台与交互约定

应用嵌入与目标架构匹配的已签名 `WaylineCore`，Universal 2 构建覆盖两种架构。检查所有可执行文件、依赖架构与最低系统版本。在 Intel 与 Apple silicon 真机分别验证安装授权、内核启动、休眠恢复和卸载。Rosetta 仅作补充测试。

遵循 [Apple macOS 设计指南](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos/) 和 [通用二进制构建说明](https://developer.apple.com/documentation/apple-silicon/building-a-universal-macos-binary)。侧边栏导航，主区用可搜索、多选的原生列表或表格，检查器按需展开。规则支持拖拽排序以及键盘移动，排序视图不改变实际优先级。菜单栏提供常用操作，复杂编辑留在主窗口。支持撤销、标准快捷键、深浅外观、VoiceOver 和减少动态效果。状态使用文字与图标，避免仅用颜色区分。

## 3. 管理界面与运行时边界

### 配置管理与隔离预览

主窗口和菜单栏共用应用状态。订阅下载使用现有网络，资源编辑与[离线校验](development.md#运行配置离线校验)不依赖运行中的代理。配置通过校验后，出口是否可用仍需单独检测。

[模拟预览](acceptance.md#配置来源模拟场景)使用 MockEngine 和隔离数据，明确显示「未接管网络」。MockBridge 用于隔离测试。调试参数 `-RuntimePreview` 使用真实内核与内存数据，不能按模拟场景判断其网络行为。

### 真实运行与权限边界

当前由应用内的 MihomoBridge 管理普通用户子进程，预览和测试可使用模拟实现。系统代理通过独立受限特权服务管理，普通本地代理继续独立可用。

```text
Wayline.app → Runtime API → WaylineRuntime → Core SPI → MihomoBridge → WaylineCore
     └─ SystemCapture → WaylineSystemProxy → 双向验签 XPC → WaylineHelper（launchd 保活）
```

- **控制与流量。** Bridge 负责启停、重载、选节点和连接操作。用户流量不经过 GUI 或 XPC。Controller 的用户私有套接字不能充当特权控制入口，初始化期间仍有同用户访问风险。
- **系统变更。** 由 Helper 核验客户端身份、会话所有者和请求代次，仅执行必要的网络操作，持有恢复记录。只允许一个接管所有者。拒绝任意命令、路径、环境变量、用户 YAML 和通用 Controller 转发。App 和普通用户内核不得自行宣布系统变更已成功。
- **注册与可用性。** 首次需要特权时由管理员确认安装[独立系统服务](system-proxy.md)，不替换正在运行的应用。区分未安装、待批准、被禁用、版本不兼容及握手失败。允许后仍需验证对端签名、root 身份、安装标识、协议和实际响应。按先内后外顺序签名，更新可能需要重新批准和注册。卸载前先恢复网络再注销。
- **权限边界待验证。** 优先验证 Helper 创建受控 TUN 后向已核验的普通用户内核交付描述符。接口选项、路由管理、描述符副本关闭与崩溃恢复都需实测。未证明该路径可行前，不把整个内核提升为 root。

[Helper 研究记录](research/privileged-helper.md)保留了本机实测、SDK 公证要求与失败修复。实验服务仅验证身份和健康查询。正式服务、事务和紧急恢复见[系统代理与 WaylineHelper](system-proxy.md)。

## 4. 配置和订阅

### 组合模型

订阅和本地配置共享同一列表，最多使用一份默认配置。订阅保留原文与用户修改，本地配置直接拥有资源。个人代理、个人规则跨配置保存。引用关系从实际使用位置计算，本地配置允许给多个地区组设置默认节点来源。详见[配置与代理](configuration-and-proxies.md#从首次导入到多订阅管理)。

当前已实现[内存中的静态组合](configuration-and-proxies.md#有效配置组合)。组合结果按资源身份而非显示名称引用节点，规则位置绑定来源版本、修订号及覆写摘要。读取完整资源时重新核对版本，不把订阅中的监听、控制、DNS 和 TUN 字段传入组合。WaylineBridgeMihomo 已实现稳定运行名称和候选 YAML 生成。

### 配置与运行时的分工

1. 订阅保留原文和覆写，本地配置直接编辑。配置引用失效时提示修复，不能自动改成 DIRECT。详见[配置资源编辑](configuration-and-proxies.md#资源编辑与更新)。
2. 组合器按来源快照收集当前配置、个人规则及依赖。内核适配器生成受管的监听与控制字段，并保留规则位置映射。集合展开和规则校验见[内核适配](mihomo-native-integration.md)。
3. 结构变化经同版内核离线检查后，按[配置兼容性](local-runtime.md#配置兼容性)选择重载或受控重启。手动选组可直接走控制接口。应用读回内核状态，区分期望版本与实际运行版本。
4. 切换失败时核对旧会话、资源、授权与网络条件，再决定是否恢复。外网暂时离线不能作为配置损坏的依据。详见[应用与恢复](local-runtime.md#应用与恢复)。

## 5. 接管方式与规则语义

### 两层分流

**已在仅本地代理的真实内核中执行，TUN 直连偏好仍未启用。** 网络接管先确定流量范围，进入 Wayline 后才有两层分流。图中的三个步骤分别回答是否进入、是否有个人指定的处理方式、其余流量如何处理。

```mermaid
flowchart TD
    request[网络请求] --> capture{① 网络接管范围}
    capture -->|绕过 Wayline| original[保留原有路径，如 OpenVPN、局域网或其他独立服务]
    capture -->|进入 Wayline| personal{② 个人规则，按顺序匹配}
    personal -->|命中| action[指定出口、直连或拒绝]
    personal -->|未命中或已暂停| bypass{③ 是否命中 TUN 直连偏好？}
    bypass -->|是| direct[DIRECT]
    bypass -->|否| fallback{默认代理模式}
    fallback -->|规则| config[当前配置规则及兜底]
    fallback -->|全局| globalExit[全局出口]
    fallback -->|直连| direct
```

**接管范围。** 绕过的流量不参与任何一层匹配，保留原路径可能意味着继续走 VPN。图中的服务仅为示例，不能假定所有内网流量都应绕过。接管后选择 `DIRECT` 仍由内核建立连接。DNS 同时影响两层，应检查企业分域解析、代理服务器解析及引导依赖。共存效果需实测。

自动接管方式为系统代理或 TUN，默认系统代理。电源启停独立，停止接管时默认保留本地代理，可在设置中关闭此行为。TUN 可另开回环端口。系统代理只覆盖遵循代理设置的应用。仅保留本地监听时，主动连接该端口的请求仍经过两层分流。

**第一层 · 个人规则。** 个人规则独立保存，默认跨配置适用。按用户顺序匹配已启用且适用的规则，首条命中决定处理方式。切换配置或更新订阅时复核依赖，不自动绑定其他来源的同名资源。命中后指定出口失效不能按未命中处理。能确定匹配范围时阻止受影响的连接，否则阻止应用新版本并保留上次有效配置。用户主动暂停个人规则时，全部进入 Wayline 的流量交给默认分流。

**第二层 · 默认分流。** 对从 TUN 进入且未命中个人规则的连接，先检查已启用的普通直连偏好（如局域网直连），命中则走 `DIRECT`。即使 TUN 同时开启本地端口，也不把这项偏好套到 HTTP 或 SOCKS5 入站。其余连接按默认代理模式处理。规则模式沿用当前配置合并后的规则顺序与兜底，需要可用的默认规则来源。全局模式使用全局出口，直连模式使用 `DIRECT`，两者均可不选默认配置。

**生成运行配置。** 两层共用一个 mihomo 实例并保持 `mode: rule`。在个人规则和适用的 TUN 直连偏好之后，按模式生成当前配置规则及兜底、`MATCH,<全局出口>` 或 `MATCH,DIRECT`。避免直接切换[内核原生模式](https://github.com/MetaCubeX/mihomo/blob/v1.19.35/tunnel/tunnel.go#L603-L653)跳过个人规则。应用所选模式与内核原始字段分别记录。本地回环测试和 UDP 会话隔离见[本地运行](local-runtime.md)。

### 匹配条件与验证

应用、目标、端口、TCP/UDP 各维度之间为 AND，同维多个候选为 OR，空值为不限。普通个人规则至少限定一个条件，全部流量的处理方式由默认分流管理。出口支持 DIRECT、REJECT、节点、代理链或策略组。示意规则如下，前提是内核实际识别到该路径和域名。

```yaml
rules:
  - 'AND,((PROCESS-PATH,/usr/bin/ssh),(DOMAIN-SUFFIX,example.org),(DST-PORT,22)),Work'
  - 'PROCESS-PATH,/usr/bin/ssh,DIRECT'
  - 'MATCH,Default'
```

系统代理、TUN 和显式本地代理共用一套有序个人规则，不按接管方式复制或停用。按用户选择的[应用匹配范围](configuration-and-proxies.md#应用匹配与生效条件)编译进程名、精确路径或限定在应用包目录内的路径表达式。Bundle ID 辅助定位，不单独证明连接归属。保留旧规则的精确匹配范围。共享进程、系统代发与上游转发可能隐藏原始应用，无法可靠识别时不得推断调用方。

默认使用 `find-process-mode: always`，为新连接查找进程。高并发短连接场景可选 `strict` 按规则需要查找。未知进程继续匹配后续规则，若要求未知流量不得直连，提供显式拒绝兜底并检查更早的直连规则。规则命中和出口链以内核返回为准，无法唯一反查的规则显示候选。切换规则后默认只影响新连接，可主动关闭选定旧连接。mihomo 遇到不支持 UDP 的出口可能继续匹配。对已明确指定出口的流量，编译时检查协议支持并为不支持的范围添加拒绝保护，实测不得落入后续订阅规则或直连。整机断网保护不在首版承诺内。

### 连接证据

以会话、配置版本和连接 ID 关联内核快照与生成规则的来源，区分个人规则、TUN 直连偏好、配置规则和模式兜底。切换后保留旧连接建立时的归属，不用新规则解释旧连接。入口协议与系统接管状态分别记录。将已观察到的进程、目标、代理链和错误交给[连接诊断](configuration-and-proxies.md#连接诊断)展示。字段缺失或冲突时保留未知或候选，预览和选择状态不能补作实测证据。

## 6. DNS、路由与恢复

当前[独立 DNS](dns.md)默认关闭，可只服务 Wayline 或通过 Helper 接管系统 DNS。系统代理开关与 DNS 保护相互独立。以下涉及 TUN、Fake-IP 和隧道路由的内容是设计约束，尚未实现真实 TUN 接管。

[网络实验](research/macos-network.md)表明，收到变更通知时，稳定状态中的对应字段可能未变。按服务、接口生命周期和路由作用域重新采样，记录缺失与读取失败。不要用 utun 编号判断所有权，也不要默认绑定物理网卡。分别保留配置、目标选路、Socket 和远端收包证据。脱敏快照不能直接写回系统。

- **TUN 设计。** 从 auto-route、auto-detect-interface 和锁定内核支持的默认栈起步。先测默认栈，再与 system 对照。不能用其他平台的跑分推断本机结论。
- **解析路径。** 保留 macOS 和 VPN 已有的分域解析，按需用 Fake-IP 恢复域名，为局域网、企业解析域和特殊应用设置例外，保留 redir-host 兼容方式。跳过 Fake-IP 不保证查询交还系统。区分规则所需解析、DIRECT、节点引导和代理端解析，防止企业域名误发公共 DNS、解析回环或依赖尚未建立的隧道。不能为避免查询批量改写订阅的 `no-resolve`。
- **映射恢复。** 核验 Fake-IP 持久化与缓存地址的一致性。映射丢失时拒绝无法确认的旧地址，避免把仍被应用缓存的地址重新分给其他域名。短 TTL 不能保证客户端已清理缓存。
- **VPN 共存。** 分别检查分流和全隧道 OpenVPN。VPN 重连、切网和唤醒后复核实际路由、解析域与出站接口。整段排除公司网段会使对应个人规则失效，接管后走 DIRECT 则需验证内核实际经由 VPN。两者冲突时保留用户明确选择的外部路径并说明受影响规则，不反复抢占路由。
- **DNS 变更范围。** 系统代理和仅本地代理默认不改系统 DNS，优先使用请求携带的目标域名。TUN 按需启用 Fake-IP、嗅探或 DNS 劫持。先检查网络服务与分域解析，确有必要时才在本地解析器可用后按服务切换受管 DNS。不能假定端口 53 劫持覆盖所有查询。验证应用自带 DoH、IP 直连、IPv6 和 QUIC。冲突时说明影响，由用户选择是否改变接管方式。
- **接管切换。** 先校验目标设置、端口与权限，记录原会话和网络快照。按[切换语义](settings-center.md#接管方式切换)撤销旧方式持有的变更，启用目标方式并读回核验，成功后才提交生效状态。失败时优先恢复仍可用的旧会话，否则清理本次变更，核实残留并报告真实状态。不得自行改端口、改出口或启动 Proxifier。
- Helper 按网络服务 ID 保存变更前值、Wayline 写入值、会话号和阶段。先写恢复日志，再修改，再读回核验。停止时仅在当前值仍等于本次写入值时恢复，尊重用户或其他 VPN 后续变更。先解除系统对本地端口和 DNS 的依赖，再停止内核，检查路由残留。只清理归属明确的资源。

- 运行异常时分别核对内核、系统接管和出口连通性，不能仅凭 PID 杀进程。应用断开、租约超时与 Helper 重启后的处理见[状态与恢复](system-proxy.md#状态与恢复)。
- 默认故障策略为恢复原网络，可能恢复直连。若需求是隧道中断也禁止任何直连，需另行设计和验证独立于内核的阻断机制。

## 7. 验证边界

回环验证覆盖内核转发，实机接管还需核对系统设置与恢复结果。实验条件和结论分别见[本地代理与内核实验](research/runtime-validation.md)、[系统代理实机验收](research/system-proxy-validation.md)与[网络观察](research/macos-network.md)。以下为验收方法，覆盖范围以各次记录为准。

使用同一设备、网络、上游和目标，分别测试无代理、现用方案和 Wayline。记录新建连接延迟 p50/p95、吞吐、空闲与负载 CPU、内存、能耗、归属成功率和恢复时间。用受控目标日志核对真实出口，不能只看客户端颜色。按场景记录匹配条件、预期路径、实际目标、可识别的进程、命中规则、出口与失败原因。必须覆盖的规则不得误直连。强杀 App、Helper、内核，模拟配置错误、端口占用、撤销授权、睡眠唤醒、Wi-Fi 切换和其他 VPN 修改 DNS，检查遗留代理、DNS、路由和孤儿进程。

## 8. 核对依据

- [Apple 后台服务注册](https://developer.apple.com/documentation/servicemanagement/smappservice) 与 [XPC 对端代码签名](https://developer.apple.com/documentation/foundation/nsxpcconnection/setcodesigningrequirement%28_%3A%29)
- [mihomo 通用配置](https://wiki.metacubex.one/config/general/)、[路由规则](https://wiki.metacubex.one/config/rules/)、[控制 API](https://wiki.metacubex.one/en/api/)
- [mihomo TUN](https://wiki.metacubex.one/config/inbound/tun/) 与 [DNS](https://wiki.metacubex.one/config/dns/)
- [Proxifier for Mac 规则语义](https://proxifier.com/docs/mac-v2/rules.htm)
