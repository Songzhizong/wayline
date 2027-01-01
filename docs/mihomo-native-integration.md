# Wayline 与 Mihomo 的集成边界

Wayline 通过签名的 WaylineCore 进程调用 [Mihomo v1.19.36](../WaylineCore/go.mod) 的公开接口。内核负责分流、选组、建连、重试和健康检查。Wayline 负责配置编译、系统接入、检测调度与结果展示。诊断只观察实际执行过程。总体原则见[内核集成边界](architecture.md#内核集成边界)。

| 功能 | 内核与系统执行 | Wayline 保留的职责 |
| --- | --- | --- |
| [本地代理冷启动](settings-center.md#端口占用检测) | [WaylineCore](../WaylineCore/run.go) 以实际运行身份绑定 TCP 和所需的 UDP 端口 | 处理实际绑定错误并提示冲突端口，冷启动不以设置页的 TCP 试绑结果决定能否监听 |
| [日常 TUN](#原生-tun-监听) | Mihomo 与 sing-tun 管理网卡、自动路由、出站选卡和网络变化 | Helper 核验身份和会话归属，管理租约与恢复。WaylineCore 处理原生启动错误、协调会话 DNS 并确认设备释放。路由表用于[验收和诊断](research/tun-validation.md#双栈托管内核实测)，不逐条匹配来决定启停成败 |
| [个人代理测速](#个人代理测速) | 节点解析、出站选卡、拨号和 URLTest 采样 | 仅连接模式的握手范围、状态解释与地区展示 |
| [DNS 解析](#dns-解析) | 通过已核验的代理适配器拨号 | 独立解析服务、专用后缀保护、出口版本和系统租约 |
| [代理集合与策略组](#代理集合与策略组) | 集合解析与更新、选组和健康检查 | 资源授权、身份与顺序校验、纯内联组展开 |
| [规则解析与校验](#规则解析与校验) | 原生表达式解析、匹配和部分经典规则值校验 | 结构、引用、保护规则与来源诊断 |
| [测速与健康检查](#测速与健康检查) | 运行适配器拨号、自动组调度 | 隔离手测历史、取消失效任务、显示本次结果 |

**验证范围**　以上结论来自本机 arm64 的合成配置、回环服务和隔离应用。真实系统接管、VPN 切换与故障恢复、Intel 和其他系统版本未在本次改造中复验。详见[验收记录与限制](research/README.md#mihomo-原生能力)。下文的回归条件用于复测，实际通过范围以各次记录为准。

## 原生 TUN 监听

**托管内核已在正式版实机挂载和关闭真实 utun，见[正式版实机记录](research/tun-validation.md)。** [当前挂载](../WaylineCore/tun_session_darwin.go)已直接调用 [sing_tun.New](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/listener/sing_tun/server.go#L136)。由 WaylineCore 持有 Listener，直接取得创建错误并在停止时调用 Close。避免同时用 [ReCreateTun](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/listener/listener.go#L498) 管理同一设备，该入口只记录启动错误并更新内部状态。日常开关不调用完整 ApplyConfig。

- **设备与路由。** 在受托管入口由宿主构造参数，使用 `FileDescriptor = 0`、自动设备名、`AutoRoute` 和 `AutoDetectInterface`，关闭 AutoRedirect。沿用 IPv4 地址、MTU 1500 和锁定版默认 Mips 栈。内核开启 IPv6 时传入 Mihomo 默认的 IPv6 前缀，不指定显式路由范围。省略 MTU 会切换到 Listener 默认值 9000。[Darwin New](https://github.com/MetaCubeX/sing-tun/blob/v0.4.30/tun_darwin.go#L103) 仅在无外部 FD 时执行 create，按[默认范围](https://github.com/MetaCubeX/sing-tun/blob/v0.4.30/tun_rules.go#L106)逐条安装路由。失败会关闭设备，部分写入后的实际恢复需实测。
- **选卡与连接。** [接口查找器](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/listener/sing_tun/server.go#L620)避开自身设备，选卡失败时返回无效接口。[拨号器](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/component/dialer/dialer.go#L98)优先采用显式接口。锁定版的 TCP 和 UDP 拨号仅在未指定接口时调用自动选卡器。[SOCKS5 出站](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/adapter/outbound/socks5.go#L212)也会传递显式接口。为防节点拨号重新进入本次隧道，挂载及替换配置时只排除与本次设备同名的显式绑定。验证固定网卡冲突、DIRECT、节点和 DNS 实际拨号，覆盖新建及已存在的连接。只对确认失效的会话补充定向清理。
- **DNS。** 日常 TUN 显式使用 `DNSMode = native`，保留 `DNSHijack = any:53`。[系统 DNS 登记](https://github.com/MetaCubeX/sing-tun/blob/v0.4.30/tun_darwin.go#L488)和[入站查询劫持](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/listener/sing_tun/dns.go#L21)分别控制。会话语义见[DNS 管理](dns.md#tun-会话与独立保护)，验收见[最小可行性验证](tun-plan.md#最小可行性验证)。

## 连接关闭补采

Mihomo 的活跃快照无法覆盖两次读取之间结束的连接。[补丁](../WaylineCore/mihomo-traffic.patch)沿用原生连接表的移除操作，只在首次成功移除时通知观察者。TCP、UDP 的字节计数、读写与底层关闭仍由原生 Tracker 执行。未启用时没有分析缓冲或额外请求。

- [WaylineCore](../WaylineCore/traffic.go) 在移除前取得当前记录窗口，在移除成功后复制累计计数、时刻和归属证据，包括来源 IP 和入站端口，供短连接沿用活跃连接的来源判断。排除 INNER，不保留套接字、来源端口或入站认证。每个窗口最多保留 4,096 条，覆盖最早的记录。私有 Controller 的 PUT /wayline/traffic 使用新 UUID 重置窗口，空字符串停用。GET 携带窗口 UUID 和已消费游标，按顺序返回剩余记录和末尾游标。序列化及发送在锁外执行。
- [RuntimeSession](../Packages/WaylineKit/Sources/WaylineRuntime/RuntimeSession.swift) 先读活跃快照，再取关闭记录。[合并逻辑](../Packages/WaylineKit/Sources/WaylineRuntime/TrafficRecording.swift) 按游标排除重读，游标增量超出返回条数的部分记入 dropped。读取失败保留原游标，下一轮重试。移除与入队之间允许相差一轮。用户强制断开时原生写入可能在移除后才完成，该批标为 incomplete，不凭空补齐尾段。
- 会话切换、停用或重新开始记录会作废旧窗口。启用前已存在的连接以首次有效样本建立基线，不回填之前的字节和新建数。已确认的连接沿用首次归属。关闭时才发现的连接仅用当时证据，不反查已释放的端口。

回归时运行 [Go Tracker 与私有接口测试](../WaylineCore/traffic_test.go)、[Swift 会话测试](../Packages/WaylineKit/Tests/WaylineKitTests/RuntimeBridgeTests.swift)和[签名内核回环测试](../Tests/RuntimeSessionTests.swift)。后者可在测试程序的内核路径参数后追加 `--traffic` 单独运行。首次移除由上游行为决定，升级时复核重复关闭、强制断开和 UDP 回收顺序。参见[阶段记录](research/network-analysis-performance.md#第一阶段集成前基线)。

## 服务选线

[回环原型](research/service-selection-prototype.md)复现了取消后隧道仍在重试、服务名额未释放的问题。[请求级补丁](../WaylineCore/mihomo-service.patch)叠加于 TCP 拨号预算补丁，仅允许内部 INNER TCP 请求带入私有代理及取消上下文。缺少私有路径时拒绝保留标记，普通连接仍按原方式选路。按当前分流检测时保留原生逐跳匹配、选址和重试。规则解析和延迟握手首写受本次拨号上下文约束。[手选组补丁](../WaylineCore/mihomo-selector.patch)仅对比较请求跳过会唤醒惰性健康检查的 Touch，普通流量保留原行为。动态组的成员查询可能改变选路，无法安全观察时拒绝这项参考。

[内核实现](../WaylineCore/service_selection.go)在撤销时停止接纳新拨号，打断独占请求的延迟握手，等待原生隧道退出并释放本次适配器。Swift 控制请求尚在排队时可直接撤销。比较请求已上传时，桥接层关闭该连接的写端通知内核取消，保留读端等待清理响应。每跳从连接追踪取得实际链和规则，固定路径使用本批编译身份解释。升级时复查 [Go 回环与取消测试](../WaylineCore/service_selection_test.go)、[Swift 控制通道](../Tests/RuntimeSessionTests.swift)及[工作区回归](../Tests/ServiceSelectionSessionTests.swift)，核对连接、名额、全局代理表和 DNS 出口。

## 个人代理测速

[个人服务器检测](local-runtime.md#个人服务器检测)按用户选择执行一种检测。完整测速直接调用 URLTest，避免一次独立预检和一次实际测速分别使用不同的 DNS、入口地址、网卡或超时预算。仅连接模式通过同一内核的 [入口检测](../WaylineCore/endpoint.go) 执行。TCP 使用 `dialer.DialContext`，QUIC 使用节点解析器和 `dialer.ListenPacket`，共用 Mihomo 的出站接口选择。检测不请求目标，也不写入代理健康记录。端口可达、SOCKS5 认证方式协商或 QUIC 握手成功均不能证明账号认证成功。

| 完整测速的观测结果 | 代理连接 | 目标测速 |
| --- | --- | --- |
| 已按原生测速口径收到 HTTP 响应，包括 401、403、405 | 可达 | 显示延迟，服务可用性另判 |
| 无法定位失败阶段 | 未确认 | 失败或超时 |
| 配置或出口不可用，未发起请求 | 未执行 | 显示不可用原因 |
| 用户取消 | 保留此前仍有效的结果 | 已完成项保留，未完成项不计失败 |

[控制端点](../WaylineCore/controller.go)只返回延迟和有限的 HTTP 状态。[服务观测器](../WaylineCore/probe.go)的 INNER 跟踪信息不能证明 URLTest 内部拨号失败的阶段。禁止用原始错误文案猜测失败原因或为诊断额外拨号。[节点列表](../Wayline/Features/Nodes/NodesViewModel.swift)逐项更新两列状态和重测资格，忽略失效配置的迟到结果。入口地址不明时保留手动地区或配置 IP 的识别，不沿用上次拨号地址。

**回归检查**　[服务器会话](../Tests/ServerSessionTests.swift)覆盖混合批次、准备失败、取消、切换和重测。[回环计数](../WaylineCore/delay_server_test.go)区分预检、实际拨号和 HEAD。完整测速额外预检为零，仅连接模式目标请求为零。[入口回环测试](../WaylineCore/endpoint_test.go)核对节点解析、选卡、关闭端口、协商内容、证书校验与配置切换取消。统一延迟允许内核在同一预算内二次采样。按状态码判断[服务可用性](local-runtime.md#服务可用性)和[代理链分跳观测](local-runtime.md#代理链测速)分别验证。

## DNS 解析

[日常 TUN](dns.md#tun-会话与独立保护)使用主内核的 Mihomo DNS Service、真实地址映射和代理拨号。通过 Resolver 接入与[独立保护](dns.md#运行与边界)共用的查询策略、缓存、分域保护和上游传输，避免叠加另一层缓存或后台重查。[五种协议对照](research/mihomo-round-one.md)记录了以下接口差异对实际请求的影响。

| 能力 | 原生行为 | 实现边界与验收要求 |
| --- | --- | --- |
| 取消与总预算 | [Resolver](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/dns/resolver.go#L151-L259) 的合并查询使用独立后台上下文，取消、超时或失败后仍可能查询或重试 | 分别测调用方返回、底层最后一次发包和任务退出时间。取消后不得为已撤销请求新增尝试。共享任务只能为仍有效的调用方继续，旧结果不得写入新配置 |
| 缓存与合并 | [默认缓存](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/dns/resolver.go#L495-L539)容量填 0 会用 4096，包装自定义客户端也会创建缓存。默认 LRU 可返回过期结果并刷新，缓存和合并主要按 Question 区分 | 保留[现有用途隔离](../WaylineCore/dns_policy.go)、容量、TTL 上限、过期重查、关闭与清空语义。普通 A/AAAA 才按条件合并，区分 DNSSEC 的 DO/CD 标志，去除客户端附加的 ECS。诊断和出口测速必须真实查询 |
| 分域与备用 | [原生 Fallback](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/dns/resolver.go#L299-L343) 可提前并发、依据地址过滤或在无地址时回退。命中 Policy 的路径另行处理 | 保留首条匹配、逐条备用、顺序或显式并发。分别验证 NXDOMAIN、NOERROR 空答案、SERVFAIL、REFUSED 和超时，正常否定回答不得额外发送给备用服务器 |
| 双栈与角色 | [LookupIP](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/dns/resolver.go#L77-L108) 并发发起 A 和 AAAA，A 返回后才计 IPv6 等待时间。当前 [linkedResolver](../WaylineCore/dns_link.go) 依次查询，自定义链路的 ECH 受限 | 对照 Main、Default、ProxyServer、DirectServer 与系统、规则、引导、节点、直连用途。覆盖慢 A、慢 AAAA、单栈成功、关闭 IPv6、数字 IP 和 HTTPS/ECH。核对实际发包，不单看配置字段 |
| 指定出口 | [DNSDialer](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/tunnel/dns_dialer.go#L56-L85) 找不到指定代理名时可能按网卡处理。TUN 按获准名称直接调用当前代理对象，独立 DNS 进程仍通过私有通道请求拨号 | 核验授权映射和当前实例。出口失效必须失败，禁止隐式改用网卡、其他出口或直连 |

[批次 17 回环对照](research/mihomo-baseline.md#批次-17-dns-原生能力对照)中，取消后才到达的截断回复仍能触发原生 TCP 重查，懒备用也会改写否定回答。每条路径只保留一套缓存、合并与重试决策。无法关闭额外缓存、约束后台请求或还原策略时，保留原路径。不得以清空缓存代替禁用缓存，也不得在内核超时后重新开始计时。

### 协议、引导与实际出口

对照 [dns_upstream.go](../WaylineCore/dns_upstream.go)，分别验证 UDP 截断后改用 TCP、TCP、DoT、DoH 和 DoQ。保留固定引导 IP 与原始证书主机名的分离，验证首个地址不可达、证书错误、连接复用和取消。节点域名须独立直连解析，数字 IP 不触发查询。未固定引导地址时，上游主机名也要经过专用后缀保护。现有跨进程拨号通道只承载 TCP，UDP 和 DoQ 保持仅直连。当前普通用户路径保留私有套接字的同父进程核验，托管路径按[会话身份](architecture.md#托管实例与控制权限)核验。出口测速只允许使用本次选定的出口，不套用普通策略的备用服务器。

**DoH**　Wayline 使用 POST 和单次 RoundTrip，不跟随重定向，检查 HTTP 状态、媒体类型、65535 字节上限及 DNS 应答关联。[原生 DoH](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/dns/doh.go#L193-L255) 将查询编码到 GET 地址，用默认重定向行为的客户端发送，直接读取响应体。该路径没有同等的大小与媒体类型检查。对照 POST 限定服务、跨域和降级重定向、错误类型、超大响应、错误 ID 或 Question。不得扩大访问范围或让查询内容进入日志。

### 切换、系统保护与诊断

- [运行会话](../Packages/WaylineKit/Sources/WaylineRuntime/RuntimeSession.swift)接纳候选后才发布主要出口与别名。拒绝或取消候选时保留仍有效的映射，停止时撤销。即使 YAML 相同，别名变化也要更新出口版本。显式切换后新查询不得复用已撤销的出口。自动组仍由内核选路，已有连接的实际出口以该连接的证据为准。
- [出口版本](../WaylineCore/dns_version.go)与[在途查询](../WaylineCore/dns_pending.go)共同约束旧结果的使用。切换配置或网络时核对缓存、连接池、在途请求和迟到回包。测速拒绝受保护的测试域名，编辑草稿不能覆盖新学到的专用后缀。
- 保留冲突检测、系统分域、已学习后缀、VPN 接口绑定及局域网保护，先于 Hosts 和普通规则处理。专用解析不可用时，公网请求数必须为零。保留 Hosts 有效期。全部加密禁止公网业务查询降级为明文，内网、引导与用户显式选择的诊断对照遵循[现有边界](dns.md#运行与边界)。
- [普通诊断](../WaylineCore/dns_service.go)每个地址最多 5 秒，整行 DNS 查询共用 12 秒，含引导与备用。可选直连 HTTPS 验证另计 5 秒。[出口测速](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/DNSMeasurement.swift)每个出口共用 5 秒，并发上限遵循[查询出口测速](dns.md#查询出口测速)的设置。分别验收运行出口与临时内核。核对逐次耗时、失败阶段、查询记录和清缓存。并行首个有效结果返回时，区分已完成、取消与未观测的尝试，不为补齐诊断拖延返回。
- 系统接入另验独立启停、发布前检查、系统查询、续租、冲突退出、休眠唤醒和 VPN 上下线。模拟网络仅覆盖对应逻辑。禁止同一查询失败后自动换用另一套解析器。

## 节点参数与资源归属

[Swift 编译器](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProxies.swift)负责名称、拨号引用、来源 DNS 和指纹。普通节点与集合成员由 Mihomo 的 `adapter.ParseProxy` 解析。顶层节点与内联成员的来源 DNS 优先读取精确的 `server`，缺省时按[唯一大小写别名](../Packages/WaylineKit/Sources/WaylineDomain/NodeSettings.swift)取值。多个别名且无精确键时，和外部集合的 `proxyOption` 一样不猜测入口。[集合声明](../Packages/WaylineKit/Sources/WaylinePersistence/ProxyProviderYAML.swift)仅在校验副本中补入别名对应的服务器字段，原始 payload 和交给适配器的键名保持不变。内核报告普通节点序号时，Swift 用同一份候选的输出顺序还原资源身份。个人节点编辑仍执行表单契约。订阅中的同名请求头、路径或扩展字段不按名称递归拦截。

[节点拨号](../WaylineCore/mihomo-node-dns.patch)优先使用 API 指定的拨号器，其次是 `dialer-proxy`。两者都未指定时，才按来源创建带原生拨号选项的[节点解析器](../WaylineCore/dns_link.go)。仅入口主机名匹配且用户节点 DNS 未生效时使用来源解析。[Shadowsocks](../WaylineCore/mihomo-ss-dns.patch) 的普通 UDP 路径在 ListenPacket 前就需要服务器地址，因此在[解析入口](../WaylineCore/mihomo-udp-resolver.patch)传入同一拨号器。启用 UDP over TCP 时，Shadowsocks 调用 `DialContext`。通常底层使用 TCP，启用 kcptun 时则由 `OpenStream` 通过 UDP 建立传输。

[Core 的资源检查](../WaylineCore/check.go)按 v1.19.36 的实际文件入口区分以下情况。

- WireGuard 和 MASQUE 自行解码密钥，OpenVPN 接收内联 CA、证书和密钥。SSH 私钥需为正文并配置主机公钥，详见[身份和凭据](requirements/ssh-proxy.md#身份和凭据)。
- TLS 客户端证书和私钥由同版 `tls.X509KeyPair` 确认为内联配对。上游 `ca.NewTLSKeyPairLoader` 在解析失败后会尝试打开路径。核对范围包括 Shadowsocks 插件、Snell 混淆、VLESS XHTTP 下载和 Hysteria2 Realm 选项。升级时复查实际读取位置。
- ZeroTier 和 EasyTier 即使省略目录也会使用本地状态，当前没有对应的持久化授权。来源不能用 `rematch` 引用编译器生成的规则尾段。Tailscale 由当前无 `with_gvisor` 的构建返回不支持。协议解析成功不能证明真实隧道已建立。

## 代理集合与策略组

[有效配置组合](configuration-and-proxies.md#有效配置组合)保留外部代理集合的原生定义，同一集合可供多个组使用。纯内联组仍按来源和组展开。跨组共享同一实例时，相同 URL 上不同的期望状态码可能共用健康结果，纯内联组保留组内副本。外部集合遵循 Mihomo 的共享健康检查语义。静态索引不下载外部资源。

### 名称与稳定身份

- 从 [ProxyProviderYAML](../Packages/WaylineKit/Sources/WaylinePersistence/ProxyProviderYAML.swift) 的导入和拨号依赖检查，经 [ConfigurationCatalog](../Packages/WaylineKit/Sources/WaylineApplication/ConfigurationCatalog.swift) 的成员预览，到 [MihomoProviders](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProviders.swift) 的运行展开，核对同一份输入。预览不能确认的动态成员保持待核验，避免提前拒绝有效输入或展示不完整的确定结果。
- 对照上游 [Provider](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/adapter/provider/provider.go#L396-L466) 和 [GroupBase](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/adapter/outboundgroup/groupbase.go#L140-L228)。集合按段扫描，按本段输入名去重后应用拨号选项与覆写。下一段可再次命中改名后的同一行，内联成员首次沿用原身份，后续命中再以本段输入名摘要区分。组筛选可见改名后的名称，多 Provider 多段筛选先整体排序并按名称去重，再按名称和类型排除。仅有兼容 Provider 时，`include-all-proxies` 按普通节点原有的 UTF-8 排序追加匹配项，保留多段重复命中。
- 独立节点和内联成员保留原有身份，包括同组新增外部集合的情况。外部集合的手选按来源内的集合标识和最终名称区分，名称改变视为旧选择失效。收藏、分流规则、代理链及手选绑定稳定 ID，[运行名称](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/RuntimeNames.swift)隔离重名。禁止在内部编号上执行原名筛选，或只按最终名称、列表位置反推身份。重名、覆写碰撞或成员消失时不得静默错绑。
- 保留 [GroupSettings](../Packages/WaylineKit/Sources/WaylineDomain/GroupSettings.swift) 的资源保护。Foundation 匹配在 ICU 报告搜索进度时检查约 20 毫秒的预算。已完成的结果不会因调度延迟被丢弃。保留取消检查及 4096 字节的表达式、名称和替换输出限制。regexp2 默认没有等价的匹配时限。长输入、复杂表达式和大量成员须在受限环境验证，匹配中止不得被当作正常无匹配。
- 显式引用、去重、排除占位和默认名称按 UTF-8 字节区分，不合并规范等价的不同拼写。显式成员保留配置顺序，不能因集合筛选重排而意外优先选中 DIRECT。排除条件同时核对配置名和内核类型。Foundation 与 regexp2 在反向引用、Unicode 大小写折叠和替换模板上存在差异。使用 `\w`、`\W`、`\b` 或 `\B` 时，名称含标记、连接控制符或具有 Alphabetic 属性的非字母类别字符（如带圈字母）会阻止安装。对其余非 ASCII 字符，使用 Foundation 正则实测单词分类并与固定版 regexp2 的类别规则核对。单词边界另排除格式字符并核对边界行为。分类不一致的私用字符只影响依赖单词语义的表达式。模式内反向引用或大小写折叠无法确认一致时也拒绝候选。对 `(?i)^us` 一类锚定的 ASCII 字面前缀，受检部分全为 ASCII 时允许其后带重音字母。反例见[问题与回归](research/mihomo-round-three.md#确认问题及回归)。

### 最终成员与依赖

[配置组合](../Packages/WaylineKit/Sources/WaylineApplication/ConfigurationComposer.swift)分开收集可切换定义和当前出口。从规则及其子规则、模式兜底和已启用的个人规则出发，手选组只跟随选中成员，集合默认选择留到加载后核对。静态节点和子组核对来源内的稳定标识，保留因筛选或覆写隐藏的声明。内联成员核对原集合未筛选的原名摘要。来源不可用、身份不明或原声明仍在时保留选择。备用组无法绑定的静态或内联身份仍用空的 `wayline-selected` 表示。个人共用选择独立保存。

外部集合保留集合标识与最终名称的联合摘要，新 ID 另附来源内的集合运行标识，冷启动也能找到原集合。旧 ID 仍可匹配，只有先看到原身份才能据后续发布证明删除。当前所属集合须仍为该组的来源。仅在文件或 HTTP 成功发布且集合本身未使用筛选时，用组筛选前的全部成员确认删除。集合筛选可能隐藏原名，保守保留手选。同名歧义、旧缓存、备用、读取或写入失败、无变化响应都不确认删除。已确认时调用原生 Selector 恢复来源默认，找不到则用首项或空组回退。以后再次出现同名项也不恢复旧手选。

[Core](../WaylineCore/provider_groups.go)在启动与替换时安装手选。无法绑定时拒绝该路径，成员列表中即使有 REJECT 也不把它显示为用户选择。切换前检查拟选分支和依赖它的全局或个人出口。动态成员 ID 不在顶层代理表中。组快照保留实际适配器的 `ProxyInfo().DialerProxy`，核验时从当前成员或本次拟选成员继续追到拨号代理。未选分支不影响当前路径。[Bridge](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoBridge.swift)在启动、重载、复用和恢复后读取私有 `GET /wayline/selections`。Core 用同一份组状态检查必要路径，报告当前成员与已移除的手选 ID。未使用的历史动态手选允许暂时为空，只有确认删除才能改用默认值。本次切换的目标必须读回指定身份，包括切换转为重启的情况。检查不触发自动组选路。见[阶段 2 复验](research/mihomo-baseline.md#阶段-2-复验与交接)。

运行刷新与切换串行发布。会话采样沿用 `/configs` 的代次和清除记录，同步剔除恢复配置中的旧手选。候选失败但旧图恢复时，从运行会话读回实际存活的版本，并在撤销失败操作后处理它报告的删除，不等下一次状态发生变化。仅当配置、应用代次和原手选仍相符时，应用才清除对应记录。预览、测速和失败候选不修改会话文件。用户主动切换经核验后才保存并更新最近使用，写入失败后按原状态重新应用。自动恢复保留最近使用记录，保存失败沿用临时会话与写入提示。

手选组筛空时，Mihomo v1.19.36 的 `empty-fallback` 可指向节点，不能直接指向策略组。回退节点可以通过策略组拨号。只有手选组实际采用该节点时，Core 才沿其拨号链核验依赖。组成员和当前选择仍为空，回退不能代替用户固定的身份或满足必要代理出口要求。筛选仍有成员时不追踪备用回退。

内联集合的名称覆写和拨号代理由编译器解析，分别用于稳定身份、来源 DNS 和依赖审计。显式清空拨号代理时同步移除被遮蔽的别名。其余已支持的节点参数在每个集合副本的 `override` 中保留一份，由 Mihomo 的 `override.Apply` 在创建适配器前应用。纯内联组的[离线检查](../WaylineCore/check.go)仍拒绝未展开的来源筛选、改名和拨号覆写。

单段筛选时，兼容 Provider 直接使用 `proxies` 的重复位置，清单无需列出显式成员。多段全局排序仍核对完整显式前缀。跨集合重排或保留健康任务需要的筛选只允许编译器生成的锚定运行名称清单。按组计算候选数与清单项数的乘积，全配置累计上限为 2²⁵。[组编译](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProxies.swift)从可选成员确定默认值。[最终依赖图审计](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoCompiler.swift)检查展开后的引用与环，包括仅参与健康检查的成员和空组回退。Core 对照内联声明、清单和原生解析结果核对数量、顺序、运行名称、拨号代理及实际默认选择。原生解析可能跳过重名行，指定名称不存在时 Selector 还会返回首项。见[批次 16 对照](research/mihomo-baseline.md#批次-16-预检与候选比较)。

**验收**　对照同源与跨来源同名、多个集合和显式成员混用、反引号分段排序、类型排除、改名碰撞、清空拨号代理、循环依赖及订阅更新。核对预览、实际成员、选中项、最终出口和健康请求次数。来源默认值消失按已有规则回退，用户固定身份失效必须提示。来源集合组未指定空组回退时沿用 Mihomo 的 `COMPATIBLE`，即使没有预览缓存，下载请求匹配该组也能启动。集合加载失败时普通规则按来源回退，显式 `REJECT` 仍拒绝流量。全局和个人规则要求代理时，`COMPATIBLE` 与 `DIRECT` 均不能满足要求。没有显式手选的纯内联组筛空后，仅按 `empty-fallback` 处理回退，不把它写成 `default-selected` 参与手选核验。错绑、异常丢行或意外直连均阻止应用。

### 外部集合成员解析

文件和 HTTP 集合的 `health-check` 和 `override` 由 Mihomo 解析。Wayline 不按子字段白名单拒绝整个集合。内核忽略的扩展字段不保证生效。编译器仍解析拨号引用，无法静态确定依赖的 `override-expr` 仍不支持。

[文件和 HTTP 集合](../WaylineCore/provider.go)由 Mihomo 的原生 Fetcher 将原始字节送入解析器。[v1.19.36 解析器](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/adapter/provider/provider.go#L375-L455)先尝试 YAML，在解码出错时才调用分享链接转换器。筛选、分段去重、集合拨号选项、覆写和适配器创建均沿用原生顺序。筛空、损坏或保留的成员解析失败会使这次更新失败，已有可用成员继续生效。首次加载时可用的备用 `payload` 也经过同一解析器。预览失败、必要出口失败和失效手选分别见[阶段 3 实测](research/mihomo-baseline.md#阶段-3-复验与交接)。

- `ParseProxyProvider` 已绑定解析器和健康任务，公开接口没有在覆写后、创建适配器前传入来源信息的位置。[成员回调](../WaylineCore/mihomo-provider-member.patch)只绑定到当前外部集合。Core 从实际入选的映射登记[日志脱敏值](../WaylineCore/events.go)，检查文件型凭据和资源归属，核对编译器映射的拨号引用。服务器字段按适配器的精确键优先及大小写别名取值。最终指定拨号代理（含 DIRECT）时不注入来源 DNS。多段筛选可能再次命中改名后的同一行，每次都按所属来源重新应用 DNS。
- [编译器](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProviders.swift)按所属来源改写集合拨号引用。没有统一指定或覆写时，备用 `payload` 中单独指定的出口按同一来源映射，随依赖图核对。Mihomo 构造集合时同步解析备用声明，随后 Core 清除该声明专用的 `wayline-payload-dialers` 绑定，缓存、文件和 HTTP 响应均不能复用。显式覆写为空时，原生写入的精确键优先于旧的 `dialer_proxy` 别名。
- 用户默认指纹只补到原生转换和集合覆写后仍缺少指纹的适用 TLS 节点。VMess、VLESS 的 TLS 开关兼容大小写别名和非零整数。Trojan、VLESS 和 Xray VMess 分享链接缺省 `fp` 时，v1.19.36 会生成 `chrome`，显式值与生成值均优先于用户默认。传统 VMess 的 Base64 JSON 走独立分支，原生忽略的 `fp` 不再从链接还原。自动模式保留原生结果。

### 外部资源边界

[RuntimeProviders](../Packages/WaylineKit/Sources/WaylinePersistence/RuntimeProviders.swift) 为已选代理集合和规则集提供所属来源目录。编译器按来源绑定身份、目录和下载出口，节点 DNS 只作用于代理节点。两类资源的下载均不读取订阅地址。顶层订阅仍由应用更新。

- [集合接入](../WaylineCore/provider_groups.go)复用 Mihomo 的解析、改名、分段筛选、去重、排序和选组。混合组保留排除前的显式候选，静态与内联适配器按原名参与组筛选，底层连接和引用仍使用原 ID。
- 原生 Selector 按名称选首项，找不到时回退列表首项。订阅默认选择沿用该行为。显式手选通过 [Selector 补丁](../WaylineCore/mihomo-selector.patch)在每次选择时核对当次成员身份。组筛选可能合并同名项，因此先在所属集合的覆写结果中核对名称唯一，再确认同一适配器仍在原生组内。未确认的缺失或歧义返回 REJECT，不能静默换到同名节点。要求代理的全局和个人规则出口在启动和手选切换前共用出口检查，沿嵌套手选路径检查实际适配器。[编译器](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProxies.swift)为必要代理规则和全局兜底创建只引用原组的私有单成员入口。普通订阅规则仍指向原组。入口共享原组的手选、轮询和健康检查，匹配记录保留入口以区分规则，展示与出口归属使用原组。[必要出口补丁](../WaylineCore/mihomo-required-exit.patch)沿实际 TCP、UDP 组链传递原生 REJECT，遇到直连即由 REJECT 处理，不触发拨号重试和故障测速。到达首个代理后结束约束，保留其正常传输和拨号失败行为。原生支持稳定选择身份后，用跨集合重名、集合内改名碰撞叠加筛选、热更新、嵌套组和重启恢复用例核对，再删除对应入口。
- [健康检查补丁](../WaylineCore/mihomo-health-snapshot.patch)在原有锁内读写成员切片，每轮检查使用同一份快照，网络请求期间不持锁。上游同步成员读写后，用文件原子替换与回环健康检查的竞态测试验证，移除此补丁。
- [下载出口](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProviders.swift)按来源将 `proxy` 映射为运行名称，内置出口保留原名。组合时单独收集下载依赖，允许集合通过自身备用成员或缓存启动。节点拨号依赖仍核对循环。Core 在首次下载前绑定显式手选，加载完再核验实际路径。预览仅装入内部隧道、出口、地址族和 Hosts 等必要设置，不启监听、周期更新或健康检查。[预览和运行](local-runtime.md)未声明下载出口时的路由条件不同。
- [原生 HTTPVehicle](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/component/resource/vehicle.go#L124-L171)处理请求头、重定向、代理、超时、2xx、条件请求及摘要。v1.19.36 的限长读取可能返回有效前缀。[来源适配](../WaylineCore/provider.go)保留每份 10 MiB 和更小的正数 `size-limit`，多读一个字节检查完整性。文件仍通过不跟随链接的描述符读取。
- [Fetcher 接入](../WaylineCore/mihomo-fetcher-vehicle.patch)在初始化前绑定来源存储、解析错误脱敏与代理集合发布观察。新手选只在归属集合检查缓存。旧手选缺少归属后缀，[初始化](../WaylineCore/provider_groups.go)只等原组各来源的本地读取结果，再按完整摘要核对。HTTP 无可用缓存时在请求前通知同组，重叠组先全部通知再等待。另一缓存已提供原成员时不为该手选补取。零间隔的手动刷新与手选缺项共用一次原生更新，失败保留缓存和未确认手选。无可用缓存时沿用原生首次下载。定时更新和退避仍由 Fetcher 管理。原生配置解析已构造 Provider、解析器和更新回调，公开接口无法替换其中的载体。单个 Fetcher 负责解析、写入成功后发布、定时刷新、退避和文件监听。双层 `SideUpdate` 会在来源写入失败前发布新成员，见[阶段 4 复验](research/mihomo-baseline.md#阶段-4-复验与交接)。
- [HTTP 缓存](../WaylineCore/provider_cache.go)按来源和请求区分原始字节。核对目录、权限和归属后，将有界副本及修改时间交给 Fetcher。新响应以会话用户身份归属，原子替换。每个内核使用独立的临时 `cache.db`，Mihomo 按 URL 保存 ETag。同一内核中只有一个代理集合或规则集使用该 URL 时，按来源目录与请求定位响应文件上的扩展属性，跨进程保留 ETag 和摘要，由 HTTPVehicle 核对摘要并处理条件请求。多个集合共用 URL 时无法确认原生记录对应哪次响应，因此不恢复或写回共享验证器，刷新时取完整响应。旧的无归属属性不再读取，原有响应仍可用。绕过会话锁的独立内核若共写同一缓存，迟到且内容不同的 200 仍可能覆盖新内容。
- 代理集合的过期预览尝试一次更新。间隔为零或未设置时，若缓存早于最近一次成功手动更新订阅的时间，下一次预览或应用调用原生 `Update`。更新失败保留有效内容。正式运行的正间隔刷新由内核调度。

- [离线校验缓存](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoBridge.swift)只证明配置声明和国家数据库通过校验。缓存保存原始响应，重新加载时仍经过[外部集合成员解析](#外部集合成员解析)。

### 外部规则集

本地空文件与缺失文件须分开验收。有效的空文本可发布零条，HTTP 204 也可产生可重用的零字节缓存。使用备用时，父目录已存在可监听后续补入的文件，父目录缺失时补齐后可能需重启。见[文件监听与缓存实测](research/mihomo-baseline.md#阶段-5c-复验与交接)。

- [编译器](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProviders.swift)保留规则集声明，按所属来源改写下载代理。文件路径相对于来源的 `Providers/`。HTTP 响应在 `ProviderCache/` 中单独按请求、行为、格式、下载出口和声明路径区分。声明路径不授予写入权。与代理集合共同统计 URL 后才暂存验证器。两类资源共享存储适配，各自只运行一个原生 Fetcher。
- [离线检查](../WaylineCore/check.go)仅对内联规则集核对完整行数。HTTP 和文件声明保留来源与下载出口核验，备用内容中原生实际保留的条目可用于回退。外部响应和文件内容不计入配置摘要。[运行](../WaylineCore/run.go)先安装规则表、解析器和代理集合，再调用外部规则集的 `Initial`。原生执行器只记初始化错误，Core 另需在开放监听前确认结果。加载失败时已有原生备用内容可用则保留，否则将规则集序号和已知 HTTP 状态交给 [Bridge](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/RuleFailure.swift) 还原来源位置。代理预览不启动规则集。
- 独立 DNS 已有节点服务器时，下载出口的节点域名可在主会话就绪前按节点策略直连解析。切换窗口按当前内核版本隔离这次查询，不复用旧缓存、在途查询或 DoH 池。普通分流与代理 DNS 出口仍需版本授权。冷启动期间撤销会话会关闭 HTTP Fetcher，退出时由 [closeProviders](../WaylineCore/run.go) 统一关闭规则集及代理集合。
- [原生策略发布](../WaylineCore/mihomo-rule-resource.patch)与匹配并发。v1.19.36 直接读写同一接口值，[文件更新测试](../WaylineCore/rule_diagnostics_test.go)可复现竞态。用原子读写发布完整策略。原生 RuleUpdateCallback 异步执行，可能在下一次替换后才读到条数，因此在发布点同步记录实际条数和来源。下载、解析、计时与文件监听仍由原生负责。
- [加载事件](../WaylineCore/provider_groups.go)经现有内核日志通道展示。区分文件、缓存、下载响应和备用，更新失败保留原策略。零条也是可能的发布结果。相同响应或有效的 304 不重新发布策略。条数取发布时的 `Count()`，最近发布时刻不能代替最近刷新成功时刻。日志受级别和容量限制，不代表服务端最新版本。规则集不使用代理集合的手动刷新标记。
- Mihomo v1.19.36 直接解析 YAML、text、domain 和 ipcidr 的 MRS。外部 YAML 按行读取，建议把 `payload:` 或 `rules:` 单独放一行，后续每行一项。[回环对照](research/mihomo-baseline.md#批次-20-整体验收与清理)中的单行 `payload: [app.invalid]` 没有末尾换行，原生解析返回 `ErrNoPayload`。外部 classical 主资源、备用与更新都由原生解析，条件构造失败可能跳过整行。剩余条目可以发布，零条也能覆盖旧策略或备用，流量可能转到后续直连规则。真正的下载、整体解析或缓存写入失败不会提前替换已加载策略。

## 规则解析与校验

[Swift 结构解析](../Packages/WaylineKit/Sources/WaylineDomain/RuleParser.swift)保留字段范围、嵌套结构、参数拼写和适用范围、引用定位及安全改写。原生表达式语法与匹配由 Mihomo 判断。单独调用 `common.ParseRulePayload` 或 `rules.ParseRule` 不能完成整份配置的目标、集合与子规则依赖检查。

- 编辑和导入按原文保存条件。入站类型按斜杠分隔后忽略选项两侧空白，端口与 DSCP 按斜杠分段，每段先去除两侧空白，再按连字符拆分。数字端点仅去除两侧的方括号和普通空格。个人规则仍使用表单的十进制范围。不可变内联 classical 行中的 NETWORK、IP-CIDR、IP-SUFFIX、IN-TYPE、IN-USER 和 IN-NAME 由内核校验。外部主资源和备用仍允许原生跳行。
- [禁网检查](../WaylineCore/check.go)与冷启动都在解析前清空地理下载地址并禁用自动更新。Swift 根据有效 GEOIP、SRC-GEOIP 条件和外部 classical 声明提供可用的[国家库快照](local-runtime.md#geoip-国家数据库)。LAN 不依赖国家库。没有快照时照常解析，已声明的快照必须通过完整性检查。缺库时主表和子表可能构造失败，内联集仍须完整，外部集沿用原生跳行。嗅探设置的独立限制不变。
- 个人、配置、子规则和规则集在三种进程模式下都可应用。[进程识别](local-runtime.md#运行范围)由 Mihomo 执行。查不到进程时名称与路径可能为空，NOT 和匹配空值的正则仍可能命中。

### 参数与保护规则

禁网实测中，以下两行分别配合有效兜底提交给当前 WaylineCore check，均通过校验。

```text
IP-CIDR,192.0.2.0/24,REJECT,no-resolve
IP-CIDR,192.0.2.0/24,REJECT,no-resolv
```

上游 [ParseParams](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/rules/common/base.go#L27-L34) 只识别已知参数，第二行的拼写错误可能导致额外解析。Swift 在编译前拦截。另一个方向上，直接提交 `FINAL,DIRECT` 被拒绝，需保留 [ConfigurationComposer](../Packages/WaylineKit/Sources/WaylineApplication/ConfigurationComposer.swift) 对来源兜底别名的兼容。

[分流规则编译器](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/PersonalRuleCompiler.swift)保留表单与条件组合，[MihomoRules](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoRules.swift)保留来源改写、分流规则优先级、指定代理被跳过时的相邻拒绝保护及终止兜底。普通订阅行沿用原生跳过不支持 UDP 的代理的行为。本地导入、手写覆写及跨来源指定的非内置出口保留相邻保护，子规则返回代理后才判断 UDP 支持，无法保护时拒绝编译。本地行仍按原文件位置定位。非内置兜底依次生成 UDP 指向该出口、UDP 拒绝和 MATCH，前两条避免回落到隐式直连。

个人规则选择「跟随其他流量」时，Core 通过 rematch 转入编译好的剩余规则表，跳过后面的个人规则。主入口和该入口共用一次终止检查，两个入口都必须能走到所需的保护行。来源 REMATCH-NAME 和自带 rematch 代理无法复用这一内部映射。保留嵌套深度和文件权限约束。对未知语法，只有确认引用完整且可安全改写和执行时才允许透传，否则拒绝应用并说明原因。

### 诊断与执行路径

[check.go](../WaylineCore/check.go) 和[规则诊断](../WaylineCore/rule_diagnostics.go)核对区段与序号，[候选映射](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/RuleFailure.swift)还原来源版本、原始条目、前后覆写、保护规则、子规则及经典规则集。无法确定位置时只说明范围。内联经典规则集保留参数与引用检查，原生解析丢行时按声明定位首个丢失项。

| 路径 | 验收条件 |
| --- | --- |
| [离线校验](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/CoreChecker.swift) | 保持禁网、受限文件访问、数据库摘要和资源数量核验。只检查编译后的候选，不启动监听 |
| [冷启动](../WaylineCore/run.go) | 使用同一份候选，复核运行限制、规则顺序、兜底与选组。用回环流量确认命中规则和实际出口 |
| [热重载](../WaylineCore/reload.go) | 只用公开组件解析器，避免完整 ParseRawConfig 修改运行中的进程级设置。不兼容时返回 409 走受控重启。拒绝、写入结果不明和重启失败分别检查恢复行为 |

**验收**　覆盖含逗号的正则、逻辑嵌套、子规则循环、经典规则集丢行、多国家 GEOIP、缺少数据库、进程识别关闭、跨配置改名、错误参数和三种模式下的分流规则优先级。验证 `no-resolve` 的实际查询次数及不支持 UDP 时的拒绝结果。出现错误改写、位置丢失或意外直连时保留相应前置检查。

## 测速与健康检查

[手动测速](../WaylineCore/controller.go)用独立的 Proxy 包装已有适配器，调用原生 URLTest。手测历史随包装释放。成功切换运行代号时取消旧批次，拒绝排队的过期请求。Mihomo 继续调度 URL-Test、Fallback、负载均衡和集合健康检查。Wayline 负责[启动、定时和网络变化调度](../Wayline/App/LocalProxy.swift)、用户选择范围、进度与取消。

组和集合保留配置中的健康检查 URL，不按主机类别筛选。集合关闭检查后可保留 URL 供组继承。组 URL 与每个内联集合自身的 URL 相同时，内核不注册额外任务，组筛选保留分段空白。地址不同时额外任务会清理首尾空白并跳过空段，若与组匹配无法统一，纯内联编译继续报告筛选无法确认。见[批次 15 对照](research/mihomo-baseline.md#批次-15-纯内联集合与策略组)。一次性预览在解析前去掉集合健康检查和组的 URL、间隔，不启动周期任务。用户输入的 HTTP(S) 地址仍由编辑器校验。[代理集合下载](#外部资源边界)同样不按主机类别限制地址。

### 健康历史与选路

接入独立 DNS 时，先由执行器完成全局解析器重置，再安装私有解析通道和原生 Provider，最后调用 Provider 的 `Initial`。集合按原始 `use` 顺序交给内核，未显式指定测速地址时仍由内核继承第一个有效的健康检查地址。分段交错不增加 Provider 实例。多 Provider 且多段筛选时，内核对可选成员全局去重。若兼容 Provider 有重复成员，即使引用集合被全部过滤，也保留影响去重的集合和分段。单段筛选或单个兼容 Provider 则保留原生重复权重。原生健康检查涵盖的显式成员即使被组排除，也保留在兼容 Provider 中。通过运行名称清单排除其选择资格，单纯的健康依赖不授予 DNS 出口或手测资格。

- 直接在运行节点上调用[原生 URLTest](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/adapter/adapter.go#L166-L200) 会同时更新节点整体和按 URL 保存的健康状态。手测未指定期望状态码，收到 403 可计时，但要求 204 的自动组可能判为失败。同一 URL 有覆盖风险，不同 URL 在缺少专属记录时也可能读取整体存活状态。取消也可能写入失败记录。
- [集合健康任务](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/adapter/provider/healthcheck.go#L68-L101)按 URL 注册和合并。共享实例前核对期望状态码、筛选范围、周期、超时和懒检查。不能只比对 URL。
- DNS 出口测速即使不写入选择，也会通过运行中代理拨号。[自动组拨号失败](https://github.com/MetaCubeX/mihomo/blob/v1.19.36/adapter/outboundgroup/urltest.go#L57-L75)可能触发健康检查和重新选组。应分别验证 Wayline 未更改配置、内核健康状态是否改变、后续流量实际出口是否改变。

本地代理运行时，[节点测速](local-runtime.md#节点延迟测速)共用当前主内核。未加载的节点和链路按需调用 `adapter.ParseProxy`，通过 `WithTunnelForAPI` 将拨号代理限定到[本次请求的路径](../WaylineCore/measurement.go)。[回归测试](../WaylineCore/measurement_test.go)检查同名出口隔离、依赖缺失和配置切换取消。

[独立测速内核](../WaylineCore/run.go)区分本地代理停止时的节点测速和 DNS 出口测速。[节点测速进程](../Packages/WaylineKit/Sources/WaylineBridgeMihomo/CoreProcess.swift)仅接入主应用的节点解析通道，不发布出口版本，不绑定主内核的拨号套接字。DNS 出口测速继续使用独立目录和私有拨号套接字。比较两种路径时核对专用 DNS、拨号依赖、连接复用和自动组状态。临时内核的结果不能证明运行内核使用相同出口。

### 重测与失效

原生 DelayHistory 仅含时间和延迟，无法单独证明测试来源、预期状态码和网络版本。[界面按节点保留 30 分钟的结果](local-runtime.md#节点延迟测速)用于展示。用户明确重测时始终发起真实请求。普通延迟不能替代 DNS 查询或服务检测。统一延迟第二次采样失败时，内核可能保留首次结果，外层总预算却已超时。此时 Wayline 报告超时。

**验收**　交叉测试相同与不同 URL、相同与不同期望状态码、首次无历史、并发手测与健康检查、取消、统一延迟第二次失败、网络切换和配置更新。对照请求数、整体与分 URL 历史、组内选择、后续流量出口和界面结果。

## 升级对照与移除条件

升级 Mihomo 时，以当前 WaylineCore 为基线，用相同的合成配置和回环流量对照候选版本。按受影响路径核对规则命中、实际出口、DNS 发包、重载期间的连接和故障恢复，说明预期差异。验证方法见[跨模块回归与恢复](#跨模块回归与恢复)。

结合上游变化复核[补丁](../WaylineCore/source.py)和 DNS 缓存与重试、集合展开、配置重载等自研逻辑。原生能力可替代时，移除对应修改后复测原场景。同一补丁的不同用途分别判断。

| 适配场景 | 移除对应修改的条件 |
| --- | --- |
| [健康队列](../WaylineCore/mihomo-health-queue.patch)与[成员快照](../WaylineCore/mihomo-health-snapshot.patch) | 上游分别同步队列判空和成员读写后，复验冷启动、并发历史读写、文件刷新与健康检查 |
| [手选组](#外部资源边界) | 分别核对并发切换与拨号、显式身份和比较请求。上游同步读写并通过竞态检测后可撤对应同步。替换显式选择还需验证同名、歧义、代次切换和恢复后的实际出口 |
| [必要出口](../WaylineCore/mihomo-required-exit.patch) | 上游可在实际组链中对单条路径约束最终出口后，复验共享子组的普通直连、必要代理、动态刷新和自动组，再移除此适配 |
| [服务选线](#服务选线) | 指定出口仅对本次请求生效，取消能终止重试和延迟握手并释放名额。手选组比较不触发惰性健康检查 |
| [连接关闭补采](#连接关闭补采) | 原生通知可取得短连接的累计计数和归属，重复关闭不重复计数 |
| [规则集发布](#外部规则集) | 上游同步更新与匹配后复验文件、HTTP 并发读写，移除原子适配。原生能提供已加载来源、零条与恢复证据时移除同步回调 |
| [集合存储接入](#外部资源边界) | 原生可为已构造的 Provider 注入来源存储和脱敏处理后，复验写入失败、恢复、缓存重启及健康检查，再移除绑定部分。原生可观察成功发布并在缓存缺项时同步刷新后，复验旧缓存、304、失败和重启，再移除这两个入口。原生支持来源目录内的原子写入、归属和跨进程条件请求后移除相应存储适配 |
| [集合成员回调](#外部集合成员解析) | 上游可在覆写后、创建适配器前按集合处理入选成员，复验 T06～T10、T18、T19、备用内容、资源边界和脱敏 |
| [节点 DNS](../WaylineCore/dns_link.go) | TCP 和 Shadowsocks UDP 均能按节点使用订阅指定的解析器，保留拨号代理优先级，不影响其他域名 |
| [TCP 拨号预算](local-runtime.md#运行范围) | 原生默认值或配置能让各跳与重试共享约定的总时限 |

## 跨模块回归与恢复

[第三轮交叉验收](research/mihomo-round-three.md#五组交叉验收)按下表顺序记录实际请求数、命中与出口。完整命令及环境见[复现入口](research/mihomo-round-three.md#主工作区复现与结论)，专项说明见[运行时验收](local-runtime.md#开发验收)和 [DNS 隔离验证](dns.md#隔离验证)。

| 关联功能 | 回归场景 |
| --- | --- |
| 个人代理与健康检查 | 同一节点单测、混合批测、取消与重测，比较运行内核和临时内核的健康记录与选路 |
| DNS 与健康检查 | DNS 测速使用已加载出口、临时节点与自动组，核对实际查询出口、节点解析和失败后的选组 |
| 集合与健康检查 | 同一集合被不同策略组引用，比较共享前后的成员、任务次数、期望状态和健康隔离 |
| 集合与规则 | 规则集或集合更新、改名及撤销后，核对依赖、来源定位、实际出口和失败恢复 |
| DNS、集合与规则 | 切换配置、网络和出口时并发查询与重载，验证新旧版本隔离、缓存失效和恢复后的系统状态 |

在相同输入、出口、超时、并发和冷暖缓存条件下记录基线与候选。按受影响路径报告成功数与总数、请求与拨号次数、耗时分布、失败类别、诊断可定位数与总数。DNS 分列冷暖缓存 P50、P95、P99 和样本量。大型配置比较解析、编译、启动、切换耗时及 CPU、峰值内存、文件描述符和连接数。取消和切换后记录残留任务、最后发包时间及旧连接、旧结果失效时间。

使用合成输入、回环服务和隔离应用，遵守[开源脱敏约定](../AGENTS.md#开源脱敏)。[官方对照脚本](../WaylineCore/regression.sh)主要核对解析结果，成员顺序、健康状态和实际出口仍需独立断言。涉及真实订阅、公网出口、系统接管、VPN 切换和特权服务的验证需单独授权。

### 回退条件

1. **实验未通过**　不切换该路径，保留原实现。不同协议、用途或策略可分别得出结论。
2. **候选应用失败**　核对旧状态是否完整。写入结果不明时按[应用与恢复](local-runtime.md#应用与恢复)停止实例，再核验旧候选与当前网络、保护后缀、资源授权、凭据和租约。只恢复仍有效的完整快照。不得恢复已撤销凭据或过时 VPN 路径。无法安全恢复时停止相关服务并释放系统接管。
3. **单次请求失败**　仅执行已生效策略允许的原生重试和明确配置的备用规则。不得跨实现重试、重置总预算或隐式直连。
